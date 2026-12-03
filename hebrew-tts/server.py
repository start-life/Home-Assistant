#!/usr/bin/env python3
"""Hebrew text-to-speech for Home Assistant.

BlueTTS v3 (MIT, github.com/maxmelichov/BlueTTS) served over the Wyoming protocol, plus a small web page
for the settings and for trying sentences. Installed by hebrew-tts-lxc.sh
(github.com/start-life/Home-Assistant).

  Wyoming (Home Assistant):  tcp://0.0.0.0:10200   - one voice per BlueTTS voice + "default"
  Settings page:             http://0.0.0.0:10201  - voice, speed, steps, precision, pause, volume,
                                                    optional password for changes (web.json next to settings.json)

Per-request overrides from Home Assistant go in the voice's "speaker" field, e.g. "speed=1.3,steps=8".
"""
import argparse
import asyncio
import gc
import hashlib
import hmac
import io
import json
import logging
import os
import re
import secrets
import threading
import time
import wave
from functools import partial
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from importlib.metadata import version as pkg_version

import numpy as np
from blue_onnx import BlueTTS, load_voice_style
from wyoming.audio import AudioChunk, AudioStart, AudioStop
from wyoming.error import Error
from wyoming.event import Event
from wyoming.info import Attribution, Describe, Info, TtsProgram, TtsVoice
from wyoming.server import AsyncEventHandler, AsyncServer
from wyoming.tts import Synthesize, SynthesizeChunk, SynthesizeStart, SynthesizeStop, SynthesizeStopped

VERSION = "1.0.0"
LOG = logging.getLogger("hebrew-tts")

# Voices of the BlueV3 bundle: id -> (Hebrew name, gender). Unknown ids are shown by id.
VOICE_NAMES = {
    "adam": ("אדם", "m"), "ariel": ("אריאל", "m"), "daniel": ("דניאל", "m"), "david": ("דוד", "m"),
    "ethan": ("איתן", "m"), "jonathan": ("יונתן", "m"), "michael": ("מיכאל", "m"),
    "emma": ("אמה", "f"), "lily": ("לילי", "f"), "maya": ("מאיה", "f"), "noa": ("נועה", "f"),
    "sara": ("שרה", "f"), "shira": ("שירה", "f"), "tamar": ("תמר", "f"), "yael": ("יעל", "f"),
}
GENDER = {"m": "גבר", "f": "אישה"}

DEFAULTS = {"voice": "david", "speed": 1.15, "steps": 16, "precision": "int8",
            "pause": 0.2, "volume": 1.0}
STEPS = (4, 8, 12, 16, 24, 32)
MAX_TEXT = 3000          # characters per request from the web page
CHUNK_SAMPLES = 4096     # samples per Wyoming audio chunk


# =============================================================================
#  Settings
# =============================================================================
def clamp(v, lo, hi):
    return max(lo, min(hi, v))


def validate(raw: dict, base: dict, voices: list) -> dict:
    """Merge raw values into base; invalid values are ignored (the base value stays)."""
    s = dict(base)
    if raw.get("voice") in voices:
        s["voice"] = raw["voice"]
    for key, lo, hi in (("speed", 0.5, 2.0), ("pause", 0.0, 2.0), ("volume", 0.2, 2.0)):
        try:
            if key in raw:
                s[key] = round(clamp(float(raw[key]), lo, hi), 2)
        except (TypeError, ValueError):
            pass
    try:
        if "steps" in raw:
            s["steps"] = int(clamp(int(raw["steps"]), 1, 64))
    except (TypeError, ValueError):
        pass
    if raw.get("precision") in ("int8", "fp32"):
        s["precision"] = raw["precision"]
    return s


def parse_speaker(speaker) -> dict:
    """'speed=1.3,steps=8' (or just '1.3' = speed) -> overrides dict."""
    out = {}
    if not speaker:
        return out
    for part in re.split(r"[,;\s]+", str(speaker).strip()):
        if "=" in part:
            k, v = part.split("=", 1)
            out[k.strip().lower()] = v.strip()
        elif re.fullmatch(r"\d+(\.\d+)?", part):
            out["speed"] = part
    return out


