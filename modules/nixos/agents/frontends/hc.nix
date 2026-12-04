# herdr-core (`hc`): ovis, the Herdr phone app and `hc run` start agents in
# its terminals.
{ pkgs, ... }:
{
  my.programs.agents.frontends.hc = {
    detect = "HC_TERMINAL_ID";
    # Last: hc starts its terminals through systemd-run, so they inherit no
    # other front end's variable, but an app started from an hc pane (Orca
    # from herdr-app on framework) inherits HC_TERMINAL_ID.
    order = 1000;
    skills = [ pkgs.llm-agents.herdr-core ];
  };
}
