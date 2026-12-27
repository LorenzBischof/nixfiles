{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.my.programs.coordinator;
  watchPath = "${cfg.project}/watch-thread";
  machine =
    if cfg.taskMachine == null then
      ''
        Start task threads on this machine. If a task needs another machine's
        desktop or hardware, tell the user to start it there.''
    else
      ''
        Start task threads on the machine linked as `${cfg.taskMachine}`. Get
        its `environmentId` from `t3_environment_links` and pass it to
        `t3_project_list`, `orchestrator_capabilities`, `t3_thread_launch`,
        the watcher and every later call about those threads, since its
        projects, provider instances and threads are its own. Start a thread on this machine instead only when the task needs
        this machine's own hardware or desktop, such as its GPU, screen,
        microphone or attached devices. If `${cfg.taskMachine}` can't be
        reached, say so and ask whether to start the thread here.'';
  instructions = pkgs.writeText "coordinator.md" (
    builtins.replaceStrings
      [ "@command@" "@spoken@" "@machine@" ]
      [ "/etc/${watchPath}" (builtins.readFile ../../home/ai/spoken.md) machine ]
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
    taskMachine = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "vps";
      description = ''
        The label of the linked T3 environment the coordinator starts task
        threads on, unless a task needs this machine's own hardware. Null
        starts them on this machine.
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
