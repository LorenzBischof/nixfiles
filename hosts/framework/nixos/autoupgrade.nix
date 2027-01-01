{
  pkgs,
  lib,
  config,
  ...
}:

{
  # The bar shows where the upgrade stands (quickshell's AutoUpgrade.qml), so
  # checking often stays quiet; only a finished upgrade notifies.
  # Staged with `boot`, which restarts nothing: a switch can take services
  # down mid-use, the network among them, so it runs only when asked for from
  # the bar's dropdown (nixos-upgrade-switch below). Otherwise the next boot
  # applies it.
  my.system.autoUpgrade = {
    enable = true;
    operation = "boot";
    dates = "*:0/10";
    flake = "github:LorenzBischof/nixfiles";
  };

  # The bar's upgrade dropdown starts the units, and stops and starts the
  # timer, from the session, where no polkit agent runs to ask for a password.
  # Only those, and only from the seat's active session -- which in practice
  # means any of the user's processes while they are logged in, agents
  # included. The upgrade builds main of the configured flake and the switch
  # activates the system profile; neither takes anything from the caller, so
  # starting one is no more than the timer, or the next boot, already does;
  # stopping the timer holds upgrades off, visibly in the bar, until the next
  # switch or boot starts it again.
  security.polkit.extraConfig = lib.mkIf config.my.system.autoUpgrade.enabled ''
    polkit.addRule(function(action, subject) {
      var unit = action.lookup("unit");
      var verb = action.lookup("verb");
      if (action.id == "org.freedesktop.systemd1.manage-units"
          && (((unit == "nixos-upgrade.service" || unit == "nixos-upgrade-switch.service") && verb == "start")
            || (unit == "nixos-upgrade.timer" && (verb == "start" || verb == "stop")))
          && subject.user == "lbischof"
          && subject.local && subject.active) {
        return polkit.Result.YES;
      }
    });
  '';

  systemd.services = lib.mkIf config.my.system.autoUpgrade.enabled {
    # ExecStartPost runs only after a real upgrade, never after a skip by the
    # check. --no-block and "-" so the notification can't hold up or fail it.
    nixos-upgrade.serviceConfig.ExecStartPost = "-${config.systemd.package}/bin/systemctl start --no-block notify-upgrade-success.service";
    "notify-upgrade-success" = {
      serviceConfig.User = "lbischof";
      # The variable %U does not seem to work
      environment.DBUS_SESSION_BUS_ADDRESS = "unix:path=/run/user/1000/bus";
      script = ''
        ${pkgs.libnotify}/bin/notify-send "Upgrade ready" "Switch from the bar's upgrade menu, or reboot."
      '';
    };

    # Activates the system profile, which is also what the next boot starts.
    # Not restarted by the switch it runs, as
    # nixos-upgrade isn't, or it would stop itself halfway.
    nixos-upgrade-switch = {
      description = "Switch to the staged NixOS generation";
      restartIfChanged = false;
      unitConfig.X-StopOnRemoval = false;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "/nix/var/nix/profiles/system/bin/switch-to-configuration switch";
      };
    };
  };
}
