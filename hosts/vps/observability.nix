# Copies of the homelab's logs and metrics for the agents here, who cannot
# reach the nas (private-egress.nix): nas, vps and framework push their journals
# to this Loki, and the nas Prometheus remote-writes everything it holds to this
# one. Both are copies; the nas stays authoritative for metrics and alerting.
# Over loopback only the agent user reads them (my.services).
{
  config,
  pkgs,
  ...
}:
let
  lokiPort = 3100;
  # Loki's components talk to each other over it, so my.services must list it.
  lokiGrpcPort = 9095;
  promPort = config.services.prometheus.port;

  # The nas and framework push over the tailnet, so neither store can be
  # loopback-only (my.services' `internet = false`, which denies ingress as
  # well). Outbound they are non-root, so private-egress.nix keeps them off the
  # tailnet anyway; this keeps them off the internet too.
  loopbackAndTailnet = {
    IPAddressDeny = [ "any" ];
    IPAddressAllow = [
      "127.0.0.1"
      "::1"
      "100.64.0.0/10"
      "fd7a:115c:a1e0::/48"
    ];
  };

  # The vps journal itself is kept a month (agents.nix), so whatever a service
  # here logs by mistake ages out; its copy shouldn't outlive that.
  lokiOverrides = (pkgs.formats.yaml { }).generate "loki-overrides.yaml" {
    overrides.vps.retention_period = "720h";
  };
in
{
  services.loki = {
    enable = true;
    configuration = {
      # One tenant per host, set by its own Alloy (monitoring-client.nix).
      auth_enabled = true;
      server = {
        http_listen_port = lokiPort;
        grpc_listen_address = "127.0.0.1";
        grpc_listen_port = lokiGrpcPort;
      };
      common = {
        path_prefix = config.services.loki.dataDir;
        # Else the querier answers the frontend on the first interface's
        # address, where gRPC isn't listening, and every query hangs.
        instance_addr = "127.0.0.1";
        replication_factor = 1;
        ring.kvstore.store = "inmemory";
        storage.filesystem = {
          chunks_directory = "${config.services.loki.dataDir}/chunks";
          rules_directory = "${config.services.loki.dataDir}/rules";
        };
      };
      schema_config.configs = [
        {
          from = "2026-12-01";
          store = "tsdb";
          object_store = "filesystem";
          schema = "v13";
          index = {
            prefix = "index_";
            period = "24h";
          };
        }
      ];
      limits_config = {
        retention_period = "2160h";
        # Retention needs no delete API, and an agent misled by a log line
        # shouldn't be able to erase a host's history.
        deletion_mode = "disabled";
      };
      runtime_config.file = toString lokiOverrides;
      compactor = {
        retention_enabled = true;
        delete_request_store = "filesystem";
      };
      # LOKI_ORG_ID=vps|nas|framework queries every host at once.
      querier.multi_tenant_queries_enabled = true;
      analytics.reporting_enabled = false;
    };
  };

  services.prometheus = {
    enable = true;
    # No scrape jobs: everything arrives by remote_write from the nas.
    extraFlags = [ "--web.enable-remote-write-receiver" ];
    retentionTime = "30d";
  };

  my.services = {
    loki = {
      ports = [
        lokiPort
        lokiGrpcPort
      ];
      clients = [ "alloy" ];
      users = [ "agent" ];
      internet = true;
    };
    prometheus = {
      ports = [ promPort ];
      users = [ "agent" ];
      internet = true;
    };
  };
  systemd.services.loki.serviceConfig = loopbackAndTailnet;
  systemd.services.prometheus.serviceConfig = loopbackAndTailnet;

  # Pushed to by the nas (both) and framework (Loki), which the nas also
  # scrapes for staleness. The tailnet ACL grants those hosts these ports.
  networking.firewall.interfaces."tailscale0".allowedTCPPorts = [
    lokiPort
    promPort
  ];

  # Its own journal goes in over loopback.
  my.monitoring.client.logs = {
    enable = true;
    url = "http://127.0.0.1:${toString lokiPort}/loki/api/v1/push";
  };

  # logcli comes with services.loki.
  users.users.agent.packages = [ pkgs.prometheus.cli ];
  # promtool takes the server as an argument, so PROMETHEUS_URL is ours, not
  # one it reads.
  environment.variables = {
    LOKI_ADDR = "http://127.0.0.1:${toString lokiPort}";
    LOKI_ORG_ID = "vps|nas|framework";
    PROMETHEUS_URL = "http://127.0.0.1:${toString promPort}";
  };
}
