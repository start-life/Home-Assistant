#!/usr/bin/env python3
"""Hebrew text-to-speech for Home Assistant.

BlueTTS v3 (MIT, github.com/maxmelichov/BlueTTS) served over the Wyoming protocol, plus a small web page
for the settings and for trying sentences. Two more Hebrew engines can be downloaded from the page (or the
add-on's options): Piper + Phonikud and Kokoro. An engine can be on (its voices reach Home Assistant) or off
(its files stay, so turning it on again needs no download); only an engine that is off can be deleted. Installed by hebrew-tts-lxc.sh (Proxmox container) or by the
Home Assistant add-on in hebrew-tts-addon/ (github.com/start-life/Home-Assistant).

  Wyoming (Home Assistant):  tcp://0.0.0.0:10200   - one voice per BlueTTS voice + "default"
  Settings page:             http://0.0.0.0:10201  - voice, speed, steps, precision, pause, volume,
                                                    optional password for changes (web.json next to settings.json)

Per-request overrides from Home Assistant go in the voice's "speaker" field, e.g. "speed=1.3,steps=8".

Engines from the command line (the installer and the add-on use this):
  server.py --fetch blue,phonikud,kokoro [--installed-only | --missing-only]    download or update
  server.py --remove kokoro                                       delete
  server.py --managed --engines blue,kokoro                       the add-on: its options say what is on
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
import shutil
import subprocess
import sys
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

VERSION = "1.2.0"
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
#  Engines: BlueTTS (the default) and two optional ones, downloaded on demand
# =============================================================================
ENGINES = {
    "blue": {"name": "BlueTTS", "license": "MIT", "download": "1.8GB", "ram": "2.0GB",
             "about": "15 קולות. הכי טבעי: קורא שעות ומספרים כמו שמדברים, ומילים באנגלית באמצע משפט",
             "url": "https://github.com/maxmelichov/BlueTTS"},
    "phonikud": {"name": "Piper + Phonikud", "license": "לשימוש לא מסחרי", "download": "0.5GB", "ram": "0.8GB",
                 "about": "3 קולות גבריים. מהיר פי 4 וחסכוני, אבל נשמע רובוטי יותר ואומר \"שבע ו-30 דקות\"",
                 "url": "https://github.com/thewh1teagle/phonikud"},
    "kokoro": {"name": "Kokoro", "license": "לשימוש לא מסחרי", "download": "0.6GB", "ram": "0.9GB",
               "about": "קול גברי אחד. חסכוני בזיכרון, במהירות של BlueTTS",
               "url": "https://huggingface.co/thewh1teagle/kokoro-hebrew-nc"},
}
# The Hebrew vowel model (Phonikud) is shared by Piper + Phonikud and Kokoro
G2P = ("Phonikud/phonikud-onnx", ["phonikud-1.0.int8.onnx"], "phonikud")
# Its tokenizer: phonikud-onnx would fetch it from the Hub on every load, which fails offline
G2P_TOKENIZER = ("dicta-il/dictabert-large-char-menaked", ["tokenizer.json"])
BLUE_PATTERNS = ["onnx/*", "voices/*", "frontend/renikud/*", "frontend/polyg2p_data/*", "frontend/FRONTEND.md"]
PIPER_VOICES = {"phonikud-michael": ("michael.onnx", "מיכאל"), "phonikud-shaul": ("shaul.onnx", "שאול"),
                "phonikud-base": ("model.onnx", "בסיסי")}
KOKORO_NAMES = {"shaul": "שאול"}


def engine_files(eid: str, blue_dir: str) -> list:
    """(HuggingFace repo, files or patterns, local folder) for one engine."""
    data = os.path.dirname(os.path.abspath(blue_dir))
    if eid == "blue":
        return [("notmax123/BlueV3-onnx", BLUE_PATTERNS, blue_dir)]
    g2p = [(G2P[0], G2P[1], os.path.join(data, G2P[2])), (*G2P_TOKENIZER, os.path.join(data, G2P[2]))]
    if eid == "phonikud":
        return [*g2p, ("Phonikud/phonikud-tts-checkpoints",
                      [f for f, _ in PIPER_VOICES.values()] + ["model.config.json"], os.path.join(data, "piper-phonikud"))]
    if eid == "kokoro":
        return [*g2p, ("thewh1teagle/kokoro-hebrew-nc", ["kokoro.onnx", "voices-hebrew.bin", "config.json"],
                      os.path.join(data, "kokoro"))]
    raise ValueError(f"unknown engine {eid}")


def download_marker(eid: str, blue_dir: str) -> str:
    return os.path.join(os.path.dirname(os.path.abspath(blue_dir)), f".downloading-{eid}")


def fetch_engine(eid: str, blue_dir: str):
    """Downloads (or updates) one engine. Unchanged files are not downloaded again."""
    from huggingface_hub import snapshot_download
    marker = download_marker(eid, blue_dir)
    open(marker, "w").close()
    for repo, patterns, folder in engine_files(eid, blue_dir):
        os.makedirs(folder, exist_ok=True)
        snapshot_download(repo, allow_patterns=patterns, local_dir=folder)
        shutil.rmtree(os.path.join(folder, ".cache", "huggingface", "download"), ignore_errors=True)
    if not make_backend(eid, None, blue_dir).installed():
        raise RuntimeError(f"{ENGINES[eid]['name']}: files are missing after the download")
    os.remove(marker)


def remove_engine(eid: str, blue_dir: str):
    """Deletes one engine's files. The shared vowel model goes only with the last engine that uses it."""
    others = [e for e in ("phonikud", "kokoro") if e != eid and make_backend(e, None, blue_dir).installed()]
    for _, _, folder in engine_files(eid, blue_dir):
        if os.path.basename(folder) == G2P[2] and others:
            continue
        shutil.rmtree(folder, ignore_errors=True)
    try:
        os.remove(download_marker(eid, blue_dir))
    except FileNotFoundError:
        pass


