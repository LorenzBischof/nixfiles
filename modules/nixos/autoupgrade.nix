{
  config,
  pkgs,
  inputs,
  lib,
  ...
}:
let
  cfg = config.my.system.autoUpgrade;
  # Through the option rather than inputs.self.rev, so CI can blank it in one
  # place and build the same output on every commit.
  rev = toString config.system.configurationRevision;
  # Shared, single-owner textfile path (created by my.monitoring.client).
  textfileDir = config.my.monitoring.client.textfileDirectory;

  # Records the outcome of the last completed upgrade run as a node-exporter
  # textfile metric. $1 is 1 (success) or 0 (failure). Written atomically so a
  # concurrent scrape never sees a half-written file.
  upgradeMetricScript = pkgs.writeShellScript "autoupgrade-write-metric" ''
    set -euo pipefail
    dir="${textfileDir}"
    tmp="$dir/autoupgrade.prom.$$"
    {
      echo "# HELP node_autoupgrade_success Whether the last completed NixOS auto-upgrade run succeeded (1) or failed (0)."
      echo "# TYPE node_autoupgrade_success gauge"
      echo "node_autoupgrade_success $1"
      echo "# HELP node_autoupgrade_last_run_timestamp_seconds Unix time of the last completed NixOS auto-upgrade run."
      echo "# TYPE node_autoupgrade_last_run_timestamp_seconds gauge"
      echo "node_autoupgrade_last_run_timestamp_seconds $(${pkgs.coreutils}/bin/date +%s)"
    } > "$tmp"
    mv "$tmp" "$dir/autoupgrade.prom"
  '';

  # Records the wall-clock time at which a real upgrade build started. Written
  # from an ExecStartPre, which systemd runs only *after* the unit's
  # ExecCondition has passed -- i.e. only when there actually is something to
  # upgrade. The daily no-op check fails the condition and so never reaches this.
  # Compared against node_autoupgrade_last_run_timestamp_seconds (the end time)
  # to tell whether a build is currently in flight, without any time heuristic.
  startMetricScript = pkgs.writeShellScript "autoupgrade-start-metric" ''
    set -euo pipefail
    dir="${textfileDir}"
    tmp="$dir/autoupgrade-start.prom.$$"
    {
      echo "# HELP node_autoupgrade_start_timestamp_seconds Unix time the last NixOS auto-upgrade build started (after the upgrade-needed check passed)."
      echo "# TYPE node_autoupgrade_start_timestamp_seconds gauge"
      echo "node_autoupgrade_start_timestamp_seconds $(${pkgs.coreutils}/bin/date +%s)"
    } > "$tmp"
    mv "$tmp" "$dir/autoupgrade-start.prom"
  '';

  # Records whether auto-upgrade is actually active (1) or disabled, e.g. by a
  # dirty git deploy (0). The value is the build-time `enabled` flag, so it only
  # changes on a switch; written atomically.
  statusMetricScript = pkgs.writeShellScript "autoupgrade-status-metric" ''
    set -euo pipefail
    dir="${textfileDir}"
    tmp="$dir/autoupgrade-enabled.prom.$$"
    {
      echo "# HELP node_config_autoupgrade_enabled Whether NixOS auto-upgrade is active (1) or disabled, e.g. by a dirty git deploy (0)."
      echo "# TYPE node_config_autoupgrade_enabled gauge"
      echo "node_config_autoupgrade_enabled ${if cfg.enabled then "1" else "0"}"
    } > "$tmp"
    mv "$tmp" "$dir/autoupgrade-enabled.prom"
  '';
