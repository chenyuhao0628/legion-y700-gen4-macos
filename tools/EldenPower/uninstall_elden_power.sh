#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Remove EldenPower and hand power control back to the stock elden-refreshd.
#
# Usage (on the tablet):
#   sudo bash tools/EldenPower/uninstall_elden_power.sh
set -euo pipefail

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  sed -n '2,8p' "$0"
  exit 0
fi

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: run with sudo on the tablet: sudo bash $0" >&2
  exit 1
fi

echo "==> Stopping elden-powerd"
launchctl bootout system/org.elden.powerd >/dev/null 2>&1 || true
sleep 1

echo "==> Restoring stock sysctl defaults"
SYSCTL=/usr/sbin/sysctl
for kv in \
  kern.erhai_cpu.fixed0_khz=0 kern.erhai_cpu.fixed1_khz=0 \
  kern.erhai_cpu.cap0_khz=0 kern.erhai_cpu.cap1_khz=0 \
  kern.erhai_cpu.all_clusters=0 kern.erhai_cpu.interactive_floor_mode=1 \
  kern.erhai_cpu.up_rate_limit_us=0 kern.erhai_cpu.down_rate_limit_us=1000 \
  kern.erhai_cpu.thermal_smooth=1 kern.erhai_cpu.mode=2 \
  machdep.sm8750_gpu_max_mhz=0; do
  key="${kv%%=*}"; val="${kv##*=}"
  "$SYSCTL" -w "$key=$val" >/dev/null 2>&1 || true
done
"$SYSCTL" -w machdep.sm8750_gpu_boost=0 >/dev/null 2>&1 || true

echo "==> Removing files"
rm -f /Library/LaunchDaemons/org.elden.powerd.plist
rm -f /usr/local/bin/elden-powerd
rm -rf /Applications/EldenPower.app
rm -f /Users/Shared/elden-power.json /Users/Shared/elden-power-state.json /Users/Shared/elden-power-state.json.tmp
rm -f /var/run/elden-powerd.boot /var/log/elden-powerd.err /var/log/elden-powerd.log

echo "==> Restoring elden-refreshd"
launchctl enable system/org.elden.refreshd >/dev/null 2>&1 || true
if [ -f /Library/LaunchDaemons/org.elden.refreshd.plist ]; then
  launchctl bootstrap system /Library/LaunchDaemons/org.elden.refreshd.plist >/dev/null 2>&1 || true
fi
echo "[OK] EldenPower removed; elden-refreshd restored"
