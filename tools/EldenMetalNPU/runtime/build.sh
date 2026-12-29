#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p ../build
flags=(-arch arm64 -mmacosx-version-min=14.4 -std=c++17 -O3 -Wall -Wextra -Werror)
xcrun clang++ "${flags[@]}" broker.cpp -o ../build/elden-matrixd -framework IOKit -framework CoreFoundation
xcrun clang++ "${flags[@]}" -DELDEN_CUSTOM_LAYER -fobjc-arc CoreProbe.mm -o ../build/coreprobe -framework CoreML -framework Foundation
xcrun clang++ "${flags[@]}" -fobjc-arc MatrixProbe.mm -o ../build/matrixprobe -framework Metal -framework Foundation
xcrun clang++ "${flags[@]}" -DELDEN_SYSTEM_ONLY -fobjc-arc MatrixProbe.mm -o ../build/ordinary -framework Metal -framework Foundation
xcrun clang++ "${flags[@]}" -fobjc-arc Rectangular.mm -o ../build/rectangular -framework Metal -framework Foundation
xcrun clang++ "${flags[@]}" -dynamiclib -fobjc-arc TrialDevice.mm -o ../build/select.dylib -framework IOKit -framework Foundation -framework Metal
xcrun clang++ "${flags[@]}" -fobjc-arc GridProbe.mm -o ../build/gridprobe -framework Metal -framework Foundation
xcrun clang++ "${flags[@]}" -fobjc-arc GraphProbe.mm -o ../build/graphprobe -framework Metal -framework Foundation
xcrun clang++ "${flags[@]}" -fobjc-arc ArrayProbe.mm -o ../build/arrayprobe -framework MetalPerformanceShadersGraph -framework MetalPerformanceShaders -framework Metal -framework Foundation
xcrun clang++ -arch arm64 -mmacosx-version-min=15.0 -std=c++17 -O3 -Wall -Wextra -Werror -fobjc-arc -dynamiclib StageModel.mm -o ../build/stage.dylib -framework CoreML -framework Foundation
xcrun clang++ "${flags[@]}" -fobjc-arc SimdProbe.mm -o ../build/simdprobe -framework Metal -framework Foundation
xcrun clang++ "${flags[@]}" -fobjc-arc PlaneProbe.mm -o ../build/planeprobe -framework Metal -framework Foundation
xcrun clang++ "${flags[@]}" -fobjc-arc ConvProbe.mm -o ../build/convprobe -framework Metal -framework Foundation
xcrun clang++ "${flags[@]}" -fobjc-arc DmaProbe.mm -o ../build/dmaprobe -framework Metal -framework Foundation -framework IOKit
xcrun clang++ "${flags[@]}" -fobjc-arc VectorProbe.mm -o ../build/vectorprobe -framework Metal -framework Foundation
xcrun clang++ "${flags[@]}" CPUProbe.cpp -o ../build/cpucompare
xcrun clang++ "${flags[@]}" -fobjc-arc Standard.mm -o ../build/standardprobe -framework CoreML -framework MetalPerformanceShaders -framework Metal -framework Foundation
for app in ordinary rectangular standardprobe; do
    symbols=$(nm -u "../build/$app")
    grep -q '_MTLCreateSystemDefaultDevice' <<<"$symbols"
    if grep -E ' _(socket|connect|dlopen|IOConnect.*)$' <<<"$symbols"; then exit 1; fi
done
xcrun clang++ "${flags[@]}" BatchProbe.cpp -o ../build/batchprobe
xcrun clang++ "${flags[@]}" -fobjc-arc MPSProbe.mm -o ../build/mpsprobe -framework MetalPerformanceShaders -framework Metal -framework Foundation
xcrun clang++ "${flags[@]}" -fobjc-arc MPSLayouts.mm -o ../build/mpslayouts -framework MetalPerformanceShaders -framework Metal -framework Foundation
codesign -fs - ../build/mpslayouts
xcrun clang++ -arch arm64e -mmacosx-version-min=27.0 -std=c++17 -O3 -Wall -Wextra -Werror -DELDEN_ISOLATED_DRIVER -fobjc-arc MatrixProbe.mm -o ../build/routeprobe -framework IOKit -framework Foundation -framework Metal
xcrun clang++ -arch arm64e -mmacosx-version-min=27.0 -std=c++17 -O3 -Wall -Wextra -Werror -fobjc-arc GPUProbe.mm -o ../build/gpucompare -framework Metal -framework Foundation -framework IOKit