def ort_session(path: str):
    """An ONNX Runtime session with an explicit thread count (ORT_NUM_THREADS, else the container's cores,
    at most 8), like BlueTTS. Without it ONNX Runtime pins threads to cores a container may not have."""
    import onnxruntime as ort
    from blue_onnx.cpu import default_num_threads
    o = ort.SessionOptions()
    o.intra_op_num_threads = default_num_threads()
    o.inter_op_num_threads = 1
    return ort.InferenceSession(path, sess_options=o, providers=["CPUExecutionProvider"])


def g2p_files(data: str) -> list:
    return [os.path.join(data, G2P[2], G2P[1][0]), os.path.join(data, G2P[2], G2P_TOKENIZER[1][0])]


def _have(*paths) -> bool:
    return all(os.path.isfile(p) and os.path.getsize(p) > 0 for p in paths)


class Backend:
    """One engine: its files, voices and model."""
    id = ""

    def __init__(self, engine, blue_dir: str):
        self.engine = engine
        self.data = os.path.dirname(os.path.abspath(blue_dir))
        self.model = None

    def installed(self) -> bool:
        raise NotImplementedError

    def voices(self) -> dict:          # voice id -> (Hebrew name, gender)
        raise NotImplementedError

    def unload(self):
        self.model = None

    def summary(self) -> str:
        return ENGINES[self.id]["name"]

    def g2p(self):
        return self.engine.g2p(*g2p_files(self.data))


class BlueBackend(Backend):
    id = "blue"

    def __init__(self, engine, blue_dir: str):
        super().__init__(engine, blue_dir)
        self.dir = blue_dir
        self.precision = None
        self.styles = {}

    def _voice_files(self) -> list:
        try:
            return sorted(f[:-5] for f in os.listdir(os.path.join(self.dir, "voices")) if f.endswith(".json"))
        except OSError:
            return []

    def installed(self) -> bool:
        d = self.dir
        return _have(f"{d}/onnx/text_encoder.onnx", f"{d}/onnx/vocoder.onnx",
                     f"{d}/frontend/renikud/model.onnx") and bool(self._voice_files())

    def voices(self) -> dict:
        return {v: VOICE_NAMES.get(v, (v, "")) for v in self._voice_files()}

    def unload(self):
        self.model, self.styles, self.precision = None, {}, None

    def summary(self) -> str:
        return f"BlueTTS {self.precision}"

    def load(self):
        precision = self.engine.settings["precision"]
        if self.model is not None and self.precision == precision:
            return
        self.unload()
        gc.collect()
        d = self.dir
        self.model = BlueTTS(onnx_dir=f"{d}/onnx", style_json=f"{d}/voices/{self._voice_files()[0]}.json",
                             renikud_path=f"{d}/frontend/renikud/model.onnx", precision=precision)
        self.model.synthesize("שלום.", lang="he", total_step=4)       # warm-up
        self.precision = precision

    @property
    def rate(self) -> int:
        return self.model.sample_rate if self.model is not None else 44100

    def synth(self, text: str, voice: str, o: dict):
        if voice not in self.styles:
            self.styles[voice] = load_voice_style([os.path.join(self.dir, "voices", f"{voice}.json")])
        audio, _ = self.model.synthesize(text, lang="he", style=self.styles[voice], speed=o["speed"],
                                         total_step=o["steps"], normalize_text=True)
        return audio


