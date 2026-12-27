#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Usage: bash build_elden_face.sh upstream-tree output-dir [local-model-cache]
# Requires onnxruntime==1.24.4 for macOS arm64. Only --self-test runs at build time.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
upstream=$(cd "$1" && pwd)
mkdir -p "$2"
out=$(cd "$2" && pwd)
cache=""
if [ -n "${3:-}" ]; then cache=$(cd "$3" && pwd); fi
ort=$("${PYTHON:-python3}" -c 'import importlib.util; print(next(iter(importlib.util.find_spec("onnxruntime").submodule_search_locations)))')
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
fetch() {
    if [[ -n "$cache" && -f "$cache/$1" ]]; then
        cp "$cache/$1" "$1"
    else
        curl -fsSL --retry 2 --proto '=https' --proto-redir '=https' "$3" -o "$1"
    fi
    echo "$2  $1" | shasum -a 256 -c -
}
fetch onnxruntime_c_api.h 9ed0d7054a4e74249467365b25b415d36f51a44a6349e2a994a1812e4723d1e2 https://raw.githubusercontent.com/microsoft/onnxruntime/v1.24.4/include/onnxruntime/core/session/onnxruntime_c_api.h
fetch onnxruntime_ep_c_api.h e94ac3490697bdb107844fa9d403952ee7136134132a057eae5c1207b57ce352 https://raw.githubusercontent.com/microsoft/onnxruntime/v1.24.4/include/onnxruntime/core/session/onnxruntime_ep_c_api.h
fetch yunet.onnx 8f2383e4dd3cfbb4553ea8718107fc0423210dc964f9f4280604804ed2552fa4 https://media.githubusercontent.com/media/opencv/opencv_zoo/main/models/face_detection_yunet/face_detection_yunet_2023mar.onnx
fetch sface.onnx 0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79 https://media.githubusercontent.com/media/opencv/opencv_zoo/main/models/face_recognition_sface/face_recognition_sface_2021dec.onnx
fetch yunet.LICENSE c83b8120c50ccbd4c4f96edf53141bdd566ebb8f8e9227e415326aa1b1aba958 https://cdn.jsdelivr.net/gh/opencv/opencv_zoo@main/models/face_detection_yunet/LICENSE
fetch sface.LICENSE cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30 https://cdn.jsdelivr.net/gh/opencv/opencv_zoo@main/models/face_recognition_sface/LICENSE
cp "$ort/LICENSE" onnxruntime.LICENSE
cp "$ort/capi/libonnxruntime.1.24.4.dylib" .
cp "$here/EldenFace.mm" "$here/FaceCapture.h" .
clang++ -std=c++17 -I"$here/.." "$here/test_template.cpp" -o test-template
./test-template
camera="$upstream/userland/camera"
flags=(-target arm64-apple-macos26.0 -DERHAI_BOARD_ELDEN=1 -I"$upstream/drivers/soc/camera" -I"$camera" -O3 -fobjc-arc -fblocks)
clang "${flags[@]}" -c "$camera/CameraClient.m" -o CameraClient.o
clang++ "${flags[@]}" -std=c++17 EldenFace.mm CameraClient.o libonnxruntime.1.24.4.dylib -framework AppKit -framework Foundation -framework CoreGraphics -framework IOKit -Wl,-rpath,@loader_path -o elden-face
codesign --force --sign - libonnxruntime.1.24.4.dylib
codesign --force --sign - elden-face
./elden-face --self-test
install -m755 elden-face libonnxruntime.1.24.4.dylib "$out/"
install -m644 ./*.onnx ./*.LICENSE "$out/"
"$out/elden-face" --self-test
