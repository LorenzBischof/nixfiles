# The cluster from hosts/vps/k3s.nix, imported as it is on that host: that
# rootless k3s comes up as the agent's user unit, that cluster-admin there is
# not root here - a privileged pod with this host's / mounted cannot write to
# it - that only the API is published on this host and the network cannot
# reach it, and that a pod's egress is refused the private ranges, since it
# leaves as the agent's own traffic.
#
# Airgapped on the k3s package's own image archive: no registry to reach.
{ pkgs }:
let
  web = port: "${pkgs.python3}/bin/python3 -m http.server --bind :: ${toString port}";
  ip = address: prefixLength: { inherit address prefixLength; };
  # The busybox the archive carries for k3s's own helper pods.
  busybox = "rancher/mirrored-library-busybox:1.38.0";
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
    { config, ... }:
    let
      images = "/home/agent/.rancher/k3s/agent/images";
    in
    {
      imports = [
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

      # As jane.nix holds the agent's slice off the services' ports.
      systemd.slices.user-1001.sliceConfig.SocketBindDeny = [ "tcp:80" ];

      # Where rootless k3s imports archives from. Each directory the agent's
      # own, or tmpfiles makes them root's and k3s cannot write its data dir.
      systemd.tmpfiles.rules = map (d: "d ${d} 0755 agent users -") [
        "/home/agent/.rancher"
        "/home/agent/.rancher/k3s"
        "/home/agent/.rancher/k3s/agent"
        images
      ];
      systemd.tmpfiles.settings."10-k3s-images"."${images}/${pkgs.k3s_1_36.airgap-images.name}"."L+".argument =
        "${pkgs.k3s_1_36.airgap-images}";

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

  testScript = ''
    curl = "${pkgs.curl}/bin/curl -sS -o /dev/null --max-time 5"
    # As the agent, through the symlink k3s.nix sets up.
    kubectl = "runuser -u agent -- env KUBECONFIG=/home/agent/.kube/config ${pkgs.kubectl}/bin/kubectl"

    def dropped(name, cmd, node=machine):
        status, out = node.execute(cmd)
        assert status == 28, f"{name}: expected a timeout (28), got {status}: {out}"

    def ready(name, selector):
        with subtest(f"{name} becomes ready"):
            machine.wait_until_succeeds(
                f"{kubectl} -n kube-system wait --for=condition=Ready pod -l {selector} --timeout=10s",
                timeout=600,
            )

    def pod(name, overrides="{}"):
        machine.succeed(
            f"{kubectl} run {name} --image=${busybox} --image-pull-policy=Never"
            f" --restart=Never --overrides='{overrides}' --command -- sleep 3600"
        )
        machine.wait_until_succeeds(
            f"{kubectl} wait --for=condition=Ready pod/{name} --timeout=10s", timeout=300
        )

    start_all()
    remote.wait_for_open_port(80)
    # Lingering starts the agent's manager some time into boot; asked about a
    # user unit before then, systemctl fails rather than waits.
    machine.wait_for_unit("user@1001.service")
    machine.wait_for_unit("k3s.service", "agent")

    with subtest("the agent reaches the API, bob cannot read its kubeconfig"):
        machine.wait_until_succeeds(f"{kubectl} get --raw /readyz", timeout=300)
        machine.fail("runuser -u bob -- cat /home/agent/.kube/k3s.yaml")

    with subtest("the node and the packaged components come up"):
        machine.wait_until_succeeds(
            f"{kubectl} wait --for=condition=Ready node --all --timeout=10s", timeout=600
        )
        ready("coredns", "k8s-app=kube-dns")
        ready("metrics-server", "k8s-app=metrics-server")
        machine.wait_until_succeeds(f"{kubectl} top node", timeout=300)

    with subtest("traefik and servicelb are not deployed"):
        out = machine.succeed(f"{kubectl} get pod -A -o name")
        assert "traefik" not in out, out
        assert "svclb" not in out, out

    # Everything else listens inside the agent's network namespace.
    with subtest("the agent's processes publish only the API, and not to the network"):
        listening = {
            int(line.split()[3].rpartition(":")[2])
            for line in machine.succeed("ss -Hltne").splitlines()
            if "uid:1001" in line
        }
        assert listening == {6443}, f"the agent listens on {sorted(listening)}"
        dropped("the API off-host", f"{curl} -k https://192.0.2.1:6443/livez", node=remote)

    with subtest("the host forwards, as k3s insists, but nixos-fw routes nothing"):
        machine.succeed("test $(sysctl -n net.ipv4.ip_forward) = 1")
        machine.succeed("nft list chain inet nixos-fw forward | grep -q 'policy drop'")

    with subtest("a privileged pod with the host's / mounted is not root here"):
        pod(
            "escape",
            '{"spec": {"containers": [{"name": "escape",'
            ' "image": "${busybox}", "command": ["sleep", "3600"],'
            ' "securityContext": {"privileged": true},'
            ' "volumeMounts": [{"name": "host", "mountPath": "/host"}]}],'
            ' "volumes": [{"name": "host", "hostPath": {"path": "/"}}]}}',
        )
        # Not /etc: rootlesskit gives the namespace its own copy of it, /run
        # and /var/lib, which a pod may well write to.
        machine.succeed(f"{kubectl} exec escape -- ls /host/nix/store")
        machine.fail(f"{kubectl} exec escape -- touch /host/root/escaped")
        machine.fail(f"{kubectl} exec escape -- cat /host/etc/shadow")
        machine.fail("test -e /root/escaped")

    # agent-instructions.md tells the agent so: the slice's bind filter
    # matches the port alone, whatever the network namespace.
    with subtest("a pod cannot listen on a port the agent's slice denies"):
        pod("listener")

        # Whether nc is still listening a second after it started. Its output
        # elsewhere, or the exec waits for it; then stopped either way.
        def listens(port):
            return machine.execute(
                f"{kubectl} exec listener -- sh -c"
                f" 'nc -l -p {port} </dev/null >/dev/null 2>&1 & sleep 1; kill $!'",
                timeout=60,
            )[0] == 0

        assert listens(8080), "a pod cannot listen on 8080"
        assert not listens(80), "a pod listened on 80, which the slice denies"

    with subtest("a pod reaches the cluster and the internet, not the private ranges"):
        pod("probe")
        cluster_ip = machine.succeed(
            f"{kubectl} -n kube-system get svc kube-dns -o jsonpath='{{.spec.clusterIP}}'"
        ).strip()

        def probe(url):
            return f"{kubectl} exec probe -- wget -q -T 5 -O /dev/null {url}"

        # The first request can time out even after both pods report Ready.
        machine.wait_until_succeeds(probe(f"http://{cluster_ip}:9153/metrics"), timeout=60)
        machine.wait_until_succeeds(probe("http://192.0.2.2/"), timeout=60)
        for name, url in [
            ("a private address", "http://192.168.1.2/"),
            ("the tailnet", "http://100.64.0.2/"),
        ]:
            status, _ = machine.execute(probe(url))
            assert status != 0, f"a pod reached {name} ({url})"
        machine.succeed("journalctl -k -g 'private-egress-refused: .*UID=1001'")
  '';
}
