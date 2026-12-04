#!/usr/bin/env bash
# =============================================================================
#  Ollama LXC for AMD integrated GPUs (Radeon 780M and similar) via Vulkan
#  for Proxmox VE
#
#  Install or update - run on the Proxmox host shell, as root:
#    bash -c "$(curl -fsSL https://raw.githubusercontent.com/start-life/Home-Assistant/main/ollama-amd-lxc.sh)"
#
#  Based on community-scripts/ProxmoxVE (ct/ollama.sh + install/ollama-install.sh)
#  Copyright (c) 2021-2026 tteck | community-scripts ORG | MIT License
#  Changes: Mesa Vulkan (RADV) instead of the ROCm/Intel stacks, optional
#  memory optimizations chosen in the menu, single self-contained file.
# =============================================================================
set -Eeuo pipefail

APP="Ollama"
BACKTITLE="Proxmox VE - Ollama LXC for AMD iGPU (Vulkan)"
OLLAMA_URL="https://github.com/ollama/ollama/releases/latest/download/ollama-linux-amd64.tar.zst"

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

# ---------- defaults (any of them can be preset as an environment variable) ----------
CTID="${CTID:-}"
CT_HOSTNAME="${CT_HOSTNAME:-ollama}"
CORES="${CORES:-4}"
RAM="${RAM:-4096}"                     # MB
SWAP="${SWAP:-512}"                    # MB
DISK="${DISK:-40}"                     # GB
STORAGE="${STORAGE:-}"                 # empty = auto (local-lvm if present)
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-}"  # empty = auto (local if present)
BRIDGE="${BRIDGE:-vmbr0}"
NET_IP="${NET_IP:-dhcp}"               # dhcp or e.g. 192.168.8.50/24
GATEWAY="${GATEWAY:-}"                 # required with a static IP
IPV6="${IPV6:-auto}"                   # auto | dhcp | none
ROOT_PW="${ROOT_PW:-}"                 # empty = automatic login on the Proxmox console
MODEL="${MODEL:-}"                     # empty = do not download a model (like the original)
# Optional optimizations - asked in the menu
OPT_KV_Q8="${OPT_KV_Q8:-1}"
OPT_ONE_MODEL="${OPT_ONE_MODEL:-1}"
OPT_ONE_REQUEST="${OPT_ONE_REQUEST:-1}"
OPT_PRUNE_CUDA="${OPT_PRUNE_CUDA:-1}"
CONTEXT_LENGTH="${CONTEXT_LENGTH:-}"   # empty = Ollama default
KEEP_ALIVE="${KEEP_ALIVE:-}"           # empty = Ollama default (5m)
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
#  Menus
# =============================================================================
main_menu() {
  local choice
  choice=$(wt --title "$APP LXC" --menu \
    "\nGPU: ${GPU_NAME:-AMD}\nRender node: ${RENDER_NODE}\n\nWhat would you like to do?" 18 74 4 \
    "1" "Install - default settings" \
    "2" "Install - advanced settings" \
    "3" "Update Ollama in an existing container" \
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
    val=$(wt --title "$title" --inputbox "\n$prompt" 11 70 "${!__var}") || cancelled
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

  ask_number CORES "CPU cores" "Number of CPU cores:" 1
  ask_number RAM "Memory" "RAM in MB.\nThe model itself lives in GPU memory, so the container needs little RAM\n(about 1.6 GB in practice). Default: 4096" 512
  ask_number SWAP "Swap" "Swap in MB:" 0
  ask_number DISK "Disk size" "Disk size in GB.\nOllama takes ~2 GB (~4.5 GB with CUDA); the rest is for models\n(a 4B model is ~3 GB, an 8B model ~5.5 GB). Default: 40" 8

  pick_storage rootdir STORAGE "Container disk storage"
  pick_storage vztmpl TEMPLATE_STORAGE "Template storage"

  # Bridge
  items=()
  for b in $(ip -br link 2>/dev/null | awk '$1 ~ /^vmbr/ {print $1}'); do items+=("$b" "Linux bridge"); done
  (( ${#items[@]} > 0 )) || die "No vmbr bridge found"
  BRIDGE=$(wt --title "Network bridge" --default-item "$BRIDGE" --menu "\nChoose the network bridge:" 14 60 4 "${items[@]}") || cancelled

  # IPv4
  val=$(wt --title "IPv4" --menu "\nHow should the container get its IPv4 address?\n\nA static address is recommended: Home Assistant connects to a fixed URL." 15 74 2 \
    "dhcp" "Automatic (DHCP from the router)" \
    "static" "Static address") || cancelled
  if [[ "$val" == "static" ]]; then
    while true; do
      NET_IP=$(wt --title "Static IP" --inputbox "\nIP address with prefix, e.g. 192.168.8.50/24:" 11 70 "$([[ "$NET_IP" != "dhcp" ]] && echo "$NET_IP")") || cancelled
      [[ "$NET_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] && break
      wt --title "Invalid address" --msgbox "Format: 192.168.8.50/24" 8 50 || true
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
    "auto" "SLAAC (like the original script)" \
    "dhcp" "DHCPv6" \
    "none" "No IPv6") || cancelled

  # Root password
  while true; do
    ROOT_PW=$(wt --title "Root password" --passwordbox "\nRoot password for the container.\n\nLeave empty for automatic login on the Proxmox console\n(like the original script)." 13 70) || cancelled
    [[ -z "$ROOT_PW" ]] && break
    if (( ${#ROOT_PW} < 5 )); then
      wt --title "Password too short" --msgbox "Use at least 5 characters, or leave it empty." 8 60 || true
      continue
    fi
    pw2=$(wt --title "Root password" --passwordbox "\nRepeat the password:" 10 70) || cancelled
    [[ "$ROOT_PW" == "$pw2" ]] && break
    wt --title "Mismatch" --msgbox "The passwords do not match." 8 50 || true
  done

  # Model
  MODEL=$(wt --title "Model (optional)" --inputbox \
    "\nModel to download after the installation.\nLeave empty to skip - you can always run 'ollama pull <model>' later.\n\nExamples: qwen3.5:4b   qwen3:8b   llama3.2:3b" 14 74 "$MODEL") || cancelled
  MODEL="${MODEL// /}"
}

optimization_settings() {
  local sel item
  wt --title "Optional optimizations - read first" --scrolltext --msgbox "$(cat <<'EOF'
The next screen offers optional settings that save memory or disk.
Ollama works without any of them. Scroll with the arrow keys.

Measured on a Radeon 780M (Vulkan) with qwen3.5:4b and a Home
Assistant sized request (~5,000 tokens).

1) 8-BIT CONTEXT CACHE   (OLLAMA_KV_CACHE_TYPE=q8_0)   [recommended]
   The model keeps the whole conversation (prompt, history, device
   list) in a "KV cache". 8-bit instead of 16-bit halves that memory.
   Measured: same speed, same answers (10/10 in an accuracy test),
   120-190 MB less GPU memory with qwen3.5:4b. Models with more
   attention layers save much more (estimated ~0.6 GB for an 8B
   model at 8192 context). Flash Attention, which this needs, is
   turned on automatically by Ollama.

2) ONE MODEL AT A TIME   (OLLAMA_MAX_LOADED_MODELS=1)   [recommended]
   When another model is requested, the current one is unloaded
   instead of keeping both in memory. The GPU shares the system RAM,
   so two models at once can starve Home Assistant and the host.

3) ONE REQUEST AT A TIME   (OLLAMA_NUM_PARALLEL=1)   [recommended]
   Ollama reserves context memory for every parallel request slot.
   Measured with 2-3 slots: no extra throughput (the integrated GPU
   is already fully busy), +190 MB per extra slot, and the FIRST
   answer comes much later (24 s instead of 13 s for 2 requests),
   because all requests share the GPU. With one slot, requests are
   answered one after another - better for a voice assistant.

4) REMOVE NVIDIA CUDA LIBRARIES   (disk only, ~2.5 GB)   [recommended]
   The Ollama package ships CUDA libraries for NVIDIA cards. They are
   never used with AMD. Saves disk space, not RAM. The "Update"
   option of this script removes them again after every update.

After this screen you also choose the default context length and how
long a model stays loaded. All values are written to
/etc/default/ollama inside the container and can be changed later.
EOF
)" 24 78 || true

  sel=$(wt --title "Optional optimizations" --checklist \
    "\nSpace = select / unselect, Enter = continue" 16 78 4 \
    "KV_CACHE_Q8" "8-bit context cache - half the context memory" "$(onoff "$OPT_KV_Q8")" \
    "ONE_MODEL"   "Keep only one model loaded" "$(onoff "$OPT_ONE_MODEL")" \
    "ONE_REQUEST" "One request at a time (fastest first answer)" "$(onoff "$OPT_ONE_REQUEST")" \
    "PRUNE_CUDA"  "Remove NVIDIA CUDA libraries, ~2.5 GB disk" "$(onoff "$OPT_PRUNE_CUDA")") || cancelled

  OPT_KV_Q8=0; OPT_ONE_MODEL=0; OPT_ONE_REQUEST=0; OPT_PRUNE_CUDA=0
  for item in ${sel//\"/}; do
    case "$item" in
      KV_CACHE_Q8) OPT_KV_Q8=1 ;;
      ONE_MODEL)   OPT_ONE_MODEL=1 ;;
      ONE_REQUEST) OPT_ONE_REQUEST=1 ;;
      PRUNE_CUDA)  OPT_PRUNE_CUDA=1 ;;
    esac
  done

  # Context length
  local cur="${CONTEXT_LENGTH:-default}" val
  val=$(wt --title "Default context length" --radiolist "$(cat <<'EOF'

How much text the model can "see" at once (prompt + history).
A larger context needs more memory.

Home Assistant sends its own value (set in the Ollama integration),
so this default mainly matters for other clients.
EOF
)" 19 78 4 \
    "default" "Let Ollama decide (by available memory)" "$( [[ $cur == default ]] && echo ON || echo OFF)" \
    "4096"    "Small - least memory" "$( [[ $cur == 4096 ]] && echo ON || echo OFF)" \
    "8192"    "Enough for Home Assistant requests" "$( [[ $cur == 8192 ]] && echo ON || echo OFF)" \
    "16384"   "Large - more memory" "$( [[ $cur == 16384 ]] && echo ON || echo OFF)") || cancelled
  [[ "$val" == "default" ]] && CONTEXT_LENGTH="" || CONTEXT_LENGTH="$val"

  # Keep alive
  case "${KEEP_ALIVE:-}" in "") cur="default" ;; "-1") cur="forever" ;; *) cur="$KEEP_ALIVE" ;; esac
  val=$(wt --title "Keep model loaded" --radiolist "$(cat <<'EOF'

How long a model stays in memory after its last use.
Shorter frees memory sooner, but the next request waits a few
seconds while the model loads again.

Home Assistant overrides this with its own "Keep alive" setting.
EOF
)" 19 78 3 \
    "default" "5 minutes (Ollama default)" "$( [[ $cur == default ]] && echo ON || echo OFF)" \
    "30m"     "30 minutes" "$( [[ $cur == 30m ]] && echo ON || echo OFF)" \
    "forever" "Never unload (always uses memory)" "$( [[ $cur == forever ]] && echo ON || echo OFF)") || cancelled
  case "$val" in default) KEEP_ALIVE="" ;; forever) KEEP_ALIVE="-1" ;; *) KEEP_ALIVE="$val" ;; esac
}

