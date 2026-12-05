"""Persistent gamepad and trackpad mouse for Proton games on a Wayland desktop.

Gamepad: Steam Input exposes a controller as a virtual "Microsoft X-Box 360 pad" (28de:11ff) and removes it
whenever the controller sleeps or turns off; on wake it creates a new one. Wine reads gamepads only when it starts,
so a game running under Proton loses the controller for good after the first sleep. This creates one Xbox 360
gamepad at login that never goes away and copies input into it from Steam's current virtual pad. Steam's pad is
grabbed so the game sees input only once. When Steam's pad disappears, every button is released and every stick
centred, so a character never keeps running.

Mouse: Steam emulates a mouse through X11 XTest, which moves only Xwayland's internal pointer, never the
compositor's cursor (no EI portal on wlroots). So the right trackpad of the 2026 Steam Controller is read here
directly from the receiver's HID reports (read-only; nothing is sent to the controller, Steam keeps it configured)
and drives a real virtual mouse: touch and slide to move, click the pad to left-click. Set the right trackpad to
"None" in the Steam layout, or Steam's XTest clicks land wherever Xwayland's pointer happens to be.
Report layout: SDL 3.4 src/joystick/hidapi/steam/controller_structs.h (TritonMTUNoQuat_t, TritonMTUNoQuat32TS_t).
"""
import glob
import os
import select
import struct
import sys
import time

import evdev
from evdev import ecodes as e

STEAM_VIRTUAL = (0x28DE, 0x11FF)
RECEIVERS = ("000028DE:00001304", "000028DE:00001305")  # Steam Controller (2026) wireless receivers
NAME = "Persistent Gamepad (Steam bridge)"
STICK = evdev.AbsInfo(value=0, min=-32767, max=32767, fuzz=16, flat=128, resolution=0)
TRIGGER = evdev.AbsInfo(value=0, min=0, max=255, fuzz=0, flat=0, resolution=0)
HAT = evdev.AbsInfo(value=0, min=-1, max=1, fuzz=0, flat=0, resolution=0)
BUTTONS = [e.BTN_SOUTH, e.BTN_EAST, e.BTN_NORTH, e.BTN_WEST, e.BTN_TL, e.BTN_TR, e.BTN_SELECT, e.BTN_START,
           e.BTN_MODE, e.BTN_THUMBL, e.BTN_THUMBR]
AXES = [(e.ABS_X, STICK), (e.ABS_Y, STICK), (e.ABS_Z, TRIGGER), (e.ABS_RX, STICK), (e.ABS_RY, STICK),
        (e.ABS_RZ, TRIGGER), (e.ABS_HAT0X, HAT), (e.ABS_HAT0Y, HAT)]

STATE_IDS = {0x42: 17, 0x45: 17, 0x47: 19}  # report id -> offset of sLeftPadX after the id byte
RIGHT_TOUCH, RIGHT_CLICK = 0x00200000, 0x00400000
# Pixels per full-width swipe of the pad (65534 units). Override with PADBRIDGE_SWIPE_PX.
SWIPE_PX = float(os.environ.get("PADBRIDGE_SWIPE_PX", "1400"))
SCALE = SWIPE_PX / 65534.0
SLOTS = os.path.expanduser("~/.local/share/Steam/config/virtualgamepadinfo.txt")


def log(*a):
    print(time.strftime("%H:%M:%S"), *a, flush=True)


def bridged_slots():
    """Steam slots backed by a real controller rather than this bridge (Steam names its virtual pads
    "Microsoft X-Box 360 pad <slot>"). If Steam ever applied Steam Input to the bridge itself, the pad it made
    would carry the bridge's 045e:028e here, and copying from it would loop."""
    slots, cur = {}, None
    try:
        for line in open(SLOTS):
            line = line.strip()
            if line.startswith("[slot "):
                cur = line[6:-1]
                slots[cur] = {}
            elif cur is not None and "=" in line:
                k, v = line.split("=", 1)
                slots[cur][k] = v.lower()
    except OSError:
        return None
    return {s for s, v in slots.items() if (v.get("vid"), v.get("pid")) != ("0x045e", "0x028e")}


def find_steam_pad():
    ok = bridged_slots()
    for path in sorted(glob.glob("/dev/input/event*")):
        try:
            d = evdev.InputDevice(path)
        except OSError:
            continue
        slot = d.name.rsplit(" ", 1)[-1]
        if (d.info.vendor, d.info.product) == STEAM_VIRTUAL and (ok is None or slot in ok):
            return d
        d.close()
    return None


