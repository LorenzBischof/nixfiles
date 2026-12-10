# Beads (`bd`) as the agents' tracker for tasks and open questions, with
# upstream's Claude Code and Codex plugin (its SessionStart hook runs
# `bd prime`).
#
# Every task lives in one private repo of its own, cloned to ~/beads-tasks,
# rather than in the repos the work is about: upstream's pattern for planning
# privately about public repos. `bd` syncs it through that repo's
# refs/dolt/data with `bd dolt pull` and `push`; a new machine clones it and
# runs `bd bootstrap` there. How agents use it is the repo's own
# .beads/PRIME.md, which replaces bd prime's default text.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  agents = config.my.programs.agents;

  bd = pkgs.writeShellApplication {
    name = "bd";
    text = ''
      # Always the tracker: any other workspace would be one in a work repo.
      export BEADS_DIR="$HOME/beads-tasks/.beads"
      # Anonymous command-usage metrics, on by default.
      export BD_DISABLE_METRICS=1
      # bd warns on every call from a repo without beads.role; the role only
      # matters for routing, which the one workspace above doesn't use.
      n=''${GIT_CONFIG_COUNT:-0}
      [[ $n =~ ^[0-9]+$ ]] || n=0
      export "GIT_CONFIG_KEY_$n=beads.role" "GIT_CONFIG_VALUE_$n=maintainer"
      export GIT_CONFIG_COUNT=$((n + 1))

      # Refused: what would set up Beads in the current repo or point the
      # tracker somewhere new, as `bd init` there makes that repo's (mostly
      # public) origin the sync remote; and memories, which `bd prime` would
      # replay into every later session on every machine.
      refuse() {
        echo "bd $*: refused here. The tracker is ~/beads-tasks; a new machine clones lorenzbischof-agents/beads-tasks there and runs \`bd bootstrap\`." >&2
        exit 1
      }
      case "''${1:-}" in
        init | setup | hooks | federation | sync | github | gitlab | jira | linear | notion | ado | remember | forget)
          refuse "$1"
          ;;
        doctor) [[ " $* " != *" --fix "* ]] || refuse "$@" ;;
        dolt) [[ "''${2:-}" != remote || "''${3:-}" == list ]] || refuse "$@" ;;
        config) [[ "''${2:-}" != set && "''${2:-}" != unset || "''${3:-}" != sync.* && "''${3:-}" != dolt.* ]] || refuse "$@" ;;
      esac
      exec ${lib.getExe pkgs.beads} "$@"
    '';
  };
in
{
  options.my.programs.agents.beads.enable =
    lib.mkEnableOption "Beads (bd) as the agents' task tracker, in ~/beads-tasks";

  config = lib.mkIf (agents.enable && agents.beads.enable) {
    environment.systemPackages = [ bd ];
    # Manifests for both harnesses, the hooks, and the beads skill.
    my.programs.agents.plugins.beads = "${pkgs.beads.src}/plugins/beads";
  };
}
