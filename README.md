# vfb

Xvfb's command line, for macOS and Windows. `vfb` adds a monitor that does not exist to the logged-in desktop and reports its number the way `Xvfb -displayfd` does. The system compositor draws it on the GPU like a real panel, with no screen plugged in.

| | macOS | Windows |
|---|---|---|
| Display | `CGVirtualDisplay` (private CoreGraphics API, macOS 12+) | a monitor of the [Virtual Display Driver](https://github.com/VirtualDrivers/Virtual-Display-Driver) (signed, MIT) |
| Display number | the `CGDirectDisplayID` | the `\\.\DISPLAYn` number |
| Needs | a logged-in GUI session (a plain ssh session works) | the driver installed, run inside an interactive session |
| Lives | as long as the process | the monitor is attached while vfb runs and detached when it stops |

Linux has Xvfb; use that.

## Usage

```
vfb [:N] [-displayfd FD] [-screen 0 WxH[xD]] [-refresh HZ]
    [-report geometry] [-eofexit] [-noparentwatch]
    macOS only:   [-scale 1|2] [-gamut p3|srgb] [-name NAME]
    Windows only: [-match ID]
vfb list [-match ID]        (Windows)
vfb detach N                (Windows)
```

- `-displayfd FD` writes the display number and a newline to FD once the display is up at the asked-for mode. Without it the number goes to stdout. On Windows only `1` (stdout) is supported, since a child inherits no other descriptor.
- `-report geometry` makes the line `N X Y W H SCALE`: where the display sits on the desktop (points on macOS, pixels on Windows) and its scale: the backing scale on macOS, the system's display scaling (effective DPI / 96) on Windows. A browser window that fills the display is W x H CSS pixels on macOS and W/SCALE x H/SCALE on Windows.
- `-eofexit` stops vfb when its stdin closes. This is the graceful stop on Windows, where a console-less child gets no signal; it lets vfb detach the monitor it attached. A launcher that holds vfb's stdin also stops vfb if the launcher dies.
- vfb exits with its parent unless `-noparentwatch` is given.
- Common Xvfb flags (`-ac`, `-nolisten tcp`, `-nocursor`, `-br`, `-extension X`, `+extension X`, `-fp X`, `-dpi X`) are accepted and ignored.

### macOS

`-screen 0 1440x900 -scale 2` is a 1440x900-point HiDPI display backed by 2880x1800 pixels. The display gets the size in millimetres of a 218 ppi panel (2x) or a 109 ppi one (1x), and P3 primaries unless `-gamut srgb` is given.

### Windows

The driver's monitors are a fixed pool, set by `count` in `C:\VirtualDisplayDriver\vdd_settings.xml`. vfb claims a free one with a session-local mutex (`Local\vfb-DISPLAYn`), attaches it to the right of the rightmost monitor, sets the mode, and detaches it on exit. A mode has to be listed in the driver's `resolutions` first; vfb names the available ones when it is not. `vfb list` shows the pool. A killed vfb cannot detach its monitor; it leaves a marker in `%LOCALAPPDATA%\vfb`, `vfb list` shows that monitor as `stale`, and the next vfb to claim it detaches it when it stops. `vfb detach N` detaches one by hand.

Run vfb inside the interactive session whose desktop it extends (for automation, a scheduled task with `LogonType Interactive`); from a service or ssh session it finds no monitors.

## Build

```
macos/build.sh                  # universal binary, ad-hoc signed
cd windows && GOOS=windows GOARCH=amd64 go build -trimpath -ldflags="-s -w" -o vfb.exe .
```

## Tests

`tests/smoke.py SERVER` (Python standard library only) opens displays one at a time and two at once, checks through the OS itself that each is up at the asked-for mode, closes them by every stop path, and checks nothing is left: no process, no display, no lock or marker, no leaked memory (macOS `leaks`), no growth in ColorSync's device registry. CI runs it on Linux (against Xvfb), macOS arm64 and x86_64, and Windows, where `ci/install-vdd.ps1` installs the driver first.

## macOS: display changes are spaced out

Every display added or removed makes WindowServer re-lay out every window and colorsync re-read its device registry. So vfb:

- makes one display change at a time per user (a lock in the user's temporary directory) and leaves at least 2 s between one change and the next;
- on exit, waits until the display has left WindowServer's online list before the next vfb may change anything;
- gives each display a stable identity. ColorSync keeps every display it has seen as a device for good, so a new serial per run grows that registry forever and makes every later change slower. vfb's serial comes from the lowest slot no running vfb holds, so the registry holds one device per vfb that ever ran at the same time. There are 256 slots; with all of them held, vfb refuses to start (exit 1) rather than make a one-off identity that only root could remove.
- sets the mode it was asked for. macOS remembers the last mode used for each display identity (including 1x versus HiDPI), so a slot that last ran at another size comes up in that size. vfb switches it once and reports the display only when both the size in points and the size in pixels match.
