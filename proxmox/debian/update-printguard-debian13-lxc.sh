#!/usr/bin/env bash
# ==============================================================================
# Update PrintGuard Native LXC Installation (Debian 13 Trixie)
# Run inside the container as root: bash /root/update-printguard-debian13.sh
# ==============================================================================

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

# 1. Fetch origin and upstream tags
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

# 2. Fast-forward checkout
echo ">>> [2/6] Fast-forwarding main to origin/main..."
git merge --ff-only origin/main
VERSION_AFTER="$(ver || true)"
echo ">>>     HEAD now: $(git rev-parse --short HEAD), version: ${VERSION_AFTER:-unknown}"

# 3. Sync Python & locked dependencies via uv
echo ">>> [3/6] Syncing Python and locked dependencies via uv..."
# onnxruntime-ep-openvino aborts (heap corruption) at registration on some hosts; ONNX Runtime falls back to CPU without it.
UV_LINK_MODE=copy uv sync --locked --no-dev --no-install-package onnxruntime-ep-openvino --compile-bytecode
uv pip uninstall --python "${INSTALL_DIR}/.venv/bin/python" onnxruntime-ep-openvino >/dev/null 2>&1 || true

# 4. Build web frontend
echo ">>> [4/6] Building web frontend..."
if [ -d "${INSTALL_DIR}/web" ]; then
    if [ -n "$(git diff --name-only "${BEFORE_SHA:-HEAD^}" HEAD -- web/package.json web/package-lock.json 2>/dev/null || true)" ] || [ ! -d "${INSTALL_DIR}/web/node_modules" ]; then
        (cd web && npm ci --no-audit --no-fund 2>&1 | tail -8)
    fi
    (cd web && npm run build 2>&1 | tail -20)
fi

# 5. Update MediaMTX if Dockerfile pins a newer version
WANT_MTX="$(sed -n 's|^FROM bluenviron/mediamtx:\([0-9.]*\).*|\1|p' Dockerfile 2>/dev/null | head -1 || true)"
HAVE_MTX="$(/usr/local/bin/mediamtx --version 2>/dev/null | tr -d v || true)"
echo ">>> [5/6] MediaMTX: installed ${HAVE_MTX:-none}, Dockerfile pins ${WANT_MTX:-unknown}"
if [ -n "${WANT_MTX}" ] && [ "${HAVE_MTX}" != "${WANT_MTX}" ]; then
    TMP_MTX="$(mktemp -d)"
    URL="https://github.com/bluenviron/mediamtx/releases/download/v${WANT_MTX}/mediamtx_v${WANT_MTX}_linux_amd64.tar.gz"
    curl -fsSL "${URL}" -o "${TMP_MTX}/mediamtx.tar.gz"
    tar -xzf "${TMP_MTX}/mediamtx.tar.gz" -C "${TMP_MTX}" mediamtx
    install -m 0755 "${TMP_MTX}/mediamtx" /usr/local/bin/mediamtx
    rm -rf "${TMP_MTX}"
    echo ">>>     MediaMTX updated to $(/usr/local/bin/mediamtx --version)"
fi

# 6. Restart & verify
echo ">>> [6/6] Restarting printguard.service..."
systemctl restart printguard
sleep 5
systemctl status printguard --no-pager -l | head -20
echo ">>> Done: ${VERSION_BEFORE:-unknown} -> ${VERSION_AFTER:-unknown}"
