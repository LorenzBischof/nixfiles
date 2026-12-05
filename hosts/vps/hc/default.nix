# herdr-core (`hc`) for the agent user: the terminals agents run in, the
# phone's way to them (ovis's web UI and the Herdr app), the helper roles as
# hc templates. Which skills agents in hc terminals get is in
# modules/nixos/agents.
{
  config,
  pkgs,
  ...
}:
let
  domain = config.my.homelab.domain;
  llmAgents = pkgs.llm-agents;
  user = "agent";
  inherit (config.users.users.${user}) uid group;

  # Coding agents driven from a phone over the tailnet, through ovis's web UI.
  # It runs on herdr-core (`hc`) rather than herdr's own TUI server: hc keeps
  # each terminal in a "holder" user service of its own, apart from the core,
  # so a core restart or upgrade leaves the agents running, and it starts those
  # units itself through systemd-run. herdr's server instead holds every pane
  # in its one process, and under a systemd unit its upgrade path kills them
  # all - https://github.com/herdrdev/herdr/issues/4972.
  ovis = llmAgents.ovis.override {
    runtime = "herdr-core";
    # TODO: chat mode shows no prompt cache state. The patch reads until
    # when the Claude prompt cache stays warm from the transcript, beside the
    # context ring it already reads there, and shows that time next to the ring,
    # or a warning once the cache has gone cold.
    # No upstream issue or PR (none on devswha/ovis as of 2026-12). Drop once
    # ovis shows the cache state itself.
    ovis-unwrapped = llmAgents.ovis.unwrapped.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [
        ./ovis-cache-mark.patch
      ];
    });
  };
  port = 7317;
in
{
  users.users.${user} = {
    # For `hc attach`; and the Herdr phone app, which reaches hc over SSH
    # (`hc connect`).
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBH8bxoqLrAa1VDpuTVGVrMpqAFxhj3WtvuaktzrHYRL herdr-mobile"
    ];
    packages = [
      ovis
      # On PATH as well as inside the ovis wrapper, for `hc attach` over SSH.
      llmAgents.herdr-core
    ];
  };

  # A system service running as the agent, so my.services lets only nginx
  # reach its port; it reaches hc's sockets and user manager as the agents do.
  # hc starts its server and terminals through `systemd-run --user`, so they
  # stay in user.slice, but what ovis runs itself (CLI sign-ins, git) runs
  # here. Its egress is the agent's all the same: anything it starts through
  # the user manager has the agent's network, so my.services can't hold it to
  # its loopback targets.
  systemd.services.ovis = {
    description = "ovis web UI for herdr-core terminals";
    wantedBy = [ "multi-user.target" ];
    requires = [ "user@${toString uid}.service" ];
    after = [ "user@${toString uid}.service" ];
    # systemd-run for hc, and the tools its terminals inherit. Profiles rather
    # than store paths, so package bumps reach new terminals without touching
    # the unit.
    path = [
      "/etc/profiles/per-user/${user}"
      "/run/current-system/sw"
    ];
    environment = {
      # Loopback only; nginx below is the one way in.
      HOST = "127.0.0.1";
      PORT = toString port;
      OVIS_TELEMETRY = "0";
      # No account.ovis.sh sign-in, so no relay or hosted app on top of the
      # tailnet. The relay is off by default as well.
      OVIS_ACCOUNT_SERVICE_URL = "off";
      XDG_RUNTIME_DIR = "/run/user/${toString uid}";
      DBUS_SESSION_BUS_ADDRESS = "unix:path=/run/user/${toString uid}/bus";
    };
    serviceConfig = {
      User = user;
      Group = group;
      # OVIS_TOKEN. Without it every process on this host is loopback to ovis
      # and gets in unpaired - galaxus-mcp, cook-server and nginx included.
      EnvironmentFile = config.age.secrets.ovis-token.path;
      ExecStart = "${ovis}/bin/ovis";
      # The terminals live in hc's units, so restarting this costs nothing.
      Restart = "always";
      RestartSec = "5s";
    };
  };

  # The phone's way in. No listen address of its own, so it answers only on
  # the tailnet address from configuration.nix. recommendedProxySettings adds
  # the forwarding headers by which ovis tells a proxied request from a local
  # one, so it asks for the token or a paired device.
  services.nginx.virtualHosts."ovis.${domain}" = {
    forceSSL = true;
    useACMEHost = domain;
    locations."/" = {
      proxyPass = "http://127.0.0.1:${toString port}";
      proxyWebsockets = true;
      # Live updates are SSE and must not be buffered.
      extraConfig = "proxy_buffering off;";
    };
  };

  my.services.ovis = {
    ports = [ port ];
    clients = [ "nginx" ];
    # The CLI sign-ins it runs itself.
    internet = true;
  };

  # The helper roles as hc templates (`hc run bug-reviewer "…"`), linked one by
  # one so the folder stays writable for templates still being tried out.
  # Agents outside hc read them as briefs.
  systemd.tmpfiles.rules = [
    "d /home/${user}/.config/herdr-core 0755 ${user} ${group} -"
    "d /home/${user}/.config/herdr-core/templates 0755 ${user} ${group} -"
  ]
  ++ map (
    file: "L+ /home/${user}/.config/herdr-core/templates/${file} - - - - ${./templates}/${file}"
  ) (builtins.attrNames (builtins.readDir ./templates));
}
