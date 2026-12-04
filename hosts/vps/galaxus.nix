{
  config,
  pkgs,
  inputs,
  ...
}:
let
  domain = config.my.homelab.domain;

  mcpPort = 3002;

  galaxus-mcp = pkgs.callPackage ../../packages/galaxus-mcp { src = inputs.galaxus-mcp; };

  textfileDirectory = config.my.monitoring.client.textfileDirectory;
in
{
  # Product search on Galaxus/Digitec, for claude.ai. Read-only and
  # unauthenticated towards the shop: it replays the storefront's own persisted
  # GraphQL operations, so there is no account, no cart and no order data in
  # reach - the whole surface is public product data.
  systemd.services.galaxus-mcp = {
    description = "Galaxus MCP server";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    environment = {
      GALAXUS_MCP_TRANSPORT = "http";
      GALAXUS_MCP_PORT = toString mcpPort;
      # No token: it binds loopback only, and the bearer check lives in nginx
      # so it can apply to the public name alone - see mcp.nix.
      GALAXUS_PORTAL = "galaxus";
      # Product names and specification labels come back in this language.
      GALAXUS_LANGUAGE = "de";
    };
    serviceConfig = {
      ExecStart = "${galaxus-mcp}/bin/galaxus-mcp-http";
      Restart = "on-failure";
      RestartSec = "5s";

      # It reads and writes nothing on disk and holds no state between requests.
      DynamicUser = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      NoNewPrivileges = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      # Unlike cooklang-mcp, which only ever talks to 127.0.0.1, this resolves
      # www.galaxus.ch - and glibc's resolver probes the available address
      # families over netlink. Denying it makes name resolution degrade in ways
      # that are hard to read off the symptom, which is every tool failing.
      RestrictAddressFamilies = [
        "AF_UNIX"
        "AF_INET"
        "AF_INET6"
        "AF_NETLINK"
      ];
      RestrictNamespaces = true;
      LockPersonality = true;
      # No MemoryDenyWriteExecute, unlike cooklang-mcp: that one is Python, this
      # one is node, and V8 needs write+execute pages for its JIT. With it on,
      # node aborts before running a line of this server - SIGTRAP, a core dump
      # and a V8 stack trace, on a loop every RestartSec.
      SystemCallArchitectures = "native";
      SystemCallFilter = [ "@system-service" ];
    };
  };

  # claude.ai's public MCP name - see mcp.nix. An exact match, so widening the
  # vhost later cannot publish anything else; because `proxyPass` carries a URI, nginx
  # replaces the matched path with the `/mcp` this server actually serves.
  services.nginx.virtualHosts."mcp.${domain}".locations."= /galaxus" = {
    proxyPass = "http://127.0.0.1:${toString mcpPort}/mcp";
    # Streamable HTTP responses are SSE and must not be buffered.
    extraConfig = "proxy_buffering off;";
  };

  # The shop rotates the persisted query hashes the server replays whenever it
  # deploys a new frontend, and that breaks every tool using a rotated one. This
  # asks the shop whether each operation is still accepted - no browser, one
  # small request per operation - and exports the answer for the alert on nas
  # to pick up.
  #
  # Re-capturing them is .agents/skills/galaxus-refresh-hashes, into
  # packages/galaxus-mcp/operations.json. It needs the storefront HTML and JS
  # bundles, which this host was once refused; on 2026-12-01 the skill's
  # refresh.py captured every hash from vps itself under xvfb-run, with no bot
  # check.
  systemd.services.galaxus-hash-check = {
    description = "Check the Galaxus persisted query hashes are still accepted";
    environment.GALAXUS_METRICS_FILE = "%t/galaxus-hash-check/galaxus-hashes.prom";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${galaxus-mcp}/bin/galaxus-mcp-check-hashes";
      # The textfile directory is root's 0755, which a dynamic user cannot
      # write to whatever ReadWritePaths says. So the check writes into its own
      # runtime directory and root moves the result into place: copied under a
      # name the collector ignores, then renamed, so it never reads half a file.
      # The check owns that directory and could plant a symlink to a secret or
      # a FIFO there, so root reads it with nofollow and nonblock. (Not
      # StandardOutput=: it applies to these commands too, and truncate: would
      # empty the file before the mv.) These only run when the check
      # succeeded, so a failed run leaves the last good metric and its
      # timestamp ageing for GalaxusHashCheckStale.
      ExecStartPost = [
        "+${pkgs.coreutils}/bin/dd if=%t/galaxus-hash-check/galaxus-hashes.prom of=${textfileDirectory}/.galaxus-hashes.prom.tmp iflag=nofollow,nonblock status=none"
        "+${pkgs.coreutils}/bin/mv -f ${textfileDirectory}/.galaxus-hashes.prom.tmp ${textfileDirectory}/galaxus-hashes.prom"
      ];
      RuntimeDirectory = "galaxus-hash-check";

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
        "AF_UNIX"
        "AF_INET"
        "AF_INET6"
        "AF_NETLINK"
      ];
      RestrictNamespaces = true;
      LockPersonality = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [ "@system-service" ];
    };
  };

  systemd.timers.galaxus-hash-check = {
    description = "Check the Galaxus persisted query hashes daily";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # Populate shortly after boot, then once a day. The hashes survive weeks
      # at a time, so there is nothing to gain from checking more often.
      OnBootSec = "10min";
      OnCalendar = "daily";
      Persistent = true;
      RandomizedDelaySec = "1h";
    };
  };

  # The same clients as every MCP server here - see mcp.nix.
  my.services.galaxus-mcp = {
    ports = [ mcpPort ];
    ingress.from = [
      "nginx"
      "open-webui"
    ];
    users = [ "agent" ];
    # It searches Galaxus.
    egress.internet = true;
  };
}
