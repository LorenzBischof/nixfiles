# An always-on T3 server (modules/nixos/t3code.nix) for what only this laptop
# has, reachable from the phone over the tailnet. Start it after the first
# deploy with `systemctl --user start t3code`; pair a device with
# `T3CODE_HOME=~/.t3-server t3 pair`.
#
# It runs as lbischof, with his full access: his home, browser profiles,
# keyring and desktop session. Every paired device acts as him, so pair only
# devices that may.
#
# Its state is its own: the desktop app's local server owns ~/.t3, and only one
# server can own a state directory.
#
# It is reachable only while the laptop is awake: suspend freezes it, and a
# turn running then likely fails on resume.
{ tailscaleIp, ... }:
{
  # Running from boot, not only while he is logged in. His other user
  # services that start with default.target, such as flm, do too.
  users.users.lbischof.linger = true;

  my.programs.t3code = {
    address = tailscaleIp;
    servers.t3code = {
      user = "lbischof";
      port = 3773;
      confine = false;
    };
  };

  systemd.user.services.t3code.environment = {
    # Its agents inherit it, so the t3 they run talks to this server too.
    T3CODE_HOME = "%h/.t3-server";
    # It starts before sway, so its user manager has no display yet. Sway's
    # sockets as its first session names them, for the apps and browsers its
    # agents start. The keyring is unlocked only once he logs in with his
    # password.
    WAYLAND_DISPLAY = "wayland-1";
    DISPLAY = ":0";
  };
}
