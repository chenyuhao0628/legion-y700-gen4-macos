#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# 独立、可选的用户级桌面工具；不访问网络、不写入启动项、不操作设备或引导分区。
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077

here="$(cd "$(dirname "$0")" && pwd)"
cd "$here"
fail() { echo "$*" >&2; exit 1; }

[[ "$#" == 0 ]] || fail "不接受参数"
[[ "$(uname -m)" == arm64 && "$(sw_vers -buildVersion)" == 26C62 ]] || fail "需要 Y700 上的 macOS 27.3 (26C62)"
center=/Applications/EldenCenter.app/Contents/Info.plist
[[ -f "$center" && "$(plutil -extract CFBundleIdentifier raw "$center")" == org.elden.EldenCenter ]] || fail "请先安装并检查 EldenCenter"
for tool in osacompile osascript codesign plutil perl; do
    command -v "$tool" >/dev/null || fail "缺少 $tool"
done

for source in Display.js fullscreen.js Gestures.js layout.js guard.js stage-steam.js tablet.js tone.js tone.sh ambient.command \
    icons/Display.icns icons/Gestures.icns \
    profiles/Standard-P3.icc profiles/Standard-sRGB.icc profiles/Native-P3-Gamma-2.2.icc \
    profiles/Vivid-P3-Preview.icc profiles/Vivid-sRGB-Preview.icc; do
    [[ -f "$source" && ! -L "$source" ]] || fail "缺少本地源码或资源：$source"
done

base="$HOME/Library/Application Support"
dest="$base/EldenDesktopExtras"
legacy="$base/Y700-Guide-1.1.1"
mkdir -p "$base"
[[ ! -e "$dest" && ! -L "$dest" ]] || fail "已有 EldenDesktopExtras 安装，请先退出、备份并移走原目录"
[[ ! -e "$legacy" && ! -L "$legacy" ]] || fail "检测到旧桌面工具目录，请先退出、备份并移走原目录"

stage=$(mktemp -d "$base/.elden-desktop.XXXXXXXX")
# 仅清理这次构建创建的临时目录。
trap 'if [[ -d "$stage" && ! -L "$stage" ]]; then rm -rf -- "$stage"; fi' EXIT
mkdir "$stage/profiles"
for profile in Standard-P3 Standard-sRGB Native-P3-Gamma-2.2 Vivid-P3-Preview Vivid-sRGB-Preview; do
    cp "profiles/$profile.icc" "$stage/profiles/"
done
cp tone.sh tone.js ambient.command "$stage/"
cat layout.js guard.js > "$stage/guard.js"
chmod 700 "$stage/tone.sh" "$stage/ambient.command"

compile() {
    local source="$1" output="$2" suffix="$3" icon="$4"
    osacompile -l JavaScript -s -o "$output" "$source.js"
    local plist="$output/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleIdentifier' "$plist" 2>/dev/null || true
    /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string local.y700guide.$suffix" "$plist"
    if [[ -n "$icon" ]]; then
        cp "icons/$icon.icns" "$output/Contents/Resources/applet.icns"
        /usr/libexec/PlistBuddy -c 'Delete :CFBundleIconFile' "$plist" 2>/dev/null || true
        /usr/libexec/PlistBuddy -c 'Add :CFBundleIconFile string applet.icns' "$plist"
    fi
    plutil -lint "$plist" >/dev/null
}
seal() {
    codesign --force --sign - "$1"
    codesign --verify --deep --strict "$1"
}

cat Display.js layout.js > "$stage/Display.js"
compile "$stage/Display" "$stage/Y700 色彩面板.app" display Display
rm "$stage/Display.js"
compile Gestures "$stage/Y700 手势.app" gestures Gestures
compile tablet "$stage/Y700 手势服务.app" tablet ''
windows="$stage/Y700 窗口管理.app"
compile fullscreen "$windows" fullscreen ''
mkdir -p "$windows/Contents/Helpers"
compile stage-steam "$windows/Contents/Helpers/Steam.app" steamstage ''
seal "$windows/Contents/Helpers/Steam.app"
for app in "$stage"/*.app; do seal "$app"; done

[[ ! -e "$dest" && ! -L "$dest" ]] || fail "目标目录在构建期间已出现，未覆盖"
# 通过访达文件接口移动完整目录，目标存在时自动拒绝。
osascript -l JavaScript - "$stage" "$dest" <<'JXA'
ObjC.import("Foundation")
function run(args) {
    var error = Ref()
    if (!$.NSFileManager.defaultManager.moveItemAtPathToPathError(args[0], args[1], error))
        throw Error("无法安装，请检查目标目录是否已存在或不可写")
}
JXA
echo "构建完成：$dest"
echo "可选入口：Y700 色彩面板.app、Y700 手势.app；本工具不会自动启动。"
