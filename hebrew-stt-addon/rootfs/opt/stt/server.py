#!/usr/bin/env python3
"""Hebrew STT: speech to text for Home Assistant on the CPU, with tinyasr.

  Wyoming (speech to text)   STT_URI        tcp://0.0.0.0:10300
  settings page              STT_WEB_PORT   10301 (in the add-on: Home Assistant's ingress only)

The recognizer is tinyasr (github.com/dkaraush/tinyasr, GPL-3.0-or-later), run by tinyasr-cli
(github.com/start-life/tinyasr-cli) as one child process: "tinyasr-cli serve", JSON lines and float32 audio on its
stdin, JSON lines on its stdout. Its models are one .tzf file (35-50 MB) per language or group of languages, hosted
unmodified on huggingface.co/LifeAi-dev/tinyasr, downloaded on first use into STT_DATA/models. The language detector
(tinylid.bin, 4.4 MB) is downloaded only when several languages are chosen.

Language, as chosen on the page:
  auto   the language Home Assistant asks for (the voice assistant's language). Nothing is guessed.
  fixed  always one language, whatever Home Assistant asks for.
  multi  tinylid tells which of the chosen languages is spoken, then that language's model writes it.

No voice activity detection here: Home Assistant (or the satellite) decides when the speech ends.
"""

import argparse
import array
import asyncio
import contextlib
import json
import logging
import os
import re
import sys
import threading
import time
import urllib.request
from collections import deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote

from wyoming.asr import Transcribe, Transcript
from wyoming.audio import AudioChunk, AudioChunkConverter, AudioStart, AudioStop
from wyoming.error import Error
from wyoming.event import Event
from wyoming.info import AsrModel, AsrProgram, Attribution, Describe, Info
from wyoming.server import AsyncEventHandler, AsyncServer

VERSION = "1.0.1"
LOG = logging.getLogger("hebrew-stt")

REPO = "https://huggingface.co/LifeAi-dev/tinyasr/resolve/main/"
LID_FILE, LID_BYTES = "tinylid.bin", 4_438_743
RATE = 16000
CHUNK = 5120               # samples pushed at a time: 320 ms, the model's step
BEAM = 4
TERMS_SCORE = 2.5          # how strongly the terms are preferred (tinyasr's default is 1.3)
MAX_TERMS = 64             # tinyasr keeps the first 64
MAX_TERM_LEN = 20
MAX_AUDIO = 120 * RATE     # samples kept for one request when it cannot be decoded as it comes
RECENT = 20

# "תכבה" sounds like "תחבה" and is often written so; with these verbs as terms the errors on spoken commands fell
# from 4.4% to 1.0% of the words (600 commands, 15 voices). Device names as terms made it worse (5.1%): only the
# exact form is preferred, and people say "המזגן", "בסלון".
VERBS = ["תכבה", "תדליק", "תפתח", "תסגור", "תפעיל", "תעלה", "תוריד", "תנעל", "תעמעם", "תוסיף", "תחזיר", "תשלח"]

