{
  config,
  lib,
  pkgs,
  osConfig,
  ...
}:
let
  colors = lib.mapAttrs (_: c: "#${c}") config.my.theme.palette;

  # fw-fanctrl is a Framework service, configured at the system level. Without it
  # the path is empty and the battery dropdown leaves its fan section out.
  fwFanctrl = lib.optionalString osConfig.hardware.fw-fanctrl.enable (
    lib.getExe osConfig.hardware.fw-fanctrl.package
  );

  # Follows a systemd unit: the always-on dictation unit and the auto-upgrade,
  # each shown only on a host that has it.
  unitWatch = pkgs.writers.writePython3Bin "unit-watch" {
    libraries = [ pkgs.python3Packages.jeepney ];
  } (builtins.readFile ./unit-watch.py);

  # What the upgrade dropdown shows, read when it opens and when a run ends
  # under it: the running system's revision and generation, when that
  # generation was made and when the last check finished, and from GitHub the
  # commit's message and how far main has moved past it, with links to the
  # commit and to its comparison against main. Human-paced, so the
  # unauthenticated rate limit it shares with the upgrade's own check is not
  # at risk. The repo is the one that check compares against
  # (modules/nixos/autoupgrade.nix).
  upgradeInfo = pkgs.writeShellApplication {
    name = "upgrade-info";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
      pkgs.systemd
    ];
    text = ''
      repo=LorenzBischof/nixfiles
      rev=$(/run/current-system/sw/bin/nixos-version --configuration-revision 2>/dev/null || true)
      running=$(readlink -f /run/current-system)
      generation=null
      switched=null
      # A specialisation counts as the generation it belongs to.
      for link in /nix/var/nix/profiles/system-*-link; do
        for system in "$link" "$link"/specialisation/*; do
          if [ "$(readlink -f "$system")" = "$running" ]; then
            generation=$(basename "$link" | cut -d- -f2)
            # The link is made with the generation, by the switch or boot
            # that installed it.
            switched=$(stat -c %Y "$link")
            break 2
          fi
        done
      done
      checked=$(systemctl show -P InactiveEnterTimestamp --timestamp=unix nixos-upgrade.service 2>/dev/null || true)
      checked=''${checked#@}
      [ -n "$checked" ] || checked=null

      commit=null
      # A dirty tree's revision ends in -dirty and is on no remote. Whatever
      # stops the lookup -- unpushed, offline, rate-limited -- the bar's
      # summary row already says, from the upgrade's own check.
      if [[ "$rev" =~ ^[0-9a-f]{40}$ ]]; then
        # base_commit is the deployed one; ahead_by counts what main has
        # beyond it. per_page trims the commit list, not the file list, so
        # far behind main this is a larger download.
        commit=$(curl -sf --max-time 10 "https://api.github.com/repos/$repo/compare/$rev...HEAD?per_page=1" \
          | jq -c '{message: .base_commit.commit.message, date: .base_commit.commit.committer.date, status, behind: .ahead_by, url: .base_commit.html_url, compare: .html_url}' \
          2>/dev/null) || commit=null
      fi

      jq -nc \
        --arg rev "$rev" \
        --argjson generation "$generation" \
        --argjson switched "$switched" \
        --argjson checked "$checked" \
        --argjson commit "$commit" \
        '{rev: $rev, generation: $generation, switched: $switched, checked: $checked,
          commit: $commit}'
    '';
  };

  # Whether the next boot brings a generation the running system isn't, as
  # an upgrade with operation "boot" leaves it. Only when that is the newest
  # generation: a profile rolled back below it is not an upgrade to offer. A
  # running specialisation counts as the generation it belongs to.
  upgradeStaged = pkgs.writeShellApplication {
    name = "upgrade-staged";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      profiles=/nix/var/nix/profiles
      profile=$(readlink -f "$profiles/system")
      running=$(readlink -f /run/current-system)
      # ls -v for the numeric order; the names are system-N-link.
      # shellcheck disable=SC2012
      newest=$(ls -dv "$profiles"/system-*-link | tail -n1)
      staged=false
      if [ "$profile" = "$(readlink -f "$newest")" ]; then
        staged=true
        for system in "$profile" "$profile"/specialisation/*; do
          [ "$(readlink -f "$system")" = "$running" ] && staged=false
        done
      fi
      echo "$staged"
    '';
  };

  idleInhibitUnit = "idle-inhibit.service";

  # Reports the reasons of every active idle inhibitor, and whether the one
  # `idleInhibitToggle` manages is among them.
  idleInhibitStatus = pkgs.writeShellApplication {
    name = "idle-inhibit-status";
    runtimeInputs = [
      pkgs.jq
      pkgs.systemd
    ];
    text = ''
      ours=false
      if systemctl --user --quiet is-active ${lib.escapeShellArg idleInhibitUnit}; then
        ours=true
      fi

      # --what filters --list and --json prints the fields rather than a
      # column layout, both since systemd 260. The table this used to scan
      # with awk put WHY between a WHAT it had to find and a MODE it had to
      # count back from, which is exactly the parse a machine-readable form
      # removes.
      # `jq -s` because a --list that matches nothing prints nothing at all
      # rather than an empty array, and a bare filter over no input emits no
      # object and still exits 0 -- so the module would be handed an empty
      # string to parse exactly when it should be told that nothing inhibits
      # idle. Slurping turns both cases into an array to index.
      #
      # stderr is left alone: a broken query should say so in the journal
      # rather than be indistinguishable from that same answer.
      systemd-inhibit --list --no-pager --what=idle --json=short \
        | jq -sc --argjson ours "$ours" '{reasons: (.[0] // [] | map(.why)), ours: $ours}' \
        || echo "{\"reasons\": [], \"ours\": $ours}"
    '';
  };

  # What the bar watches instead of polling: logind publishes BlockInhibited
  # and NCurrentInhibitors on its manager, and emits a PropertiesChanged
  # carrying both on every inhibitor taken or dropped. The count is the
  # load-bearing half -- a second app taking idle while one already holds it
  # leaves the union at "idle" and would otherwise be silent.
  #
  # `gdbus monitor` rather than `dbus-monitor` or `busctl monitor`: those two
  # ask for org.freedesktop.DBus.Monitoring, which the system bus policy grants
  # to root alone. Passing --dest makes gdbus a plain signal subscriber, which
  # any user may be.
  idleInhibitWatch = pkgs.writeShellApplication {
    name = "idle-inhibit-watch";
    runtimeInputs = [ pkgs.glib ];
    text = ''
      exec gdbus monitor --system \
        --dest org.freedesktop.login1 \
        --object-path /org/freedesktop/login1
    '';
  };

  idleInhibitToggle = pkgs.writeShellApplication {
    name = "idle-inhibit-toggle";
    runtimeInputs = [ pkgs.systemd ];
    text = ''
      if systemctl --user --quiet is-active ${lib.escapeShellArg idleInhibitUnit}; then
        systemctl --user stop ${lib.escapeShellArg idleInhibitUnit}
      else
        systemd-run --user \
          --unit=${lib.escapeShellArg (lib.removeSuffix ".service" idleInhibitUnit)} \
          --description="Manual idle inhibitor" \
          --collect \
          ${pkgs.systemd}/bin/systemd-inhibit \
            --what=handle-lid-switch:idle:sleep \
            --mode=block \
            --why="Manual idle inhibitor" \
            ${pkgs.coreutils}/bin/sleep infinity
      fi
    '';
  };

  # quickshell probes for NetworkManager's bus name exactly once, when its
  # Networking singleton is first touched, and never retries: qml.cpp deletes
  # the backend outright unless `proxy->isValid()`. If the name is not there
  # yet it logs "Could not find an available backend" and leaves the device
  # list empty for the life of the process, so NetworkStatus is stuck on the
  # red disconnected icon. Losing that race is easy during a `just switch`,
  # which restarts NetworkManager and the user units without ordering between
  # them. A user unit cannot order itself after a system unit, so wait for the
  # bus name instead.
  #
  # This only covers quickshell starting *before* NetworkManager. NetworkManager
  # restarting afterwards is a separate bug, fixed by the patch below.
  waitForNetworkManager = pkgs.writeShellApplication {
    name = "wait-for-networkmanager";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.systemd
    ];
    text = ''
      # Ask the bus daemon, not NetworkManager: this stays cheap and cannot be
      # tripped up by NetworkManager's own dbus policy or by it still starting.
      for _ in $(seq 300); do
        if busctl --system call org.freedesktop.DBus /org/freedesktop/DBus \
          org.freedesktop.DBus NameHasOwner s org.freedesktop.NetworkManager \
          2>/dev/null | grep -q 'b true'; then
          exit 0
        fi
        sleep 0.1
      done
      echo "NetworkManager did not appear on the system bus within 30s; the bar's network module will be dead" >&2
    '';
  };

  # The three upstream fixes this used to carry as local patches
  # (nm-service-watcher, nm-omitted-mode, scriptmodel-native-types) are now in
  # the 0.3.2 release nixpkgs packages, so the override that applied them is
  # gone along with the patch files.
  quickshell = pkgs.quickshell;

  # sway's only handle on the Fn key overlay. A keybinding can only exec a
  # process, so the Right-Ctrl binding goes through quickshell's IPC socket to
  # reach the already-running shell. The config name has to match the one the
  # unit launches, hence -c bar.
  fnOverlay = pkgs.writeShellApplication {
    name = "fn-overlay";
    runtimeInputs = [ quickshell ];
    text = ''
      # The IPC functions are open/close rather than show/hide: `qs ipc call`
      # takes the function name as a positional, and a positional matching a
      # sibling subcommand -- show, call, wait, listen, prop -- is parsed as
      # that subcommand instead, so `ipc call fnOverlay show` prints the
      # target's function list and exits 0 without calling anything. The
      # readable verbs stay on this side of the translation.
      case "''${1-}" in
      show) fn=open ;;
      hide) fn=close ;;
      toggle) fn=toggle ;;
      *)
        echo "usage: fn-overlay show|hide|toggle" >&2
        exit 2
        ;;
      esac

      exec qs -c bar ipc call fnOverlay "$fn"
    '';
  };

  # The other half of what a media key does, run once the volume or brightness
  # itself has been set: sway execs this and it pokes the running shell into
  # putting the new level on screen. Replaces wob, which the keys used to pipe a
  # bare percentage to over a fifo.
  #
  # Volume needs no value -- the shell reads it back off Pipewire, mute flag and
  # all. Brightness has no such service, so it is read here. The binding only
  # gets this far once brillo's fade has finished, so the read reports the level
  # being settled on rather than a frame of the ramp.
  osd = pkgs.writeShellApplication {
    name = "osd";
    runtimeInputs = [
      quickshell
      pkgs.brillo
      pkgs.gawk
    ];
    text = ''
      case "''${1-}" in
      volume)
        exec qs -c bar ipc call osd volume
        ;;
      brightness)
        # -q is the scale the keys step, but it is anchored at raw 1, so it
        # bottoms out at the min cap's share of it rather than at 0 -- 77% with
        # the cap in ../default.nix. -qc reports the cap on that same scale, so
        # rescaling between the two costs plain arithmetic rather than logs of
        # raw values, and puts 0% on the cap. With no cap brillo reports it as
        # raw 1, which is 0 on this scale, and the rescale does nothing.
        #
        # Through variables rather than straight into the arguments: errexit
        # does not look at a command substitution used as an argument, so a
        # brillo that cannot reach the backlight would otherwise put an empty
        # level on screen instead of nothing at all.
        level="$(brillo -qG)"
        floor="$(brillo -qcG)"
        level="$(awk -v level="$level" -v floor="$floor" 'BEGIN {
          if (floor >= 100) { print 100; exit }
          pct = (level - floor) / (100 - floor) * 100
          if (pct < 0) pct = 0
          if (pct > 100) pct = 100
          printf "%.2f\n", pct
        }')"
        exec qs -c bar ipc call osd brightness "$level"
        ;;
      *)
        echo "usage: osd volume|brightness" >&2
        exit 2
        ;;
      esac
    '';
  };

  # Everything the QML needs from Nix: the colour palette, and absolute paths to
  # the helpers the bar shells out to.
  configQml = pkgs.writeText "Config.qml" ''
    pragma Singleton

    import QtQuick
    import Quickshell

    Singleton {
        id: root

        readonly property string fontFamily: "DejaVu Sans Mono"
        readonly property int fontPointSize: 14

        readonly property int modulePadding: 8
        readonly property int moduleSpacing: 4
        readonly property int verticalPadding: 5
        readonly property int edgeMargin: 10
        readonly property int barHeight: Math.ceil(metrics.height) + root.verticalPadding * 2

        // Panels hung under a bar module. Square, and bordered along the edge
        // that meets the bar at the same 5px sway gives a window, so a module
        // and its panel read as two tiled windows rather than a floating card.
        // The other edges stay a hairline: a 5px ring reads as a slab at this
        // size. Text sits a step brighter than in the bar, since it is read
        // rather than glanced at.
        readonly property int popupOutline: 1
        readonly property int popupBorder: 5
        readonly property int tooltipPadding: 10
        readonly property int menuWidth: Math.ceil(metrics.averageCharacterWidth) * 26
        readonly property int menuPadding: 12
        readonly property int menuSpacing: 6
        readonly property int menuRowHeight: Math.ceil(metrics.height) + 8
        readonly property int menuIconWidth: Math.ceil(metrics.averageCharacterWidth) * 2
        readonly property int menuValueWidth: Math.ceil(metrics.averageCharacterWidth) * 4
        readonly property int menuGrooveHeight: 4
        readonly property int menuHandleWidth: 8
        readonly property int menuHandleHeight: 18

        // The Fn legend is a 1:1 picture of the physical function row: each
        // glyph sits directly above the key it describes. Geometry is therefore
        // in millimetres, and FnOverlay.qml scales it by the panel's own width
        // -- which keeps a key where it is whether kanshi has the display at
        // scale 2 (docked) or sway's default 1 (undocked). The built-in display
        // is 13.5" at 3:2, so 285.3 mm across.
        //
        // Framework publishes no key dimensions, and no photo of theirs is
        // square-on enough to measure off, so the four below are estimates.
        // Measure the real keyboard and correct them:
        //
        //   fnRowWidthMm   left edge of Esc to right edge of Delete
        //   fnKeySpanMm    left edge of F1 to right edge of F12
        //   fnKeyWidthMm   one F key's cap, across
        //   fnKeyHeightMm  one F key's cap, top to bottom -- they are flat
        //                  rather than square, and only set the glyph size
        //
        // Everything else follows from those: the F row pitch is
        // (span - width) / 11, and Esc and Delete, which are wider than an F
        // key, centre in whatever is left at each end.
        readonly property real builtinPanelWidthMm: 285.3
        readonly property real fnRowWidthMm: 276.0
        readonly property real fnKeySpanMm: 227.2
        readonly property real fnKeyWidthMm: 15.3
        readonly property real fnKeyHeightMm: 8.0

        // Keycap corner, and the glyphs sitting on them -- also millimetres.
        // Both glyph sizes are set against the 8 mm cap height rather than the
        // width, since that is what they have to fit inside.
        readonly property real fnKeyRadiusMm: 1.0
        readonly property real fnIconMm: 5.5
        readonly property real fnCapTextMm: 3.2
        readonly property real fnBottomMarginMm: 4.0

        readonly property color background: ${builtins.toJSON colors.base00}
        readonly property color surface: ${builtins.toJSON colors.base01}
        readonly property color overlay: ${builtins.toJSON colors.base02}
        readonly property color subtle: ${builtins.toJSON colors.base03}
        // sway's unfocused window border, carried by a panel's top edge except
        // under the module it belongs to, which is marked in the accent.
        readonly property color unfocused: ${builtins.toJSON colors.base03}
        readonly property color foreground: ${builtins.toJSON colors.base04}
        readonly property color accent: ${builtins.toJSON colors.base0D}
        readonly property color accentForeground: ${builtins.toJSON colors.base05}
        readonly property color alert: ${builtins.toJSON colors.base08}
        readonly property color ok: ${builtins.toJSON colors.base0B}
        readonly property color warning: ${builtins.toJSON colors.base0A}

        // Popup text, brighter than the bar so a panel stays readable at rest.
        // One step up the ramp from the bar's own three tones, so even the dim
        // role -- icons, headings, slider values -- clears the bar's foreground.
        readonly property color popupText: ${builtins.toJSON colors.base06}
        readonly property color popupTextDim: ${builtins.toJSON colors.base05}
        readonly property color popupTextStrong: ${builtins.toJSON colors.base07}

        // Signal strength, as an empty ring plus four filled steps. The locked
        // ramp is the same glyph family with a padlock, so a secured network
        // reads as secured without spending a second column on it.
        readonly property var wifiIcons: ["󰤯", "󰤟", "󰤢", "󰤥", "󰤨"]
        readonly property var wifiLockedIcons: ["󰤬", "󰤡", "󰤤", "󰤧", "󰤪"]

        readonly property var batteryIcons: ["󰂎", "󰁺", "󰁻", "󰁼", "󰁽", "󰁾", "󰁿", "󰂀", "󰂁", "󰂂", "󰁹"]
        readonly property var volumeIcons: ["󰕿", "󰖀", "󰕾"]

        // The same three-step shape as the volume ramp, drawn with the glyphs
        // the Fn legend already prints on the two brightness keys.
        readonly property var brightnessIcons: ["󰃞", "󰃟", "󰃠"]

        // Shared by the bar module and the volume dropdown so a level always
        // draws the same icon in both places.
        function volumeIcon(volume: real, muted: bool): string {
            if (muted)
                return "󰝟";
            if (volume <= 0)
                return "󰝞";
            const icons = root.volumeIcons;
            return icons[Math.min(icons.length - 1, Math.floor(volume * icons.length))];
        }

        // Brightness has no bar module of its own, only the readout the
        // brightness keys put up, but it picks its icon the same way the volume
        // ramp does so the two readouts are built alike.
        function brightnessIcon(level: real): string {
            const icons = root.brightnessIcons;
            return icons[Math.max(0, Math.min(icons.length - 1, Math.floor(level * icons.length)))];
        }

        // Signal strength as a 0-4 bar count. The wifi menu orders rows on this
        // rather than the raw strength, so a network only changes place when its
        // icon changes too -- otherwise rows shuffle under the pointer as the
        // strength jitters between scans.
        function wifiBars(strength: real): int {
            return Math.max(0, Math.min(4, Math.ceil(strength * 4)));
        }

        // Shared by the bar module and the wifi dropdown so a level always draws
        // the same icon in both places.
        function wifiIcon(strength: real, locked: bool): string {
            return (locked ? root.wifiLockedIcons : root.wifiIcons)[root.wifiBars(strength)];
        }

        // Shared by the bar module and the battery dropdown so a level always
        // draws the same icon in both places.
        function batteryIcon(percentage: int, charging: bool, full: bool): string {
            if (full)
                return "󱈑";
            if (charging)
                return "󰂄";
            const icons = root.batteryIcons;
            return icons[Math.min(icons.length - 1, Math.floor(percentage / 10))];
        }

        // A time to full or empty, spelled the same way in the battery tooltip
        // and its dropdown. An hour of zero is dropped rather than printed:
        // under the hour the minutes are the whole of the answer.
        function durationText(seconds: real): string {
            const hours = Math.floor(seconds / 3600);
            const minutes = Math.floor(seconds % 3600 / 60);
            return hours > 0 ? `''${hours} h ''${minutes} min` : `''${minutes} min`;
        }

        // Device-type glyphs for the bluetooth menu, keyed by the freedesktop
        // icon name BlueZ reports. The list is deliberately short: anything
        // unnamed -- common before a device is paired -- and anything rarer
        // than these falls back to the plain bluetooth mark.
        readonly property var bluetoothIcons: ({
            "audio-card": "󰓃",
            "audio-headphones": "󰋋",
            "audio-headset": "󰋎",
            "computer": "󰌢",
            "input-gaming": "󰊖",
            "input-keyboard": "󰌌",
            "input-mouse": "󰍽",
            "multimedia-player": "󰓃",
            "phone": "󰄜",
            "printer": "󰐪",
            "video-display": "󰍹"
        })

        function bluetoothIcon(icon: string): string {
            return root.bluetoothIcons[icon] ?? "󰂯";
        }

        // Toasts are wider than a dropdown: a notification carries a sentence
        // rather than a device name. A body longer than the line cap is elided
        // -- nothing keeps the rest, so a sender with more to say than this
        // wanted a window.
        readonly property int notificationWidth: Math.ceil(metrics.averageCharacterWidth) * 42
        readonly property int notificationBodyLines: 8

        // Seconds a toast stays up when the sender names no timeout of its own.
        readonly property int notificationTimeout: 8

        // A sender's icon is drawn at one line of text, in the same column the
        // urgency mark would otherwise occupy -- an icon here is a mark beside a
        // sentence, not artwork on a card.
        readonly property int notificationIconSize: Math.ceil(metrics.height)

        // Urgency, low to critical, as the mark on a toast and the colour of
        // its rail. Three silhouettes rather than one family: an i, a bell, a
        // triangle, so the level reads before the summary does.
        readonly property var notificationIcons: ["󰋼", "󰂚", "󰀦"]
        readonly property var notificationAccents: [
            root.subtle,
            root.accent,
            root.alert
        ]

        // Clamped rather than indexed directly: urgency arrives over dbus, and
        // the spec's three values are what a well-behaved sender uses, not what
        // the bus guarantees.
        function notificationLevel(urgency: int): int {
            return Math.max(0, Math.min(2, urgency));
        }

        function notificationIcon(urgency: int): string {
            return root.notificationIcons[root.notificationLevel(urgency)];
        }

        function notificationAccent(urgency: int): color {
            return root.notificationAccents[root.notificationLevel(urgency)];
        }

        // The strip of level bars that appears left of the status icons while
        // voxtype is listening, oldest sample at the left. The daemon emits one
        // audio frame every 10 ms, so a bar folding five of them together is a
        // 50 ms column and the strip holds the last one and a quarter seconds.
        //
        // One line of the bar's own text height, and faded down: it is
        // confirmation that the microphone is live, caught out of the corner of
        // the eye while reading something else.
        readonly property int waveformBars: 24
        readonly property int waveformFramesPerBar: 5
        readonly property int waveformBarWidth: 2
        readonly property int waveformBarSpacing: 2
        readonly property real waveformOpacity: 0.55

        // How long one bar stands for, which is also the rate the strip
        // scrolls at -- the frames are 10 ms apart, so this is the cadence
        // silence has to be pushed at afterwards for the tail of a recording
        // to scroll off at the speed it scrolled on.
        readonly property int waveformBarInterval: root.waveformFramesPerBar * 10
        readonly property int waveformWidth: root.waveformBars * (root.waveformBarWidth + root.waveformBarSpacing) - root.waveformBarSpacing
        readonly property int waveformHeight: Math.ceil(metrics.height)

        // The strip is drawn against the loudest bar heard lately rather than
        // against full scale, so a microphone with its gain turned down still
        // fills the strip. That reference jumps straight up to a louder bar
        // and sinks back with this half-life, slowly enough that a pause
        // between sentences does not blow the room noise up to full height.
        // It never sinks below the floor: in a silent room there is nothing to
        // scale up, and below roughly -30 dBFS a peak is noise, not a voice.
        readonly property int waveformReferenceHalfLife: 3000
        readonly property real waveformReferenceFloor: 0.03
        readonly property real waveformReferenceDecay: Math.pow(0.5, root.waveformBarInterval / root.waveformReferenceHalfLife)

        readonly property string voxtype: ${builtins.toJSON (lib.getExe config.programs.voxtype.package)}
        readonly property string voxtypeAudioBridge: ${builtins.toJSON (lib.getExe' config.programs.voxtype.package "voxtype-audio-bridge")}
        readonly property string pavucontrol: ${builtins.toJSON (lib.getExe pkgs.pavucontrol)}
        readonly property string idleInhibitStatus: ${builtins.toJSON (lib.getExe idleInhibitStatus)}
        readonly property string idleInhibitToggle: ${builtins.toJSON (lib.getExe idleInhibitToggle)}
        readonly property string idleInhibitWatch: ${builtins.toJSON (lib.getExe idleInhibitWatch)}
        readonly property string fwFanctrl: ${builtins.toJSON fwFanctrl}
        readonly property string unitWatch: ${builtins.toJSON (lib.getExe unitWatch)}
        readonly property bool autoDictate: ${lib.boolToString config.my.programs.autoDictate.enable}
        readonly property bool autoDictateVoice: ${lib.boolToString config.my.programs.autoDictate.voice.enable}
        readonly property bool phoneLink: ${lib.boolToString config.my.programs.autoDictate.voice.phoneLink.enable}
        readonly property string autoDictateSettings: ${builtins.toJSON config.my.programs.autoDictate.settingsFile}
        // `enable` rather than `enabled`: a dirty deploy leaves the unit out,
        // which the module shows as auto-upgrade off.
        readonly property bool autoUpgrade: ${lib.boolToString osConfig.my.system.autoUpgrade.enable}
        readonly property string upgradeInfo: ${builtins.toJSON (lib.getExe upgradeInfo)}
        // Upgrades are staged, and switched to from the dropdown
        // (hosts/framework/nixos/autoupgrade.nix).
        readonly property bool upgradeStages: ${lib.boolToString (osConfig.my.system.autoUpgrade.operation == "boot")}
        readonly property string upgradeStaged: ${builtins.toJSON (lib.getExe upgradeStaged)}
        readonly property string systemctl: ${builtins.toJSON (lib.getExe' pkgs.systemd "systemctl")}

        FontMetrics {
            id: metrics

            font.family: root.fontFamily
            font.pointSize: root.fontPointSize
        }
    }
  '';

  # The passthru is for .claude/skills/quickshell-bar/lint.sh, which reads both
  # inputs with nix eval rather than building this x86_64-only config.
  shellConfig =
    pkgs.runCommand "quickshell-bar"
      {
        passthru = {
          qml = ./qml;
          config = configQml;
        };
      }
      ''
        mkdir -p $out
        cp ${./qml}/*.qml $out/
        cp ${configQml} $out/Config.qml
      '';
in
{
  programs.quickshell = {
    enable = true;
    package = quickshell;
    configs.bar = shellConfig;
    activeConfig = "bar";
    systemd.enable = true;
  };

  systemd.user.services.quickshell = {
    Unit = {
      # The generated unit runs the config by name, so a rebuild that only
      # touches QML leaves it byte-identical and nothing restarts the bar: it
      # keeps serving the shell it loaded at startup. quickshell's own live
      # reload does not cover this either, because it watches the config
      # through a symlink to an immutable store path.
      X-Restart-Triggers = [ shellConfig ];

      # Stop the bar with the session rather than leaving it behind, and do not
      # start it at all when there is no session to draw on.
      PartOf = [ "graphical-session.target" ];
      Requisite = [ "graphical-session.target" ];
    };

    Service.ExecStartPre = lib.getExe waitForNetworkManager;
  };

  home.packages = [
    fnOverlay
    osd
  ];
}
