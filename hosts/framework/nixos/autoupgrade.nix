{
  pkgs,
  lib,
  config,
  ...
}:

{
  # The bar shows where the upgrade stands (quickshell's AutoUpgrade.qml), so
  # checking often stays quiet; only a finished upgrade notifies.
  my.system.autoUpgrade = {
    enable = true;
    dates = "*:0/10";
    flake = "github:LorenzBischof/nixfiles";
  };

  # The bar's upgrade dropdown starts the unit from the session, where no
  # polkit agent runs to ask for a password. Only start, only this unit, and
  # only from the seat's active session: the unit builds main of the
  # configured flake and takes nothing from the caller, so this is no more
  # than the timer already does.
  security.polkit.extraConfig = lib.mkIf config.my.system.autoUpgrade.enabled ''
    polkit.addRule(function(action, subject) {
      if (action.id == "org.freedesktop.systemd1.manage-units"
          && action.lookup("unit") == "nixos-upgrade.service"
          && action.lookup("verb") == "start"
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
        ${pkgs.libnotify}/bin/notify-send "Auto upgrade success"
      '';
    };
  };
}
