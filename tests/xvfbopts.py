#!/usr/bin/env python3
"""Checks every vfb takes every Xvfb option.

    python3 tests/xvfbopts.py [SERVER]

Without SERVER it checks the three copies of Xvfb's option table agree:
linux/xvfbopts.go, windows/xvfbopts.go and the C table in macos/vfb.m.
With SERVER (a vfb binary for this OS) it also runs it with VFB_DRYRUN=1,
which parses the command line and prints the screens without opening any,
once per Xvfb option with values of the right kind, and checks it accepts
each, takes the right number of values, and still parses what follows.
Standard library only.
"""

import os
import re
import subprocess  # nosec
import sys

# Values for the options some vfb reads (the rest take any word).
MAPPED = {
    "-screen": ["1", "640x480x24"],
    "-dpi": ["96"],  # Windows maps it to a scale step
    "-fakescreenfps": ["60"],
    "-depth": ["24"],
    "-displayfd": ["1"],
}
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def fail(msg):
    print(f"FAIL: {msg}", flush=True)
    sys.exit(1)


def go_table(path):
    src = open(path).read()
    body = src[src.index("var xvfbOpts"):]
    body = body[: body.index("\n}\n")]
    out = {}
    for name, spec in re.findall(r'"([^"]+)":\s*\{([^}]*)\}', body):
        d = {"n": 0, "opt": 0, "numeric": 0}
        for k, v in re.findall(r"(\w+):\s*(\w+)", spec):
            d[k] = 1 if v == "true" else int(v)
        out[name] = (d["n"], d["opt"], d["numeric"])
    return out


def c_table(path):
    src = open(path).read()
    body = src[src.index("xopts[] = {"):]
    body = body[: body.index("\n};")]
    return {m[0]: (int(m[1]), int(m[2]), int(m[3]))
            for m in re.findall(r'\{"([^"]+)", (\d+), (\d+), (\d+)\}', body)}


def main():
    linux = open(os.path.join(ROOT, "linux/xvfbopts.go")).read()
    if linux != open(os.path.join(ROOT, "windows/xvfbopts.go")).read():
        fail("linux/xvfbopts.go and windows/xvfbopts.go differ")
    table = go_table(os.path.join(ROOT, "windows/xvfbopts.go"))
    c = c_table(os.path.join(ROOT, "macos/vfb.m"))
    if c != table:
        diff = sorted(set(c.items()) ^ set(table.items()))
        fail(f"macos/vfb.m's option table differs from xvfbopts.go: {diff}")
    print(f"option tables agree: {len(table)} options")
    if len(sys.argv) < 2:
        return

    server = os.path.abspath(sys.argv[1])
    env = {**os.environ, "VFB_DRYRUN": "1", "VFB_NO_SETUP": "1"}
    tail = ["-screen", "0", "1280x800x24"]  # parsed after the option: it must not be eaten

    def run(args):
        return subprocess.run([server, *args], capture_output=True, text=True, env=env, timeout=30)  # nosec

    for name, (n, opt, numeric) in sorted(table.items()):
        values = MAPPED.get(name, ["1" if numeric else "x"] * n)
        # each optional value too, to check the arity
        for extra in sorted({0, opt}):
            args = [name, *values, *(["1"] * extra), *tail]
            r = run(args)
            if r.returncode != 0:
                fail(f"{' '.join(args)}: exit {r.returncode}: {r.stderr.strip()}")
            if "1280x800" not in r.stdout:
                fail(f"{' '.join(args)}: the -screen after it was not parsed: {r.stdout.strip()}")
    print(f"{server}: takes all {len(table)} Xvfb options")

    r = run(["-screen", "0", "1280x800x24", "-I", "-nonsense", "1", "2"])
    if r.returncode != 0 or "1280x800" not in r.stdout:
        fail(f"-I: exit {r.returncode}: {r.stdout.strip()} {r.stderr.strip()}")
    r = run(["-nonsense"])
    if r.returncode == 0:
        fail("an unknown option was accepted")
    r = run(["-screen", "1", "800x600", "-screen", "0", "1280x800x24"])
    if r.returncode != 0 or not re.search(r"1280x800.*\n.*800x600", r.stdout):
        fail(f"two screens: {r.stdout.strip()} {r.stderr.strip()}")
    print("-I, unknown options and multiple screens: OK")


main()
