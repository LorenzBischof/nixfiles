pragma ComponentBehavior: Bound

import QtQuick
import Quickshell.Io

// The toggle for always-on English dictation, which runs as the auto-dictate
// user unit (modules/home/ai/default.nix). The unit owns the state: this only
// shows it, so the bar can restart without interrupting dictation, and a start
// from the command line shows up here too. The listener reports "listening",
// "recording", or "speaking" while voice mode reads a reply aloud, as the
// unit's status text.
//
// A left click opens a menu of switches (AutoDictateMenu.qml): the voice
// profile filter, whether segments are saved, and with voice mode built in,
// its parts. A right click
// starts or stops dictation directly.
BarModule {
    id: root

    property var unit: null

    readonly property string activeState: root.unit?.active ?? "inactive"
    readonly property bool running: root.activeState === "active" || root.activeState === "activating" || root.activeState === "reloading"
    readonly property bool recording: root.activeState === "active" && root.unit?.status === "recording"
    readonly property bool speaking: root.activeState === "active" && root.unit?.status === "speaking"

    visible: Config.autoDictate
    buttons: Qt.LeftButton | Qt.RightButton

    // One glyph for starting, listening and recording, so the icon itself never
    // changes while dictation is on; colour and the pulse below tell them apart.
    // Recording is red, as voxtype's own waveform is while it listens; reading a
    // reply aloud is the accent colour.
    text: root.running ? "󰗋" : "󰻔"
    textColor: root.recording ? Config.alert : root.speaking ? Config.accent : root.activeState === "active" ? Config.ok : root.running ? Config.subtle : Config.foreground

    // Segments open and close every few seconds, so every change eases rather
    // than cuts.
    Behavior on textColor {
        ColorAnimation {
            duration: 200
        }
    }

    // Breathes while a segment is recorded, and eases back to full when it ends.
    SequentialAnimation on opacity {
        running: root.recording
        loops: Animation.Infinite

        NumberAnimation {
            to: 0.45
            duration: 700
            easing.type: Easing.InOutSine
        }
        NumberAnimation {
            to: 1
            duration: 700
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
    tooltipText: {
        if (root.recording)
            return "Auto-dictation recording";
        if (root.speaking)
            return "Reading the reply aloud";
        if (root.activeState === "active")
            return "Typing English speech";
        if (root.running)
            return "Auto-dictation starting";
        return "Auto-dictation off";
    }

    dropdown: menu

    Component {
        id: menu

        AutoDictateMenu {
            activeState: root.activeState
            running: root.running
            settings: switches

            onToggleDictation: root.toggleDictation()
        }
    }

    function toggleDictation(): void {
        // --no-block: starting waits for the models to load.
        toggle.exec([Config.systemctl, "--user", "--no-block", root.running ? "stop" : "start", "auto-dictate.service"]);
    }

    onClicked: root.toggleDictation()

    // The menu's switches, shared with auto-dictate through the file. Written
    // back as soon as one flips, and re-read when anything else changes it.
    // A missing file or key is the default below, which auto-dictate's
    // SWITCHES matches; the first flip creates it.
    FileView {
        path: Config.autoDictateSettings
        watchChanges: true
        printErrors: false

        onFileChanged: reload()
        onAdapterUpdated: writeAdapter()

        JsonAdapter {
            id: switches

            property bool autoSend: true
            property bool readAloud: true
            property bool soundCues: true
            property bool voiceProfile: true
            property bool keepSegments: false
            property string segmentDescription: ""
        }
    }

    Process {
        id: toggle
    }

    Process {
        id: watch

        running: Config.autoDictate
        command: [Config.unitWatch, "session", "auto-dictate.service"]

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