# =============================================================================
#  Text
# =============================================================================
_MD = [
    (re.compile(r"```.*?```", re.S), " "),                 # code blocks
    (re.compile(r"`([^`]*)`"), r"\1"),                     # inline code
    (re.compile(r"!?\[([^\]]*)\]\([^)]*\)"), r"\1"),       # links / images -> their text
    (re.compile(r"https?://\S+"), " "),                    # bare URLs
    (re.compile(r"^\s{0,3}#{1,6}\s*", re.M), ""),          # headings
    (re.compile(r"^\s*(?:[-*+•]|\d+[.)])\s+", re.M), ""),  # list markers
    (re.compile(r"(\*\*|__|\*|~~)"), ""),                  # bold / italic / strike
    (re.compile(r"^\s*\|?[-:| ]{3,}\|?\s*$", re.M), ""),   # table rules
    (re.compile(r"\|"), ", "),                             # table cells
]


def clean_text(text: str) -> str:
    """Language-model answers often contain Markdown: keep the words, drop the symbols."""
    for rx, rep in _MD:
        text = rx.sub(rep, text)
    lines = [ln.strip() for ln in text.splitlines()]
    out = []
    for ln in lines:
        if not ln:
            continue
        if out and not re.search(r"[.!?…:;,]$", out[-1]):
            out[-1] += "."                                  # a line break is a sentence end
        out.append(ln)
    return re.sub(r"\s+", " ", " ".join(out)).strip()


_SENT_END = re.compile(r"(?<=[.!?…])[\"'״”’)\]]*\s+")


def split_sentences(text: str) -> list:
    """Sentences for streaming; very short pieces are joined to the next one."""
    parts = [p.strip() for p in _SENT_END.split(text) if p and p.strip()]
    out = []
    for p in parts:
        if out and len(out[-1]) < 12:
            out[-1] += " " + p
        else:
            out.append(p)
    return out


def take_complete(buf: str):
    """Streaming input: (text of the complete sentences, rest still being written)."""
    last = None
    for m in _SENT_END.finditer(buf):
        last = m
    if last is None:
        if len(buf) > 300:                                  # a long sentence without an end: cut at a comma
            cut = max(buf.rfind(", "), buf.rfind("، "))
            if cut > 80:
                return buf[:cut + 1], buf[cut + 2:]
        return "", buf
    return buf[:last.end()], buf[last.end():]


