{
  config,
  pkgs,
  secrets,
  ...
}:
let
  domain = config.my.homelab.domain;
  # `recipes.${domain}` is already Mealie on nas, so the browser UI gets its own
  # name rather than colliding with it.
  uiDomain = "cook.${domain}";

  stateDir = "/var/lib/cooklang";
  collection = "${stateDir}/collection";

  mcpPort = 3001;
  uiPort = 9080;

  cooklang-mcp = pkgs.callPackage ../../packages/cooklang-mcp { };

  # A static user, deliberately not DynamicUser: `cook server` owns the
  # collection and the shopping list it keeps beside it, and a per-activation
  # UID would make that ownership unusable.
  user = "cooklang";
in
{
  users.users.${user} = {
    isSystemUser = true;
    group = user;
    home = stateDir;
  };
  users.groups.${user} = { };

  systemd.tmpfiles.rules = [
    "d ${stateDir} 0750 ${user} ${user} -"
    "d ${collection} 0750 ${user} ${user} -"
    "d ${collection}/config 0750 ${user} ${user} -"
  ];

  # The recipe collection, and the only thing that touches it. Both the browser
  # UI and the MCP server below are clients of this one process, so they always
  # see the same recipes, the same pantry and the same shopping list.
  #
  # It has no authentication of its own, which is why its vhost never gains a
  # public listen address.
  systemd.services.cook-server = {
    description = "Cooklang recipe server";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    # CookCLI discovers the pantry at startup and disables editing if absent.
    # An empty TOML file enables it; keep the inventory writable and intact.
    preStart = ''
      if [ ! -e config/pantry.conf ]; then
        touch config/pantry.conf
      fi
    '';
    serviceConfig = {
      # Since 0.38 the server 403s any Host that is not localhost or an IP, so
      # the proxied name has to be named here or the whole UI is refused.
      ExecStart = "${pkgs.cook-cli}/bin/cook server --port ${toString uiPort} --cors-origin https://${uiDomain} ${collection}";
      User = user;
      Group = user;
      WorkingDirectory = collection;
      Restart = "on-failure";
      RestartSec = "5s";

      ReadWritePaths = [ collection ];
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      NoNewPrivileges = true;
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
      ];
      RestrictNamespaces = true;
      LockPersonality = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [ "@system-service" ];
    };
  };

  systemd.services.cooklang-mcp = {
    description = "Cooklang MCP server";
    wantedBy = [ "multi-user.target" ];
    after = [
      "network.target"
      "cook-server.service"
    ];
    # Every tool but `fetch_recipe` is a call to cook-server; without it the
    # server answers, but answers nothing but errors.
    wants = [ "cook-server.service" ];
    environment = {
      COOKLANG_SERVER_URL = "http://127.0.0.1:${toString uiPort}";
      COOKLANG_WEB_URL = "https://${uiDomain}";
      COOKLANG_MCP_TRANSPORT = "http";
      COOKLANG_MCP_PORT = toString mcpPort;
      # For the picture-upload link, which it cannot derive: it binds loopback
      # and never sees the name it is reached by. The public one, because the
      # thing uploading is an agent sandbox and not on the tailnet.
      COOKLANG_MCP_PUBLIC_URL = "https://mcp.${domain}/cooklang";
      # No token: it binds loopback only, and the bearer check lives in nginx
      # so it can apply to the public name alone - see mcp.nix.
    };
    serviceConfig = {
      ExecStart = "${cooklang-mcp}/bin/cooklang-mcp";
      Restart = "on-failure";
      RestartSec = "5s";

      # It reads and writes nothing on disk: the recipes reach it over HTTP
      # from cook-server, so it needs no identity of its own.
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

  # claude.ai's public MCP name - see mcp.nix. An exact match, so widening the
  # vhost later cannot publish anything else; because `proxyPass` carries a URI, nginx
  # replaces the matched path with the `/mcp` this server actually serves.
  #
  # Both locations in one definition: the attribute path holds an interpolated
  # name, and nix refuses a dynamic attribute defined twice in the same set.
  services.nginx.virtualHosts."mcp.${domain}".locations = {
    "= /cooklang" = {
      proxyPass = "http://127.0.0.1:${toString mcpPort}/mcp";
      # Streamable HTTP responses are SSE and must not be buffered.
      extraConfig = "proxy_buffering off;";
    };

    # Where a recipe's picture is uploaded: MCP cannot carry a file, so the
    # server hands out a signed link and whatever holds the photo PUTs it here
    # - see `pictures.py`. `^~` keeps the base64 token out of any regex match.
    "^~ /cooklang/picture/" = {
      proxyPass = "http://127.0.0.1:${toString mcpPort}/picture/";
      extraConfig = ''
        # The uploader has no bearer token - the signature is what stands in
        # for one. The vhost's allow/deny still applies, so an upload must come
        # from the agent egress range too, and it spends the same per-address
        # budget as a failed token.
        auth_request off;
        client_max_body_size 10m;
      '';
    };
  };

  # Tailnet only: no extra listen address.
  services.nginx.virtualHosts."${uiDomain}" = {
    forceSSL = true;
    useACMEHost = domain;
    locations."/" = {
      proxyPass = "http://127.0.0.1:${toString uiPort}";
      proxyWebsockets = true;
    };
  };

  # A git history for the collection, mirrored to a private remote. Both the
  # browser UI and the MCP server write recipes in place, with no undo of their
  # own, so a bad edit or a deletion is otherwise unrecoverable. Every change
  # becomes a commit and is pushed straight out - see git-backup.nix.
  my.services.gitBackup.cook = {
    inherit user;
    path = collection;
    remote = secrets.cooklang-git-remote;
    deployKey = config.age.secrets.cooklang-deploy-key.path;
  };

  my.services = {
    # The same clients as every MCP server here - see mcp.nix.
    cooklang-mcp = {
      ports = [ mcpPort ];
      clients = [
        "nginx"
        "open-webui"
      ];
      users = [ "agent" ];
      # fetch_recipe reads recipe pages off the web.
      internet = true;
    };
    # cook-server has no auth of its own: only nginx (the browser UI) and the
    # MCP server may connect to it. It reads the recipes from disk and needs
    # no network.
    cook-server = {
      ports = [ uiPort ];
      clients = [
        "nginx"
        "cooklang-mcp"
      ];
    };
  };
}
