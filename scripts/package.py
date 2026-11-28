#!/usr/bin/env python3
"""Builds the PyPI wheels and npm packages from the six vfb binaries.

    python3 scripts/package.py VERSION BINDIR OUTDIR

BINDIR holds darwin/vfb (universal), linux-x64/vfb, linux-arm64/vfb,
linux-ia32/vfb, win32-x64/vfb.exe and win32-ia32/vfb.exe: every OS and arch
Camoufox ships. OUTDIR gets pypi/*.whl and npm/*.tgz. Standard library only;
the archives are reproducible (fixed timestamps, sorted entries).
"""

import base64
import csv
import gzip
import hashlib
import io
import json
import os
import re
import sys
import tarfile
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
EPOCH = (1980, 1, 1, 0, 0, 0)
REPO = "https://github.com/JWriter20/vfb"
# npm refuses the bare name vfb (too close to vue, cfb, ...); the platform
# packages are unscoped (vfb-darwin, ...), the command is still vfb.
NPM_MAIN = "@jwriter20/vfb"
SUMMARY = "A virtual display with Xvfb's command line on Linux, macOS and Windows"
KEYWORDS = ["xvfb", "virtual-display", "headless", "display", "monitor"]

# (binary dir, wheel platform tag, npm package, npm os, npm cpu)
PLATFORMS = [
    ("darwin", "macosx_12_0_universal2", "vfb-darwin", ["darwin"], ["arm64", "x64"]),
    # Static Go binaries: no libc dependency, so glibc and musl alike.
    ("linux-x64", "manylinux_2_17_x86_64.manylinux2014_x86_64.musllinux_1_1_x86_64",
     "vfb-linux-x64", ["linux"], ["x64"]),
    ("linux-arm64", "manylinux_2_17_aarch64.manylinux2014_aarch64.musllinux_1_1_aarch64",
     "vfb-linux-arm64", ["linux"], ["arm64"]),
    ("linux-ia32", "manylinux_2_17_i686.manylinux2014_i686.musllinux_1_1_i686",
     "vfb-linux-ia32", ["linux"], ["ia32"]),
    ("win32-x64", "win_amd64", "vfb-win32-x64", ["win32"], ["x64"]),
    # 32-bit Python or Node on 64-bit Windows (Camoufox ships i686 there).
    ("win32-ia32", "win32", "vfb-win32-ia32", ["win32"], ["ia32"]),
]


def read(rel):
    with open(os.path.join(ROOT, rel), "rb") as f:
        return f.read()


def binary(bindir, plat):
    name = "vfb.exe" if plat.startswith("win32") else "vfb"
    p = os.path.join(bindir, plat, name)
    if not os.path.isfile(p):
        sys.exit(f"missing {p}")
    with open(p, "rb") as f:
        return name, f.read()


def readme():
    return read("README.md").decode()


# ---- PyPI ----


def wheel(version, bindir, plat, tag, out):
    name, exe = binary(bindir, plat)
    init = read("python/vfb/__init__.py").decode()
    init, n = re.subn(r'^__version__ = "[^"]*"', f'__version__ = "{version}"', init, flags=re.M)
    assert n == 1
    di = f"vfb-{version}.dist-info"
    metadata = "\n".join([
        "Metadata-Version: 2.1",
        "Name: vfb",
        f"Version: {version}",
        f"Summary: {SUMMARY}",
        f"Home-page: {REPO}",
        "License: MIT",
        f"Keywords: {','.join(KEYWORDS)}",
        "Requires-Python: >=3.8",
        "Classifier: License :: OSI Approved :: MIT License",
        "Classifier: Operating System :: MacOS",
        "Classifier: Operating System :: Microsoft :: Windows",
        "Classifier: Operating System :: POSIX :: Linux",
        "Description-Content-Type: text/markdown",
        "",
        readme(),
    ])
    files = [
        ("vfb/__init__.py", init.encode(), 0o644),
        (f"vfb/bin/{name}", exe, 0o755),
        (f"{di}/LICENSE", read("LICENSE"), 0o644),
        (f"{di}/METADATA", metadata.encode(), 0o644),
        (f"{di}/WHEEL", "\n".join(["Wheel-Version: 1.0", "Generator: vfb scripts/package.py",
                                   "Root-Is-Purelib: false"] + [f"Tag: py3-none-{t}" for t in tag.split(".")]).encode() + b"\n", 0o644),
        (f"{di}/entry_points.txt", b"[console_scripts]\nvfb = vfb:main\n", 0o644),
    ]
    rows = []
    for path, data, _ in files:
        digest = base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=").decode()
        rows.append([path, f"sha256={digest}", str(len(data))])
    rows.append([f"{di}/RECORD", "", ""])
    buf = io.StringIO()
    csv.writer(buf, lineterminator="\n").writerows(rows)
    files.append((f"{di}/RECORD", buf.getvalue().encode(), 0o644))

    path = os.path.join(out, f"vfb-{version}-py3-none-{tag}.whl")
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        for p, data, mode in files:
            info = zipfile.ZipInfo(p, EPOCH)
            info.external_attr = (0o100000 | mode) << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            z.writestr(info, data)
    return path