def find_receiver_hidraw():
    """hidraw nodes of the receiver's controller interfaces (input2-input5)."""
    found = []
    for node in sorted(glob.glob("/sys/class/hidraw/hidraw*")):
        try:
            ue = open(node + "/device/uevent").read()
        except OSError:
            continue
        if any(r in ue for r in RECEIVERS) and any(f"/input{i}\n" in ue for i in (2, 3, 4, 5)):
            found.append("/dev/" + os.path.basename(node))
    return found


def release_all(out):
    for b in BUTTONS:
        out.write(e.EV_KEY, b, 0)
    for code, _ in AXES:
        out.write(e.EV_ABS, code, 0)
    out.syn()


class Trackpad:
    def __init__(self, mouse):
        self.mouse = mouse
        self.last = None  # last (x, y) while touched
        self.acc = [0.0, 0.0]
        self.clicked = False

    def report(self, data):
        off = STATE_IDS.get(data[0])
        if off is None or len(data) < 1 + off + 12:
            return
        buttons = struct.unpack_from("<I", data, 2)[0]
        rx, ry = struct.unpack_from("<hh", data, 1 + off + 6)
        click = bool(buttons & RIGHT_CLICK)
        if buttons & RIGHT_TOUCH:
            if self.last is not None and not click:
                self.acc[0] += (rx - self.last[0]) * SCALE
                self.acc[1] -= (ry - self.last[1]) * SCALE  # pad Y grows upward
                dx, dy = int(self.acc[0]), int(self.acc[1])
                if dx or dy:
                    self.acc[0] -= dx
                    self.acc[1] -= dy
                    if dx:
                        self.mouse.write(e.EV_REL, e.REL_X, dx)
                    if dy:
                        self.mouse.write(e.EV_REL, e.REL_Y, dy)
                    self.mouse.syn()
            self.last = (rx, ry)
        else:
            self.last = None
            self.acc = [0.0, 0.0]
        if click != self.clicked:
            self.clicked = click
            self.mouse.write(e.EV_KEY, e.BTN_LEFT, int(click))
            self.mouse.syn()

    def release(self):
        self.last = None
        if self.clicked:
            self.clicked = False
            self.mouse.write(e.EV_KEY, e.BTN_LEFT, 0)
            self.mouse.syn()


def main():
    out = evdev.UInput({e.EV_KEY: BUTTONS, e.EV_ABS: AXES}, name=NAME, vendor=0x045E, product=0x028E,
                       version=0x110, bustype=e.BUS_USB)
    mouse = evdev.UInput({e.EV_KEY: [e.BTN_LEFT, e.BTN_RIGHT], e.EV_REL: [e.REL_X, e.REL_Y]},
                         name="Persistent Trackpad Mouse (Steam bridge)", bustype=e.BUS_VIRTUAL)
    log("created", NAME, "and trackpad mouse")
    pad = None
    hid = {}  # fd -> path
    pads = Trackpad(mouse)
    next_scan = 0.0
    while True:
        now = time.monotonic()
        if now >= next_scan:
            next_scan = now + 1.0
            if pad is None:
                pad = find_steam_pad()
                if pad is not None:
                    try:
                        pad.grab()
                    except OSError as err:
                        log("could not grab", pad.path, err)
                    log("bridging", pad.path, pad.name)
            if not hid:
                for path in find_receiver_hidraw():
                    try:
                        hid[os.open(path, os.O_RDONLY | os.O_NONBLOCK)] = path
                    except OSError as err:
                        log("cannot open", path, err)
                if hid:
                    log("trackpad from", " ".join(sorted(hid.values())))
        fds = list(hid) + ([pad.fd] if pad is not None else [])
        r, _, _ = select.select(fds, [], [], 1.0) if fds else ([], [], [time.sleep(1.0)])
        for fd in r:
            if pad is not None and fd == pad.fd:
                try:
                    for ev in pad.read():
                        if ev.type in (e.EV_KEY, e.EV_ABS, e.EV_SYN):
                            out.write(ev.type, ev.code, ev.value)
                except OSError:
                    log("Steam pad gone; releasing all input and waiting for it to return")
                    release_all(out)
                    try:
                        pad.close()
                    except OSError:
                        pass
                    pad = None
                continue
            try:
                while True:
                    data = os.read(fd, 64)
                    if not data:
                        break
                    pads.report(data)
            except BlockingIOError:
                pass
            except OSError:
                log("receiver gone:", hid.get(fd))
                for f in list(hid):
                    os.close(f)
                hid.clear()
                pads.release()
                break


if __name__ == "__main__":
    sys.exit(main())
