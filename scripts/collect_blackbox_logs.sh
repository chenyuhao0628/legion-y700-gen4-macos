#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Collect and sanitize TB322FC (`elden`) hardware black-box crash/reboot logs
# and key diagnostic snapshots on the tablet for GitHub Issue reporting.
#
# Reads the 3 hardware black-box sysctls backed by TB322FC reserved DRAM & PMK8550 SDAM2:
#   1. machdep.sm8750_last_reset   (erhai-reset-cause-sdam=0x6e: orderly / panic / watchdog / boot-guard)
#   2. machdep.sm8750_last_panic   (erhai-panic-record=0xc2200000: panic record & backtrace)
#   3. machdep.sm8750_last_console (pstore-console=0xc2000000, 2 MiB ring: last boot kernel log before reset)
#
# Usage (run on the tablet inside macOS Terminal):
#   sudo bash scripts/collect_blackbox_logs.sh
#   sudo bash scripts/collect_blackbox_logs.sh --out ~/Desktop/elden-blackbox --minutes 15
#   bash scripts/collect_blackbox_logs.sh --dry-run
set -euo pipefail

OUT_DIR=""
MINUTES=10
SKIP_SYSTEM_LOG=0
SANITIZE=1
DRY_RUN=0

usage() {
  cat <<'EOF'
联想拯救者 Y700 四代 (TB322FC / elden) 黑匣子日志一键采集与脱敏脚本

用法（在平板 macOS 终端中运行，推荐加 sudo 以读取完整 dmesg 与内核黑匣子）:
  sudo bash scripts/collect_blackbox_logs.sh
  sudo bash scripts/collect_blackbox_logs.sh --out <输出目录> [--minutes 10] [--skip-system-log]

选项:
  --out <目录>       指定输出目录（默认: ~/Desktop/elden-blackbox-YYYYMMDD-HHMMSS）
  --minutes <分钟>   采集最近 N 分钟的统一系统日志 `log show`（默认: 10）
  --skip-system-log  跳过耗时的 `log show`，仅秒采黑匣子 + dmesg + 版本/硬件状态
  --no-sanitize      关闭自动脱敏（默认会脱敏序列号、私网 IP、MAC 地址与用户名路径）
  --dry-run          仅打印将要读取的黑匣子条目与输出路径，不实际写盘
  -h, --help         显示本帮助
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT_DIR="${2:-}"; shift 2 ;;
    --minutes) MINUTES="${2:-10}"; shift 2 ;;
    --skip-system-log) SKIP_SYSTEM_LOG=1; shift ;;
    --no-sanitize) SANITIZE=0; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: 未知参数: $1 (使用 --help 查看帮助)" >&2; exit 2 ;;
  esac
done

if ! [[ "$MINUTES" =~ ^[0-9]+$ ]]; then
  echo "ERROR: --minutes 必须是非负整数 (got: $MINUTES)" >&2
  exit 2
fi

TARGET_USER="${SUDO_USER:-$(id -un)}"
TARGET_HOME="$(eval echo "~$TARGET_USER")"
STAMP="$(date +%Y%m%d-%H%M%S)"
if [ -z "$OUT_DIR" ]; then
  OUT_DIR="$TARGET_HOME/Desktop/elden-blackbox-${STAMP}"
fi

sanitize_stream() {
  if [ "$SANITIZE" -eq 0 ]; then
    cat
    return 0
  fi
  # Redact personal home paths, RFC1918 IPv4 addresses, MAC addresses, and serial-like fields
  # (BSD sed on macOS does not support GNU \b word boundaries, so use portable boundary groups)
  sed -E \
    -e 's#/Users/[^/[:space:]"'\'']+#/Users/<USER>#g' \
    -e 's/(^|[^0-9.])(192\.168\.[0-9]{1,3}\.[0-9]{1,3}|10\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}|172\.(1[6-9]|2[0-9]|3[01])\.[0-9]{1,3}\.[0-9]{1,3})([^0-9.]|$)/\1<LAN_IP>\4/g' \
    -e 's/(^|[^0-9A-Fa-f:])([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}([^0-9A-Fa-f:]|$)/\1<MAC_ADDR>\3/g' \
    -e 's/("IOPlatformSerialNumber"[[:space:]]*=[[:space:]]*")[^"]+(")/\1<SERIAL>\2/g' \
    -e 's/("IOPlatformUUID"[[:space:]]*=[[:space:]]*")[^"]+(")/\1<UUID>\2/g' \
    -e 's/("serial-number"[[:space:]]*=[[:space:]]*<)[^>]+(>)/\1<SERIAL>\2/g' \
    -e 's/("mlb-serial-number"[[:space:]]*=[[:space:]]*<)[^>]+(>)/\1<MLB>\2/g'
}

if [ "$DRY_RUN" -eq 1 ]; then
  cat <<EOF
[DRY-RUN] 目标输出目录: $OUT_DIR
[DRY-RUN] 自动脱敏: $( [ "$SANITIZE" -eq 1 ] && echo "开启" || echo "关闭" )
[DRY-RUN] 将采集以下黑匣子与诊断项:
  1. blackbox-last-reset.txt   <- sysctl -n machdep.sm8750_last_reset
  2. blackbox-last-panic.txt   <- sysctl -n machdep.sm8750_last_panic
  3. blackbox-last-console.txt <- sysctl -n machdep.sm8750_last_console
  4. current-dmesg.txt         <- dmesg
  5. version-and-bootargs.txt  <- uname -a, ioreg chosen, VERSION, nvram boot-args
  6. hardware-telemetry.txt    <- ioreg ErhaiPower / Sm8750Sensors / Sm8750UsbHost / Sm8750Dp / Thermal / Policy / GPU / Touch + rotated --probe
  7. diagnostic-reports.txt    <- 最近 WindowServer / panic 崩溃报告列表
  8. system-log.txt            <- $( [ "$SKIP_SYSTEM_LOG" -eq 1 ] && echo "已跳过 (--skip-system-log)" || echo "log show --last ${MINUTES}m --style compact" )
