#!/usr/bin/env bash
# =============================================================================
#  Hebrew text-to-speech LXC (BlueTTS v3) for Proxmox VE and Home Assistant (Wyoming protocol)
#
#  Install or update - run on the Proxmox host shell, as root:
#    bash -c "$(curl -fsSL https://raw.githubusercontent.com/start-life/Home-Assistant/main/hebrew-tts-lxc.sh)"
#
#  Installs BlueTTS (MIT, github.com/maxmelichov/BlueTTS) with its Hebrew voices and the server from
#  hebrew-tts/ in this repository: a Wyoming server for Home Assistant + a settings page in the browser.
#  Runs on the CPU (no GPU needed). Same structure as whisper-amd-lxc.sh in this repository.
# =============================================================================
set -Eeuo pipefail

APP="Hebrew TTS"
BACKTITLE="Proxmox VE - Hebrew text-to-speech LXC (BlueTTS)"
REPO_RAW="https://raw.githubusercontent.com/start-life/Home-Assistant/main"
MODEL_REPO="notmax123/BlueV3-onnx"
SERVER_FILES="server.py index.html"
# The optional engines' packages. Both declare an older Python as their limit but run on 3.14 (tested),
# so they are installed without that check - and without their dependencies, which would pull in
# PyTorch (several GB) or a second copy of phonemizer.
PHONIKUD_VERSION="0.4.1"
KOKORO_VERSION="0.6.1"

# ---------- output helpers ----------
GN=$'\e[32m'; YW=$'\e[33m'; RD=$'\e[31m'; BL=$'\e[36m'; CL=$'\e[0m'
msg()  { echo -e "${BL}==>${CL} $*"; }
ok()   { echo -e " ${GN}✔${CL} $*"; }
warn() { echo -e " ${YW}!${CL} $*"; }
die()  { echo -e " ${RD}✘ $*${CL}" >&2; exit 1; }
trap 'echo -e " ${RD}✘ Error on line $LINENO: ${BASH_COMMAND}${CL}" >&2' ERR

# whiptail wrapper: prints the answer, returns non-zero on Cancel / Esc
wt() { whiptail --backtitle "$BACKTITLE" "$@" 3>&1 1>&2 2>&3; }
cancelled() { clear; echo -e "${YW}Cancelled - nothing was changed.${CL}"; exit 0; }
radio() { [[ "$1" == "$2" ]] && echo ON || echo OFF; }

# ---------- defaults (any of them can be preset as an environment variable) ----------
CTID="${CTID:-}"
CT_HOSTNAME="${CT_HOSTNAME:-hebrew-tts}"
CORES="${CORES:-4}"
RAM="${RAM:-3072}"                     # MB - a limit, not a reservation
SWAP="${SWAP:-512}"                    # MB
DISK="${DISK:-8}"                      # GB
STORAGE="${STORAGE:-}"                 # empty = auto (local-lvm if present)
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-}"  # empty = auto (local if present)
BRIDGE="${BRIDGE:-vmbr0}"
NET_IP="${NET_IP:-dhcp}"               # dhcp or e.g. 192.168.8.52/24
GATEWAY="${GATEWAY:-}"                 # required with a static IP
IPV6="${IPV6:-auto}"                   # auto | dhcp | none
ROOT_PW="${ROOT_PW:-}"                 # empty = automatic login on the Proxmox console
PORT="${PORT:-10200}"                  # Wyoming port (Home Assistant)
WEB_PORT="${WEB_PORT:-10201}"          # settings page; 0 = no page
# Voice settings - the starting values; all of them can be changed later on the settings page
VOICE="${VOICE:-david}"
SPEED="${SPEED:-1.15}"
STEPS="${STEPS:-16}"
PRECISION="${PRECISION:-int8}"         # int8 | fp32
EXTRA_ENGINES="${EXTRA_ENGINES:-}"     # optional engines to download too: phonikud,kokoro (also later, on the page)
SERVER_SRC="${SERVER_SRC:-}"           # local folder with server.py + index.html (testing); empty = GitHub
YES="${YES:-0}"                        # 1 = no menus: install with defaults / env values

VOICES_M="adam ariel daniel david ethan jonathan michael"
VOICES_F="emma lily maya noa sara shira tamar yael"
declare -A VOICE_HE=([adam]="Adam" [ariel]="Ariel" [daniel]="Daniel" [david]="David" [ethan]="Ethan"
  [jonathan]="Jonathan" [michael]="Michael" [emma]="Emma" [lily]="Lily" [maya]="Maya" [noa]="Noa"
  [sara]="Sara" [shira]="Shira" [tamar]="Tamar" [yael]="Yael")

# =============================================================================
#  Checks
# =============================================================================
precheck() {
  [[ $EUID -eq 0 ]] || die "Run this as root on the Proxmox host"
  command -v pct >/dev/null || die "pct not found - run this on a Proxmox VE host, not inside a container"
  [[ "$(dpkg --print-architecture)" == "amd64" ]] || die "Only amd64 hosts are supported"
  if [[ "$YES" != "1" ]]; then
    command -v whiptail >/dev/null || die "whiptail not found (apt install whiptail)"
  fi
}

storages_for() { # content type -> "name type availableKiB" lines (active only)
  pvesm status -content "$1" 2>/dev/null | awk 'NR>1 && $3=="active" {print $1, $2, $6}'
}

