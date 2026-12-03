#!/usr/bin/env python3
"""Settings page for the Whisper (Wyoming) container.

Runs next to wyoming-vulkan-whisper, as the same unprivileged user (whisper). Installed by
whisper-amd-lxc.sh (github.com/start-life/Home-Assistant).

  http://0.0.0.0:10301  - status, try a recording, models (switch / download / convert / delete), beam size,
                          names from Home Assistant, optional password for changes
  /health               - 200 when Whisper answers, 503 when it does not (for monitoring)

Changes are written to /etc/default/wyoming-whisper (owned by the whisper user). To apply them the page stops
the Whisper process (same user, so no root is needed) and systemd starts it again (Restart=always). If the server
does not come back with the new settings, the previous settings are restored.
"""
import argparse
import asyncio
import hashlib
import hmac
import json
import logging
import os
import re
import secrets
import shutil
import signal
import subprocess
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from wyoming.asr import Transcribe, Transcript
from wyoming.audio import AudioChunk, AudioStart, AudioStop
from wyoming.client import AsyncTcpClient
from wyoming.error import Error
from wyoming.info import Describe, Info

VERSION = "1.1.1"
LOG = logging.getLogger("whisper-web")

SERVICE = "wyoming-whisper"
APP_DIR = "/opt/wyoming-whisper"
QUANTIZE = "/usr/local/bin/whisper-quantize"
IVRIT_URL = "https://huggingface.co/ivrit-ai/whisper-large-v3-turbo-ggml/resolve/main/ggml-model.bin"
WCPP = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main"
UA = "whisper-web/" + VERSION

# Measured on a Radeon 780M with 20 Hebrew recordings (see whisper-amd-lxc.md)
# name: shown on the page; kind: the quantization in words; wer/sec: Hebrew word error rate and latency;
# vram: graphics memory while loaded (same architecture, so the same for both families)
PRESETS = [
    {"id": "ivrit-q8_0", "group": "he", "file": "ivrit-large-v3-turbo-q8_0.bin", "name": "ivrit-ai turbo Q8_0",
     "kind": "כימות 8 ביט", "best": True, "wer": "7.1%", "sec": "0.77", "vram": "1.1GB", "size_mb": 874},
    {"id": "ivrit-f16", "group": "he", "file": "ivrit-large-v3-turbo.bin", "name": "ivrit-ai turbo F16",
     "kind": "ללא כימות (16 ביט)", "wer": "7.1%", "sec": "1.10", "vram": "1.9GB", "size_mb": 1625},
    {"id": "ivrit-q5_0", "group": "he", "file": "ivrit-large-v3-turbo-q5_0.bin", "name": "ivrit-ai turbo Q5_0",
     "kind": "כימות 5 ביט", "wer": "8.3%", "sec": "0.72", "vram": "0.85GB", "size_mb": 574},
    {"id": "turbo-q8_0", "group": "all", "file": "large-v3-turbo-q8_0.bin", "name": "Whisper turbo Q8_0",
     "kind": "כימות 8 ביט", "wer": "13.5%", "sec": "0.77", "vram": "1.1GB", "size_mb": 874},
    {"id": "turbo-f16", "group": "all", "file": "large-v3-turbo.bin", "name": "Whisper turbo F16",
     "kind": "ללא כימות (16 ביט)", "wer": "14.1%", "sec": "0.90", "vram": "1.9GB", "size_mb": 1625},
    {"id": "turbo-q5_0", "group": "all", "file": "large-v3-turbo-q5_0.bin", "name": "Whisper turbo Q5_0",
     "kind": "כימות 5 ביט", "wer": "13.5%", "sec": "0.72", "vram": "0.85GB", "size_mb": 574},
]
FTYPES = {0: "f32", 1: "f16", 2: "q4_0", 3: "q4_1", 7: "q8_0", 8: "q5_0", 9: "q5_1"}


