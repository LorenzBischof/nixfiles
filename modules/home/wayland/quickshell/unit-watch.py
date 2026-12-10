"""Follow a systemd unit for the bar: a JSON line now and on change.

usage: unit-watch session|system UNIT

{"load": "loaded", "active": "active", "result": "success",
 "status": "recording", "condition": null}

"load", "active" and "result" are the unit's LoadState, ActiveState and
Result, "status" what it last sent as STATUS=, and "condition" the exit status
of its last finished ExecCondition (null if it has none or none has finished).
A unit that is no service (a timer) reports only "load" and "active".
The manager only emits PropertiesChanged while some client on the bus has
called Subscribe, so this calls it itself rather than trusting that one does.
"""

import json
import sys

from jeepney import DBusAddress, MatchRule, Properties, new_method_call
from jeepney.bus_messages import message_bus
from jeepney.io.blocking import Proxy, open_dbus_connection

SYSTEMD = "org.freedesktop.systemd1"
bus, unit = sys.argv[1:]

conn = open_dbus_connection(bus=bus.upper())
manager = DBusAddress(
    "/org/freedesktop/systemd1", SYSTEMD, interface=SYSTEMD + ".Manager"
)
load_unit = new_method_call(manager, "LoadUnit", "s", (unit,))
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


def condition():
    # a(sasbttttuii): path, argv, ignore_errors, start and exit timestamps
    # (realtime, monotonic), pid, code, status. An exit time of 0 means it has
    # not finished: never run, or still running.
    runs = get("Service", "ExecCondition")
    if not runs or runs[-1][5] == 0:
        return None
    return runs[-1][9]


with conn.filter(changes) as queue:
    last = None
    while True:
        state = {
            "load": get("Unit", "LoadState"),
            "active": get("Unit", "ActiveState"),
        }
        # A unit that isn't loaded has no Service interface to read.
        if state["load"] == "loaded" and unit.endswith(".service"):
            state |= {
                "result": get("Service", "Result"),
                "status": get("Service", "StatusText"),
                "condition": condition(),
            }
        if state != last:
            print(json.dumps(state), flush=True)
            last = state
        conn.recv_until_filtered(queue)
