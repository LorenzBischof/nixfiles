pragma ComponentBehavior: Bound

import QtQuick
import Quickshell.Bluetooth
import Quickshell.Services.Pipewire

BarModule {
    id: root

    readonly property var sink: Pipewire.defaultAudioSink
    readonly property var audio: sink ? sink.audio : null
    readonly property bool muted: audio ? audio.muted : false
    // PwNodeAudio.volume is already on PulseAudio's cubic scale, so it is the
    // same number pavucontrol shows.
    readonly property int volume: audio ? Math.round(audio.volume * 100) : 0

    // PipeWire stamps a Bluetooth output with the device's address but not its
    // kind, so the kind comes from BlueZ's record of the same device.
    readonly property string btAddress: root.sink?.properties["api.bluez5.address"] ?? ""
    readonly property var btDevice: root.btAddress ? Bluetooth.devices.values.find(dev => dev.address === root.btAddress) ?? null : null
    // HFP, the profile PipeWire names "headset-head-unit", trades music for a
    // mono call link so the headset's mic can send. WirePlumber enters it by
    // itself when something records from the headset, so it is otherwise
    // only heard, as music turning flat.
    readonly property bool handsFree: root.sink?.properties["api.bluez5.profile"] === "headset-head-unit"

    visible: root.audio !== null
    buttons: Qt.MiddleButton

    // A Bluetooth output shows the device it plays on -- the same glyph as its
    // row in the bluetooth menu -- in place of the level ramp, and turns
    // yellow in hands-free. The level stays in the tooltip and the scroll
    // readout. Mute still wins.
    text: {
        if (root.btAddress && !root.muted)
            return root.btDevice ? Config.bluetoothIcon(root.btDevice.icon) : "󰋎";
        return Config.volumeIcon(root.audio?.volume ?? 0, root.muted);
    }
    textColor: root.muted ? Config.alert : root.handsFree ? Config.warning : Config.foreground
    tooltipText: {
        const level = root.muted ? "Muted" : `${root.volume}%`;
        return root.handsFree ? `${level} · hands-free (mono)` : level;
    }

    onClicked: button => {
        if (button === Qt.MiddleButton && root.audio)
            root.audio.muted = !root.audio.muted;
    }

    // Inverted, matching the natural scrolling configured for the pointers. One
    // notch is 5%, the step the volume keys take, and the result is snapped to
    // that grid so a scroll always lands on a round percentage however the
    // volume was set before.
    onScrolled: steps => {
        if (!root.audio)
            return;
        root.audio.volume = Math.max(0, Math.min(1, Math.round(root.audio.volume * 20 - steps) / 20));
        // Same readout the volume keys put up: while adjusting from the bar the
        // pointer is on the icon, which is the one thing covering the module's
        // own tooltip.
        OsdState.showVolume();
    }

    dropdown: VolumeMenu {
        onCloseRequested: root.closeDropdown()
    }

    PwObjectTracker {
        objects: root.sink ? [root.sink] : []
    }
}
