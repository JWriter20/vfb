"use strict";
// npm's postinstall. On Windows, vfb needs the Virtual Display Driver: this
// installs it (Windows asks for an administrator once) and sets its monitors
// and modes, so the user does nothing by hand. It says nothing when the
// driver is already set up, and it never fails the install: vfb runs the
// same setup the first time it needs it. VFB_NO_SETUP=1 skips it.
if (process.platform === "win32" && !["", "0"].includes(process.env.VFB_NO_SETUP ?? "")) {
  process.exit(0);
}
if (process.platform === "win32") {
  try {
    const exe = require("./index.js").path();
    const r = require("node:child_process").spawnSync(exe, ["setup", "-ifneeded"], {
      stdio: "inherit",
      timeout: 10 * 60 * 1000,
    });
    if (r.status !== 0) {
      console.warn("vfb: driver setup did not finish; vfb runs it the first time it needs it (or run: vfb setup)");
    }
  } catch (e) {
    console.warn(`vfb: driver setup skipped: ${e.message}`);
  }
}
