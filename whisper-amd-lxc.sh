#!/usr/bin/env bash
# =============================================================================
#  Whisper speech-to-text LXC for AMD integrated GPUs (Radeon 780M and similar)
#  via Vulkan, for Proxmox VE and Home Assistant (Wyoming protocol)
#
#  Install, update or change the model - run on the Proxmox host shell, as root:
#    bash -c "$(curl -fsSL https://raw.githubusercontent.com/start-life/Home-Assistant/main/whisper-amd-lxc.sh)"
#
#  Installs wyoming-vulkan-whisper (MIT, github.com/frauhottelmann/wyoming-vulkan-whisper),
#  a Wyoming server on whisper.cpp built with GGML_VULKAN=1, without Docker.
#  Default model: ivrit-ai Hebrew Whisper large-v3-turbo (Apache-2.0), converted to 8 bit.
#  Plus a settings page (whisper-web/ in this repository): status, try a recording, switch / download /
#  delete models, beam size. Both run as the unprivileged user "whisper" inside the container.
#  Same structure as ollama-amd-lxc.sh in this repository.
# =============================================================================
set -Eeuo pipefail

APP="Whisper"
BACKTITLE="Proxmox VE - Whisper LXC for AMD iGPU (Vulkan)"
SERVER_REPO="https://github.com/frauhottelmann/wyoming-vulkan-whisper"
SERVER_RAW="https://raw.githubusercontent.com/frauhottelmann/wyoming-vulkan-whisper"
IVRIT_URL="https://huggingface.co/ivrit-ai/whisper-large-v3-turbo-ggml/resolve/main/ggml-model.bin"
WCPP_MODELS="https://huggingface.co/ggerganov/whisper.cpp/resolve/main"
REPO_RAW="https://raw.githubusercontent.com/start-life/Home-Assistant/main"
WEB_FILES="server.py index.html"
# Used when the versions cannot be read from the server's Dockerfile.vulkan
FALLBACK_PYWHISPERCPP="1.5.1"
FALLBACK_WHISPER_CPP="1.9.5"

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
onoff() { [[ "$1" == "1" ]] && echo ON || echo OFF; }
radio() { [[ "$1" == "$2" ]] && echo ON || echo OFF; }

# ---------- defaults (any of them can be preset as an environment variable) ----------
LANGUAGE_GIVEN="${LANGUAGE:+1}"        # remembers whether LANGUAGE was passed (for "model")
CTID="${CTID:-}"
CT_HOSTNAME="${CT_HOSTNAME:-whisper}"
CORES="${CORES:-4}"
RAM="${RAM:-4096}"                     # MB - a limit, not a reservation (see the guide)
SWAP="${SWAP:-512}"                    # MB
DISK="${DISK:-12}"                     # GB
STORAGE="${STORAGE:-}"                 # empty = auto (local-lvm if present)
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-}"  # empty = auto (local if present)
BRIDGE="${BRIDGE:-vmbr0}"
NET_IP="${NET_IP:-dhcp}"               # dhcp or e.g. 192.168.8.51/24
GATEWAY="${GATEWAY:-}"                 # required with a static IP
IPV6="${IPV6:-auto}"                   # auto | dhcp | none
ROOT_PW="${ROOT_PW:-}"                 # empty = automatic login on the Proxmox console
PORT="${PORT:-10300}"                  # Wyoming port
WEB_PORT="${WEB_PORT:-10301}"          # settings page; 0 = no page
WEB_SRC="${WEB_SRC:-}"                 # local folder with the page files (testing); empty = GitHub
# Speech-to-text settings - asked in the menu
MODEL="${MODEL:-ivrit-q8_0}"           # ivrit-q8_0|ivrit-q5_0|ivrit-f16 | turbo-q8_0|turbo-q5_0|turbo-f16 | whisper.cpp name | owner/repo/file.bin | https://...bin
MODEL_QUANT="${MODEL_QUANT:-none}"     # for other models: none | q8_0 | q5_0
LANGUAGE="${LANGUAGE:-he}"             # he, en, ... or auto
BEAM_SIZE="${BEAM_SIZE:-2}"
OPT_REMOVE_BUILD="${OPT_REMOVE_BUILD:-1}"
HASS_API="${HASS_API:-}"               # e.g. http://192.168.8.171:8123/api  (empty = no name biasing)
HASS_TOKEN="${HASS_TOKEN:-}"           # Home Assistant long-lived access token
DELETE_OLD="${DELETE_OLD:-1}"          # change model: delete the previous model file
YES="${YES:-0}"                        # 1 = no menus: install with defaults / env values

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