# =============================================================================
#  Engine
# =============================================================================
class Engine:
    def __init__(self, model_dir: str, settings_path: str):
        self.model_dir = model_dir
        self.settings_path = settings_path
        self.lock = threading.RLock()
        self.tts = None
        self.loaded = None          # precision of the loaded model
        self.loading = False
        self.error = ""
        self.styles = {}
        vdir = os.path.join(model_dir, "voices")
        self.voices = sorted(f[:-5] for f in os.listdir(vdir) if f.endswith(".json"))
        if not self.voices:
            raise SystemExit(f"No voices in {vdir}")
        defaults = dict(DEFAULTS)
        if defaults["voice"] not in self.voices:
            defaults["voice"] = self.voices[0]
        self.defaults = defaults
        self.settings = validate(self._read_settings(), defaults, self.voices)
        self.started = time.time()
        self.requests = 0
        self.conf_path = os.path.join(os.path.dirname(os.path.abspath(settings_path)), "web.json")

    # ---- optional password for changes (the settings page) ----
    def _conf(self) -> dict:
        try:
            with open(self.conf_path, encoding="utf-8") as f:
                return json.load(f)
        except (OSError, ValueError):
            return {}

    def password_on(self) -> bool:
        return bool(self._conf().get("password"))

    def check_password(self, given: str) -> bool:
        stored = self._conf().get("password")
        if not stored:
            return True
        try:
            _, it, salt, digest = stored.split("$")
            calc = hashlib.pbkdf2_hmac("sha256", (given or "").encode(), bytes.fromhex(salt), int(it)).hex()
            return hmac.compare_digest(calc, digest)
        except ValueError:
            return False

    def set_password(self, new: str):
        c = self._conf()
        if new:
            if len(new) < 4:
                raise ValueError("סיסמה של 4 תווים לפחות")
            salt, it = secrets.token_bytes(16), 200_000
            c["password"] = f"pbkdf2${it}${salt.hex()}${hashlib.pbkdf2_hmac('sha256', new.encode(), salt, it).hex()}"
        else:
            c.pop("password", None)
        tmp = self.conf_path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(c, f)
        os.chmod(tmp, 0o600)
        os.replace(tmp, self.conf_path)
        LOG.info("Password %s", "set" if new else "removed")

    # ---- settings ----
    def _read_settings(self) -> dict:
        try:
            with open(self.settings_path, encoding="utf-8") as f:
                return json.load(f)
        except FileNotFoundError:
            return {}
        except (OSError, ValueError) as e:
            LOG.warning("Cannot read %s (%s) - using defaults", self.settings_path, e)
            return {}

    def save_settings(self, raw: dict) -> dict:
        new = validate(raw, self.settings, self.voices)
        tmp = self.settings_path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(new, f, ensure_ascii=False, indent=2)
        os.replace(tmp, self.settings_path)
        old_precision = self.settings["precision"]
        self.settings = new
        LOG.info("Settings saved: %s", new)
        if new["precision"] != old_precision:
            # ONNX Runtime does not give the old model's memory back to the system, so a second model in the
            # same process would need RAM for both. Exit instead: systemd (Restart=always) starts the server
            # again in a few seconds and it loads only the new one.
            LOG.info("Precision changed to %s - restarting to load the model", new["precision"])
            self.loading = True
            threading.Timer(0.5, lambda: os._exit(0)).start()
        return new

    # ---- model ----
    def load(self):
        """(Re)loads the model in the current precision. The old one is freed first (RAM)."""
        with self.lock:
            precision = self.settings["precision"]
            if self.tts is not None and self.loaded == precision:
                return
            self.loading, self.error = True, ""
            try:
                self.tts, self.styles = None, {}
                gc.collect()
                t0 = time.perf_counter()
                d = self.model_dir
                self.tts = BlueTTS(onnx_dir=f"{d}/onnx", style_json=f"{d}/voices/{self.settings['voice']}.json",
                                   renikud_path=f"{d}/frontend/renikud/model.onnx", precision=precision)
                self.tts.synthesize("שלום.", lang="he", total_step=4)       # warm-up
                self.loaded = precision
                LOG.info("Model loaded (%s) in %.1f s", precision, time.perf_counter() - t0)
            except Exception as e:  # noqa: BLE001 - shown on the page and in the journal
                self.error = f"{type(e).__name__}: {e}"
                LOG.exception("Model load failed")
                raise
            finally:
                self.loading = False

    def style(self, voice: str):
        if voice not in self.styles:
            self.styles[voice] = load_voice_style([os.path.join(self.model_dir, "voices", f"{voice}.json")])
        return self.styles[voice]

    def options(self, voice=None, overrides=None) -> dict:
        """Effective options for one request: saved settings + voice + overrides."""
        raw = dict(overrides or {})
        if voice and voice != "default":
            raw["voice"] = voice
        o = validate(raw, self.settings, self.voices)
        o.pop("precision", None)       # precision is a model setting, not per request
        return o

    @property
    def sample_rate(self) -> int:
        return self.tts.sample_rate if self.tts is not None else 44100

    def render(self, text: str, o: dict, first: bool = True) -> np.ndarray:
        """One sentence (or a short text) -> float32 audio, with the pause in front unless it is the first."""
        with self.lock:
            if self.tts is None:
                self.load()
            audio, _ = self.tts.synthesize(text, lang="he", style=self.style(o["voice"]), speed=o["speed"],
                                           total_step=o["steps"], normalize_text=True)
        audio = np.asarray(audio, dtype=np.float32).reshape(-1)
        if o["volume"] != 1.0:
            audio = np.clip(audio * o["volume"], -1.0, 1.0)
        if not first and o["pause"] > 0:
            audio = np.concatenate([np.zeros(int(o["pause"] * self.sample_rate), dtype=np.float32), audio])
        return audio

    def render_all(self, text: str, o: dict) -> np.ndarray:
        parts = [self.render(s, o, i == 0) for i, s in enumerate(split_sentences(clean_text(text)))]
        return np.concatenate(parts) if parts else np.zeros(0, dtype=np.float32)

    def voice_list(self) -> list:
        out = []
        for v in self.voices:
            name, g = VOICE_NAMES.get(v, (v, ""))
            out.append({"id": v, "name": name, "gender": g,
                        "label": f"{name} ({GENDER[g]})" if g else name})
        return out


def pcm16(audio: np.ndarray) -> bytes:
    return (np.clip(audio, -1.0, 1.0) * 32767).astype("<i2").tobytes()


# =============================================================================
#  Wyoming
# =============================================================================
def make_info(engine: Engine) -> Info:
    attribution = Attribution(name="BlueTTS (Max Melichov)", url="https://github.com/maxmelichov/BlueTTS")
    voices = [TtsVoice(name="default", description="ברירת מחדל (מדף ההגדרות)", attribution=attribution,
                       installed=True, version=None, languages=["he"])]
    for v in engine.voice_list():
        voices.append(TtsVoice(name=v["id"], description=v["label"], attribution=attribution,
                               installed=True, version=None, languages=["he"]))
    return Info(tts=[TtsProgram(name="hebrew-tts", description="BlueTTS v3 - Hebrew", attribution=attribution,
                                installed=True, version=VERSION, voices=voices,
                                supports_synthesize_streaming=True)])


