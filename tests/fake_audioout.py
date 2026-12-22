#!/usr/bin/env python3
"""Stands in for bin/audioout.bin on a computer: same commands, no sound.
SIM_SPEED makes time run faster; SIM_LOG gets one line per clip heard."""
import json, os, socket, sys, time, wave
arg = lambda n: sys.argv[sys.argv.index(n) + 1]
path, speed, log = arg("--socket"), float(os.environ.get("SIM_SPEED", 1)), open(os.environ.get("SIM_LOG", "/tmp/sim.log"), "a", buffering=1)
if os.path.exists(path): os.unlink(path)
srv = socket.socket(socket.AF_UNIX); srv.bind(path); srv.listen(4); srv.settimeout(0.01)
q, done, t0, frozen = [], 0, None, os.environ.get("SIM_ROUTE", "/tmp/sim-route")
stalled_at = None
def pos():
    global t0, stalled_at
    if t0 is None: return 0
    up = not os.path.exists(frozen) or open(frozen).read().strip() != "0"
    now = time.monotonic()
    if not up:
        stalled_at = stalled_at or now
        return int((stalled_at - t0) * 1000 * speed)
    if stalled_at: t0 += now - stalled_at; stalled_at = None
    return int((now - t0) * 1000 * speed)
end = 0
def tick():
    global done
    p = pos()
    while q and p >= q[0]["end"]:
        done += 1; q.pop(0)
    for c in q:
        if not c["logged"] and p >= c["start"]:
            c["logged"] = True; log.write(f"{time.time():.2f} PLAY {c['path']} {c['dur']}\n")
while True:
    tick()
    try: c, _ = srv.accept()
    except socket.timeout: continue
    try:
        c.settimeout(0.5); m = json.loads(c.recv(4096).decode().split("\n")[0])
        cmd, r = m["cmd"], {"ok": True}
        if cmd == "play":
            try:
                w = wave.open(m["path"]); dur = int(w.getnframes() * 1000 / w.getframerate())
                assert w.getframerate() == m["rate"]
                if t0 is None: t0 = time.monotonic(); end = 0
                start = max(end, pos()); end = start + dur + m.get("gap_ms", 0)
                q.append(dict(path=m["path"], start=start, end=end, dur=dur, logged=False))
                r.update(queue=len(q), fed_end_ms=end, start_ms=start, duration_ms=dur, done_count=done)
            except Exception as e: r = {"ok": False, "error": str(e)}
        elif cmd == "status":
            r.update(pos_ms=pos(), done_count=done, state="playing" if q else "idle", queue=len(q), unpaced=0)
        elif cmd in ("stop", "release", "flush"):
            if q: log.write(f"{time.time():.2f} CUT at {pos() - q[0]['start']}\n")
            q.clear(); end = pos()
            if cmd != "stop": t0 = None; end = 0
        elif cmd == "volume": log.write(f"VOLUME {m['value_x1000']}\n")
        c.sendall((json.dumps(r) + "\n").encode())
        if cmd == "shutdown": os.unlink(path); break
    except (OSError, ValueError): pass
    finally: c.close()
