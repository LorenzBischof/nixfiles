{ pkgs, ... }:
{
  # For the T3 Code desktop app in home/default.nix: its local server reads
  # the same machine policy as the vps's.
  my.programs.t3code.enable = true;

  # A coordinator beside the vps's: voice mode talks to whichever is on
  # screen. Its watch-thread script needs the t3 CLI, which the desktop app
  # doesn't put in PATH.
  my.programs.coordinator.enable = true;
  # Task work belongs on the vps; framework runs only what needs its GPU,
  # screen or devices.
  my.programs.coordinator.taskMachine = "vps";
  environment.systemPackages = [
    (pkgs.llm-agents.t3code.override { providerPackages = [ ]; })
  ];

  my.programs.agents = {
    enable = true;
    codex.config = {
      sandbox_mode = "workspace-write";
      sandbox_workspace_write.network_access = true;
      approval_policy = "on-request";
      approvals_reviewer = "auto_review";
    };
  };
}
