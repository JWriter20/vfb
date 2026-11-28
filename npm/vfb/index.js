"use strict";
// vfb: a virtual display with Xvfb's command line on Linux, macOS and Windows.
// path() is the vfb binary for this platform, from its optional package.
const path = require("node:path");

const PACKAGES = {
  "darwin-arm64": "vfb-darwin",
  "darwin-x64": "vfb-darwin",
  "linux-x64": "vfb-linux-x64",
  "linux-arm64": "vfb-linux-arm64",
  "linux-ia32": "vfb-linux-ia32",
  "win32-x64": "vfb-win32-x64",
  "win32-ia32": "vfb-win32-ia32",
};

function binaryPath() {
  const key = `${process.platform}-${process.arch}`;
  const pkg = PACKAGES[key];
  if (!pkg) throw new Error(`vfb has no binary for ${key}`);
  let dir;
  try {
    dir = path.dirname(require.resolve(`${pkg}/package.json`));
  } catch {
    throw new Error(`vfb: ${pkg} is not installed (was the install run with --no-optional?)`);
  }
  return path.join(dir, "bin", process.platform === "win32" ? "vfb.exe" : "vfb");
}

module.exports = { path: binaryPath };
