#!/usr/bin/env bash
# ==============================================================================
# Update PrintGuard Native LXC Installation (CT 128, AMD Strix Halo / ROCm)
# Run inside the container: bash /opt/printguard/proxmox/update-printguard.sh
#
# Why this script is wordier than a "git pull && npm build && restart":
#   * origin is the FORK. A plain `git pull` silently succeeds while the fork is
#     behind upstream, so you stay on the old version. Step 1 now checks upstream.
#   * pip/uv must never install stock `onnxruntime`, it would overwrite the
#     `onnxruntime-migraphx` wheel that provides MIGraphXExecutionProvider.
#     So the project is installed --no-deps and the dependencies are installed
#     from uv.lock minus onnxruntime (see step 4).
#   * upstream may raise requires-python past Ubuntu 24.04's frozen 3.12.3.
#     Step 3 rebuilds the venv on a uv-managed CPython when that happens.
#   * the shipped mediamtx.yml needs a MediaMTX at least as new as the one the
#     Dockerfile bundles (3.1.x config uses the `moq:` field -> needs >=1.19).
# ==============================================================================
set -uo pipefail
export PATH="/opt/rocm/bin:/usr/local/bin:/usr/local/sbin:/root/.local/bin:$PATH"

INSTALL_DIR="/opt/printguard"
cd "${INSTALL_DIR}" || exit 1

UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/oliverbravery/PrintGuard.git}"
MIGRAPHX_WHEEL="${MIGRAPHX_WHEEL:-https://repo.radeon.com/rocm/manylinux/rocm-rel-7.2.4/onnxruntime_migraphx-1.23.2-cp312-cp312-manylinux_2_27_x86_64.manylinux_2_28_x86_64.whl}"
# Extra runtime packages pyproject does not list but this AMD install needs;
# pinned from uv.lock when the lock has them.
EXTRA_DEPS=("pydantic-settings" "coloredlogs" "flatbuffers" "protobuf" "sympy")
# Known-good pin for the onnxruntime-migraphx wheel.
CONSTRAINTS=("numpy<2.2")

ver() { grep -m1 '^version' pyproject.toml 2>/dev/null | sed -E 's/.*"(.*)"/\1/'; }
die() { echo "FAILED: $*" >&2; exit "${2:-1}"; }

BEFORE_SHA="$(git rev-parse HEAD 2>/dev/null || echo)"
VERSION_BEFORE="$(ver)"
echo ">>> Installed PrintGuard version before: ${VERSION_BEFORE:-unknown}"
git rev-parse --short HEAD >/dev/null 2>&1 && echo ">>> HEAD before: $(git rev-parse --short HEAD)"

# ---------------------------------------------------------------- 1. fetch
echo ">>> [1/7] Fetching fork (origin) and upstream tags..."
git remote get-url upstream >/dev/null 2>&1 || git remote add upstream "${UPSTREAM_URL}"
git fetch --all --tags --prune 2>&1 | tail -3
git merge-base --is-ancestor HEAD origin/main 2>/dev/null || \
  echo "WARNING: local HEAD is not an ancestor of origin/main (local commits or dirty tree). Not fast-forwarding."

LATEST_TAG="$(git for-each-ref --sort=-v:refname --format='%(refname:lstrip=2)' refs/tags | grep -E '^v[0-9]' | head -1)"
echo ">>>     latest upstream release tag: ${LATEST_TAG:-none}"
if [ -n "${LATEST_TAG}" ] && ! git merge-base --is-ancestor "${LATEST_TAG}" origin/main 2>/dev/null; then
  echo "WARNING: origin/main does NOT contain ${LATEST_TAG} - your fork is behind upstream."
  echo "         Merge upstream/${LATEST_TAG} into your fork on GitHub, then rerun this script."
  echo "         (This is why an update can 'succeed' without changing version.)"
fi

# ---------------------------------------------------------------- 2. checkout
echo ">>> [2/7] Fast-forwarding main to origin/main..."
if ! git merge --ff-only origin/main; then
  die "could not fast-forward (uncommitted changes or diverged history) - resolve manually, nothing was installed" 2
