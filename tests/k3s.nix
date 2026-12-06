# The cluster from hosts/vps/k3s.nix, imported as it is on that host: that k3s
# stays healthy with my.services' loopback policy over its ports, that the
# agent reaches the API and a ClusterIP while another account does not, and
# that a pod's egress is refused the private ranges even with flannel's
# masquerade in the path - it happens in postrouting, after the forward hook.
#
# Airgapped on the k3s package's own image archive: no registry to reach.
{ pkgs }:
let
  web = port: "${pkgs.python3}/bin/python3 -m http.server --bind :: ${toString port}";
  ip = address: prefixLength: { inherit address prefixLength; };
in
pkgs.testers.runNixOSTest {
  name = "k3s";

  # Stands in for the host's private neighbours - the Oracle VCN, the tailnet,
  # the metadata endpoint - and for the internet, on 192.0.2.2.
  nodes.remote = {
    networking.interfaces.eth1.ipv4.addresses = [
      (ip "100.64.0.2" 10)
      (ip "192.0.2.2" 24)
    ];
    systemd.services.web = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = web 80;
    };
    networking.firewall.allowedTCPPorts = [ 80 ];
  };

  nodes.machine =
    { config, lib, ... }:
    {
      imports = [
        ../modules/nixos/services.nix
        ../modules/nixos/private-egress.nix
        ../hosts/vps/k3s.nix
      ];

      virtualisation = {
        cores = 2;
        memorySize = 4096;
        diskSize = 8192;
      };

      networking = {
        nftables.enable = true;
        interfaces.eth1.ipv4.addresses = [
          (ip "100.64.0.1" 10)
          (ip "192.0.2.1" 24)
        ];
      };
      my.system.privateEgress.enable = true;

      # vps's reservations would leave this VM nothing allocatable. The shape
      # still matters: kubelet refuses to start on a field it doesn't know.
      services.k3s = {
        extraKubeletConfig = lib.mkForce {
          enforceNodeAllocatable = [ "pods" ];
          systemReserved = {
            cpu = "200m";
            memory = "512Mi";
          };
          kubeReserved = {
            cpu = "100m";
            memory = "256Mi";
          };
          evictionHard = {
            "memory.available" = "100Mi";
            "nodefs.available" = "5%";
            "imagefs.available" = "5%";
          };
        };
        images = [ config.services.k3s.package.airgap-images ];
      };

      users.users = {
        agent = {
          isNormalUser = true;
          uid = 1001;
        };
        bob = {
          isNormalUser = true;
          uid = 1002;
        };
      };
    };

  testScript =
    { nodes, ... }:
    ''
      curl = "${pkgs.curl}/bin/curl -sS -o /dev/null --max-time 5"
      # Everything goes through the agent: root in the test backdoor is no
      # client of k3s, so my.services refuses it the API. The kubeconfig comes
      # from the group and the symlink k3s.nix sets up, exercising those too.
      kubectl = (
          "runuser -u agent -- env KUBECONFIG=/home/agent/.kube/config"
          " ${pkgs.kubectl}/bin/kubectl"
      )

      # The same vocabulary as tests/private-egress.nix.
      def refused(name, cmd):
          status, out = machine.execute(cmd)
          assert status == 7, f"{name}: expected connection refused (7), got {status}: {out}"

      def dropped(name, cmd, node=machine):
          status, out = node.execute(cmd)
          assert status == 28, f"{name}: expected a timeout (28), got {status}: {out}"

      def ready(name, selector):
          with subtest(f"{name} becomes ready"):
              machine.wait_until_succeeds(
                  f"{kubectl} -n kube-system wait --for=condition=Ready pod -l {selector} --timeout=10s",
                  timeout=600,
              )

      start_all()
      remote.wait_for_open_port(80)
      machine.wait_for_unit("k3s.service")

      with subtest("the agent reaches the API and bob does not"):
          machine.wait_until_succeeds(f"{kubectl} get --raw /readyz", timeout=300)
          machine.succeed(f"runuser -u agent -- {curl} -k https://127.0.0.1:6443/livez")
          refused("bob on the API", f"runuser -u bob -- {curl} -k https://127.0.0.1:6443/livez")
          machine.succeed("journalctl -k -g 'loopback-refused: .*DPT=6443'")

      with subtest("the node and the packaged components come up"):
          machine.wait_until_succeeds(
              f"{kubectl} wait --for=condition=Ready node --all --timeout=10s", timeout=600
          )
          # CoreDNS reaches the apiserver through the kubernetes Service, which
          # DNATs to the node address: that needs 6443 open on the bridge.
          ready("coredns", "k8s-app=kube-dns")
          # metrics-server scrapes the kubelet on 10250, from a pod.
          ready("metrics-server", "k8s-app=metrics-server")
          machine.wait_until_succeeds(f"{kubectl} top node", timeout=300)

      # A release that adds an internal listener must declare it, or
      # my.services refuses k3s its own port.
      with subtest("k3s listens on no undeclared loopback port"):
          declared = {${pkgs.lib.concatMapStringsSep ", " toString nodes.machine.my.services.k3s.ports}}
          listening = set()
          for line in machine.succeed("ss -Hltn").splitlines():
              host, _, port = line.split()[3].rpartition(":")
              if host in ("127.0.0.1", "[::1]", "0.0.0.0", "[::]", "*"):
                  listening.add(int(port))
          print(f"k3s loopback listeners: {sorted(listening)}")
          undeclared = sorted(listening - declared)
          assert not undeclared, f"declare these in my.services.k3s.ports: {undeclared}"

      with subtest("traefik and servicelb are not deployed"):
          out = machine.succeed(f"{kubectl} get pod -A -o name")
          assert "traefik" not in out, out
          assert "svclb" not in out, out

      cluster_ip = machine.succeed(
          f"{kubectl} -n kube-system get svc kube-dns -o jsonpath='{{.spec.clusterIP}}'"
      ).strip()

      with subtest("the agent reaches a ClusterIP and bob does not"):
          machine.succeed(f"runuser -u agent -- {curl} http://{cluster_ip}:9153/metrics")
          refused("bob on a ClusterIP", f"runuser -u bob -- {curl} http://{cluster_ip}:9153/metrics")

      with subtest("a pod reaches the cluster and the internet, not the private ranges"):
          machine.succeed(
              f"{kubectl} run probe --image=rancher/mirrored-library-busybox:1.37.0"
              " --image-pull-policy=Never --restart=Never --command -- sleep 3600"
          )
          machine.wait_until_succeeds(
              f"{kubectl} wait --for=condition=Ready pod/probe --timeout=10s", timeout=300
          )

          def from_pod(url):
              return machine.execute(f"{kubectl} exec probe -- wget -q -T 5 -O /dev/null {url}")[0]

          for name, url in [
              ("a ClusterIP", f"http://{cluster_ip}:9153/metrics"),
              ("the internet", "http://192.0.2.2/"),
          ]:
              assert from_pod(url) == 0, f"a pod cannot reach {name} ({url})"
          for name, url in [
              ("a private address", "http://192.168.1.2/"),
              ("the tailnet", "http://100.64.0.2/"),
          ]:
              assert from_pod(url) != 0, f"a pod reached {name} ({url})"
          machine.succeed("journalctl -k -g 'private-egress-refused: .*SRC=10.42.0'")

      # The DNAT is in prerouting and the packet is then forwarded, so
      # nixos-fw's input hook never sees it: without the forward rule this
      # would answer the whole internet.
      with subtest("a NodePort answers the host but not the network"):
          machine.succeed(
              f"{kubectl} -n kube-system expose svc kube-dns --name=metrics-nodeport"
              " --type=NodePort --port=9153 --target-port=9153"
          )
          port = machine.succeed(
              f"{kubectl} -n kube-system get svc metrics-nodeport"
              f" -o jsonpath='{{.spec.ports[0].nodePort}}'"
          ).strip()
          # kube-proxy rejects the Service until its endpoints have synced.
          machine.wait_until_succeeds(f"{curl} http://192.168.1.1:{port}/metrics", timeout=60)
          dropped("a NodePort off-host", f"{curl} http://192.168.1.1:{port}/metrics", node=remote)
    '';
}