yn() { [[ "$1" == "1" ]] && echo "yes" || echo "no"; }

summary_text() {
  cat <<EOF
Container:   $CTID  ($CT_HOSTNAME)
Resources:   $CORES cores, ${RAM} MB RAM, ${SWAP} MB swap, ${DISK} GB disk
Storage:     disk on $STORAGE, template on $TEMPLATE_STORAGE
Network:     $BRIDGE, IPv4 $NET_IP${GATEWAY:+ (gw $GATEWAY)}, IPv6 $IPV6
Root login:  $([[ -n "$ROOT_PW" ]] && echo "password" || echo "automatic console login")
GPU:         $RENDER_NODE (Vulkan)
Model:       ${MODEL:-none}

8-bit context cache:    $(yn "$OPT_KV_Q8")
One model at a time:    $(yn "$OPT_ONE_MODEL")
One request at a time:  $(yn "$OPT_ONE_REQUEST")
Remove CUDA libraries:  $(yn "$OPT_PRUNE_CUDA")
Context length:         ${CONTEXT_LENGTH:-Ollama default}
Keep model loaded:      $([[ "$KEEP_ALIVE" == "-1" ]] && echo forever || echo "${KEEP_ALIVE:-Ollama default (5m)}")
EOF
}

# =============================================================================
#  Ollama settings file (/etc/default/ollama)
# =============================================================================
write_env_file() {
  {
    echo "# Ollama settings - after editing run: systemctl restart ollama"
    echo "# Created by ollama-amd-lxc.sh. Lines starting with # are disabled."
    echo
    echo "# Listen on the whole network (needed for Home Assistant)"
    echo "OLLAMA_HOST=0.0.0.0:11434"
    echo "# Use the GPU through Vulkan, including integrated GPUs"
    echo "OLLAMA_VULKAN=1"
    echo "OLLAMA_IGPU_ENABLE=1"
    echo
    echo "# Default context length (empty = Ollama decides)"
    if [[ -n "$CONTEXT_LENGTH" ]]; then echo "OLLAMA_CONTEXT_LENGTH=$CONTEXT_LENGTH"; else echo "#OLLAMA_CONTEXT_LENGTH=8192"; fi
    echo "# How long a model stays loaded after use (Ollama default 5m, -1 = forever)"
    if [[ -n "$KEEP_ALIVE" ]]; then echo "OLLAMA_KEEP_ALIVE=$KEEP_ALIVE"; else echo "#OLLAMA_KEEP_ALIVE=30m"; fi
    echo
    echo "# Keep only one model loaded at a time"
    [[ "$OPT_ONE_MODEL" == "1" ]] && echo "OLLAMA_MAX_LOADED_MODELS=1" || echo "#OLLAMA_MAX_LOADED_MODELS=1"
    echo "# Handle one request at a time (less memory, fastest first answer)"
    [[ "$OPT_ONE_REQUEST" == "1" ]] && echo "OLLAMA_NUM_PARALLEL=1" || echo "#OLLAMA_NUM_PARALLEL=1"
    echo "# 8-bit context cache: half the context memory, same speed"
    echo "# (Ollama turns on Flash Attention automatically for it)"
    [[ "$OPT_KV_Q8" == "1" ]] && echo "OLLAMA_KV_CACHE_TYPE=q8_0" || echo "#OLLAMA_KV_CACHE_TYPE=q8_0"
  } >"$1"
}

