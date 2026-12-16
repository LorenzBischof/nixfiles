import QtQuick
import QtQuick.Controls.Basic

// Contents of the dictation dropdown: the switch for the unit itself, the
// voice profile filter, auto-submit, whether segments are saved, and, with
// voice mode built in, switches for its parts.
// Those are written to the settings file auto-dictate reads as it goes (see
// auto-dictate.py), so they take effect without a restart and hold whether or
// not it is running.
Column {
    id: root

    // The module's state and its settings file's adapter, which this only
    // reads and flips.
    required property string activeState
    required property bool running
    required property var settings
    // The phone-link unit's state, see AutoDictate.qml.
    required property string phoneLinkState
    // Whether the phone is in a call.
    required property bool phoneConnected

    // What the three voice sliders are when never moved: auto-dictate's PACE,
    // SENTENCE_PAUSE and NOISE_BOOST, and AutoDictate.qml's adapter.
    readonly property real defaultSpeed: 1.1
    readonly property real defaultPause: 0.45
    readonly property real defaultBoost: 6
    readonly property bool voiceIsDefault: Math.abs(root.settings.voiceSpeed - root.defaultSpeed) < 0.001 && Math.abs(root.settings.sentencePause - root.defaultPause) < 0.001 && Math.abs(root.settings.noiseBoost - root.defaultBoost) < 0.001

    signal toggleDictation
    signal togglePhoneLink

    spacing: Config.menuSpacing

    MenuRow {
        width: parent.width

        icon: root.running ? "󰗋" : "󰻔"
        text: "Dictation"
        checked: root.activeState === "active"
        detail: root.activeState === "active" ? "on" : root.running ? "starting" : "off"

        onClicked: root.toggleDictation()
    }

    // On, only segments in the user's voice are typed or sent; off, any voice
    // close to the microphone is, as when no profile has been labelled yet.
    MenuRow {
        width: parent.width

        icon: root.settings.voiceProfile ? "󰀄" : "󰡉"
        text: "Only my voice"
        checked: root.settings.voiceProfile
        detail: root.settings.voiceProfile ? "on" : "off"

        onClicked: root.settings.voiceProfile = !root.settings.voiceProfile
    }

    // On, Enter is pressed once the user stops speaking, as a voice message is
    // sent then. Voice mode's Auto-send is separate: it covers coordinator
    // threads, this every other window.
    MenuRow {
        width: parent.width

        icon: root.settings.autoSubmit ? "󰌑" : "󰌐"
        text: "Auto-submit"
        checked: root.settings.autoSubmit
        detail: root.settings.autoSubmit ? "on" : "off"

        onClicked: root.settings.autoSubmit = !root.settings.autoSubmit
    }

    // On, every segment's audio and verdict is kept for two weeks in
    // ~/.local/state/auto-dictate/segments, to label for the voice profile.
    MenuRow {
        width: parent.width

        icon: root.settings.keepSegments ? "󰆓" : "󱙃"
        text: "Save segments"
        checked: root.settings.keepSegments
        detail: root.settings.keepSegments ? "on" : "off"

        onClicked: root.settings.keepSegments = !root.settings.keepSegments
    }

    // What is being recorded, saved into each segment's note while set, to
    // label by later. Written on Enter or when the field loses focus, so the
    // file is not rewritten per keystroke.
    Item {
        width: parent.width
        implicitHeight: description.implicitHeight + Config.menuSpacing * 2
        visible: root.settings.keepSegments

        TextField {
            id: description

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.leftMargin: Config.menuPadding
            anchors.rightMargin: Config.menuPadding
            anchors.verticalCenter: parent.verticalCenter

            text: root.settings.segmentDescription
            placeholderText: "What is being recorded"
            placeholderTextColor: Config.subtle
            color: Config.popupText
            font.family: Config.fontFamily
            font.pointSize: Config.fontPointSize
            renderType: Text.NativeRendering
            padding: Config.menuSpacing
            selectByMouse: true

            onEditingFinished: root.settings.segmentDescription = description.text.trim()

            background: Rectangle {
                color: Config.background
                border.width: Config.popupOutline
                border.color: description.activeFocus ? Config.accent : Config.overlay
            }
        }
    }

    MenuSeparator {
        width: parent.width
        visible: Config.autoDictateVoice
    }

    MenuHeading {
        text: "Voice mode"
        visible: Config.autoDictateVoice
    }

    // On, while T3 shows a thread of any project, everything said is sent to
    // it, whichever window has focus; only a coordinator thread's replies are
    // read aloud. Off, that thread is dictated into like any other window,
    // only while focused and without sending.
    MenuRow {
        width: parent.width
        visible: Config.autoDictateVoice

        icon: root.settings.autoSend ? "󰭹" : "󱐑"
        text: "Auto-send"
        checked: root.settings.autoSend
        detail: root.settings.autoSend ? "on" : "off"

        onClicked: root.settings.autoSend = !root.settings.autoSend
    }

    // Off, what is said is still sent; the reply is only shown. Switching it
    // off also cuts a reply being read.
    MenuRow {
        width: parent.width
        visible: Config.autoDictateVoice

        icon: root.settings.readAloud ? "󰔊" : "󰔋"
        text: "Read replies aloud"
        checked: root.settings.readAloud
        detail: root.settings.readAloud ? "on" : "off"

        onClicked: root.settings.readAloud = !root.settings.readAloud
    }

    // The sounds that aren't speech: the chime when a message is sent, the
    // longer, sadder chime when the user's own speech was skipped or a
    // message failed to send. Read replies aloud off silences them too.
    MenuRow {
        width: parent.width
        visible: Config.autoDictateVoice

        icon: root.settings.soundCues ? "󰂞" : "󰂛"
        text: "Sound cues"
        checked: root.settings.soundCues
        detail: root.settings.soundCues ? "on" : "off"

        onClicked: root.settings.soundCues = !root.settings.soundCues
    }

    // How fast replies are read and how long it waits between sentences. The
    // ranges are auto-dictate's LIMITS; the starting values its defaults.
    MenuSlider {
        width: parent.width
        visible: Config.autoDictateVoice

        icon: "󰓅"
        from: 0.7
        to: 1.5
        stepSize: 0.05
        value: root.settings.voiceSpeed
        valueText: `${root.settings.voiceSpeed.toFixed(2)}x`
        valueWidth: Config.menuValueWidth * 5 / 4

        onMoved: value => root.settings.voiceSpeed = value
    }

    MenuSlider {
        width: parent.width
        visible: Config.autoDictateVoice

        icon: "󰏤"
        from: 0
        to: 1
        stepSize: 0.05
        value: root.settings.sentencePause
        valueText: `${root.settings.sentencePause.toFixed(2)}s`
        valueWidth: Config.menuValueWidth * 5 / 4

        onMoved: value => root.settings.sentencePause = value
    }

    // The most replies and chimes are made louder in a noisy room, in dB
    // (auto-dictate's noiseBoost, 0 to 12); less while the sink's volume is
    // low. At 0 they are left as they are.
    MenuSlider {
        width: parent.width
        visible: Config.autoDictateVoice

        icon: "󰕾"
        from: 0
        to: 12
        stepSize: 1
        value: root.settings.noiseBoost
        valueText: root.settings.noiseBoost === 0 ? "off" : `+${root.settings.noiseBoost.toFixed(0)} dB`
        valueWidth: Config.menuValueWidth * 5 / 4

        onMoved: value => root.settings.noiseBoost = value
    }

    // Shown once any of the three sliders has moved off its default.
    MenuRow {
        width: parent.width
        visible: Config.autoDictateVoice && !root.voiceIsDefault

        icon: "󰜉"
        text: "Reset voice"

        onClicked: {
            root.settings.voiceSpeed = root.defaultSpeed;
            root.settings.sentencePause = root.defaultPause;
            root.settings.noiseBoost = root.defaultBoost;
        }
    }

    // On, the phone may call the laptop: see phone-link.nix.
    MenuRow {
        width: parent.width
        visible: Config.phoneLink

        icon: root.phoneLinkState === "active" ? "󰏶" : "󰷯"
        text: "Phone link"
        checked: root.phoneLinkState === "active"
        detail: root.phoneConnected ? "connected" : root.phoneLinkState === "active" ? "waiting" : root.phoneLinkState === "activating" ? "starting" : "off"

        onClicked: root.togglePhoneLink()
    }
}
