{
  config,
  lib,
  pkgs,
  secrets,
  ...
}:
let
  domain = config.my.homelab.domain;
  mediaDir = "${config.services.home-assistant.configDir}/media";
in
{
  systemd.tmpfiles.settings."10-homeassistant".${mediaDir}.d = {
    user = "hass";
    group = "hass";
  };
  services.home-assistant = {
    enable = true;
    extraComponents = [
      "backup"
      "webhook"
      # Recommended for fast zlib compression
      # https://www.home-assistant.io/integrations/isal
      "isal"
      "esphome"
      "sonos"
      "mcp_server"
      "homekit_controller"
      "zha"
      "lifx"
    ];
    config = {
      # The following is a subset of default_config
      # https://www.home-assistant.io/integrations/default_config/
      dhcp = { };
      history = { };
      homeassistant_alerts = { };
      logbook = { };
      media_source = { };
      mobile_app = { };
      ssdp = { };
      usb = { };
      zeroconf = { };

      "automation ui" = "!include automations.yaml";
      "automation" = [
        (import ./zha-light-button.nix {
          button = "1bfa5b7ffa81c34a7c4a9d89f8676af1";
          light = "light.eingang";
        })
        (import ./zha-light-button.nix {
          button = "e1e122811dd17a33220cd114443710a6";
          light = "light.kuche";
        })
        (import ./zha-light-button.nix {
          button = "e038f9f74dc4c2e727cd7b5bf507a4ff";
          light = "light.living_room";
        })
        (import ./zha-light-button.nix {
          button = "9e8989b727e66a27d6a11715bd438b19";
          light = "light.schlafzimmer";
        })

        {
          id = "light_kitchen_child";
          alias = "Light kitchen child";
          triggers = [
            {
              platform = "event";
              event_type = "zha_event";
              event_data.device_id = "19e27eb1e55929b65509dfbcb238c3cf";
              event_data.command = "single";
            }
          ];
          actions = [
            {
              service = "light.toggle";
              data.entity_id = "light.kuche";
            }
          ];
        }

        {
          id = "light_livingroom_child";
          alias = "Light livingroom child";
          triggers = [
            {
              platform = "event";
              event_type = "zha_event";
              event_data.device_id = "af7e099abfd813adda3107f88fff9064";
              event_data.args.click_type = "single";
            }
          ];
          actions = [
            {
              service = "light.toggle";
              data.entity_id = "light.living_room";
            }
          ];
        }

        {
          id = "music_button_next";
          alias = "Music button next track";
          mode = "queued";
          triggers = [
            {
              platform = "event";
              event_type = "zha_event";
              event_data.device_id = "fd63c223923f8ebdfbe6e31755dc5514";
              event_data.command = "single";
            }
          ];
          # Only while a music tag plays: the audiobook tags play single files,
          # which have no next track. Titles as in the tags' automations.
          conditions = [
            {
              condition = "state";
              entity_id = "media_player.living_room";
              state = "playing";
            }
            "{{ state_attr('media_player.living_room', 'media_playlist') in ['Herbstlieder für Kinder'] }}"
          ];
          actions = [
            {
              service = "media_player.media_next_track";
              data.entity_id = "media_player.living_room";
            }
          ];
        }
      ];
      homeassistant.media_dirs.media = mediaDir;
    };
    blueprints.automation = [
      ./nfc-media.yaml
    ];
    lovelaceConfig.views = [
      {
        title = "Home";
        sections = [
          {
            type = "grid";
            cards = [
              {
                type = "heading";
                heading = "Lights";
                heading_style = "title";
              }
              {
                type = "tile";
                entity = "light.living_room";
              }
              {
                type = "tile";
                entity = "light.schlafzimmer";
              }
              {
                type = "tile";
                entity = "light.kuche";
              }
              {
                type = "tile";
                entity = "light.eingang";
              }
            ];
          }
        ];
      }
    ];
  };

  services.esphome = {
    enable = true;
    enableUnixSocket = true;
    # Defaults to 0.0.0.0.
    remoteBuildAddress = "127.0.0.1";
  };

  systemd.services.nginx.serviceConfig.SupplementaryGroups = [ "esphome" ];
  # Its dashboard is on a unix socket, its remote build server for itself
  # alone. It flashes devices on the LAN and downloads toolchains.
  my.services.esphome = {
    ports = [ config.services.esphome.remoteBuildPort ];
    egress = {
      internet = true;
      lan = true;
    };
  };
  # The dashboard creates its socket by the umask, and the module's 0077 shuts
  # nginx out. Opening only the socket keeps the umask for the state files.
  systemd.services.esphome.serviceConfig.ExecStartPost =
    pkgs.writeShellScript "esphome-socket-mode" ''
      until [ -S /run/esphome/esphome.sock ]; do sleep 0.1; done
      chmod 0660 /run/esphome/esphome.sock
    '';

  # The dashboard has no login of its own, and it holds the devices' keys.
  services.nginx.virtualHosts."esphome.${domain}" = {
    forceSSL = true;
    useACMEHost = domain;
    enableAuthelia = true;
    locations."/" = {
      enableAuthelia = true;
      proxyPass = "http://unix:/run/esphome/esphome.sock";
      proxyWebsockets = true;
    };
  };

  services.nginx.virtualHosts."homeassistant.${domain}" = {
    forceSSL = true;
    useACMEHost = domain;
    extraConfig = ''
      proxy_buffering off;
    '';
    locations."/" = {
      proxyPass = "http://localhost:8123";
      proxyWebsockets = true;
    };
  };

  my.services.home-assistant = {
    ports = [ 8123 ];
    ingress.from = [ "nginx" ];
    # Devices on the LAN, Sonos fetching media from it, cloud integrations.
    egress = {
      internet = true;
      lan = true;
    };
  };

  # Required by Lifx
  networking.firewall.allowedUDPPorts = [ 56700 ];

  # Required by Sonos
  networking.firewall.allowedTCPPorts = [
    1400 # Sonos event callbacks
    8123 # Home Assistant (LAN access for fetching media by Sonos)
  ];

  # Required by Homekit
  services.avahi = {
    enable = true;
    nssmdns4 = true;
  };
}
