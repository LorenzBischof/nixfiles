{
  config,
  lib,
  ...
}:
let
  cfg = config.my.monitoring.client;
in
{
  options.my.monitoring.client = {
    enable = lib.mkEnableOption "node metrics exposure for the central Prometheus";

    mode = lib.mkOption {
      type = lib.types.enum [
        "pull"
        "push"
      ];
      default = "pull";
      description = ''
        How this host's node metrics reach the central Prometheus on the nas.

        - `pull`: run the Prometheus node exporter and let the nas scrape it
          directly. Use for always-on hosts reachable on a stable tailnet
          address. Lightweight; the nas can detect the host being down.
        - `push`: run Alloy locally and remote-write to the nas. Use for hosts
          the nas cannot reliably scrape (e.g. the roaming framework laptop).
          When the host is offline its series simply go stale rather than
          alerting "down".
      '';
    };

    textfileDirectory = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/prometheus-node-exporter-textfile";
      readOnly = true;
      description = ''
        Directory served by the node exporter / Alloy textfile collector where
        other modules drop their textfile metrics. Read-only: it is the shared
        contract between metric producers and the collector on this host.
      '';
    };

    enabledCollectors = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "systemd"
        "textfile"
      ];
      example = [
        "systemd"
        "textfile"
        "processes"
      ];
      description = ''
        Node exporter collectors to enable on top of the defaults, in both
        modes (node exporter `--collector.<name>` flags / Alloy's
        `enable_collectors`), so push and pull hosts collect the same set.
      '';
    };

    instance = lib.mkOption {
      type = lib.types.str;
      default = config.networking.hostName;
      description = ''
        Value of the `instance` label for this host: on its metrics in `push`
        mode (Alloy relabels to it; in `pull` mode the nas assigns the label
        from its scrape target), and on its journal and as its Loki tenant
        with `logs.enable`.
      '';
    };

    logs = {
      enable = lib.mkEnableOption ''
        shipping this host's journal through Alloy to the Loki the agents on
        the vps query (hosts/vps/observability.nix), as tenant `instance`
      '';

      url = lib.mkOption {
        type = lib.types.str;
        default = "http://vps:3100/loki/api/v1/push";
        description = "Loki push endpoint, by default over the tailnet.";
      };
    };

    remoteWriteUrl = lib.mkOption {
      type = lib.types.str;
      default = "http://nas:9090/api/v1/write";
      description = ''
        Prometheus remote-write endpoint to push to in `push` mode. Uses the
        nas Tailscale MagicDNS name by default.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # Labels as in Prometheus' `instance`, so one selector works in both
    # stores. User units log under user@<uid>.service with their own name in
    # _SYSTEMD_USER_UNIT, hence `user_unit`; anything more is left out of the
    # labels to keep their cardinality down.
    environment.etc."alloy/journal.alloy" = lib.mkIf cfg.logs.enable {
      text = ''
        loki.relabel "journal" {
          forward_to = []
          rule {
            source_labels = ["__journal__systemd_unit"]
            target_label  = "unit"
          }
          rule {
            source_labels = ["__journal__systemd_user_unit"]
            target_label  = "user_unit"
          }
          rule {
            source_labels = ["__journal_priority_keyword"]
            target_label  = "priority"
          }
        }

        loki.source.journal "journal" {
          forward_to    = [loki.write.agents.receiver]
          relabel_rules = loki.relabel.journal.rules
          labels        = { instance = "${cfg.instance}" }
        }

        loki.write "agents" {
          endpoint {
            url       = "${cfg.logs.url}"
            tenant_id = "${cfg.instance}"
          }
        }
      '';
    };

    # 0755 so a node exporter under a (dynamic) user can read the textfiles.
    systemd.tmpfiles.settings."10-monitoring-client" = {
      ${cfg.textfileDirectory}.d = {
        mode = "0755";
      };
    };

    # Emit the current system generation number as a textfile metric, so the
    # central Prometheus can tell which generation each host is running on.
    # https://grahamc.com/blog/nixos-system-version-prometheus/
    #
    # Two series are emitted from the same generation number:
    #   - `system_version <gen>`: value carries the generation, so
    #     `changes(system_version[5m])` fires on each deploy (stable labels,
    #     changing value). This drives the Grafana annotation.
    #   - `system_version_info{generation="<gen>"} 1`: carries the generation
    #     as a *label*. Grafana annotation text can only template label values,
    #     never the sample value, so the annotation query joins this in to show
    #     which generation a deploy moved to.
    #
    # Runs at boot and on every switch/test, like the activation snippet it
    # replaces: switch-to-configuration starts every active target again, and
    # without RemainAfterExit that re-runs this oneshot from multi-user.target.
    systemd.services.node-exporter-system-version = {
      description = "Export the system generation metric for Prometheus";
      wantedBy = [ "multi-user.target" ];
      serviceConfig.Type = "oneshot";
      script = ''
        # VMs without a bootloader (build-vm, NixOS tests) have no system profile.
        [ -e /nix/var/nix/profiles/system ] || exit 0
        cd ${cfg.textfileDirectory}
        gen=$(readlink /nix/var/nix/profiles/system | cut -d- -f2)
        {
          echo "system_version ''${gen}"
          echo "system_version_info{generation=\"''${gen}\"} 1"
        } > system-version.prom.next
        mv system-version.prom.next system-version.prom
      '';
    };

    services.prometheus.exporters.node = lib.mkIf (cfg.mode == "pull") {
      enable = true;
      enabledCollectors = cfg.enabledCollectors;
      extraFlags = [
        "--collector.textfile.directory=${cfg.textfileDirectory}"
        # node_systemd_service_restart_total (ServiceFlapping alert) is opt-in.
        "--collector.systemd.enable-restarts-metrics"
      ];
    };

    # Reachable for scraping over the tailnet only; trusts tailnet ACLs.
    networking.firewall.interfaces."tailscale0".allowedTCPPorts = lib.mkIf (cfg.mode == "pull") [
      config.services.prometheus.exporters.node.port
    ];

    services.alloy.enable = lib.mkIf (cfg.mode == "push" || cfg.logs.enable) true;

    environment.etc."alloy/config.alloy" = lib.mkIf (cfg.mode == "push") {
      text = ''
        prometheus.exporter.unix "node" {
          enable_collectors = [${lib.concatMapStringsSep ", " (c: ''"${c}"'') cfg.enabledCollectors}]
          // Match pull mode: emit node_systemd_service_restart_total.
          systemd {
            enable_restarts = true
          }
          textfile {
            directory = "${cfg.textfileDirectory}"
          }
        }

        // Override the exporter's own instance/job (job="integrations/unix")
        // with the conventional job="node" + a hostname instance, so this host
        // matches the nas's instance-scoped alerts like any node exporter.
        discovery.relabel "node" {
          targets = prometheus.exporter.unix.node.targets
          rule {
            target_label = "instance"
            replacement  = "${cfg.instance}"
          }
          rule {
            target_label = "job"
            replacement  = "node"
          }
        }

        prometheus.scrape "node" {
          targets         = discovery.relabel.node.output
          forward_to      = [prometheus.remote_write.central.receiver]
          scrape_interval = "1m"
        }

        prometheus.remote_write "central" {
          endpoint {
            url = "${cfg.remoteWriteUrl}"
          }
        }
      '';
    };
  };
}
