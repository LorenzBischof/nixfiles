{
  config,
  pkgs,
  secrets,
  ...
}:
let
  inherit (config.my.homelab) domain;

  # Delay must exceed the re-send interval so each re-send reschedules the held
  # ntfy message before it delivers; on failure it fires up to one delay later.
  watchdogDelay = "90m";
  watchdogInterval = "30m";

  # Reconciles the "heartbeat-watchdog" notification against watchdog_armed:
  # clear (frequent) heals it on recovery, nag (daily) re-fires while down.
  watchdogCheckScript = pkgs.writeShellScript "watchdog-check" ''
    set -euo pipefail

    topic="https://ntfy.sh/${secrets.ntfy-alertmanager}"

    # Pipeline health = a scheduled (undelivered) Watchdog message exists in
    # ntfy. Its absence means the switch has fired -> something is down.
    watchdog_armed() {
      local pending
      pending=$(${pkgs.curl}/bin/curl -fsS --get "$topic/json" \
        --data-urlencode "poll=1" \
        --data-urlencode "sched=1" \
        --data-urlencode "since=0s" \
        --data-urlencode "tags=alertname = Watchdog")
      [ -n "$pending" ]
    }

    case "''${1:-}" in
      clear)
        # Only acts while armed, so it can't dismiss an active nag mid-outage.
        if watchdog_armed; then
          ${pkgs.curl}/bin/curl -fsS -X PUT "$topic/heartbeat-watchdog/clear" > /dev/null || true
        fi
        ;;
      nag)
        # Still down: (re)publish. ntfy re-alerts on each update, even if dismissed.
        if ! watchdog_armed; then
          ${pkgs.curl}/bin/curl -fsS \
            -H "Title: NAS monitoring dead man's switch is not armed" \
            -H "Priority: high" \
            -H "Tags: rotating_light" \
            -d "No Watchdog heartbeat is scheduled on ntfy: the switch has fired and the pipeline is still down, or it is misconfigured. Repeats daily until armed." \
            "$topic/heartbeat-watchdog"
        fi
        ;;
    esac
  '';
