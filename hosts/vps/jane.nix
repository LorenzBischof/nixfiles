# Jane's assistant: an account of her own with a T3 server of her own
# (./t3code), paired with `t3 pair` as jane. Her agents use the shared Claude
# and Codex wrappers, with her own login and Basic Memory in her home.
{
  config,
  ...
}:
let
  uid = 1002;
in
{
  users.users.jane = {
    inherit uid;
    isNormalUser = true;
    description = "Jane personal assistant";
    linger = true;
    openssh.authorizedKeys.keys = config.users.users.lbischof.openssh.authorizedKeys.keys;
  };

  # Her own Basic Memory server, on her graph and reachable only by her.
  my.programs.agents.basicMemory.serverPorts.jane = 3004;

  my.services.galaxus-mcp.users = [ "jane" ];
  my.services.cooklang-mcp.users = [ "jane" ];

  systemd.slices."user-${toString uid}".sliceConfig = {
    # The agent's slice leaves room for it (agents.nix).
    MemoryHigh = "3G";
    MemoryMax = "4G";
    TasksMax = 4096;
    CPUWeight = 20;
    IOWeight = 20;
  };
}
