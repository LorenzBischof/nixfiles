# T3 Code: its machine policy, and the servers that are chat front ends to
# the agents.
#
# The policy is what its settings can't override: Connect (its relay, which
# makes a server reachable from outside the tailnet), telemetry and
# self-updates off. Both the servers and the desktop app's local server read
# it at start.
#
# Every device paired with a server (`t3 pair` as its user) acts as that user.
# Pair the desktop or phone app rather than a browser: over plain HTTP the
# browser's session cookie would go to every port on this address.
#
# These units are the T3 installs: don't use `t3 up`, `service`, `install` or
# `update`, which set up a second, unmanaged one.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.my.programs.t3code;
  # Without the bundled claude-code and codex on its PATH, so the agents it
  # starts are our wrappers, with their skills, plugins and MCP servers.
  t3code = pkgs.llm-agents.t3code.override { providerPackages = [ ]; };
  ports = lib.mapAttrsToList (_: s: s.port) cfg.servers;
  # The TCP ports the firewall opens or my.services declares.
  fw = config.networking.firewall;
  servicePorts = lib.unique (
    fw.allowedTCPPorts
    ++ lib.concatMap (i: i.allowedTCPPorts) (lib.attrValues fw.interfaces)
    ++ lib.concatMap (s: s.ports or [ ]) (lib.attrValues config.my.services)
  );
  tcp = map (p: "tcp:${toString p}");
in
{
  options.my.programs.t3code = {
    enable = lib.mkEnableOption "T3 Code's machine policy";
    address = lib.mkOption {
      type = lib.types.str;
      example = "100.64.0.1";
      description = "The tailnet address the servers listen on.";
    };
    servers = lib.mkOption {
      description = "T3 servers, keyed by systemd user unit name.";
      default = { };
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            user = lib.mkOption {
              type = lib.types.str;
              description = "The user the server and its agents run as.";
            };
            port = lib.mkOption {
              type = lib.types.port;
              description = "The port it listens on, on tailscale0 only.";
            };
            confine = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = ''
                Keep the user's slice off other servers' and services' ports,
                and give the server a private /tmp. Turn it off only for a user
                who already has full access to the host, such as a desktop's
                own: otherwise that user can take over other servers' ports and
                other accounts can plant paths in its /tmp.
              '';
            };
          };
        }
      );
    };
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      # With Connect off, `t3 connect` is refused and a stored link dropped.
      environment.etc."t3code/policy.json".text = builtins.toJSON {
        schemaVersion = 1;
        organization = "nixfiles";
        limits = {
          connect = false;
          telemetry = false;
          updates.mode = "off";
        };
      };
    })

    {
      assertions = lib.mapAttrsToList (name: s: {
        # The slice below is named by it: without one it would be user-.slice.
        assertion = !s.confine || config.users.users.${s.user}.uid != null;
        message = "my.programs.t3code.servers.${name}: pin users.users.${s.user}.uid.";
      }) cfg.servers;

      users.users = lib.mkMerge (
        lib.mapAttrsToList (_: s: {
          ${s.user}.packages = [
            # For `t3 pair` and `t3 auth`.
            t3code
            # T3's GitLab integration runs glab. Sign in with `glab auth login`
            # as the server's user; every agent of that user can read the token.
            pkgs.glab
            # And its GitHub one gh: sign in with `gh auth login` the same way.
            # A gh wrapper of the host's takes precedence.
            pkgs.gh
          ];
        }) cfg.servers
      );

      systemd.user.services = lib.mapAttrs (_: s: {
        description = "T3 Code server for ${s.user}";
        unitConfig.ConditionUser = s.user;
        wantedBy = [ "default.target" ];
        # A restart stops every running agent turn and loses it, so a deploy
        # leaves the server running: a new version or policy takes effect on
        # the next `systemctl --user restart UNIT` or reboot.
        restartIfChanged = false;
        # The tools its agents inherit. Profiles rather than store paths, so
        # package bumps reach new agents without touching the unit.
        path = [
          "/run/wrappers"
          "/etc/profiles/per-user/${s.user}"
          "/run/current-system/sw"
        ];
        serviceConfig = {
          # Off loopback, T3 admits only paired devices. Until tailscale0 has
          # the address the bind fails, and Restart retries it.
          ExecStart = "${lib.getExe t3code} serve --host ${cfg.address} --port ${toString s.port}";
          Restart = "always";
          RestartSec = "5s";
          # Each start prints a one-time pairing link (5 minutes), which every
          # journal reader, the agent included, could use: drop it and mint
          # one with `t3 pair` instead.
          StandardOutput = "null";
          StandardError = "append:%h/.t3-errors.log";
          # So no other account can plant fixed paths (/tmp/claude-UID, …)
          # for the tools it starts.
          PrivateTmp = s.confine;
        };
      }) cfg.servers;

      # Tailnet only: the bind alone doesn't keep other networks out (Linux
      # accepts a local address on any interface).
      networking.firewall.interfaces."tailscale0".allowedTCPPorts = ports;

      # No server's user can take another's T3 port or a service's port while
      # it restarts and collect what is sent to it. Accepted: other loopback
      # ports, and Nix builds.
      systemd.slices = lib.mkMerge (
        lib.mapAttrsToList (_: s: {
          "user-${toString config.users.users.${s.user}.uid}" = {
            overrideStrategy = "asDropin";
            sliceConfig.SocketBindDeny = tcp (lib.remove s.port servicePorts);
          };
        }) (lib.filterAttrs (_: s: s.confine) cfg.servers)
      );
    }
  ];
}
