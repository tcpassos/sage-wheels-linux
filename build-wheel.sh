#!/usr/bin/env bash
# build-wheel.sh — Build a Linux SageAttention wheel in the current environment.
#
# Required environment variables:
#   SM
#   TORCH_CUDA_ARCH_LIST
#   SAGE_REF
#   OUT_DIR
#
# Optional environment variables:
#   MAX_JOBS       (default: 4)
#   SKIP_APT=1     Skip apt-get install of git + ca-certificates
#   SKIP_PIP_DEPS=1 Skip pip install --upgrade pip wheel setuptools
#   SRC_DIR        (default: /tmp/sage)
#   WHEEL_TMP      (default: /tmp/wheel)

set -euo pipefail

: "${SM:?SM is required}"
: "${TORCH_CUDA_ARCH_LIST:?TORCH_CUDA_ARCH_LIST is required}"
: "${SAGE_REF:?SAGE_REF is required}"
: "${OUT_DIR:?OUT_DIR is required}"

MAX_JOBS="${MAX_JOBS:-4}"
SRC_DIR="${SRC_DIR:-/tmp/sage}"
WHEEL_TMP="${WHEEL_TMP:-/tmp/wheel}"

mkdir -p "$OUT_DIR"

if [ -z "${SKIP_APT:-}" ] && command -v apt-get >/dev/null 2>&1; then
    echo "==> apt deps"
    if [ "$(id -u)" -eq 0 ]; then
        apt-get update -qq || true
        apt-get install -y -qq --no-install-recommends git ca-certificates || true
    elif command -v sudo >/dev/null 2>&1; then
        sudo apt-get update -qq || true
        sudo apt-get install -y -qq --no-install-recommends git ca-certificates || true
    else
        echo "    non-root and sudo not available; skipping apt install"
    fi
fi

if [ -z "${SKIP_PIP_DEPS:-}" ]; then
    echo "==> pip deps"
    pip install -q --upgrade pip wheel setuptools
fi

echo "==> clone thu-ml/SageAttention @ $SAGE_REF"
if [ ! -d "$SRC_DIR/.git" ]; then
    rm -rf "$SRC_DIR"
    git clone https://github.com/thu-ml/SageAttention.git "$SRC_DIR"
fi

cd "$SRC_DIR"
git fetch --all --tags -q || true
echo "==> clean stale build artifacts from previous SM builds"
git reset -q --hard HEAD
git clean -fdxq
git -c advice.detachedHead=false checkout -q "$SAGE_REF"
COMMIT="$(git rev-parse HEAD)"
echo "    commit: $COMMIT"

# Every wheel of one release must come from the same commit: record it, and
# refuse to mix commits in the same OUT_DIR.
# The commit file is written only after a wheel is produced (see the end).
if [ -f "$OUT_DIR/SAGE_COMMIT" ]; then
    if [ "$(cat "$OUT_DIR/SAGE_COMMIT")" != "$COMMIT" ]; then
        echo "ERROR: $OUT_DIR already holds wheels from commit $(cat "$OUT_DIR/SAGE_COMMIT"); empty it first."
        exit 1
    fi
elif compgen -G "$OUT_DIR/sageattention-*.whl" >/dev/null; then
    echo "ERROR: $OUT_DIR holds wheels of unknown commit (no SAGE_COMMIT); empty it first."
    exit 1
fi

echo "==> torch sanity"
python -c "import torch; print(\"torch=\"+torch.__version__, \"cuda=\"+(torch.version.cuda or \"none\"))"

# PyTorch 2.13+ headers need C++20, but SageAttention 2.x's setup.py hardcodes
# -std=c++17 for both the host compiler and nvcc. Switch it in the throwaway
# checkout (reset above on every build) when the installed torch needs it.
if python -c "import sys, torch; v = tuple(int(x) for x in torch.__version__.split('+')[0].split('.')[:2]); sys.exit(0 if v >= (2, 13) else 1)"; then
    echo "==> torch >= 2.13: building with -std=c++20"
    sed -i 's/-std=c++17/-std=c++20/g' setup.py
    if ! grep -q -- '-std=c++20' setup.py || grep -q -- '-std=c++17' setup.py; then
        echo "ERROR: could not switch setup.py to C++20"
        exit 1
    fi
fi

# The sm90 extension links with -lcuda (the driver library). A host without an
# NVIDIA driver (CPU-only pod, CI runner, docker build) has no libcuda.so, so
# link against the toolkit's stub instead. LIBRARY_PATH is only used at link
# time; the wheel records libcuda.so.1 and loads the real driver at runtime.
CUDA_ROOT="${CUDA_HOME:-/usr/local/cuda}"
for stub_dir in "$CUDA_ROOT/lib64/stubs" "$CUDA_ROOT/targets/x86_64-linux/lib/stubs"; do
    if [ -f "$stub_dir/libcuda.so" ]; then
        export LIBRARY_PATH="$stub_dir${LIBRARY_PATH:+:$LIBRARY_PATH}"
        echo "==> linking against libcuda stub in $stub_dir"
        break
    fi
done
case ":${LIBRARY_PATH:-}:" in
    *stubs*) ;;
    *) echo "WARN: no libcuda stub under $CUDA_ROOT; the sm90 link needs libcuda.so (NVIDIA driver)" ;;
esac

echo "==> pip wheel (TORCH_CUDA_ARCH_LIST=$TORCH_CUDA_ARCH_LIST, MAX_JOBS=$MAX_JOBS)"
mkdir -p "$WHEEL_TMP"
pip wheel . --no-build-isolation --no-deps -w "$WHEEL_TMP"

shopt -s nullglob
wheels=( "$WHEEL_TMP"/sageattention-*.whl )
shopt -u nullglob
WHL="${wheels[0]:-}"
if [ -z "$WHL" ]; then
    echo "ERROR: no wheel produced"
    exit 1
fi
BASE="$(basename "$WHL")"
echo "    produced: $BASE"

# Rename injecting PEP 427 build tag = $SM before the python tag.
# Pattern: sageattention-<ver>-<pytag>-<abitag>-<plat>.whl
#     ->   sageattention-<ver>-<SM>-<pytag>-<abitag>-<plat>.whl
NEW="$(echo "$BASE" | sed -E "s/^(sageattention-[^-]+)-(cp[0-9]+)/\1-${SM}-\2/")"
if [ "$NEW" = "$BASE" ]; then
    echo "ERROR: rename did not match expected pattern on $BASE"
    exit 1
fi

cp "$WHL" "$OUT_DIR/$NEW"
echo "$COMMIT" > "$OUT_DIR/SAGE_COMMIT"
chown "$(stat -c %u:%g "$OUT_DIR")" "$OUT_DIR/$NEW" "$OUT_DIR/SAGE_COMMIT" || true
echo "==> done: $NEW"
