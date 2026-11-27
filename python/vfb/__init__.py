"""vfb: a virtual display with Xvfb's command line on Linux, macOS and Windows.

    import vfb, subprocess
    p = subprocess.Popen([vfb.path(), "-displayfd", "1", "-screen", "0", "1440x900x24",
                          "-report", "geometry", "-eofexit"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    n, x, y, w, h, scale = p.stdout.readline().split()

See https://github.com/JWriter20/vfb for the options. On Linux vfb runs Xvfb,
which must be installed; on Windows it needs the Virtual Display Driver.
"""

import os
import subprocess  # nosec
import sys

__all__ = ["path", "main"]
__version__ = "0.0.0"  # set by scripts/package.py


def path():
    """The absolute path of the vfb binary in this package."""
    p = os.path.join(os.path.dirname(os.path.abspath(__file__)), "bin", "vfb.exe" if sys.platform == "win32" else "vfb")
    if not os.path.isfile(p):
        raise FileNotFoundError(f"{p}: this vfb wheel has no binary for {sys.platform}")
    return p


def main():
    """The `vfb` command: runs the binary with this process's arguments."""
    if sys.platform == "win32":
        # No exec on Windows; pass stdin through so -eofexit still works.
        sys.exit(subprocess.call([path(), *sys.argv[1:]]))  # nosec
    os.execv(path(), [path(), *sys.argv[1:]])
