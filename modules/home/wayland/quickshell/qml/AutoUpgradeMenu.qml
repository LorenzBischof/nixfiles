import QtQuick
import Quickshell.Services.UPower

// Contents of the auto-upgrade dropdown: where the upgrade stands and what
// main has beyond it, what is deployed (the commit, its generation) and when
// it was last checked, a switch for the timer, a row that starts an upgrade
// now instead of at the next timer tick, and where upgrades are staged for the
// next boot, a row that switches to a staged one now.
Column {
    id: root

    // The module's state, and what its upgrade-info helper last reported.
    required property string icon
    required property string summary
    required property bool running
    required property bool canStart
    required property bool scheduled
    required property bool canSchedule
    required property var info
    required property bool stages
    required property bool staged
    required property bool switching

    signal upgradeNow
    signal switchNow
    signal toggleSchedule
    signal openUrl(string url)

    readonly property var commit: root.info?.commit ?? null
    readonly property bool ahead: root.commit?.status === "ahead"
    readonly property string subject: (root.commit?.message ?? "").split("\n")[0]

    // Relative times move on while the panel is open. The panel only exists
    // while it is, so this ticks for as long as someone is looking and no
    // longer.
    property real now: Date.now()

    function ago(ms: real): string {
        if (!ms)
            return "";
        const s = Math.max(0, (root.now - ms) / 1000);
        if (s < 60)
            return "just now";
        if (s < 3600)
            return `${Math.floor(s / 60)} min ago`;
        if (s < 86400)
            return `${Math.floor(s / 3600)} h ago`;
        return `${Math.floor(s / 86400)} d ago`;
    }

    spacing: Config.menuSpacing

    Timer {
        interval: 30000
        running: true
        repeat: true
        onTriggered: root.now = Date.now()
    }

    // How far main has moved past the deployed commit: what the next upgrade
    // would bring in.
    MenuRow {
        width: parent.width
        interactive: root.ahead

        icon: root.icon
        text: root.summary
        detail: root.ahead ? `${root.commit.behind} new` : ""

        onClicked: root.openUrl(root.commit.compare)
    }

    MenuSeparator {
        width: parent.width
    }

    MenuHeading {
        text: "Deployed"
    }

    // Opens the commit on GitHub, once GitHub has confirmed it is there.
    MenuRow {
        width: parent.width
        interactive: (root.commit?.url ?? "") !== ""

        icon: "󰜘"
        text: (root.info?.rev ?? "").slice(0, 7) || "unknown"
        detail: root.ago(Date.parse(root.commit?.date ?? ""))

        onClicked: root.openUrl(root.commit.url)
    }

    BarText {
        leftPadding: Config.menuPadding
        rightPadding: Config.menuPadding
        width: parent.width
        text: root.subject
        visible: root.subject !== ""
        color: Config.popupTextDim
        wrapMode: Text.Wrap
        maximumLineCount: 3
        elide: Text.ElideRight
    }

    MenuRow {
        width: parent.width
        interactive: false

        icon: "󰧾"
        text: root.info?.generation ? `Generation ${root.info.generation}` : "Generation"
        detail: root.ago((root.info?.switched ?? 0) * 1000)
    }

    MenuRow {
        width: parent.width
        interactive: false

        icon: "󰋚"
        text: "Last check"
        detail: root.running ? "now" : root.ago((root.info?.checked ?? 0) * 1000)
    }

    MenuSeparator {
        width: parent.width
    }

    MenuRow {
        width: parent.width
        interactive: root.canSchedule

        icon: "󰅠"
        text: "Auto-upgrade"
        checked: root.scheduled
        detail: root.scheduled ? "on" : "off"

        onClicked: root.toggleSchedule()
    }

    // Starts the unit itself, so the same check runs first: up to date, ahead
    // of main or paused, it skips exactly as a timer run would. On battery
    // the unit's ConditionACPower would skip it without a word, so the row
    // says so instead of taking the click.
    MenuRow {
        width: parent.width
        interactive: root.canStart && !root.running && !UPower.onBattery

        icon: "󰚰"
        text: root.running ? "Running" : "Upgrade now"
        detail: UPower.onBattery && !root.running ? "on battery" : ""
        spinning: root.running

        onClicked: root.upgradeNow()
    }

    MenuRow {
        width: parent.width
        visible: root.stages
        interactive: root.staged && !root.switching && !root.running

        icon: "󰜉"
        text: root.switching ? "Switching" : "Switch now"
        detail: root.staged || root.switching ? "" : "nothing staged"
        spinning: root.switching

        onClicked: root.switchNow()
    }
}
