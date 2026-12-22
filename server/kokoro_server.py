#!/usr/bin/env python3
"""Small text-to-speech server for the Kindle read-aloud plugin.

Speaks the OpenAI speech API, so any client of that API works too:

    POST /v1/audio/speech   {"input": "...", "voice": "af_heart", "speed": 1.0,
                             "response_format": "wav"}   -> audio/wav (16-bit mono)
    POST /v1/audio/speech?voice=af_heart&speed=1.0
         with Content-Type: text/plain and the text as the body (same result)
         &dialogue_voice=am_michael reads what stands between U+27E6 and
         U+27E7 in that voice
    GET  /v1/audio/voices   -> {"voices": [...]}
    GET  /health            -> {"ok": true, ...}

Runs Kokoro on Apple's GPU through mlx-audio when it is installed (about
16x faster than real time on an M-series Mac), otherwise on the CPU through
kokoro-onnx, or on an NVIDIA graphics card through PyTorch.  One sentence is
synthesized at a time, but on an NVIDIA card several copies of the voice
prepare a book together; requests marked "X-TTS-Priority: batch" (book
preparation) wait while any live request is queued.  Settings come from the environment:

    TTS_ENGINE      mlx, torch or onnx (default: mlx if mlx-audio is installed)
    KOKORO_MLX_REPO Hugging Face repo for mlx (default prince-canuma/Kokoro-82M)
    KOKORO_MODEL    onnx engine: path to kokoro-v1.0.onnx (or .int8.onnx)
    KOKORO_VOICES   path to voices-v1.0.bin (also lists the voices for mlx)
    TTS_HOST        address to listen on (default 0.0.0.0)
    TTS_PORT        port (default 8880)
    TTS_TOKEN       if set, requests must send "Authorization: Bearer <token>"
    TTS_RATE        output sample rate in Hz (default: the model's own, 24000)
    TTS_COPIES      torch engine: copies of the voice that prepare a book
                    (default: what the speed test found best, else 3)
    TTS_THREADS     onnxruntime threads (default: all cores)
"""

import errno
import io
import itertools
import json
import multiprocessing
import os
import queue
import re
import signal
import socket
import struct
import sys
import tarfile
import threading
import time
import wave
from concurrent.futures import Future, ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs

import numpy as np

try:
    import av  # packs clips for the Kindle; without it they go as WAV
except ImportError:
    av = None

MAX_CHARS = 2000
MAX_BATCH = 64  # sentences in one request
NAME = socket.gethostname().split(".")[0]  # shown when the plugin finds us


class OnnxEngine:
    name = "kokoro-onnx"

    def __init__(self):
        from kokoro_onnx import Kokoro

        model = os.environ.get("KOKORO_MODEL", "kokoro-v1.0.onnx")
        voices = os.environ.get("KOKORO_VOICES", "voices-v1.0.bin")
        threads = os.environ.get("TTS_THREADS")
        if threads:
            # onnxruntime reads these when the session is created.
            os.environ["OMP_NUM_THREADS"] = threads
        t0 = time.time()
        self.k = Kokoro(model, voices)
        print(f"loaded {model} in {time.time() - t0:.1f}s", flush=True)

    def voices(self):
        return list(self.k.get_voices())

    def create(self, text, voice, speed, lang):
        return self.k.create(text, voice=voice, speed=speed, lang=lang)


class MlxEngine:
    name = "kokoro-mlx"

    def __init__(self):
        from mlx_audio.tts.utils import load_model

        repo = os.environ.get("KOKORO_MLX_REPO", "prince-canuma/Kokoro-82M")
        t0 = time.time()
        self.model = load_model(repo)
        print(f"loaded {repo} (mlx) in {time.time() - t0:.1f}s", flush=True)
        self._voices = None
        path = os.environ.get("KOKORO_VOICES", "voices-v1.0.bin")
        if os.path.exists(path):
            try:
                self._voices = sorted(np.load(path).files)
            except Exception:
                self._voices = None

    def voices(self):
        return self._voices or ["af_heart", "af_bella", "af_nicole", "af_sarah",
                                "am_adam", "am_michael", "bf_emma", "bf_isabella",
                                "bm_george", "bm_lewis"]

    def create(self, text, voice, speed, lang):
        code = "b" if lang == "en-gb" else "a"
        parts = [np.asarray(r.audio, dtype=np.float32).reshape(-1)
                 for r in self.model.generate(text=text, voice=voice, speed=speed,
                                              lang_code=code)]
        samples = np.concatenate(parts) if parts else np.zeros(0, dtype=np.float32)
        return samples, 24000


