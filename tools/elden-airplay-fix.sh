#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Workaround for a black screen when a MacBook extends or mirrors to Y700 Gen 4 (macOS).
# Adapted from fxxx23333's Y700 5th Gen tool:
#   https://github.com/MiaM1ku/Y700-5th-Gen-macOS/pull/41
#
# Root cause on the shared SM8750 Iris / Sm8750Video stack:
#   1) macOS-to-macOS AirPlay defaults to AVConference UDP mirroring, which encodes
#      HEVC 4:4:4 even when the receiver sets receiverSupports444=false.
#   2) Sm8750VideoHEVC accepts profiles 1/2/3 and 4:2:0 only, so decode fails and
#      the tablet stays black.
#   3) Disabling AVConfBasedMirroringReceiverAllowAllDevices hides the tablet from
#      macOS 27 senders because /info loses hasUDPMirroringSupport.
#
# Usage:
#   sudo tools/elden-airplay-fix.sh receiver   # on the tablet
#   sudo tools/elden-airplay-fix.sh sender     # on the MacBook, then reboot if SIP blocks kickstart
set -u

PLIST=/Library/Preferences/com.apple.airplay

usage() {
    cat <<'EOF'
Usage:
  sudo elden-airplay-fix.sh receiver       # tablet: receiverSupports444=false, keep UDP visible
  sudo elden-airplay-fix.sh sender         # MacBook: classic TCP APEndpointStreamScreen + 4:2:0
  elden-airplay-fix.sh status [target_ip]  # show current prefs and optional receiver /info
  sudo elden-airplay-fix.sh uninstall      # remove keys written by this script
EOF
}

need_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "error: please run with sudo" >&2
        exit 1
    fi
}

cmd="${1:-status}"
case "$cmd" in
    receiver)
        need_root
        /usr/bin/defaults delete "$PLIST" AVConfBasedMirroringReceiverAllowAllDevices 2>/dev/null || true
        /usr/bin/defaults write "$PLIST" receiverSupports444 -bool false
        /usr/bin/killall cfprefsd 2>/dev/null || true
        if [ -n "${SUDO_USER:-}" ]; then
            /usr/bin/su - "$SUDO_USER" -c 'killall ControlCenter 2>/dev/null || true'
        else
            /usr/bin/killall ControlCenter 2>/dev/null || true
        fi
        echo "receiver prefs applied:"
        /usr/bin/defaults read "$PLIST"
        echo "note: ControlCenter restarted to reload AirPlay Receiver (:7000)."
        ;;
    sender)
        need_root
        /usr/bin/defaults write "$PLIST" AVConfBasedMirroringSenderAllowAllDevices -bool false
        /usr/bin/defaults write "$PLIST" AVConferenceBasedScreenMirroring -int 0
        /usr/bin/defaults write "$PLIST" senderSupports4k60444 -int 0
        /usr/bin/killall cfprefsd 2>/dev/null || true
        echo "sender prefs applied:"
        /usr/bin/defaults read "$PLIST"
        if /bin/launchctl kickstart -k system/com.apple.AirPlayXPCHelper 2>/dev/null; then
            echo "AirPlayXPCHelper restarted."
        else
            echo "note: SIP blocked AirPlayXPCHelper kickstart; reboot the MacBook to apply."
        fi
        ;;
    status)
        echo "=== $PLIST ==="
        /usr/bin/defaults read "$PLIST" 2>&1 || true
        if [ -n "${2:-}" ]; then
            echo "=== http://${2}:7000/info ==="
            /usr/bin/curl --noproxy '*' -sS -m 5 -H "User-Agent: AirPlay/980.77.5" "http://${2}:7000/info" |
                /usr/bin/plutil -p - 2>/dev/null |
                /usr/bin/grep -E '"(name|model|osBuildVersion|hasUDPMirroringSupport|receiverHDRCapability|features)"' || true
        fi
        ;;
    uninstall)
        need_root
        for k in receiverSupports444 AVConfBasedMirroringReceiverAllowAllDevices \
                 AVConfBasedMirroringSenderAllowAllDevices AVConferenceBasedScreenMirroring senderSupports4k60444; do
            /usr/bin/defaults delete "$PLIST" "$k" 2>/dev/null || true
        done
        /usr/bin/killall cfprefsd 2>/dev/null || true
        echo "removed AirPlay override keys from $PLIST."
        echo "note: reboot MacBook (or restart ControlCenter on the tablet) to reload."
        ;;
    -h|--help|help)
        usage
        ;;
    *)
        usage >&2
        exit 1
        ;;
esac