# =============================================================================
#  Settings file (/etc/default/wyoming-whisper)
# =============================================================================
class EnvFile:
    def __init__(self, path: str):
        self.path = path
        self.lock = threading.Lock()

    def read(self) -> dict:
        out = {}
        try:
            with open(self.path, encoding="utf-8") as f:
                for line in f:
                    m = re.match(r"^([A-Z_][A-Z0-9_]*)=(.*)$", line.strip())
                    if m:
                        out[m.group(1)] = m.group(2).strip().strip('"')
        except OSError:
            pass
        return out

    def text(self) -> str:
        with open(self.path, encoding="utf-8") as f:
            return f.read()

    def write_text(self, text: str):
        # /etc/default is root's: no temporary file there. The file itself belongs to the whisper user.
        with open(self.path, "w", encoding="utf-8") as f:
            f.write(text)

    def set(self, key: str, value: str):
        with self.lock:
            lines = self.text().splitlines()
            rx = re.compile(rf"^#?{re.escape(key)}=")
            for i, line in enumerate(lines):
                if rx.match(line):
                    lines[i] = f"{key}={value}"
                    break
            else:
                lines.append(f"{key}={value}")
            self.write_text("\n".join(lines) + "\n")

    def unset(self, key: str):
        """Turns a setting off by commenting it out (its value stays visible in the file)."""
        with self.lock:
            lines = self.text().splitlines()
            rx = re.compile(rf"^{re.escape(key)}=")
            lines = ["#" + line if rx.match(line) else line for line in lines]
            self.write_text("\n".join(lines) + "\n")


# =============================================================================
#  Models
# =============================================================================
def ggml_type(path: str):
    """'f16' / 'q8_0' / ... for a whisper.cpp ggml file; None if it is not one."""
    try:
        with open(path, "rb") as f:
            head = f.read(48)
    except OSError:
        return None
    if len(head) < 48 or head[:4] != b"lmgg":
        return None
    ft = int.from_bytes(head[44:48], "little") % 1000
    return FTYPES.get(ft, f"type {ft}")


def model_source(model: str, quant: str):
    """Mirror of model_source() in whisper-amd-lxc.sh: -> (url, base_name, quant) or raises ValueError (Hebrew)."""
    m = model.strip()
    if m in ("ivrit-q8_0", "ivrit-q5_0"):
        return IVRIT_URL, "ivrit-large-v3-turbo", m[6:]
    if m == "ivrit-f16":
        return IVRIT_URL, "ivrit-large-v3-turbo", ""
    if m in ("turbo-q8_0", "turbo-q5_0"):
        base = "large-v3-turbo-" + m[6:]
        return f"{WCPP}/ggml-{base}.bin", base, ""
    if m == "turbo-f16":
        return f"{WCPP}/ggml-large-v3-turbo.bin", "large-v3-turbo", ""
    if re.fullmatch(r"(tiny|base|small|medium|large-v1|large-v2|large-v3|large-v3-turbo)(\.en)?(-q5_0|-q5_1|-q8_0)?", m):
        url, base = f"{WCPP}/ggml-{m}.bin", m
    elif re.fullmatch(r"https://\S+\.bin", m):
        url, base = m, m.rsplit("/", 1)[1][:-4]
    elif mm := re.fullmatch(r"([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/([A-Za-z0-9_./-]+\.bin)", m):
        url = f"https://huggingface.co/{mm.group(1)}/{mm.group(2)}/resolve/main/{mm.group(3)}"
        base = f"{mm.group(1)}--{mm.group(2)}--{mm.group(3).rsplit('/', 1)[-1][:-4]}"
    else:
        low = m.lower()
        hint = ""
        if any(k in low for k in ("ct2", "ctranslate", "faster-whisper")):
            hint = "זה נראה כמו מודל CTranslate2 (faster-whisper). השרת הזה צריך את גרסת ה-ggml של המודל."
        elif low.endswith(".gguf"):
            hint = "‏GGUF הוא הפורמט של מודלי שפה (llama.cpp, ‏Ollama). מודלי Whisper ל-whisper.cpp הם קבצי ggml ‏.bin."
        elif low.endswith((".safetensors", ".pt", ".onnx")):
            hint = "זה קובץ PyTorch, ‏transformers או ONNX. ‏whisper.cpp צריך המרה ל-ggml ‏.bin."
        elif "/" in m:
            hint = "ב-HuggingFace צריך לציין את הקובץ, לא רק את המאגר: owner/repo/file.bin"
        raise ValueError(f"'{m}' הוא לא מודל של whisper.cpp. {hint}".strip())
    base = re.sub(r"[^A-Za-z0-9._-]", "_", base)
    q = quant if quant in ("q8_0", "q5_0") and not re.search(r"-q\d_\d$", base) else ""
    return url, base, q


