#!/usr/bin/env python3
"""Opens virtual displays, checks the OS sees them, closes them, checks nothing is left.

    python3 tests/smoke.py SERVER

SERVER is vfb (on Linux it runs Xvfb, which must be on PATH). Standard library only.
Every check asks the OS itself (CoreGraphics, user32, the X server), not vfb.
After each display closes:

- the server process has exited, and no process with its name (or, on
  Linux, Xvfb) is left beyond those that ran before the test;
- the display is gone (macOS: not online; Windows: monitor detached;
  Linux: no X lock file or socket);
- macOS: every slot lock is free, a running vfb has no leaked memory (leaks),
  and the displays reused their identities, so ColorSync's device registry,
  which keeps every identity for good, did not grow past the most displays
  that ran at once;
- Windows: a killed vfb's monitor is detached by the next vfb, and no
  marker file is left.

Exits non-zero naming the first check that failed.
"""

import ast
import ctypes
import glob
import os
import re
import signal
import subprocess  # nosec
import sys
import time

if len(sys.argv) < 2:
    sys.exit(__doc__)
SERVER = os.path.abspath(sys.argv[1])
MAC, WIN, LINUX = sys.platform == "darwin", sys.platform == "win32", sys.platform.startswith("linux")
NAME = os.path.basename(SERVER)
WAIT_S = 15  # longest any single step may take
CONCURRENT = 2  # the Windows CI driver is set up with a pool of 2


def fail(msg):
    print(f"FAIL: {msg}", flush=True)
    sys.exit(1)


def until(what, cond, timeout=WAIT_S):
    end = time.monotonic() + timeout
    while not cond():
        if time.monotonic() > end:
            fail(f"{what} (waited {timeout}s)")
        time.sleep(0.05)


# ---- what the OS says about display n: (w, h, pixel w, pixel h) or None ----

if MAC:
    _cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
    _cs = ctypes.CDLL("/System/Library/Frameworks/ColorSync.framework/ColorSync")
    _cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")

    class _Rect(ctypes.Structure):
        _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double), ("w", ctypes.c_double), ("h", ctypes.c_double)]

    class _UUIDBytes(ctypes.Structure):
        _fields_ = [("b", ctypes.c_ubyte * 16)]

    _cg.CGDisplayBounds.restype = _Rect
    _cg.CGDisplayBounds.argtypes = [ctypes.c_uint32]
    _cg.CGDisplayCopyDisplayMode.restype = ctypes.c_void_p
    _cg.CGDisplayCopyDisplayMode.argtypes = [ctypes.c_uint32]
    for f in ("CGDisplayModeGetPixelWidth", "CGDisplayModeGetPixelHeight"):
        getattr(_cg, f).restype = ctypes.c_size_t
        getattr(_cg, f).argtypes = [ctypes.c_void_p]
    _cg.CGDisplayModeRelease.argtypes = [ctypes.c_void_p]
    _cs.CGDisplayCreateUUIDFromDisplayID.restype = ctypes.c_void_p
    _cs.CGDisplayCreateUUIDFromDisplayID.argtypes = [ctypes.c_uint32]
    _cf.CFUUIDGetUUIDBytes.restype = _UUIDBytes
    _cf.CFUUIDGetUUIDBytes.argtypes = [ctypes.c_void_p]
    _cf.CFRelease.argtypes = [ctypes.c_void_p]
    _cf.CFDictionaryGetValue.restype = ctypes.c_void_p
    _cf.CFDictionaryGetValue.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
    _cf.CFEqual.argtypes = [ctypes.c_void_p, ctypes.c_void_p]

    def online():
        ids = (ctypes.c_uint32 * 64)()
        n = ctypes.c_uint32()
        if _cg.CGGetOnlineDisplayList(64, ids, ctypes.byref(n)):
            fail("CGGetOnlineDisplayList failed")
        return set(ids[: n.value])

    def _observe_here(n):
        if n not in online():
            return None
        r = _cg.CGDisplayBounds(n)
        m = _cg.CGDisplayCopyDisplayMode(n)
        if not m:
            return (round(r.w), round(r.h), 0, 0)
        try:
            return (round(r.w), round(r.h), _cg.CGDisplayModeGetPixelWidth(m), _cg.CGDisplayModeGetPixelHeight(m))
        finally:
            _cg.CGDisplayModeRelease(m)

    def observe(n):
        # In a new process each time. CoreGraphics updates a process's view of
        # a display from notifications on its run loop, which this script
        # never runs, so a display it first saw before vfb switched its mode
        # keeps the old mode here. A browser started after vfb reports is a
        # new process too.
        r = subprocess.run([sys.executable, __file__, "--observe", str(n)], capture_output=True, text=True)  # nosec
        if r.returncode:
            fail(f"observing display {n}: {r.stderr.strip()}")
        return ast.literal_eval(r.stdout)

    def identity(n):
        u = _cs.CGDisplayCreateUUIDFromDisplayID(n)
        try:
            return bytes(_cf.CFUUIDGetUUIDBytes(u).b)
        finally:
            _cf.CFRelease(u)

    _ITER = ctypes.CFUNCTYPE(ctypes.c_bool, ctypes.c_void_p, ctypes.c_void_p)

    def colorsync_displays():
        """Display devices in ColorSync's registry."""
        key_class = ctypes.c_void_p.in_dll(_cs, "kColorSyncDeviceClass")
        key_id = ctypes.c_void_p.in_dll(_cs, "kColorSyncDeviceID")
        display_class = ctypes.c_void_p.in_dll(_cs, "kColorSyncDisplayDeviceClass")
        seen = set()

        def each(info, _):
            if _cf.CFEqual(_cf.CFDictionaryGetValue(info, key_class), display_class):
                seen.add(bytes(_cf.CFUUIDGetUUIDBytes(_cf.CFDictionaryGetValue(info, key_id)).b))
            return True

        _cs.ColorSyncIterateDeviceProfiles(_ITER(each), None)
        return len(seen)

    def free_slots():
        """Every slot lock vfb uses can be taken: no vfb (or a leftover) holds one."""
        import fcntl

        tmp = os.confstr(65537)  # _CS_DARWIN_USER_TEMP_DIR
        for path in glob.glob(os.path.join(tmp, f"vfb-{os.getuid()}-*.lock")):
            with open(path, "a") as f:
                try:
                    fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    return path
        return None

