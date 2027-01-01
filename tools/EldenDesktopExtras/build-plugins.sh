#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Populate a staged plugin/ directory with just the selected role and its helpers.
set -euo pipefail
role="${1:?expected a desktop role}"
assets="$(cd "${2:?expected plugin staging directory}" && pwd)"
cd "$(dirname "$0")"
source ./compile.sh
desktop_id_prefix=org.elden.desktop
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

applet() {
    local name="$1" source="$2" icon="$3" title="$4"
    local js="$work/$name.js"
    echo "var eldenRole = '$name'" > "$js"
    cat "$source.js" >> "$js"
    if [[ "$source" == Display ]]; then cat layout.js >> "$js"; fi
    compile "$work/$name" "$assets/$name.app" "$name" "$icon"
    local plist="$assets/$name.app/Contents/Info.plist"
    plutil -replace CFBundleDisplayName -string "$title" "$plist"
    plutil -replace NSAppleEventsUsageDescription -string '控制窗口布局和手势操作' "$plist"
    plutil -replace LSUIElement -bool YES "$plist"
}

case "$role" in
    gestures)
        applet strip tablet '' "Y700 手势服务"
        applet gestures Gestures Gestures "Y700 全面屏手势"
        ;;
    library) applet library tablet '' "Y700 触控应用库" ;;
    windows)
        applet windows fullscreen '' "Y700 窗口管理"
        mkdir -p "$assets/windows.app/Contents/Helpers"
        helper="$assets/windows.app/Contents/Helpers/Steam.app"
        compile stage-steam "$helper" steamstage ''
        seal "$helper"
        ;;
    display)
        applet display Display Display "Y700 外接显示"
        cat layout.js guard.js > "$assets/guard.js"
        ;;
    color)
        applet color Display Display "Y700 内屏色彩"
        cp -R profiles "$assets/"
        ;;
    tone)
        applet tone Display Display "Y700 智能原彩"
        cp tone.sh tone.js "$assets/"
        ;;
    *) echo "Unknown desktop role: $role" >&2; exit 2 ;;
esac
for app in "$assets"/*.app; do seal "$app"; done
swiftc -O -target arm64-apple-macos15.0 DesktopPlugin.swift -o "$assets/desktop-plugin"
seal "$assets/desktop-plugin"