fi
VERSION_AFTER="$(ver)"
echo ">>>     HEAD now: $(git rev-parse --short HEAD), version: ${VERSION_AFTER}"
if [ "${VERSION_BEFORE}" = "${VERSION_AFTER}" ]; then
  echo ">>>     Version unchanged (${VERSION_BEFORE}) - rebuilding front end + deps anyway to be safe."
fi

# ---------------------------------------------------------------- 3. python
REQ="$(tr -d ' ' < .python-version 2>/dev/null)"
VENV_PY="$(.venv/bin/python -c 'import sys;print(".".join(map(str,sys.version_info[:3])))' 2>/dev/null || echo none)"
echo ">>> [3/7] Python: venv=${VENV_PY}, repo requires ${REQ:-unspecified}"
PY_OK="$(.venv/bin/python -c '
import re, sys
v = sys.version_info[:3]
ok = True
for part in "${REQ}".split(","):
    m = re.match(r"(>=|<=|==|<|>)([0-9.]+)", part.strip())
    if not m:
        continue
    op, w = m.group(1), tuple(int(x) for x in m.group(2).split("."))
    have = v[:len(w)]
    ok &= {">=": have >= w, "<": have < w, "==": have == w, ">": have > w, "<=": have <= w}[op]
print("yes" if ok else "no")
' 2>/dev/null || echo no)"
if [ "${PY_OK}" != "yes" ]; then
  PYMIN="$(grep -oE '[0-9]+\.[0-9]+' <<<"${REQ}" | head -1)"
  PYFULL="$(uv python list "${PYMIN}" 2>/dev/null | grep -m1 -oE "cpython-${PYMIN}\.[0-9]+-linux" | sed -E 's/cpython-|-linux//g')"
  [ -n "${PYFULL}" ] || die "no uv-managed CPython ${PYMIN} available; install one manually" 3
  TS="$(date +%Y%m%d-%H%M%S)"
  echo ">>>     venv python ${VENV_PY} does not satisfy ${REQ}: rebuilding venv on ${PYFULL}"
  systemctl stop printguard || die "could not stop printguard" 3
  mv .venv ".venv.old-${TS}" || die "could not move .venv aside" 3
  uv python install "${PYFULL}" || die "uv python install ${PYFULL} failed" 3
  uv venv --seed --python "${PYFULL}" "${INSTALL_DIR}/.venv" || die "uv venv failed" 3
  .venv/bin/pip install --no-deps "${MIGRAPHX_WHEEL}" || die "onnxruntime-migraphx wheel install failed" 3
fi

# ---------------------------------------------------------------- 4. python deps
echo ">>> [4/7] Installing project --no-deps, then dependencies (onnxruntime excluded on purpose)..."
VIRTUAL_ENV="${INSTALL_DIR}/.venv" uv pip install -e . --no-deps || die "editable install failed" 4
# Prefer the versions upstream actually tested (uv.lock). pyproject only carries lower
# bounds, and a fresh resolve happily installs a newer PyAV than upstream runs against:
# av 19 returns av.rational.AVRational where PrintGuard does int(), which kills every
# camera with "no frames from camera ... AVRational" (hit on 2026-12-08 after updating
# with the >= bounds). av is pinned back to the lock and the camera comes back.
export EXTRA_DEPS_STR="${EXTRA_DEPS[*]}"
mapfile -t DEPS < <(.venv/bin/python - <<'PY'
import os
import tomllib
from pathlib import Path

SKIP = {"onnxruntime", "onnxruntime-windowsml", "onnxruntime-ep-openvino",
        "pywin32", "pyobjc-framework-cocoa", "numpy"}
SKIP_PREFIX = ("wasdk-",)          # windows AI runtime
extras = os.environ.get("EXTRA_DEPS_STR", "").split()

lock = Path("uv.lock")
if lock.is_file():
    data = tomllib.loads(lock.read_text())
    pinned = {pkg["name"]: pkg["version"] for pkg in data["package"]}
    root = next(pkg for pkg in data["package"] if pkg["name"] == "printguard")
    for dep in root.get("dependencies", []):
        name = dep["name"]
        if name in SKIP or name.startswith(SKIP_PREFIX):
            continue                 # other platform, or AMD wheel supplies it
        print(f"{name}=={pinned[name]}" if name in pinned else name)
    for name in extras:
        print(f"{name}=={pinned[name]}" if name in pinned else name)
else:
    deps = tomllib.load(open("pyproject.toml", "rb"))["project"]["dependencies"]
    for req in deps:
        low = req.lower()
        if "win32" in low or "darwin" in low:
            continue
        if low.split(">=")[0].split("<")[0].strip().startswith("onnxruntime"):
            continue                 # provided by onnxruntime-migraphx
        print(req)
    print(*extras)
PY
)
[ "${#DEPS[@]}" -gt 0 ] || die "could not read dependencies from uv.lock/pyproject.toml" 4
echo ">>>     resolving ${#DEPS[@]} packages$( [ -f uv.lock ] && echo ' at uv.lock versions' )"
# uv takes constraints only as a file, never inline.
CONST_FILE="$(mktemp)"
printf '%s\n' "${CONSTRAINTS[@]}" > "${CONST_FILE}"
# DEPS already carries the extras (pinned when the lock knows them).
VIRTUAL_ENV="${INSTALL_DIR}/.venv" uv pip install --constraint "${CONST_FILE}" \
  "${DEPS[@]}" || { rm -f "${CONST_FILE}"; die "dependency install failed" 4; }