def remote_size(url: str) -> int:
    req = urllib.request.Request(url, method="HEAD", headers={"User-Agent": UA})
    with urllib.request.urlopen(req, timeout=30) as r:
        return int(r.headers.get("Content-Length") or 0)


# =============================================================================
#  Names from Home Assistant (the server biases Whisper toward the names exposed to Assist)
# =============================================================================
def hass_api_url(given: str) -> str:
    """'http://192.168.8.171:8123' or '.../api' -> 'http://192.168.8.171:8123/api'; raises ValueError (Hebrew)."""
    m = re.fullmatch(r"(https?://[^/\s]+)(/api)?/?", (given or "").strip())
    if not m:
        raise ValueError("כתובת לא תקינה. למשל: http://192.168.1.10:8123")
    return m.group(1) + "/api"


def hass_check(api: str, token: str):
    """Asks Home Assistant whether the token works; raises RuntimeError (Hebrew) if not."""
    req = urllib.request.Request(api + "/", headers={"Authorization": "Bearer " + token, "User-Agent": UA})
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            r.read(200)
    except urllib.error.HTTPError as ex:
        if ex.code == 401:
            raise RuntimeError("Home Assistant דחה את האסימון. צרו אסימון חדש ונסו שוב.") from ex
        raise RuntimeError(f"Home Assistant ענה {ex.code} בכתובת {api}.") from ex
    except (OSError, ValueError) as ex:
        raise RuntimeError(f"אין חיבור ל-Home Assistant בכתובת {api}. עדיף IP ולא שם. ({ex})") from ex


def proc_vram_mb(pid: int, proc: str = "/proc"):
    """Graphics memory of one process, from the driver's per-client counters (Linux 6.x); None if unknown."""
    seen, total = set(), 0
    try:
        fds = os.listdir(f"{proc}/{pid}/fdinfo")
    except OSError:
        return None
    for fd in fds:
        try:
            with open(f"{proc}/{pid}/fdinfo/{fd}", encoding="utf-8") as f:
                info = dict(line.split(":", 1) for line in f if ":" in line)
        except OSError:
            continue
        vram = info.get("drm-total-vram") or info.get("drm-memory-vram")
        if not vram:
            continue
        # one GPU client can be open on several descriptors: count it once
        client = info.get("drm-client-id", "").strip() or vram.strip()
        if client in seen:
            continue
        seen.add(client)
        num, _, unit = vram.strip().partition(" ")
        total += int(num) * {"KiB": 1024, "MiB": 1048576, "GiB": 1073741824}.get(unit.strip(), 1)
    return total // 1048576 if seen else None


# =============================================================================
#  Wyoming
# =============================================================================
def wyoming_port(env: dict) -> int:
    m = re.search(r":(\d+)$", env.get("WYO_WHISPER_URI", ""))
    return int(m.group(1)) if m else 10300


async def _describe(port: int):
    async with AsyncTcpClient("127.0.0.1", port) as c:
        await c.write_event(Describe().event())
        while True:
            ev = await asyncio.wait_for(c.read_event(), 5)
            if ev is None:
                return None
            if Info.is_type(ev.type):
                info = Info.from_event(ev)
                return info.asr[0].models[0].name if info.asr and info.asr[0].models else "?"


def describe(port: int):
    try:
        return asyncio.run(asyncio.wait_for(_describe(port), 6))
    except Exception:  # noqa: BLE001 - not running / still loading
        return None