default_storages() {
  local list
  if [[ -z "$STORAGE" ]]; then
    list="$(storages_for rootdir)"
    if grep -q '^local-lvm ' <<<"$list"; then STORAGE="local-lvm"; else STORAGE="$(awk 'NR==1{print $1}' <<<"$list")"; fi
  fi
  if [[ -z "$TEMPLATE_STORAGE" ]]; then
    list="$(storages_for vztmpl)"
    if grep -q '^local ' <<<"$list"; then TEMPLATE_STORAGE="local"; else TEMPLATE_STORAGE="$(awk 'NR==1{print $1}' <<<"$list")"; fi
  fi
  [[ -n "$STORAGE" ]] || die "No active storage that supports containers (rootdir) was found"
  [[ -n "$TEMPLATE_STORAGE" ]] || die "No active storage that supports templates (vztmpl) was found"
}

check_engines() {
  local e
  for e in ${EXTRA_ENGINES//,/ }; do
    [[ "$e" == phonikud || "$e" == kokoro ]] || die "EXTRA_ENGINES: unknown engine '$e' (phonikud, kokoro)"
  done
}

check_voice_settings() {
  [[ " $VOICES_M $VOICES_F " == *" $VOICE "* ]] || die "Unknown VOICE '$VOICE' (one of: $VOICES_M $VOICES_F)"
  [[ "$SPEED" =~ ^[0-9]+(\.[0-9]+)?$ ]] && awk -v s="$SPEED" 'BEGIN{exit !(s>=0.5 && s<=2.0)}' \
    || die "SPEED must be between 0.5 and 2.0"
  [[ "$STEPS" =~ ^[0-9]+$ ]] && (( STEPS >= 1 && STEPS <= 64 )) || die "STEPS must be 1-64"
  [[ "$PRECISION" == int8 || "$PRECISION" == fp32 ]] || die "PRECISION must be int8 or fp32"
}

# =============================================================================
#  Versions - everything is installed at its latest version and recorded in /opt/hebrew-tts/.installed
# =============================================================================
latest_blue() { # latest blue-onnx on PyPI
  curl -fsSL --max-time 20 https://pypi.org/pypi/blue-onnx/json 2>/dev/null \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["info"]["version"])' 2>/dev/null || true
}

latest_model() { # commit of the voice bundle on HuggingFace
  curl -fsSL --max-time 20 "https://huggingface.co/api/models/$MODEL_REPO" 2>/dev/null \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["sha"])' 2>/dev/null || true
}

# Downloads the server files into $SRC_DIR and sets SERVER_SHA (one hash of both files)
fetch_server_files() {
  local f
  SRC_DIR="$(mktemp -d)"
  for f in $SERVER_FILES; do
    if [[ -n "$SERVER_SRC" ]]; then
      cp "$SERVER_SRC/$f" "$SRC_DIR/$f" || die "$SERVER_SRC/$f not found"
    else
      curl -fsSL --max-time 30 "$REPO_RAW/hebrew-tts/$f" -o "$SRC_DIR/$f" || die "Could not download hebrew-tts/$f from GitHub"
    fi
  done
  grep -q 'class WyomingHandler' "$SRC_DIR/server.py" || die "server.py does not look right"
  SERVER_SHA="$(cd "$SRC_DIR" && cat $SERVER_FILES | sha256sum | cut -c1-12)"
}

resolve_versions() {
  BLUE_VERSION="$(latest_blue)"
  [[ -n "$BLUE_VERSION" ]] || die "Could not read the latest blue-onnx version from PyPI"
  MODEL_SHA="$(latest_model)"
  [[ -n "$MODEL_SHA" ]] || die "Could not read the voice bundle $MODEL_REPO from HuggingFace"
  fetch_server_files
}

# =============================================================================
#  Menus
# =============================================================================
main_menu() {
  local choice
  choice=$(wt --title "$APP LXC" --menu \
    "\nHebrew text-to-speech for Home Assistant (BlueTTS, runs on the CPU)\n\nWhat would you like to do?" 16 74 4 \
    "1" "Install - default settings" \
    "2" "Install - advanced settings" \
    "3" "Update an existing container" \
    "4" "Exit") || cancelled
  case "$choice" in
    1) MODE="default" ;;
    2) MODE="advanced" ;;
    3) MODE="update" ;;
    *) cancelled ;;
  esac
}

ask_number() { # varname title prompt minimum
  local __var="$1" title="$2" prompt="$3" min="$4" val
  while true; do
    val=$(wt --title "$title" --inputbox "\n$prompt" 13 74 "${!__var}") || cancelled
    if [[ "$val" =~ ^[0-9]+$ ]] && (( val >= min )); then
      printf -v "$__var" '%s' "$val"
      return 0
    fi
    wt --title "Invalid value" --msgbox "Please enter a whole number (minimum $min)." 8 60 || true
  done
}

