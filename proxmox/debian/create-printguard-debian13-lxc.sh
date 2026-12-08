#!/usr/bin/env bash
# ==============================================================================
# Create PrintGuard LXC Container on Proxmox VE Host (Debian 13 Trixie)
# Single-command Proxmox-host script (can be run via bash -c "$(curl -fsSL ...)")
#
# OS: Debian 13 (trixie)
# Optional: Intel iGPU sharing (/dev/dri/renderD128)
# Auto-installs PrintGuard + updater inside the new CT from your Git repo.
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

echo -e "${GREEN}====================================================${NC}"
echo -e "${GREEN}  Create PrintGuard LXC Container (Debian 13)       ${NC}"
echo -e "${GREEN}====================================================${NC}"
echo ""

# Optional Intel iGPU check
PASS_IGPU="n"
if [ -e /dev/dri/renderD128 ]; then
    log_ok "Host render node detected (/dev/dri/renderD128)."
    read -r -p "Pass /dev/dri/renderD128 into the container for Intel iGPU? [y/N]: " PASS_IGPU
    PASS_IGPU=${PASS_IGPU:-n}
else
    log_info "No /dev/dri/renderD128 detected on host — container will use CPU."
fi

# Configuration parameters
read -r -p "Enter container ID [128]: " CT_ID
CT_ID=${CT_ID:-128}

read -r -p "Enter container hostname [printguard]: " CT_HOSTNAME
CT_HOSTNAME=${CT_HOSTNAME:-printguard}

read -r -p "Enter container RAM in MB [2048]: " CT_RAM
CT_RAM=${CT_RAM:-2048}

read -r -p "Enter container CPU cores [2]: " CT_CORES
CT_CORES=${CT_CORES:-2}

read -r -p "Enter disk size in GB [16]: " CT_DISK
CT_DISK=${CT_DISK:-16}
CT_DISK_SIZE="${CT_DISK//[!0-9]/}"

read -r -p "Enter storage pool [local-lvm]: " CT_STORAGE
CT_STORAGE=${CT_STORAGE:-local-lvm}

read -r -p "Enter network bridge [vmbr0]: " CT_BRIDGE
CT_BRIDGE=${CT_BRIDGE:-vmbr0}

read -r -p "Enter container IPv4 with CIDR (or 'dhcp') [192.168.68.128/22]: " CT_IP
CT_IP=${CT_IP:-192.168.68.128/22}

if [ "${CT_IP,,}" = "dhcp" ]; then
    NET_CONFIG="name=eth0,bridge=${CT_BRIDGE},ip=dhcp,firewall=0"
else
    read -r -p "Enter IPv4 gateway [192.168.68.1]: " CT_GW
    CT_GW=${CT_GW:-192.168.68.1}
    NET_CONFIG="name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP},gw=${CT_GW},firewall=0"
fi

# Raw Git repo base URL for fetching install/update scripts inside the CT
DEFAULT_REPO_BASE="${REPO_RAW_BASE:-}"
echo ""
log_info "To auto-install PrintGuard inside the new CT, enter the raw base URL of your Git repo"
log_info "where install-printguard-debian13-lxc.sh & update-printguard-debian13.sh are hosted"
log_info "(e.g. https://raw.githubusercontent.com/<user>/<repo>/main), or leave blank to skip:"
read -r -p "Raw Git repo base URL [${DEFAULT_REPO_BASE}]: " REPO_RAW_BASE
REPO_RAW_BASE="${REPO_RAW_BASE:-$DEFAULT_REPO_BASE}"
REPO_RAW_BASE="${REPO_RAW_BASE%/}"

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
if [[ "$PASS_IGPU" =~ ^[Yy]$ ]]; then
    CONF_FILE="/etc/pve/lxc/${CT_ID}.conf"
    RENDER_GID=$(stat -c '%g' /dev/dri/renderD128)
    log_info "Configuring /dev/dri/renderD128 (gid=${RENDER_GID}) in ${CONF_FILE}..."
    cat <<EOF >> "${CONF_FILE}"
# Intel iGPU render node passthrough
dev0: path=/dev/dri/renderD128,gid=${RENDER_GID},mode=0660
EOF
    log_ok "iGPU passthrough configured."
fi

# Start container
log_info "Starting container ${CT_ID}..."
pct start "${CT_ID}"
sleep 5

# Wait for network
log_info "Waiting for network connectivity inside container..."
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
    log_warn "Network check timed out inside CT ${CT_ID}. Continuing anyway..."
fi

# Auto-fetch and run PrintGuard installer inside the new container
if [ -n "${REPO_RAW_BASE}" ]; then
    log_info "Ensuring curl is installed inside CT ${CT_ID}..."
    pct exec "${CT_ID}" -- bash -c "command -v curl >/dev/null 2>&1 || (apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends curl ca-certificates)"

    AUTH_HEADER=""
    if [ -n "${GITHUB_TOKEN:-}" ]; then
        AUTH_HEADER="-H 'Authorization: token ${GITHUB_TOKEN}'"
    fi

    log_info "Fetching PrintGuard scripts from ${REPO_RAW_BASE} into CT ${CT_ID}..."
    pct exec "${CT_ID}" -- bash -c "set -euo pipefail
        curl -fsSL ${AUTH_HEADER} '${REPO_RAW_BASE}/install-printguard-debian13-lxc.sh' -o /root/install-printguard-debian13-lxc.sh
        curl -fsSL ${AUTH_HEADER} '${REPO_RAW_BASE}/update-printguard-debian13.sh' -o /root/update-printguard-debian13.sh
        chmod +x /root/install-printguard-debian13-lxc.sh /root/update-printguard-debian13.sh
    "
    log_ok "Scripts downloaded to /root/ inside CT ${CT_ID}."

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
else
    echo ""
    echo -e "${GREEN}====================================================${NC}"
    echo -e "${GREEN}Container ${CT_ID} created and started successfully!${NC}"
    echo -e "${GREEN}IP: ${CT_IP%/*}${NC}"
    echo ""
    echo -e "Next steps to install PrintGuard inside CT ${CT_ID}:"
    echo -e "1) Push the Debian 13 installer & updater into the container:"
    echo -e "   ${BLUE}pct push ${CT_ID} install-printguard-debian13-lxc.sh /root/install-printguard-debian13-lxc.sh${NC}"
    echo -e "   ${BLUE}pct push ${CT_ID} update-printguard-debian13.sh /root/update-printguard-debian13.sh${NC}"
    echo -e "2) Enter the container and run the installer:"
    echo -e "   ${BLUE}pct enter ${CT_ID}${NC}"
    echo -e "   ${BLUE}chmod +x /root/install-printguard-debian13-lxc.sh /root/update-printguard-debian13.sh${NC}"
    echo -e "   ${BLUE}/root/install-printguard-debian13-lxc.sh && systemctl start printguard${NC}"
    echo -e "${GREEN}====================================================${NC}"
fi
