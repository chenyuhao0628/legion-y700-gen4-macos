#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# macOS host test only. No socket or tablet connection required.
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -f "$tmp/check" "$tmp/wave" "$tmp/store" "$tmp/submission" "$tmp/trace" "$tmp/panel.metal"; rmdir "$tmp"' EXIT
xcrun clang++ -std=c++17 -O2 -Wall -Wextra -Werror -fsanitize=address,undefined \
    -fno-sanitize-recover=all test_panels.cpp -o "$tmp/check"
"$tmp/check"
xcrun clang++ -std=c++17 -O2 -Wall -Wextra -Werror -fsanitize=address,undefined \
    -fno-sanitize-recover=all test_wave.cpp -o "$tmp/wave"
"$tmp/wave"
xcrun clang++ -std=c++20 -O2 -Wall -Wextra -Werror -fsanitize=address,undefined \
    -fno-sanitize-recover=all test_submission.cpp -o "$tmp/submission"
if ! "$tmp/submission" 2>"$tmp/trace"; then
    cat "$tmp/trace" >&2
    exit 1
fi

# Optional. Requires a real Metal device. Use the exact production source.
if [[ "${1:-}" == --metal ]]; then
    sed -n '/static NSString \*panelSource=/,/^)msl";/{/static NSString/d;/^)msl";/d;p;}' PanelGPU.inc >"$tmp/panel.metal"
    xcrun clang++ -std=c++17 -O2 -Wall -Wextra -Werror -fobjc-arc test_array_store.mm \
        -o "$tmp/store" -framework Metal -framework Foundation
    "$tmp/store" "$tmp/panel.metal"
fi