class TorchEngine:
    """The original Kokoro on PyTorch, for NVIDIA graphics cards."""
    name = "kokoro-torch"

    def __init__(self):
        import torch
        from kokoro import KModel, KPipeline

        t0 = time.time()
        self.torch = torch
        self.device = "cuda" if torch.cuda.is_available() else "cpu"
        if self.device == "cuda":
            self.device_name = torch.cuda.get_device_name(0)
        else:
            self.device_name = "processor"
            print("PyTorch cannot use the graphics card, so the processor does the work.\n"
                  "Updating the NVIDIA driver usually helps.", flush=True)
        repo = "hexgrad/Kokoro-82M"
        self.model = KModel(repo_id=repo).to(self.device).eval()
        self.infer = KPipeline.infer
        # Without a model these only turn text into phonemes.
        self.pipelines = {c: KPipeline(lang_code=c, repo_id=repo, model=False) for c in "ab"}
        self.preparing = threading.Lock()
        self.packs = np.load(os.environ.get("KOKORO_VOICES", "voices-v1.0.bin"))
        self.loaded = {}
        print(f"loaded {repo} on {self.device_name} in {time.time() - t0:.1f}s", flush=True)

    def voices(self):
        return sorted(self.packs.files)

    def create(self, text, voice, speed, lang):
        if voice not in self.loaded:
            self.loaded[voice] = self.torch.from_numpy(
                np.asarray(self.packs[voice], dtype=np.float32)).to(self.device)
        pack = self.loaded[voice]
        with self.torch.inference_mode():
            parts = [self.infer(self.model, phonemes, pack, speed).audio.cpu().numpy().reshape(-1)
                     for phonemes in (text if isinstance(text, list) else self.prepare(text, lang))]
        return np.concatenate(parts) if parts else np.zeros(0, dtype=np.float32), 24000

    def prepare(self, text, lang):
        """Text to phonemes: work for the processor, so not for the card's thread."""
        with self.preparing:
            return [r.phonemes for r in self.pipelines["b" if lang == "en-gb" else "a"](text)
                    if r.phonemes]


def load_engine():
    choice = os.environ.get("TTS_ENGINE", "").lower()
    if choice == "torch":
        return TorchEngine()
    if choice in ("", "mlx"):
        try:
            return MlxEngine()
        except ImportError:
            if choice == "mlx":
                raise
            print("mlx-audio not installed, using kokoro-onnx on the CPU", flush=True)
    return OnnxEngine()


ENGINE = None
VOICES = set()


class Worker:
    """Runs every synthesis on one thread, live requests first.

    One thread also keeps the GPU engine on a single thread, which mlx
    prefers.  Batch work (book preparation) only starts when no live
    request is waiting, so reading never waits behind more than the one
    batch sentence already being synthesized.
    """

    def __init__(self):
        self.q = queue.PriorityQueue()
        self.seq = itertools.count()
        self.live = 0  # live requests waiting or being spoken
        self.lock = threading.Lock()
        self.quiet = threading.Event()  # set while there are none
        self.quiet.set()
        threading.Thread(target=self._run, daemon=True).start()

    def _run(self):
        while True:
            _prio, _n, fn, box, done = self.q.get()
            try:
                box["result"] = fn()
            except Exception as e:  # handed back to the request thread
                box["error"] = e
            done.set()

    def submit(self, fn, live=True):
        box, done = {}, threading.Event()
        if live:
            self._count(1)
        self.q.put((0 if live else 1, next(self.seq), fn, box, done))
        done.wait()
        if live:
            self._count(-1)
        if "error" in box:
            raise box["error"]
        return box["result"]


    def _count(self, change):
        with self.lock:
            self.live += change
            if self.live:
                self.quiet.clear()
            else:
                self.quiet.set()


WORKER = None


def resample(samples, src, dst):
    if src == dst or len(samples) == 0:
        return samples
    n = int(round(len(samples) * dst / src))
    x_old = np.linspace(0.0, 1.0, num=len(samples), endpoint=False)
    x_new = np.linspace(0.0, 1.0, num=n, endpoint=False)
    return np.interp(x_new, x_old, samples).astype(np.float32)


