{ lib, pkgs, ... }:
let
  computerUse = pkgs.callPackage ../../../packages/computer-use-linux.nix { };
  desktopMcp = pkgs.writeShellApplication {
    name = "computer-use-linux-mcp";
    text = ''
      # Ask the running KeePassXC instance to lock before serving desktop tools.
      QT_QPA_PLATFORM=offscreen AT_SPI_BUS_ADDRESS=unix:path=/dev/null \
        ${lib.getExe' pkgs.coreutils "timeout"} --kill-after=2s 10s ${lib.getExe pkgs.keepassxc} --lock >&2
      exec ${lib.getExe computerUse} mcp
    '';
  };
in
{
  # For the T3 Code desktop app in home/default.nix: its local server reads
  # the same machine policy as the vps's.
  my.programs.t3code.enable = true;

  # Sway pointer input uses the kernel uinput device.
  hardware.uinput.enable = true;
  users.users.lbischof.extraGroups = [ "uinput" ];

  my.programs.agents = {
    enable = true;
    browser = pkgs.google-chrome;
    # If a Chromium or Electron app exposes no tree, restart it with
    # --force-renderer-accessibility or ACCESSIBILITY_ENABLED=1.
    mcpServers.computer-use-linux = {
      command = lib.getExe desktopMcp;
    };
    codex.mcpServers.computer-use-linux = {
      env_vars = [
        "DBUS_SESSION_BUS_ADDRESS"
        "DISPLAY"
        "GIO_EXTRA_MODULES"
        "SWAYSOCK"
        "WAYLAND_DISPLAY"
        "XDG_CURRENT_DESKTOP"
        "XDG_DATA_DIRS"
        "XDG_RUNTIME_DIR"
        "XDG_SESSION_TYPE"
      ];
    };
    codex.config = {
      sandbox_mode = "workspace-write";
      sandbox_workspace_write.network_access = true;
      approval_policy = "on-request";
      approvals_reviewer = "auto_review";
    };
  };
}
