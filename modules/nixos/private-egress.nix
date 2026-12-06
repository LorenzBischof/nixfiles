{ config, lib, ... }:
let
  cfg = config.my.system.privateEgress;

  isV6 = lib.hasInfix ":";
  v4 = lib.filter (a: !isV6 a);
  v6 = lib.filter isV6;
  set = addrs: "{ ${lib.concatStringsSep ", " addrs} }";

  private = {
    ip = [
      "10.0.0.0/8"
      "172.16.0.0/12"
      "192.168.0.0/16"
      "100.64.0.0/10"
      "169.254.0.0/16"
    ];
    ip6 = [
      "fc00::/7"
      "fe80::/10"
    ];
  };

  dns =
    family: addrs:
    lib.optionalString (
      addrs != [ ]
    ) "${family} daddr ${set addrs} meta l4proto { tcp, udp } th dport 53 accept";
  # Numeric, so the build-time check needs no user database.
  allowedUids = map (u: toString config.users.users.${u}.uid) cfg.allowedUsers;
  allow =
    family: addrs:
    lib.optionalString (
      addrs != [ ] && allowedUids != [ ]
    ) "meta skuid ${set allowedUids} ${family} daddr ${set addrs} accept";

  # IPv4 only: nothing here runs a dual-stack container network, and these
  # refusals would silently not apply to one.
  containers = set cfg.containerSources;
  # Inside the network, and whatever else is local to this host.
  inside = set (lib.unique (cfg.containerSources ++ v4 cfg.allowedDestinations));
  containerDns = lib.optionalString (
    v4 cfg.dnsServers != [ ]
  ) "ip saddr ${containers} ${dns "ip" (v4 cfg.dnsServers)}";
  containerIngress = lib.optionalString (
    cfg.containerInterfaces != [ ]
  ) "ip daddr ${containers} iifname ${set (map (i: ''"${i}"'') cfg.containerInterfaces)} accept";
  forwarded = lib.optionalString (cfg.containerSources != [ ]) ''
    chain forward {
      type filter hook forward priority filter - 10; policy accept;
      # A reply belongs to a connection already let through.
      ct state established,related accept
      ip saddr ${containers} ip daddr ${inside} accept
      ${containerDns}
      ip saddr ${containers} ip daddr ${set private.ip} jump refuse
      # NodePort and hostPort DNAT in prerouting, so the packet is forwarded
      # and the firewall's input hook never sees it: this rule is what keeps
      # a Service the containers publish off the internet.
      ${containerIngress}
      ip daddr ${containers} jump block
    }

    chain block {
      limit rate 10/minute log prefix "container-ingress-dropped: "
      drop
    }
  '';
in
{
  options.my.system.privateEgress = {
    enable = lib.mkEnableOption ''
      refusing new connections from non-root processes to private, CGNAT
      (tailnet) and link-local addresses off the host, and the same for a
      container network's forwarded traffic. Refusals:
      `journalctl -k -g 'private-egress-refused|container-ingress-dropped'`
    '';
    dnsServers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      # Lookups run as the caller or nscd's user, not root.
      default = lib.optionals config.services.tailscale.enable [
        "100.100.100.100"
        "fd7a:115c:a1e0::53"
      ];
      description = "Resolvers inside the blocked ranges that stay reachable, on port 53 only.";
    };
    allowedDestinations = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "10.43.0.0/16" ];
      description = ''
        Addresses inside the blocked ranges that stay reachable on every
        port, for `allowedUsers` and for `containerSources`. Only for ranges
        local to this host: one listed here is reachable off it too.
      '';
    };
    allowedUsers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "agent" ];
      description = ''
        The users `allowedDestinations` is for, matched by uid. Every other
        account keeps the refusals, services and Nix builds included.
      '';
    };
    containerSources = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "10.42.0.0/16" ];
      description = ''
        IPv4 ranges whose *forwarded* traffic is held to the same refusals: a
        container network. Empty leaves the forward hook alone. New
        connections into them are accepted only from `containerInterfaces`.
      '';
    };
    containerInterfaces = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "cni0" ];
      description = "The interfaces a new connection to `containerSources` may arrive on.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.networking.nftables.enable;
        message = "my.system.privateEgress needs networking.nftables.enable.";
      }
      {
        assertion = cfg.containerSources == [ ] -> cfg.containerInterfaces == [ ];
        message = "my.system.privateEgress.containerInterfaces does nothing without containerSources.";
      }
    ]
    ++ map (user: {
      assertion = config.users.users ? ${user} && config.users.users.${user}.uid != null;
      message = "my.system.privateEgress.allowedUsers: ${user} is not a user with a fixed uid.";
    }) cfg.allowedUsers;

    # New connections only: replies to inbound ones and the kernel's own
    # packets (resets, ICMP errors) aren't `ct state new`.
    #
    # TODO: root is exempt, and tailscaled is root: its LocalAPI socket is
    # 0666 on Linux by design, and its `dial` endpoint (`tailscale nc`)
    # checks no permission. Given an IP, it dials only Tailscale routes itself
    # (others come back as Dial-Self, for the caller to dial): tailnet peers,
    # TCP or UDP, as far as the tailnet ACLs let this node, 100.100.100.100
    # on every port, and with accept-routes on, subnet routes. Given a DNS
    # name, it checks only the first answer, then resolves again and races
    # every answer as root - the TOCTOU tsdial's UserDialPlan warns about -
    # so a name answering a tailnet IP and 127.0.0.1 or 169.254.169.254
    # reaches loopback, the metadata endpoint and these ranges too (read in
    # the source, not tried). tailscale 1.104.6, 2026-11; not reported
    # upstream. Drop once tailscaled gates `dial` behind write permission, or
    # close it here by making /run/tailscale 0750 with a group only
    # tailscale-nginx-auth joins (agents and ovis then lose `tailscale
    # status`).
    networking.nftables.tables.private_egress = {
      family = "inet";
      content = ''
        chain output {
          type filter hook output priority filter; policy accept;
          oif lo accept
          ${dns "ip" (v4 cfg.dnsServers)}
          ${dns "ip6" (v6 cfg.dnsServers)}
          ${allow "ip" (v4 cfg.allowedDestinations)}
          ${allow "ip6" (v6 cfg.allowedDestinations)}
          ct state new meta skuid != 0 ip daddr ${set private.ip} jump refuse
          ct state new meta skuid != 0 ip6 daddr ${set private.ip6} jump refuse
        }

        ${forwarded}

        chain refuse {
          limit rate 10/minute log prefix "private-egress-refused: " flags skuid
          meta l4proto tcp reject with tcp reset
          reject
        }
      '';
    };
  };
}
