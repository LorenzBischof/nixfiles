{ pkgs, ... }:
{
  # For the T3 Code desktop app in home/default.nix: its local server reads
  # the same machine policy as the vps's.
  my.programs.t3code.enable = true;

  my.programs.agents = {
    enable = true;
    browser = pkgs.google-chrome;
    # The tasks the agents on vps keep, once ~/beads-tasks is a clone of the
    # private lorenzbischof-agents/beads-tasks with `bd bootstrap` run in it.
    beads.enable = true;
    codex.config = {
      sandbox_mode = "workspace-write";
      sandbox_workspace_write = {
        network_access = true;
        # Beads' embedded database, which even a read locks.
        writable_roots = [ "/home/lbischof/beads-tasks" ];
      };
      approval_policy = "on-request";
      approvals_reviewer = "auto_review";
    };
  };
}
