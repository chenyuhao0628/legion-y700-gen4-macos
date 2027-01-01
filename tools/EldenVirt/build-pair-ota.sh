#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build the companion in isolation. Do not replace the stock elden-ota.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=$1
[[ ! -e "$out" && ! -L "$out" ]] || exit 2
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/../EldenOta/elden-ota.swift" "$tmp/main.swift"
flags=(-D ELDEN_PAIR_OTA)
if [[ "$2" == test ]]; then
    flags+=(-D ELDEN_PAIR_TEST)
elif [[ "$2" != device ]]; then
    echo 'usage: build-pair-ota.sh NEW_OUTPUT test|device' >&2
    exit 2
fi
xcrun swiftc -O -target arm64-apple-macos15.0 "${flags[@]}" \
    -framework CryptoKit -framework Foundation -framework IOKit \
    "$tmp/main.swift" "$here/PairUpdate.swift" -o "$tmp/elden-pair"
codesign --force --sign - "$tmp/elden-pair"
codesign --verify --strict "$tmp/elden-pair"
cp "$tmp/elden-pair" "$out"