EOF
  exit 0
fi

if [ "$(id -u)" -ne 0 ]; then
  echo "[提示] 当前非 root 权限，部分黑匣子 sysctl / dmesg 可能无法读取完整内容，建议使用: sudo bash $0" >&2
fi

mkdir -p "$OUT_DIR"

echo "==> [1/6] 读取三大硬件黑匣子 (last_reset / last_panic / last_console)..."
{
  echo "=== machdep.sm8750_last_reset (SDAM2 0x6e) ==="
  sysctl -n machdep.sm8750_last_reset 2>&1 || true
} | sanitize_stream > "$OUT_DIR/blackbox-last-reset.txt"

{
  echo "=== machdep.sm8750_last_panic (0xc2200000) ==="
  sysctl -n machdep.sm8750_last_panic 2>&1 || true
} | sanitize_stream > "$OUT_DIR/blackbox-last-panic.txt"

{
  sysctl -n machdep.sm8750_last_console 2>&1 || true
} | sanitize_stream > "$OUT_DIR/blackbox-last-console.txt"

echo "==> [2/6] 采集本次启动版本、boot-args 与当前 dmesg..."
{
  echo "=== date ==="
  date -u +"%Y-%m-%dT%H:%M:%SZ"
  echo "=== uname -a ==="
  uname -a 2>&1 || true
  echo "=== sw_vers ==="
  sw_vers 2>&1 || true
  echo "=== ioreg chosen firmware-version ==="
  ioreg -p IODeviceTree -n chosen -r -l 2>&1 | grep -E "firmware-version|system-firmware-version|boot-args" || true
  echo "=== PROJECT VERSION ==="
  for vf in \
    "/Library/Application Support/legion-y700-gen4-macos/VERSION" \
    "/Library/Application Support/onepluspad-2pro-macos/VERSION"; do
    if [ -f "$vf" ]; then
      echo "--- $vf ---"
      cat "$vf"
    fi
  done
  echo "=== nvram boot-args ==="
  nvram boot-args 2>&1 || true
} | sanitize_stream > "$OUT_DIR/version-and-bootargs.txt"

{ dmesg 2>&1 || true; } | sanitize_stream > "$OUT_DIR/current-dmesg.txt"

echo "==> [3/6] 采集关键硬件状态遥测 (电源/双口USB/传感器/温控/睡眠策略/GPU/触控)..."
{
  for cls in ErhaiPower Sm8750Sensors Sm8750UsbHost Sm8750Dp Sm8750Thermal Sm8750Policy Sm8750Gpu ErhaiTouchHID ErhaiBootMailbox; do
    echo "=== ioreg -rc $cls -d 1 ==="
    ioreg -rc "$cls" -d 1 2>&1 || true
  done
  if [ -x /opt/erhai/libexec/sm8750-rotated ]; then
    echo "=== sm8750-rotated --probe ==="
    /opt/erhai/libexec/sm8750-rotated --probe 2>&1 || true
  fi
  echo "=== pmset -g ==="
  pmset -g 2>&1 || true
} | sanitize_stream > "$OUT_DIR/hardware-telemetry.txt"

echo "==> [4/6] 检查最近的 WindowServer / 系统崩溃报告..."
{
  echo "=== /Library/Logs/DiagnosticReports (最新 20 个) ==="
  ls -lt /Library/Logs/DiagnosticReports 2>&1 | head -n 21 || true
  echo "=== ~/Library/Logs/DiagnosticReports (最新 20 个) ==="
  ls -lt "$TARGET_HOME/Library/Logs/DiagnosticReports" 2>&1 | head -n 21 || true
} | sanitize_stream > "$OUT_DIR/diagnostic-reports.txt"

if [ "$SKIP_SYSTEM_LOG" -eq 0 ]; then
  echo "==> [5/6] 采集最近 ${MINUTES} 分钟系统日志 (log show)..."
  { log show --last "${MINUTES}m" --style compact 2>&1 || true; } | sanitize_stream > "$OUT_DIR/system-log.txt"
else
  echo "==> [5/6] 已跳过 system-log (--skip-system-log)"
fi

echo "==> [6/6] 打包脱敏诊断归档..."
ARCHIVE="${OUT_DIR}.tar.gz"
COPYFILE_DISABLE=1 tar -czf "$ARCHIVE" -C "$(dirname "$OUT_DIR")" "$(basename "$OUT_DIR")"

if [ "$(id -u)" -eq 0 ] && [ "$TARGET_USER" != "root" ]; then
  chown -R "${TARGET_USER}:staff" "$OUT_DIR" "$ARCHIVE" 2>/dev/null || true
fi

echo ""
echo "PASS ✅ 黑匣子日志采集完成："
echo "  目录: $OUT_DIR"
echo "  归档: $ARCHIVE"
echo "  上次复位摘要:"
sed 's/^/    /' "$OUT_DIR/blackbox-last-reset.txt" | head -n 5
echo ""
echo "提示：提交 Issue 前建议快速扫一眼归档文本，确认未残留 Wi-Fi 名称或个人隐私信息。"
