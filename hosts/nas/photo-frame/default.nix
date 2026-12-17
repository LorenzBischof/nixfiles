# Pictures for the e-paper photo frame (esp32-photoframe in URL mode): one
# Immich favourite per request, scaled to the panel; the frame dithers it. The
# frame is on the LAN and cannot join the tailnet, so this is the one vhost
# nginx also serves there, on its own port and behind a bearer token.
{
  config,
  pkgs,
  ...
}:
let
  port = 7841;
  lanPort = 8081;
  python = pkgs.python3.withPackages (p: [
    p.pillow
  ]);
in
{
  systemd.services.photo-frame = {
    description = "Immich favourites for the e-paper photo frame";
    wantedBy = [ "multi-user.target" ];
    after = [ "immich-server.service" ];
    environment = {
      IMMICH_URL = "http://localhost:${toString config.services.immich.port}";
      PORT = toString port;
    };
    serviceConfig = {
      ExecStart = "${python}/bin/python3 -B ${./server.py}";
      Restart = "on-failure";
      RestartSec = "5s";
      # The Immich key may only read and view assets (asset.read, asset.view).
      LoadCredential = [
        "immich-api-key:${config.age.secrets.photo-frame-immich-key.path}"
        "frame-token:${config.age.secrets.photo-frame-token.path}"
      ];
      # Which favourites were shown in the current round.
      StateDirectory = "photo-frame";
      DynamicUser = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      NoNewPrivileges = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
      ];
      RestrictNamespaces = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [ "@system-service" ];
    };
  };

  # Plain HTTP: the frame checks a certificate against the URL's host name, and
  # no name resolves to the NAS's LAN address. Anyone on the LAN can see the
  # pictures and the token (the user's choice).
  services.nginx.virtualHosts.photo-frame = {
    listen = [
      {
        addr = "0.0.0.0";
        port = lanPort;
      }
    ];
    locations."= /frame.jpg".proxyPass = "http://127.0.0.1:${toString port}";
    locations."/".return = 404;
  };
  networking.firewall.allowedTCPPorts = [ lanPort ];

  my.homelab.ports = [
    port
    lanPort
  ];
}
