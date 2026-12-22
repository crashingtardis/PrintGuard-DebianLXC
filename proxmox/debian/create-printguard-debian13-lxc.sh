#!/usr/bin/env bash
# ==============================================================================
# PrintGuard Debian 13 LXC — All-in-One Proxmox VE Installer (v3)
# Zero-prompt, single-file script with embedded installer and updater.
# Run directly on the Proxmox VE host as root.
#
# Optional env overrides:
#   CT_ID=128 CT_IP=192.168.68.128/22 CT_GW=192.168.68.1 CT_RAM=2048 CT_DISK=16
# ==============================================================================

set -euo pipefail

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info() { echo -e "${BLUE}[INFO]${NC} $*"; }
log_ok()   { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_err()  { echo -e "${RED}[ERROR]${NC} $*"; }

if [ "$(id -u)" -ne 0 ]; then
    log_err "This script must be run as root on the Proxmox VE host."
    exit 1
fi

if ! command -v pct >/dev/null 2>&1; then
    log_err "pct not found — this script must be run on a Proxmox VE host."
    exit 1
fi

echo -e "${GREEN}====================================================${NC}"
echo -e "${GREEN}  PrintGuard Debian 13 LXC — All-in-One Installer   ${NC}"
echo -e "${GREEN}====================================================${NC}"

# Defaults (override any via environment variables)
CT_ID="${CT_ID:-$(pvesh get /cluster/nextid)}"
CT_HOSTNAME="${CT_HOSTNAME:-printguard}"
CT_RAM="${CT_RAM:-2048}"
CT_CORES="${CT_CORES:-2}"
CT_DISK="${CT_DISK:-16}"
CT_DISK_SIZE="${CT_DISK//[!0-9]/}"
CT_STORAGE="${CT_STORAGE:-local-lvm}"
CT_BRIDGE="${CT_BRIDGE:-vmbr0}"
CT_IP="${CT_IP:-dhcp}"
CT_GW="${CT_GW:-192.168.68.1}"
PASS_IGPU="${PASS_IGPU:-auto}"

if [ "${CT_IP,,}" = "dhcp" ]; then
    NET_CONFIG="name=eth0,bridge=${CT_BRIDGE},ip=dhcp,firewall=0"
else
    NET_CONFIG="name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP},gw=${CT_GW},firewall=0"
fi

log_info "Settings: CT=${CT_ID} (${CT_HOSTNAME}), ${CT_CORES}C/${CT_RAM}MB/${CT_DISK_SIZE}GB on ${CT_STORAGE}, net=${CT_IP}"

# Locate or download Debian 13 (trixie) template
TEMPLATE_NAME=$(pveam list local 2>/dev/null | grep -oE 'debian-13-standard_[^[:space:]]+\.tar\.zst' | sort -V | tail -n1 || true)

if [ -z "$TEMPLATE_NAME" ]; then
    log_info "Updating Proxmox appliance template list..."
    pveam update
    AVAILABLE_TEMPLATE=$(pveam available --section system | grep -oE 'debian-13-standard_[^[:space:]]+_amd64\.tar\.zst' | sort -V | tail -n1 || true)
    if [ -z "$AVAILABLE_TEMPLATE" ]; then
        log_err "Could not find a Debian 13 standard template in pveam."
        exit 1
    fi
    log_info "Downloading ${AVAILABLE_TEMPLATE}..."
    pveam download local "${AVAILABLE_TEMPLATE}"
    TEMPLATE_NAME="${AVAILABLE_TEMPLATE}"
fi

log_info "Using template: local:vztmpl/${TEMPLATE_NAME}"

# Create unprivileged Debian 13 container
log_info "Creating container ${CT_ID} (${CT_HOSTNAME})..."
pct create "${CT_ID}" "local:vztmpl/${TEMPLATE_NAME}" \
    --hostname "${CT_HOSTNAME}" \
    --cores "${CT_CORES}" \
    --memory "${CT_RAM}" \
    --swap 512 \
    --ostype debian \
    --rootfs "${CT_STORAGE}:${CT_DISK_SIZE}" \
    --net0 "${NET_CONFIG}" \
    --unprivileged 1 \
    --features nesting=1 \
    --onboot 1 \
    --tags "3d-printing,printguard,debian13"

# Optional Intel iGPU device passthrough
if [ "${PASS_IGPU}" = "auto" ] || [ "${PASS_IGPU}" = "y" ] || [ "${PASS_IGPU}" = "Y" ]; then
    if [ -e /dev/dri/renderD128 ]; then
        CONF_FILE="/etc/pve/lxc/${CT_ID}.conf"
        RENDER_GID=$(stat -c '%g' /dev/dri/renderD128)
        log_info "Passing through /dev/dri/renderD128 (gid=${RENDER_GID})..."
        cat <<EOF >> "${CONF_FILE}"
# Intel iGPU render node passthrough
dev0: path=/dev/dri/renderD128,gid=${RENDER_GID},mode=0660
EOF
        log_ok "iGPU passthrough configured."
    else
        log_info "No /dev/dri/renderD128 on host — container will run on CPU."
    fi
fi

# Start container and wait for network
log_info "Starting container ${CT_ID}..."
pct start "${CT_ID}"
sleep 5

log_info "Waiting for network connectivity inside CT ${CT_ID}..."
NET_READY=0
for i in {1..15}; do
    if pct exec "${CT_ID}" -- ping -c 1 -W 2 1.1.1.1 >/dev/null 2>&1; then
        log_ok "Network is online inside CT ${CT_ID}."
        NET_READY=1
        break
    fi
    sleep 2
done

if [ "$NET_READY" -ne 1 ]; then
    log_warn "Network check timed out inside CT ${CT_ID}; continuing..."
fi

# Console login banner and root auto-login on the Proxmox console tab.
# Set CONSOLE_AUTOLOGIN=0 to keep the console password prompt.
log_info "Configuring console banner in CT ${CT_ID}..."
pct exec "${CT_ID}" -- tee /etc/profile.d/00_lxc-details.sh >/dev/null <<'BANNER_EOF'
YW=$'\e[33m'; GN=$'\e[1;92m'; BD=$'\e[1m'; CL=$'\e[0m'
echo
echo -e "${BD}${YW}$(hostname) LXC Container${CL}"
echo -e "  🌐${YW} Provided by: ${GN}crashingtardis | GitHub: https://github.com/crashingtardis/PrintGuard-DebianLXC${CL}"
echo
echo -e "  🖥️${YW} OS: ${GN}$(grep '^PRETTY_NAME' /etc/os-release | cut -d= -f2 | tr -d '"')${CL}"
echo -e "  🏠${YW} Hostname: ${GN}$(hostname)${CL}"
echo -e "  💡${YW} IP Address: ${GN}$(hostname -I | awk '{print $1}')${CL}"
echo
BANNER_EOF
pct exec "${CT_ID}" -- bash -c ': > /etc/motd; chmod +x /etc/profile.d/00_lxc-details.sh; chmod -x /etc/update-motd.d/* 2>/dev/null || true'

if [ "${CONSOLE_AUTOLOGIN:-1}" = "1" ]; then
    log_info "Enabling root auto-login on the Proxmox console for CT ${CT_ID}..."
    pct exec "${CT_ID}" -- mkdir -p /etc/systemd/system/container-getty@1.service.d
    pct exec "${CT_ID}" -- tee /etc/systemd/system/container-getty@1.service.d/override.conf >/dev/null <<'GETTY_EOF'
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin root --noclear --keep-baud tty%I 115200,38400,9600 $TERM
GETTY_EOF
    pct exec "${CT_ID}" -- systemctl daemon-reload
    pct exec "${CT_ID}" -- systemctl restart container-getty@1.service || log_warn "Could not restart console getty; auto-login applies after the next CT reboot."
fi

# Write embedded installer directly into CT
log_info "Writing embedded installer & updater into CT ${CT_ID}..."
pct exec "${CT_ID}" -- tee /root/install-printguard-debian13-lxc.sh >/dev/null <<'INSTALLER_EOF'
#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/local/bin:$PATH"

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info() { echo -e "${BLUE}[INFO]${NC} $*"; }
log_ok()   { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_err()  { echo -e "${RED}[ERROR]${NC} $*"; }

if [ "$(id -u)" -ne 0 ]; then
    log_err "This installer must be run as root inside the LXC container."
    exit 1
fi

if [ -e /dev/dri/renderD128 ]; then
    log_ok "Found /dev/dri/renderD128 ($(stat -c 'mode=%a gid=%g' /dev/dri/renderD128))"
else
    log_info "/dev/dri/renderD128 not mapped — PrintGuard will run on CPU."
fi

getent group render >/dev/null && usermod -aG render root 2>/dev/null || true
getent group video >/dev/null && usermod -aG video root 2>/dev/null || true

log_info "Installing core build and runtime packages..."
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
    gnupg \
    git \
    build-essential \
    pkg-config \
    ffmpeg \
    libgl1 \
    libglib2.0-0 \
    pciutils \
    tar \
    jq

if ! command -v node >/dev/null 2>&1 || [ "$(node -v | cut -d'.' -f1 | tr -d 'v')" -lt 20 ]; then
    log_info "Installing Node.js 22..."
    curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
    apt-get install -y --no-install-recommends nodejs
fi
log_ok "Node.js $(node -v) installed."

if ! command -v uv >/dev/null 2>&1; then
    log_info "Installing Astral uv..."
    curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR="/usr/local/bin" sh
fi
log_ok "uv $(uv --version) ready."

INSTALL_DIR="/opt/printguard"
DATA_DIR="/var/lib/printguard"
REPO_URL="https://github.com/crashingtardis/PrintGuard-DebianLXC.git"

mkdir -p "${DATA_DIR}/recordings" "${DATA_DIR}/snapshots"
chmod 750 "${DATA_DIR}"

if [ -d "${INSTALL_DIR}/.git" ]; then
    log_info "Updating existing PrintGuard repo in ${INSTALL_DIR}..."
    git -C "${INSTALL_DIR}" pull --ff-only
else
    log_info "Cloning PrintGuard into ${INSTALL_DIR}..."
    rm -rf "${INSTALL_DIR}"
    git clone "${REPO_URL}" "${INSTALL_DIR}"
fi

cd "${INSTALL_DIR}"

MEDIAMTX_VERSION="$(sed -n 's|^FROM bluenviron/mediamtx:\([0-9.]*\).*|\1|p' "${INSTALL_DIR}/Dockerfile" 2>/dev/null | head -1)"
MEDIAMTX_VERSION="${MEDIAMTX_VERSION:-1.21.4}"
if [ ! -x /usr/local/bin/mediamtx ]; then
    log_info "Installing MediaMTX v${MEDIAMTX_VERSION}..."
    TMP_MTX=$(mktemp -d)
    curl -fsSL "https://github.com/bluenviron/mediamtx/releases/download/v${MEDIAMTX_VERSION}/mediamtx_v${MEDIAMTX_VERSION}_linux_amd64.tar.gz" -o "${TMP_MTX}/mediamtx.tar.gz"
    tar -xzf "${TMP_MTX}/mediamtx.tar.gz" -C /usr/local/bin mediamtx
    chmod +x /usr/local/bin/mediamtx
    rm -rf "${TMP_MTX}"
fi
log_ok "MediaMTX v${MEDIAMTX_VERSION} ready at /usr/local/bin/mediamtx."

log_info "Installing Python and syncing PrintGuard dependencies..."
# onnxruntime-ep-openvino aborts (heap corruption) at registration on some hosts; ONNX Runtime falls back to CPU without it.
UV_LINK_MODE=copy uv sync --locked --no-dev --no-install-package onnxruntime-ep-openvino --compile-bytecode
uv pip uninstall --python "${INSTALL_DIR}/.venv/bin/python" onnxruntime-ep-openvino >/dev/null 2>&1 || true
log_ok "Python environment ready at ${INSTALL_DIR}/.venv."

if [ -d "${INSTALL_DIR}/web" ]; then
    log_info "Building web dashboard..."
    cd "${INSTALL_DIR}/web"
    npm ci || npm install
    npm run build
    cd "${INSTALL_DIR}"
    log_ok "Web frontend built."
fi

log_info "Writing /etc/default/printguard..."
cat <<'EOF' > /etc/default/printguard
# PrintGuard Native LXC Environment (Debian 13)
DATA_DIR=/var/lib/printguard
MODEL_DIR=/opt/printguard/models
STATIC_DIR=/opt/printguard/web/dist
MEDIAMTX_BINARY=/usr/local/bin/mediamtx
MEDIAMTX_CONFIG=/opt/printguard/mediamtx.yml
PORT=8000
RTSP_PORT=8554
HLS_PORT=8888
MEDIAMTX_API=http://localhost:9997
MEDIAMTX_RTSP=rtsp://localhost:8554
PRINTGUARD_CAMERAS=auto
EOF

log_info "Installing systemd service /etc/systemd/system/printguard.service..."
cat <<'EOF' > /etc/systemd/system/printguard.service
[Unit]
Description=PrintGuard 3D Printer Watchdog
After=network.target
StartLimitIntervalSec=300
StartLimitBurst=10

[Service]
Type=simple
User=root
Group=root
WorkingDirectory=/opt/printguard
EnvironmentFile=-/etc/default/printguard
ExecStart=/opt/printguard/.venv/bin/printguard
Restart=always
RestartSec=3
LimitNOFILE=65535
MemoryMax=2G

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable printguard.service
INSTALLER_EOF

pct exec "${CT_ID}" -- tee /root/update-printguard-debian13.sh >/dev/null <<'UPDATER_EOF'
#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/local/bin:/usr/local/sbin:/root/.local/bin:$PATH"

INSTALL_DIR="/opt/printguard"
cd "${INSTALL_DIR}"

UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/oliverbravery/PrintGuard.git}"

ver() { grep -m1 '^version' pyproject.toml 2>/dev/null | sed -E 's/.*"(.*)"/\1/'; }

if [ "$(id -u)" -ne 0 ]; then
    echo "FAILED: This script must be run as root inside the LXC container." >&2
    exit 1
fi

BEFORE_SHA="$(git rev-parse HEAD 2>/dev/null || echo)"
VERSION_BEFORE="$(ver || true)"
echo ">>> Installed PrintGuard version before: ${VERSION_BEFORE:-unknown}"

echo ">>> [1/6] Fetching origin and upstream tags..."
ORIGIN_URL="$(git remote get-url origin 2>/dev/null || echo)"
if [ "${ORIGIN_URL}" != "${UPSTREAM_URL}" ]; then
    git remote get-url upstream >/dev/null 2>&1 || git remote add upstream "${UPSTREAM_URL}"
fi
git fetch --all --tags --prune 2>&1 | tail -3

LATEST_TAG="$(git for-each-ref --sort=-v:refname --format='%(refname:lstrip=2)' refs/tags | grep -E '^v[0-9]' | head -1 || true)"
echo ">>>     latest upstream release tag: ${LATEST_TAG:-none}"
if [ -n "${LATEST_TAG}" ] && ! git merge-base --is-ancestor "${LATEST_TAG}" origin/main 2>/dev/null; then
    echo "WARNING: origin/main does NOT contain ${LATEST_TAG} — your fork is behind upstream."
fi

echo ">>> [2/6] Fast-forwarding main to origin/main..."
git merge --ff-only origin/main
VERSION_AFTER="$(ver || true)"
echo ">>>     HEAD now: $(git rev-parse --short HEAD), version: ${VERSION_AFTER:-unknown}"

echo ">>> [3/6] Syncing Python and locked dependencies via uv..."
# onnxruntime-ep-openvino aborts (heap corruption) at registration on some hosts; ONNX Runtime falls back to CPU without it.
UV_LINK_MODE=copy uv sync --locked --no-dev --no-install-package onnxruntime-ep-openvino --compile-bytecode
uv pip uninstall --python "${INSTALL_DIR}/.venv/bin/python" onnxruntime-ep-openvino >/dev/null 2>&1 || true

echo ">>> [4/6] Building web frontend..."
if [ -d "${INSTALL_DIR}/web" ]; then
    if [ -n "$(git diff --name-only "${BEFORE_SHA:-HEAD^}" HEAD -- web/package.json web/package-lock.json 2>/dev/null || true)" ] || [ ! -d "${INSTALL_DIR}/web/node_modules" ]; then
        (cd web && npm ci --no-audit --no-fund 2>&1 | tail -8)
    fi
    (cd web && npm run build 2>&1 | tail -20)
fi

echo ">>> [5/6] Checking MediaMTX..."
WANT_MTX="$(sed -n 's|^FROM bluenviron/mediamtx:\([0-9.]*\).*|\1|p' Dockerfile 2>/dev/null | head -1 || true)"
HAVE_MTX="$(/usr/local/bin/mediamtx --version 2>/dev/null | tr -d v || true)"
echo ">>>     installed ${HAVE_MTX:-none}, Dockerfile pins ${WANT_MTX:-unknown}"
if [ -n "${WANT_MTX}" ] && [ "${HAVE_MTX}" != "${WANT_MTX}" ]; then
    TMP_MTX="$(mktemp -d)"
    URL="https://github.com/bluenviron/mediamtx/releases/download/v${WANT_MTX}/mediamtx_v${WANT_MTX}_linux_amd64.tar.gz"
    curl -fsSL "${URL}" -o "${TMP_MTX}/mediamtx.tar.gz"
    tar -xzf "${TMP_MTX}/mediamtx.tar.gz" -C "${TMP_MTX}" mediamtx
    install -m 0755 "${TMP_MTX}/mediamtx" /usr/local/bin/mediamtx
    rm -rf "${TMP_MTX}"
    echo ">>>     MediaMTX updated to $(/usr/local/bin/mediamtx --version)"
fi

echo ">>> [6/6] Restarting printguard.service..."
systemctl restart printguard
sleep 5
systemctl status printguard --no-pager -l | head -20
echo ">>> Done: ${VERSION_BEFORE:-unknown} -> ${VERSION_AFTER:-unknown}"
UPDATER_EOF

pct exec "${CT_ID}" -- chmod +x /root/install-printguard-debian13-lxc.sh /root/update-printguard-debian13.sh

# Run installer and start service
log_info "Running PrintGuard installer inside CT ${CT_ID} (this may take a few minutes)..."
pct exec "${CT_ID}" -- /root/install-printguard-debian13-lxc.sh

log_info "Starting printguard.service inside CT ${CT_ID}..."
pct exec "${CT_ID}" -- systemctl start printguard
sleep 3
pct exec "${CT_ID}" -- systemctl is-active --quiet printguard && log_ok "printguard.service is active!" || log_warn "printguard.service did not report active; check 'pct exec ${CT_ID} -- journalctl -u printguard -n 30'."

CT_DISPLAY_IP="${CT_IP%/*}"
if [ "${CT_IP,,}" = "dhcp" ]; then
    CT_DISPLAY_IP=$(pct exec "${CT_ID}" -- hostname -I | awk '{print $1}')
fi

echo ""
echo -e "${GREEN}====================================================${NC}"
echo -e "${GREEN}PrintGuard LXC (CT ${CT_ID}) is installed and running!${NC}"
echo -e "${GREEN}Dashboard URL: http://${CT_DISPLAY_IP}:8000${NC}"
echo -e "To update later: ${BLUE}pct exec ${CT_ID} -- /root/update-printguard-debian13.sh${NC}"
echo -e "${GREEN}====================================================${NC}"