class PiperBackend(Backend):
    id = "phonikud"

    def __init__(self, engine, blue_dir: str):
        super().__init__(engine, blue_dir)
        self.dir = os.path.join(self.data, "piper-phonikud")
        self._rate = None

    def installed(self) -> bool:
        return _have(*g2p_files(self.data), os.path.join(self.dir, "model.config.json")) and bool(self.voices())

    def voices(self) -> dict:
        return {vid: (name, "m") for vid, (f, name) in PIPER_VOICES.items() if _have(os.path.join(self.dir, f))}

    def load(self):
        if self.model is not None:
            return
        from piper_onnx import Piper
        self.g2p()
        cfg = os.path.join(self.dir, "model.config.json")
        self.model = {vid: Piper.from_session(ort_session(os.path.join(self.dir, PIPER_VOICES[vid][0])), cfg)
                      for vid in self.voices()}

    @property
    def rate(self) -> int:
        if self._rate is None:
            try:
                with open(os.path.join(self.dir, "model.config.json"), encoding="utf-8") as f:
                    self._rate = int(json.load(f)["audio"]["sample_rate"])
            except (OSError, ValueError, KeyError):
                return 22050
        return self._rate

    def synth(self, text: str, voice: str, o: dict):
        from phonikud import phonemize
        phonemes = phonemize(self.g2p().add_diacritics(text))
        # The values Phonikud's own example uses; the speed shortens the length
        audio, _ = self.model[voice].create(phonemes, is_phonemes=True, length_scale=1.2 / o["speed"],
                                            noise_scale=0.64, noise_w=1.0)
        return audio


class KokoroBackend(Backend):
    id = "kokoro"
    rate = 24000

    def __init__(self, engine, blue_dir: str):
        super().__init__(engine, blue_dir)
        self.dir = os.path.join(self.data, "kokoro")
        self._keys = None

    def installed(self) -> bool:
        return _have(*g2p_files(self.data),
                     *(os.path.join(self.dir, f) for f in ("kokoro.onnx", "voices-hebrew.bin", "config.json")))

    def _voice_keys(self) -> list:
        if self._keys is None:
            try:
                with np.load(os.path.join(self.dir, "voices-hebrew.bin")) as z:
                    self._keys = sorted(z.keys())
            except (OSError, ValueError):
                return []
        return self._keys

    def voices(self) -> dict:
        out = {}
        for k in self._voice_keys():
            short = k[3:] if k.startswith("he_") else k
            out[f"kokoro-{short}"] = (KOKORO_NAMES.get(short, short), "m")
        return out

    def unload(self):
        self.model, self._keys = None, None

    def load(self):
        if self.model is not None:
            return
        from kokoro_onnx import Kokoro
        self.g2p()
        self.model = Kokoro.from_session(ort_session(os.path.join(self.dir, "kokoro.onnx")),
                                         os.path.join(self.dir, "voices-hebrew.bin"),
                                         vocab_config=os.path.join(self.dir, "config.json"))

    def synth(self, text: str, voice: str, o: dict):
        from phonikud import phonemize
        short = voice[len("kokoro-"):]
        key = next((k for k in self._voice_keys() if k in (short, f"he_{short}")), short)
        phonemes = phonemize(self.g2p().add_diacritics(text))
        audio, _ = self.model.create(phonemes, voice=key, speed=o["speed"], is_phonemes=True)
        return audio


