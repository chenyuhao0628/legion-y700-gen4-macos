#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
source ../TinyASR/native.sh
sources=("${tiny_flags[@]}" ../EldenPluginContract.swift KeyboardPackEngine.swift FocusPolicy.swift KeyClickPlayer.swift FocusProbe.swift Lexicon.swift Preferences.swift DoubaoVoice.swift ShortcutPad.swift NumberPad.swift WingGeometry.swift SplitKeyboard.swift SymbolPager.swift)
swiftc -parse-as-library -O "${sources[@]}" tests/TypingTests.swift tests/PackTests.swift tests/FocusTests.swift tests/ShortcutTests.swift tests/NumberPadTests.swift -o "$out/typing"
"$out/typing"
if [[ "${1:-}" == --ui ]]; then
    swiftc -parse-as-library "${sources[@]}" tests/ShortcutWindowTests.swift -o "$out/window"
    "$out/window"
    # Append a test-only entry point with access to the private canvas and panel types.
    sed '/^@main$/d' EldenFullKeyboard.swift > "$out/SplitWindows.swift"
    cat tests/SplitWindowTests.swift >> "$out/SplitWindows.swift"
    swiftc -parse-as-library "${sources[@]}" "$out/SplitWindows.swift" -o "$out/split"
    "$out/split"
fi