in
{
  # Scraped locally by its own Prometheus (pull); see scrapeConfigs below.
  my.monitoring.client = {
    enable = true;
    mode = "pull";
    enabledCollectors = [
      "systemd"
      "processes"
      "textfile"
    ];
    logs.enable = true;
  };

  systemd.services.watchdog-clear = {
    description = "Clear the ntfy DOWN notification once the dead man's switch re-arms";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${watchdogCheckScript} clear";
      User = "nobody";
      Group = "nogroup";
    };
  };

  systemd.timers.watchdog-clear = {
    description = "Frequently clear the DOWN notification after recovery";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/10";
      Persistent = true;
    };
  };

  systemd.services.watchdog-nag = {
    description = "Re-publish the ntfy DOWN alert while the dead man's switch is not armed";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${watchdogCheckScript} nag";
      User = "nobody";
      Group = "nogroup";
    };
  };

  systemd.timers.watchdog-nag = {
    description = "Daily re-trigger of the DOWN alert while not armed";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
      RandomizedDelaySec = "1h";
    };
  };

  services = {
    prometheus = {
      enable = true;
      webExternalUrl = "https://prometheus.${domain}";
      # Accept remote_write from intermittently-online hosts (e.g. the framework
      # laptop via Alloy) that the nas cannot reliably scrape itself. Reachable
      # only over Tailscale (see firewall rule below).
      extraFlags = [ "--web.enable-remote-write-receiver" ];
      # A copy of everything, framework's pushes included, for the agents on
      # the vps, who cannot reach this host (hosts/vps/observability.nix).
      remoteWrite = [ { url = "http://vps:9090/api/v1/write"; } ];
      scrapeConfigs = [
        {
          # Every node exporter shares job="node"; hosts are told apart by the
          # instance label. nas and vps are always-on and scraped directly here.
          # The roaming framework laptop remote-writes itself with the same
          # job="node" (see hosts/framework/nixos/monitoring.nix). Host-scoped
          # alerts below therefore select on instance, never on job.
          job_name = "node";
          static_configs = [
            {
              targets = [
                "localhost:${toString config.services.prometheus.exporters.node.port}"
              ];
              labels.instance = "nas";
            }
            {
              # vps is always-on and reachable on its Tailscale MagicDNS name.
              targets = [
                "vps:${toString config.services.prometheus.exporters.node.port}"
              ];
              labels.instance = "vps";
            }
          ];
        }
        {
          # Alloy on vps, deriving counters from the public MCP name's access
          # log (see hosts/vps/mcp.nix). Its own job because these are not node
          # metrics - which also means TargetDown covers the pipeline going
          # quiet, so it needs no staleness check of its own.
          job_name = "alloy";
          static_configs = [
            {
              targets = [ "vps:12345" ];
              labels.instance = "vps";
            }
          ];
        }
        {
          # For the remote_write lag to the vps below.
          job_name = "prometheus";
          static_configs = [
            {
              targets = [ "localhost:${toString config.services.prometheus.port}" ];
              labels.instance = "nas";
            }
          ];
        }
        {
          # The agents' Loki on vps (hosts/vps/observability.nix); TargetDown
          # covers it dying, the agents group below its tenants going quiet.
          job_name = "loki";
          static_configs = [
            {
              targets = [ "vps:3100" ];
              labels.instance = "vps";
            }
          ];
        }
        {
          job_name = "restic";
          static_configs = [
            {
              targets = [
                "localhost:${toString config.services.prometheus.exporters.restic.port}"
              ];
            }
          ];
        }
      ];

      rules = [
        ''
          groups:
          - name: node
            rules:
              # Scoped to instance="nas" so these always-on-host alerts don't
              # fire for the roaming laptop. Add hosts via instance=~"nas|vps".
              - alert: DiskWillFillIn4Hours
                expr: predict_linear(node_filesystem_free_bytes{instance="nas"}[1h], 4 * 3600) < 0
                for: 5m
                labels:
                  severity: warning
                annotations:
                  summary: Disk will fill in 4 hours
                  description: Something is filling up the disk
              - alert: ServiceDown
                expr: node_systemd_unit_state{instance="nas", state="failed", type="simple"} == 1
                for: 5m
                labels:
                  severity: warning
                annotations:
                  summary: "Systemd {{ $labels.name }} has failed"
                  description: Service failed
              # Crash-loops that ServiceDown misses: a unit systemd keeps
              # auto-restarting never settles in state="failed". NRestarts needs
              # the enable-restarts-metrics flag (set in monitoring-client.nix).
              - alert: ServiceFlapping
                expr: increase(node_systemd_service_restart_total[15m]) > 3
                for: 5m
                labels:
                  severity: warning
                annotations:
                  summary: "Systemd {{ $labels.name }} is flapping on {{ $labels.instance }}"
                  description: "{{ $labels.name }} has restarted {{ $value | printf \"%.0f\" }} times in 15m; it is likely crash-looping."
              # Backoff-robust half of the pair: a unit stuck auto-restarting
              # parks in activating between tries (longer as backoff grows),
              # catching the slow tail ServiceFlapping's rate loses. type!="oneshot"
              # skips long oneshots (e.g. a running backup) that sit in activating.
              - alert: ServiceStuckActivating
                expr: node_systemd_unit_state{state="activating", type!="oneshot"} == 1
                for: 10m
                labels:
                  severity: warning
                annotations:
                  summary: "Systemd {{ $labels.name }} is stuck activating on {{ $labels.instance }}"
                  description: "{{ $labels.name }} has been in activating (auto-restart) for over 10m; it is likely crash-looping behind a restart backoff."
              - alert: TargetDown
                expr: up == 0
                for: 5m
                labels:
                  severity: warning
                annotations:
                  summary: "Prometheus target {{ $labels.job }} ({{ $labels.instance }}) is down"
                  description: "Prometheus on the NAS has failed to scrape {{ $labels.job }} at {{ $labels.instance }} for over 5 minutes."
              # last_over_time bridges scrape gaps so the sleeping laptop doesn't
              # spuriously resolve; it tracks the current system, so a rollback to
              # older nixpkgs re-fires (max_over_time would mask it). $value is the
              # age in days. Needs TSDB retention >= 1w.
              - alert: NixpkgsOutdated
                expr: (time() - last_over_time(node_nixpkgs_build_timestamp_seconds[1w])) / 86400 > 7
                labels:
                  severity: info
                annotations:
                  summary: "nixpkgs is outdated on {{ $labels.instance }}"
                  description: "The running system's nixpkgs is {{ $value | printf \"%.0f\" }} days old."
          - name: galaxus
            rules:
              # The Galaxus MCP server on vps replays the storefront's own
              # persisted GraphQL operations, and the shop rotates their hashes
              # whenever it deploys a new frontend - which breaks every tool using
              # a rotated one. The daily check on vps exports how many operations
              # it no longer accepts. The fork's nightly CI only opens a PR, which
              # still needs merging and a flake bump, so this is a do-something
              # alert, not a wait-and-see one.
              - alert: GalaxusHashesStale
                expr: galaxus_stale_operation_hashes > 0
                for: 2h
                labels:
                  severity: warning
                annotations:
                  summary: "Galaxus query hashes have rotated ({{ $value }} stale)"
                  description: "The shop no longer accepts {{ $value }} of the persisted query hashes, so galaxus-mcp tools are failing. Merge the refresh-hashes PR on LorenzBischof/galaxus-mcp, then update the galaxus-mcp input and switch vps."
              # The check itself going quiet hides a rotation, so alert on the
              # metric ageing out. last_over_time bridges scrape gaps; the daily
              # timer means 3 days is several missed runs, not one late one.
              # absent_over_time covers a series that is gone or never existed;
              # its matchers give it the same labels as the first half, so the
              # two never fire as separate alerts.
              - alert: GalaxusHashCheckStale
                expr: >-
                  (time() - last_over_time(galaxus_hash_check_timestamp_seconds[1w])) / 86400 > 3
                  or absent_over_time(galaxus_hash_check_timestamp_seconds{job="node", instance="vps"}[3d])
                labels:
                  severity: info
                annotations:
                  summary: "Galaxus hash check has not reported for over 3 days"
                  description: "galaxus-hash-check.service on {{ $labels.instance }} has not completed successfully for over 3 days, or its metric is missing altogether, so a hash rotation would go unnoticed."
          - name: mcp
            rules:
              # The public MCP name is the one service here reachable from off
              # the tailnet, and nginx alone answers a refused request - the MCP
              # servers never see it. Alloy on vps turns the access log into
              # these counters, under the name its metrics stage produces: it
              # prefixes `loki_process_custom_` and, counter or not, appends no
              # `_total`.
              #
              # One rule for both failure statuses, since the series carry the
              # status and the response is the same lookup. 401 is almost always
              # our own connector after a rekey of mcp-nginx-auth - the symptom
              # there is claude.ai failing with no indication why; 429 is the
              # rate limiter in mcp.nix catching repeated failures from one
              # address, i.e. guessing rather than one stale client.
              - alert: McpTokenRejected
                expr: increase(loki_process_custom_nginx_mcp_responses{status=~"401|429"}[15m]) > 0
                labels:
                  severity: warning
                annotations:
                  summary: "MCP auth refused {{ $value | printf \"%.0f\" }} requests with {{ $labels.status }} in 15m"
                  description: "nginx on {{ $labels.instance }} refused requests to the public MCP name. 401 is a wrong bearer token - if mcp-nginx-auth was just rekeyed, the claude.ai connector still holds the old one. 429 is the rate limiter throttling repeated wrong tokens from a single address."
              # The one that means act now. A 403 is ordinary background noise -
              # anything that finds the name and is not Anthropic gets one - but
              # a 403 whose token *matched* cannot happen legitimately: the
              # token is held outside the egress range, i.e. it has leaked.
              # This is the series the custom log format exists for.
              - alert: McpTokenUsedFromForeignSource
                expr: increase(loki_process_custom_nginx_mcp_responses{status="403", authorized="1"}[15m]) > 0
                labels:
                  severity: critical
                annotations:
                  summary: "Valid MCP token presented from outside the Anthropic egress range"
                  description: "{{ $value | printf \"%.0f\" }} requests to the public MCP name on {{ $labels.instance }} carried a bearer token that matches but came from an address outside the allowed egress range. The address check refused them, but the token is held somewhere it should not be: rekey mcp-nginx-auth."
          - name: agents
            rules:
              # A dead shipper looks just like a quiet host, so an agent would
              # read "no errors". nas and vps always log; framework sleeps, so
              # it has no rule. absent_over_time covers a tenant that never
              # arrived or vanished with a Loki restart.
              - alert: LogShippingStale
                expr: >-
                  sum by (tenant) (increase(loki_distributor_lines_received_total{tenant=~"nas|vps"}[30m])) == 0
                  or absent_over_time(loki_distributor_lines_received_total{tenant="nas"}[1h])
                  or absent_over_time(loki_distributor_lines_received_total{tenant="vps"}[1h])
                for: 5m
                labels:
                  severity: warning
                annotations:
                  summary: "No {{ $labels.tenant }} journal lines reached the agents' Loki for 30m"
                  description: "The Loki on vps has received no journal lines from {{ $labels.tenant }} for over 30 minutes, so agents querying it see a quiet host. Check alloy.service on {{ $labels.tenant }}."
              # samples_failed stays 0 while remote_write retries, so key off how
              # old the newest sent sample is; this host scrapes every 15s.
              - alert: MetricsCopyLagging
                expr: >-
                  time() - max_over_time(prometheus_remote_storage_queue_highest_sent_timestamp_seconds{job="prometheus"}[5m])
                  > 600
                for: 15m
                labels:
                  severity: warning
                annotations:
                  summary: "The metrics copy on vps trails by {{ $value | printf \"%.0f\" }}s"
                  description: "The nas Prometheus has not remote-written to the Prometheus on vps for over 10 minutes, so agents querying it see old data. Check prometheus.service on vps."
          - name: autoupgrade
            rules:
              # Informational heads-up while an upgrade build is actually running.
              # start > last_run is true only for a real build: the module stamps
              # the start from an ExecStartPre (skipped by the daily no-op check)
              # and the end when the run finishes. The activating gate confirms the
              # build is still running, so a crash mid-build (no end ever written)
              # clears the alert on reboot instead of leaving it stuck firing.
              - alert: NixosUpgradeInProgress
                expr: (node_autoupgrade_start_timestamp_seconds > node_autoupgrade_last_run_timestamp_seconds) and on(instance) (node_systemd_unit_state{name="nixos-upgrade.service", state="activating"} == 1)
                labels:
                  severity: info
                annotations:
                  summary: "NixOS upgrade in progress on {{ $labels.instance }}"
                  description: "The nixos-upgrade service is currently running on {{ $labels.instance }}."
              # Fires when the last auto-upgrade run failed; the next successful
              # run flips the gauge to 1 and resolves it. last_over_time bridges
              # scrape gaps so the sleeping laptop doesn't spuriously resolve.
              # Needs TSDB retention >= 1w.
              - alert: AutoUpgradeFailed
                expr: last_over_time(node_autoupgrade_success[1w]) == 0
                for: 5m
                labels:
                  severity: info
                annotations:
                  summary: "NixOS auto-upgrade failed on {{ $labels.instance }}"
                  description: "The last completed auto-upgrade run on {{ $labels.instance }} failed."
              # Fires when auto-upgrade has been disabled (gauge 0) for a whole
              # week (e.g. a dirty git deploy). max_over_time over a range
              # tolerates offline gaps (unlike `for:`, which resets on stale
              # series). Needs TSDB retention >= 1w.
              - alert: AutoUpgradeDisabled
                expr: max_over_time(node_config_autoupgrade_enabled[1w]) == 0
                for: 30m
                labels:
                  severity: warning
                annotations:
                  summary: "NixOS auto-upgrade disabled on {{ $labels.instance }}"
                  description: "Auto-upgrade has been disabled on {{ $labels.instance }} for over a week (likely a dirty git deploy); the host is not receiving automatic updates."
          - name: watchdog
            rules:
              # Always-firing, routed every 30m. The bridge turns it into a
              # self-replacing scheduled ntfy message (X-Delay 90m) pushed into
              # the future while healthy, delivered if the pipeline breaks. The
              # annotations describe the failure condition.
              - alert: Watchdog
                expr: vector(1)
                labels:
                  severity: critical
                annotations:
                  summary: "NAS monitoring pipeline is DOWN"
                  description: "No Watchdog heartbeat reached ntfy for over ${watchdogDelay}. Prometheus, Alertmanager, the alertmanager-ntfy bridge, or the NAS itself is down."
        ''
      ];
      alertmanagers = [
        {
          static_configs = [
            {
              targets = [ "127.0.0.1:${toString config.services.prometheus.alertmanager.port}" ];
            }
          ];
        }
      ];
      alertmanager = {
        enable = true;
        webExternalUrl = "https://alertmanager.${domain}";
        # Defaults to listening on all interfaces
        listenAddress = "localhost";
        configuration = {
          "route" = {
            "group_by" = [
              "alertname"
              "alias"
            ];
            "group_wait" = "30s";
            "group_interval" = "2m";
            "repeat_interval" = "4h";
            "receiver" = "ntfy";
            # Re-send the Watchdog every interval so the bridge reschedules the
            # ntfy switch (delay > interval). send_resolved=false: a resolve would
            # overwrite the armed message via X-Sequence-ID instead of firing it.
            "routes" = [
              {
                "matchers" = [ ''alertname="Watchdog"'' ];
                "receiver" = "watchdog";
                "group_wait" = "0s";
                "repeat_interval" = watchdogInterval;
              }
              {
                # info-severity alerts are slow-moving nudges, not incidents:
                # one re-send per day is plenty. severity also drives their ntfy
                # priority (see the bridge below).
                "matchers" = [ ''severity="info"'' ];
                "repeat_interval" = "24h";
              }
            ];
          };
          "receivers" = [
            {
              "name" = "ntfy";
              "webhook_configs" = [
                {
                  "url" = "http://${config.services.prometheus.alertmanager-ntfy.settings.http.addr}/hook";
                  "send_resolved" = true;
                }
              ];
            }
            {
              "name" = "watchdog";
              "webhook_configs" = [
                {
                  "url" = "http://${config.services.prometheus.alertmanager-ntfy.settings.http.addr}/hook";
                  "send_resolved" = false;
                }
                {
                  # Independent dead-man's switch: pinged on each firing re-send,
                  # so a pipeline/NAS failure stops the pings and healthchecks.io
                  # alerts through a path separate from ntfy.
                  "url" = "https://hc-ping.com/${secrets.healthchecks-watchdog}";
                  "send_resolved" = false;
                }
              ];
            }
          ];
        };
      };
    };

    grafana = {
      enable = true;
      settings = {
        server = {
          domain = "grafana.${domain}";
          # The default is built from protocol and http_port, which would make
          # it socket://…:3000.
          root_url = "https://grafana.${domain}/";
          protocol = "socket";
        };
        auth.disable_login_form = true;
        "auth.anonymous" = {
          enabled = true;
          org_role = "Admin";
        };
        # https://github.com/NixOS/nixpkgs/pull/484374
        security.secret_key = "SW2YcwTIb9zpOOhoPsMm";
      };
      provision = {
        enable = true;
        datasources.settings.datasources = [
          {
            name = "prometheus";
            type = "prometheus";
            uid = "prometheus";
            url = "http://127.0.0.1:${toString config.services.prometheus.port}";
            isDefault = true;
          }
        ];
        dashboards.settings.providers = [
          {
            options.path = ./dashboards;
          }
        ];
      };
    };

    prometheus.alertmanager-ntfy = {
      enable = true;
      settings = {
        http = {
          addr = "127.0.0.1:8111";
        };
        ntfy = {
          baseurl = "https://ntfy.sh";
          notification = {
            topic = secrets.ntfy-alertmanager;
            # Delivery policy lives here: severity drives ntfy priority. A
            # resolved alert is always quiet (default); firing maps critical ->
            # high (pop-over), info -> low (silent), everything else
            # (warning/unset) -> default. max/min are left as escape hatches.
            priority = ''
              status == "resolved" ? "default" : (labels["severity"] == "critical" ? "high" : (labels["severity"] == "info" ? "low" : "default"))
            '';
            # Icon tracks severity (first emoji tag becomes the ntfy icon):
            # resolved -> check, critical -> siren, warning -> warning sign,
            # info -> info. Every alert sets a severity so these stay exclusive.
            tags = [
              {
                tag = "white_check_mark";
                condition = ''status == "resolved"'';
              }
              {
                tag = "rotating_light";
                condition = ''status == "firing" && labels["severity"] == "critical"'';
              }
              {
                tag = "warning";
                condition = ''status == "firing" && labels["severity"] == "warning"'';
              }
              {
                tag = "information_source";
                condition = ''status == "firing" && labels["severity"] == "info"'';
              }
            ];
            templates = {
              title = ''{{ if eq .Status "resolved" }}Resolved: {{ end }}{{ index .Annotations "summary" }}'';
              description = ''{{ index .Annotations "description" }}'';
              # Watchdog: X-Delay schedules it into the future, shared
              # X-Sequence-ID makes each re-send replace it. X-Delay is empty for
              # other alerts (delivered immediately). Every other alert uses its
              # fingerprint as the sequence id; it's stable across re-sends and the
              # resolved message, so ntfy updates one notification instead of
              # stacking.
              headers = {
                "X-Delay" = ''{{ if eq (index .Labels "alertname") "Watchdog" }}${watchdogDelay}{{ end }}'';
                "X-Sequence-ID" =
                  ''{{ if eq (index .Labels "alertname") "Watchdog" }}heartbeat-watchdog{{ else }}{{ .Fingerprint }}{{ end }}'';
              };
            };
          };
        };
      };
    };

    nginx.virtualHosts."grafana.${domain}" = {
      forceSSL = true;
      useACMEHost = domain;
      enableAuthelia = true;
      locations."/" = {
        proxyPass = "http://unix:${config.services.grafana.settings.server.socket}";
        proxyWebsockets = true;
        enableAuthelia = true;
      };
    };

    nginx.virtualHosts."prometheus.${domain}" = {
      forceSSL = true;
      useACMEHost = domain;
      enableAuthelia = true;
      locations."/" = {
        proxyPass = "http://127.0.0.1:${toString config.services.prometheus.port}";
        proxyWebsockets = true;
        enableAuthelia = true;
      };
    };
    nginx.virtualHosts."alertmanager.${domain}" = {
      forceSSL = true;
      useACMEHost = domain;
      enableAuthelia = true;
      locations."/" = {
        proxyPass = "http://127.0.0.1:${toString config.services.prometheus.alertmanager.port}";
        proxyWebsockets = true;
        enableAuthelia = true;
      };
    };
  };

  # Expose the Prometheus remote_write receiver to other tailnet hosts only.
  # The public UI stays behind nginx + Authelia; this opens the raw port solely
  # on the Tailscale interface, trusting tailnet ACLs for authentication.
  networking.firewall.interfaces."tailscale0".allowedTCPPorts = [
    config.services.prometheus.port
  ];

  my.homelab.ports = [
    config.services.prometheus.port
    config.services.prometheus.exporters.restic.port
    config.services.prometheus.exporters.node.port
  ];
  systemd.services.nginx.serviceConfig.SupplementaryGroups = [ "grafana" ];
  my.homelab.dashboard.Monitoring = {
    Grafana = {
      href = "https://${config.services.grafana.settings.server.domain}";
    };
    Prometheus = {
      href = "https://prometheus.${domain}";
    };
  };
}
