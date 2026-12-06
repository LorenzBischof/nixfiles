# my.system.privateEgress (private-egress.nix): non-root processes reach no
# private address off the host, except a listed resolver on port 53 or a
# listed destination; root, the host's own addresses and replies to inbound
# connections pass. The same for a container network's forwarded traffic,
# which may also only be reached from the interfaces that carry it.
{ pkgs }:
let
  web = port: "${pkgs.python3}/bin/python3 -m http.server --bind :: ${toString port}";
  ula = address: {
    networking.interfaces.eth1.ipv6.addresses = [
      {
        inherit address;
        prefixLength = 64;
      }
    ];
  };
  ip = address: prefixLength: { inherit address prefixLength; };
  # Through the host, with the pod address as source so the forward rules see
  # it rather than the vlan's own.
  viaHost = address: prefixLength: {
    inherit address prefixLength;
    via = "10.42.0.1";
    options.src = "10.42.0.5";
  };

  # Stand-ins for k3s's ranges (hosts/vps/k3s.nix). The container network is
  # vlan 2: 10.42.0.0/24 is the bridge, 10.42.9.0/24 a slice of the pod range
  # only reachable off it.
  pods = "10.42.0.0/16";
  services = "10.43.0.0/16";
in
pkgs.testers.runNixOSTest {
  name = "private-egress";

  nodes.remote = {
    imports = [ (ula "fd00::2") ];
    # Every private range the host refuses, plus a public stand-in and the
    # ranges it makes an exception for.
    networking.interfaces.eth1 = {
      ipv4.addresses = [
        (ip "100.64.0.2" 10)
        (ip "169.254.169.254" 16)
        (ip "10.42.9.2" 24)
        (ip "10.43.0.2" 16)
        (ip "192.0.2.2" 24)
      ];
      # The container network hangs off the host.
      ipv4.routes = [
        {
          address = "10.42.0.0";
          prefixLength = 24;
          via = "192.168.1.1";
        }
      ];
    };
    # 53 stands in for a resolver: only the port matters.
    systemd.services = {
      web.wantedBy = [ "multi-user.target" ];
      web.serviceConfig.ExecStart = web 80;
      dns.wantedBy = [ "multi-user.target" ];
      dns.serviceConfig.ExecStart = web 53;
    };
    networking.firewall.allowedTCPPorts = [
      53
      80
    ];
  };

  nodes.machine = {
    imports = [
      ../modules/nixos/private-egress.nix
      (ula "fd00::1")
    ];
    # vlan 2 is the container network, vlan 1 everything else.
    virtualisation.vlans = [
      1
      2
    ];
    my.system.privateEgress = {
      enable = true;
      dnsServers = [ "192.168.1.2" ];
      allowedUsers = [ "alice" ];
      allowedDestinations = [
        pods
        services
      ];
      containerSources = [ pods ];
      containerInterfaces = [ "eth2" ];
    };
    boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
    networking.interfaces = {
      eth1.ipv4.addresses = [
        (ip "100.64.0.1" 10)
        (ip "169.254.0.1" 16)
        (ip "10.42.9.1" 24)
        (ip "10.43.0.1" 16)
        (ip "192.0.2.1" 24)
      ];
      eth2.ipv4.addresses = [ (ip "10.42.0.1" 24) ];
    };
    users.users = {
      alice = {
        isNormalUser = true;
        uid = 1001;
      };
      # Not listed: the exception is one uid's, not every non-root process's.
      bob = {
        isNormalUser = true;
        uid = 1002;
      };
    };
    # A non-root server, for replies to inbound connections.
    systemd.services.web = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        ExecStart = web 3000;
        DynamicUser = true;
      };
    };
    networking = {
      nftables.enable = true;
      firewall.allowedTCPPorts = [ 3000 ];
    };
  };

  # A workload on the container network, reaching everything through the host.
  nodes.workload = {
    virtualisation.vlans = [ 2 ];
    networking.interfaces.eth1 = {
      ipv4.addresses = [ (ip "10.42.0.5" 24) ];
      ipv4.routes = [
        (viaHost "192.168.1.0" 24)
        (viaHost "100.64.0.0" 10)
        (viaHost "169.254.0.0" 16)
        (viaHost "10.42.9.0" 24)
        (viaHost "10.43.0.0" 16)
        (viaHost "192.0.2.0" 24)
      ];
    };
    systemd.services.web = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = web 3000;
    };
    networking.firewall.allowedTCPPorts = [ 3000 ];
  };

  testScript = ''
    curl = "${pkgs.curl}/bin/curl"

    def fetch(url):
        return f"{curl} -sS --max-time 5 -o /dev/null {url}"

    def refused(name, cmd, node=machine):
        with subtest(f"{name} is refused"):
            status, out = node.execute(cmd)
            assert status == 7, f"{name}: expected connection refused (7), got {status}: {out}"

    def dropped(name, cmd, node=machine):
        with subtest(f"{name} is dropped"):
            status, out = node.execute(cmd)
            assert status == 28, f"{name}: expected a timeout (28), got {status}: {out}"

    # The log rules are rate limited, so a single refusal may go unlogged.
    def logged(pattern, node, cmd):
        with subtest(f"'{pattern}' is logged"):
            for _ in range(10):
                if machine.execute(f"journalctl -k -g '{pattern}'")[0] == 0:
                    return
                node.execute(cmd)
                machine.sleep(7)
            raise Exception(f"'{pattern}' never showed up in the kernel log")

    start_all()
    remote.wait_for_open_port(53)
    remote.wait_for_open_port(80)
    machine.wait_for_unit("multi-user.target")
    machine.wait_for_open_port(3000)
    workload.wait_for_unit("multi-user.target")
    workload.wait_for_open_port(3000)

    for name, url in [("a private address", "http://192.168.1.2/"), ("a ULA", "http://[fd00::2]/")]:
        refused(f"alice on {name}", f"runuser -u alice -- {fetch(url)}")
        refused(f"a DynamicUser service on {name}", f"systemd-run -q --wait --pipe -p DynamicUser=yes -- {fetch(url)}")
        with subtest(f"root reaches {name}"):
            machine.succeed(fetch(url))
    machine.succeed("journalctl -k -g 'private-egress-refused: .*DPT=80'")

    with subtest("a listed resolver is reachable on port 53 only"):
        machine.succeed(f"runuser -u alice -- {fetch('http://192.168.1.2:53/')}")
        refused("alice on the resolver's port 80", f"runuser -u alice -- {fetch('http://192.168.1.2/')}")

    with subtest("the host's own addresses are reachable"):
        for url in ("http://192.168.1.1:3000/", "http://[fd00::1]:3000/", "http://127.0.0.1:3000/"):
            machine.succeed(f"runuser -u alice -- {fetch(url)}")

    with subtest("inbound connections get their replies"):
        remote.succeed(fetch("http://192.168.1.1:3000/"))
        remote.succeed(fetch("http://[fd00::1]:3000/"))

    with subtest("a listed user reaches a listed destination, nobody else does"):
        machine.succeed(f"runuser -u alice -- {fetch('http://10.43.0.2/')}")
        machine.succeed(f"runuser -u alice -- {fetch('http://10.42.0.5:3000/')}")
        refused("alice on a CGNAT address", f"runuser -u alice -- {fetch('http://100.64.0.2/')}")
        refused("bob on a listed destination", f"runuser -u bob -- {fetch('http://10.43.0.2/')}")
        refused(
            "a nix build user on a listed destination",
            f"setpriv --reuid=30001 --regid=30000 --clear-groups -- {fetch('http://10.43.0.2/')}",
        )

    with subtest("the container network reaches itself, its services and its resolver"):
        for name, url in [
            ("another pod", "http://10.42.9.2/"),
            ("a service address", "http://10.43.0.2/"),
            ("the resolver", "http://192.168.1.2:53/"),
            ("the internet", "http://192.0.2.2/"),
        ]:
            with subtest(f"a pod reaches {name}"):
                workload.succeed(fetch(url))

    for name, url in [
        ("a private address", "http://192.168.1.2/"),
        ("the tailnet", "http://100.64.0.2/"),
        ("the metadata endpoint", "http://169.254.169.254/"),
    ]:
        refused(f"a pod on {name}", fetch(url), node=workload)
    logged("private-egress-refused: .*SRC=10.42.0.5", workload, fetch("http://100.64.0.2/"))

    with subtest("a pod is reachable from the host and the bridge, not from elsewhere"):
        machine.succeed(fetch("http://10.42.0.5:3000/"))
        dropped("remote on a pod", fetch("http://10.42.0.5:3000/"), node=remote)
    logged("container-ingress-dropped: ", remote, fetch("http://10.42.0.5:3000/"))
  '';
}
