{ config, lib, ... }:
let
  cfg = config.my.programs.coordinator;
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
    # The coordinator project's folder: every thread in it, Claude or Codex,
    # hands work to other threads, answering a spoken message (voice mode
    # ends each with "[spoken]") in short spoken sentences and a typed one
    # normally. CLAUDE.md is the same file as AGENTS.md rather than an
    # @AGENTS.md import, which would resolve next to the link's target in
    # /nix/store and load nothing. Outside the home directory, so Claude
    # doesn't load the vps's ~/CLAUDE.md for task threads into it as a
    # parent's; Codex still reads ~/.codex/AGENTS.md everywhere.
    #
    # TODO: The instructions launch task threads with t3_thread_launch and
    # wait on each in a delegate_task child in this project, because T3's
    # delegate_task refuses a local child in another project (the
    # coordinator project holds no code), and a launched thread never wakes
    # its launcher: only delegate_task children do.
    # https://github.com/pingdotgg/t3code/issues/30329, still open on T3
    # Code 0.1.12 as of 2026-12. Drop the background wait and switch the
    # instructions to delegate_task with target.projectId once T3 ships
    # https://github.com/pingdotgg/t3code/pull/28859.
    environment.etc."${cfg.project}/AGENTS.md".source = ./coordinator.md;
    environment.etc."${cfg.project}/CLAUDE.md".source = ./coordinator.md;
  };
}
