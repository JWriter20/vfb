# TEMPORARY: replays "killed 1280x800@1, then 1280x800@2" with VFB_DEBUG traces.
import os, subprocess, sys, time
VFB = os.path.abspath(sys.argv[1]); N = int(sys.argv[2]); WAITGONE = sys.argv[3] == "waitgone"
env = dict(os.environ, VFB_DEBUG="1")
sys.argv = ["smoke", VFB]
exec(open(os.path.join(os.path.dirname(__file__), "smoke.py")).read().split("# ---- one display ----")[0])
def up(w, h, sc):
    t = time.monotonic()
    p = subprocess.Popen([VFB, "-displayfd", "1", "-report", "geometry", "-eofexit", "-screen", "0", f"{w}x{h}x24", "-scale", str(sc)],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
    return p, p.stdout.readline().decode().strip(), time.monotonic() - t
bad = 0
for i in range(N):
    p, line, _ = up(1280, 800, 1)
    n = int(line.split()[0]); p.kill(); p.wait()
    if WAITGONE:
        until("gone", lambda: _observe_here(n) is None)
    q, line, dt = up(1280, 800, 2)
    q.stdin.close(); q.wait(); err = q.stderr.read().decode()
    ok = line.endswith(" 2")
    bad += not ok
    print(f"#{i} {'ok ' if ok else 'BAD'} {dt:.2f}s {line!r}", flush=True)
    if not ok or "switch" in err:
        print("   " + err.strip().replace("\n", "\n   "), flush=True)
print(f"{bad}/{N} bad"); sys.exit(1 if bad else 0)