elif WIN:
    from ctypes import wintypes

    _user32 = ctypes.WinDLL("user32")
    ctypes.WinDLL("shcore").SetProcessDpiAwareness(2)  # real pixels, as vfb sees them

    class _DisplayDevice(ctypes.Structure):
        _fields_ = [("cb", wintypes.DWORD), ("DeviceName", wintypes.WCHAR * 32), ("DeviceString", wintypes.WCHAR * 128),
                    ("StateFlags", wintypes.DWORD), ("DeviceID", wintypes.WCHAR * 128), ("DeviceKey", wintypes.WCHAR * 128)]

    class _DevMode(ctypes.Structure):
        _fields_ = [("dmDeviceName", wintypes.WCHAR * 32), ("dmSpecVersion", wintypes.WORD), ("dmDriverVersion", wintypes.WORD),
                    ("dmSize", wintypes.WORD), ("dmDriverExtra", wintypes.WORD), ("dmFields", wintypes.DWORD),
                    ("dmPositionX", wintypes.LONG), ("dmPositionY", wintypes.LONG), ("dmDisplayOrientation", wintypes.DWORD),
                    ("dmDisplayFixedOutput", wintypes.DWORD), ("dmColor", ctypes.c_short), ("dmDuplex", ctypes.c_short),
                    ("dmYResolution", ctypes.c_short), ("dmTTOption", ctypes.c_short), ("dmCollate", ctypes.c_short),
                    ("dmFormName", wintypes.WCHAR * 32), ("dmLogPixels", wintypes.WORD), ("dmBitsPerPel", wintypes.DWORD),
                    ("dmPelsWidth", wintypes.DWORD), ("dmPelsHeight", wintypes.DWORD), ("dmDisplayFlags", wintypes.DWORD),
                    ("dmDisplayFrequency", wintypes.DWORD), ("dmICM", wintypes.DWORD * 8)]

    def virtual_monitors():
        """{n: attached} for the Virtual Display Driver's monitors."""
        out, i = {}, 0
        while True:
            dd = _DisplayDevice(cb=ctypes.sizeof(_DisplayDevice))
            if not _user32.EnumDisplayDevicesW(None, i, ctypes.byref(dd), 0):
                return out
            mon = _DisplayDevice(cb=ctypes.sizeof(_DisplayDevice))
            if _user32.EnumDisplayDevicesW(dd.DeviceName, 0, ctypes.byref(mon), 0) and "MTT1337" in mon.DeviceID.upper():
                out[int(dd.DeviceName.rsplit("DISPLAY", 1)[1])] = bool(dd.StateFlags & 1)
            i += 1

    def observe(n):
        if not virtual_monitors().get(n):
            return None
        dm = _DevMode(dmSize=ctypes.sizeof(_DevMode))
        if not _user32.EnumDisplaySettingsW(rf"\\.\DISPLAY{n}", -1, ctypes.byref(dm)):
            return None
        return (dm.dmPelsWidth, dm.dmPelsHeight, dm.dmPelsWidth, dm.dmPelsHeight)

    MARKERS = os.path.join(os.environ.get("LOCALAPPDATA", ""), "vfb")