BACKENDS = {"blue": BlueBackend, "phonikud": PiperBackend, "kokoro": KokoroBackend}


def make_backend(eid: str, engine, blue_dir: str) -> Backend:
    return BACKENDS[eid](engine, blue_dir)


# =============================================================================
#  Engine (all the engines together, the settings and the password)
# =============================================================================
class Engine:
    def __init__(self, model_dir: str, settings_path: str, managed: bool = False, active=None):
        self.model_dir = model_dir
        self.settings_path = settings_path
        # The add-on: its options turn engines on and off and download them; the page can only delete
        # an engine that is off. Elsewhere the page does all of it and keeps the list in settings.json.
        self.managed = managed
        self.active_given = set(active) if active is not None else None
        self.active = set()
        self.lock = threading.RLock()
        self.loading = False
        self.error = ""
        self.backends = {eid: make_backend(eid, self, model_dir) for eid in ENGINES}
        self._g2p = None
        self.job = None                 # {"engine", "action", "error"} of a download running from the page
        self.job_errors = {}
        self.started = time.time()
        self.requests = 0
        self.conf_path = os.path.join(os.path.dirname(os.path.abspath(settings_path)), "web.json")
        self.settings = dict(DEFAULTS)
        self.refresh()
        if not self.voices:
            raise SystemExit(f"No engine is installed (looked in {os.path.dirname(os.path.abspath(model_dir))})")

    # ---- engines and voices ----
    def downloading(self, eid: str) -> bool:
        return os.path.exists(download_marker(eid, self.model_dir))

    def installed(self, eid: str) -> bool:
        return self.backends[eid].installed() and not self.downloading(eid)

    def refresh(self):
        """Re-reads which engines are installed and on, their voices, and the settings that depend on them.
        Only the voices of engines that are on reach Home Assistant; an engine that is off keeps its files."""
        raw = self._read_settings()
        installed = [e for e in ENGINES if self.installed(e)]
        if self.active_given is not None:
            wanted = self.active_given
        elif isinstance(raw.get("engines"), list):
            wanted = set(raw["engines"])
        else:
            wanted = set(installed)             # before 1.2 there was no list: everything installed is on
        active = {e for e in installed if e in wanted}
        if not active and installed:
            if wanted:
                LOG.warning("None of the engines that are on (%s) is installed - using %s",
                            ", ".join(sorted(wanted)), ", ".join(installed))
            active = set(installed)
        self.active = active
        vm = {}
        for eid in ENGINES:
            if eid in active:
                for vid, (name, g) in self.backends[eid].voices().items():
                    vm[vid] = (eid, name, g)
        self.voice_map = vm
        self.voices = list(vm)
        defaults = dict(DEFAULTS)
        if self.voices and defaults["voice"] not in self.voices:
            defaults["voice"] = self.voices[0]
        self.defaults = defaults
        self.settings = validate(raw, defaults, self.voices)

    def backend_of(self, voice: str) -> Backend:
        if voice not in self.voice_map:
            raise ValueError(f"הקול {voice} לא מותקן")
        return self.backends[self.voice_map[voice][0]]

    def g2p(self, path: str, tokenizer: str):
        if self._g2p is None:
            import phonikud_onnx.model
            from phonikud_onnx import Phonikud
            from tokenizers import Tokenizer

            class LocalTokenizer:       # the downloaded tokenizer.json instead of a request to the Hub
                @staticmethod
                def from_pretrained(name, *args, **kwargs):
                    if os.path.isfile(tokenizer):
                        return Tokenizer.from_file(tokenizer)
                    return Tokenizer.from_pretrained(name, *args, **kwargs)
            phonikud_onnx.model.Tokenizer = LocalTokenizer
            self._g2p = Phonikud.from_session(ort_session(path))
        return self._g2p

    def rate(self, voice: str) -> int:
        try:
            return self.backend_of(voice).rate
        except ValueError:
            return 44100

    @property
    def sample_rate(self) -> int:
        return self.rate(self.settings["voice"])

    @property
    def loaded(self) -> str:
        return " + ".join(b.summary() for b in self.backends.values() if b.model is not None)

    def engines_state(self) -> list:
        out = []
        for eid, info in ENGINES.items():
            b = self.backends[eid]
            job = self.job if self.job and self.job["engine"] == eid else None
            size = _folder_bytes(eid, self.model_dir) if job else 0
            installed = self.installed(eid)
            out.append(dict(info, id=eid, installed=installed, active=eid in self.active,
                            partial=self.downloading(eid) and not job, loaded=b.model is not None,
                            voices=len(b.voices()) if installed else 0,
                            job=job["action"] if job else "", bytes=size, error=self.job_errors.get(eid, "")))
        return out

    def _unload(self, eid: str):
        """Frees an engine's memory; the shared vowel model goes when no engine that is on needs it."""
        self.backends[eid].unload()
        if not any(self.backends[e].model is not None for e in ("phonikud", "kokoro")):
            self._g2p = None
        gc.collect()

    def _set_active(self, active: set):
        self._write_settings(self.settings, active)
        self.refresh()
        self._write_settings(self.settings)      # the voice changes if its engine went off

    def start_job(self, eid: str, action: str):
        """The engines card on the page: download, on, off, delete."""
        if eid not in ENGINES or action not in ("download", "enable", "disable", "delete"):
            raise ValueError("בקשה לא מוכרת")
        name = ENGINES[eid]["name"]
        if self.managed and action != "delete":
            raise ValueError("בתוסף, מפעילים ומכבים מנועים באפשרויות התוסף (הגדרות > תוספים > Hebrew TTS)")
        if self.job:
            raise ValueError("יש כבר הורדה שרצה. מחכים שתסתיים")
        self.job_errors.pop(eid, None)
        with self.lock:
            if action == "enable":
                if not self.installed(eid):
                    raise ValueError(f"{name} לא מותקן. קודם מורידים אותו")
                self._set_active(self.active | {eid})
                LOG.info("Engine %s on", eid)
            elif action == "disable":
                if self.active - {eid} == set():
                    raise ValueError("זה המנוע היחיד שפעיל. קודם מפעילים מנוע אחר")
                was_loaded = self.backends[eid].model is not None
                self._set_active(self.active - {eid})
                self._unload(eid)
                LOG.info("Engine %s off (its files stay)", eid)
                if was_loaded:
                    self._restart(f"{name} was in memory")
            elif action == "delete":
                if eid in self.active:
                    raise ValueError(f"מוחקים רק מנוע כבוי. קודם מכבים את {name}"
                                     + (" באפשרויות התוסף" if self.managed else ""))
                self._unload(eid)
                remove_engine(eid, self.model_dir)
                self.refresh()
                LOG.info("Engine %s deleted", eid)
            else:
                self.job = {"engine": eid, "action": "download"}
                threading.Thread(target=self._download, args=(eid,), daemon=True).start()

    def _download(self, eid: str):
        LOG.info("Downloading engine %s", eid)
        env = dict(os.environ, HF_HUB_OFFLINE="0", HF_HUB_DISABLE_PROGRESS_BARS="1")
        try:
            r = subprocess.run([sys.executable, os.path.abspath(__file__), "--models", self.model_dir, "--fetch", eid],
                               env=env, capture_output=True, text=True, timeout=3600)
            if r.returncode != 0:
                lines = [ln for ln in (r.stderr or r.stdout).splitlines() if ln.strip()]
                raise RuntimeError(lines[-1] if lines else f"exit {r.returncode}")
            with self.lock:
                self.backends[eid].unload()
                self._set_active(self.active | {eid})      # a new download is on right away
            LOG.info("Engine %s downloaded and on", eid)
        except Exception as e:  # noqa: BLE001 - shown on the page
            LOG.error("Download of %s failed: %s", eid, e)
            self.job_errors[eid] = str(e)[:300]
        finally:
            self.job = None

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

    def _write_settings(self, s: dict, active=None):
        data = dict(s)
        if self.active_given is None:            # the engines that are on (the add-on keeps them in its options)
            data["engines"] = sorted(self.active if active is None else active)
        tmp = self.settings_path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False, indent=2)
        os.replace(tmp, self.settings_path)

    def save_settings(self, raw: dict) -> dict:
        new = validate(raw, self.settings, self.voices)
        self._write_settings(new)
        old_precision = self.settings["precision"]
        self.settings = new
        LOG.info("Settings saved: %s", new)
        if new["precision"] != old_precision and self.backends["blue"].model is not None:
            self._restart(f"precision changed to {new['precision']}")
        return new

    def _restart(self, why: str):
        """ONNX Runtime does not give a model's memory back to the system, so unloading one frees nothing
        and loading another needs RAM for both. Exit instead: systemd (Restart=always) or the add-on's
        supervisor starts the server again in a few seconds, with only what is needed."""
        LOG.info("Restarting to free the memory (%s)", why)
        self.loading = True
        threading.Timer(0.5, lambda: os._exit(0)).start()

    # ---- models ----
    def ensure(self, b: Backend):
        """Loads an engine's model on first use (or after a precision change)."""
        with self.lock:
            if b.model is not None and not (b.id == "blue" and b.precision != self.settings["precision"]):
                return
            self.loading, self.error = True, ""
            try:
                t0 = time.perf_counter()
                b.load()
                LOG.info("%s loaded in %.1f s", b.summary(), time.perf_counter() - t0)
            except Exception as e:  # noqa: BLE001 - shown on the page and in the journal
                self.error = f"{ENGINES[b.id]['name']}: {type(e).__name__}: {e}"
                LOG.exception("Model load failed")
                raise
            finally:
                self.loading = False

    def load(self):
        """At start-up: the engine of the default voice. The others load when their voice is first used."""
        self.ensure(self.backend_of(self.settings["voice"]))

    def options(self, voice=None, overrides=None) -> dict:
        """Effective options for one request: saved settings + voice + overrides."""
        raw = dict(overrides or {})
        if voice and voice != "default":
            if voice not in self.voice_map:
                raise ValueError(f"הקול {voice} לא מותקן")
            raw["voice"] = voice
        o = validate(raw, self.settings, self.voices)
        o.pop("precision", None)       # precision is a model setting, not per request
        return o

    def render(self, text: str, o: dict, first: bool = True) -> np.ndarray:
        """One sentence (or a short text) -> float32 audio, with the pause in front unless it is the first."""
        b = self.backend_of(o["voice"])
        with self.lock:
            self.ensure(b)
            audio = b.synth(text, o["voice"], o)
        audio = np.asarray(audio, dtype=np.float32).reshape(-1)
        if o["volume"] != 1.0:
            audio = np.clip(audio * o["volume"], -1.0, 1.0)
        if not first and o["pause"] > 0:
            audio = np.concatenate([np.zeros(int(o["pause"] * b.rate), dtype=np.float32), audio])
        return audio

    def render_all(self, text: str, o: dict) -> np.ndarray:
        parts = [self.render(s, o, i == 0) for i, s in enumerate(split_sentences(clean_text(text)))]
        return np.concatenate(parts) if parts else np.zeros(0, dtype=np.float32)

    def voice_list(self) -> list:
        out = []
        for vid, (eid, name, g) in self.voice_map.items():
            label = f"{name} ({GENDER[g]})" if g else name
            if eid != "blue":
                label += f" · {ENGINES[eid]['name']}"
            out.append({"id": vid, "name": name, "gender": g, "engine": eid, "label": label})
        return out


