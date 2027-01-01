# T3 Code's machine policy, which its settings can't override: Connect (its
# relay, which makes a server reachable from outside the tailnet), telemetry
# and self-updates off. Both the server and the desktop app's local server
# read it at start.
{ config, lib, ... }:
{
  options.my.programs.t3code.enable = lib.mkEnableOption "T3 Code's machine policy";

  config = lib.mkIf config.my.programs.t3code.enable {
    environment.etc."t3code/policy.json".text = builtins.toJSON {
      schemaVersion = 1;
      organization = "nixfiles";
      limits = {
        connect = false;
        telemetry = false;
        updates.mode = "off";
      };
      # Defaults, not locks: a project can still override them in Settings.
      settings = {
        # The default, "static", names worktree branches t3/<slug>. "semantic"
        # has the branch-name model pick a type prefix (feat/, fix/, chore/…).
        branchNamingMode = {
          value = "semantic";
          locked = false;
        };
        autoResumeLimitedThreads = {
          value = true;
          locked = false;
        };
      };
    };
  };
}
