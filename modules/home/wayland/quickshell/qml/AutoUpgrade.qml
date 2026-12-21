pragma ComponentBehavior: Bound

import QtQuick
import Quickshell.Io

// Where this host's auto-upgrade stands, from the nixos-upgrade unit
// (modules/nixos/autoupgrade.nix): whether a run is going, whether the last
// one failed, and why its check skipped, which the check gives as its exit
// status.
//
// A left click opens a dropdown (AutoUpgradeMenu.qml) with the deployed
// commit, its generation and the last check, a switch for the timer, and a
// row to upgrade now.
BarModule {
    id: root

    readonly property var unit: serviceWatch.current
    // The timer that runs it. Stopped from the dropdown, auto-upgrade is off
    // until the next switch or boot starts it again; an upgrade by hand still
    // runs. Not yet reported counts as on, so the bar never claims off
    // without having seen it.
    readonly property var timer: timerWatch.current
    readonly property bool scheduled: root.timer === null || root.timer.active === "active"

    readonly property bool running: root.unit?.active === "activating"
    // Past the check: a real upgrade, not the quick look every few minutes.
    readonly property bool upgrading: root.running && root.condition === 0
    // A skip by the check is "exec-condition", not a failure.
    readonly property bool failed: !["success", "exec-condition"].includes(root.unit?.result ?? "success")
    readonly property var condition: root.unit?.condition ?? null

    // What the dropdown shows beyond the unit, from Config.upgradeInfo. Kept
    // across openings, so a reopened panel shows the last answer while the
    // next one is fetched rather than a blank.
    property var info: null

    visible: Config.autoUpgrade

    text: {
        if (root.unit === null)
            return "󰨹";
        if (root.upgrading)
            return "󰅢";
        if (root.failed)
            return "󰧠";
        // Not upgrading on its own: timer stopped, unit not loaded, paused, or
        // deployed from a commit main doesn't have. The colour and tooltip tell them apart.
        if (root.unit.load !== "loaded" || !root.scheduled || [2, 3, 5].includes(root.condition))
            return "󰅣";
        return "󰅠";
    }
    textColor: {
        if (root.unit === null || root.unit.load !== "loaded")
            return Config.subtle;
        if (root.upgrading)
            return Config.ok;
        if (root.failed)
            return Config.alert;
        // Switched off or paused is a choice someone made; an unmerged or
        // unpushed commit is something to act on.
        if (!root.scheduled || root.condition === 5)
            return Config.accent;
        if ([2, 3].includes(root.condition))
            return Config.warning;
        return Config.foreground;
    }
    tooltipText: {
        if (root.unit === null)
            return "Auto-upgrade status unknown";
        if (root.unit.load !== "loaded")
            return "Auto-upgrade off: deployed from a dirty tree";
        if (root.running)
            return root.condition === null ? "Checking for an upgrade" : "Upgrading";
        if (root.failed)
            return "Last auto-upgrade failed: journalctl -u nixos-upgrade";
        if (!root.scheduled)
            return "Auto-upgrade switched off until the next switch or reboot";
        switch (root.condition) {
        case 2:
            return "Deployed commit is ahead of main. Merge the PR to resume.";
        case 3:
            return "Deployed commit is not on GitHub. Push it, or switch to main, to resume.";
        case 4:
            return "Up to date as of the last check that reached GitHub";
        case 5:
            return "Paused after a rollback or test build. Switch forward to resume.";
        case 6:
            return "Main is newer. Waiting for its build in the binary cache.";
        case 7:
            return "System busy. Upgrading once the load settles.";
        default:
            return "Up to date";
        }
    }

    // The dropdown's one-line version of the tooltip.
    readonly property string summary: {
        if (root.unit === null)
            return "Status unknown";
        if (root.unit.load !== "loaded")
            return "Off: dirty tree";
        if (root.running)
            return root.upgrading ? "Upgrading" : "Checking";
        if (root.failed)
            return "Last upgrade failed";
        if (!root.scheduled)
            return "Switched off";
        switch (root.condition) {
        case 2:
            return "Ahead of main";
        case 3:
            return "Not on GitHub";
        case 4:
            return "GitHub unreachable";
        case 5:
            return "Paused";
        case 6:
            return "Awaiting cache";
        case 7:
            return "System busy";
        default:
            return "Up to date";
        }
    }

    dropdown: menu

    Component {
        id: menu

        AutoUpgradeMenu {
            icon: root.text
            summary: root.summary
            running: root.running
            canStart: root.unit?.load === "loaded"
            scheduled: root.scheduled
            canSchedule: root.timer?.load === "loaded" && !schedule.running
            info: root.info

            onUpgradeNow: start.running = true
            // The verb is fixed at the click, not by a binding a queued
            // start would read later.
            onToggleSchedule: schedule.exec([Config.systemctl, root.scheduled ? "stop" : "start", "--no-ask-password", "nixos-upgrade.timer"])
            onOpenUrl: url => {
                Qt.openUrlExternally(url);
                root.closeDropdown();
            }
        }
    }

    // Read on each opening, and again when a run ends under an open panel,
    // since that is when the check time, and after an upgrade the whole
    // deployment, moves.
    onDropdownOpenChanged: if (root.dropdownOpen)
        root.refreshInfo()
    onRunningChanged: if (!root.running && root.dropdownOpen)
        root.refreshInfo()

    // Setting running on a query already under way does nothing, and its
    // answer would predate the run that just ended: start it over instead.
    function refreshInfo(): void {
        infoQuery.running = false;
        infoQuery.running = true;
    }

    Process {
        id: infoQuery

        command: [Config.upgradeInfo]

        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    root.info = JSON.parse(this.text);
                } catch (e) {
                    root.info = null;
                }
            }
        }
    }

    // A system unit: polkit lets the active session start this one without
    // asking (hosts/framework/nixos/autoupgrade.nix). --no-block, since the
    // upgrade itself takes minutes and the unit watch reports it as it goes.
    Process {
        id: start

        command: [Config.systemctl, "start", "--no-block", "--no-ask-password", "nixos-upgrade.service"]
    }

    Process {
        id: schedule
    }

    // Breathes while an upgrade is going, as AutoDictate does while it
    // records, and eases back to full when it ends.
    SequentialAnimation on opacity {
        running: root.upgrading
        loops: Animation.Infinite

        NumberAnimation {
            to: 0.3
            duration: 600
            easing.type: Easing.InOutSine
        }
        NumberAnimation {
            to: 1
            duration: 600
            easing.type: Easing.InOutSine
        }

        onRunningChanged: if (!running)
            settle.start()
    }

    NumberAnimation {
        id: settle

        target: root
        property: "opacity"
        to: 1
        duration: 200
        easing.type: Easing.OutSine
    }

    UnitWatch {
        id: serviceWatch

        bus: "system"
        unit: "nixos-upgrade.service"
        watching: Config.autoUpgrade
    }

    UnitWatch {
        id: timerWatch

        bus: "system"
        unit: "nixos-upgrade.timer"
        watching: Config.autoUpgrade
    }
}
