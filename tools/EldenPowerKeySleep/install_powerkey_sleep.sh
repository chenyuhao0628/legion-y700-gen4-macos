#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Install or update elden-powerkey-sleep in-place on the tablet (Pitfall #59 BTM-safe:
# never deletes an existing LaunchDaemon plist; updates binary in-place and kickstarts).
#
# Usage (on the tablet):
#   sudo bash tools/EldenPowerKeySleep/install_powerkey_sleep.sh
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
BIN_SRC="$DIR/elden-powerkey-sleep"
if [ ! -x "$BIN_SRC" ] && [ -x "$DIR/build/elden-powerkey-sleep" ]; then
  BIN_SRC="$DIR/build/elden-powerkey-sleep"
fi
if [ ! -x "$BIN_SRC" ]; then
  bash "$DIR/build_elden_powerkey_sleep.sh"
  BIN_SRC="$DIR/build/elden-powerkey-sleep"
fi

PLIST_SRC="$DIR/org.elden.powerkey-sleep.plist"
BIN_DST="/usr/local/libexec/elden-powerkey-sleep"
PLIST_DST="/Library/LaunchDaemons/org.elden.powerkey-sleep.plist"

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: run with sudo on the tablet: sudo bash $0" >&2
  exit 1
fi

install -d -m 755 /usr/local/libexec
install -o root -g wheel -m 755 "$BIN_SRC" "$BIN_DST"

if [ ! -f "$PLIST_DST" ]; then
  install -o root -g wheel -m 644 "$PLIST_SRC" "$PLIST_DST"
  launchctl bootstrap system "$PLIST_DST"
else
  launchctl kickstart -k system/org.elden.powerkey-sleep || launchctl bootstrap system "$PLIST_DST"
fi

echo "[OK] elden-powerkey-sleep active (system/org.elden.powerkey-sleep)"