# A language: our code (Whisper's, as Home Assistant uses) -> (Hebrew name, English name, model file, the model's
# own code). Several languages share a file. The table and the file sizes are swift-speak's (core/tinyasr_models.py).
LANGS = {
    "he": ("עברית", "Hebrew", "he", "he"),
    "en": ("אנגלית", "English", "en-ru-uk", "en"),
    "ru": ("רוסית", "Russian", "en-ru-uk", "ru"),
    "uk": ("אוקראינית", "Ukrainian", "en-ru-uk", "uk"),
    "es": ("ספרדית", "Spanish", "en-es-it-pt", "es"),
    "it": ("איטלקית", "Italian", "en-es-it-pt", "it"),
    "pt": ("פורטוגזית", "Portuguese", "en-es-it-pt", "pt"),
    "fa": ("פרסית", "Persian", "fa", "fa"),
    "km": ("חמרית", "Khmer", "en-km", "km"),
    "ar": ("ערבית", "Arabic", "ar", "ar"),
    "id": ("אינדונזית", "Indonesian", "id-ms", "id"),
    "ms": ("מלאית", "Malay", "id-ms", "ms"),
    "fr": ("צרפתית", "French", "fr-de", "fr"),
    "de": ("גרמנית", "German", "fr-de", "de"),
    "zh": ("סינית", "Chinese", "zh", "zh-Hans"),
    "tr": ("טורקית", "Turkish", "tr-az", "tr"),
    "az": ("אזרית", "Azerbaijani", "tr-az", "az"),
    "hi": ("הינדי", "Hindi", "hi-mr-ur", "hi"),
    "mr": ("מראטהית", "Marathi", "hi-mr-ur", "mr"),
    "ur": ("אורדו", "Urdu", "hi-mr-ur", "ur"),
    "pl": ("פולנית", "Polish", "pl-cs-sk", "pl"),
    "cs": ("צ'כית", "Czech", "pl-cs-sk", "cs"),
    "sk": ("סלובקית", "Slovak", "pl-cs-sk", "sk"),
    "bg": ("בולגרית", "Bulgarian", "bg-sr-hr-bs-sl-mk", "bg"),
    "sr": ("סרבית", "Serbian", "bg-sr-hr-bs-sl-mk", "sr"),
    "hr": ("קרואטית", "Croatian", "bg-sr-hr-bs-sl-mk", "hr"),
    "bs": ("בוסנית", "Bosnian", "bg-sr-hr-bs-sl-mk", "bs"),
    "sl": ("סלובנית", "Slovenian", "bg-sr-hr-bs-sl-mk", "sl"),
    "mk": ("מקדונית", "Macedonian", "bg-sr-hr-bs-sl-mk", "mk"),
    "ko": ("קוריאנית", "Korean", "ko", "ko"),
    "vi": ("וייטנאמית", "Vietnamese", "vi", "vi"),
    "nl": ("הולנדית", "Dutch", "nl-sv-no-da-is-af", "nl"),
    "sv": ("שוודית", "Swedish", "nl-sv-no-da-is-af", "sv"),
    "no": ("נורווגית", "Norwegian", "nl-sv-no-da-is-af", "no-Bokmål"),
    "da": ("דנית", "Danish", "nl-sv-no-da-is-af", "da"),
    "is": ("איסלנדית", "Icelandic", "nl-sv-no-da-is-af", "is"),
    "af": ("אפריקאנס", "Afrikaans", "nl-sv-no-da-is-af", "af"),
    "ja": ("יפנית", "Japanese", "ja", "ja"),
    "kk": ("קזחית", "Kazakh", "kk-ky", "kk"),
    "ky": ("קירגיזית", "Kyrgyz", "kk-ky", "ky"),
    "uz": ("אוזבקית", "Uzbek", "uz", "uz-Latn"),
    "th": ("תאית", "Thai", "th-lo", "th"),
    "lo": ("לאו", "Lao", "th-lo", "lo"),
    "my": ("בורמזית", "Burmese", "my", "my"),
    "hu": ("הונגרית", "Hungarian", "hu-fi-et", "hu"),
    "fi": ("פינית", "Finnish", "hu-fi-et", "fi"),
    "et": ("אסטונית", "Estonian", "hu-fi-et", "et"),
    "ro": ("רומנית", "Romanian", "ro-sq", "ro"),
    "sq": ("אלבנית", "Albanian", "ro-sq", "sq"),
    "el": ("יוונית", "Greek", "el", "el"),
    "lt": ("ליטאית", "Lithuanian", "lt-lv", "lt"),
    "lv": ("לטבית", "Latvian", "lt-lv", "lv"),
    "ka": ("גאורגית", "Georgian", "ka-hy", "ka"),
    "hy": ("ארמנית", "Armenian", "ka-hy", "hy"),
    "yue": ("קנטונזית", "Cantonese", "yue", "yue"),
    "gu": ("גוג'ראטית", "Gujarati", "gu-bn-pa-si-or-as", "gu"),
    "bn": ("בנגלית", "Bengali", "bn", "bn"),
    "pa": ("פנג'אבית", "Punjabi", "gu-bn-pa-si-or-as", "pa"),
    "si": ("סינהלית", "Sinhala", "gu-bn-pa-si-or-as", "si"),
    "or": ("אודיה", "Odia", "gu-bn-pa-si-or-as", "or"),
    "as": ("אסאמית", "Assamese", "gu-bn-pa-si-or-as", "as"),
    "ta": ("טמילית", "Tamil", "ta-te-kn-ml", "ta"),
    "te": ("טלוגו", "Telugu", "ta-te-kn-ml", "te"),
    "kn": ("קנדית", "Kannada", "ta-te-kn-ml", "kn"),
    "ml": ("מלאיאלאם", "Malayalam", "ta-te-kn-ml", "ml"),
    "mn": ("מונגולית", "Mongolian", "mn", "mn"),
    "tg": ("טג'יקית", "Tajik", "tg", "tg"),
    "tt": ("טטרית", "Tatar", "tt-ba", "tt"),
    "ba": ("בשקירית", "Bashkir", "tt-ba", "ba"),
    "be": ("בלארוסית", "Belarusian", "be", "be"),
    "am": ("אמהרית", "Amharic", "am", "am"),
    "tk": ("טורקמנית", "Turkmen", "tk", "tk"),
    "ku": ("כורדית", "Kurdish", "ku", "ku-Kurmanji,ku-Sorani"),
}
SIZES = {
    "am": 41_182_851,
    "ar": 47_732_701,
    "be": 41_182_431,
    "bg-sr-hr-bs-sl-mk": 41_178_617,
    "bn": 40_115_488,
    "el": 40_113_843,
    "en-es-it-pt": 36_923_569,
    "en-km": 34_618_350,
    "en-ru-uk": 38_257_705,
    "fa": 40_114_515,
    "fr-de": 37_013_290,
    "gu-bn-pa-si-or-as": 42_788_832,
    "he": 42_249_722,
    "hi-mr-ur": 42_916_681,
    "hu-fi-et": 42_240_304,
    "id-ms": 37_020_915,
    "ja": 43_302_166,
    "ka-hy": 41_183_471,
    "kk-ky": 42_249_763,
    "ko": 42_241_406,
    "ku": 41_178_347,
    "lt-lv": 41_175_992,
    "mn": 41_184_009,
    "my": 40_117_529,
    "nl-sv-no-da-is-af": 42_774_575,
    "pl-cs-sk": 39_697_123,
    "ro-sq": 41_175_750,
    "ta-te-kn-ml": 43_324_246,
    "tg": 41_182_427,
    "th-lo": 41_183_271,
    "tk": 41_178_490,
    "tr-az": 37_020_527,
    "tt-ba": 42_248_672,
    "uz": 39_151_265,
    "vi": 41_179_177,
    "yue": 44_359_429,
    "zh": 49_852_403,
}
CODE_OF = {}               # the model's code -> ours
for _c, (_he, _en, _f, _m) in LANGS.items():
    for _part in _m.split(","):
        CODE_OF[_part] = _c

