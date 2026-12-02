"""Publish that a physical key was pressed, and nothing more.

auto-dictate corrects text it typed by backspacing over it, which is only safe
if nobody typed in between. Reading keyboards needs the input group, which
would let every process of the user log every keystroke; this service holds it
instead and hands on one fact.

The file holds a token that changes when a key or button is pressed, or the
touchpad tapped, at most
once per second: the first press changes it at once, and any further presses
within that second change it once more when the second is up. So it tells
whether there was typing in a given second, as idle detection does, but
neither which keys, how many, nor the rhythm; and no press goes unseen for
more than a second.

A tap is a click only once libinput, inside the compositor, has made one of
it: the touchpad itself reports a finger coming down and going up. A touch
counts as a tap as libinput has it: lifted within TAP, and no further than
MOVE from where it came down. Movement events are filtered out before they
arrive, so the position is asked of the kernel when the finger comes down and
when it goes up; a finger that moves away and back in between, or moves in
the moment before the first ask, is taken for a tap. Either way an error only
ever counts a touch that wasn't a tap, never misses one that was.

Only hardware counts: wtype types through Wayland, not evdev, and uinput
devices such as dotool's are skipped, so typing by software never counts.

The directory it is in is the service's own, 0750 and of the users group, so
system services can't read it either.

Usage: keypress-activity FILE
"""

import fcntl
import math
import select
import struct
import sys
import time
from pathlib import Path

import evdev
from evdev import ecodes

INTERVAL = 1.0  # seconds: the token changes at most this often
RESCAN = 5.0  # seconds between looks for keyboards plugged in since
TAP = 0.18  # seconds a finger may stay down for a tap, libinput's timeout
MOVE = 1.3  # mm it may move, libinput's threshold
# Which tool touches, and with how many fingers: the touch itself is BTN_TOUCH.
TOOLS = range(ecodes.BTN_DIGI, ecodes.BTN_DIGI + 16)
VIRTUAL = Path("/sys/devices/virtual/input")  # where uinput devices live
EVIOCSMASK = 0x40104593  # _IOW('E', 0x93, struct input_mask)

out = Path(sys.argv[1])


def hardware(path):
    """Whether a device is hardware, not a uinput one; Bluetooth keyboards
    (uhid) are virtual too, but further down, so they count."""
    node = Path("/sys/class/input") / Path(path).name / "device"
    return node.resolve().parent != VIRTUAL


def only_keys(device):
    """Have the kernel drop every event but keys and buttons before they reach
    us, so moving the pointer doesn't wake this process. A mask that covers no
    codes filters the whole type, and the kernel drops the sync events left
    empty."""
    for kind in range(1, ecodes.EV_MAX + 1):
        if kind != ecodes.EV_KEY:
            fcntl.ioctl(device.fd, EVIOCSMASK, struct.pack("IIQ", kind, 0, 0))


def publish(token):
    tmp = out.with_name(out.name + ".tmp")
    tmp.write_text(f"{token}\n")
    tmp.replace(out)


devices = {}  # fd -> InputDevice


def scan():
    known = {d.path for d in devices.values()}
    # Not evdev.list_devices(): that keeps only devices it could write to.
    for path in map(str, Path("/dev/input").glob("event*")):
        if path in known or not hardware(path):
            continue
        try:
            device = evdev.InputDevice(path)
        except OSError:
            continue
        if ecodes.EV_KEY in device.capabilities():
            only_keys(device)
            devices[device.fd] = device
        else:
            device.close()


touched = {}  # fd -> when and where a finger came down on that touchpad


def position(device):
    """Where the finger is in mm, or None if the touchpad doesn't say."""
    try:
        x, y = device.absinfo(ecodes.ABS_X), device.absinfo(ecodes.ABS_Y)
    except OSError:
        return None
    if not x.resolution or not y.resolution:
        return None
    return x.value / x.resolution, y.value / y.resolution


def tap(down, start, up, end):
    """Whether a touch was a tap; one that can't be measured counts."""
    moved = math.dist(start, end) if start and end else 0
    return up - down <= TAP and moved <= MOVE


def pressed(device):
    """Whether the waiting events include a press or a tap; drops a device
    that left."""
    try:
        events = list(device.read())
    except OSError:
        del devices[device.fd]
        touched.pop(device.fd, None)
        device.close()
        return False
    found = False
    for e in events:
        if e.type != ecodes.EV_KEY:
            continue
        if e.code == ecodes.BTN_TOUCH:
            if e.value == 1:
                touched[device.fd] = e.timestamp(), position(device)
            elif device.fd in touched:
                down, start = touched.pop(device.fd)
                found |= tap(down, start, e.timestamp(), position(device))
        elif e.value == 1 and e.code not in TOOLS:
            found = True
    return found


# Starting from the start time, so a restart never repeats a token.
token = time.time_ns()
publish(token)
changed = scanned = 0.0
pending = False  # a press not yet published, waiting for the second to pass
while True:
    now = time.monotonic()
    if now - scanned >= RESCAN:
        scan()
        scanned = now
    if pending and now - changed >= INTERVAL:
        token, pending, changed = token + 1, False, now
        publish(token)
    wait = max(0.0, changed + INTERVAL - now) if pending else RESCAN
    ready, _, _ = select.select(list(devices), [], [], wait)
    # A list, not a generator: every ready device is read, not just up to the
    # first press.
    if any([pressed(devices[fd]) for fd in ready if fd in devices]):
        pending = True
