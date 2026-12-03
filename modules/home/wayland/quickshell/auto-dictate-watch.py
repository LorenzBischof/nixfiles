"""Follow the auto-dictate unit for the bar: a JSON line now and on change.

{"active": "active", "status": "recording"}

"active" is the unit's ActiveState, "status" what the listener last sent as
STATUS=. The user manager only emits PropertiesChanged while some client on
the bus has called Subscribe, so this calls it itself rather than trusting
that one does.
"""

import json

from jeepney import DBusAddress, MatchRule, Properties, new_method_call
from jeepney.bus_messages import message_bus
from jeepney.io.blocking import Proxy, open_dbus_connection

SYSTEMD = "org.freedesktop.systemd1"
UNIT = "auto-dictate.service"

conn = open_dbus_connection(bus="SESSION")
manager = DBusAddress(
    "/org/freedesktop/systemd1", SYSTEMD, interface=SYSTEMD + ".Manager"
)
load_unit = new_method_call(manager, "LoadUnit", "s", (UNIT,))
path = conn.send_and_get_reply(load_unit).body[0]
# No sender: signals carry systemd's unique name, which the local filter
# would compare literally against the well-known one. The path is its alone.
changes = MatchRule(
    type="signal",
    interface="org.freedesktop.DBus.Properties",
    member="PropertiesChanged",
    path=path,
)
Proxy(message_bus, conn).AddMatch(changes)
conn.send_and_get_reply(new_method_call(manager, "Subscribe"))


def get(interface, name):
    address = DBusAddress(path, SYSTEMD, interface=f"{SYSTEMD}.{interface}")
    return conn.send_and_get_reply(Properties(address).get(name)).body[0][1]


with conn.filter(changes) as queue:
    last = None
    while True:
        state = {
            "active": get("Unit", "ActiveState"),
            "status": get("Service", "StatusText"),
        }
        if state != last:
            print(json.dumps(state), flush=True)
            last = state
        conn.recv_until_filtered(queue)
