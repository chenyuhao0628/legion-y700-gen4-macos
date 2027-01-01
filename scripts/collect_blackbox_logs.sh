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
LOCK_MINUTES=60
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
  --minutes <分钟>   设置日志采集时长（默认系统日志 10 分钟，锁屏和唤醒日志 60 分钟）
  --skip-system-log  跳过耗时的 `log show`，仅秒采黑匣子 + dmesg + 版本/硬件状态
  --no-sanitize      关闭自动脱敏（默认会脱敏序列号、私网 IP、MAC 地址与用户名路径）
  --dry-run          仅预览采集项和输出位置（隐藏个人路径），不实际写盘
  -h, --help         显示本帮助
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT_DIR="${2:-}"; shift 2 ;;
    --minutes) MINUTES="${2:-10}"; LOCK_MINUTES="$MINUTES"; shift 2 ;;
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

# Never copy launchd dictionaries, argv, or the login name into the report,
# even with --no-sanitize. Only emit known labels and typed values.
sharing_job() {
  echo "=== $1 ==="
  launchctl print "$1" 2>/dev/null | awk '
    $1=="state" && $2=="=" && !seen_state {
      seen_state=1
      if ($3=="not" && $4=="running") print "state = not running"
      else if ($3=="spawn" && $4=="scheduled") print "state = spawn scheduled"
      else if ($3 ~ /^(running|waiting|exited|scheduled|spawned|throttled|stopped)$/) print "state =", $3
      else print "state = unknown"
    }
    $1=="runs" && $2=="=" && $3 ~ /^[0-9]+$/ { print "runs =", $3 }
    $1=="last" && $2=="exit" && $3=="code" && $4=="=" {
      code=$5
      sub(/:$/, "", code)
      if (code ~ /^-?[0-9]+$/) print "last exit code =", code
      else if ($5=="(never" && $6=="exited)") print "last exit code = (never exited)"
    }
    $1=="minimum" && $2=="runtime" && $3=="=" && $4 ~ /^[0-9]+$/ { print "minimum runtime =", $4 }
    $1=="successive" && $2=="crashes" && $3=="=" && $4 ~ /^[0-9]+$/ { print "successive crashes =", $4 }
    /com\.apple\.notifyd\.matching/ { notify=1 }
    /throttl/ { throttle=1 }
    $1=="throttle" && $2=="interval" && $3=="=" && $4 ~ /^[0-9]+$/ { interval=$4 }
    END {
      if (notify) print "notifyd = com.apple.notifyd.matching"
      if (interval!="") print "throttle interval =", interval
      else if (throttle) print "throttle = present"
    }
  ' || echo "unavailable"
}

screen_sharing_report() {
  local uid pids
  echo "=== Screen Sharing ==="
  if defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser 2>/dev/null | grep -q '[^[:space:]]'; then
    echo "autoLoginUser = true"
  else
    echo "autoLoginUser = false"
  fi
  sharing_job system/com.apple.screensharing
  uid=$(stat -f %u /dev/console 2>/dev/null) || uid=""
  if [[ "$uid" =~ ^[0-9]+$ ]] && [ "$uid" -ge 500 ]; then
    sharing_job "gui/$uid/com.apple.screensharing.agent"
    echo "=== print-disabled gui/$uid ==="
    launchctl print-disabled "gui/$uid" 2>/dev/null | awk '
      $1 ~ /^"com\.apple\.screensharing(\.agent|\.messages|\.agent\.launchd)?"$/ &&
      $2=="=>" && $3 ~ /^(disabled|enabled|true|false|0|1)$/ { print $1, "=>", $3 }
    ' || echo "unavailable"
  else
    echo "console user unavailable"
  fi
  echo "=== PID UID ELAPSED COMMAND ==="
  pids=$(pgrep -fl 'screensharing|Screensharing' 2>/dev/null |
    awk '$1 ~ /^[0-9]+$/ { printf "%s%s", sep, $1; sep="," }') || return 0
  if [ -n "$pids" ]; then
    ps -ww -p "$pids" -o pid=,uid=,etime=,comm= 2>/dev/null | awk '
      $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9:-]+$/ {
        cmd=$0
        sub(/^[[:space:]]*[0-9]+[[:space:]]+[0-9]+[[:space:]]+[0-9:-]+[[:space:]]+/, "", cmd)
        sub(/^.*\//, "", cmd)
        if (cmd=="screensharingd" || cmd=="ScreensharingAgent" || cmd=="ScreensharingLauncher" || cmd=="ScreensharingMenulet")
          print $1, $2, $3, cmd
      }
    ' || echo "unavailable"
  fi
}

