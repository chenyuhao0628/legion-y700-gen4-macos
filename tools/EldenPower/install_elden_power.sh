#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Install or update EldenPower.app + elden-powerd on the tablet.
# Takes over CPU/GPU power policy from elden-refreshd (stopped and disabled while active).
#
# Usage (on the tablet):
#   sudo bash tools/EldenPower/install_elden_power.sh
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
OUT="$DIR/build"
APP_SRC="$OUT/EldenPower.app"
BIN_SRC="$OUT/elden-powerd"
PLIST_SRC="$DIR/org.elden.powerd.plist"
BIN_DST="/usr/local/bin/elden-powerd"
PLIST_DST="/Library/LaunchDaemons/org.elden.powerd.plist"
APP_DST="/Applications/EldenPower.app"
CFG="/Users/Shared/elden-power.json"

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  sed -n '2,9p' "$0"
  exit 0
fi

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: run with sudo on the tablet: sudo bash $0" >&2
  exit 1
fi

if [ ! -x "$BIN_SRC" ] || [ ! -d "$APP_SRC" ]; then
  echo "==> Building EldenPower"
  bash "$DIR/build_elden_power.sh"
fi

echo "==> Installing daemon"
install -d -m 755 /usr/local/bin
install -o root -g wheel -m 755 "$BIN_SRC" "$BIN_DST"

echo "==> Installing app"
rm -rf "$APP_DST"
cp -R "$APP_SRC" "$APP_DST"
chown -R root:wheel "$APP_DST"

echo "==> Preparing default config"
if [ ! -f "$CFG" ]; then
  cat > "$CFG" <<'JSON'
{
  "all_clusters" : false,
  "apply_on_boot" : true,
  "cpu0_fixed_khz" : 0,
  "cpu0_max_khz" : 3072000,
  "cpu0_min_khz" : 0,
  "cpu1_fixed_khz" : 0,
  "cpu1_max_khz" : 3801600,
  "cpu1_min_khz" : 0,
  "cpu_mode" : 2,
  "down_rate_limit_us" : 1000,
  "enabled" : true,
  "gpu_boost" : false,
  "gpu_busy_target" : 0,
  "gpu_max_mhz" : 967,
  "gpu_min_mhz" : 0,
  "interactive_floor_mode" : 1,
  "takeover" : true,
  "thermal_smooth" : true,
  "up_rate_limit_us" : 0
}
JSON
fi
chmod 666 "$CFG"

echo "==> Starting daemon"
launchctl enable system/org.elden.powerd >/dev/null 2>&1 || true
if [ ! -f "$PLIST_DST" ]; then
  install -o root -g wheel -m 644 "$PLIST_SRC" "$PLIST_DST"
  launchctl bootstrap system "$PLIST_DST"
else
  install -o root -g wheel -m 644 "$PLIST_SRC" "$PLIST_DST"
  launchctl kickstart -k system/org.elden.powerd || launchctl bootstrap system "$PLIST_DST"
fi

sleep 1
echo "[OK] EldenPower installed"
echo "     app    : $APP_DST"
echo "     daemon : $BIN_DST (org.elden.powerd)"
echo "     config : $CFG"
echo "     state  : /Users/Shared/elden-power-state.json"
echo "     log    : /var/log/elden-powerd.err"
echo "Open with: open $APP_DST"