else:

    def observe(n):
        r = subprocess.run(["xdpyinfo", "-display", f":{n}"], capture_output=True, text=True)  # nosec
        if r.returncode:
            return None
        m = re.search(r"dimensions:\s+(\d+)x(\d+) pixels", r.stdout)
        w, h = int(m[1]), int(m[2])
        return (w, h, w, h)


def processes():
    """The pids of processes named like the server."""
    if WIN:
        out = subprocess.run(["tasklist", "/FO", "CSV", "/NH", "/FI", f"IMAGENAME eq {NAME}"],  # nosec
                             capture_output=True, text=True).stdout
        return {int(row.split('","')[1]) for row in out.splitlines() if row.lower().startswith(f'"{NAME.lower()}"')}
    names = [NAME, "Xvfb"] if LINUX else [NAME]  # Linux vfb runs Xvfb as its child
    return {int(p) for n in names
            for p in subprocess.run(["pgrep", "-x", n], capture_output=True, text=True).stdout.split()}  # nosec


BEFORE = set() if sys.argv[1] == "--observe" else processes()  # someone else's, left alone


# ---- one display ----


class Display:
    def __init__(self, w, h, scale=1):
        self.want = (w, h, w * scale, h * scale)
        cmd = [SERVER, "-displayfd", "1", "-screen", "0", f"{w}x{h}x24", "-report", "geometry", "-eofexit"]
        if LINUX:
            cmd += ["-nolisten", "tcp"]  # an Xvfb flag, passed through
        if MAC:
            cmd += ["-scale", str(scale)]
        flags = subprocess.CREATE_NO_WINDOW if WIN else 0
        t0 = time.monotonic()
        self.proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,  # nosec
                                     creationflags=flags)
        line = self.proc.stdout.readline().decode().split()
        if not line:
            self.proc.kill()
            fail(f"{' '.join(cmd)}: no display ({self.proc.wait()}): {self.proc.stderr.read().decode().strip()}")
        self.n = int(line[0])
        self.up_s = time.monotonic() - t0
        got = observe(self.n)
        if got != self.want:
            fail(f"display {self.n}: the OS reports {got}, asked for {self.want}")
        x, y, rw, rh, scale_seen = line[1:6]
        if (int(rw), int(rh)) != (w, h) or float(scale_seen) <= 0:
            fail(f"display {self.n}: vfb reported {line}, asked for {w}x{h}")
        if MAC:
            self.identity = identity(self.n)
        print(f"  up    display {self.n} {w}x{h}@{scale} in {self.up_s:.2f}s", flush=True)

    def stop(self, how):
        t0 = time.monotonic()
        if how == "eof":
            self.proc.stdin.close()
        elif how == "term":
            self.proc.send_signal(signal.SIGTERM)
        elif how == "kill":
            self.proc.kill()
        try:
            self.proc.wait(WAIT_S)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            fail(f"display {self.n}: {NAME} still running {WAIT_S}s after {how}")
        if how != "kill" and self.proc.returncode != 0:
            fail(f"display {self.n}: {NAME} exited {self.proc.returncode} after {how}: "
                 f"{self.proc.stderr.read().decode().strip()}")
        if WIN and how == "kill":
            # A killed vfb cannot detach its monitor. It stays attached, marked
            # stale, until the next vfb on it stops.
            if observe(self.n) is None:
                fail(f"display {self.n}: monitor detached itself after a kill; the stale path went untested")
            print(f"  kill  display {self.n}: left attached (stale), as designed", flush=True)
            return
        until(f"display {self.n} gone after {how}", lambda: observe(self.n) is None)
        if LINUX:
            for p in (f"/tmp/.X{self.n}-lock", f"/tmp/.X11-unix/X{self.n}"):
                until(f"{p} removed after {how}", lambda p=p: not os.path.exists(p))
        print(f"  down  display {self.n} by {how} in {time.monotonic() - t0:.2f}s", flush=True)


