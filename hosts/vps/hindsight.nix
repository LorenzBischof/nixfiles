# Hindsight, the agents' memory server: what was learned, tried and decided,
# for every agent on every machine. On trial beside Basic Memory.
#
# Reached only on its own tailnet port, which the tailnet ACL grants on its
# own rule (the ACL lives in the Tailscale admin console, not here). A shared
# memory is a channel into every agent's context; that is accepted. What is
# not: any route that skips a token, or an API surface beyond memory itself.
#
# Two tokens, so the clients' never reaches Hindsight:
# - the client token (agenix `hindsight-token`), which nginx checks and strips;
# - a backend key generated here, which nginx sends instead and Hindsight
#   checks, so its loopback port is no unauthenticated route either.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  domain = config.my.homelab.domain;
  # Hindsight's own, on loopback.
  port = 8888;
  # nginx's, on the tailnet address only.
  tailnetPort = 8443;
  user = "hindsight";
  stateDir = "/var/lib/hindsight";
  # The one bank the clients use; nothing else is proxied.
  bank = "memory";

  # nixpkgs builds the slim variant, which leaves out the local embedding and
  # reranking models' runtime. These are what the full upstream image adds, so
  # memory is embedded and reranked here and only extraction goes to the LLM.
  hindsight = pkgs.hindsight-api-slim.overridePythonAttrs (old: {
    dependencies = old.dependencies ++ [ pkgs.python3Packages.sentence-transformers ];
  });

  proxyDir = "/run/hindsight-proxy";
  keyDir = "/var/lib/hindsight-proxy";

  # What a client may call: the bank's memory operations, as far as the
  # plugin uses them. Not the bank itself or its profile, whose PUT/PATCH
  # rewrite the extraction prompt and missions even with the config API off.
  # Nor webhooks (outbound requests), file upload and parsing, knowledge banks,
  # import/export/clone/transfer, aliases, audit and LLM logs, or the docs and
  # metrics routes, which Hindsight serves without a key.
  apiPaths = lib.concatStringsSep "|" [
    "memories(/.*)?"
    "reflect"
    "documents(/.*)?"
    "operations(/.*)?"
    "mental-models/.*"
    "pages(/.*)?"
  ];

  # The single-bank MCP endpoint's tools for recalling, retaining and
  # correcting memory. The plugin's own server has reflect and the pages; the
  # rest wipe or reshape the bank (delete_bank, clear_memories, update_bank,
  # directives, mental models) or reach knowledge banks.
  mcpTools = [
    "retain"
    "recall"
    "list_memories"
    "get_memory"
    "update_memory"
    "invalidate_memory"
    "list_documents"
    "get_document"
    "delete_document"
  ];
