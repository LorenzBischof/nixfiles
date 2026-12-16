{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.my.programs.coordinator;
  watchPath = "${cfg.project}/watch-thread";
  instructions = pkgs.writeText "coordinator.md" (
    builtins.replaceStrings
      [ "@command@" "@spoken@" ]
      [ "/etc/${watchPath}" (builtins.readFile ../../home/ai/spoken.md) ]
      (builtins.readFile ./coordinator.md)
  );
in
{
  options.my.programs.coordinator = {
    enable = lib.mkEnableOption ''
      a T3 project whose threads coordinate task threads in other projects,
      talked to by typing or through auto-dictate's voice mode
    '';
    project = lib.mkOption {
      type = lib.types.str;
      default = "coordinator";
      description = ''
        The coordinator project's title in T3, which voice mode finds its
        threads by. Its folder, /etc/<project>, gets the coordinator's
        instructions. Add the folder to T3 as a project of that title.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # The coordinator project's folder: both harnesses use the same
    # instructions. CLAUDE.md is the same file as AGENTS.md rather than an
    # @AGENTS.md import, which would resolve next to the link's target in
    # /nix/store and load nothing. Outside the home directory, so Claude
    # doesn't load the vps's ~/CLAUDE.md for task threads into it as a
    # parent's; Codex still reads ~/.codex/AGENTS.md everywhere.
    #
    # TODO: T3 0.1.12 (2026-12) has no launcher notification for top-level
    # threads. Drop the watcher when T3 can notify the launching thread.
    # https://github.com/pingdotgg/t3code/issues/39353
    environment.etc."${cfg.project}/AGENTS.md".source = instructions;
    environment.etc."${cfg.project}/CLAUDE.md".source = instructions;
    environment.etc."${watchPath}" = {
      source = pkgs.writeScript "coordinator-watch-thread" ''
        #!${pkgs.python3}/bin/python3
        ${builtins.readFile ./watch-thread.py}
      '';
    };
    # Bare deny rules remove tools from Claude's context in this project.
    environment.etc."${cfg.project}/.claude/settings.json".text = builtins.toJSON {
      permissions.deny = [ "Artifact" ];
    };
  };
}
