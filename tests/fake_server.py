#!/usr/bin/env python3
"""A voice service for tests: tones as long as the text would take.
/tmp/sim-server: "down" (no answer), "401", "cut" (half a file), "stream" (no length),
"old" (no batches)."""
import io, json, os, tarfile, time, wave, math, struct
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
def log(s):
    with open("/tmp/sim-server.log", "a") as f: f.write(s)
def mode():
    try: return open("/tmp/sim-server").read().strip()
    except OSError: return ""
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def out(self, code, body, kind="application/json", cut=False):
        self.send_response(code); self.send_header("Content-Type", kind); self.send_header("Content-Length", str(len(body))); self.end_headers()
        self.wfile.write(body[:len(body) // 2] if cut else body)
    def do_GET(self):
        if mode() == "down": return self.connection.close()
        if self.path == "/health": self.out(200, b'{"ok": true, "dialogue": true, "name": "Study"}')
        else: self.out(200, json.dumps({"voices": ["af_heart", "af_bella", "am_michael", "bf_emma", "bm_george", "ef_dora"]}).encode())
    def do_POST(self):
        m = mode()
        q = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path.startswith("/v1/audio/batch"):
            log(f"{time.time():.2f} BATCH {len(q)}\n")
            if m == "down": return self.connection.close()
            if m == "old": return self.out(404, b'{"error":"not found"}')
            t = io.BytesIO()
            with tarfile.open(fileobj=t, mode="w") as tar:
                for i, one in enumerate(q):
                    time.sleep(0.15); b = self.tone(one); e = tarfile.TarInfo(f"{i}.wav"); e.size = len(b); tar.addfile(e, io.BytesIO(b))
            return self.out(200, t.getvalue(), "application/x-tar")
        log(f"{time.time():.2f} {self.headers.get('X-TTS-Priority')} {q['voice']} {q.get('dialogue_voice')} {q['speed']} {q['input']}\n")
        if m == "down": return self.connection.close()
        if m == "401": return self.out(401, b'{"error":"bad key"}')
        time.sleep(0.15)
        b = bytearray(self.tone(q))
        if m == "stream": b[4:8] = b[40:44] = b"\xff" * 4
        self.out(200, bytes(b), "audio/wav", cut=m == "cut")
    def tone(self, q):
        n = int(24000 * (0.3 + len(q["input"]) / 15 / q["speed"]))
        b = io.BytesIO(); w = wave.open(b, "wb"); w.setnchannels(1); w.setsampwidth(2); w.setframerate(24000)
        w.writeframes(b"\1\0" * n); w.close(); return b.getvalue()
ThreadingHTTPServer(("127.0.0.1", 8899), H).serve_forever()