# =============================================================================
#  Script that runs inside the container
# =============================================================================
write_inner_install() {
  cat >"$1" <<'INNER'
#!/usr/bin/env bash
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive

echo "==> Updating the container OS"
apt-get update -qq
apt-get -y -qq -o Dpkg::Options::=--force-confold upgrade

echo "==> Installing the Vulkan driver (Mesa RADV)"
apt-get install -y -qq --no-install-recommends \
  ca-certificates curl zstd mesa-vulkan-drivers libvulkan1 vulkan-tools

echo "==> Checking Vulkan"
if ! vulkaninfo --summary 2>/dev/null | grep -q "RADV"; then
  echo "ERROR: Vulkan does not see an AMD GPU (RADV)"; exit 3
fi
vulkaninfo --summary 2>/dev/null | grep -m1 "deviceName" | sed 's/^\s*/    /'

echo "==> Downloading Ollama (latest release, ~1.6 GB)"
curl -fL --retry 3 -o /tmp/ollama.tar.zst "$OLLAMA_URL"
rm -rf /usr/local/lib/ollama
rm -f /usr/local/bin/ollama
tar --zstd -xf /tmp/ollama.tar.zst -C /usr/local
rm -f /tmp/ollama.tar.zst
if [[ "${PRUNE_CUDA:-0}" == "1" ]]; then
  rm -rf /usr/local/lib/ollama/cuda_*
  echo "    removed NVIDIA CUDA libraries"
fi
echo "    $(/usr/local/bin/ollama --version 2>/dev/null | tail -1)"

echo "==> Creating the ollama service"
cat >/etc/systemd/system/ollama.service <<'EOF'
[Unit]
Description=Ollama (AMD Vulkan)
After=network-online.target
Wants=network-online.target

[Service]
Type=exec
ExecStart=/usr/local/bin/ollama serve
Environment=HOME=/root
EnvironmentFile=-/etc/default/ollama
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q --now ollama

for _ in $(seq 1 30); do
  curl -fs http://127.0.0.1:11434/api/version >/dev/null && break
  sleep 1
done
curl -fs http://127.0.0.1:11434/api/version >/dev/null || { echo "ERROR: Ollama did not start"; exit 4; }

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

if [[ -n "${MODEL:-}" ]]; then
  echo "==> Downloading model: $MODEL"
  /usr/local/bin/ollama pull "$MODEL"
fi

echo "==> Cleaning up"
apt-get -y -qq autoremove
apt-get -qq clean
INNER
}

