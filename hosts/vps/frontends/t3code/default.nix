# T3 Code's server, a front end to the agents in ../../agents.nix. Its desktop
# app on framework, its web client or its phone app pair with it and start
# Claude and Codex here as the agent user, in a chat UI rather than terminals.
#
# To pair: as the agent user, `t3 pair` prints a link and QR code; add it in
# T3 under Add environment. A link holds a one-time token, valid 5 minutes, for
# a session as this user, with its GitHub tokens. `t3 auth session list` and
# `t3 auth session revoke <id>` manage paired devices.
#
# This unit is the T3 install: don't use `t3 up`, `service`, `install` or
# `update`, which set up a second, unmanaged one, or `t3 connect`, which makes
# it reachable through T3's relay from outside the tailnet.
#
# Claude accounts: T3 runs plain `claude`. Point its Claude provider's home at
# one of the ~/.claude-* folders; ~/.claude has no login.
{
  config,
  lib,
  pkgs,
  agentUser,
  ...
}:
let
  # Without the bundled claude-code and codex on its PATH, so the agents it
  # starts are the wrappers from agentUser.path, with our skills, plugins and
  # MCP servers.
  t3code = pkgs.llm-agents.t3code.override { providerPackages = [ ]; };
  port = 3773;
  # The tailnet address nginx listens on (configuration.nix).
  address = lib.head config.services.nginx.defaultListenAddresses;
in
{
  # For `t3 pair` and `t3 auth`.
  users.users.${agentUser.name}.packages = [ t3code ];

  my.programs.agents.frontends.t3code.instructions =
    "you are in T3 Code. Start and coordinate agents through the `t3-code` MCP tools.";

  systemd.user.services.t3code = {
    description = "T3 Code server";
    unitConfig.ConditionUser = agentUser.name;
    wantedBy = [ "default.target" ];
    inherit (agentUser) path;
    environment = {
      # T3's default; set so the agents it starts inherit it, which is how the
      # wrappers detect T3 (modules/nixos/agents/frontends).
      T3CODE_HOME = "%h/.t3";
      T3CODE_TELEMETRY_ENABLED = "0";
    };
    serviceConfig = {
      # Bound to a non-loopback address, T3 admits only paired devices. Unlike
      # Orca it can't skip pairing at startup: each start logs a fresh link to
      # the journal, which the agent user can read.
      ExecStart = "${lib.getExe t3code} serve --host ${address} --port ${toString port}";
      Restart = "always";
      RestartSec = "5s";
    };
  };

  networking.firewall.interfaces."tailscale0".allowedTCPPorts = [ port ];
  my.homelab.ports = [ port ];
}
