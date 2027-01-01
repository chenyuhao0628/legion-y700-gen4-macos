#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Fast TB322FC (`elden`) installer image relinker with automatic UI source-hash rebuild,
# ELF/compliance/parity/13-screen non-blank QEMU smoke, and final v2/GKI-v4 unpack audit.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="${1:?Usage: $0 <work_dir> [kobj_relink_src] [linux_src]}"
KOBJ_SRC="${2:-/data/elden-macos/installer-v110/kobj-relink}"
LINUX_SRC="${3:-/data/elden-macos/installer-v110/linux-src}"
DTB_SRC="${DTB_SRC:-$WORK/sm8750-lenovo-elden.dtb}"
V2_IMAGE_SRC="${V2_IMAGE_SRC:-$WORK/Image-v2}"
OUT_MODULES_SRC="${OUT_MODULES_SRC:-$WORK/out-modules}"
ELDEN_REPO="${ELDEN_REPO:-/data/elden-macos/legion-y700-gen4-macos}"
UP_REPO="${UP_REPO:-/data/elden-macos/onepluspad-2pro-macos-v1.1.0}"
UI_CACHE="${UI_CACHE:-/data/elden-macos/inputs/installer-ui}"
PREBUILT_SUMS="${PREBUILT_SUMS:-$WORK/prebuilt.sha256}"
BUILDER_PY="${BUILDER_PY:-$ELDEN_REPO/scripts/builder/elden-installer-build.py}"
INNER_SH="${INNER_SH:-$SCRIPT_DIR/elden-fast-relink-inner.sh}"
DOCKER_IMG="${DOCKER_IMG:-erhai-macos-build:72bd104aabefd5bd}"
VERSION="${VERSION:-v1.1.1-elden}"
RELEASE_URL="${RELEASE_URL:-https://github.com/chenyuhao0628/legion-y700-gen4-macos/releases/download/${VERSION}}"
JOBS="${JOBS:-$(nproc)}"
HOST_UID="$(id -u)"
HOST_GID="$(id -g)"

test -f "$PREBUILT_SUMS" || { echo "ERROR: missing PREBUILT_SUMS=$PREBUILT_SUMS" >&2; exit 1; }
test -d "$UI_CACHE/ui-sysroot" || { echo "ERROR: missing UI_CACHE=$UI_CACHE/ui-sysroot" >&2; exit 1; }
test -f "$UI_CACHE/tools/usr/bin/qemu-aarch64-static" || { echo "ERROR: missing qemu-aarch64-static in $UI_CACHE" >&2; exit 1; }
test -f "$INNER_SH" || { echo "ERROR: missing INNER_SH=$INNER_SH" >&2; exit 1; }

T0=$(date +%s)
TMP_KOBJ="/tmp/kobj-fast-relink-$$"
trap 'rm -rf "$TMP_KOBJ"' EXIT

rm -rf "$WORK/linux-src"
mkdir -p "$WORK/linux-src" "$UI_CACHE/ui-obj"
cp -a "$KOBJ_SRC" "$TMP_KOBJ"
if [ "$(readlink -f "$DTB_SRC")" != "$(readlink -f "$WORK/sm8750-lenovo-elden.dtb")" ]; then
  cp -L "$DTB_SRC" "$WORK/sm8750-lenovo-elden.dtb"
fi
if [ "$(readlink -f "$V2_IMAGE_SRC")" != "$(readlink -f "$WORK/Image-v2")" ]; then
  cp -L "$V2_IMAGE_SRC" "$WORK/Image-v2"
fi
if [ "$(readlink -f "$PREBUILT_SUMS")" != "$(readlink -f "$WORK/prebuilt.sha256")" ]; then
  cp -L "$PREBUILT_SUMS" "$WORK/prebuilt.sha256"
fi

MOD_LIST=$(ls -1 "$OUT_MODULES_SRC"/*.ko 2>/dev/null | xargs -r -n1 basename | sort | paste -sd, -)

docker run --rm \
  -e "VERSION=$VERSION" \
  -e "RELEASE_URL=$RELEASE_URL" \
  -e "MOD_LIST=$MOD_LIST" \
  -e "JOBS=$JOBS" \
  -e "HOST_UID=$HOST_UID" \
  -e "HOST_GID=$HOST_GID" \
  -v "$WORK:/work" \
  -v "$LINUX_SRC:/work/linux-src:ro" \
  -v "$TMP_KOBJ:/work/kobj-fast" \
  -v "$ELDEN_REPO:/elden-repo:ro" \
  -v "$UP_REPO:/up-repo:ro" \
  -v "$UI_CACHE:/ui-cache" \
  -v "$BUILDER_PY:/work/a/b/elden-installer-build.py:ro" \
  -v "$INNER_SH:/work/a/b/inner.sh:ro" \
  "$DOCKER_IMG" /work/a/b/inner.sh

echo "FAST_RELINK_TOTAL_SECONDS=$(( $(date +%s) - T0 ))"