pick_storage() { # content varname title
  local content="$1" __var="$2" title="$3" items=() name type avail val
  while read -r name type avail; do
    [[ -n "$name" ]] || continue
    items+=("$name" "$(printf '%-10s %6s GB free' "$type" "$((avail / 1048576))")")
  done < <(storages_for "$content")
  (( ${#items[@]} > 0 )) || die "No active storage for '$content'"
  val=$(wt --title "$title" --default-item "${!__var}" --menu "\nChoose a storage:" 16 70 6 "${items[@]}") || cancelled
  printf -v "$__var" '%s' "$val"
}

pick_container() { # title
  local items=() id status name
  while read -r id status name; do
    items+=("$id" "$name ($status)")
  done < <(pct list | awk 'NR>1 {print $1, $2, $NF}')
  (( ${#items[@]} > 0 )) || die "No containers found"
  CTID=$(wt --title "$1" --menu "\nChoose the Hebrew TTS container:" 18 70 8 "${items[@]}") || cancelled
}

advanced_settings() {
  local val items=() b pw2

  while true; do
    ask_number CTID "Container ID" "Container ID (must not be in use):" 100
    if pct status "$CTID" >/dev/null 2>&1 || qm status "$CTID" >/dev/null 2>&1; then
      wt --title "ID in use" --msgbox "ID $CTID is already used by a container or VM." 8 60 || true
    else
      break
    fi
  done

  while true; do
    val=$(wt --title "Hostname" --inputbox "\nContainer hostname (letters, digits, dash):" 11 70 "$CT_HOSTNAME") || cancelled
    if [[ "$val" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]; then CT_HOSTNAME="$val"; break; fi
    wt --title "Invalid hostname" --msgbox "Use only letters, digits and dashes." 8 60 || true
  done

  ask_number CORES "CPU cores" "Number of CPU cores. The voice is computed on the CPU, so more\ncores answer faster (measured: a short sentence ~0.7 s on 6 cores\nwith 16 steps). The cores are shared, not reserved. Default: 4" 1
  ask_number RAM "Memory" "RAM limit in MB. This is a ceiling, not a reservation.\nThe server uses ~1.9 GB (int8) or ~2.2 GB (fp32), plus ~0.6 GB\nfor Piper + Phonikud and ~0.8 GB for Kokoro once their voices are used.\nDefault: 3072 (4096 with the extra engines)" 2560
  ask_number SWAP "Swap" "Swap in MB:" 0
  ask_number DISK "Disk size" "Disk size in GB.\nSystem ~1 GB, Python packages ~0.3 GB, BlueTTS ~1.8 GB,\nPiper + Phonikud ~0.5 GB, Kokoro ~0.6 GB. Default: 8" 5

  pick_storage rootdir STORAGE "Container disk storage"
  pick_storage vztmpl TEMPLATE_STORAGE "Template storage"

  items=()
  for b in $(ip -br link 2>/dev/null | awk '$1 ~ /^vmbr/ {print $1}'); do items+=("$b" "Linux bridge"); done
  (( ${#items[@]} > 0 )) || die "No vmbr bridge found"
  BRIDGE=$(wt --title "Network bridge" --default-item "$BRIDGE" --menu "\nChoose the network bridge:" 14 60 4 "${items[@]}") || cancelled

  val=$(wt --title "IPv4" --menu "\nHow should the container get its IPv4 address?\n\nHome Assistant connects to a fixed address: use a static address,\nor DHCP with a reservation in the router." 16 74 2 \
    "dhcp" "Automatic (DHCP from the router)" \
    "static" "Static address") || cancelled
  if [[ "$val" == "static" ]]; then
    while true; do
      NET_IP=$(wt --title "Static IP" --inputbox "\nIP address with prefix, e.g. 192.168.8.52/24:" 11 70 "$([[ "$NET_IP" != "dhcp" ]] && echo "$NET_IP")") || cancelled
      [[ "$NET_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] && break
      wt --title "Invalid address" --msgbox "Format: 192.168.8.52/24" 8 50 || true
    done
    while true; do
      GATEWAY=$(wt --title "Gateway" --inputbox "\nGateway (your router), e.g. 192.168.8.1:" 11 70 "$GATEWAY") || cancelled
      [[ "$GATEWAY" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && break
      wt --title "Invalid address" --msgbox "Format: 192.168.8.1" 8 50 || true
    done
  else
    NET_IP="dhcp"; GATEWAY=""
  fi

  IPV6=$(wt --title "IPv6" --default-item "$IPV6" --menu "\nIPv6 configuration:" 14 60 3 \
    "auto" "SLAAC" \
    "dhcp" "DHCPv6" \
    "none" "No IPv6") || cancelled

  ask_number PORT "Wyoming port" "TCP port Home Assistant connects to.\nDefault: 10200 (the usual text-to-speech port)" 1
  ask_number WEB_PORT "Settings page port" "Port of the settings page in the browser.\n0 = no settings page (settings only in the file).\nNo password at first; a password for changes can be set on the page.\nDefault: 10201" 0

  while true; do
    ROOT_PW=$(wt --title "Root password" --passwordbox "\nRoot password for the container.\n\nLeave empty for automatic login on the Proxmox console." 12 70) || cancelled
    [[ -z "$ROOT_PW" ]] && break
    if (( ${#ROOT_PW} < 5 )); then
      wt --title "Password too short" --msgbox "Use at least 5 characters, or leave it empty." 8 60 || true
      continue
    fi
    pw2=$(wt --title "Root password" --passwordbox "\nRepeat the password:" 10 70) || cancelled
    [[ "$ROOT_PW" == "$pw2" ]] && break
    wt --title "Mismatch" --msgbox "The passwords do not match." 8 50 || true
  done

  voice_settings
}

voice_help() {
  wt --title "Voice settings - read first" --scrolltext --msgbox "$(cat <<'EOF'
All of these can be changed later on the settings page
(http://<container-ip>:10201) - with a box to try sentences.

VOICE
  15 voices: 7 men, 8 women. Home Assistant also lists them all,
  so each assistant can use its own voice.

SPEED
  1.0 = the voice's natural pace. 1.15 is a little faster.
  It changes only the length of the speech, not the computing time.

STEPS
  How many refinement passes each sentence gets. Measured on
  6 cores with int8 (short sentence / 20 s of speech):
     8 steps   0.5 s / 1.0-2.6 s   word errors 7.3%
    16 steps   0.7 s / 1.7-3.8 s   word errors 7.3%   (default)
  More steps = a cleaner sound, a little slower.

PRECISION
  int8  ~1.9 GB RAM, ~1.5x faster          (default)
  fp32  ~2.2 GB RAM, the original model
  In the tests both gave practically the same text.

Answers from a language model are spoken sentence by sentence
while they are being written, so long answers start quickly.
EOF
)" 26 74 || true
}

voice_settings() {
  local val items=() v sp
  voice_help
  for v in $VOICES_M; do items+=("$v" "${VOICE_HE[$v]} (man)" "$(radio "$VOICE" "$v")"); done
  for v in $VOICES_F; do items+=("$v" "${VOICE_HE[$v]} (woman)" "$(radio "$VOICE" "$v")"); done
  VOICE=$(wt --title "Default voice" --radiolist "\nSpace = select, Enter = continue" 22 60 15 "${items[@]}") || cancelled

  while true; do
    sp=$(wt --title "Speed" --inputbox "\nSpeaking speed, 0.5-2.0 (1.0 = natural, default 1.15):" 11 70 "$SPEED") || cancelled
    if [[ "$sp" =~ ^[0-9]+(\.[0-9]+)?$ ]] && awk -v s="$sp" 'BEGIN{exit !(s>=0.5 && s<=2.0)}'; then SPEED="$sp"; break; fi
    wt --title "Invalid value" --msgbox "Enter a number between 0.5 and 2.0, e.g. 1.15" 8 60 || true
  done

  STEPS=$(wt --title "Steps" --radiolist "\nMore steps = cleaner sound, slower:" 15 70 4 \
    "8"  "Fast" "$(radio "$STEPS" 8)" \
    "12" "Between" "$(radio "$STEPS" 12)" \
    "16" "Recommended" "$(radio "$STEPS" 16)" \
    "24" "Slowest" "$(radio "$STEPS" 24)") || cancelled

  PRECISION=$(wt --title "Precision" --radiolist "\nPrecision of the main model part:" 13 72 2 \
    "int8" "Recommended: ~1.9 GB RAM, ~1.5x faster" "$(radio "$PRECISION" int8)" \
    "fp32" "Original: ~2.2 GB RAM" "$(radio "$PRECISION" fp32)") || cancelled

  engine_settings
}

engine_settings() {
  local val text
  text="\nBlueTTS is always installed: it sounded the most natural in the tests.\n"
  text+="Two more Hebrew engines can be downloaded too, to compare or for less RAM.\n"
  text+="Each one can also be downloaded or deleted later, on the settings page.\n\n"
  text+="Space = select, Enter = continue"
  val=$(wt --title "More engines (optional)" --separate-output --checklist "$text" 18 78 2 \
    "phonikud" "Piper + Phonikud: 3 voices, 4x faster, 0.5 GB, non-commercial" \
      "$([[ ",$EXTRA_ENGINES," == *,phonikud,* ]] && echo ON || echo OFF)" \
    "kokoro" "Kokoro: 1 voice, 0.6 GB, non-commercial" \
      "$([[ ",$EXTRA_ENGINES," == *,kokoro,* ]] && echo ON || echo OFF)") || cancelled
  EXTRA_ENGINES="$(echo "$val" | paste -sd, -)"
}

summary_text() {
  cat <<EOF
Container:   $CTID  ($CT_HOSTNAME)
Resources:   $CORES cores, ${RAM} MB RAM, ${SWAP} MB swap, ${DISK} GB disk
Storage:     disk on $STORAGE, template on $TEMPLATE_STORAGE
Network:     $BRIDGE, IPv4 $NET_IP${GATEWAY:+ (gw $GATEWAY)}, IPv6 $IPV6
Ports:       Wyoming $PORT, settings page $([[ "$WEB_PORT" == 0 ]] && echo "off" || echo "$WEB_PORT")
Root login:  $([[ -n "$ROOT_PW" ]] && echo "password" || echo "automatic console login")

Engine:      BlueTTS (blue-onnx $BLUE_VERSION), voices $MODEL_REPO
More:        $([[ -n "$EXTRA_ENGINES" ]] && echo "${EXTRA_ENGINES//,/, } (downloaded too)" || echo "none (can be downloaded later on the settings page)")
Voice:       ${VOICE_HE[$VOICE]:-$VOICE} ($VOICE), speed $SPEED, $STEPS steps, $PRECISION
             (all changeable later on the settings page)
EOF
}

# =============================================================================
#  Settings file (/etc/default/hebrew-tts)
# =============================================================================
write_env_file() {
  {
    echo "# Hebrew TTS server - after editing run: systemctl restart hebrew-tts"
    echo "# Created by hebrew-tts-lxc.sh. The voice settings are on the settings page"
    echo "# (stored in /var/lib/hebrew-tts/settings.json), not here."
    echo
    echo "# Wyoming address Home Assistant connects to"
    echo "HTTS_URI=tcp://0.0.0.0:$PORT"
    echo "# Settings page port (0 = off)"
    echo "HTTS_WEB_PORT=$WEB_PORT"
    echo "HTTS_MODELS=/var/lib/hebrew-tts/bluev3"
    echo "HTTS_SETTINGS=/var/lib/hebrew-tts/settings.json"
    echo
    echo "# CPU threads for the model (default: the container's cores, at most 8)"
    echo "#ORT_NUM_THREADS=4"
    echo "# 1 = log every sentence"
    echo "#HTTS_DEBUG=1"
    echo
    echo "# Never download at start-up: the script downloads and updates the voices"
    echo "HF_HUB_OFFLINE=1"
    echo "XDG_CACHE_HOME=/var/lib/hebrew-tts/cache"
  } >"$1"
}

write_settings_json() {
  cat >"$1" <<EOF
{
  "voice": "$VOICE",
  "speed": $SPEED,
  "steps": $STEPS,
  "precision": "$PRECISION",
  "pause": 0.2,
  "volume": 1.0
}
EOF
}

# =============================================================================
#  Scripts that run inside the container
# =============================================================================
write_inner_lib() {
  cat >"$1" <<'INNER'
#!/usr/bin/env bash
export DEBIAN_FRONTEND=noninteractive PIP_NO_CACHE_DIR=1 PIP_DISABLE_PIP_VERSION_CHECK=1
# The caller's locale (e.g. en_US.UTF-8) may not exist in the container: perl/apt would warn
export LANG=C.UTF-8 LC_ALL=C.UTF-8
# pct exec starts with a minimal PATH that lacks /usr/local/bin
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
RUNTIME_PKGS="ca-certificates curl python3 python3-venv"
APP_DIR=/opt/hebrew-tts
DATA_DIR=/var/lib/hebrew-tts
MODELS=$DATA_DIR/bluev3
ENV_FILE=/etc/default/hebrew-tts
INFO=$APP_DIR/.installed
SVC_USER=hebrew-tts
MODEL_REPO=notmax123/BlueV3-onnx
# Only what the server uses: the model, the voices, the Hebrew pronunciation model and the
# English data (for English words inside Hebrew). Skipped: Yiddish and the other platforms' files.
MODEL_PATTERNS='["onnx/*", "voices/*", "frontend/renikud/*", "frontend/polyg2p_data/*", "frontend/FRONTEND.md"]'

info() { sed -n "s/^$1=//p" "$INFO" 2>/dev/null || true; }

# Runs pip quietly, keeps real errors
quiet() {
  "$@" 2>&1 | { grep -vE '^\s*$|already satisfied|DEPRECATION' || true; }
}

# Creates a Python environment with the server packages in $1
make_venv() { # dir
  python3 -m venv "$1/.venv"
  quiet "$1/.venv/bin/pip" install -q -U pip
  quiet "$1/.venv/bin/pip" install -q "blue-onnx==$BLUE_VERSION" wyoming huggingface_hub
  "$1/.venv/bin/python" -c "import blue_onnx, wyoming" || { echo "ERROR: the Python packages did not install"; exit 3; }
}

# The optional engines' packages (~30 MB; their voices are downloaded separately, only when chosen)
install_extras() { # dir
  quiet "$1/.venv/bin/pip" install -q phonikud-onnx piper-onnx colorlog regex
  quiet "$1/.venv/bin/pip" install -q --no-deps --ignore-requires-python \
    "phonikud==$PHONIKUD_VERSION" "kokoro-onnx==$KOKORO_VERSION"
  "$1/.venv/bin/python" -c "import phonikud, phonikud_onnx, piper_onnx, kokoro_onnx" \
    || echo "WARNING: the packages of the extra engines did not install - BlueTTS works, the others will not"
}

# Downloads or updates optional engines with the server itself (the same code as the settings page).
# Not fatal: BlueTTS keeps working, and the engine can be downloaded again from the page.
fetch_extras() { # dir engines [--installed-only]
  [[ -n "$2" ]] || return 0
  local rc=0 log=/root/hebrew-tts-fetch.log
  echo "==> Extra engines: $2"
  HF_HUB_DISABLE_PROGRESS_BARS=1 HF_HUB_OFFLINE=0 XDG_CACHE_HOME="$DATA_DIR/cache" \
    "$1/.venv/bin/python" "$1/server.py" --models "$MODELS" --fetch "$2" ${3:-} >"$log" 2>&1 || rc=$?
  grep -vE 'HTTP Request|Fetching [0-9]+ files' "$log" | sed 's/^/    /' || true
  rm -f "$log"
  [[ "$rc" == 0 ]] || echo "WARNING: not all extra engines were downloaded - try again from the settings page"
}

blue_installed() { [[ -s "$MODELS/onnx/text_encoder.onnx" ]]; }

# Downloads (or updates) the voice bundle. Unchanged files are not downloaded again.
fetch_models() {
  echo "==> Downloading the voices and the Hebrew pronunciation model (~1.8 GB)"
  mkdir -p "$MODELS"
  local bars=1
  [[ -t 1 ]] || bars=0
  HF_HUB_DISABLE_PROGRESS_BARS=$((1 - bars)) HF_HUB_OFFLINE=0 "$1/.venv/bin/python" - "$MODELS" "$MODEL_SHA" <<PY
import json, sys
from huggingface_hub import snapshot_download
snapshot_download("$MODEL_REPO", revision=sys.argv[2], local_dir=sys.argv[1],
                  allow_patterns=json.loads('$MODEL_PATTERNS'))
PY
  for f in onnx/text_encoder.onnx onnx/vocoder.onnx voices/david.json frontend/renikud/model.onnx; do
    [[ -s "$MODELS/$f" ]] || { echo "ERROR: $f is missing after the download"; exit 6; }
  done
  rm -rf "$MODELS/.cache/huggingface/download"
  echo "    $(du -sh "$MODELS" | cut -f1) of voice files"
}

# The server files were pushed to /root/hebrew-tts-src by the script
install_server_files() { # dir
  install -m 644 /root/hebrew-tts-src/server.py /root/hebrew-tts-src/index.html "$1/"
}

write_info() {
  cat >"$INFO" <<EOF
SERVER_SHA=$SERVER_SHA
BLUE_VERSION=$BLUE_VERSION
MODEL_SHA=$MODEL_SHA
EOF
}

# Waits until the server answers a Wyoming Describe (model loaded)
wait_healthy() { # seconds
  local port i
  port="$(sed -nE 's/^HTTS_URI=tcp:\/\/[^:]+:([0-9]+).*/\1/p' "$ENV_FILE")"
  for ((i = 0; i < $1; i += 3)); do
    if "$APP_DIR/.venv/bin/python" - "${port:-10200}" >/dev/null 2>&1 <<'PY'
import asyncio, sys
from wyoming.client import AsyncTcpClient
from wyoming.info import Describe, Info
async def main():
    async with AsyncTcpClient("127.0.0.1", int(sys.argv[1])) as c:
        await c.write_event(Describe().event())
        ev = await asyncio.wait_for(c.read_event(), 5)
        sys.exit(0 if ev and Info.is_type(ev.type) else 1)
asyncio.run(main())
PY
    then return 0; fi
    sleep 3
  done
  return 1
}

cleanup() {
  echo "==> Removing leftovers"
  rm -rf "$APP_DIR.old" "$APP_DIR.new" /root/.cache/pip /root/.cache/huggingface /root/hebrew-tts-src
  find /tmp -maxdepth 1 -name 'pip-*' -exec rm -rf {} + 2>/dev/null || true
  apt-get -y -qq autoremove >/dev/null
  apt-get -qq clean
  echo "    disk used: $(df -h / | awk 'NR==2 {print $3 " of " $2}')"
}
INNER
}

write_inner_install() {
  cat >"$1" <<'INNER'
#!/usr/bin/env bash
set -Eeuo pipefail
. /root/hebrew-tts-lib.sh

echo "==> Updating the container OS"
apt-get update -qq
apt-get -y -qq -o Dpkg::Options::=--force-confold upgrade >/dev/null

echo "==> Installing Python"
apt-get install -y -qq --no-install-recommends $RUNTIME_PKGS >/dev/null

echo "==> Creating the service user ($SVC_USER)"
id "$SVC_USER" >/dev/null 2>&1 || useradd --system --home-dir "$DATA_DIR" --shell /usr/sbin/nologin "$SVC_USER"

echo "==> Installing BlueTTS (blue-onnx $BLUE_VERSION) and the server"
mkdir -p "$APP_DIR" "$DATA_DIR/cache"
make_venv "$APP_DIR"
install_extras "$APP_DIR"
install_server_files "$APP_DIR"
fetch_models "$APP_DIR"
fetch_extras "$APP_DIR" "${EXTRA_ENGINES:-}"
[[ -f "$DATA_DIR/settings.json" ]] || install -m 644 /root/hebrew-tts-src/settings.json "$DATA_DIR/settings.json"
chown -R "$SVC_USER:$SVC_USER" "$DATA_DIR"
write_info

echo "==> Creating the hebrew-tts service"
cat >/etc/systemd/system/hebrew-tts.service <<'EOF'
[Unit]
Description=Hebrew text-to-speech (BlueTTS, Wyoming + settings page)
After=network-online.target
Wants=network-online.target

[Service]
Type=exec
User=hebrew-tts
Group=hebrew-tts
EnvironmentFile=-/etc/default/hebrew-tts
ExecStart=/opt/hebrew-tts/.venv/bin/python /opt/hebrew-tts/server.py
# Also after a precision change on the settings page (the server exits to load the other model)
Restart=always
RestartSec=2
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q --now hebrew-tts
echo "==> Waiting for the model to load"
wait_healthy 180 || { echo "ERROR: the server did not start"; journalctl -u hebrew-tts -n 30 --no-pager; exit 4; }

if [[ "${AUTOLOGIN:-0}" == "1" ]]; then
  echo "==> Enabling automatic login on the Proxmox console"
  mkdir -p /etc/systemd/system/container-getty@1.service.d
  cat >/etc/systemd/system/container-getty@1.service.d/override.conf <<'EOF'
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin root --noclear --keep-baud tty%I 115200,38400,9600 $TERM
EOF
  systemctl daemon-reload
  systemctl restart container-getty@1.service || true
fi

cleanup
INNER
}

write_inner_update() {
  cat >"$1" <<'INNER'
#!/usr/bin/env bash
set -Eeuo pipefail
. /root/hebrew-tts-lib.sh
OLD_BLUE="$(info BLUE_VERSION)"
OLD_MODEL="$(info MODEL_SHA)"

dpkg -s python3-venv >/dev/null 2>&1 || {
  echo "==> Installing missing packages"
  apt-get update -qq; apt-get install -y -qq --no-install-recommends $RUNTIME_PKGS >/dev/null; }

# A new environment is prepared next to the running one (the voice keeps working meanwhile)
rm -rf "$APP_DIR.new"; mkdir -p "$APP_DIR.new"
if [[ "${FORCE:-0}" == "1" || "$OLD_BLUE" != "$BLUE_VERSION" ]]; then
  echo "==> Installing blue-onnx $BLUE_VERSION"
  make_venv "$APP_DIR.new"
else
  echo "==> blue-onnx $BLUE_VERSION is unchanged"
  cp -a "$APP_DIR/.venv" "$APP_DIR.new/.venv"
fi
echo "==> Packages of the extra engines"
install_extras "$APP_DIR.new"
install_server_files "$APP_DIR.new"

echo "==> Replacing the server"
systemctl stop hebrew-tts
if ! blue_installed; then
  echo "==> BlueTTS was deleted on the settings page - not downloading it again"
elif [[ "${FORCE:-0}" == "1" || "$OLD_MODEL" != "$MODEL_SHA" ]]; then
  fetch_models "$APP_DIR.new"
else
  echo "==> The voices are unchanged"
fi
# Only the engines that are installed; unchanged files are not downloaded again
fetch_extras "$APP_DIR.new" "phonikud,kokoro" --installed-only
chown -R "$SVC_USER:$SVC_USER" "$DATA_DIR"
rm -rf "$APP_DIR.old"; mv "$APP_DIR" "$APP_DIR.old"; mv "$APP_DIR.new" "$APP_DIR"
write_info
systemctl start hebrew-tts
if wait_healthy 180; then
  echo "    server is running"
else
  echo "ERROR: the new version did not start - restoring the previous one"
  journalctl -u hebrew-tts -n 20 --no-pager || true
  systemctl stop hebrew-tts || true
  rm -rf "$APP_DIR"; mv "$APP_DIR.old" "$APP_DIR"
  systemctl start hebrew-tts
  exit 5
fi

cleanup
INNER
}

# =============================================================================
#  Install
# =============================================================================
wait_for_network() {
  local _
  for _ in $(seq 1 30); do
    if pct exec "$CTID" -- getent hosts pypi.org >/dev/null 2>&1; then return 0; fi
    sleep 2
  done
  return 1
}

push_inner() { # name writer-function
  local tmp
  tmp="$(mktemp)"
  "$2" "$tmp"
  pct push "$CTID" "$tmp" "/root/$1"
  rm -f "$tmp"
}

push_server_files() {
  local f
  pct exec "$CTID" -- mkdir -p /root/hebrew-tts-src
  for f in $SERVER_FILES; do pct push "$CTID" "$SRC_DIR/$f" "/root/hebrew-tts-src/$f"; done
}

inner_env() { # common variables for the inner scripts
  echo BLUE_VERSION="$BLUE_VERSION" MODEL_SHA="$MODEL_SHA" SERVER_SHA="$SERVER_SHA" \
    PHONIKUD_VERSION="$PHONIKUD_VERSION" KOKORO_VERSION="$KOKORO_VERSION"
}

do_install() {
  local template net0 tmp ip
  local pw_args=()

  if pct status "$CTID" >/dev/null 2>&1 || qm status "$CTID" >/dev/null 2>&1; then
    die "ID $CTID is already in use"
  fi
  if [[ "$NET_IP" != "dhcp" && -z "$GATEWAY" ]]; then die "A static IP needs GATEWAY as well"; fi
  check_voice_settings
  check_engines

  echo
  echo -e "${GN}Installing $APP in container $CTID${CL}"
  echo

  msg "Looking for the Ubuntu 26.04 template"
  pveam update >/dev/null || true
  template="$(pveam available --section system | awk '{print $2}' \
    | grep -E '^ubuntu-26\.04-standard_.*_amd64\.tar\.zst$' | sort -V | tail -1)"
  [[ -n "$template" ]] || die "Ubuntu 26.04 template not found (pveam available --section system)"
  if pveam list "$TEMPLATE_STORAGE" | grep -q "$template"; then
    ok "Template already present: $template"
  else
    msg "Downloading template: $template"
    pveam download "$TEMPLATE_STORAGE" "$template" >/dev/null
    ok "Template downloaded"
  fi

  msg "Creating container $CTID"
  net0="name=eth0,bridge=${BRIDGE},ip=${NET_IP}"
  [[ "$NET_IP" != "dhcp" ]] && net0+=",gw=${GATEWAY}"
  case "$IPV6" in auto) net0+=",ip6=auto" ;; dhcp) net0+=",ip6=dhcp" ;; esac
  [[ -n "$ROOT_PW" ]] && pw_args=(--password "$ROOT_PW")
  pct create "$CTID" "${TEMPLATE_STORAGE}:vztmpl/${template}" \
    --hostname "$CT_HOSTNAME" \
    --cores "$CORES" --memory "$RAM" --swap "$SWAP" \
    --rootfs "${STORAGE}:${DISK}" \
    --net0 "$net0" \
    --unprivileged 1 \
    --features nesting=1 \
    --onboot 1 \
    --ostype ubuntu \
    --timezone host \
    --tags "ai;tts;hebrew" \
    --description "Hebrew text-to-speech (BlueTTS, Wyoming) - hebrew-tts-lxc.sh" \
    "${pw_args[@]}" >/dev/null
  ok "Container created (unprivileged LXC)"

  pct start "$CTID"
  wait_for_network || die "The container has no internet/DNS after 60 seconds"
  ok "Container is running and online"

  tmp="$(mktemp)"
  write_env_file "$tmp"
  pct push "$CTID" "$tmp" /etc/default/hebrew-tts
  push_server_files
  write_settings_json "$tmp"
  pct push "$CTID" "$tmp" /root/hebrew-tts-src/settings.json
  rm -f "$tmp"
  push_inner hebrew-tts-lib.sh write_inner_lib
  push_inner hebrew-tts-install.sh write_inner_install

  msg "Installing inside the container (~5 minutes, mostly the 1.8 GB download)"
  # shellcheck disable=SC2046
  pct exec "$CTID" -- env $(inner_env) \
    AUTOLOGIN="$([[ -z "$ROOT_PW" ]] && echo 1 || echo 0)" EXTRA_ENGINES="$EXTRA_ENGINES" \
    bash /root/hebrew-tts-install.sh
  pct exec "$CTID" -- rm -f /root/hebrew-tts-install.sh /root/hebrew-tts-lib.sh
  ok "Installation finished"

  ip="$(pct exec "$CTID" -- hostname -I | awk '{print $1}')"
  cat <<EOF

${GN}Done.${CL}
  Container:      $CTID ($CT_HOSTNAME)
  Wyoming:        ${BL}${ip}:${PORT}${CL}
  Settings page:  $([[ "$WEB_PORT" == 0 ]] && echo "off" || echo "${BL}http://${ip}:${WEB_PORT}${CL}")
  Log:            pct exec $CTID -- journalctl -u hebrew-tts -f

Home Assistant: Settings > Devices & services > Add integration > Wyoming Protocol
                Host: ${ip}   Port: ${PORT}
Then: Settings > Voice assistants > your assistant > Text-to-speech: hebrew-tts,
      language Hebrew, voice "ברירת מחדל" (= the voice chosen on the settings page)
EOF
}

# =============================================================================
#  Update
# =============================================================================
installed_info() { # key
  pct exec "$CTID" -- sed -n "s/^$1=//p" /opt/hebrew-tts/.installed 2>/dev/null || true
}

require_tts_ct() {
  pct status "$CTID" 2>/dev/null | grep -q running || die "Container $CTID does not exist or is not running"
  pct exec "$CTID" -- test -f /opt/hebrew-tts/.installed || die "Hebrew TTS was not found in container $CTID"
}

check_update_target() {
  require_tts_ct
  msg "Checking versions"
  CUR_BLUE="$(installed_info BLUE_VERSION)"
  CUR_MODEL="$(installed_info MODEL_SHA)"
  CUR_SERVER="$(installed_info SERVER_SHA)"
  resolve_versions
  echo "    blue-onnx: installed ${CUR_BLUE:-unknown}   latest $BLUE_VERSION"
  echo "    voices:    installed ${CUR_MODEL:0:10}   latest ${MODEL_SHA:0:10}"
  echo "    server:    installed ${CUR_SERVER:-unknown}   latest $SERVER_SHA"
}

up_to_date() { [[ "$CUR_BLUE" == "$BLUE_VERSION" && "$CUR_MODEL" == "$MODEL_SHA" && "$CUR_SERVER" == "$SERVER_SHA" ]]; }

update_menu() {
  pick_container "Update Hebrew TTS"
  check_update_target
  if up_to_date; then
    wt --title "Already up to date" --defaultno --yesno \
      "\nEverything is already at the latest version.\n\nReinstall anyway?" 11 64 \
      || { clear; ok "Nothing to do - up to date"; exit 0; }
    FORCE=1
  fi
  wt --title "Confirm" --yesno \
    "\nUpdate Hebrew TTS in container $CTID?\n\n  blue-onnx: ${CUR_BLUE:-?} -> $BLUE_VERSION\n  voices:    ${CUR_MODEL:0:10} -> ${MODEL_SHA:0:10}\n  server:    ${CUR_SERVER:-?} -> $SERVER_SHA\n\nThe settings are kept. The previous server is restored\nautomatically if the new one does not start." 17 70 || cancelled
  clear
  do_update
}

do_update() {
  echo
  echo -e "${GN}Updating $APP in container $CTID${CL}"
  push_server_files
  push_inner hebrew-tts-lib.sh write_inner_lib
  push_inner hebrew-tts-update.sh write_inner_update
  # shellcheck disable=SC2046
  pct exec "$CTID" -- env $(inner_env) FORCE="${FORCE:-0}" bash /root/hebrew-tts-update.sh
  pct exec "$CTID" -- rm -f /root/hebrew-tts-update.sh /root/hebrew-tts-lib.sh
  ok "Update finished"
}

# =============================================================================
#  Main
# =============================================================================
main() {
  precheck
  default_storages

  case "${1:-}" in
    # Non-interactive update:  bash hebrew-tts-lxc.sh update <CTID>   (FORCE=1 to reinstall)
    update)
      CTID="${2:-}"
      [[ -n "$CTID" ]] || die "Usage: bash hebrew-tts-lxc.sh update <CTID>"
      check_update_target
      if up_to_date && [[ "${FORCE:-0}" != "1" ]]; then ok "Nothing to do - up to date (FORCE=1 to reinstall)"; exit 0; fi
      do_update
      exit 0
      ;;
  esac

  if [[ "$YES" == "1" ]]; then MODE="default"; else main_menu; fi

  case "$MODE" in
    update) update_menu ;;
    default | advanced)
      msg "Reading the latest versions"
      resolve_versions
      [[ -n "$CTID" ]] || CTID="$(pvesh get /cluster/nextid)"
      if [[ "$MODE" == "advanced" ]]; then advanced_settings; fi
      if [[ "$YES" != "1" ]]; then
        wt --title "Ready to install" --yesno "$(summary_text)\n\nStart the installation?" 22 78 || cancelled
        clear
      fi
      do_install
      ;;
  esac
}

main "$@"
