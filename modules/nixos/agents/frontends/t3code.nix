# T3 Code marks only Claude (CLAUDE_CODE_ENTRYPOINT, which a provider's
# settings can override), not Codex, so it is detected by T3CODE_HOME: the
# server's unit sets it (hosts/vps/frontends/t3code), the agents T3 starts
# inherit it, and T3 strips it from its terminals.
{
  my.programs.agents.frontends.t3code.detect = "T3CODE_HOME";
}