def check_clean(after):
    until(f"no {NAME} process left after {after} (left: {processes() - BEFORE})", lambda: not processes() - BEFORE)
    if MAC:
        held = free_slots()
        if held:
            fail(f"{held} still held after {after}")
    if WIN:
        attached = [n for n, a in virtual_monitors().items() if a]
        if attached:
            fail(f"virtual monitor(s) {attached} still attached after {after}")
        left = glob.glob(os.path.join(MARKERS, "*.attached"))
        if left:
            fail(f"marker file(s) left after {after}: {left}")


def main():
    if sys.argv[1] == "--observe":
        print(repr(_observe_here(int(sys.argv[2]))))
        return
    print(f"{NAME} on {sys.platform}", flush=True)
    if WIN:
        pool = virtual_monitors()
        if len(pool) < CONCURRENT:
            fail(f"the driver has {len(pool)} monitor(s); this test needs {CONCURRENT}")
        if any(pool.values()):
            fail(f"virtual monitors attached before the test ({pool}); detach them first (vfb detach N)")
    devices_before = colorsync_displays() if MAC else 0
    identities = set()

    scale = 2 if MAC else 1
    print("one at a time", flush=True)
    stops = ["eof"] if WIN else ["eof", "term", "kill"]
    for i, (w, h) in enumerate([(1280, 800), (1440, 900), (1280, 800)] * 2):
        d = Display(w, h, scale if i % 2 else 1)
        if MAC:
            identities.add(d.identity)
            if i == 0:
                r = subprocess.run(["leaks", str(d.proc.pid)], capture_output=True, text=True)  # nosec
                if r.returncode != 0:
                    fail(f"leaks on a running vfb exited {r.returncode}:\n{r.stdout[-3000:]}{r.stderr[-1000:]}")
                summary = re.search(r"Process \d+: .*leaks? for .* total leaked bytes\.", r.stdout)
                print(f"  leaks {summary[0] if summary else 'no leaks'}", flush=True)
        d.stop(stops[i % len(stops)])
        check_clean(f"stop #{i + 1}")

    if WIN:
        print("killed vfb, then the next one cleans up", flush=True)
        d = Display(1280, 800)
        d.stop("kill")
        d2 = Display(1280, 800)
        if d2.n != d.n:
            fail(f"after a kill the next vfb took display {d2.n}, not the stale {d.n}")
        d2.stop("eof")
        check_clean("the stale monitor's cleanup")

    print(f"{CONCURRENT} at once", flush=True)
    for _ in range(2):
        ds = [Display(1280, 800) for _ in range(CONCURRENT)]
        if len({d.n for d in ds}) != CONCURRENT:
            fail(f"concurrent displays share a number: {[d.n for d in ds]}")
        if MAC:
            identities.update(d.identity for d in ds)
        for d in ds:
            d.stop("eof")
        check_clean("concurrent stop")

    if MAC:
        # Identities are reused, so the registry gains at most one device per
        # display that ever ran at the same time, however many runs there are.
        if len(identities) > CONCURRENT:
            fail(f"{len(identities)} display identities across the runs; at most {CONCURRENT} were ever up at once")
        after = colorsync_displays()
        if after > devices_before + CONCURRENT:
            fail(f"ColorSync display devices {devices_before} -> {after}")
        print(f"identities used: {len(identities)}; ColorSync display devices {devices_before} -> {after}")
    print("OK", flush=True)


main()
