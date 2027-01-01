# SPDX-License-Identifier: BSD-2-Clause-Patent
compile() {
    local source="$1" output="$2" suffix="$3" icon="$4"
    osacompile -l JavaScript -s -o "$output" "$source.js"
    local plist="$output/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleIdentifier' "$plist" 2>/dev/null || true
    /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string ${desktop_id_prefix:-local.y700guide}.$suffix" "$plist"
    if [[ -n "$icon" ]]; then
        cp "icons/$icon.icns" "$output/Contents/Resources/applet.icns"
        /usr/libexec/PlistBuddy -c 'Delete :CFBundleIconFile' "$plist" 2>/dev/null || true
        /usr/libexec/PlistBuddy -c 'Add :CFBundleIconFile string applet.icns' "$plist"
    fi
    plutil -lint "$plist" >/dev/null
}
seal() {
    codesign --force --sign "${desktop_sign_id:--}" "$1"
    codesign --verify --deep --strict "$1"
}
