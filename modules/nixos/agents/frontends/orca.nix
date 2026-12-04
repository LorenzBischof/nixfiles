# Orca: its desktop app, or its runtime on another host that the app pairs
# with, starts agents in its terminals.
{ pkgs, ... }:
{
  my.programs.agents.frontends.orca = {
    detect = "ORCA_TERMINAL_HANDLE";
    # Orca's own skills are stubs that load the version-matched guide from
    # the orca executable at runtime. `skills install` writes them the way the
    # app's "Update skills" does, without a network or a running Orca.
    skills = [
      (pkgs.runCommand "orca-skills" { nativeBuildInputs = [ pkgs.llm-agents.orca ]; } ''
        export HOME=$TMPDIR
        orca skills install --skill orca-cli --skill orchestration --agent universal
        mkdir -p $out/share/skills
        cp -r $HOME/.agents/skills $out/share/skills/orca
      '')
    ];
  };
}
