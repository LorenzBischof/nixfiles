import QtQuick
import Quickshell.Io

// Where this host's auto-upgrade stands, from the nixos-upgrade unit
// (modules/nixos/autoupgrade.nix): whether a run is going, whether the last
// one failed, and why its check skipped, which the check gives as its exit
// status.
BarModule {
    id: root

    property var unit: null

    readonly property bool running: root.unit?.active === "activating"
    // Past the check: a real upgrade, not the quick look every few minutes.
    readonly property bool upgrading: root.running && root.condition === 0
    // A skip by the check is "exec-condition", not a failure.
    readonly property bool failed: !["success", "exec-condition"].includes(root.unit?.result ?? "success")
    readonly property var condition: root.unit?.condition ?? null

    visible: Config.autoUpgrade

    text: {
        if (root.unit === null)
            return "󰨹";
        if (root.upgrading)
            return "󰅢";
        if (root.failed)
            return "󰧠";
        // Not upgrading on its own: off, paused, or deployed from a commit
        // main doesn't have. The colour and tooltip tell them apart.
        if (root.unit.load !== "loaded" || [2, 3, 5].includes(root.condition))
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
        // Paused is a choice someone made; an unmerged or unpushed commit is
        // something to act on.
        if (root.condition === 5)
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
        switch (root.condition) {
        case 2:
            return "Deployed commit is ahead of main. Merge the PR to resume.";
        case 3:
            return "Deployed commit is not on GitHub. Push it, or switch to main, to resume.";
        case 4:
            return "Up to date as of the last check that reached GitHub";
        case 5:
            return "Paused after a rollback or test build. Switch forward to resume.";
        default:
            return "Up to date";
        }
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

    Process {
        id: watch

        running: Config.autoUpgrade
        command: [Config.unitWatch, "system", "nixos-upgrade.service"]

        stdout: SplitParser {
            onRead: line => {
                try {
                    root.unit = JSON.parse(line);
                } catch (e) {
                    root.unit = null;
                }
            }
        }

        // The subscription is the only thing keeping this current; a restart
        // greets with the state again.
        onExited: watchRestart.restart()
    }

    Timer {
        id: watchRestart

        interval: 5000
        onTriggered: watch.running = true
    }
}