write_inner_update() {
  cat >"$1" <<'INNER'
#!/usr/bin/env bash
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
OLD="$(/usr/local/bin/ollama --version 2>/dev/null | awk '{print $NF}' | tail -1 || true)"

if ! dpkg -s mesa-vulkan-drivers >/dev/null 2>&1 || ! command -v zstd >/dev/null; then
  echo "==> Installing the Vulkan driver (missing)"
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends zstd mesa-vulkan-drivers libvulkan1 vulkan-tools
fi

echo "==> Downloading the latest Ollama (Ollama keeps running meanwhile)"
curl -fL --retry 3 -o /tmp/ollama.tar.zst "$OLLAMA_URL"

echo "==> Replacing files"
systemctl stop ollama
rm -rf /usr/local/lib/ollama
rm -f /usr/local/bin/ollama
tar --zstd -xf /tmp/ollama.tar.zst -C /usr/local
rm -f /tmp/ollama.tar.zst
if [[ "${PRUNE_CUDA:-0}" == "1" ]]; then
  rm -rf /usr/local/lib/ollama/cuda_*
  echo "    removed NVIDIA CUDA libraries"
fi
systemctl start ollama

NEW="$(/usr/local/bin/ollama --version 2>/dev/null | awk '{print $NF}' | tail -1 || true)"
echo "    version: ${OLD:-?} -> ${NEW:-?}"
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

do_install() {
  local template net0 render_gid tmp detect ip
  local pw_args=()

  if pct status "$CTID" >/dev/null 2>&1 || qm status "$CTID" >/dev/null 2>&1; then
    die "ID $CTID is already in use"
  fi
  if [[ "$NET_IP" != "dhcp" && -z "$GATEWAY" ]]; then die "A static IP needs GATEWAY as well"; fi

  echo
  echo -e "${GN}Installing $APP (AMD Vulkan) in container $CTID${CL}"
  echo

  # Template: Ubuntu 26.04 LTS (newer Mesa RADV; the same base as the Whisper and TTS containers)
  msg "Looking for the Ubuntu 26.04 template"
  pveam update >/dev/null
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
    --tags "ai;ollama;vulkan" \
    --description "Ollama with AMD iGPU acceleration (Vulkan) - ollama-amd-lxc.sh" \
    "${pw_args[@]}" >/dev/null
  ok "Container created"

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

  # Settings file + inner install
  tmp="$(mktemp)"
  write_env_file "$tmp"
  pct push "$CTID" "$tmp" /etc/default/ollama
  write_inner_install "$tmp"
  pct push "$CTID" "$tmp" /root/ollama-install.sh
  rm -f "$tmp"

  msg "Installing inside the container (a few minutes)"
  pct exec "$CTID" -- env \
    OLLAMA_URL="$OLLAMA_URL" \
    PRUNE_CUDA="$OPT_PRUNE_CUDA" \
    MODEL="$MODEL" \
    AUTOLOGIN="$([[ -z "$ROOT_PW" ]] && echo 1 || echo 0)" \
    bash /root/ollama-install.sh
  pct exec "$CTID" -- rm -f /root/ollama-install.sh
  ok "Installation finished"

  # Verify
  msg "Checking what Ollama runs on"
  detect="$(pct exec "$CTID" -- journalctl -u ollama --no-pager | grep 'inference compute' | tail -1 || true)"
  if grep -q "library=Vulkan" <<<"$detect"; then
    ok "Ollama uses the GPU through Vulkan"
  else
    warn "Ollama did not detect Vulkan. Log line:"
    echo "    $detect"
  fi

  ip="$(pct exec "$CTID" -- hostname -I | awk '{print $1}')"
  cat <<EOF

${GN}Done.${CL}
  Container:  $CTID ($CT_HOSTNAME)
  Ollama URL: ${BL}http://${ip}:11434${CL}
  Settings:   /etc/default/ollama (inside the container)
  Check:      pct exec $CTID -- ollama ps
  Add model:  pct exec $CTID -- ollama pull qwen3.5:4b

Home Assistant: Settings > Devices & services > Add integration > Ollama
                URL: http://${ip}:11434
EOF
}

# =============================================================================
#  Update
# =============================================================================
# Latest Ollama release, read from the GitHub redirect (no API, no rate limit). Empty on failure.
latest_version() {
  local url
  url="$(curl -fsSLI --max-time 20 -o /dev/null -w '%{url_effective}' \
    https://github.com/ollama/ollama/releases/latest 2>/dev/null || true)"
  url="${url##*/}"
  [[ "$url" =~ ^v?[0-9]+\.[0-9]+ ]] && echo "${url#v}" || true
}

# Version installed in the container, e.g. 0.40.19. Empty if unknown.
installed_version() {
  pct exec "$CTID" -- /usr/local/bin/ollama --version 2>/dev/null \
    | grep -oE '[0-9]+\.[0-9]+\.[0-9]+[^ ]*' | tail -1 || true
}

# Checks the container and fills CUR_VER / NEW_VER
check_update_target() {
  pct status "$CTID" 2>/dev/null | grep -q running || die "Container $CTID does not exist or is not running"
  pct exec "$CTID" -- test -x /usr/local/bin/ollama || die "Ollama was not found in container $CTID"
  msg "Checking versions"
  CUR_VER="$(installed_version)"
  NEW_VER="$(latest_version)"
  echo "    installed: ${CUR_VER:-unknown}   latest: ${NEW_VER:-unknown}"
}

update_menu() {
  local items=() id status name val
  while read -r id status name; do
    items+=("$id" "$name ($status)")
  done < <(pct list | awk 'NR>1 {print $1, $2, $NF}')
  (( ${#items[@]} > 0 )) || die "No containers found"
  val=$(wt --title "Update Ollama" --menu "\nChoose the Ollama container to update:" 18 70 8 "${items[@]}") || cancelled
  CTID="$val"
  check_update_target

  if [[ -z "$NEW_VER" ]]; then
    wt --title "Version check failed" --yesno \
      "\nCould not read the latest version from GitHub.\nInstalled: ${CUR_VER:-unknown}\n\nDownload and install the latest release anyway?" 12 70 || cancelled
  elif [[ "$CUR_VER" == "$NEW_VER" ]]; then
    wt --title "Already up to date" --defaultno --yesno \
      "\nOllama $CUR_VER is already the latest version.\n\nReinstall it anyway? This also installs the Vulkan driver\nif it is missing (e.g. a container from the original script)." 13 70 \
      || { clear; ok "Nothing to do - Ollama $CUR_VER is up to date"; exit 0; }
  fi

  if wt --title "Remove CUDA libraries?" --yesno \
    "\nThe Ollama package ships NVIDIA CUDA libraries (~2.5 GB).\nThey are never used with an AMD GPU.\n\nRemove them after the update? (disk only, not RAM)" 13 70; then
    OPT_PRUNE_CUDA=1
  else
    OPT_PRUNE_CUDA=0
  fi
  wt --title "Confirm" --yesno \
    "\nUpdate Ollama in container $CTID?\n\n  installed: ${CUR_VER:-unknown}\n  new:       ${NEW_VER:-latest}\n\nModels and settings are kept." 14 70 || cancelled
  clear
  do_update
}

do_update() {
  local tmp
  echo
  echo -e "${GN}Updating $APP in container $CTID${CL}"
  tmp="$(mktemp)"
  write_inner_update "$tmp"
  pct push "$CTID" "$tmp" /root/ollama-update.sh
  rm -f "$tmp"
  pct exec "$CTID" -- env OLLAMA_URL="$OLLAMA_URL" PRUNE_CUDA="$OPT_PRUNE_CUDA" bash /root/ollama-update.sh
  pct exec "$CTID" -- rm -f /root/ollama-update.sh

  sleep 5
  if pct exec "$CTID" -- journalctl -u ollama --no-pager -n 100 | grep 'inference compute' | tail -1 | grep -q "library=Vulkan"; then
    ok "Ollama uses the GPU through Vulkan"
  else
    warn "Vulkan was not detected - check: pct exec $CTID -- journalctl -u ollama | grep 'inference compute'"
  fi
  ok "Update finished"
}

# =============================================================================
#  Main
# =============================================================================
main() {
  precheck
  find_render_node
  default_storages

  # Non-interactive update:  bash ollama-amd-lxc.sh update <CTID>
  # Skips when already up to date, unless FORCE=1
  if [[ "${1:-}" == "update" ]]; then
    CTID="${2:-}"
    [[ -n "$CTID" ]] || die "Usage: bash ollama-amd-lxc.sh update <CTID>"
    check_update_target
    if [[ -n "$NEW_VER" && "$CUR_VER" == "$NEW_VER" && "${FORCE:-0}" != "1" ]]; then
      ok "Nothing to do - Ollama $CUR_VER is up to date (FORCE=1 to reinstall)"
      exit 0
    fi
    do_update
    exit 0
  fi

  if [[ "$YES" == "1" ]]; then MODE="default"; else main_menu; fi

  case "$MODE" in
    update) update_menu ;;
    default | advanced)
      [[ -n "$CTID" ]] || CTID="$(pvesh get /cluster/nextid)"
      if [[ "$MODE" == "advanced" ]]; then advanced_settings; fi
      if [[ "$YES" != "1" ]]; then
        optimization_settings
        wt --title "Ready to install" --yesno "$(summary_text)\n\nStart the installation?" 26 78 || cancelled
        clear
      fi
      do_install
      ;;
  esac
}

main "$@"
