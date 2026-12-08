{ pkgs, ... }:
{
  # For the T3 Code desktop app in home/default.nix: its local server reads
  # the same machine policy as the vps's.
  my.programs.t3code.enable = true;

  my.programs.agents = {
    enable = true;
    browser = pkgs.google-chrome;
    codex.config = {
      sandbox_mode = "workspace-write";
      sandbox_workspace_write.network_access = true;
      approval_policy = "on-request";
      approvals_reviewer = "auto_review";
    };
  };
}