audit_loginwindow_agents() {
  local agents_dir="${1:-/Library/LaunchAgents}"
  local found=0 unaudited=0
  local has_plutil=0 py_checked=0 py_bin="" os_name=""
  if [ ! -d "$agents_dir" ]; then
    echo "  (LaunchAgents directory not present)"
    return 0
  fi
  if command -v plutil >/dev/null 2>&1; then
    has_plutil=1
  fi
  os_name="$(uname -s 2>/dev/null || true)"

  for plist in "$agents_dir"/*.plist; do
    [ -f "$plist" ] || continue
    local base status="unaudited"
    base="$(basename "$plist")"
    case "$base" in
      com.apple.*|org.elden.*|org.erhai.*) continue ;;
    esac

    # Prefer native macOS plutil so tablets without Xcode CLT never invoke /usr/bin/python3 stub.
    if [ "$has_plutil" -eq 1 ]; then
      if plutil -lint -s "$plist" >/dev/null 2>&1; then
        local session_xml=""
        session_xml="$(plutil -extract LimitLoadToSessionType xml1 -o - "$plist" 2>/dev/null || true)"
        if [[ "$session_xml" == *"<string>LoginWindow</string>"* ]]; then
          status="loginwindow"
        else
          status="clean"
        fi
      fi
    fi

    # Fallback to a verified non-stub Python only when plutil is absent or could not parse the plist.
    if [ "$status" = "unaudited" ]; then
      if [ "$py_checked" -eq 0 ]; then
        py_checked=1
        local cand resolved dev_dir
        for cand in \
          /opt/elden/python/bin/python3 \
          "${HOME:-}/Library/Application Support/Elden/runtime/python/bin/python3" \
          /opt/homebrew/bin/python3 \
          /usr/local/bin/python3 \
          /Library/Frameworks/Python.framework/Versions/Current/bin/python3 \
          python3; do
          resolved="$(command -v "$cand" 2>/dev/null || true)"
          [ -n "$resolved" ] && [ -x "$resolved" ] || continue
          if [ "$os_name" = "Darwin" ]; then
            case "$resolved" in
              /usr/bin/python|/usr/bin/python3)
                dev_dir="$(xcode-select -p 2>/dev/null || true)"
                if [ -n "$dev_dir" ]; then
                  [ -x "${dev_dir}/usr/bin/python3" ] || continue
                else
                  [ -x /Library/Developer/CommandLineTools/usr/bin/python3 ] || continue
                fi
                ;;
            esac
          fi
          if "$resolved" -I -B -c 'import plistlib' 2>/dev/null; then
            py_bin="$resolved"
            break
          fi
        done
      fi
      if [ -n "$py_bin" ]; then
        local xml_in="" py_status=""
        if [ "$has_plutil" -eq 1 ]; then
          xml_in="$(plutil -convert xml1 -o - "$plist" 2>/dev/null || true)"
        fi
        if py_status="$("$py_bin" -I -B -c '
import plistlib, re, sys

def check_doc(doc):
    if not isinstance(doc, dict):
        return "unaudited"
    val = doc.get("LimitLoadToSessionType")
    if isinstance(val, str):
        return "loginwindow" if val == "LoginWindow" else "clean"
    if isinstance(val, list):
        return "loginwindow" if any(x == "LoginWindow" for x in val) else "clean"
    return "clean"

xml_in = sys.stdin.buffer.read()
if xml_in:
    try:
        print(check_doc(plistlib.loads(xml_in)))
        sys.exit(0)
    except Exception:
        pass

raw = open(sys.argv[1], "rb").read()
try:
    print(check_doc(plistlib.loads(raw)))
    sys.exit(0)
except Exception:
    pass

for enc in ("utf-16", "utf-16-le", "utf-16-be", "utf-8-sig"):
    try:
        txt = raw.decode(enc)
    except Exception:
        continue
    if "<plist" not in txt:
        continue
    norm = re.sub(r"encoding\s*=\s*[\"'\''][^\"'\'']+[\"'\'']", "encoding=\"UTF-8\"", txt, count=1)
    try:
        print(check_doc(plistlib.loads(norm.encode("utf-8"))))
        sys.exit(0)
    except Exception:
        continue

print("unaudited")
' "$plist" <<< "$xml_in" 2>/dev/null)"; then
          case "$py_status" in
            loginwindow|clean|unaudited) status="$py_status" ;;
            *) status="unaudited" ;;
          esac
        fi
      fi
    fi

    case "$status" in
      loginwindow)
        echo "  [WARN] Third-party LoginWindow LaunchAgent (Pitfall #157): $base"
        found=1
        ;;
      clean)
        ;;
      *)
        echo "  [SKIP] Unparsed third-party LaunchAgent plist (inspect manually for Pitfall #157): $base"
        unaudited=1
        ;;
    esac
  done
  if [ "$found" -eq 0 ] && [ "$unaudited" -eq 0 ]; then
    echo "  [OK] No third-party LoginWindow LaunchAgents detected"
  fi
}

if [ "$DRY_RUN" -eq 1 ]; then
  preview='~/Desktop/elden-blackbox-YYYYMMDD-HHMMSS'
  if [ -n "$OUT_DIR" ]; then preview='自定义目录 (--out)'; fi
  cat <<EOF
[DRY-RUN] 目标输出目录: $preview
[DRY-RUN] 自动脱敏: $( [ "$SANITIZE" -eq 1 ] && echo "开启" || echo "关闭" )
[DRY-RUN] 将采集以下黑匣子与诊断项:
  1. blackbox-last-reset.txt   <- sysctl -n machdep.sm8750_last_reset
  2. blackbox-last-panic.txt   <- sysctl -n machdep.sm8750_last_panic
  3. blackbox-last-console.txt <- sysctl -n machdep.sm8750_last_console
  4. current-dmesg.txt         <- dmesg
  5. version-and-bootargs.txt  <- uname -srmv, ioreg chosen, VERSION, nvram boot-args
  6. hardware-telemetry.txt    <- ioreg ErhaiPower / Sm8750Sensors / Sm8750UsbHost / Sm8750Dp / Thermal / Policy / GPU / Touch / BLE / Audio + wifi_ps + rotated --probe
  7. diagnostic-reports.txt    <- 最近 WindowServer / panic 崩溃报告列表 + 第三方 LoginWindow LaunchAgent 审计 (Pitfall #157)
  8. system-log.txt            <- $( [ "$SKIP_SYSTEM_LOG" -eq 1 ] && echo "已跳过 (--skip-system-log)" || echo "log show --last ${MINUTES}m --style compact" )
  9. screen-sharing.txt        <- Screen Sharing: screensharingd / ScreensharingAgent, launchctl print / print-disabled, autoLoginUser (boolean)
 10. powerkey-lock-sleep.txt   <- $( [ "$SKIP_SYSTEM_LOG" -eq 1 ] && echo "已跳过 (--skip-system-log)" || echo "最近 ${LOCK_MINUTES} 分钟电源键、解锁交接与显示休眠日志" )
EOF
  exit 0
fi

TARGET_USER="${SUDO_USER:-$(id -un)}"
TARGET_HOME="$(eval echo "~$TARGET_USER")"
STAMP="$(date +%Y%m%d-%H%M%S)"
if [ -z "$OUT_DIR" ]; then
  OUT_DIR="$TARGET_HOME/Desktop/elden-blackbox-${STAMP}"
fi

if [ "$(id -u)" -ne 0 ]; then
  echo "[提示] 当前非 root 权限，部分黑匣子 sysctl / dmesg 可能无法读取完整内容，建议使用: sudo bash $0" >&2
fi

mkdir -p "$OUT_DIR"
screen_sharing_report > "$OUT_DIR/screen-sharing.txt"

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
  echo "=== uname -srmv ==="
  uname -srmv 2>&1 || true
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

echo "==> [3/6] 采集关键硬件状态遥测 (电源/双口USB/传感器/温控/睡眠策略/GPU/触控/蓝牙/音频)..."
{
  for cls in ErhaiPower Sm8750Sensors Sm8750UsbHost Sm8750Dp Sm8750Thermal Sm8750Policy Sm8750Gpu ErhaiTouchHID ErhaiBootMailbox; do
    echo "=== ioreg -rc $cls -d 1 ==="
    ioreg -rc "$cls" -d 1 2>&1 || true
  done
  echo "=== BLE reconnect (ff = no result) ==="
  ioreg -r -c Sm8750Bluetooth -l -d 1 -w 0 |
    grep -E '"sm8750-bt-(state|host-ready|le-reconnect|h4-(le-[a-z-]+|disconnections|resyncs|backpressure))" =' || true
  echo "=== Audio output ==="
  ioreg -r -c Sm8750AudioDevice -l -d 1 -w 0 |
    grep -E '"sm8750-audio-(transport|volume|mute|output-gain-q15|control-contract)" =' || true
  if [ -x /opt/erhai/libexec/sm8750-rotated ]; then
    echo "=== sm8750-rotated --probe ==="
    /opt/erhai/libexec/sm8750-rotated --probe 2>&1 || true
  fi
  echo "=== machdep.sm8750_wifi_ps ==="
  sysctl -n machdep.sm8750_wifi_ps 2>&1 || true
  echo "=== powerkey / FUS transition state ==="
  sysctl machdep.sm8750_policy_key_mode machdep.sm8750_policy_sleep_defer \
    machdep.sm8750_policy_sleep_protocol machdep.sm8750_policy_sleep_ack \
    machdep.sm8750_policy_sleep_cancel 2>&1 || true
  for f in /Users/Shared/elden-powerkey-req /Users/Shared/elden-powerkey-ack /Users/Shared/elden-fus-handoff /var/run/elden-unlock-phase; do
    if [ -r "$f" ]; then
      printf '%s: %s\n' "$f" "$(tr '\n' ' ' < "$f")"
    fi
  done
  echo "=== pmset -g ==="
  pmset -g 2>&1 || true
} | sanitize_stream > "$OUT_DIR/hardware-telemetry.txt"

echo "==> [4/6] 检查最近的 WindowServer / 系统崩溃报告..."
{
  echo "=== /Library/Logs/DiagnosticReports (最新 20 个) ==="
  ls -lt /Library/Logs/DiagnosticReports 2>&1 | head -n 21 || true
  echo "=== ~/Library/Logs/DiagnosticReports (最新 20 个) ==="
  ls -lt "$TARGET_HOME/Library/Logs/DiagnosticReports" 2>&1 | head -n 21 || true
  echo "=== Third-Party LoginWindow LaunchAgent Audit (Pitfall #157) ==="
  audit_loginwindow_agents /Library/LaunchAgents
} | sanitize_stream > "$OUT_DIR/diagnostic-reports.txt"

if [ "$SKIP_SYSTEM_LOG" -eq 0 ]; then
  echo "==> [5/6] 采集最近 ${MINUTES} 分钟系统日志 (log show)..."
  { log show --last "${MINUTES}m" --style compact 2>&1 || true; } | sanitize_stream > "$OUT_DIR/system-log.txt"
  # A forced restart may go through Android before the user can collect the preceding login.
  lock_events='subsystem == "org.elden.powerkey-sleep" OR process IN {"elden-unlockd", "elden-refreshd"}
    OR eventMessage CONTAINS "[EldenUnlockPlugin]" OR eventMessage CONTAINS "[EldenStatus]"
    OR eventMessage CONTAINS "Sm8750Policy" OR eventMessage CONTAINS "_CGXPackagesSetWindowConstraints"
    OR eventMessage CONTAINS "Display reconfiguration"'
  { log show --last "${LOCK_MINUTES}m" --style compact --predicate "$lock_events" 2>&1 || true; } |
    sanitize_stream > "$OUT_DIR/powerkey-lock-sleep.txt"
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
