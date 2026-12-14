pragma ComponentBehavior: Bound

import QtQuick
import Quickshell.Io
import Quickshell.Services.Pipewire

// The toggle for always-on English dictation, which runs as the auto-dictate
// user unit (modules/home/ai/default.nix). The unit owns the state: this only
// shows it, so the bar can restart without interrupting dictation, and a start
// from the command line shows up here too. The listener reports "listening",
// "recording", or "speaking" while voice mode reads a reply aloud, as the
// unit's status text.
//
// A left click opens a menu of switches (AutoDictateMenu.qml): the voice
// profile filter, auto-submit, whether segments are saved, and with voice
// mode built in, its parts. A right click starts or stops dictation directly.
BarModule {
    id: root

    readonly property var unit: watch.current
    // The phone-link unit (modules/home/ai/phone-link.nix), switched in the menu.
    readonly property string phoneLinkState: phoneWatch.current?.active ?? "inactive"
    readonly property bool phoneLinked: root.unitRunning(root.phoneLinkState)
    // The phone is in a call: baresip plays its audio into phone-link-in only
    // while one is up, which shows as a link to that sink (the sink itself
    // exists only while the phone-link unit runs). PipeWire pushes
    // the link's coming and going, and a restarted bar finds it still there.
    readonly property bool phoneConnected: Pipewire.linkGroups.values.some(link => link.target?.name === "phone-link-in")
    readonly property string dictationUnit: Config.phoneLink ? "auto-dictate-local.service" : "auto-dictate.service"
    readonly property string dictationState: Config.phoneLink ? (dictationWatch.current?.active ?? "inactive") : root.activeState
    readonly property bool dictationRequested: root.unitRunning(root.dictationState)

    readonly property string activeState: root.unit?.active ?? "inactive"
    readonly property bool running: root.unitRunning(root.activeState)
    readonly property bool recording: root.activeState === "active" && root.unit?.status === "recording"
    readonly property bool speaking: root.activeState === "active" && root.unit?.status === "speaking"

    visible: Config.autoDictate
    buttons: Qt.LeftButton | Qt.RightButton

    // One glyph for starting, listening and recording, so the icon itself never
    // changes while dictation is on; colour and the pulse below tell them apart.
    // Recording is red, as voxtype's own waveform is while it listens; reading a
    // reply aloud is the accent colour.
    //
    // A phone in a call has a glyph of its own, since the listener then hears
    // it rather than the microphone; recording and speaking still colour it.
    text: root.phoneConnected ? "󰏶" : root.running ? "󰗋" : "󰻔"
    textColor: root.recording ? Config.alert : root.speaking ? Config.accent : root.activeState === "active" || root.phoneConnected ? Config.ok : root.running ? Config.subtle : Config.foreground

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
        if (root.phoneConnected)
            return root.recording ? "Phone connected, recording" : root.speaking ? "Phone connected, reading the reply aloud" : "Phone connected";
        if (root.phoneLinkState === "active")
            return "Phone link on, waiting for the phone";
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
            activeState: root.dictationRequested ? root.activeState : "inactive"
            running: root.dictationRequested
            settings: switches
            phoneLinkState: root.phoneLinkState
            phoneConnected: root.phoneConnected

            onToggleDictation: root.toggleDictation()
            onTogglePhoneLink: root.togglePhoneLink()
        }
    }

    function unitRunning(state: string): bool {
        return state === "active" || state === "activating" || state === "reloading";
    }

    function togglePhoneLink(): void {
        toggle.exec([Config.systemctl, "--user", "--no-block", root.phoneLinked ? "stop" : "start", "phone-link.service"]);
    }

    function toggleDictation(): void {
        // --no-block: starting waits for the models to load.
        toggle.exec([Config.systemctl, "--user", "--no-block", root.dictationRequested ? "stop" : "start", root.dictationUnit]);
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
            property bool autoSubmit: false
            property bool readAloud: true
            property bool soundCues: true
            property bool voiceProfile: true
            property bool keepSegments: false
            property string segmentDescription: ""
            property real voiceSpeed: 1.1
            property real sentencePause: 0.45
            property real noiseBoost: 6
        }
    }

    Process {
        id: toggle
    }

    UnitWatch {
        id: phoneWatch

        bus: "session"
        unit: "phone-link.service"
        watching: Config.phoneLink
    }

    UnitWatch {
        id: dictationWatch

        bus: "session"
        unit: root.dictationUnit
        watching: Config.phoneLink
    }

    UnitWatch {
        id: watch

        bus: "session"
        unit: "auto-dictate.service"
        watching: Config.autoDictate
    }
}