class WyomingHandler(AsyncEventHandler):
    def __init__(self, engine: Engine, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.engine = engine
        self.streaming = False
        self.buf = ""
        self.opts = None
        self.audio_started = False
        self.first = True

    def _begin(self, voice):
        name = getattr(voice, "name", None) if voice else None
        speaker = getattr(voice, "speaker", None) if voice else None
        self.opts = self.engine.options(name, parse_speaker(speaker))
        self.audio_started, self.first = False, True

    async def _speak(self, text: str):
        loop = asyncio.get_running_loop()
        for sentence in split_sentences(clean_text(text)):
            t0 = time.perf_counter()
            audio = await loop.run_in_executor(None, self.engine.render, sentence, self.opts, self.first)
            self.first = False
            rate = self.engine.sample_rate
            if not self.audio_started:
                await self.write_event(AudioStart(rate=rate, width=2, channels=1).event())
                self.audio_started = True
            data = pcm16(audio)
            step = CHUNK_SAMPLES * 2
            for i in range(0, len(data), step):
                await self.write_event(AudioChunk(rate=rate, width=2, channels=1, audio=data[i:i + step]).event())
            LOG.debug("%.2f s for %.1f s audio: %s", time.perf_counter() - t0, len(audio) / rate, sentence[:60])

    async def _end_audio(self):
        if not self.audio_started:
            await self.write_event(AudioStart(rate=self.engine.sample_rate, width=2, channels=1).event())
        await self.write_event(AudioStop().event())
        self.engine.requests += 1

    async def handle_event(self, event: Event) -> bool:
        try:
            if Describe.is_type(event.type):
                await self.write_event(make_info(self.engine).event())
            elif SynthesizeStart.is_type(event.type):
                self.streaming, self.buf = True, ""
                self._begin(SynthesizeStart.from_event(event).voice)
            elif SynthesizeChunk.is_type(event.type):
                if self.streaming:
                    self.buf += SynthesizeChunk.from_event(event).text
                    ready, self.buf = take_complete(self.buf)
                    if ready.strip():
                        await self._speak(ready)
            elif Synthesize.is_type(event.type):
                if self.streaming:
                    return True          # the full text is repeated for old servers - already spoken
                s = Synthesize.from_event(event)
                self._begin(s.voice)
                LOG.info("Synthesize (%s, %d chars)", self.opts["voice"], len(s.text))
                await self._speak(s.text)
                await self._end_audio()
            elif SynthesizeStop.is_type(event.type):
                if self.streaming:
                    if self.buf.strip():
                        await self._speak(self.buf)
                    self.buf = ""
                    await self._end_audio()
                    await self.write_event(SynthesizeStopped().event())
                    self.streaming = False
                    LOG.info("Streamed synthesis finished (%s)", self.opts["voice"])
        except Exception as e:  # noqa: BLE001
            LOG.exception("Synthesis failed")
            await self.write_event(Error(text=str(e), code=type(e).__name__).event())
        return True


# =============================================================================
#  Web page
# =============================================================================
def wav_bytes(audio: np.ndarray, rate: int) -> bytes:
    bio = io.BytesIO()
    with wave.open(bio, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(pcm16(audio))
    return bio.getvalue()


def make_web_handler(engine: Engine, html_path: str, wyoming_uri: str):
    class Web(BaseHTTPRequestHandler):
        server_version = f"hebrew-tts/{VERSION}"

        def log_message(self, fmt, *args):  # quiet: only errors go to the journal
            pass

        def _send(self, code: int, body: bytes, ctype: str, extra=None):
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            for k, v in (extra or {}).items():
                self.send_header(k, v)
            self.end_headers()
            self.wfile.write(body)

        def _json(self, obj, code=200):
            self._send(code, json.dumps(obj, ensure_ascii=False).encode(), "application/json; charset=utf-8")

        def _body(self) -> dict:
            n = int(self.headers.get("Content-Length") or 0)
            if n > 100_000:
                raise ValueError("request too large")
            return json.loads(self.rfile.read(n) or b"{}")

        def state(self) -> dict:
            try:
                versions = {p: pkg_version(p) for p in ("blue-onnx", "renikud-plus", "onnxruntime", "wyoming")}
            except Exception:  # noqa: BLE001
                versions = {}
            return {"settings": engine.settings, "defaults": engine.defaults, "voices": engine.voice_list(),
                    "steps": STEPS, "loaded": engine.loaded, "loading": engine.loading, "error": engine.error,
                    "version": VERSION, "versions": versions, "wyoming": wyoming_uri,
                    "sample_rate": engine.sample_rate, "uptime": int(time.time() - engine.started),
                    "requests": engine.requests, "max_text": MAX_TEXT, "password": engine.password_on()}

        def do_GET(self):
            path = self.path.split("?", 1)[0]
            if path in ("/", "/index.html"):
                try:
                    with open(html_path, "rb") as f:
                        self._send(200, f.read(), "text/html; charset=utf-8")
                except OSError:
                    self._send(500, b"index.html missing", "text/plain")
            elif path == "/api/state":
                self._json(self.state())
            elif path == "/health":
                self._send(200 if engine.tts is not None else 503, b"ok", "text/plain")
            else:
                self._send(404, b"not found", "text/plain")

        def do_POST(self):
            try:
                body = self._body()
                # Trying a sentence changes nothing: open. Everything else needs the password, if one is set.
                if self.path != "/api/synthesize" and not engine.check_password(self.headers.get("X-Password", "")):
                    return self._json({"error": "סיסמה שגויה", "auth": True}, 401)
                if self.path == "/api/login":
                    self._json({"ok": True})
                elif self.path == "/api/password":
                    engine.set_password(str(body.get("new", "")))
                    self._json(self.state())
                elif self.path == "/api/settings":
                    engine.save_settings(body)
                    self._json(self.state())
                elif self.path == "/api/synthesize":
                    text = str(body.get("text", "")).strip()
                    if not text:
                        return self._json({"error": "אין טקסט"}, 400)
                    if len(text) > MAX_TEXT:
                        return self._json({"error": f"הטקסט ארוך מ-{MAX_TEXT} תווים"}, 400)
                    o = engine.options(body.get("voice"), body)
                    t0 = time.perf_counter()
                    audio = engine.render_all(text, o)
                    sec = time.perf_counter() - t0
                    rate = engine.sample_rate
                    LOG.info("Web synthesis (%s, %d chars): %.2f s", o["voice"], len(text), sec)
                    self._send(200, wav_bytes(audio, rate), "audio/wav",
                               {"X-Synth-Seconds": f"{sec:.2f}", "X-Audio-Seconds": f"{len(audio) / rate:.2f}"})
                else:
                    self._send(404, b"not found", "text/plain")
            except ValueError as e:
                self._json({"error": str(e)}, 400)
            except Exception as e:  # noqa: BLE001
                LOG.exception("Web request failed")
                self._json({"error": str(e)}, 500)

    return Web


# =============================================================================
#  Main
# =============================================================================
def main():
    env = os.environ.get
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--uri", default=env("HTTS_URI", "tcp://0.0.0.0:10200"), help="Wyoming address")
    ap.add_argument("--web-host", default=env("HTTS_WEB_HOST", "0.0.0.0"))
    ap.add_argument("--web-port", type=int, default=int(env("HTTS_WEB_PORT", "10201")), help="0 = no web page")
    ap.add_argument("--models", default=env("HTTS_MODELS", "/var/lib/hebrew-tts/bluev3"))
    ap.add_argument("--settings", default=env("HTTS_SETTINGS", "/var/lib/hebrew-tts/settings.json"))
    ap.add_argument("--html", default=env("HTTS_HTML", os.path.join(os.path.dirname(__file__), "index.html")))
    ap.add_argument("--debug", action="store_true", default=env("HTTS_DEBUG", "") == "1")
    a = ap.parse_args()
    logging.basicConfig(level=logging.DEBUG if a.debug else logging.INFO, format="%(levelname)s %(message)s")

    engine = Engine(a.models, a.settings)
    LOG.info("hebrew-tts %s, %d voices, settings %s", VERSION, len(engine.voices), engine.settings)
    engine.load()

    if a.web_port:
        httpd = ThreadingHTTPServer((a.web_host, a.web_port), make_web_handler(engine, a.html, a.uri))
        threading.Thread(target=httpd.serve_forever, daemon=True).start()
        LOG.info("Settings page on http://%s:%d", a.web_host, a.web_port)

    server = AsyncServer.from_uri(a.uri)
    LOG.info("Wyoming server on %s", a.uri)
    asyncio.run(server.run(partial(WyomingHandler, engine)))


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