def to_wav(samples, rate):
    pcm = np.clip(samples, -1.0, 1.0)
    pcm = (pcm * 32767.0).astype("<i2").tobytes()
    buf = io.BytesIO()
    with wave.open(buf, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(pcm)
    return buf.getvalue(), pcm


MARKED = re.compile("\u27e6(.*?)\u27e7", re.S)


def lang_for(voice):
    return "en-gb" if voice[:1] == "b" else "en-us"


def split_dialogue(text):
    """[(is_dialogue, text), ...] with the marks and wordless bits left out."""
    parts = []
    for i, part in enumerate(MARKED.split(text)):
        part = part.replace("\u27e6", "").replace("\u27e7", "").strip()
        if any(c.isalnum() for c in part):
            parts.append((i % 2 == 1, part))
    return parts


def trim_edge(samples, rate, start):
    """Cut the silence at one end, but for 30 ms, so joined parts flow."""
    loud = np.flatnonzero(np.abs(samples) > 0.01)
    if len(loud) == 0:
        return samples
    pad = int(rate * 0.03)
    if start:
        return samples[max(0, loud[0] - pad):]
    return samples[:loud[-1] + pad]


LEVELS = {}


def level(voice):
    """How loud a voice speaks, measured once on a fixed sentence."""
    if voice not in LEVELS:
        samples, _rate = ENGINE.create("They will come back for the horses before the morning.",
                                       voice, 1.0, lang_for(voice))
        samples = np.asarray(samples, dtype=np.float32).reshape(-1)
        loud = samples[np.abs(samples) > 0.01]
        LEVELS[voice] = float(np.sqrt(np.mean(loud ** 2))) if len(loud) else 0.0
    return LEVELS[voice]


def create_parts(parts, voice, dialogue_voice, speed, lang):
    out, rate = [], 24000
    # Bring the second voice to the narrator's loudness (at most 6 dB).
    a, b = level(voice), level(dialogue_voice)
    gain = min(max(a / b, 0.5), 2.0) if a and b else 1.0
    for i, (spoken, part) in enumerate(parts):
        v = dialogue_voice if spoken else voice
        samples, rate = ENGINE.create(part, v, speed, lang_for(v) if spoken else lang)
        samples = np.asarray(samples, dtype=np.float32).reshape(-1)
        if spoken:
            samples = samples * gain
        if i > 0:
            samples = trim_edge(samples, rate, True)
            out.append(np.zeros(int(rate * 0.14 / speed), dtype=np.float32))
        if i < len(parts) - 1:
            samples = trim_edge(samples, rate, False)
        out.append(samples)
    return np.concatenate(out), rate


def synthesize(text, voice, speed, lang, live=True, dialogue_voice=None):
    parts = split_dialogue(text) if dialogue_voice else []
    text = text.replace("\u27e6", "").replace("\u27e7", "")
    # What an engine can do ahead happens here, on the thread of the request,
    # while the worker is still busy with another sentence.
    prepare = getattr(ENGINE, "prepare", None)
    if prepare and parts:
        parts = [(spoken, prepare(part, lang_for(dialogue_voice) if spoken else lang))
                 for spoken, part in parts]
    elif prepare:
        text = prepare(text, lang)

    def job():
        t0 = time.time()
        if parts:
            samples, rate = create_parts(parts, voice, dialogue_voice, speed, lang)
        else:
            samples, rate = ENGINE.create(text, voice, speed, lang)
        return samples, rate, time.time() - t0

    samples, rate, took = WORKER.submit(job, live)
    out_rate = int(os.environ.get("TTS_RATE") or rate)
    samples = resample(np.asarray(samples, dtype=np.float32), rate, out_rate)
    return samples, out_rate, took


def read_request(req):
    """The arguments of synthesize() from a request; ValueError if it is wrong."""
    if not isinstance(req, dict):
        raise ValueError("a request must be an object")
    text = str(req.get("input", "")).strip()
    if not text:
        raise ValueError("input is empty")
    if len(text) > MAX_CHARS:
        raise ValueError(f"input longer than {MAX_CHARS} characters")
    voice = req.get("voice") or "af_heart"
    dialogue_voice = req.get("dialogue_voice") or None
    for v in (voice, dialogue_voice):
        if v and v not in VOICES:
            raise ValueError(f"unknown voice {v}")
    if req.get("response_format", "wav") not in ("wav", "pcm"):
        raise ValueError("response_format must be wav or pcm")
    try:
        speed = float(req.get("speed", 1.0))
    except (TypeError, ValueError):
        speed = 1.0
    return {"text": text, "voice": voice, "speed": min(max(speed, 0.5), 2.0),
            "lang": req.get("lang") or lang_for(voice), "dialogue_voice": dialogue_voice}


def to_opus(samples, rate):
    """The plugin's own packed format (see its opus.lua), or None.

    "RAO1", the rate, the number of samples and the encoder's delay, then
    Opus packets of 20 ms, each after its length.
    """
    if av is None or rate not in (8000, 12000, 16000, 24000, 48000):
        return None
    enc = av.CodecContext.create("libopus", "w")
    enc.sample_rate, enc.layout, enc.format = rate, "mono", "s16"
    enc.bit_rate = 32000
    enc.options = {"application": "lowdelay", "frame_duration": "20",
                   "compression_level": "5", "vbr": "constrained"}
    enc.open()
    delay = struct.unpack_from("<H", enc.extradata, 10)[0] * rate // 48000
    size = rate // 50
    n = len(samples)
    count = -(-(n + delay) // size)
    pcm = np.zeros(count * size, dtype=np.int16)
    pcm[:n] = (np.clip(samples, -1.0, 1.0) * 32767.0).astype(np.int16)
    packets = []
    for i in range(count):
        frame = av.AudioFrame.from_ndarray(pcm[None, i * size:(i + 1) * size], "s16", "mono")
        frame.sample_rate, frame.pts = rate, i * size
        packets += enc.encode(frame)
    packets += enc.encode(None)
    out = [b"RAO1", struct.pack("<III", rate, n, delay)]
    for p in packets[:count]:
        out += [struct.pack("<H", p.size), bytes(p)]
    return b"".join(out)


def clip_file(samples, rate, packed):
    data = to_opus(samples, rate) if packed else None
    return ("opus", data) if data else ("wav", to_wav(samples, rate)[0])


PACKERS = ThreadPoolExecutor(max_workers=2)


def free_memory():
    """Free memory in GB, or None if unknown."""
    try:
        if os.name == "nt":
            import ctypes

            class Status(ctypes.Structure):
                _fields_ = [("length", ctypes.c_ulong), ("load", ctypes.c_ulong)] + [
                    (n, ctypes.c_ulonglong) for n in ("total", "free", "total_commit", "free_commit",
                                                      "total_virtual", "free_virtual", "extended")]

            status = Status()
            status.length = ctypes.sizeof(status)
            if not ctypes.windll.kernel32.GlobalMemoryStatusEx(ctypes.byref(status)):
                return None
            return min(status.free, status.free_commit) / 2**30
        with open("/proc/meminfo") as f:
            return int(re.search(r"MemAvailable:\s+(\d+)", f.read())[1]) / 2**20
    except (OSError, TypeError):
        return None


def helper_main(conn):
    """A second copy of the voice, in a process of its own."""
    global ENGINE, VOICES, WORKER
    signal.signal(signal.SIGINT, signal.SIG_IGN)  # Ctrl-C is for the server; we end with it
    os.environ["HF_HUB_OFFLINE"] = "1"  # the server has downloaded all there is
    sys.stdout = open(os.devnull, "w")
    try:
        ENGINE = load_engine()
        VOICES = set(ENGINE.voices())
        WORKER = Worker()
        for text in TEST_TEXT:  # the first time at each length is slower
            synthesize(text, "af_heart", 1.0, "en-us")
        conn.send(None)
        while True:
            asked, packed = conn.recv()
            try:
                samples, rate, _took = synthesize(live=False, **asked)
                conn.send((len(samples) / rate, *clip_file(samples, rate, packed)))
            except Exception as e:
                conn.send(e.__class__.__name__)
    except (EOFError, OSError):
        pass  # the server has closed or no longer needs us


class Book:
    """Speaks the sentences of a book, on all copies of the voice.

    Much of the time a sentence takes is Python telling the card what to do,
    and one process does that for one sentence at a time.  So more processes
    get more out of the card.  They start with the first batch and end when
    there has been nothing to do for a while.  This process takes part too,
    and does it all where there are no others.
    """
    IDLE = 180  # seconds
    MEMORY = 4  # GB that must be free to start another copy

    def __init__(self, copies):
        self.copies = copies
        self.q = queue.Queue()
        self.lock = threading.Lock()
        self.starting = threading.Lock()
        self.running = set()
        self.ready = 0
        self.recent = []
        for _ in range(2):  # one prepares the text while the other's is spoken
            threading.Thread(target=self._here, daemon=True).start()

    def submit(self, asked, packed):
        """A Future of (seconds of speech, "opus" or "wav", the file)."""
        with self.lock:
            missing = set(range(1, self.copies)) - self.running
            self.running |= missing
        for n in missing:
            threading.Thread(target=self._helper, args=(n,), daemon=True).start()
        job = (asked, packed, Future())
        self.q.put(job)
        return job[2]

    def wait_ready(self):
        """Wait until the copies have started, or given up."""
        while self.ready < len(self.running):
            time.sleep(0.1)

    def speed(self, seconds):
        """Count speech just finished; how many times faster than speech we
        are now, with all requests taken together."""
        now = time.time()
        with self.lock:
            if self.recent and now - self.recent[-1][0] > 15:
                self.recent = []
            self.recent = [r for r in self.recent if now - r[0] < 30] + [(now, seconds)]
            took = now - self.recent[0][0]
            return sum(r[1] for r in self.recent[1:]) / took if took > 1 else None

    def _here(self):
        while True:
            self._speak(*self.q.get())

    def _speak(self, asked, packed, future):
        try:
            samples, rate, _took = synthesize(live=False, **asked)
        except Exception as e:
            return future.set_exception(e)

        def pack():
            try:
                future.set_result((len(samples) / rate, *clip_file(samples, rate, packed)))
            except Exception as e:
                future.set_exception(e)
        PACKERS.submit(pack)

    def _helper(self, n):
        conn = process = job = None
        ready = False
        try:
            # One after another: starting takes more memory than running.
            with self.starting:
                free = free_memory()
                if free is not None and free < self.MEMORY:
                    raise MemoryError(f"only {free:.1f} GB of memory free")
                context = multiprocessing.get_context("spawn")
                conn, theirs = context.Pipe()
                process = context.Process(target=helper_main, args=(theirs,), daemon=True)
                process.start()
                theirs.close()
                if not conn.poll(180):
                    raise TimeoutError("it took too long")
                conn.recv()
            with self.lock:
                self.ready += 1
            ready = True
            print(f"copy {n + 1} of the voice is ready", flush=True)
            while True:
                try:
                    job = self.q.get(timeout=self.IDLE)
                except queue.Empty:
                    break
                WORKER.quiet.wait()
                conn.send(job[:2])
                answer = conn.recv()
                if isinstance(answer, str):  # perhaps the card's memory is full
                    self._speak(*job)
                else:
                    job[2].set_result(answer)
                job = None
        except Exception as e:
            reason = "it ended" if isinstance(e, (EOFError, OSError)) else e
            print(f"copy {n + 1} of the voice does not work ({reason}); going on without it", flush=True)
            if job:
                self.q.put(job)
            with self.lock:  # and do not try it again
                self.copies = min(self.copies, n)
        finally:
            if conn:
                conn.close()
            if process:
                process.join(5)
                if process.is_alive():
                    process.terminate()
            with self.lock:
                self.running.discard(n)
                self.ready -= ready


BOOK = None
COPIES_FILE = "copies.txt"  # written by the speed test


def wanted_copies():
    if ENGINE.name != "kokoro-torch":
        return 1  # the others keep their processor or card busy as it is
    for source in (lambda: os.environ["TTS_COPIES"], lambda: open(COPIES_FILE).read()):
        try:
            return min(max(int(source()), 1), 8)
        except (KeyError, OSError, ValueError):
            pass
    return 3 if ENGINE.device == "cuda" else 1


class Handler(BaseHTTPRequestHandler):
    server_version = "kindle-tts/1"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (self.address_string(), fmt % args))

    def _send(self, code, body, ctype="application/json", extra=None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def _json(self, code, obj):
        self._send(code, json.dumps(obj).encode())

    def _authorized(self):
        token = os.environ.get("TTS_TOKEN")
        if not token:
            return True
        return self.headers.get("Authorization", "") == "Bearer " + token

    def do_GET(self):
        if self.path == "/health":
            return self._json(200, {"ok": True, "engine": ENGINE.name, "dialogue": True,
                                    "batch": MAX_BATCH, "name": NAME})
        if not self._authorized():
            return self._json(401, {"error": "unauthorized"})
        if self.path == "/v1/audio/voices":
            return self._json(200, {"voices": sorted(VOICES)})
        return self._json(404, {"error": "not found"})

    def do_POST(self):
        path, _, query = self.path.partition("?")
        if path not in ("/v1/audio/speech", "/v1/audio/batch"):
            return self._json(404, {"error": "not found"})
        if not self._authorized():
            return self._json(401, {"error": "unauthorized"})
        try:
            length = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(length)
            ctype = self.headers.get("Content-Type", "").split(";")[0].strip()
            if ctype == "text/plain":
                # Plain text body, options in the query string; simpler for
                # a shell client than building JSON.
                req = {k: v[-1] for k, v in parse_qs(query).items()}
                req["input"] = body.decode("utf-8", "replace")
            else:
                req = json.loads(body or b"{}")
        except (ValueError, json.JSONDecodeError):
            return self._json(400, {"error": "body must be JSON or text/plain"})
        if path == "/v1/audio/batch":
            return self._batch(req, parse_qs(query).get("format") == ["opus"])
        try:
            asked = read_request(req)
        except ValueError as e:
            return self._json(400, {"error": str(e)})
        try:
            live = self.headers.get("X-TTS-Priority", "live").lower() != "batch"
            samples, rate, took = synthesize(live=live, **asked)
        except Exception as e:  # report engine errors to the client
            return self._json(500, {"error": f"synthesis failed: {e}"})
        wav, pcm = to_wav(samples, rate)
        dur = len(samples) / rate
        self.log_message("speech %d chars -> %.2fs audio in %.2fs (x%.1f realtime)",
                         len(asked["text"]), dur, took, dur / took if took else 0)
        extra = {"X-Audio-Duration": f"{dur:.3f}", "X-Synthesis-Seconds": f"{took:.3f}",
                 "X-Sample-Rate": str(rate)}
        if req.get("response_format") == "pcm":
            return self._send(200, pcm, "audio/pcm", extra)
        return self._send(200, wav, "audio/wav", extra)

    def _batch(self, requests, packed):
        """Many sentences, as a tar of 0.opus, 1.opus ... (or .wav).

        A sentence that fails is left out.
        """
        if not isinstance(requests, list) or not 0 < len(requests) <= MAX_BATCH:
            return self._json(400, {"error": f"expected a list of 1 to {MAX_BATCH} requests"})
        t0, spoken, work = time.time(), 0.0, []
        for i, req in enumerate(requests):
            try:
                work.append((i, BOOK.submit(read_request(req), packed)))
            except ValueError as e:
                self.log_message("sentence %d of a batch failed: %s", i, e)
        out = io.BytesIO()
        with tarfile.open(fileobj=out, mode="w", format=tarfile.USTAR_FORMAT) as tar:
            for i, job in work:
                try:
                    seconds, kind, data = job.result()
                except Exception as e:
                    self.log_message("sentence %d of a batch failed: %s", i, e)
                    continue
                spoken += seconds
                entry = tarfile.TarInfo(f"{i}.{kind}")
                entry.size = len(data)
                tar.addfile(entry, io.BytesIO(data))
        speed = BOOK.speed(spoken)
        self.log_message("batch of %d sentences -> %.0fs audio in %.2fs%s",
                         len(requests), spoken, time.time() - t0,
                         f" (all together x{speed:.0f} realtime)" if speed else "")
        return self._send(200, out.getvalue(), "application/x-tar")


class Server(ThreadingHTTPServer):
    daemon_threads = True
    # On Windows this would let two servers share the port unnoticed.
    allow_reuse_address = os.name != "nt"

    def handle_error(self, request, client_address):
        """A cut connection is one line, not a page of traceback."""
        e = sys.exc_info()[1]
        if not isinstance(e, OSError):
            return super().handle_error(request, client_address)
        print(f"{client_address[0]} connection cut: {e}", file=sys.stderr, flush=True)
        if e.errno == errno.EBADF:
            # The system closed it under us: seen with a filter on the Mac.
            print("  This computer itself cut it. A firewall or security program is\n"
                  "  probably blocking incoming connections to Python.",
                  file=sys.stderr, flush=True)


TEST_TEXT = [
    "\u201cNo.\u201d",
    "He waited.",
    "The gate was already open when they came down the hill.",
    "She had not slept, and it showed; but nobody at the table was unkind enough to say so.",
    "By noon the rain had stopped, the road was drying at the edges, and the first carts "
    "were moving again, slowly, with much shouting and very little progress.",
    "It was the kind of house that seemed to have been built by several people who disliked "
    "each other: the windows did not match, the stairs changed direction twice for no reason "
    "anyone could give, and the kitchen, which should have been warm, was always the coldest "
    "room in it.",
]


def speed_test():
    """Print how fast this computer is: one by one, then as for a whole book."""
    speak_test()
    batch_test()


def batch_test():
    """As for a whole book; on a graphics card with one copy of the voice and
    with more, to find out how many are best for it."""
    most = 1
    if ENGINE.name == "kokoro-torch":
        most = max(wanted_copies(), 4 if ENGINE.device == "cuda" else 1)
    results = {}
    if most > 1:
        print("\nPreparing a book, with more and more copies of the voice:", flush=True)
    for copies in range(1, most + 1):
        BOOK.copies = copies
        speed, words, kind = book_speed()
        if BOOK.copies < copies:
            break  # it did not start
        results[copies] = speed
        print(f"{'Preparing a book' if most == 1 else copies}: {speed:.0f} times faster than speech, "
              f"{words:.0f} words per second ({kind})", flush=True)
    if most > 1:
        # Each takes memory, so one more must be worth it.
        best = min(c for c in results if results[c] >= 0.95 * max(results.values()))
        with open(COPIES_FILE, "w") as f:
            f.write(f"{best}\n")
        print(f"Best for this computer: {best}. The server will use that from now on.", flush=True)


def book_speed():
    """(times faster than speech, words per second, kind of file)"""
    def ask(i):
        text = TEST_TEXT[i % 5]
        return len(text.split()), BOOK.submit({"text": text, "voice": "af_heart", "speed": 1.0,
                                               "lang": "en-us"}, True)

    ask(0)[1].result()
    BOOK.wait_ready()
    t0, i, jobs, spoken, words = time.time(), 0, [], 0.0, 0
    while jobs or i == 0:
        while len(jobs) < 4 * BOOK.copies and time.time() < t0 + 10:
            jobs.append(ask(i))
            i += 1
        count, job = jobs.pop(0)
        seconds, kind, _data = job.result()
        spoken += seconds
        words += count
    took = time.time() - t0
    return spoken / took, words / took, kind


def speak_test():
    """Speak sentences of all lengths for about 20 seconds and report."""
    device = getattr(ENGINE, "device_name", None)
    print(f"\nEngine: {ENGINE.name}" + (f" on {device}" if device else ""), flush=True)
    for text in TEST_TEXT:  # the first time at each length can be slower
        synthesize(text, "af_heart", 1.0, "en-us")
    spoken = busy = 0.0
    slowest = words = 0
    end = time.time() + 20
    while time.time() < end:
        for text in TEST_TEXT:
            samples, rate, took = synthesize(text, "af_heart", 1.0, "en-us")
            spoken += len(samples) / rate
            busy += took
            slowest = max(slowest, took)
            words += len(text.split())
    print(f"{spoken / busy:.0f} times faster than speech, {words / busy:.0f} words per second")
    print(f"Slowest sentence: {slowest:.2f} s")
    print(f"A book of 10 hours: about {600 * busy / spoken:.0f} minutes of work for this computer")
    wav, _pcm = to_wav(samples, rate)
    with open("speed-test.wav", "wb") as f:
        f.write(wav)
    print("speed-test.wav has the last sentence, to hear that it sounds right.", flush=True)


def main():
    global ENGINE, VOICES, WORKER, BOOK
    ENGINE = load_engine()
    VOICES = set(ENGINE.voices())
    WORKER = Worker()
    BOOK = Book(wanted_copies())
    # Warm up so the first real request is not slow.
    synthesize("Ready.", "af_heart", 1.0, "en-us")
    if "--speed-test" in sys.argv:
        return speed_test()
    host = os.environ.get("TTS_HOST", "0.0.0.0")
    port = int(os.environ.get("TTS_PORT", "8880"))
    httpd = Server((host, port), Handler)
    print(f"listening on http://{host}:{port}", flush=True)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        print("stopped", flush=True)


if __name__ == "__main__":
    main()
