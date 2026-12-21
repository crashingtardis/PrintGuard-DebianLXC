#!/usr/bin/env bash
# ==============================================================================
# PrintGuard Native LXC Installer (Proxmox VE + Debian 13 Trixie)
# Run inside a Debian 13 (trixie) LXC container as root.
#
# Optional: Intel iGPU passthrough via /dev/dri/renderD128 (falls back to CPU)
# Runtime: uv-managed Python venv, MediaMTX, Node.js 22 frontend build, systemd
# ==============================================================================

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

echo -e "${GREEN}====================================================${NC}"
echo -e "${GREEN}   PrintGuard Native LXC Installer (Debian 13)      ${NC}"
echo -e "${GREEN}====================================================${NC}"

# 1. Optional Intel GPU device check
if [ -e /dev/dri/renderD128 ]; then
    log_ok "Found /dev/dri/renderD128 ($(stat -c 'mode=%a gid=%g' /dev/dri/renderD128))"
else
    log_info "/dev/dri/renderD128 not mapped — PrintGuard will run on CPU."
fi

if getent group render >/dev/null; then
    usermod -aG render root 2>/dev/null || true
fi
if getent group video >/dev/null; then
    usermod -aG video root 2>/dev/null || true
fi

# 2. Core packages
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

# 3. Node.js 22 (for frontend build)
if ! command -v node >/dev/null 2>&1 || [ "$(node -v | cut -d'.' -f1 | tr -d 'v')" -lt 20 ]; then
    log_info "Installing Node.js 22..."
    curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
    apt-get install -y --no-install-recommends nodejs
fi
log_ok "Node.js $(node -v) installed."

# 4. Astral uv
if ! command -v uv >/dev/null 2>&1; then
    log_info "Installing Astral uv..."
    curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR="/usr/local/bin" sh
fi
log_ok "uv $(uv --version) ready."

# 5. Clone or update PrintGuard repository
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

# 6. Install MediaMTX binary (pinned to Dockerfile version)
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

# 7. Sync Python environment and dependencies via uv
log_info "Installing Python and syncing PrintGuard dependencies..."
# onnxruntime-ep-openvino aborts (heap corruption) at registration on some hosts; ONNX Runtime falls back to CPU without it.
UV_LINK_MODE=copy uv sync --locked --no-dev --no-install-package onnxruntime-ep-openvino --compile-bytecode
uv pip uninstall --python "${INSTALL_DIR}/.venv/bin/python" onnxruntime-ep-openvino >/dev/null 2>&1 || true
log_ok "Python environment ready at ${INSTALL_DIR}/.venv."

# 8. Build Web Dashboard
if [ -d "${INSTALL_DIR}/web" ]; then
    log_info "Building web dashboard..."
    cd "${INSTALL_DIR}/web"
    npm ci || npm install
    npm run build
    cd "${INSTALL_DIR}"
    log_ok "Web frontend built."
fi

# 9. Environment file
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

# 10. Systemd service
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

echo -e "${GREEN}====================================================${NC}"
echo -e "${GREEN}PrintGuard installation complete!${NC}"
echo -e "${GREEN}Start service with: systemctl start printguard${NC}"
echo -e "${GREEN}Check status with:  systemctl status printguard${NC}"
echo -e "${GREEN}View logs with:    journalctl -u printguard -f${NC}"
echo -e "${GREEN}Dashboard URL:     http://<container-ip>:8000${NC}"
echo -e "${GREEN}====================================================${NC}"