async def _transcribe(port: int, pcm: bytes, language):
    async with AsyncTcpClient("127.0.0.1", port) as c:
        await c.write_event(Transcribe(language=language).event())
        await c.write_event(AudioStart(rate=16000, width=2, channels=1).event())
        for i in range(0, len(pcm), 3200):
            await c.write_event(AudioChunk(rate=16000, width=2, channels=1, audio=pcm[i:i + 3200]).event())
        t0 = time.perf_counter()
        await c.write_event(AudioStop().event())
        while True:
            ev = await asyncio.wait_for(c.read_event(), 120)
            if ev is None:
                raise RuntimeError("Whisper closed the connection")
            if Error.is_type(ev.type):
                raise RuntimeError("Whisper: " + Error.from_event(ev).text)
            if Transcript.is_type(ev.type):
                return Transcript.from_event(ev).text, time.perf_counter() - t0


def works(port: int) -> bool:
    """A real transcription of one second of near-silence. Describe is not enough: when a model file cannot be
    loaded, the server still answers Describe with the configured model name."""
    pcm = (b"\x01\x00\xff\xff" * 8000)
    try:
        asyncio.run(asyncio.wait_for(_transcribe(port, pcm, None), 90))
        return True
    except Exception as ex:  # noqa: BLE001
        LOG.warning("Test transcription failed: %s", ex)
        return False


# =============================================================================
#  Service control (no root: same user as the Whisper process, systemd restarts it)
# =============================================================================
def systemctl_show(prop: str) -> str:
    try:
        return subprocess.run(["systemctl", "show", SERVICE, "-p", prop, "--value"], capture_output=True,
                              text=True, timeout=10).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return ""


def main_pid() -> int:
    try:
        return int(systemctl_show("MainPID") or 0)
    except ValueError:
        return 0


def restart_whisper():
    pid = main_pid()
    if not pid:
        raise RuntimeError("שירות Whisper לא רץ, ואין לדף הרשאה להפעיל אותו. הפעילו אותו מהקונטיינר: "
                           "systemctl start wyoming-whisper")
    os.kill(pid, signal.SIGTERM)
    return pid


def wait_back(port: int, old_pid: int, seconds: int, job=None) -> bool:
    t_end = time.time() + seconds
    while time.time() < t_end:
        if job and job.cancelled:
            return False
        pid = main_pid()
        if pid and pid != old_pid and describe(port):
            return works(port)
        time.sleep(2)
    return False


