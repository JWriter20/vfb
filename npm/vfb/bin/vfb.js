#!/usr/bin/env node
"use strict";
// The `vfb` command: runs the binary with stdio passed through, forwards the
// stop signals to it, and exits with its status, so -eofexit, -displayfd 1,
// SIGTERM and the exit status behave as if vfb were run directly.
const { spawn } = require("node:child_process");
const { path } = require("..");

const child = spawn(path(), process.argv.slice(2), { stdio: "inherit" });
for (const sig of ["SIGTERM", "SIGINT", "SIGHUP"]) {
  process.on(sig, () => child.kill(sig));
}
child.on("error", (e) => {
  console.error(`vfb: ${e.message}`);
  process.exit(1);
});
child.on("exit", (code, signal) => {
  if (signal) {
    process.removeAllListeners(signal);
    process.kill(process.pid, signal);
  }
  process.exit(code ?? 1);
});