rm -f "${CONST_FILE}"
.venv/bin/python -c "import onnxruntime as o; p=o.get_available_providers(); assert 'MIGraphXExecutionProvider' in p, p; print('>>>     onnxruntime', o.__version__, p)" \
  || echo "WARNING: MIGraphXExecutionProvider missing - check onnxruntime-migraphx (step 4)"

# ---------------------------------------------------------------- 5. web
echo ">>> [5/7] Front end..."
if [ -n "$(git diff --name-only "${BEFORE_SHA:-HEAD^}" HEAD -- web/package.json web/package-lock.json 2>/dev/null)" ]; then
  echo ">>>     lockfile changed -> npm ci"
  (cd web && npm ci --no-audit --no-fund 2>&1 | tail -8) || die "npm ci failed" 5
else
  echo ">>>     lockfile unchanged -> skipping npm ci"
fi
(cd web && npm run build 2>&1 | tail -20) || die "web build failed" 5

# ---------------------------------------------------------------- 6. mediamtx
WANT_MTX="$(sed -n 's|^FROM bluenviron/mediamtx:\([0-9.]*\).*|\1|p' Dockerfile 2>/dev/null | head -1)"
HAVE_MTX="$(/usr/local/bin/mediamtx --version 2>/dev/null | tr -d v)"
echo ">>> [6/7] MediaMTX: installed ${HAVE_MTX:-none}, upstream bundles ${WANT_MTX:-unknown}"
if [ -n "${WANT_MTX}" ] && [ "${HAVE_MTX}" != "${WANT_MTX}" ]; then
  TMP="$(mktemp -d)"
  URL="https://github.com/bluenviron/mediamtx/releases/download/v${WANT_MTX}/mediamtx_v${WANT_MTX}_linux_amd64.tar.gz"
  curl -fsSL "${URL}" -o "${TMP}/mediamtx.tar.gz" && tar -xzf "${TMP}/mediamtx.tar.gz" -C "${TMP}" mediamtx \
    && install -m 0755 /usr/local/bin/mediamtx "/usr/local/bin/mediamtx.${HAVE_MTX:-old}" 2>/dev/null \
    && install -m 0755 "${TMP}/mediamtx" /usr/local/bin/mediamtx \
    || die "MediaMTX ${WANT_MTX} install failed" 6
  echo ">>>     MediaMTX -> $(/usr/local/bin/mediamtx --version) (previous kept as /usr/local/bin/mediamtx.${HAVE_MTX})"
fi

# ---------------------------------------------------------------- 7. restart
echo ">>> [7/7] Restarting printguard..."
systemctl restart printguard || die "service failed to start" 7
sleep 12
systemctl is-active printguard
journalctl -u printguard -n 25 --no-pager -o cat | grep -iE "engine started|inference ready|error|ERR:" | tail -8
echo ">>> API: $(curl -s --max-time 8 http://127.0.0.1:8000/api/v1/status)"
echo ">>> done: ${VERSION_BEFORE} -> $(ver)"