# =============================================================================
#  Jobs (one at a time): switch model, change a setting, download
# =============================================================================
class Job:
    def __init__(self, kind: str, title: str):
        self.kind, self.title = kind, title
        self.state, self.msg, self.error = "running", "", ""
        self.progress = None            # 0-100, None = unknown
        self.done_bytes = self.total_bytes = 0
        self.cancelled = False
        self.proc = None
        self.started = time.time()

    def public(self) -> dict:
        return {"id": int(self.started * 1000), "kind": self.kind, "title": self.title, "state": self.state,
                "msg": self.msg, "error": self.error,
                "progress": self.progress, "done_mb": self.done_bytes // 1048576,
                "total_mb": self.total_bytes // 1048576, "seconds": int(time.time() - self.started)}


class App:
    def __init__(self, env_path: str, html: str):
        self.env = EnvFile(env_path)
        self.html = html
        self.job = None
        self.job_lock = threading.Lock()
        e = self.env.read()
        self.data_dir = e.get("WYO_WHISPER_DATA_DIR", "/var/lib/wyoming-whisper")
        self.models_dir = os.path.join(self.data_dir, "models")
        self.conf_path = os.path.join(self.data_dir, "web.json")
        self.gpu = self._gpu_name()

    # ---- password ----
    def conf(self) -> dict:
        try:
            with open(self.conf_path, encoding="utf-8") as f:
                return json.load(f)
        except (OSError, ValueError):
            return {}

    def save_conf(self, c: dict):
        tmp = self.conf_path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(c, f)
        os.chmod(tmp, 0o600)
        os.replace(tmp, self.conf_path)

    def password_on(self) -> bool:
        return bool(self.conf().get("password"))

    def check_password(self, given: str) -> bool:
        stored = self.conf().get("password")
        if not stored:
            return True
        try:
            _, it, salt, digest = stored.split("$")
            calc = hashlib.pbkdf2_hmac("sha256", (given or "").encode(), bytes.fromhex(salt), int(it)).hex()
            return hmac.compare_digest(calc, digest)
        except ValueError:
            return False

    def set_password(self, new: str):
        c = self.conf()
        if new:
            salt = secrets.token_bytes(16)
            it = 200_000
            c["password"] = f"pbkdf2${it}${salt.hex()}${hashlib.pbkdf2_hmac('sha256', new.encode(), salt, it).hex()}"
        else:
            c.pop("password", None)
        self.save_conf(c)

    # ---- status ----
    @staticmethod
    def _gpu_name() -> str:
        try:
            out = subprocess.run(["vulkaninfo", "--summary"], capture_output=True, text=True, timeout=20).stdout
            m = re.search(r"deviceName\s*=\s*(.+)", out)
            return m.group(1).strip() if m else ""
        except (OSError, subprocess.SubprocessError):
            return ""

    @staticmethod
    def vram():
        base = "/sys/class/drm"
        try:
            for card in sorted(os.listdir(base)):
                d = os.path.join(base, card, "device")
                try:
                    used = int(open(os.path.join(d, "mem_info_vram_used")).read())
                    total = int(open(os.path.join(d, "mem_info_vram_total")).read())
                    gtt = int(open(os.path.join(d, "mem_info_gtt_used")).read())
                    return {"used_mb": used // 1048576, "total_mb": total // 1048576, "gtt_mb": gtt // 1048576}
                except OSError:
                    continue
        except OSError:
            pass
        return None

    def installed(self) -> dict:
        out = {}
        try:
            for line in open(os.path.join(APP_DIR, ".installed"), encoding="utf-8"):
                if "=" in line:
                    k, v = line.strip().split("=", 1)
                    out[k] = v
        except OSError:
            pass
        return out

    def models(self, active: str) -> list:
        out = []
        try:
            names = sorted(os.listdir(self.models_dir))
        except OSError:
            names = []
        for n in names:
            p = os.path.join(self.models_dir, n)
            if not n.endswith(".bin") or not os.path.isfile(p):
                continue
            out.append({"file": n, "size_mb": os.path.getsize(p) // 1048576, "type": ggml_type(p) or "?",
                        "active": os.path.realpath(p) == os.path.realpath(active or "")})
        return out

    def state(self) -> dict:
        e = self.env.read()
        port = wyoming_port(e)
        active = e.get("WYO_WHISPER_MODEL", "")
        pid = main_pid()
        busy = self.job is not None and self.job.state == "running"
        loaded = None if busy else describe(port)
        try:
            since = int(systemctl_show("ActiveEnterTimestampMonotonic") or 0)
            uptime = int(time.monotonic() - since / 1e6) if since and pid else 0
        except ValueError:
            uptime = 0
        du = shutil.disk_usage(self.models_dir if os.path.isdir(self.models_dir) else "/")
        vram = self.vram()
        if vram is not None:
            vram["whisper_mb"] = proc_vram_mb(pid) if pid else None
        hass_on = bool(e.get("WYO_WHISPER_HASS_API") and (e.get("WYO_WHISPER_HASS_TOKEN_FILE")
                                                          or e.get("WYO_WHISPER_HASS_TOKEN")))
        return {
            "version": VERSION, "running": bool(pid), "ready": bool(loaded) or (busy and bool(pid)),
            "loaded": loaded, "active": os.path.basename(active), "active_type": ggml_type(active) if active else None,
            "beam": e.get("WYO_WHISPER_BEAM_SIZE", "5"), "language": e.get("WYO_WHISPER_LANGUAGE", ""),
            "hass_names": hass_on, "hass_api": e.get("WYO_WHISPER_HASS_API", "") if hass_on else "",
            "port": port, "gpu": self.gpu, "vram": vram,
            "uptime": uptime, "installed": self.installed(), "models": self.models(active),
            "disk_free_mb": du.free // 1048576, "presets": PRESETS, "job": self.job.public() if self.job else None,
            "password": self.password_on(),
        }

    # ---- jobs ----
    def start_job(self, kind: str, title: str, fn, *args):
        with self.job_lock:
            if self.job and self.job.state == "running":
                raise RuntimeError("פעולה אחרת עדיין רצה: " + self.job.title)
            job = Job(kind, title)
            self.job = job

        def run():
            try:
                fn(job, *args)
                if job.state == "running":
                    job.state = "done"
            except Exception as ex:  # noqa: BLE001 - shown on the page
                LOG.exception("Job failed: %s", title)
                job.state, job.error = ("cancelled", "בוטל") if job.cancelled else ("error", str(ex))
        threading.Thread(target=run, daemon=True).start()
        return job

    def _apply(self, job: Job, changes: dict, what: str):
        """Writes settings, restarts Whisper, restores the previous file if it does not come back."""
        port = wyoming_port(self.env.read())
        backup = self.env.text()
        for k, v in changes.items():
            if v is None:
                self.env.unset(k)               # None = turn the setting off
            else:
                self.env.set(k, v)
        job.msg = f"מפעיל מחדש את Whisper עם {what} ובודק תמלול…"
        old = restart_whisper()
        if wait_back(port, old, 180):
            job.msg = f"Whisper עובד עם {what}."
            LOG.info("Applied %s", changes)
            return
        job.msg = "Whisper לא עלה. מחזיר את ההגדרות הקודמות…"
        self.env.write_text(backup)
        old = main_pid() or old
        try:
            restart_whisper()
        except RuntimeError:
            pass
        wait_back(port, old, 180)
        raise RuntimeError(f"Whisper לא עלה עם {what}, ולכן ההגדרות הקודמות הוחזרו.")

    def job_activate(self, job: Job, name: str):
        path = self.model_path(name)
        if not ggml_type(path):
            raise RuntimeError("הקובץ לא מודל ggml תקין.")
        self._apply(job, {"WYO_WHISPER_MODEL": path}, name)

    def job_beam(self, job: Job, beam: str):
        self._apply(job, {"WYO_WHISPER_BEAM_SIZE": beam}, f"beam {beam}")

    def hass_token_path(self) -> str:
        """The token file the server reads. A page-made one lives in the data folder: the whisper user owns it,
        while /etc is root's."""
        given = self.env.read().get("WYO_WHISPER_HASS_TOKEN_FILE", "")
        if given and os.access(os.path.dirname(given) or "/", os.W_OK):
            return given
        return os.path.join(self.data_dir, "hass-token")

    def job_hass_on(self, job: Job, api: str, token: str):
        job.msg = "בודק את האסימון מול Home Assistant…"
        hass_check(api, token)
        path = self.hass_token_path()
        tmp = path + ".tmp"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(token)
        os.replace(tmp, path)
        self._apply(job, {"WYO_WHISPER_HASS_API": api, "WYO_WHISPER_HASS_TOKEN_FILE": path},
                    "שמות מ-Home Assistant")

    def job_hass_off(self, job: Job):
        path = self.env.read().get("WYO_WHISPER_HASS_TOKEN_FILE", "")
        self._apply(job, {"WYO_WHISPER_HASS_API": None, "WYO_WHISPER_HASS_TOKEN_FILE": None,
                          "WYO_WHISPER_HASS_TOKEN": None}, "בלי שמות מ-Home Assistant")
        if path and os.path.dirname(path) == self.data_dir and os.path.exists(path):
            os.remove(path)                     # a token the page saved: not needed any more

    def job_download(self, job: Job, model: str, quant: str, activate: bool):
        url, base, q = model_source(model, quant)
        final = os.path.join(self.models_dir, f"{base}-{q}.bin" if q else f"{base}.bin")
        if os.path.exists(final):
            raise RuntimeError(f"המודל {os.path.basename(final)} כבר קיים בדיסק.")
        job.msg = "בודק את הקובץ באתר…"
        try:
            size = remote_size(url)
        except Exception as ex:  # noqa: BLE001
            raise RuntimeError(f"הקובץ לא נמצא: {url} ({ex})") from ex
        need = size * (2 if q else 1) + 300 * 1048576
        free = shutil.disk_usage(self.models_dir).free
        if size and free < need:
            raise RuntimeError(f"אין מספיק מקום בדיסק: צריך {need // 1048576}MB, פנויים {free // 1048576}MB. "
                               "מחקו מודל, או הגדילו את הדיסק של הקונטיינר.")
        tmp = os.path.join(self.models_dir, ".download.part")
        job.total_bytes, job.msg = size, f"מוריד {os.path.basename(url)}"
        try:
            req = urllib.request.Request(url, headers={"User-Agent": UA})
            with urllib.request.urlopen(req, timeout=60) as r, open(tmp, "wb") as f:
                job.total_bytes = int(r.headers.get("Content-Length") or size or 0)
                while True:
                    if job.cancelled:
                        raise RuntimeError("בוטל")
                    chunk = r.read(1 << 20)
                    if not chunk:
                        break
                    f.write(chunk)
                    job.done_bytes += len(chunk)
                    if job.total_bytes:
                        job.progress = min(99, job.done_bytes * 100 // job.total_bytes)
            t = ggml_type(tmp)
            if not t:
                raise RuntimeError("הקובץ שהורד הוא לא מודל ggml של whisper.cpp (אולי CT2, ‏GGUF או דף שגיאה).")
            if q and t in ("f16", "f32"):
                job.msg, job.progress = f"ממיר ל-{q} (כמה שניות)…", None
                job.proc = subprocess.Popen([QUANTIZE, tmp, final + ".part", q], stdout=subprocess.DEVNULL,
                                            stderr=subprocess.DEVNULL)
                rc = job.proc.wait()
                if job.cancelled:
                    raise RuntimeError("בוטל")
                if rc != 0 or not ggml_type(final + ".part"):
                    raise RuntimeError("ההמרה נכשלה.")
                os.replace(final + ".part", final)
            else:
                os.replace(tmp, final)
        finally:
            for p in (tmp, final + ".part"):
                if os.path.exists(p):
                    os.remove(p)
        job.progress = 100
        job.msg = f"הורד: {os.path.basename(final)} ({os.path.getsize(final) // 1048576}MB)."
        LOG.info("Downloaded %s", final)
        if activate:
            self._apply(job, {"WYO_WHISPER_MODEL": final}, os.path.basename(final))

    def model_path(self, name: str) -> str:
        n = os.path.basename(name or "")
        p = os.path.join(self.models_dir, n)
        if not n.endswith(".bin") or not os.path.isfile(p):
            raise RuntimeError("אין מודל כזה.")
        return p

    def delete_model(self, name: str):
        if self.job and self.job.state == "running":
            raise RuntimeError("פעולה אחרת עדיין רצה: " + self.job.title + ". מוחקים אחריה.")
        p = self.model_path(name)
        if os.path.realpath(p) == os.path.realpath(self.env.read().get("WYO_WHISPER_MODEL", "")):
            raise RuntimeError("אי אפשר למחוק את המודל הפעיל. עברו קודם למודל אחר.")
        os.remove(p)
        LOG.info("Deleted %s", p)

    def cancel(self):
        j = self.job
        if j and j.state == "running" and j.kind == "download":
            j.cancelled = True
            if j.proc and j.proc.poll() is None:
                j.proc.terminate()
            return True
        return False

    def transcribe(self, pcm: bytes):
        e = self.env.read()
        return asyncio.run(_transcribe(wyoming_port(e), pcm, e.get("WYO_WHISPER_LANGUAGE") or None))


# =============================================================================
#  HTTP
# =============================================================================
def make_handler(app: App):
    class Web(BaseHTTPRequestHandler):
        server_version = "whisper-web/" + VERSION

        def log_message(self, fmt, *args):
            pass

        def _send(self, code, body: bytes, ctype: str, extra=None):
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

        def _read(self, limit: int) -> bytes:
            n = int(self.headers.get("Content-Length") or 0)
            if n > limit:
                raise ValueError("הבקשה גדולה מדי")
            return self.rfile.read(n)

        def do_GET(self):
            path = self.path.split("?", 1)[0]
            if path in ("/", "/index.html"):
                try:
                    with open(app.html, "rb") as f:
                        self._send(200, f.read(), "text/html; charset=utf-8")
                except OSError:
                    self._send(500, b"index.html missing", "text/plain")
            elif path == "/api/state":
                self._json(app.state())
            elif path == "/api/job":
                self._json(app.job.public() if app.job else None)
            elif path == "/health":
                ok = bool(main_pid()) and bool(describe(wyoming_port(app.env.read())))
                self._send(200 if ok else 503, b"ok" if ok else b"whisper is not answering", "text/plain")
            else:
                self._send(404, b"not found", "text/plain")

        def do_POST(self):
            path = self.path.split("?", 1)[0]
            # Only the types the page sends. A browser sends them from another site only after asking this
            # server first (CORS preflight), and this server never agrees. So a web page elsewhere cannot
            # change anything here, even with no password.
            ctype = self.headers.get("Content-Type", "").split(";")[0].strip().lower()
            if ctype != ("application/octet-stream" if path == "/api/transcribe" else "application/json"):
                return self._json({"error": "Content-Type לא נתמך"}, 415)
            try:
                if path == "/api/transcribe":                 # open: trying a recording changes nothing
                    pcm = self._read(16000 * 2 * 120)        # up to 2 minutes of 16 kHz mono
                    text, sec = app.transcribe(pcm)
                    return self._json({"text": text, "seconds": round(sec, 2), "audio": round(len(pcm) / 32000, 1)})
                body = json.loads(self._read(100_000) or b"{}")
                if not app.check_password(self.headers.get("X-Password", "")):
                    return self._json({"error": "סיסמה שגויה", "auth": True}, 401)
                if path == "/api/login":
                    return self._json({"ok": True})
                if path == "/api/activate":
                    app.model_path(body.get("file"))
                    app.start_job("activate", "מעבר ל-" + os.path.basename(body["file"]), app.job_activate, body["file"])
                elif path == "/api/download":
                    model = str(body.get("model", "")).strip()
                    model_source(model, body.get("quant", ""))        # validate before starting
                    app.start_job("download", "הורדת " + model, app.job_download, model,
                                  body.get("quant", ""), bool(body.get("activate", True)))
                elif path == "/api/cancel":
                    app.cancel()
                elif path == "/api/delete":
                    app.delete_model(body.get("file"))
                elif path == "/api/beam":
                    beam = str(body.get("beam"))
                    if beam not in ("1", "2", "5"):
                        raise ValueError("beam חייב להיות 1, 2 או 5")
                    app.start_job("beam", f"beam {beam}", app.job_beam, beam)
                elif path == "/api/hass":
                    if body.get("on"):
                        api = hass_api_url(str(body.get("api", "")))
                        token = re.sub(r"\s", "", str(body.get("token", "")))
                        if len(token) < 20:
                            raise ValueError("הדביקו את האסימון (long-lived access token) מ-Home Assistant.")
                        app.start_job("hass", "שמות מ-Home Assistant", app.job_hass_on, api, token)
                    else:
                        app.start_job("hass", "ביטול השמות מ-Home Assistant", app.job_hass_off)
                elif path == "/api/password":
                    app.set_password(str(body.get("new", "")))
                else:
                    return self._send(404, b"not found", "text/plain")
                self._json(app.state())
            except (ValueError, RuntimeError) as ex:
                self._json({"error": str(ex)}, 400)
            except Exception as ex:  # noqa: BLE001
                LOG.exception("Request failed")
                self._json({"error": str(ex)}, 500)

    return Web


def main():
    env = os.environ.get
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--host", default=env("WHISPER_WEB_HOST", "0.0.0.0"))
    ap.add_argument("--port", type=int, default=int(env("WHISPER_WEB_PORT", "10301")))
    ap.add_argument("--env-file", default=env("WHISPER_ENV_FILE", "/etc/default/wyoming-whisper"))
    ap.add_argument("--html", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "index.html"))
    a = ap.parse_args()
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")
    app = App(a.env_file, a.html)
    httpd = ThreadingHTTPServer((a.host, a.port), make_handler(app))
    LOG.info("whisper-web %s on http://%s:%d (GPU: %s)", VERSION, a.host, a.port, app.gpu or "?")
    httpd.serve_forever()


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
