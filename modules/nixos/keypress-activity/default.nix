{
  pkgs,
  config,
  lib,
  ...
}:

let
  cfg = config.my.services.keypress-activity;
  script = pkgs.writers.writePython3 "keypress-activity" {
    libraries = [ pkgs.python3Packages.evdev ];
  } (builtins.readFile ./keypress-activity.py);
in
{
  # my.services is one option (services.nix), so its entries are declared
  # through its type.
  options.my.services = lib.mkOption {
    type = lib.types.submodule {
      options.keypress-activity = {
        enable = lib.mkEnableOption "a token that changes when a physical key is pressed; see keypress-activity.py";
        file = lib.mkOption {
          type = lib.types.str;
          readOnly = true;
          default = "/run/keypress-activity/token";
          description = "The token, readable by the users group.";
        };
      };
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.keypress-activity = {
      description = "Publish that a physical key was pressed";
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        ExecStart = "${script} ${cfg.file}";
        Restart = "on-failure";

        # The only process with the input group, and it may only read: the
        # device cgroup refuses a read-write open, so it can't inject keys.
        # The group is the static users one rather than a dynamic one, so the
        # runtime directory is readable by people, but not other services.
        DynamicUser = true;
        Group = "users";
        SupplementaryGroups = [ "input" ];
        DevicePolicy = "closed";
        DeviceAllow = [ "char-input r" ];
        RuntimeDirectory = "keypress-activity";
        RuntimeDirectoryMode = "0750";

        CapabilityBoundingSet = "";
        NoNewPrivileges = true;
        PrivateNetwork = true;
        RestrictAddressFamilies = "none";
        IPAddressDeny = "any";
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        ProtectProc = "invisible";
        ProcSubset = "pid";
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = [
          "@system-service"
          "~@privileged @resources"
        ];
        UMask = "0027";
      };
    };
  };
}