in
{
  options.my.system.autoUpgrade = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to periodically upgrade NixOS to the latest
        version. If enabled, a systemd timer will run
        `nixos-rebuild switch` once a day.
      '';
    };
    enabled = lib.mkOption {
      type = lib.types.bool;
      readOnly = true;
      default = cfg.enable && (builtins.hasAttr "rev" inputs.self);
      description = ''
        Whether autoupgrade is actually enabled. This is true only when
        both `enable` is true and the system is running from a clean git revision.
      '';
    };
    operation = lib.mkOption {
      type = lib.types.enum [
        "switch"
        "boot"
      ];
      default = "switch";
      example = "boot";
      description = ''
        Whether to run
        `nixos-rebuild switch` or run
        `nixos-rebuild boot`
      '';
    };
    flake = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "github:kloenk/nix";
      description = ''
        The Flake URI of the NixOS configuration to build.
      '';
    };
    flags = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "-I"
        "stuff=/home/alice/nixos-stuff"
        "--option"
        "extra-binary-caches"
        "http://my-cache.example.org/"
      ];
      description = ''
        Any additional flags passed to {command}`nixos-rebuild`.

        If you are using flakes and use a local repo you can add
        {command}`[ "--update-input" "nixpkgs" "--commit-lock-file" ]`
        to update nixpkgs.
      '';
    };
    dates = lib.mkOption {
      type = lib.types.str;
      default = "04:40";
      example = "daily";
      description = ''
        How often or when upgrade occurs. For most desktop and server systems
        a sufficient upgrade frequency is once a day.

        The format is described in
        {manpage}`systemd.time(7)`.
      '';
    };
    randomizedDelaySec = lib.mkOption {
      default = "0";
      type = lib.types.str;
      example = "45min";
      description = ''
        Add a randomized delay before each automatic upgrade.
        The delay will be chosen between zero and this value.
        This value must be a time span in the format specified by
        {manpage}`systemd.time(7)`
      '';
    };

    fixedRandomDelay = lib.mkOption {
      default = false;
      type = lib.types.bool;
      example = true;
      description = ''
        Make the randomized delay consistent between runs.
        This reduces the jitter between automatic upgrades.
        See {option}`randomizedDelaySec` for configuring the randomized delay.
      '';
    };
    maxLoad = lib.mkOption {
      type = lib.types.nullOr lib.types.number;
      default = 0.5;
      example = null;
      description = ''
        Defer a pending upgrade while the 5-minute load average per CPU is
        above this, so a switch, and the service restarts it brings, waits
        for a quiet moment; a later timer run tries again. `null` upgrades
        however busy the system is.
      '';
    };
    maxDeferral = lib.mkOption {
      type = lib.types.ints.positive;
      default = 24 * 60 * 60;
      description = ''
        Seconds a pending upgrade may be deferred by {option}`maxLoad`,
        counted from the first run that found the system busy. Past it the
        upgrade goes ahead however busy the system is, so steady load can't
        hold upgrades off for good.
      '';
    };
    persistent = lib.mkOption {
      default = true;
      type = lib.types.bool;
      example = false;
      description = ''
        Takes a boolean argument. If true, the time when the service
        unit was last triggered is stored on disk. When the timer is
        activated, the service unit is triggered immediately if it
        would have been triggered at least once during the time when
        the timer was inactive. Such triggering is nonetheless
        subject to the delay imposed by RandomizedDelaySec=. This is
        useful to catch up on missed runs of the service when the
        system was powered down.
      '';
    };
  };
  config = lib.mkMerge [
    # Exports node_config_autoupgrade_enabled for every host that *wants*
    # auto-upgrade (cfg.enable), carrying the effective `enabled` value. Gated on
    # enable rather than enabled so a dirty deploy (enabled=false) still reports
    # 0 instead of dropping the series, which would read as "host offline"
    # rather than "auto-upgrade disabled". Requires my.monitoring.client (it owns
    # the textfile directory), which every auto-upgrading host enables.
    (lib.mkIf cfg.enable {
      # Build-time-static value, so no timer: a oneshot (RemainAfterExit) re-runs
      # on each switch where `enabled` changed (its ExecStart path changes) and
      # on boot; the textfile otherwise persists in /var/lib.
      systemd.services.autoupgrade-status = {
        description = "Export the auto-upgrade enabled-state metric for Prometheus";
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = statusMetricScript;
        };
      };
    })

    (lib.mkIf cfg.enabled {
      system.autoUpgrade = {
        enable = true;
        inherit (cfg)
          operation
          flake
          flags
          dates
          randomizedDelaySec
          fixedRandomDelay
          persistent
          ;
      };

      systemd.services.nixos-upgrade = {
        # Root's store resolves to "auto", i.e. the local store, so nix would
        # run in-process without the S3 cache credentials only the daemon
        # loads (common.nix) -- every substitution then fails with HTTP 401
        # and `fallback = true` silently rebuilds it from source instead.
        environment.NIX_REMOTE = "daemon";

        serviceConfig = {
          # Holds busy-since, when the load first deferred a pending upgrade.
          StateDirectory = "nixos-upgrade";
          CPUSchedulingPolicy = "idle";
          IOSchedulingClass = "idle";

          # Runs only once ExecCondition below has passed, so it marks the start
          # of a real upgrade build. Leading "-" keeps a metric-write failure from
          # aborting the upgrade itself.
          ExecStartPre = "-${startMetricScript}";

          # Decides whether there is anything to upgrade, and encodes *why* not
          # in the exit status, which the framework's bar shows. systemd records
          # this status on the unit; read it back with
          # `systemctl show -p ExecCondition`. Exit codes:
          #   0  proceed with the upgrade
          #   1  already up to date
          #   2  local commit is ahead of the branch (PR not merged)
          #   3  local commit missing on the remote (not pushed)
          #   4  GitHub unreachable / rate-limited
          #   5  rolled back, or running a `nixos-rebuild test` build
          #   6  main's build for this host is not fully in the binary cache yet
          #   7  the system is busy (load above maxLoad), for up to maxDeferral
          # 255  main failed to evaluate, or the binary cache is unreachable
          # systemd treats 1..254 as "skipped" and 255 as "failed". (A battery
          # skip is handled by ConditionACPower below, which stops the unit
          # before it ever runs, so it does not reach this script.)
          ExecCondition = pkgs.writeShellScript "check-upgrade-conditions" ''
            # Someone chose these, so hold off until they switch forward by hand:
            # a rollback points the profile below its newest generation, and a
            # test build is no generation at all. A switch that failed after
            # moving the profile, or an older generation picked at boot, leaves
            # the profile on the newest and the running system on an older one:
            # those go on upgrading, so the next run retries.
            profiles=/nix/var/nix/profiles
            newest="$(${pkgs.coreutils}/bin/ls -dv "$profiles"/system-*-link | ${pkgs.coreutils}/bin/tail -n1)"
            if [ "$(${pkgs.coreutils}/bin/readlink -f "$profiles/system")" != "$(${pkgs.coreutils}/bin/readlink -f "$newest")" ]; then
                echo "Rolled back from the newest generation. Skipping until a manual switch."
                exit 5
            fi
            running="$(${pkgs.coreutils}/bin/readlink -f /run/current-system)"
            known=
            for gen in "$profiles"/system-*-link "$profiles"/system-*-link/specialisation/*; do
                [ "$(${pkgs.coreutils}/bin/readlink -f "$gen")" = "$running" ] && known=1 && break
            done
            if [ -z "$known" ]; then
                echo "Running a build that is no generation (nixos-rebuild test). Skipping until a manual switch."
                exit 5
            fi
            ${
              if cfg.operation == "boot" then
                ''
                  # What the next boot brings is the profile (the newest
                  # generation, as checked above), not the running system, so
                  # compare that: once main is staged, nothing is left to do
                  # until a switch or reboot applies it.
                  deployed="$("$profiles/system/sw/bin/nixos-version" --configuration-revision)"
                ''
              else
                ''
                  deployed=${lib.escapeShellArg rev}
                ''
            }
            compare="$(${pkgs.curl}/bin/curl -s "https://api.github.com/repos/lorenzbischof/nixfiles/compare/HEAD...$deployed")"
            status="$(${pkgs.jq}/bin/jq -r .status <<< "$compare")"
            busySince=/var/lib/nixos-upgrade/busy-since
            if [ "$status" != "behind" ] && [ "$status" != "diverged" ]; then
                ${pkgs.coreutils}/bin/rm -f "$busySince"
            fi
            if [ "$status" = "behind" ] || [ "$status" = "diverged" ]; then
                head="$(${pkgs.jq}/bin/jq -r .base_commit.sha <<< "$compare")"
                # CI caches the runtime closure of the revisionless toplevel. The
                # live one differs only where it embeds the revision, which this
                # host builds itself.
                out="$(nix eval --raw \
                    "${cfg.flake}/$head#nixosConfigurations.${config.networking.hostName}.config.system.build.toplevelWithoutRevision.outPath")" || exit 255
                # The output path, not the derivation: a derivation lists its
                # allowSubstitutes = false parts as to be built even when the
                # cache has them. A bare path can only be fetched, and any path
                # of its closure the cache lacks, e.g. while CI is still
                # uploading, is reported as one it doesn't know how to build.
                # The dry run exits 0 either way. The TTL makes the daemon ask
                # again about misses it cached on an earlier run (--refresh
                # would not reach the daemon).
                dry="$(nix build --dry-run --option narinfo-cache-negative-ttl 0 "$out" 2>&1)" || exit 255
                if [[ $dry == *"disabling binary cache"* ]]; then
                    echo "A binary cache is unreachable:"
                    echo "$dry"
                    exit 255
                elif [[ $dry == *"don't know how to build"* ]]; then
                    echo "Build of $head is not fully in the binary cache yet. Waiting."
                    exit 6
                fi
                ${lib.optionalString (cfg.maxLoad != null) ''
                  read -r _ load _ < /proc/loadavg
                  cpus="$(${pkgs.coreutils}/bin/nproc)"
                  if ${pkgs.gawk}/bin/awk -v l="$load" -v c="$cpus" 'BEGIN { exit !(l > c * ${toString cfg.maxLoad}) }'; then
                      [ -e "$busySince" ] || ${pkgs.coreutils}/bin/touch "$busySince"
                      deferred=$(( $(${pkgs.coreutils}/bin/date +%s) - $(${pkgs.coreutils}/bin/stat -c %Y "$busySince") ))
                      if [ "$deferred" -lt ${toString cfg.maxDeferral} ]; then
                          echo "System busy (5-minute load $load on $cpus CPUs). Deferring the upgrade."
                          exit 7
                      fi
                      echo "System busy, but the upgrade has waited ''${deferred}s. Going ahead."
                  fi
                  ${pkgs.coreutils}/bin/rm -f "$busySince"
                ''}
                echo "Commit $deployed is $status relative to the default branch. Updating..."
            elif [ "$status" = "ahead" ]; then
                echo "Commit $deployed is ahead of the default branch. Did you merge your PR?"
                exit 2
            elif [ "$status" = "identical" ]; then
                echo "Already up to date. Skipping."
                exit 1
            elif [ "$status" = "404" ]; then
                echo "Commit $deployed does not exist on remote. Did you push your changes?"
                exit 3
            else
                echo "Did not receive a response. Maybe you are rate-limited?"
                exit 4
            fi
          '';
        };
        # Prefer not to autoupgrade when on battery
        unitConfig.ConditionACPower = true;

        onSuccess = [ "metric-upgrade-success.service" ];
        onFailure = [ "metric-upgrade-failure.service" ];
      };

      systemd.services."metric-upgrade-success" = {
        script = ''
          # A skipped run (e.g. on battery, already up to date) is neither a
          # success nor a failure, so leave the last recorded outcome untouched.
          if [ "$(systemctl show nixos-upgrade -p ConditionResult --value)" = "no" ]; then
            exit 0
          fi
          ${upgradeMetricScript} 1
        '';
      };

      systemd.services."metric-upgrade-failure" = {
        script = "${upgradeMetricScript} 0";
      };

    })
  ];
}
