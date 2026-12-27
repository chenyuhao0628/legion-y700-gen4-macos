#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
swiftc -parse-as-library -O FocusPolicy.swift Lexicon.swift Preferences.swift tests/TypingTests.swift -o "$out/typing"
"$out/typing"
