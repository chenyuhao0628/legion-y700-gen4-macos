#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# No tablet access. Always supply a disposable copy of the writable guest.
set -euo pipefail
[[ $(uname -sm) == 'Darwin arm64' && $# == 3 && -f "$2" && -f "$3" ]] || exit 2
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/vz.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>com.apple.security.virtualization</key><true/></dict></plist>
PLIST
xcrun swiftc -O "$here/mac-smoke.swift" -o "$tmp/mac-smoke"
codesign --force --sign - --entitlements "$tmp/vz.plist" "$tmp/mac-smoke"
"$tmp/mac-smoke" "$@"
