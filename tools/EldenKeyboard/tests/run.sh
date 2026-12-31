#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
source ../TinyASR/native.sh
sources=("${tiny_flags[@]}" FocusPolicy.swift KeyClickPlayer.swift FocusProbe.swift Lexicon.swift Preferences.swift DoubaoVoice.swift SystemDictation.swift ShortcutPad.swift NumberPad.swift)
swiftc -parse-as-library -O "${sources[@]}" tests/TypingTests.swift tests/FocusTests.swift tests/ShortcutTests.swift tests/NumberPadTests.swift tests/SystemDictationTests.swift -o "$out/typing"
"$out/typing"
if [[ "${1:-}" == --ui ]]; then
    swiftc -parse-as-library "${sources[@]}" tests/ShortcutWindowTests.swift -o "$out/window"
    "$out/window"
fi