DEFAULTS = {"mode": "auto", "fixed": "he", "multi": ["he", "en"], "verbs_on": True, "terms": [], "threads": 0,
            "ha_lang": "he"}


def validate(raw: dict, base: dict) -> dict:
    """Merge raw values into base; a value that is not valid is ignored (the base value stays)."""
    s = dict(base)
    if raw.get("mode") in ("auto", "fixed", "multi"):
        s["mode"] = raw["mode"]
    if raw.get("fixed") in LANGS:
        s["fixed"] = raw["fixed"]
    if isinstance(raw.get("multi"), list):
        multi = list(dict.fromkeys(c for c in raw["multi"] if c in LANGS))[:8]
        if multi:
            s["multi"] = multi
    if isinstance(raw.get("verbs_on"), bool):
        s["verbs_on"] = raw["verbs_on"]
    if isinstance(raw.get("terms"), list):
        terms = (re.sub(r"\s+", " ", str(t)).strip() for t in raw["terms"])
        s["terms"] = list(dict.fromkeys(t for t in terms if 0 < len(t) <= MAX_TERM_LEN))[:MAX_TERMS]
    try:
        if "threads" in raw:
            s["threads"] = max(0, min(16, int(raw["threads"])))
    except (TypeError, ValueError):
        pass
    if raw.get("ha_lang") in LANGS:
        s["ha_lang"] = raw["ha_lang"]
    return s


def our_code(language) -> str:
    """Home Assistant's language ("he", "he-IL", "zh-cn") -> ours, or "" if no model speaks it."""
    if not language:
        return ""
    lang = str(language).strip().replace("_", "-")
    if lang in LANGS:
        return lang
    return lang.split("-")[0].lower() if lang.split("-")[0].lower() in LANGS else ""


