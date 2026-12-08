#!/usr/bin/env bash
# ==============================================================================
# Create PrintGuard LXC Container on Proxmox VE Host (Debian 13 Trixie)
# Run this script directly on the Proxmox VE host (e.g. via SSH or PVE shell).
#
# OS: Debian 13 (trixie)
# Optional: Intel iGPU sharing (/dev/dri/renderD128)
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
for i in {1..15}; do
    if pct exec "${CT_ID}" -- ping -c 1 -W 2 1.1.1.1 >/dev/null 2>&1; then
        log_ok "Network is online inside CT ${CT_ID}."
        break
    fi
    sleep 2
done

echo ""
echo -e "${GREEN}====================================================${NC}"
echo -e "${GREEN}Container ${CT_ID} created and started successfully!${NC}"
echo -e "${GREEN}IP: ${CT_IP%/*}${NC}"
echo ""
echo -e "Next steps to install PrintGuard inside CT ${CT_ID}:"
echo -e "1) Push the Debian 13 installer script into the container:"
echo -e "   ${BLUE}pct push ${CT_ID} install-printguard-debian13-lxc.sh /root/install-printguard-debian13-lxc.sh${NC}"
echo -e "2) Enter the container and run it:"
echo -e "   ${BLUE}pct enter ${CT_ID}${NC}"
echo -e "   ${BLUE}chmod +x /root/install-printguard-debian13-lxc.sh && /root/install-printguard-debian13-lxc.sh${NC}"
echo -e "3) Start the service:"
echo -e "   ${BLUE}systemctl start printguard${NC}"
echo -e "${GREEN}====================================================${NC}"