# ---- npm ----


def tgz(path, files):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.PAX_FORMAT) as t:
        for p, data, mode in sorted(files):
            info = tarfile.TarInfo(f"package/{p}")
            info.size, info.mode, info.mtime = len(data), mode, 499162500  # npm's fixed mtime
            t.addfile(info, io.BytesIO(data))
    with open(path, "wb") as f:
        f.write(gzip.compress(buf.getvalue(), mtime=0))  # no timestamp in the gzip header
    return path


def common(version):
    return {"version": version, "license": "MIT", "homepage": REPO,
            "repository": {"type": "git", "url": f"git+{REPO}.git"}}


def npm_platform(version, bindir, plat, pkg, os_, cpu, out):
    name, exe = binary(bindir, plat)
    meta = {"name": pkg, **common(version), "description": f"The vfb binary for {plat}; install vfb instead",
            "os": os_, "cpu": cpu, "files": ["bin"], "preferUnplugged": True}
    files = [("package.json", (json.dumps(meta, indent=2) + "\n").encode(), 0o644),
             (f"bin/{name}", exe, 0o755), ("LICENSE", read("LICENSE"), 0o644)]
    return tgz(os.path.join(out, f"{pkg}-{version}.tgz"), files)


def npm_main(version, out):
    meta = {"name": NPM_MAIN, **common(version), "description": SUMMARY, "keywords": KEYWORDS,
            "main": "index.js", "types": "index.d.ts", "bin": {"vfb": "bin/vfb.js"},
            "scripts": {"postinstall": "node install.js"},
            "files": ["index.js", "index.d.ts", "install.js", "bin"], "engines": {"node": ">=16"},
            "optionalDependencies": {p[2]: version for p in PLATFORMS}}
    files = [("package.json", (json.dumps(meta, indent=2) + "\n").encode(), 0o644),
             ("index.js", read("npm/vfb/index.js"), 0o644), ("index.d.ts", read("npm/vfb/index.d.ts"), 0o644),
             ("install.js", read("npm/vfb/install.js"), 0o644),
             ("bin/vfb.js", read("npm/vfb/bin/vfb.js"), 0o755), ("README.md", read("README.md"), 0o644),
             ("LICENSE", read("LICENSE"), 0o644)]
    return tgz(os.path.join(out, f"vfb-{version}.tgz"), files)


def main():
    if len(sys.argv) != 4:
        sys.exit(__doc__)
    version, bindir, out = sys.argv[1:]
    if not re.fullmatch(r"\d+\.\d+\.\d+", version):
        sys.exit(f"version {version!r}: want X.Y.Z (the same string is valid on PyPI and npm)")
    os.makedirs(os.path.join(out, "pypi"), exist_ok=True)
    os.makedirs(os.path.join(out, "npm"), exist_ok=True)
    for plat, tag, pkg, os_, cpu in PLATFORMS:
        print(wheel(version, bindir, plat, tag, os.path.join(out, "pypi")))
        print(npm_platform(version, bindir, plat, pkg, os_, cpu, os.path.join(out, "npm")))
    print(npm_main(version, os.path.join(out, "npm")))


main()