def to_float32(pcm16: bytes) -> bytes:
    """16-bit little-endian samples -> 32-bit floats in [-1, 1], as tinyasr-cli takes them."""
    a = array.array("h")
    a.frombytes(pcm16[: len(pcm16) // 2 * 2])
    if sys.byteorder == "big":
        a.byteswap()
    f = array.array("f", (x / 32768.0 for x in a))
    if sys.byteorder == "big":
        f.byteswap()
    return f.tobytes()


def words_to_text(words: list) -> str:
    out = ""
    for w in words:
        out += ("" if w.get("join") or not out else " ") + w.get("text", "")
    return out.strip()


def rss_mb(pid) -> int:
    """Resident memory of a process, from /proc (Linux); 0 elsewhere."""
    try:
        with open(f"/proc/{pid}/status", encoding="ascii") as f:
            for line in f:
                if line.startswith("VmRSS:"):
                    return int(line.split()[1]) // 1024
    except OSError:
        pass
    return 0


def cpu_name() -> str:
    try:
        with open("/proc/cpuinfo", encoding="utf-8", errors="replace") as f:
            for line in f:
                if line.lower().startswith(("model name", "hardware")):
                    return line.split(":", 1)[1].strip()
    except OSError:
        pass
    return ""


# =============================================================================
#  tinyasr-cli
# =============================================================================
class Cli:
    """One tinyasr-cli serve process. Its replies come in order, and the caller holds Engine.lock (or, for the
    audio of the live session, Engine.io), so a request simply waits for its reply. The words of the live session arrive on their own (ev "live") and are collected."""

    def __init__(self, exe: str):
        self.exe = exe
        self.proc = None
        self.replies: asyncio.Queue = asyncio.Queue()
        self.words: list = []
        self.hello: dict = {}

    @property
    def alive(self) -> bool:
        return self.proc is not None and self.proc.returncode is None

    async def start(self):
        self.proc = await asyncio.create_subprocess_exec(
            self.exe, "serve", stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE, limit=1 << 24)
        asyncio.create_task(self._read())
        asyncio.create_task(self._log())
        self.hello = await self.call({"op": "hello"}, "hello", timeout=30)
        LOG.info("tinyasr-cli %s (tinyasr %s) started", self.hello.get("version"), self.hello.get("tinyasr"))

    async def _read(self):
        proc = self.proc
        while True:
            line = await proc.stdout.readline()
            if not line:
                break
            try:
                m = json.loads(line)
            except ValueError:
                LOG.warning("tinyasr-cli: %s", line[:200])
                continue
            if m.get("ev") == "live":
                self.apply(m.get("events", []))
            else:
                await self.replies.put(m)
        await proc.wait()
        LOG.error("tinyasr-cli exited (code %s)", proc.returncode)
        await self.replies.put({"ev": "error", "message": f"tinyasr-cli exited (code {proc.returncode})"})

    async def _log(self):
        while True:
            line = await self.proc.stderr.readline()
            if not line:
                break
            LOG.debug("tinyasr-cli: %s", line.decode(errors="replace").rstrip())

    def apply(self, events: list):
        for e in events:
            if e.get("type") == "commit":
                self.words += e.get("words", [])
            elif e.get("type") == "replace":
                self.words = list(e.get("words", []))

    async def send(self, req: dict, audio: bytes = None):
        if not self.alive:
            raise RuntimeError("tinyasr-cli is not running")
        if audio is not None:
            req = dict(req, samples=len(audio) // 4)
        self.proc.stdin.write((json.dumps(req, ensure_ascii=False) + "\n").encode())
        if audio:
            self.proc.stdin.write(audio)
        await self.proc.stdin.drain()

    async def call(self, req: dict, ev: str, audio: bytes = None, timeout: float = 120) -> dict:
        await self.send(req, audio)
        while True:
            try:
                m = await asyncio.wait_for(self.replies.get(), timeout)
            except asyncio.TimeoutError:
                self.kill()
                raise RuntimeError(f"tinyasr-cli did not answer {req.get('op')} in {timeout:.0f} s") from None
            if m.get("ev") == "error":
                raise RuntimeError(m.get("message") or "tinyasr-cli error")
            if m.get("ev") == ev:
                return m

    def kill(self):
        if self.alive:
            self.proc.kill()


# =============================================================================
#  Engine
# =============================================================================
class Engine:
    def __init__(self, exe: str, data: str):
        self.exe = exe
        self.models_dir = os.path.join(data, "models")
        self.settings_path = os.path.join(data, "settings.json")
        os.makedirs(self.models_dir, exist_ok=True)
        self.settings = validate(self._read_settings(), DEFAULTS)
        self.lock = asyncio.Lock()          # one recognition (or model change) at a time
        # A request that is still speaking holds self.lock for its whole live session. If it never ends (a
        # stream Home Assistant opened and left open), it must not hold up the next one: it is the owner, and
        # a newer request takes the lock from it (preempt). self.io keeps the owner's audio and the hand-over
        # from interleaving on the pipe to tinyasr-cli.
        self.io = asyncio.Lock()
        self.owner = None                   # the WyomingHandler whose live session holds self.lock
        self.dl_lock = asyncio.Lock()       # one download at a time
        self.cli: Cli = None
        self.loaded = {}                    # model file -> threads it was loaded with
        self.lid = False
        self.downloading = None             # {"file", "done", "total"}
        self.download_error = ""
        self.error = ""
        self.preparing = False
        self.recent = deque(maxlen=RECENT)
        self.requests = 0
        self.started = time.time()
        self.cpu = cpu_name()
        self.loop: asyncio.AbstractEventLoop = None

    # ---- settings ----
    def _read_settings(self) -> dict:
        try:
            with open(self.settings_path, encoding="utf-8") as f:
                return json.load(f)
        except FileNotFoundError:
            return {}
        except (OSError, ValueError) as e:
            LOG.warning("Cannot read %s (%s) - using the defaults", self.settings_path, e)
            return {}

    def _write_settings(self):
        tmp = self.settings_path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(self.settings, f, ensure_ascii=False, indent=2)
        os.replace(tmp, self.settings_path)

    def threads(self) -> int:
        return self.settings["threads"] or min(4, os.cpu_count() or 4)

    def languages(self, s=None) -> list:
        """The languages the settings speak (auto: the assistant's last language)."""
        s = s or self.settings
        return {"auto": [s["ha_lang"]], "fixed": [s["fixed"]], "multi": s["multi"]}[s["mode"]]

    def needed(self, s=None) -> set:
        return {LANGS[c][2] for c in self.languages(s)}

    # ---- files ----
    def path(self, file: str) -> str:
        return os.path.join(self.models_dir, file if file == LID_FILE else file + ".tzf")

    def installed(self, file: str) -> bool:
        return os.path.isfile(self.path(file))

    async def ensure_file(self, file: str):
        if self.installed(file):
            return
        async with self.dl_lock:
            if self.installed(file):
                return
            self.download_error = ""
            try:
                await asyncio.to_thread(self._download, file)
            except Exception as e:  # noqa: BLE001 - shown on the page
                self.download_error = f"{file}: {e}"
                raise RuntimeError(f"ההורדה של {file} נכשלה: {e}") from e
            finally:
                self.downloading = None

    def _download(self, file: str):
        name = file if file == LID_FILE else file + ".tzf"
        total = LID_BYTES if file == LID_FILE else SIZES.get(file, 0)
        self.downloading = {"file": file, "done": 0, "total": total}
        LOG.info("Downloading %s (%.0f MB)", name, total / 1e6)
        t0 = time.time()
        part = self.path(file) + ".part"
        req = urllib.request.Request(REPO + name, headers={"User-Agent": f"hebrew-stt/{VERSION}"})
        with urllib.request.urlopen(req, timeout=60) as r, open(part, "wb") as out:
            expected = int(r.headers.get("Content-Length") or 0)
            if expected:
                self.downloading["total"] = expected
            while True:
                block = r.read(1 << 20)
                if not block:
                    break
                out.write(block)
                self.downloading["done"] += len(block)
        if expected and self.downloading["done"] != expected:
            os.remove(part)
            raise RuntimeError(f"got {self.downloading['done']} of {expected} bytes")
        os.replace(part, self.path(file))
        LOG.info("Downloaded %s in %.0f s", name, time.time() - t0)

    def delete(self, file: str):
        if file not in SIZES:
            raise ValueError("קובץ לא מוכר")
        if file in self.needed():
            raise ValueError("זה המודל של שפה שבחרתם. קודם משנים את השפה")
        if self.installed(file):
            os.remove(self.path(file))
            LOG.info("Model %s deleted", file)

    # ---- the recognizer (callers hold self.lock) ----
    async def _cli(self) -> Cli:
        if self.cli is None or not self.cli.alive:
            if self.cli is not None:
                LOG.warning("Starting tinyasr-cli again")
            self.loaded, self.lid = {}, False
            self.cli = Cli(self.exe)
            await self.cli.start()
        return self.cli

    async def _load(self, file: str):
        cli = await self._cli()
        if self.loaded.get(file) == self.threads():
            return
        await self.ensure_file(file)
        if file in self.loaded:
            await cli.call({"op": "unload", "name": file}, "unloaded")
            self.loaded.pop(file)
        t0 = time.perf_counter()
        await cli.call({"op": "load", "name": file, "path": self.path(file), "threads": self.threads(),
                        "para": False}, "loaded")
        self.loaded[file] = self.threads()
        LOG.info("Model %s loaded in %.1f s (%d threads)", file, time.perf_counter() - t0, self.threads())

    async def _load_lid(self):
        cli = await self._cli()
        if self.lid:
            return
        await self.ensure_file(LID_FILE)
        await cli.call({"op": "load_lid", "path": self.path(LID_FILE), "threads": self.threads()}, "lid_loaded")
        self.lid = True
        LOG.info("Language detector loaded")

    async def _unload_unneeded(self):
        if self.cli is None or not self.cli.alive:
            return
        for file in [f for f in self.loaded if f not in self.needed()]:
            await self.cli.call({"op": "unload", "name": file}, "unloaded")
            self.loaded.pop(file)
            LOG.info("Model %s unloaded", file)
        if self.lid and self.settings["mode"] != "multi":
            await self.cli.call({"op": "unload_lid"}, "lid_unloaded")
            self.lid = False

    async def acquire(self, who=None):
        """Takes self.lock. A live session that holds it gives way: its handler keeps its audio and is recognized
        from it, if it ends at all. Any other holder (a request being recognized, a model change) is short and
        is waited for."""
        while True:
            if self.owner is not None and self.owner is not who:
                await self.preempt()
            if not self.lock.locked():
                await self.lock.acquire()   # nobody queues on the lock itself, so this does not wait
                return
            await asyncio.sleep(0.02)       # a short holder; or a live session that takes it meanwhile

    async def preempt(self):
        async with self.io:
            h = self.owner
            if h is None:
                return
            self.owner = None
            h.live = False
            await self.abort()
        self.lock.release()
        LOG.info("An open request gave way to a newer one (it is recognized from its audio if it ends)")

    @contextlib.asynccontextmanager
    async def using(self):
        await self.acquire()
        try:
            yield
        finally:
            self.lock.release()

    async def prepare(self):
        """Downloads and loads what the settings need, and frees what they no longer do."""
        self.preparing = True
        try:
            async with self.using():
                await self._cli()
                for file in sorted(self.needed()):
                    await self._load(file)
                if self.settings["mode"] == "multi" and len(self.settings["multi"]) > 1:
                    await self._load_lid()
                await self._unload_unneeded()
            self.error = ""
        except Exception as e:  # noqa: BLE001 - shown on the page
            self.error = str(e)
            LOG.error("Preparing the models failed: %s", e)
        finally:
            self.preparing = False

    def terms_for(self, lang: str, verbs_on: bool, terms: list) -> list:
        return list(dict.fromkeys((VERBS if verbs_on and lang == "he" else []) + list(terms)))[:MAX_TERMS]

    async def begin(self, lang: str, verbs_on: bool, terms: list):
        """Starts a live session in lang. Audio follows with push()."""
        file, code = LANGS[lang][2], LANGS[lang][3]
        await self._load(file)
        req = {"op": "start", "model": file, "lang": code, "beam": BEAM}
        t = self.terms_for(lang, verbs_on, terms)
        if t:
            req.update(terms=t, terms_score=TERMS_SCORE)
        self.cli.words = []
        await self.cli.call(req, "started")

    async def push(self, f32: bytes):
        for i in range(0, len(f32), CHUNK * 4):
            await self.cli.send({"op": "push"}, f32[i:i + CHUNK * 4])

    async def finish(self) -> str:
        m = await self.cli.call({"op": "finish"}, "finished")
        self.cli.apply(m.get("events", []))
        return words_to_text(self.cli.words)

    async def abort(self):
        try:
            if self.cli and self.cli.alive:
                await self.cli.call({"op": "abort"}, "aborted", timeout=10)
        except Exception:  # noqa: BLE001
            pass

    async def detect(self, f32: bytes, langs: list) -> tuple:
        """Which of langs is spoken: (our code, probability)."""
        await self._load_lid()
        codes = ",".join(LANGS[c][3] for c in langs)
        m = await self.cli.call({"op": "detect", "id": 1, "lang": codes}, "detected", audio=f32[:30 * RATE * 4])
        for guess in m.get("langs", []):
            c = CODE_OF.get(guess.get("lang"))
            if c in langs:
                return c, float(guess.get("p", 0))
        return langs[0], 0.0

    async def recognize(self, f32: bytes, mode: str, lang: str, langs: list, verbs_on: bool, terms: list) -> dict:
        """Audio that is all here (a request that waited, several languages, the page's test). Caller holds lock."""
        t0 = time.perf_counter()
        detected = None
        if mode == "multi" and len(langs) > 1:
            lang, p = await self.detect(f32, langs)
            detected = {"lang": lang, "p": round(p, 3)}
        elif mode == "multi":
            lang = langs[0]
        await self.begin(lang, verbs_on, terms)
        await self.push(f32)
        text = await self.finish()
        return {"text": text, "lang": lang, "dur": round(len(f32) / 4 / RATE, 2),
                "ms": round((time.perf_counter() - t0) * 1000), "detected": detected}

    def plan(self, ha_language) -> tuple:
        """For a request from Home Assistant: (the language to start in, the languages to detect among or None)."""
        s = self.settings
        if s["mode"] == "fixed":
            return s["fixed"], None
        if s["mode"] == "multi":
            return s["multi"][0], (list(s["multi"]) if len(s["multi"]) > 1 else None)
        lang = our_code(ha_language) or s["ha_lang"]
        if ha_language and not our_code(ha_language):
            LOG.warning("No model speaks %r - using %s", ha_language, LANGS[lang][1])
        if lang != s["ha_lang"]:
            LOG.info("The assistant's language is now %s", LANGS[lang][1])
            self.settings = dict(s, ha_lang=lang)
            self._write_settings()
        return lang, None

    def remember(self, text: str, lang: str, dur: float, ms: int):
        self.requests += 1
        self.recent.appendleft({"at": round(time.time()), "text": text, "lang": lang, "dur": round(dur, 2), "ms": ms})

    # ---- the page ----
    def save(self, raw: dict) -> dict:
        new = validate(raw, self.settings)
        new["ha_lang"] = self.settings["ha_lang"]
        threads_changed = new["threads"] != self.settings["threads"]
        self.settings = new
        self._write_settings()
        LOG.info("Settings saved: %s", {k: v for k, v in new.items() if k != "terms"} | {"terms": len(new["terms"])})
        if threads_changed and self.lid:
            self.lid = False    # loaded again with the new threads
        asyncio.run_coroutine_threadsafe(self.prepare(), self.loop)
        return self.state()

    def state(self) -> dict:
        s = self.settings
        need = self.needed()
        files = sorted(set(need) | {f for f in SIZES if self.installed(f)})
        pid = self.cli.proc.pid if self.cli and self.cli.alive else None
        ram = (rss_mb(os.getpid()) + rss_mb(pid)) if pid else rss_mb(os.getpid())
        return {
            "version": VERSION, "cli": self.cli.hello.get("version") if self.cli else None,
            "tinyasr": self.cli.hello.get("tinyasr") if self.cli else None,
            "ready": bool(self.cli and self.cli.alive and need <= set(self.loaded) and not self.preparing),
            "preparing": self.preparing, "error": self.error, "download_error": self.download_error,
            "mode": s["mode"], "fixed": s["fixed"], "multi": s["multi"], "ha_lang": s["ha_lang"],
            "active": self.languages(), "threads": s["threads"], "threads_auto": min(4, os.cpu_count() or 4),
            "cpu": self.cpu, "ram_mb": ram, "verbs_on": s["verbs_on"], "verbs": VERBS, "terms": s["terms"],
            "models": {f: {"installed": self.installed(f), "in_use": f in need, "loaded": f in self.loaded}
                       for f in files},
            "lid": {"installed": self.installed(LID_FILE), "loaded": self.lid},
            "downloading": self.downloading, "recent": list(self.recent), "requests": self.requests,
            "uptime": int(time.time() - self.started),
            "langs": {c: list(v[:3]) for c, v in LANGS.items()}, "sizes": SIZES,
            "max_terms": MAX_TERMS, "max_term_len": MAX_TERM_LEN,
        }


# =============================================================================
#  Wyoming
# =============================================================================
def make_info() -> Info:
    attr = Attribution(name="tinyasr (dkaraush)", url="https://github.com/dkaraush/tinyasr")
    model = AsrModel(name="tinyasr", description="tinyasr", attribution=attr, installed=True, version=VERSION,
                     languages=list(LANGS))
    return Info(asr=[AsrProgram(name="hebrew-stt", description="tinyasr - Hebrew and 72 more languages, on the CPU",
                                attribution=attr, installed=True, version=VERSION, models=[model])])


class WyomingHandler(AsyncEventHandler):
    """Audio is decoded while it comes, in a live session that holds Engine.lock. The audio is also kept, so a
    request can be decoded when it ends instead: when the recognizer was busy as it started, when the language must
    be detected first, or when a newer request took the recognizer from it (Engine.preempt)."""

    def __init__(self, engine: Engine, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.engine = engine
        self.converter = AudioChunkConverter(rate=RATE, width=2, channels=1)
        self.language = None
        self.lang = None
        self.detect = None          # several languages: the ones to detect among when the speech ends
        self.live = False           # a live session of ours is open (we are Engine.owner)
        self.buf = bytearray()
        self.samples = 0
        self.t_stop = 0.0

    async def _release(self):
        e = self.engine
        async with e.io:
            mine = self.live and e.owner is self
            if mine:
                e.owner = None
        self.live = False
        if mine:
            await e.abort()
            e.lock.release()

    async def disconnect(self):
        await self._release()       # the client went away in the middle

    async def handle_event(self, event: Event) -> bool:
        e = self.engine
        try:
            if Describe.is_type(event.type):
                await self.write_event(make_info().event())
            elif Transcribe.is_type(event.type):
                t = Transcribe.from_event(event)
                self.language = t.language
                if t.transcript_names or t.transcript_terms:
                    LOG.debug("Not used: %d names, %d terms from Home Assistant",
                              len(t.transcript_names or []), len(t.transcript_terms or []))
            elif AudioStart.is_type(event.type):
                await self._release()
                self.buf, self.samples = bytearray(), 0
                # Several languages: decoded as it comes in the first, which is what is kept when the detector
                # agrees; otherwise decoded again in the detected language, from the audio kept here.
                self.lang, self.detect = e.plan(self.language)
                if e.owner is not None:
                    await e.preempt()       # the newest request speaks now; the older one keeps its audio
                if not e.lock.locked():
                    await e.lock.acquire()
                    try:
                        s = e.settings
                        await e.begin(self.lang, s["verbs_on"], s["terms"])
                    except Exception:
                        e.lock.release()
                        raise
                    self.live = True
                    e.owner = self
            elif AudioChunk.is_type(event.type):
                chunk = self.converter.convert(AudioChunk.from_event(event))
                f32 = to_float32(chunk.audio)
                self.samples += len(f32) // 4
                if self.live:
                    async with e.io:
                        if self.live and e.owner is self:
                            await e.push(f32)
                if len(self.buf) < MAX_AUDIO * 4:
                    self.buf += f32
            elif AudioStop.is_type(event.type):
                t0 = time.perf_counter()
                s = e.settings
                lang = self.lang
                async with e.io:
                    live = self.live and e.owner is self
                    if live:
                        e.owner = None      # finishing: no longer handed over
                self.live = False
                if live:
                    try:
                        if self.detect:
                            lang, p = await e.detect(bytes(self.buf), self.detect)
                            LOG.info("Detected %s (p=%.2f)", LANGS[lang][1], p)
                        if lang == self.lang:
                            text = await e.finish()
                        else:
                            await e.abort()
                            text = (await e.recognize(bytes(self.buf), "fixed", lang, [], s["verbs_on"],
                                                      s["terms"]))["text"]
                    finally:
                        e.lock.release()
                else:
                    await e.acquire(self)
                    try:
                        r = await e.recognize(bytes(self.buf), "multi" if self.detect else "fixed", self.lang,
                                              self.detect or [], s["verbs_on"], s["terms"])
                    finally:
                        e.lock.release()
                    text, lang = r["text"], r["lang"]
                    if r["detected"]:
                        LOG.info("Detected %s (p=%.2f)", LANGS[lang][1], r["detected"]["p"])
                ms = round((time.perf_counter() - t0) * 1000)
                dur = self.samples / RATE
                e.remember(text, lang, dur, ms)
                LOG.info("%s, %.1f s of speech: %d ms after it ended, %d characters", LANGS[lang][1], dur, ms,
                         len(text))
                LOG.debug("Text: %s", text)
                await self.write_event(Transcript(text=text, language=lang).event())
                self.buf = bytearray()
        except ConnectionError:
            return False
        except Exception as ex:  # noqa: BLE001
            LOG.exception("Recognition failed")
            await self._release()
            try:
                await self.write_event(Error(text=str(ex), code=type(ex).__name__).event())
            except (ConnectionError, RuntimeError):
                return False
        return True


# =============================================================================
#  Web page
# =============================================================================
def make_web_handler(engine: Engine, html_path: str, allow=()):
    def run(coro, timeout=300):
        return asyncio.run_coroutine_threadsafe(coro, engine.loop).result(timeout)

    class Web(BaseHTTPRequestHandler):
        server_version = f"hebrew-stt/{VERSION}"

        def log_message(self, fmt, *args):  # quiet: only errors go to the log
            pass

        def _allowed(self) -> bool:
            """Only the listed addresses may open the page (the add-on: only Home Assistant's ingress)."""
            if not allow or self.client_address[0] in allow:
                return True
            self._send(403, b"forbidden", "text/plain")
            return False

        def _send(self, code: int, body: bytes, ctype: str):
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)

        def _json(self, obj, code=200):
            self._send(code, json.dumps(obj, ensure_ascii=False).encode(), "application/json; charset=utf-8")

        def do_GET(self):
            if not self._allowed():
                return
            path = self.path.split("?", 1)[0]
            if path in ("/", "/index.html"):
                try:
                    with open(html_path, "rb") as f:
                        self._send(200, f.read(), "text/html; charset=utf-8")
                except OSError:
                    self._send(500, b"index.html missing", "text/plain")
            elif path == "/api/state":
                self._json(engine.state())
            elif path == "/health":
                ok = engine.cli is not None and engine.cli.alive and not engine.error
                self._send(200 if ok else 503, b"ok" if ok else b"not ready", "text/plain")
            else:
                self._send(404, b"not found", "text/plain")

        def do_POST(self):
            if not self._allowed():
                return
            # JSON or raw audio with a header of our own: a page on another site can send neither without asking this
            # server first (CORS preflight), and this server never agrees.
            ctype = self.headers.get("Content-Type", "").split(";")[0].strip().lower()
            path = self.path.split("?", 1)[0]
            try:
                n = int(self.headers.get("Content-Length") or 0)
                if path == "/api/try":
                    if ctype != "application/octet-stream" or "X-Stt-Try" not in self.headers:
                        return self._json({"error": "bad request"}, 415)
                    if n > 70 * RATE * 2:
                        return self._json({"error": "ההקלטה ארוכה מדקה"}, 400)
                    self._json(self._try(json.loads(unquote(self.headers["X-Stt-Try"])), self.rfile.read(n)))
                    return
                if ctype != "application/json":
                    return self._json({"error": "Content-Type must be application/json"}, 415)
                if n > 100_000:
                    return self._json({"error": "request too large"}, 400)
                body = json.loads(self.rfile.read(n) or b"{}")
                if path == "/api/settings":
                    self._json(engine.save(body))
                elif path == "/api/delete":
                    engine.delete(str(body.get("file", "")))
                    self._json(engine.state())
                else:
                    self._send(404, b"not found", "text/plain")
            except ValueError as e:
                self._json({"error": str(e)}, 400)
            except Exception as e:  # noqa: BLE001
                LOG.exception("Web request failed")
                self._json({"error": str(e)}, 500)

        def _try(self, raw: dict, pcm16: bytes) -> dict:
            """The page's test, with the settings on the page (saved or not). Nothing is remembered."""
            s = validate(raw, engine.settings)
            lang = raw.get("lang") if raw.get("lang") in LANGS else engine.settings["ha_lang"]
            f32 = to_float32(pcm16)
            if not f32:
                raise ValueError("אין שמע")

            async def go():
                async with engine.using():
                    return await engine.recognize(f32, s["mode"], lang, s["multi"], s["verbs_on"], s["terms"])
            r = run(go())
            LOG.info("Test on the page: %s, %.1f s: %d ms", LANGS[r["lang"]][1], r["dur"], r["ms"])
            return r

    return Web


# =============================================================================
#  Main
# =============================================================================
async def main_async(a):
    engine = Engine(a.cli, a.data)
    engine.loop = asyncio.get_running_loop()
    web = ThreadingHTTPServer(("0.0.0.0", a.web_port),
                              make_web_handler(engine, a.html, tuple(x for x in a.allow.split(",") if x)))
    web.daemon_threads = True
    threading.Thread(target=web.serve_forever, daemon=True).start()
    LOG.info("Settings page on port %d", a.web_port)
    asyncio.create_task(engine.prepare())
    server = AsyncServer.from_uri(a.uri)
    LOG.info("Wyoming on %s", a.uri)
    await server.run(lambda r, w: WyomingHandler(engine, r, w))


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    env = os.environ.get
    p.add_argument("--uri", default=env("STT_URI", "tcp://0.0.0.0:10300"))
    p.add_argument("--web-port", type=int, default=int(env("STT_WEB_PORT", "10301")))
    p.add_argument("--allow", default=env("STT_WEB_ALLOW", ""), help="addresses that may open the page (empty: all)")
    p.add_argument("--data", default=env("STT_DATA", "/data"))
    p.add_argument("--cli", default=env("STT_CLI", "/opt/stt/tinyasr-cli"))
    p.add_argument("--html", default=env("STT_HTML", os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                                                  "index.html")))
    p.add_argument("--debug", action="store_true", default=bool(env("STT_DEBUG")))
    a = p.parse_args()
    logging.basicConfig(level=logging.DEBUG if a.debug else logging.INFO,
                        format="%(asctime)s %(levelname)s %(name)s: %(message)s", datefmt="%H:%M:%S")
    logging.getLogger("asyncio").setLevel(logging.WARNING)
    asyncio.run(main_async(a))


if __name__ == "__main__":
    main()