in
{
  # The unwrapped codex: the wrapper would set up plugins in the service's
  # Codex home, which only ever holds the login. Hindsight reads the login only
  # at startup, failing every LLM call until then.
  environment.systemPackages = [
    (pkgs.writeShellScriptBin "hindsight-codex-login" ''
      ${pkgs.util-linux}/bin/runuser -u ${user} -- ${lib.getExe pkgs.codex} login --device-auth &&
        systemctl restart hindsight
    '')
  ];

  users.users.${user} = {
    isSystemUser = true;
    group = user;
    home = stateDir;
  };
  users.groups.${user} = { };

  services.postgresql = {
    enable = true;
    package = pkgs.postgresql_17;
    extensions = ps: [ ps.pgvector ];
    ensureDatabases = [ user ];
    ensureUsers = [
      {
        name = user;
        ensureDBOwnership = true;
      }
    ];
  };
  # Hindsight refuses to start without the extension, and creating it needs a
  # superuser.
  systemd.services.postgresql-setup.postStart = ''
    psql -d ${user} -c 'CREATE EXTENSION IF NOT EXISTS vector'
  '';

  # nginx can only take a secret through `include`, so the client token and
  # the backend key are turned into the lines it needs, and the key into
  # Hindsight's environment file. All stay out of /nix/store; the key is
  # generated once and kept.
  #
  # A bad token must not take every other vhost down with nginx, so it only
  # leaves the map empty: nginx then refuses every client.
  systemd.services.hindsight-proxy-auth = {
    description = "Auth files for Hindsight and its nginx vhost";
    before = [
      "nginx.service"
      "hindsight.service"
    ];
    wantedBy = [ "nginx.service" ];
    requiredBy = [ "hindsight.service" ];
    restartTriggers = [ config.age.secrets.hindsight-token.file ];
    path = [ pkgs.openssl ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      StateDirectory = "hindsight-proxy";
      StateDirectoryMode = "0700";
      RuntimeDirectory = "hindsight-proxy";
      RuntimeDirectoryMode = "0750";
      RuntimeDirectoryPreserve = true;
      Group = "nginx";
      UMask = "0027";
    };
    script = ''
      [ -s ${keyDir}/backend.key ] || openssl rand -hex 32 > ${keyDir}/backend.key
      key=$(< ${keyDir}/backend.key)
      echo "HINDSIGHT_API_TENANT_API_KEY=$key" > ${keyDir}/backend.env
      echo "proxy_set_header Authorization \"Bearer $key\";" > ${proxyDir}/backend.conf

      # Read directly rather than as a credential, whose absence would fail
      # the unit.
      token=$(< ${config.age.secrets.hindsight-token.path}) || token=
      # It becomes an nginx regex, matched case-sensitively unlike a plain
      # map key.
      if [[ $token =~ ^[A-Za-z0-9_-]{32,}$ ]]; then
        echo "\"~^Bearer $token\$\" 1;" > ${proxyDir}/clients.map
      else
        echo "hindsight-token is missing or malformed; refusing all clients" >&2
        : > ${proxyDir}/clients.map
      fi
    '';
  };
  # A new token reaches nginx only through a restart.
  systemd.services.nginx.restartTriggers = [ config.age.secrets.hindsight-token.file ];

  systemd.services.hindsight = {
    description = "Hindsight agent memory server";
    wantedBy = [ "multi-user.target" ];
    after = [
      "network-online.target"
      "postgresql-setup.service"
    ];
    wants = [ "network-online.target" ];
    requires = [ "postgresql-setup.service" ];
    environment = {
      HINDSIGHT_API_HOST = "127.0.0.1";
      HINDSIGHT_API_PORT = toString port;
      # Over the socket with peer authentication, so there is no password.
      HINDSIGHT_API_DATABASE_URL = "postgresql://${user}@/${user}?host=/run/postgresql";

      # Extraction, consolidation and reflection run on the user's ChatGPT
      # plan, through a Codex login of the service's own: refresh tokens
      # rotate on use, so a copy of anyone else's login would break one of
      # them. Log in once with `sudo hindsight-codex-login`.
      HINDSIGHT_API_LLM_PROVIDER = "openai-codex";

      # Embedding and reranking are upstream's local defaults
      # (BAAI/bge-small-en-v1.5, hindsight-ai/hs-rerank-1), fetched from
      # Hugging Face into ~/.cache on first start.
      #
      # Reranking is nearly all of a recall's time on these four cores: 300
      # candidates took 33s. 100 returned the same top three on six real
      # questions, and 47 of the same top eight, in a quarter of the time.
      HINDSIGHT_API_RERANKER_MAX_CANDIDATES = "100";
      HINDSIGHT_API_RERANKER_LOCAL_BUCKET_BATCHING = "true";

      HINDSIGHT_API_TENANT_EXTENSION = "hindsight_api.extensions.builtin.tenant:ApiKeyTenantExtension";

      # Off rather than only unproxied, where Hindsight has a switch for it.
      HINDSIGHT_API_ENABLE_BANK_CONFIG_API = "false";
      HINDSIGHT_API_ENABLE_FILE_UPLOAD_API = "false";
      HINDSIGHT_API_ENABLE_DOCUMENT_IMPORT_API = "false";
      HINDSIGHT_API_ENABLE_DOCUMENT_EXPORT_API = "false";
      HINDSIGHT_API_ENABLE_DRY_RUN_EXTRACT = "false";
      HINDSIGHT_API_ENABLE_KB = "false";
      HINDSIGHT_API_MCP_ENABLED_TOOLS = lib.concatStringsSep "," mcpTools;
    };
    serviceConfig = {
      ExecStart = lib.getExe hindsight;
      User = user;
      Group = user;
      StateDirectory = "hindsight";
      StateDirectoryMode = "0700";
      EnvironmentFile = "${keyDir}/backend.env";
      Restart = "on-failure";
      RestartSec = "10s";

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

  services.nginx.commonHttpConfig = ''
    map $http_authorization $hindsightAuthorized {
      default 0;
      include ${proxyDir}/clients.map;
    }
    # As in mcp.nix: only failed attempts are counted.
    map $hindsightAuthorized $hindsightUnauthorizedClient {
      1 "";
      default $binary_remote_addr;
    }
    limit_req_zone $hindsightUnauthorizedClient zone=hindsightauth:1m rate=10r/m;
    map "$request_method $uri" $hindsightBlocked {
      default 0;
      # Wiping every memory at once.
      "~^DELETE /v1/default/banks/${bank}/memories/?$" 1;
      # Mental models, which pages are too: they steer every later reflect,
      # and each carries a refresh schedule of its own that runs reflects on
      # the ChatGPT plan. The plugin only reads them (its writeTools are off).
      "~^(POST|PUT|PATCH|DELETE) /v1/default/banks/${bank}/(mental-models|pages)" 1;
    }
  '';

  services.nginx.virtualHosts."hindsight.${domain}" = {
    onlySSL = true;
    useACMEHost = domain;
    # Its own port on the tailnet address, never the shared :443.
    listen = map (addr: {
      inherit addr;
      port = tailnetPort;
      ssl = true;
    }) config.services.nginx.defaultListenAddresses;
    extraConfig = ''
      # nginx routes on the normalised path but forwards the raw one, which
      # Hindsight does not normalise: `/a/../banks/...` would pass the
      # allowlist and land on a handler outside it.
      if ($request_uri ~ "^[^?]*((/|%2[fF])\.|%2[eE]|//)") {
        return 400;
      }

      limit_req zone=hindsightauth burst=5 nodelay;
      limit_req_status 429;
      auth_request /_hindsight_auth;

      location = /_hindsight_auth {
        internal;
        if ($hindsightAuthorized = 0) {
          return 401;
        }
        return 204;
      }

      # Every path but the ones proxied.
      location / {
        return 404;
      }
    '';
    locations =
      let
        proxy = {
          proxyPass = "http://127.0.0.1:${toString port}";
          extraConfig = ''
            # The client's token stops here; Hindsight gets the backend key.
            include ${proxyDir}/backend.conf;
            # MCP's streamable HTTP answers with SSE, which must not be buffered.
            proxy_buffering off;
            # Reflect on a large bank runs for minutes.
            proxy_read_timeout 10m;
            # Session write-backs carry whole transcripts.
            client_max_body_size 50m;
          '';
        };
      in
      {
        # The plugin's liveness check, and its probe for append-mode retain;
        # without it every Stop re-sends and re-extracts the whole session.
        "= /health" = proxy;
        "= /v1/version" = proxy;
        # The single-bank MCP endpoint, not the multi-bank one that can
        # create and delete banks.
        "= /mcp/${bank}/" = proxy;
        "~ ^/v1/default/banks/${bank}/(${apiPaths})/?$" = proxy // {
          extraConfig = proxy.extraConfig + ''
            if ($hindsightBlocked) {
              return 403;
            }
          '';
        };
      };
  };

  # Nothing a token holder can reach deletes these: a wipe through the API,
  # one document at a time, stays recoverable.
  services.postgresqlBackup = {
    enable = true;
    databases = [ user ];
  };

  networking.firewall.interfaces."tailscale0".allowedTCPPorts = [ tailnetPort ];
  my.homelab.ports = [ tailnetPort ];

  my.services.hindsight = {
    ports = [ port ];
    clients = [ "nginx" ];
    # ChatGPT for the LLM calls, Hugging Face for the models.
    internet = true;
  };
}