def pcm16(audio: np.ndarray) -> bytes:
    return (np.clip(audio, -1.0, 1.0) * 32767).astype("<i2").tobytes()


# =============================================================================
#  Wyoming
# =============================================================================
def make_info(engine: Engine) -> Info:
    attr = {eid: Attribution(name=i["name"], url=i["url"]) for eid, i in ENGINES.items()}
    default_attr = attr[engine.voice_map[engine.settings["voice"]][0]]
    voices = [TtsVoice(name="default", description="ברירת מחדל (מדף ההגדרות)", attribution=default_attr,
                       installed=True, version=None, languages=["he"])]
    for v in engine.voice_list():
        voices.append(TtsVoice(name=v["id"], description=v["label"], attribution=attr[v["engine"]],
                               installed=True, version=None, languages=["he"]))
    names = " + ".join(ENGINES[e]["name"] for e in ENGINES if any(v[0] == e for v in engine.voice_map.values()))
    return Info(tts=[TtsProgram(name="hebrew-tts", description=f"Hebrew - {names}", attribution=attr["blue"],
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
            rate = self.engine.rate(self.opts["voice"])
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
            await self.write_event(AudioStart(rate=self.engine.rate(self.opts["voice"]), width=2,
                                              channels=1).event())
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
        except ConnectionError:
            return False                 # the client went away (Home Assistant's discovery closes early)
        except Exception as e:  # noqa: BLE001
            LOG.exception("Synthesis failed")
            try:
                await self.write_event(Error(text=str(e), code=type(e).__name__).event())
            except (ConnectionError, RuntimeError, TypeError):
                return False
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


def make_web_handler(engine: Engine, html_path: str, wyoming_uri: str, allow=(), host=""):
    class Web(BaseHTTPRequestHandler):
        server_version = f"hebrew-tts/{VERSION}"

        def log_message(self, fmt, *args):  # quiet: only errors go to the journal
            pass

        def _allowed(self) -> bool:
            """Only the listed addresses may open the page (the add-on: only Home Assistant's ingress)."""
            if not allow or self.client_address[0] in allow:
                return True
            self._send(403, b"forbidden", "text/plain")
            return False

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
                versions = {}
                for p in ("blue-onnx", "renikud-plus", "phonikud", "piper-onnx", "kokoro-onnx", "onnxruntime",
                          "wyoming"):
                    try:
                        versions[p] = pkg_version(p)
                    except Exception:  # noqa: BLE001 - not installed
                        pass
            except Exception:  # noqa: BLE001
                versions = {}
            return {"settings": engine.settings, "defaults": engine.defaults, "voices": engine.voice_list(),
                    "steps": STEPS, "loaded": engine.loaded, "loading": engine.loading, "error": engine.error,
                    "version": VERSION, "versions": versions, "wyoming": wyoming_uri,
                    "sample_rate": engine.sample_rate, "uptime": int(time.time() - engine.started),
                    "requests": engine.requests, "max_text": MAX_TEXT, "password": engine.password_on(),
                    "host": host, "engines": engine.engines_state(), "managed": engine.managed}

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
                self._json(self.state())
            elif path == "/health":
                self._send(200 if engine.voices and not engine.error else 503, b"ok", "text/plain")
            else:
                self._send(404, b"not found", "text/plain")

        def do_POST(self):
            if not self._allowed():
                return
            # Only JSON, which a browser sends from another site only after asking this server first (CORS
            # preflight), and this server never agrees. So a web page elsewhere cannot change anything here,
            # even with no password.
            if self.headers.get("Content-Type", "").split(";")[0].strip().lower() != "application/json":
                return self._json({"error": "Content-Type must be application/json"}, 415)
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
                elif self.path == "/api/engine":
                    engine.start_job(str(body.get("id", "")), str(body.get("action", "")))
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
                    rate = engine.rate(o["voice"])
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
def _folder_bytes(eid: str, blue_dir: str) -> int:
    """What is on the disk so far. Blocks, not sizes: the downloader creates each file at its full size first."""
    total, seen = 0, set()
    for _, _, folder in engine_files(eid, blue_dir):
        if folder in seen:
            continue
        seen.add(folder)
        for root, _, files in os.walk(folder):
            for f in files:
                try:
                    st = os.stat(os.path.join(root, f))
                    total += min(st.st_size, getattr(st, "st_blocks", st.st_size // 512 + 1) * 512)
                except OSError:
                    pass
    return total


def _report_progress(eid: str, blue_dir: str, done: threading.Event):
    """A line every 30 s while a download runs (the progress bars are off in the logs)."""
    start = _folder_bytes(eid, blue_dir)
    while not done.wait(30):
        now = _folder_bytes(eid, blue_dir)
        if now > start:
            LOG.info("%s: %.0f MB so far", ENGINES[eid]["name"], now / 1e6)


def engines_cli(a) -> int:
    """--fetch / --remove: run by the installer, the add-on and the settings page (in a separate process)."""
    def names(v):
        out = [x.strip() for x in (v or "").split(",") if x.strip()]
        bad = [x for x in out if x not in ENGINES]
        if bad:
            raise SystemExit(f"Unknown engine: {', '.join(bad)} (known: {', '.join(ENGINES)})")
        return out
    rc = 0
    for eid in names(a.remove):
        there = any(os.path.isdir(folder) for _, _, folder in engine_files(eid, a.models)
                    if os.path.basename(folder) != G2P[2])
        remove_engine(eid, a.models)
        LOG.info("%s %s", ENGINES[eid]["name"], "deleted" if there else "is not installed - nothing to delete")
    for eid in names(a.fetch):
        have = make_backend(eid, None, a.models).installed() and not os.path.exists(download_marker(eid, a.models))
        if (a.installed_only and not have) or (a.missing_only and have):
            continue
        LOG.info("%s: %s (%s)", ENGINES[eid]["name"], "checking for updates" if have else "downloading",
                 ENGINES[eid]["download"])
        done = threading.Event()
        threading.Thread(target=_report_progress, args=(eid, a.models, done), daemon=True).start()
        t0 = time.perf_counter()
        try:
            fetch_engine(eid, a.models)
            LOG.info("%s: ready (%.0f s)", ENGINES[eid]["name"], time.perf_counter() - t0)
        except Exception as e:  # noqa: BLE001 - the last line of the output is the error shown to the user
            if have:    # an update that failed (no internet?): the files from before are still complete
                try:
                    os.remove(download_marker(eid, a.models))
                except FileNotFoundError:
                    pass
                LOG.warning("%s: could not check for updates (%s) - using the files already downloaded",
                            ENGINES[eid]["name"], e)
            else:
                LOG.error("%s: %s", ENGINES[eid]["name"], e)
                rc = 1
        finally:
            done.set()
    return rc


def main():
    env = os.environ.get
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--uri", default=env("HTTS_URI", "tcp://0.0.0.0:10200"), help="Wyoming address")
    ap.add_argument("--web-host", default=env("HTTS_WEB_HOST", "0.0.0.0"))
    ap.add_argument("--web-port", type=int, default=int(env("HTTS_WEB_PORT", "10201")), help="0 = no web page")
    ap.add_argument("--models", default=env("HTTS_MODELS", "/var/lib/hebrew-tts/bluev3"))
    ap.add_argument("--settings", default=env("HTTS_SETTINGS", "/var/lib/hebrew-tts/settings.json"))
    ap.add_argument("--html", default=env("HTTS_HTML", os.path.join(os.path.dirname(__file__), "index.html")))
    ap.add_argument("--web-allow", default=env("HTTS_WEB_ALLOW", ""),
                    help="comma-separated addresses allowed to open the page (empty = everyone)")
    ap.add_argument("--host", default=env("HTTS_HOST", ""),
                    help="host name shown on the page for connecting Home Assistant (empty = the page's host)")
    ap.add_argument("--managed", action="store_true", default=env("HTTS_MANAGED", "") == "1",
                    help="engines are turned on and off outside the page (the add-on's options)")
    ap.add_argument("--engines", default=env("HTTS_ENGINES", ""),
                    help="with --managed: the engines that are on (comma-separated)")
    ap.add_argument("--fetch", metavar="ENGINES", help="download or update engines (comma-separated) and exit")
    ap.add_argument("--installed-only", action="store_true", help="with --fetch: only engines already installed")
    ap.add_argument("--missing-only", action="store_true", help="with --fetch: only engines not installed yet")
    ap.add_argument("--remove", metavar="ENGINES", help="delete engines (comma-separated) and exit")
    ap.add_argument("--debug", action="store_true", default=env("HTTS_DEBUG", "") == "1")
    a = ap.parse_args()
    logging.basicConfig(level=logging.DEBUG if a.debug else logging.INFO, format="%(levelname)s %(message)s")

    if a.fetch or a.remove:
        sys.exit(engines_cli(a))

    active = [x.strip() for x in a.engines.split(",") if x.strip()] if a.managed else None
    engine = Engine(a.models, a.settings, a.managed, active)
    off = [e for e in ENGINES if engine.installed(e) and e not in engine.active]
    LOG.info("hebrew-tts %s, %d voices (on: %s%s), settings %s", VERSION, len(engine.voices),
             ", ".join(e for e in ENGINES if e in engine.active), f"; installed but off: {', '.join(off)}" if off else "",
             engine.settings)
    engine.load()

    if a.web_port:
        httpd = ThreadingHTTPServer((a.web_host, a.web_port), make_web_handler(engine, a.html, a.uri,
                                                                       {x.strip() for x in a.web_allow.split(",") if x.strip()},
                                                                       a.host))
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