# Finds the render node of the AMD GPU (usually /dev/dri/renderD128)
find_render_node() {
  RENDER_NODE=""
  local r
  for r in /sys/class/drm/renderD*; do
    [[ -e "$r/device/driver" ]] || continue
    if [[ "$(basename "$(readlink -f "$r/device/driver")")" == "amdgpu" ]]; then
      RENDER_NODE="/dev/dri/$(basename "$r")"
      GPU_NAME="$(lspci -s "$(basename "$(readlink -f "$r/device")")" 2>/dev/null \
        | sed -E 's/^[^ ]+ [^:]+: //; s/ \(rev [^)]*\)$//' || true)"
      return 0
    fi
  done
  die "No AMD GPU with the amdgpu driver was found on this host"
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

# =============================================================================
#  Versions (server release + the whisper.cpp it is built with)
# =============================================================================
# Latest server release tag, e.g. v0.2.0, from the GitHub redirect (no API). Empty on failure.
latest_tag() {
  local url
  url="$(curl -fsSLI --max-time 20 -o /dev/null -w '%{url_effective}' "$SERVER_REPO/releases/latest" 2>/dev/null || true)"
  url="${url##*/}"
  [[ "$url" =~ ^v?[0-9]+\.[0-9]+ ]] && echo "$url" || true
}

# Reads the pywhispercpp / whisper.cpp versions the release pins in Dockerfile.vulkan
pinned_versions() { # tag
  local df
  df="$(curl -fsSL --max-time 20 "$SERVER_RAW/$1/Dockerfile.vulkan" 2>/dev/null || true)"
  PYWHISPERCPP_VERSION="$(sed -nE 's/^ARG PYWHISPERCPP_VERSION=([0-9.]+).*/\1/p' <<<"$df" | head -1)"
  WHISPER_CPP_VERSION="$(sed -nE 's/^ARG WHISPER_CPP_VERSION=([0-9.]+).*/\1/p' <<<"$df" | head -1)"
  PYWHISPERCPP_VERSION="${PYWHISPERCPP_VERSION:-$FALLBACK_PYWHISPERCPP}"
  WHISPER_CPP_VERSION="${WHISPER_CPP_VERSION:-$FALLBACK_WHISPER_CPP}"
}

resolve_versions() {
  SERVER_TAG="$(latest_tag)"
  [[ -n "$SERVER_TAG" ]] || die "Could not read the latest wyoming-vulkan-whisper release from GitHub"
  pinned_versions "$SERVER_TAG"
  fetch_web_files
}

# The settings page (whisper-web/ in this repository) -> $WEB_TMP, and WEB_SHA (one hash of both files)
fetch_web_files() {
  local f
  WEB_TMP="$(mktemp -d)"
  for f in $WEB_FILES; do
    if [[ -n "$WEB_SRC" ]]; then
      cp "$WEB_SRC/$f" "$WEB_TMP/$f" || die "$WEB_SRC/$f not found"
    else
      curl -fsSL --max-time 30 "$REPO_RAW/whisper-web/$f" -o "$WEB_TMP/$f" || die "Could not download whisper-web/$f from GitHub"
    fi
  done
  grep -q 'def make_handler' "$WEB_TMP/server.py" || die "whisper-web/server.py does not look right"
  WEB_SHA="$(cd "$WEB_TMP" && cat $WEB_FILES | sha256sum | cut -c1-12)"
}

push_web_files() {
  local f
  pct exec "$CTID" -- mkdir -p /root/whisper-web-src
  for f in $WEB_FILES; do pct push "$CTID" "$WEB_TMP/$f" "/root/whisper-web-src/$f"; done
}

# =============================================================================
#  Models - only whisper.cpp ggml files work (checked here and again after download)
# =============================================================================
# MODEL (+ MODEL_QUANT) -> SRC_URL, BASE_NAME (file name without .bin), QUANT.
# Returns 1 and sets MODEL_ERROR when MODEL cannot be a whisper.cpp model.
model_source() {
  local m="$MODEL" f
  MODEL_ERROR=""; QUANT=""; SRC_URL=""; BASE_NAME=""
  case "$m" in
    ivrit-q8_0 | ivrit-q5_0) SRC_URL="$IVRIT_URL"; BASE_NAME="ivrit-large-v3-turbo"; QUANT="${m#ivrit-}"; return 0 ;;
    ivrit-f16) SRC_URL="$IVRIT_URL"; BASE_NAME="ivrit-large-v3-turbo"; return 0 ;;
    # The regular (multilingual) Whisper large-v3-turbo - whisper.cpp publishes all three sizes
    turbo-q8_0 | turbo-q5_0) BASE_NAME="large-v3-turbo-${m#turbo-}"; SRC_URL="$WCPP_MODELS/ggml-$BASE_NAME.bin"; return 0 ;;
    turbo-f16) BASE_NAME="large-v3-turbo"; SRC_URL="$WCPP_MODELS/ggml-$BASE_NAME.bin"; return 0 ;;
  esac
  if [[ "$m" =~ ^(tiny|base|small|medium|large-v1|large-v2|large-v3|large-v3-turbo)(\.en)?(-q5_0|-q5_1|-q8_0)?$ ]]; then
    SRC_URL="$WCPP_MODELS/ggml-$m.bin"; BASE_NAME="$m"
  elif [[ "$m" =~ ^https://[^[:space:]]+\.bin$ ]]; then
    SRC_URL="$m"; f="${m##*/}"; BASE_NAME="${f%.bin}"
  elif [[ "$m" =~ ^([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/([A-Za-z0-9_./-]+\.bin)$ ]]; then
    SRC_URL="https://huggingface.co/${BASH_REMATCH[1]}/${BASH_REMATCH[2]}/resolve/main/${BASH_REMATCH[3]}"
    f="${BASH_REMATCH[3]##*/}"; BASE_NAME="${BASH_REMATCH[1]}--${BASH_REMATCH[2]}--${f%.bin}"
  else
    MODEL_ERROR="'$m' is not a whisper.cpp model."
    case "${m,,}" in
      *ct2* | *ctranslate* | *faster-whisper*)
        MODEL_ERROR+="\n\nThis looks like a CTranslate2 (faster-whisper) model. That format runs only on the CPU or NVIDIA; this server needs the ggml version of the model (often a repository ending in -ggml)." ;;
      *.gguf)
        MODEL_ERROR+="\n\nGGUF is the format of llama.cpp / Ollama language models. Whisper models for whisper.cpp are ggml .bin files." ;;
      *.safetensors | *.pt | *.onnx)
        MODEL_ERROR+="\n\nThat is a PyTorch / transformers / ONNX file. whisper.cpp needs a ggml .bin conversion of the model." ;;
      */*)
        MODEL_ERROR+="\n\nFor a HuggingFace model give the file, not only the repository:\n  owner/repo/file.bin   e.g. ivrit-ai/whisper-large-v3-ggml/ggml-model.bin" ;;
    esac
    MODEL_ERROR+="\n\nAccepted:\n  - a whisper.cpp name: tiny, base, small, medium, large-v3, large-v3-turbo\n    (+ .en for English-only, + -q5_0 / -q8_0 for quantized)\n  - owner/repo/file.bin on HuggingFace\n  - https://.../file.bin"
    return 1
  fi
  BASE_NAME="${BASE_NAME//[^A-Za-z0-9._-]/_}"
  if [[ "$MODEL_QUANT" == q8_0 || "$MODEL_QUANT" == q5_0 ]] && ! [[ "$BASE_NAME" =~ -q[0-9]_[0-9]$ ]]; then
    QUANT="$MODEL_QUANT"
  fi
}

# Checks that the model file exists online before anything is changed
model_online() {
  curl -fsIL --max-time 30 -o /dev/null "$SRC_URL" 2>/dev/null && return 0
  MODEL_ERROR="The model file was not found:\n  $SRC_URL\n\nCheck the name (it is case-sensitive)."
  return 1
}

# English-only (.en) models only accept English
fix_language_for_model() {
  if [[ "$MODEL" == ivrit-* ]]; then LANGUAGE="he"; fi
  if [[ "$MODEL" =~ \.en(-q[0-9]_[0-9])?$|\.en\.bin$ ]]; then LANGUAGE="en"; fi
}

check_model_or_die() {
  model_source || die "$(echo -e "$MODEL_ERROR")"
  model_online || die "$(echo -e "$MODEL_ERROR")"
}

# =============================================================================
#  Menus
# =============================================================================
main_menu() {
  local choice
  choice=$(wt --title "$APP LXC" --menu \
    "\nGPU: ${GPU_NAME:-AMD}\nRender node: ${RENDER_NODE}\n\nWhat would you like to do?" 19 74 5 \
    "1" "Install - default settings" \
    "2" "Install - advanced settings" \
    "3" "Update Whisper in an existing container" \
    "4" "Change the model in an existing container" \
    "5" "Exit") || cancelled
  case "$choice" in
    1) MODE="default" ;;
    2) MODE="advanced" ;;
    3) MODE="update" ;;
    4) MODE="model" ;;
    *) cancelled ;;
  esac
}

ask_number() { # varname title prompt minimum
  local __var="$1" title="$2" prompt="$3" min="$4" val
  while true; do
    val=$(wt --title "$title" --inputbox "\n$prompt" 12 72 "${!__var}") || cancelled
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
  CTID=$(wt --title "$1" --menu "\nChoose the Whisper container:" 18 70 8 "${items[@]}") || cancelled
}

advanced_settings() {
  local val items=() b pw2

  # Container ID
  while true; do
    ask_number CTID "Container ID" "Container ID (must not be in use):" 100
    if pct status "$CTID" >/dev/null 2>&1 || qm status "$CTID" >/dev/null 2>&1; then
      wt --title "ID in use" --msgbox "ID $CTID is already used by a container or VM." 8 60 || true
    else
      break
    fi
  done

  # Hostname
  while true; do
    val=$(wt --title "Hostname" --inputbox "\nContainer hostname (letters, digits, dash):" 11 70 "$CT_HOSTNAME") || cancelled
    if [[ "$val" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]; then CT_HOSTNAME="$val"; break; fi
    wt --title "Invalid hostname" --msgbox "Use only letters, digits and dashes." 8 60 || true
  done

  ask_number CORES "CPU cores" "Number of CPU cores.\nUsed mainly to compile whisper.cpp during the installation;\nspeech recognition itself runs on the GPU. Default: 4" 1
  ask_number RAM "Memory" "RAM limit in MB. This is a ceiling, not a reservation.\nCompiling whisper.cpp needs about 2-3 GB once; afterwards the\nserver uses ~200 MB (the model lives in GPU memory). Default: 4096" 2048
  ask_number SWAP "Swap" "Swap in MB:" 0
  ask_number DISK "Disk size" "Disk size in GB.\nSystem + server ~2.5 GB, build tools ~0.5 GB (removable),\nHebrew model 0.6-1.6 GB, 3.2 GB more while a model downloads. Default: 12" 8

  pick_storage rootdir STORAGE "Container disk storage"
  pick_storage vztmpl TEMPLATE_STORAGE "Template storage"

  # Bridge
  items=()
  for b in $(ip -br link 2>/dev/null | awk '$1 ~ /^vmbr/ {print $1}'); do items+=("$b" "Linux bridge"); done
  (( ${#items[@]} > 0 )) || die "No vmbr bridge found"
  BRIDGE=$(wt --title "Network bridge" --default-item "$BRIDGE" --menu "\nChoose the network bridge:" 14 60 4 "${items[@]}") || cancelled

  # IPv4
  val=$(wt --title "IPv4" --menu "\nHow should the container get its IPv4 address?\n\nHome Assistant connects to a fixed address: use a static address,\nor DHCP with a reservation in the router." 16 74 2 \
    "dhcp" "Automatic (DHCP from the router)" \
    "static" "Static address") || cancelled
  if [[ "$val" == "static" ]]; then
    while true; do
      NET_IP=$(wt --title "Static IP" --inputbox "\nIP address with prefix, e.g. 192.168.8.51/24:" 11 70 "$([[ "$NET_IP" != "dhcp" ]] && echo "$NET_IP")") || cancelled
      [[ "$NET_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] && break
      wt --title "Invalid address" --msgbox "Format: 192.168.8.51/24" 8 50 || true
    done
    while true; do
      GATEWAY=$(wt --title "Gateway" --inputbox "\nGateway (your router), e.g. 192.168.8.1:" 11 70 "$GATEWAY") || cancelled
      [[ "$GATEWAY" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && break
      wt --title "Invalid address" --msgbox "Format: 192.168.8.1" 8 50 || true
    done
  else
    NET_IP="dhcp"; GATEWAY=""
  fi

  # IPv6
  IPV6=$(wt --title "IPv6" --default-item "$IPV6" --menu "\nIPv6 configuration:" 14 60 3 \
    "auto" "SLAAC" \
    "dhcp" "DHCPv6" \
    "none" "No IPv6") || cancelled

  ask_number PORT "Wyoming port" "TCP port Home Assistant connects to. Default: 10300" 1
  ask_number WEB_PORT "Settings page port" "Port of the settings page in the browser (status, try a\nrecording, models, beam). 0 = no settings page.\nA password for changes can be set on the page. Default: 10301" 0

  # Root password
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
}

model_help() {
  wt --title "Models - read first" --scrolltext --msgbox "$(cat <<'EOF'
Measured on a Radeon 780M (Vulkan) with 20 Hebrew recordings
(0.8-5 s each). "Errors" = word error rate, "time" = from the end of
speech to the text. GPU memory includes the working buffers.

HEBREW (ivrit-ai fine-tune of Whisper large-v3-turbo)
  ivrit-q8_0  8-bit   [recommended]  errors 7.1%  time 0.77 s  ~1.1 GB
  ivrit-f16   original 16-bit        errors 7.1%  time 1.10 s  ~1.9 GB
  ivrit-q5_0  5-bit                  errors 8.3%  time 0.72 s  ~0.85 GB
  For comparison, the Home Assistant Whisper add-on ("medium" model
  on the CPU): errors 16.0%, time 8.2 s, 3.3 GB RAM.

  8 bit gave exactly the same text as the original and is 30% faster,
  because an integrated GPU is limited by memory speed. The model is
  downloaded once (1.6 GB) and converted inside the container in a few
  seconds. The GPU memory is shared with Ollama (3 GB set in the BIOS,
  more is borrowed from RAM when needed), so a smaller model leaves
  more room for the language model.

WHISPER TURBO (the regular OpenAI large-v3-turbo, 99 languages)
  turbo-q8_0  8-bit                  errors 13.5%  time 0.77 s  ~1.1 GB
  turbo-f16   original 16-bit        errors 14.1%  time 0.90 s  ~1.9 GB
  turbo-q5_0  5-bit                  errors 13.5%  time 0.72 s  ~0.85 GB
  (Hebrew, same recordings.) The same architecture as the Hebrew
  model - same speed and memory - but about twice the errors in
  Hebrew. Choose it for other languages or mixed households. It can
  detect the language by itself ('auto'). whisper.cpp publishes all
  three sizes ready-made, so nothing is converted.

OTHER MODELS
  Only whisper.cpp "ggml" .bin files work:
   - whisper.cpp names: tiny, base, small, medium, large-v3,
     large-v3-turbo; + .en = English only; + -q5_0 / -q8_0 = quantized
   - owner/repo/file.bin on HuggingFace (e.g. a "-ggml" repository)
   - https://.../file.bin
  NOT supported: CTranslate2 / faster-whisper (CT2), GGUF (that is
  for llama.cpp / Ollama), safetensors / PyTorch / ONNX.
  The script checks the name before anything changes, and the file
  header after the download. A 16-bit model can be converted to
  q8_0 or q5_0 here.

  The ivrit-ai models must be told the language (he): the Hebrew
  training removed their language detection.
EOF
)" 24 78 || true
}

# Model + language, used by the installer and by "Change model"
choose_model() {
  local cur val
  model_help
  case "$MODEL" in ivrit-q8_0 | ivrit-q5_0 | ivrit-f16 | turbo-q8_0 | turbo-q5_0 | turbo-f16) cur="$MODEL" ;; *) cur="other" ;; esac
  val=$(wt --title "Model" --radiolist "\nSpace = select, Enter = continue" 18 78 7 \
    "ivrit-q8_0" "Hebrew, 8-bit: 7.1% errors, 0.77 s, ~1.1 GB GPU" "$(radio "$cur" ivrit-q8_0)" \
    "ivrit-f16"  "Hebrew, original: 7.1% errors, 1.10 s, ~1.9 GB GPU" "$(radio "$cur" ivrit-f16)" \
    "ivrit-q5_0" "Hebrew, 5-bit: 8.3% errors, 0.72 s, ~0.85 GB GPU" "$(radio "$cur" ivrit-q5_0)" \
    "turbo-q8_0" "All languages, 8-bit: Hebrew 13.5% errors, 0.77 s" "$(radio "$cur" turbo-q8_0)" \
    "turbo-f16"  "All languages, original: Hebrew 14.1% errors, 0.90 s" "$(radio "$cur" turbo-f16)" \
    "turbo-q5_0" "All languages, 5-bit: Hebrew 13.5% errors, 0.72 s" "$(radio "$cur" turbo-q5_0)" \
    "other"      "Another whisper.cpp model" "$(radio "$cur" other)") || cancelled

  if [[ "$val" != "other" ]]; then
    MODEL="$val"; MODEL_QUANT="none"
  else
    [[ "$cur" == other ]] || MODEL="large-v3-turbo-q8_0"
    while true; do
      val=$(wt --title "Other model" --inputbox "\nwhisper.cpp model name, owner/repo/file.bin on HuggingFace,\nor https://.../file.bin\n\nExamples: large-v3-turbo-q8_0   medium-q8_0   small.en" 14 76 "$MODEL") || cancelled
      MODEL="${val// /}"
      MODEL_QUANT="none"
      if ! model_source; then
        wt --title "Not a whisper.cpp model" --scrolltext --msgbox "$(echo -e "$MODEL_ERROR")" 20 78 || true
        continue
      fi
      if ! model_online; then
        wt --title "Model not found" --msgbox "$(echo -e "$MODEL_ERROR")" 13 78 || true
        continue
      fi
      break
    done
    if ! [[ "$BASE_NAME" =~ -q[0-9]_[0-9]$ ]]; then
      MODEL_QUANT=$(wt --title "Convert the model?" --radiolist "$(cat <<'EOF'

A 16-bit model can be converted to a smaller one after the download.
For the Hebrew model 8 bit gave the same text, 30% faster, with
40% less GPU memory. An already quantized file is kept as it is.
EOF
)" 15 76 3 \
        "none" "Keep as downloaded" ON \
        "q8_0" "8-bit (recommended for large models)" OFF \
        "q5_0" "5-bit (smallest, slightly less accurate)" OFF) || cancelled
    fi
  fi

  # Language
  fix_language_for_model
  if [[ "$MODEL" != ivrit-* && ! "$MODEL" =~ \.en ]]; then
    while true; do
      val=$(wt --title "Language" --inputbox "\nLanguage code (he, en, ar, ru ...) or 'auto' for detection:" 11 72 "$LANGUAGE") || cancelled
      val="${val// /}"
      [[ "$val" =~ ^[a-z]{2,3}$|^auto$ ]] && { LANGUAGE="$val"; break; }
      wt --title "Invalid language" --msgbox "Use a 2-3 letter code such as he, or auto." 8 60 || true
    done
  fi
  model_source
}

whisper_settings() {
  local val sel item

  choose_model

  # Beam size
  val=$(wt --title "Beam size" --radiolist "$(cat <<'EOF'

How many candidate sentences Whisper compares
(measured with the Hebrew model):
EOF
)" 15 72 3 \
    "1" "Fastest: 7.1% errors, 1.10 s" "$(radio "$BEAM_SIZE" 1)" \
    "2" "Recommended: 7.1% errors, 1.13 s, more robust" "$(radio "$BEAM_SIZE" 2)" \
    "5" "whisper.cpp default: 7.7% errors, 1.24 s" "$(radio "$BEAM_SIZE" 5)") || cancelled
  BEAM_SIZE="$val"

  # Build tools
  sel=$(wt --title "Optional" --checklist "$(cat <<'EOF'

whisper.cpp is compiled inside the container. Afterwards the compiler
packages are not needed (disk only, no RAM). Sources are always
removed. "Update" installs the compiler again when a rebuild is needed.

Space = select / unselect, Enter = continue
EOF
)" 15 78 1 \
    "REMOVE_BUILD" "Remove the compiler after the build (~0.5 GB disk)" "$(onoff "$OPT_REMOVE_BUILD")") || cancelled
  OPT_REMOVE_BUILD=0
  for item in ${sel//\"/}; do
    if [[ "$item" == "REMOVE_BUILD" ]]; then OPT_REMOVE_BUILD=1; fi
  done

  # Home Assistant names
  if wt --title "Home Assistant names (optional)" --defaultno --yesno "$(cat <<'EOF'

Give Whisper the names of your devices, areas and floors?
The server reads the names you exposed to Assist (read-only) and
gives them to Whisper as a hint, so unusual names are recognised.
Not yet measured with Hebrew.

Needs a Home Assistant long-lived access token:
  Home Assistant > your user (bottom left) > Security >
  Long-lived access tokens > Create token
It is stored in a file only root can read. You can add it later too.
EOF
)" 18 74; then
    while true; do
      HASS_API=$(wt --title "Home Assistant address" --inputbox "\nHome Assistant API address. Use the IP, not a name:\n\n  http://<home-assistant-ip>:8123/api" 12 72 "${HASS_API:-http://192.168.1.10:8123/api}") || cancelled
      [[ "$HASS_API" =~ ^https?://[^/]+(/.*)?$ ]] && break
      wt --title "Invalid address" --msgbox "Format: http://192.168.8.171:8123/api" 8 60 || true
    done
    [[ "$HASS_API" == */api ]] || HASS_API="${HASS_API%/}/api"
    while true; do
      HASS_TOKEN=$(wt --title "Access token" --passwordbox "\nPaste the long-lived access token:" 10 72) || cancelled
      HASS_TOKEN="${HASS_TOKEN//[[:space:]]/}"
      [[ ${#HASS_TOKEN} -ge 20 ]] && break
      wt --title "Token" --msgbox "That does not look like a token." 8 50 || true
    done
  else
    HASS_API=""; HASS_TOKEN=""
  fi
}

yn() { [[ "$1" == "1" ]] && echo "yes" || echo "no"; }

model_label() {
  echo "$MODEL$([[ -n "$QUANT" && "$MODEL" != ivrit-* ]] && echo " -> $QUANT")"
}

summary_text() {
  cat <<EOF
Container:   $CTID  ($CT_HOSTNAME)
Resources:   $CORES cores, ${RAM} MB RAM, ${SWAP} MB swap, ${DISK} GB disk
Storage:     disk on $STORAGE, template on $TEMPLATE_STORAGE
Network:     $BRIDGE, IPv4 $NET_IP${GATEWAY:+ (gw $GATEWAY)}, IPv6 $IPV6
Ports:       Wyoming $PORT, settings page $([[ "$WEB_PORT" == 0 ]] && echo "off" || echo "$WEB_PORT")
Root login:  $([[ -n "$ROOT_PW" ]] && echo "password" || echo "automatic console login")
GPU:         $RENDER_NODE (Vulkan)

Server:      wyoming-vulkan-whisper $SERVER_TAG
whisper.cpp: $WHISPER_CPP_VERSION (pywhispercpp $PYWHISPERCPP_VERSION)
Model:       $(model_label)
Language:    $LANGUAGE
Beam size:   $BEAM_SIZE
Remove build tools:     $(yn "$OPT_REMOVE_BUILD")
Home Assistant names:   $([[ -n "$HASS_TOKEN" ]] && echo "yes ($HASS_API)" || echo "no")
EOF
}

# =============================================================================
#  Settings file (/etc/default/wyoming-whisper)
# =============================================================================
write_env_file() {
  {
    echo "# Whisper (Wyoming) settings - after editing run: systemctl restart wyoming-whisper"
    echo "# Created by whisper-amd-lxc.sh. Lines starting with # are disabled."
    echo "# Every server option can be set here: WYO_WHISPER_<OPTION> (see --help)."
    echo
    echo "# Listen on the whole network (needed for Home Assistant)"
    echo "WYO_WHISPER_URI=tcp://0.0.0.0:$PORT"
    echo "# Run on the GPU through Vulkan"
    echo "WYO_WHISPER_DEVICE=vulkan"
    echo "# Where models are kept"
    echo "WYO_WHISPER_DATA_DIR=/var/lib/wyoming-whisper"
    echo
    echo "# Model file - change it with the script's \"Change the model\" option"
    echo "WYO_WHISPER_MODEL="
    echo "# Language (ivrit-ai models need he; disabled = automatic detection)"
    [[ "$LANGUAGE" == "auto" ]] && echo "#WYO_WHISPER_LANGUAGE=he" || echo "WYO_WHISPER_LANGUAGE=$LANGUAGE"
    echo "# Candidate sentences compared (1 fastest, 2 recommended, 5 whisper.cpp default)"
    echo "WYO_WHISPER_BEAM_SIZE=$BEAM_SIZE"
    echo
    echo "# Home Assistant names as a hint (token file: chmod 600, readable only by the whisper user)"
    if [[ -n "$HASS_TOKEN" ]]; then
      echo "WYO_WHISPER_HASS_API=$HASS_API"
      echo "WYO_WHISPER_HASS_TOKEN_FILE=/etc/wyoming-whisper/hass-token"
    else
      echo "#WYO_WHISPER_HASS_API=http://192.168.1.10:8123/api"
      echo "#WYO_WHISPER_HASS_TOKEN_FILE=/etc/wyoming-whisper/hass-token"
    fi
    echo
    echo "# Silence trimming / end-of-speech detection (VAD): measured, kept off - see the guide"
    echo "#WYO_WHISPER_VAD_CLIP=true"
    echo "#WYO_WHISPER_VAD_ENDPOINTING=0.7"
    echo
    echo "# Never download at start-up: models are fetched and checked by the script"
    echo "WYO_WHISPER_LOCAL_FILES_ONLY=true"
    echo "HF_HOME=/var/lib/wyoming-whisper/hf"
    echo "XDG_CACHE_HOME=/var/lib/wyoming-whisper/cache"
  } >"$1"
}

# =============================================================================
#  Scripts that run inside the container
# =============================================================================
# Shared functions (sourced by the install, update and model scripts)
write_inner_lib() {
  cat >"$1" <<'INNER'
#!/usr/bin/env bash
export DEBIAN_FRONTEND=noninteractive PIP_NO_CACHE_DIR=1 PIP_DISABLE_PIP_VERSION_CHECK=1
# The caller's locale (e.g. en_US.UTF-8) may not exist in the container: perl/apt would warn
export LANG=C.UTF-8 LC_ALL=C.UTF-8
# pct exec starts with a minimal PATH that lacks /usr/local/bin
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
QUANTIZE=/usr/local/bin/whisper-quantize
BUILD_PKGS="build-essential cmake glslc libvulkan-dev spirv-headers python3-dev"
RUNTIME_PKGS="ca-certificates curl git python3 python3-venv libgomp1 libvulkan1 mesa-vulkan-drivers vulkan-tools"
APP_DIR=/opt/wyoming-whisper
WHEEL_DIR=/opt/wyoming-whisper-wheel
DATA_DIR=/var/lib/wyoming-whisper
MODELS=$DATA_DIR/models
ENV_FILE=/etc/default/wyoming-whisper
INFO=$APP_DIR/.installed
WEB_DIR=/opt/wyoming-whisper-web
SVC_USER=whisper

# Runs pip / a build quietly: hides setuptools deprecation notices, keeps real errors
# (with pipefail the result is the command's own exit code)
quiet() {
  "$@" 2>&1 | { grep -vE 'Warning:|^\s*!!|\*{10}|^\s*$|[Ll]icense|SPDX|See https|By 20[0-9]{2}|or your builds|corresp\(|_finalize|Please (use|consider)' || true; }
}

# Progress: one updating line on a terminal, a line every 10% in a log
PROGRESS_MAX=-1
progress() { # percent text
  local p="$1"
  (( p > 100 )) && p=100
  (( p > PROGRESS_MAX )) || return 0
  if [[ -t 1 ]]; then
    printf '\r    %3d%%  %-60s' "$p" "$2"
  elif (( p / 10 > PROGRESS_MAX / 10 || PROGRESS_MAX < 0 )); then
    printf '    %3d%%  %s\n' "$p" "$2"
  fi
  PROGRESS_MAX="$p"
}
progress_end() { [[ -t 1 && "$PROGRESS_MAX" -ge 0 ]] && echo; PROGRESS_MAX=-1; return 0; }

# curl's own progress bar on a terminal, quiet in a log
download() { # url file
  if [[ -t 1 ]]; then curl -fL --retry 3 -# -o "$2" "$1"; else curl -fsSL --retry 3 -o "$2" "$1"; fi
}

# Runs a build in the background with a progress line from ninja's [done/total]
# (or make's [ NN%]). The full output goes to a log, shown only on failure.
build_with_progress() { # command...
  local log="${BUILD_LOG:-/root/whisper-build.log}" pid rc=0 last p
  "$@" >"$log" 2>&1 &
  pid=$!
  progress 0 "preparing"
  while kill -0 "$pid" 2>/dev/null; do
    # pip indents the build output, so the [n/total] marker is not at the start of the line
    last="$(grep -aoE '^\s*\[[0-9]+/[0-9]+\] |^\s*\[ *[0-9]+%\] ' "$log" 2>/dev/null | tail -1 | tr -d '[] %\t')" || true
    if [[ "$last" == */* ]]; then
      p=$(( ${last%/*} * 100 / ${last#*/} ))
      progress "$p" "compiling (${last})"
    elif [[ -n "$last" ]]; then
      progress "$last" "compiling"
    fi
    sleep 3
  done
  wait "$pid" || rc=$?
  if (( rc == 0 )); then progress 100 "compiled"; fi
  progress_end
  if (( rc != 0 )); then
    echo "ERROR: the build failed. Last lines of $log:"
    tail -n 40 "$log"
    return "$rc"
  fi
  rm -f "$log"
}

info() { sed -n "s/^$1=//p" "$INFO" 2>/dev/null || true; }

set_env() { # key value - empty value disables the line
  if [[ -z "$2" ]]; then sed -i -E "s|^$1=|#$1=|" "$ENV_FILE"; return 0; fi
  if grep -qE "^#?$1=" "$ENV_FILE"; then
    sed -i -E "0,/^#?$1=/s|^#?$1=.*|$1=$2|" "$ENV_FILE"
  else
    echo "$1=$2" >>"$ENV_FILE"
  fi
}

check_vulkan() {
  if ! vulkaninfo --summary 2>/dev/null | grep -q "RADV"; then
    echo "ERROR: Vulkan does not see an AMD GPU (RADV)"; exit 3
  fi
  vulkaninfo --summary 2>/dev/null | grep -m1 "deviceName" | sed 's/^\s*/    /'
}

have_build_tools() { dpkg -s build-essential glslc cmake >/dev/null 2>&1; }

install_build_tools() {
  echo "==> Installing build tools"
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends $BUILD_PKGS >/dev/null
}

remove_build_tools() {
  have_build_tools || return 0
  echo "==> Removing build tools"
  apt-get purge -y -qq $BUILD_PKGS >/dev/null 2>&1 || true
  apt-get -y -qq autoremove >/dev/null
}

# Compiles pywhispercpp + whisper.cpp (Vulkan) into $WHEEL_DIR and installs whisper-quantize
build_whisper() {
  echo "==> Downloading pywhispercpp $PYWHISPERCPP_VERSION + whisper.cpp $WHISPER_CPP_VERSION"
  rm -rf /opt/build && mkdir -p /opt/build
  git -c advice.detachedHead=false clone -q --depth 1 --branch "v$PYWHISPERCPP_VERSION" --recurse-submodules --shallow-submodules \
    https://github.com/absadiki/pywhispercpp.git /opt/build/pywhispercpp
  git -C /opt/build/pywhispercpp/whisper.cpp fetch -q --depth 1 --no-tags origin \
    "refs/tags/v$WHISPER_CPP_VERSION:refs/tags/v$WHISPER_CPP_VERSION"
  git -C /opt/build/pywhispercpp/whisper.cpp checkout -q "v$WHISPER_CPP_VERSION"
  python3 -m venv /opt/build/.venv
  quiet /opt/build/.venv/bin/pip install -q -U pip setuptools wheel

  echo "==> Compiling whisper.cpp with Vulkan (a few minutes)"
  # GGML_NATIVE=ON tunes the CPU part for this processor (the build runs on it)
  # pip -v streams the ninja output, which build_with_progress turns into a percentage
  SETUPTOOLS_SCM_PRETEND_VERSION="$PYWHISPERCPP_VERSION" GGML_VULKAN=1 GGML_NATIVE=ON \
    BUILD_SHARED_LIBS=OFF CMAKE_POSITION_INDEPENDENT_CODE=ON CMAKE_BUILD_PARALLEL_LEVEL="$(nproc)" \
    build_with_progress /opt/build/.venv/bin/pip wheel -v --no-deps -w /opt/build/wheels /opt/build/pywhispercpp
  ls /opt/build/wheels/*.whl >/dev/null
  rm -rf "$WHEEL_DIR" && mkdir -p "$WHEEL_DIR" && cp /opt/build/wheels/*.whl "$WHEEL_DIR/"

  echo "==> Compiling the model converter (whisper-quantize)"
  build_quantize /opt/build/pywhispercpp/whisper.cpp
  rm -rf /opt/build
}

build_quantize() { # whisper.cpp source dir
  cmake -S "$1" -B /opt/build/qbuild -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_SHARED_LIBS=OFF -DGGML_VULKAN=OFF -DGGML_NATIVE=ON -DWHISPER_BUILD_TESTS=OFF \
    -DWHISPER_BUILD_SERVER=OFF -DWHISPER_SDL2=OFF >/dev/null 2>&1
  cmake --build /opt/build/qbuild --target whisper-quantize -j"$(nproc)" >/dev/null 2>&1
  install -m 755 /opt/build/qbuild/bin/whisper-quantize "$QUANTIZE"
}

# whisper-quantize is built during install/update; older containers get it here
ensure_quantize() {
  [[ -x "$QUANTIZE" ]] && return 0
  local v tools=0
  v="$(info WHISPER_CPP_VERSION)"; v="${v:-$WHISPER_CPP_VERSION}"
  echo "==> Building the model converter (one time)"
  have_build_tools && tools=1 || install_build_tools
  rm -rf /opt/build && mkdir -p /opt/build
  git -c advice.detachedHead=false clone -q --depth 1 --branch "v$v" https://github.com/ggml-org/whisper.cpp.git /opt/build/whisper.cpp
  build_quantize /opt/build/whisper.cpp
  rm -rf /opt/build
  [[ "$tools" == "1" ]] || remove_build_tools
}

# Installs the server release $SERVER_TAG with the wheel into $APP_DIR
install_server() {
  echo "==> Installing wyoming-vulkan-whisper $SERVER_TAG"
  rm -rf "$APP_DIR"
  git -c advice.detachedHead=false clone -q --depth 1 --branch "$SERVER_TAG" https://github.com/frauhottelmann/wyoming-vulkan-whisper.git "$APP_DIR"
  python3 -m venv "$APP_DIR/.venv"
  quiet "$APP_DIR/.venv/bin/pip" install -q -U pip setuptools wheel
  quiet "$APP_DIR/.venv/bin/pip" install -q "$WHEEL_DIR"/*.whl
  quiet "$APP_DIR/.venv/bin/pip" install -q "$APP_DIR[hass]"
  cat >"$INFO" <<EOF
SERVER_TAG=$SERVER_TAG
PYWHISPERCPP_VERSION=$PYWHISPERCPP_VERSION
WHISPER_CPP_VERSION=$WHISPER_CPP_VERSION
EOF
}

# ggml type of a model file: prints f32 / f16 / quantized, or fails if not a whisper.cpp ggml file
ggml_type() { # file
  local magic ft
  magic="$(head -c 4 "$1" | od -An -c | tr -d ' \n')"
  case "$magic" in
    lmgg) ;;
    GGUF) echo "ERROR: this is a GGUF file (llama.cpp / Ollama format), not a whisper.cpp model" >&2; return 1 ;;
    *)    echo "ERROR: not a whisper.cpp ggml model (CT2, safetensors, PyTorch or an error page?)" >&2; return 1 ;;
  esac
  ft=$(( $(od -An -tu4 -j 44 -N 4 "$1" | tr -d ' ') % 1000 ))
  case "$ft" in 0) echo f32 ;; 1) echo f16 ;; *) echo quantized ;; esac
}

# Downloads SRC_URL, checks it is ggml, converts to QUANT if asked. Sets MODEL_PATH.
fetch_model() {
  local tmp="$MODELS/.download.part" type
  mkdir -p "$MODELS"
  rm -f "$tmp"
  echo "==> Downloading the model: $SRC_URL"
  download "$SRC_URL" "$tmp"
  type="$(ggml_type "$tmp")" || { rm -f "$tmp"; exit 6; }
  echo "    $(du -h "$tmp" | cut -f1), ggml $type"
  if [[ -n "${QUANT:-}" && "$type" != "quantized" ]]; then
    ensure_quantize
    echo "==> Converting to $QUANT"
    MODEL_PATH="$MODELS/$BASE_NAME-$QUANT.bin"
    "$QUANTIZE" "$tmp" "$MODEL_PATH.part" "$QUANT" >/dev/null 2>&1
    rm -f "$tmp"
    ggml_type "$MODEL_PATH.part" >/dev/null || { rm -f "$MODEL_PATH.part"; exit 6; }
    mv -f "$MODEL_PATH.part" "$MODEL_PATH"
    echo "    $(du -h "$MODEL_PATH" | cut -f1) after conversion"
  else
    [[ -n "${QUANT:-}" ]] && echo "    already quantized - kept as it is"
    MODEL_PATH="$MODELS/$BASE_NAME.bin"
    mv -f "$tmp" "$MODEL_PATH"
  fi
}

# Waits until the server answers a Wyoming Describe (model loaded)
wait_healthy() { # seconds
  local port i
  port="$(sed -nE 's/^WYO_WHISPER_URI=tcp:\/\/[^:]+:([0-9]+).*/\1/p' "$ENV_FILE")"
  for ((i = 0; i < $1; i += 3)); do
    if "$APP_DIR/.venv/bin/python" -m wyoming_vulkan_whisper.health_check --uri "tcp://127.0.0.1:${port:-10300}" >/dev/null 2>&1; then
      # The server answers even when the model file could not be loaded: transcribe a second of audio to be sure
      transcribes "${port:-10300}"
      return $?
    fi
    sleep 3
  done
  return 1
}

transcribes() { # port
  "$APP_DIR/.venv/bin/python" - "$1" >/dev/null 2>&1 <<'PY'
import asyncio, sys
from wyoming.asr import Transcribe, Transcript
from wyoming.audio import AudioChunk, AudioStart, AudioStop
from wyoming.client import AsyncTcpClient
from wyoming.error import Error

async def main():
    async with AsyncTcpClient("127.0.0.1", int(sys.argv[1])) as c:
        await c.write_event(Transcribe().event())
        await c.write_event(AudioStart(rate=16000, width=2, channels=1).event())
        await c.write_event(AudioChunk(rate=16000, width=2, channels=1, audio=b"\x01\x00\xff\xff" * 8000).event())
        await c.write_event(AudioStop().event())
        while True:
            ev = await asyncio.wait_for(c.read_event(), 90)
            if ev is None or Error.is_type(ev.type):
                sys.exit(1)
            if Transcript.is_type(ev.type):
                sys.exit(0)

asyncio.run(main())
PY
}

# The server and the settings page run as "whisper", not root. It owns the models, the caches and the
# settings file (so the page can change the model), and is in the render group (GPU access).
setup_user() {
  getent group render >/dev/null || groupadd -r render
  if ! id "$SVC_USER" >/dev/null 2>&1; then
    echo "==> Creating the service user ($SVC_USER)"
    useradd --system --home-dir "$DATA_DIR" --shell /usr/sbin/nologin "$SVC_USER"
  fi
  usermod -aG render "$SVC_USER"
  mkdir -p "$MODELS"
  chown -R "$SVC_USER:$SVC_USER" "$DATA_DIR"
  chown "$SVC_USER:$SVC_USER" "$ENV_FILE"
  if [[ -d /etc/wyoming-whisper ]]; then chown -R "$SVC_USER:$SVC_USER" /etc/wyoming-whisper; fi
}

# systemd units: the Whisper server and (WEB_PORT > 0) the settings page
write_units() {
  cat >/etc/systemd/system/wyoming-whisper.service <<'EOF'
[Unit]
Description=Wyoming Whisper (whisper.cpp + Vulkan)
After=network-online.target
Wants=network-online.target

[Service]
Type=exec
User=whisper
Group=whisper
SupplementaryGroups=render
EnvironmentFile=-/etc/default/wyoming-whisper
ExecStart=/opt/wyoming-whisper/.venv/bin/python -m wyoming_vulkan_whisper
# Also after a change on the settings page: the page stops the server, systemd starts it with the new settings
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
  if [[ "${WEB_PORT:-10301}" != "0" ]]; then
    cat >/etc/systemd/system/wyoming-whisper-web.service <<EOF
[Unit]
Description=Whisper settings page
After=wyoming-whisper.service

[Service]
Type=exec
User=whisper
Group=whisper
SupplementaryGroups=render
Environment=WHISPER_WEB_PORT=${WEB_PORT:-10301}
ExecStart=/opt/wyoming-whisper/.venv/bin/python /opt/wyoming-whisper-web/server.py
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
  else
    systemctl disable -q --now wyoming-whisper-web 2>/dev/null || true
    rm -f /etc/systemd/system/wyoming-whisper-web.service
  fi
  systemctl daemon-reload
}

# Installs the page files pushed by the script and (re)starts the page
install_web() {
  if [[ "${WEB_PORT:-10301}" == "0" ]]; then rm -rf "$WEB_DIR"; return 0; fi
  echo "==> Installing the settings page (port ${WEB_PORT:-10301})"
  mkdir -p "$WEB_DIR"
  install -m 644 /root/whisper-web-src/server.py /root/whisper-web-src/index.html "$WEB_DIR/"
  rm -rf /root/whisper-web-src
  systemctl enable -q wyoming-whisper-web
  systemctl restart wyoming-whisper-web
}

# Records the page version and port next to the server versions
write_web_info() {
  sed -i '/^WEB_SHA=/d; /^WEB_PORT=/d' "$INFO"
  printf 'WEB_SHA=%s\nWEB_PORT=%s\n' "${WEB_SHA:-}" "${WEB_PORT:-10301}" >>"$INFO"
}

# Leftovers of builds, downloads, older versions and caches
cleanup() {
  echo "==> Removing leftovers"
  rm -rf /opt/build "$APP_DIR.old" /root/.cache/pip "$DATA_DIR/cache/pip" "$MODELS"/*.part "$MODELS"/.download.part \
    /root/whisper-web-src
  find /tmp -maxdepth 1 -name 'pip-*' -exec rm -rf {} + 2>/dev/null || true
  if [[ "$(info BUILD_TOOLS_REMOVED)" != "0" ]]; then remove_build_tools; fi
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
. /root/whisper-lib.sh

echo "==> Updating the container OS"
apt-get update -qq
apt-get -y -qq -o Dpkg::Options::=--force-confold upgrade >/dev/null

echo "==> Installing the Vulkan driver (Mesa RADV) and Python"
apt-get install -y -qq --no-install-recommends $RUNTIME_PKGS >/dev/null
check_vulkan

install_build_tools
build_whisper
install_server
echo "BUILD_TOOLS_REMOVED=${REMOVE_BUILD:-1}" >>"$INFO"
# Free the compiler's disk space before the model download (whisper-quantize is already built)
if [[ "${REMOVE_BUILD:-1}" == "1" ]]; then remove_build_tools; fi

fetch_model
set_env WYO_WHISPER_MODEL "$MODEL_PATH"

if [[ -f /root/hass-token ]]; then
  mkdir -p /etc/wyoming-whisper
  install -m 600 /root/hass-token /etc/wyoming-whisper/hass-token
  rm -f /root/hass-token
fi

echo "==> Creating the wyoming-whisper service"
setup_user
write_units
systemctl enable -q --now wyoming-whisper
echo "==> Waiting for the model to load"
wait_healthy 300 || { echo "ERROR: the server did not start"; journalctl -u wyoming-whisper -n 30 --no-pager; exit 4; }
install_web
write_web_info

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
. /root/whisper-lib.sh
OLD_PY="$(info PYWHISPERCPP_VERSION)"
OLD_WCPP="$(info WHISPER_CPP_VERSION)"
TOOLS_REMOVED="$(info BUILD_TOOLS_REMOVED)"; TOOLS_REMOVED="${TOOLS_REMOVED:-1}"

dpkg -s mesa-vulkan-drivers python3-venv git >/dev/null 2>&1 || {
  echo "==> Installing missing runtime packages"
  apt-get update -qq; apt-get install -y -qq --no-install-recommends $RUNTIME_PKGS >/dev/null; }

# Rebuild whisper.cpp only when the release pins a different version (or FORCE_REBUILD=1)
if [[ "${FORCE_REBUILD:-0}" == "1" || "$OLD_PY" != "$PYWHISPERCPP_VERSION" \
      || "$OLD_WCPP" != "$WHISPER_CPP_VERSION" ]] || ! ls "$WHEEL_DIR"/*.whl >/dev/null 2>&1; then
  have_build_tools || install_build_tools
  build_whisper
else
  echo "==> whisper.cpp $WHISPER_CPP_VERSION is unchanged - no rebuild needed"
fi

# Keep the old version aside until the new one answers (about a minute of downtime)
echo "==> Replacing the server"
systemctl stop wyoming-whisper-web 2>/dev/null || true
systemctl stop wyoming-whisper
rm -rf "$APP_DIR.old"; mv "$APP_DIR" "$APP_DIR.old"
if install_server; then
  echo "BUILD_TOOLS_REMOVED=$TOOLS_REMOVED" >>"$INFO"
  # Older installs ran as root: move them to the "whisper" user and add the settings page
  setup_user
  write_units
  systemctl start wyoming-whisper
fi
if [[ -f "$INFO" ]] && wait_healthy 300; then
  echo "    server is running"
  install_web
  write_web_info
else
  echo "ERROR: the new version did not start - restoring the previous one"
  journalctl -u wyoming-whisper -n 20 --no-pager || true
  systemctl stop wyoming-whisper || true
  rm -rf "$APP_DIR"; mv "$APP_DIR.old" "$APP_DIR"
  systemctl start wyoming-whisper
  systemctl start wyoming-whisper-web 2>/dev/null || true
  exit 5
fi

cleanup
INNER
}

write_inner_model() {
  cat >"$1" <<'INNER'
#!/usr/bin/env bash
set -Eeuo pipefail
. /root/whisper-lib.sh
OLD_MODEL="$(sed -n 's/^WYO_WHISPER_MODEL=//p' "$ENV_FILE")"

fetch_model
# The script runs as root: the new file must belong to the service user
if id "$SVC_USER" >/dev/null 2>&1; then chown "$SVC_USER:$SVC_USER" "$MODEL_PATH"; fi
cp "$ENV_FILE" "$ENV_FILE.bak"
set_env WYO_WHISPER_MODEL "$MODEL_PATH"
if [[ -n "${NEW_LANGUAGE:-}" ]]; then
  if [[ "$NEW_LANGUAGE" == "auto" ]]; then set_env WYO_WHISPER_LANGUAGE ""; else set_env WYO_WHISPER_LANGUAGE "$NEW_LANGUAGE"; fi
fi

echo "==> Restarting the server with the new model"
systemctl restart wyoming-whisper
if ! wait_healthy 300; then
  echo "ERROR: the server did not start with the new model - restoring the previous settings"
  journalctl -u wyoming-whisper -n 15 --no-pager || true
  mv -f "$ENV_FILE.bak" "$ENV_FILE"
  [[ "$MODEL_PATH" != "$OLD_MODEL" ]] && rm -f "$MODEL_PATH"
  systemctl restart wyoming-whisper
  exit 7
fi
rm -f "$ENV_FILE.bak"
echo "    model: $MODEL_PATH"

if [[ "${DELETE_OLD:-1}" == "1" && -n "$OLD_MODEL" && "$OLD_MODEL" != "$MODEL_PATH" \
      && "$OLD_MODEL" == "$MODELS"/* && -f "$OLD_MODEL" ]]; then
  echo "==> Deleting the previous model: $(basename "$OLD_MODEL") ($(du -h "$OLD_MODEL" | cut -f1))"
  rm -f "$OLD_MODEL"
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
    if pct exec "$CTID" -- getent hosts github.com >/dev/null 2>&1; then return 0; fi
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

do_install() {
  local template net0 render_gid tmp ip
  local pw_args=()

  if pct status "$CTID" >/dev/null 2>&1 || qm status "$CTID" >/dev/null 2>&1; then
    die "ID $CTID is already in use"
  fi
  if [[ "$NET_IP" != "dhcp" && -z "$GATEWAY" ]]; then die "A static IP needs GATEWAY as well"; fi
  if [[ -n "$HASS_TOKEN" && -z "$HASS_API" ]]; then die "HASS_TOKEN needs HASS_API as well"; fi
  check_model_or_die

  echo
  echo -e "${GN}Installing $APP (AMD Vulkan) in container $CTID${CL}"
  echo

  # Template: Ubuntu 26.04 (current Mesa RADV, the base the server is built and tested on)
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

  # Create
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
    --tags "ai;whisper;vulkan" \
    --description "Whisper speech-to-text (Wyoming) with AMD iGPU acceleration (Vulkan) - whisper-amd-lxc.sh" \
    "${pw_args[@]}" >/dev/null
  ok "Container created (unprivileged LXC)"

  pct start "$CTID"
  wait_for_network || die "The container has no internet/DNS after 60 seconds"
  ok "Container is running and online"

  # GPU passthrough
  msg "Passing the GPU to the container"
  render_gid="$(pct exec "$CTID" -- getent group render | cut -d: -f3 || true)"
  if [[ -z "$render_gid" ]]; then
    pct exec "$CTID" -- groupadd -r render
    render_gid="$(pct exec "$CTID" -- getent group render | cut -d: -f3)"
  fi
  pct set "$CTID" --dev0 "${RENDER_NODE},gid=${render_gid}"
  pct reboot "$CTID"
  wait_for_network || die "The container did not come back online after the reboot"
  pct exec "$CTID" -- test -c "$RENDER_NODE" || die "$RENDER_NODE is missing inside the container"
  ok "GPU passed through ($RENDER_NODE, render group $render_gid)"

  # Settings, token, scripts
  tmp="$(mktemp)"
  write_env_file "$tmp"
  pct push "$CTID" "$tmp" /etc/default/wyoming-whisper
  if [[ -n "$HASS_TOKEN" ]]; then
    printf '%s' "$HASS_TOKEN" >"$tmp"
    pct push "$CTID" "$tmp" /root/hass-token --perms 600
  fi
  rm -f "$tmp"
  push_inner whisper-lib.sh write_inner_lib
  push_inner whisper-install.sh write_inner_install
  [[ "$WEB_PORT" == "0" ]] || push_web_files

  msg "Installing inside the container (5-10 minutes - whisper.cpp is compiled)"
  pct exec "$CTID" -- env \
    SERVER_TAG="$SERVER_TAG" \
    PYWHISPERCPP_VERSION="$PYWHISPERCPP_VERSION" \
    WHISPER_CPP_VERSION="$WHISPER_CPP_VERSION" \
    SRC_URL="$SRC_URL" BASE_NAME="$BASE_NAME" QUANT="$QUANT" \
    REMOVE_BUILD="$OPT_REMOVE_BUILD" \
    WEB_PORT="$WEB_PORT" WEB_SHA="$WEB_SHA" \
    AUTOLOGIN="$([[ -z "$ROOT_PW" ]] && echo 1 || echo 0)" \
    bash /root/whisper-install.sh
  pct exec "$CTID" -- rm -f /root/whisper-install.sh /root/whisper-lib.sh
  ok "Installation finished"

  verify_gpu
  ip="$(pct exec "$CTID" -- hostname -I | awk '{print $1}')"
  cat <<EOF

${GN}Done.${CL}
  Container:  $CTID ($CT_HOSTNAME)
  Wyoming:    ${BL}${ip}:${PORT}${CL}
  Page:       $([[ "$WEB_PORT" == 0 ]] && echo "off" || echo "${BL}http://${ip}:${WEB_PORT}${CL}  (status, try a recording, models, beam)")
  Settings:   /etc/default/wyoming-whisper (inside the container)
  Log:        pct exec $CTID -- journalctl -u wyoming-whisper -f

Home Assistant: Settings > Devices & services > Add integration > Wyoming Protocol
                Host: ${ip}   Port: ${PORT}
Then: Settings > Voice assistants > your assistant > Speech-to-text
EOF
}

verify_gpu() {
  local since="${1:-}" log
  msg "Checking what Whisper runs on"
  log="$(pct exec "$CTID" -- journalctl -u wyoming-whisper --no-pager ${since:+--since "$since"} 2>/dev/null || true)"
  if grep -q 'using Vulkan0 backend' <<<"$log"; then
    ok "Whisper uses the GPU through Vulkan ($(grep -m1 -oE 'ggml_vulkan: 0 = [^|(]+' <<<"$log" | sed 's/ggml_vulkan: 0 = //; s/ *$//'))"
  else
    warn "Vulkan was not detected - check: pct exec $CTID -- journalctl -u wyoming-whisper | grep -i vulkan"
  fi
}

# =============================================================================
#  Update
# =============================================================================
installed_info() { # key
  pct exec "$CTID" -- sed -n "s/^$1=//p" /opt/wyoming-whisper/.installed 2>/dev/null || true
}

require_whisper_ct() {
  pct status "$CTID" 2>/dev/null | grep -q running || die "Container $CTID does not exist or is not running"
  pct exec "$CTID" -- test -x /opt/wyoming-whisper/.venv/bin/python || die "Whisper was not found in container $CTID"
  pct exec "$CTID" -- grep -q '^#\?WYO_WHISPER_URI=' /etc/default/wyoming-whisper 2>/dev/null \
    || die "Container $CTID was not installed by this script (no WYO_WHISPER_* settings in /etc/default/wyoming-whisper)"
}

# Checks the container and fills CUR_TAG / CUR_WCPP and the latest versions
check_update_target() {
  require_whisper_ct
  msg "Checking versions"
  CUR_TAG="$(installed_info SERVER_TAG)"
  CUR_WCPP="$(installed_info WHISPER_CPP_VERSION)"
  CUR_WEB="$(installed_info WEB_SHA)"
  # Keep the page port of the container; containers from before the page get the default (WEB_PORT)
  local p; p="$(installed_info WEB_PORT)"; [[ -n "$p" ]] && WEB_PORT="$p"
  resolve_versions
  echo "    server:        installed ${CUR_TAG:-unknown}   latest $SERVER_TAG"
  echo "    whisper.cpp:   installed ${CUR_WCPP:-unknown}   latest $WHISPER_CPP_VERSION"
  echo "    settings page: installed ${CUR_WEB:-none}   latest $WEB_SHA"
}

up_to_date() { [[ "$CUR_TAG" == "$SERVER_TAG" && "$CUR_WCPP" == "$WHISPER_CPP_VERSION" && "$CUR_WEB" == "$WEB_SHA" ]]; }

update_menu() {
  pick_container "Update Whisper"
  check_update_target
  if up_to_date; then
    wt --title "Already up to date" --defaultno --yesno \
      "\nwyoming-vulkan-whisper $CUR_TAG with whisper.cpp $CUR_WCPP\nis already the latest version.\n\nReinstall and recompile anyway?" 13 70 \
      || { clear; ok "Nothing to do - $CUR_TAG is up to date"; exit 0; }
    FORCE_REBUILD=1
  fi
  wt --title "Confirm" --yesno \
    "\nUpdate Whisper in container $CTID?\n\n  server:        ${CUR_TAG:-unknown} -> $SERVER_TAG\n  whisper.cpp:   ${CUR_WCPP:-unknown} -> $WHISPER_CPP_VERSION\n  settings page: ${CUR_WEB:-none} -> $WEB_SHA\n\nThe model and the settings are kept. The previous version is\nrestored automatically if the new one does not start." 17 72 || cancelled
  clear
  do_update
}

do_update() {
  local t0
  echo
  echo -e "${GN}Updating $APP in container $CTID${CL}"
  t0="$(pct exec "$CTID" -- date '+%Y-%m-%d %H:%M:%S')"
  push_inner whisper-lib.sh write_inner_lib
  push_inner whisper-update.sh write_inner_update
  [[ "$WEB_PORT" == "0" ]] || push_web_files
  pct exec "$CTID" -- env \
    SERVER_TAG="$SERVER_TAG" \
    PYWHISPERCPP_VERSION="$PYWHISPERCPP_VERSION" \
    WHISPER_CPP_VERSION="$WHISPER_CPP_VERSION" \
    FORCE_REBUILD="${FORCE_REBUILD:-0}" \
    WEB_PORT="$WEB_PORT" WEB_SHA="$WEB_SHA" \
    bash /root/whisper-update.sh
  pct exec "$CTID" -- rm -f /root/whisper-update.sh /root/whisper-lib.sh
  verify_gpu "$t0"
  ok "Update finished"
}

# =============================================================================
#  Change model
# =============================================================================
current_setting() { # key
  pct exec "$CTID" -- sed -n "s/^$1=//p" /etc/default/wyoming-whisper 2>/dev/null || true
}

model_menu() {
  local cur_model cur_lang
  pick_container "Change the model"
  require_whisper_ct
  cur_model="$(current_setting WYO_WHISPER_MODEL)"
  cur_lang="$(current_setting WYO_WHISPER_LANGUAGE)"
  LANGUAGE="${cur_lang:-auto}"
  wt --title "Current model" --msgbox "\nContainer $CTID\n\n  model:    ${cur_model:-?}\n  language: ${cur_lang:-auto}" 12 78 || true
  choose_model
  if wt --title "Previous model" --yesno "\nDelete the previous model file after the new one works?\n\n  $(basename "${cur_model:-none}")" 11 74; then
    DELETE_OLD=1
  else
    DELETE_OLD=0
  fi
  wt --title "Confirm" --yesno "\nChange the model in container $CTID?\n\n  model:    $(model_label)\n  language: $LANGUAGE\n\nThe current model keeps working until the new one is ready.\nIf the new one does not start, the previous settings are restored." 15 74 || cancelled
  clear
  do_model
}

do_model() {
  local t0
  echo
  echo -e "${GN}Changing the model in container $CTID${CL}"
  t0="$(pct exec "$CTID" -- date '+%Y-%m-%d %H:%M:%S')"
  push_inner whisper-lib.sh write_inner_lib
  push_inner whisper-model.sh write_inner_model
  pct exec "$CTID" -- env \
    SRC_URL="$SRC_URL" BASE_NAME="$BASE_NAME" QUANT="$QUANT" \
    NEW_LANGUAGE="$LANGUAGE" DELETE_OLD="$DELETE_OLD" \
    WHISPER_CPP_VERSION="$FALLBACK_WHISPER_CPP" \
    bash /root/whisper-model.sh
  pct exec "$CTID" -- rm -f /root/whisper-model.sh /root/whisper-lib.sh
  verify_gpu "$t0"
  ok "Model changed"
}

# =============================================================================
#  Main
# =============================================================================
main() {
  precheck
  find_render_node
  default_storages

  case "${1:-}" in
    # Non-interactive update:  bash whisper-amd-lxc.sh update <CTID>   (FORCE=1 to reinstall)
    update)
      CTID="${2:-}"
      [[ -n "$CTID" ]] || die "Usage: bash whisper-amd-lxc.sh update <CTID>"
      check_update_target
      if up_to_date; then
        [[ "${FORCE:-0}" == "1" ]] || { ok "Nothing to do - $CUR_TAG is up to date (FORCE=1 to reinstall)"; exit 0; }
        FORCE_REBUILD=1
      fi
      do_update
      exit 0
      ;;
    # Non-interactive model change:  MODEL=ivrit-q8_0 bash whisper-amd-lxc.sh model <CTID>
    model)
      CTID="${2:-}"
      [[ -n "$CTID" ]] || die "Usage: MODEL=<model> [MODEL_QUANT=q8_0] [LANGUAGE=xx] bash whisper-amd-lxc.sh model <CTID>"
      require_whisper_ct
      if [[ -z "$LANGUAGE_GIVEN" ]]; then LANGUAGE="$(current_setting WYO_WHISPER_LANGUAGE)"; LANGUAGE="${LANGUAGE:-auto}"; fi
      fix_language_for_model
      check_model_or_die
      do_model
      exit 0
      ;;
  esac

  if [[ "$YES" == "1" ]]; then MODE="default"; else main_menu; fi

  case "$MODE" in
    update) update_menu ;;
    model) model_menu ;;
    default | advanced)
      msg "Reading the latest wyoming-vulkan-whisper release"
      resolve_versions
      [[ -n "$CTID" ]] || CTID="$(pvesh get /cluster/nextid)"
      if [[ "$MODE" == "advanced" ]]; then advanced_settings; fi
      if [[ "$YES" == "1" ]]; then
        fix_language_for_model
      else
        whisper_settings
        wt --title "Ready to install" --yesno "$(summary_text)\n\nStart the installation?" 28 78 || cancelled
        clear
      fi
      do_install
      ;;
  esac
}

main "$@"
