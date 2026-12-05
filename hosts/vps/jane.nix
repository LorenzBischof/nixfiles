# Jane's assistant: an account of her own with a T3 server of her own, paired
# with `t3 pair` as jane. Pair the app, not a browser (see ./t3code). Her
# agents use the shared Claude and Codex wrappers, with her own login and
# Basic Memory in her home.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  port = 3774;
  uid = 1002;
  t3code = pkgs.llm-agents.t3code.override { providerPackages = [ ]; };
  address = lib.head config.services.nginx.defaultListenAddresses;
  # The TCP ports the firewall opens or my.services declares, but `own`.
  fw = config.networking.firewall;
  deny =
    own:
    map (p: "tcp:${toString p}") (
      lib.subtractLists [ own ] (
        lib.unique (
          fw.allowedTCPPorts
          ++ lib.concatMap (i: i.allowedTCPPorts) (lib.attrValues fw.interfaces)
          ++ lib.concatMap (s: s.ports or [ ]) (lib.attrValues config.my.services)
        )
      )
    );
in
{
  users.users.jane = {
    inherit uid;
    isNormalUser = true;
    description = "Jane personal assistant";
    linger = true;
    openssh.authorizedKeys.keys = config.users.users.lbischof.openssh.authorizedKeys.keys;
    packages = [ t3code ];
  };

  systemd.user.services.t3code-jane = {
    description = "Jane's T3 Code server";
    wantedBy = [ "default.target" ];
    unitConfig.ConditionUser = "jane";
    restartIfChanged = false;
    path = [
      "/run/wrappers"
      "/etc/profiles/per-user/jane"
      "/run/current-system/sw"
    ];
    serviceConfig = {
      ExecStart = "${lib.getExe t3code} serve --host ${address} --port ${toString port}";
      Restart = "always";
      RestartSec = "5s";
      # So the agent can't plant fixed paths (/tmp/claude-UID, …) for the
      # tools it starts.
      PrivateTmp = true;
      # Pairing details, kept out of the journal the agent reads: mint them
      # with `t3 pair`.
      StandardOutput = "null";
      StandardError = "append:%h/.t3-errors.log";
    };
  };

  networking.firewall.interfaces.tailscale0.allowedTCPPorts = [ port ];
  my.homelab.ports = [ port ];

  my.services.galaxus-mcp.users = [ "jane" ];
  my.services.cooklang-mcp.users = [ "jane" ];

  # Neither account can take the other's T3 port or a service's port while
  # it restarts and collect what is sent to it; nor jane the agent's display.
  # ovis runs agent code outside the agent's slice. Accepted: other loopback
  # ports, and Nix builds.
  systemd.slices."user-${toString config.users.users.agent.uid}".sliceConfig.SocketBindDeny =
    deny 3773; # ./t3code
  systemd.services.ovis.serviceConfig.SocketBindDeny = [ "tcp:${toString port}" ];
  systemd.slices."user-${toString uid}" = {
    overrideStrategy = "asDropin";
    sliceConfig = {
      SocketBindDeny = deny port ++ [ "tcp:6099" ];
      # The agent's slice leaves room for it (agents.nix).
      MemoryHigh = "3G";
      MemoryMax = "4G";
      TasksMax = 4096;
      CPUWeight = 20;
      IOWeight = 20;
    };
  };
}
