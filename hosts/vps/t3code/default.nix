# T3 Code's servers, chat front ends to the agents: the agent's and Jane's
# (../jane.nix), set up alike. Every device paired with one (`t3 pair` as its
# user) acts as that user. Pair the desktop or phone app rather than a browser:
# over plain HTTP the browser's session cookie would go to every port on this
# address.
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
  # Without the bundled claude-code and codex on its PATH, so the agents it
  # starts are our wrappers, with their skills, plugins and MCP servers.
  t3code = pkgs.llm-agents.t3code.override { providerPackages = [ ]; };
  address = lib.head config.services.nginx.defaultListenAddresses;
  # Keyed by unit name.
  servers = {
    t3code = {
      user = "agent";
      port = 3773;
      # Memory it keeps under pressure, in MiB: it uses 2-4G.
      memoryLow = 3072;
    };
    t3code-jane = {
      user = "jane";
      port = 3774;
      # It uses about 0.5G.
      memoryLow = 1024;
    };
  };
  ports = lib.mapAttrsToList (_: s: s.port) servers;
  # The TCP ports the firewall opens or my.services declares.
  fw = config.networking.firewall;
  servicePorts = lib.unique (
    fw.allowedTCPPorts
    ++ lib.concatMap (i: i.allowedTCPPorts) (lib.attrValues fw.interfaces)
    ++ lib.concatMap (s: s.ports or [ ]) (lib.attrValues config.my.services)
  );
  tcp = map (p: "tcp:${toString p}");
  mib = n: "${toString n}M";
in
{
  config = {
    # With Connect off, `t3 connect` is refused and a stored link dropped.
    my.programs.t3code.enable = true;

    users.users = lib.mkMerge (
      lib.mapAttrsToList (_: s: {
        ${s.user}.packages = [
          # For `t3 pair` and `t3 auth`.
          t3code
          # T3's GitLab integration runs glab. Sign in with `glab auth login`
          # as the server's user; every agent of that user can read the token.
          pkgs.glab
          # And its GitHub one gh: sign in with `gh auth login` the same way.
          # The agent's own gh wrapper (../agents.nix) takes precedence.
          pkgs.gh
        ];
      }) servers
    );

    systemd.user.services = lib.mapAttrs (_: s: {
      description = "T3 Code server for ${s.user}";
      unitConfig.ConditionUser = s.user;
      wantedBy = [ "default.target" ];
      # A restart stops every running agent turn and loses it, so a deploy
      # leaves the server running: a new version or policy takes effect on the
      # next `systemctl --user restart UNIT` or reboot.
      restartIfChanged = false;
      # The tools its agents inherit. Profiles rather than store paths, so
      # package bumps reach new agents without touching the unit.
      path = [
        "/run/wrappers"
        "/etc/profiles/per-user/${s.user}"
        "/run/current-system/sw"
      ];
      serviceConfig = {
        # Off loopback, T3 admits only paired devices.
        ExecStart = "${lib.getExe t3code} serve --host ${address} --port ${toString s.port}";
        Restart = "always";
        RestartSec = "5s";
        # Each start prints a one-time pairing link (5 minutes), which every
        # journal reader, the agent included, could use: drop it and mint one
        # with `t3 pair` instead.
        StandardOutput = "null";
        StandardError = "append:%h/.t3-errors.log";
        # So no other account can plant fixed paths (/tmp/claude-UID, …) for
        # the tools it starts.
        PrivateTmp = true;
        # The server keeps answering however hard its agents work
        # (../agents.nix): under memory pressure the kernel reclaims
        # everything else first, and the OOM killer takes anything else of
        # its user first (100 is the lowest a user manager allows). memory.low
        # protects a cgroup only as far as its parents are protected, so they
        # get it too (below).
        MemoryLow = mib s.memoryLow;
        OOMScoreAdjust = 100;
      };
    }) servers;

    # The same unit in every user's manager, bounded by the manager's own.
    systemd.user.slices.app = {
      overrideStrategy = "asDropin";
      sliceConfig.MemoryLow = "infinity";
    };

    networking.firewall.interfaces."tailscale0".allowedTCPPorts = ports;
    my.homelab.ports = ports;

    # No server's user can take another's T3 port or a service's port while
    # it restarts and collect what is sent to it. ovis runs the agent's code
    # outside the agent's slice, so it is kept off the other T3 ports too.
    # Accepted: other loopback ports, and Nix builds.
    systemd.slices = lib.mkMerge (
      [
        {
          # The rest of each server's memory.low chain: user.slice for all of
          # them, and each user's slice and manager.
          user = {
            overrideStrategy = "asDropin";
            sliceConfig.MemoryLow = mib (lib.foldl' (a: s: a + s.memoryLow) 0 (lib.attrValues servers));
          };
        }
      ]
      ++ lib.mapAttrsToList (_: s: {
        "user-${toString config.users.users.${s.user}.uid}" = {
          overrideStrategy = "asDropin";
          sliceConfig = {
            SocketBindDeny = tcp (lib.remove s.port servicePorts);
            MemoryLow = mib s.memoryLow;
          };
        };
      }) servers
    );
    systemd.services = lib.mkMerge (
      [ { ovis.serviceConfig.SocketBindDeny = tcp (lib.remove servers.t3code.port ports); } ]
      ++ lib.mapAttrsToList (_: s: {
        "user@${toString config.users.users.${s.user}.uid}" = {
          overrideStrategy = "asDropin";
          serviceConfig.MemoryLow = mib s.memoryLow;
        };
      }) servers
    );
  };
}
