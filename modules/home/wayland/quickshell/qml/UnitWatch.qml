import QtQuick
import Quickshell.Io

// Follows a systemd unit through unit-watch.py: `current` is the last state it
// reported (see there), null until the first one.
Item {
    id: root

    required property string bus
    required property string unit
    property bool watching: true

    property var current: null

    Process {
        id: watch

        running: root.watching
        command: [Config.unitWatch, root.bus, root.unit]

        stdout: SplitParser {
            onRead: line => {
                try {
                    root.current = JSON.parse(line);
                } catch (e) {
                    root.current = null;
                }
            }
        }

        // The subscription is the only thing keeping this current; a restart
        // greets with the state again.
        onExited: restart.restart()
    }

    Timer {
        id: restart

        interval: 5000
        onTriggered: watch.running = root.watching
    }
}
