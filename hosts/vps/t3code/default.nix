# T3 Code's server, a chat front end to the agents in ./agents.nix. Every
# device paired with it (`t3 pair` as the agent user) acts as the agent user.
# Pair the desktop or phone app rather than a browser: over plain HTTP the
# browser's session cookie would go to every port on this address.
#
# This unit is the T3 install: don't use `t3 up`, `service`, `install` or
# `update`, which set up a second, unmanaged one.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  user = "agent";
  # Without the bundled claude-code and codex on its PATH, so the agents it
  # starts are our wrappers, with their skills, plugins and MCP servers.
  t3code = pkgs.llm-agents.t3code.override { providerPackages = [ ]; };
  port = 3773;
  address = lib.head config.services.nginx.defaultListenAddresses;
in
{
  # For `t3 pair` and `t3 auth`.
  users.users.${user}.packages = [ t3code ];

  # With Connect off, `t3 connect` is refused and a stored link dropped.
  my.programs.t3code.enable = true;

  systemd.user.services.t3code = {
    description = "T3 Code server";
    unitConfig.ConditionUser = user;
    wantedBy = [ "default.target" ];
    # A restart stops every running agent turn and loses it, so a deploy
    # leaves the server running: a new version or policy takes effect on the
    # next `systemctl --user restart t3code` or reboot.
    restartIfChanged = false;
    # The tools its agents inherit. Profiles rather than store paths, so
    # package bumps reach new agents without touching the unit.
    path = [
      "/run/wrappers"
      "/etc/profiles/per-user/${user}"
      "/run/current-system/sw"
    ];
    serviceConfig = {
      # Off loopback, T3 admits only paired devices.
      ExecStart = "${lib.getExe t3code} serve --host ${address} --port ${toString port}";
      Restart = "always";
      RestartSec = "5s";
      # As Jane's (../jane.nix). Each start prints a one-time pairing link
      # (5 minutes), which every journal reader could use: drop it and mint
      # one with `t3 pair` instead.
      StandardOutput = "null";
      StandardError = "append:%h/.t3-errors.log";
      # So no other account can plant fixed paths (/tmp/claude-UID, …) for
      # the tools it starts.
      PrivateTmp = true;
    };
  };

  networking.firewall.interfaces."tailscale0".allowedTCPPorts = [ port ];
  my.homelab.ports = [ port ];
}
