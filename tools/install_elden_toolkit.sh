#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Unified interactive installer, uninstaller & auto-start manager for the
# Lenovo Legion Y700 Gen 4 (TB322FC / elden) macOS companion toolkit.
#
# Usage:
#   bash tools/install_elden_toolkit.sh                       # Interactive menu
#   bash tools/install_elden_toolkit.sh --status              # Inspect installed status & auto-start
#   bash tools/install_elden_toolkit.sh --install all         # Install all 7 tools (BTM-safe)
#   bash tools/install_elden_toolkit.sh --install status,keyboard,powerkey [--no-autostart]
#   bash tools/install_elden_toolkit.sh --uninstall unlock,status
#   bash tools/install_elden_toolkit.sh --autostart-on status,keyboard
#   bash tools/install_elden_toolkit.sh --autostart-off status,keyboard,powerkey
#   bash tools/install_elden_toolkit.sh --init-rotation 90    # Optional initial orientation (keeps auto-rotation unlocked)
#   bash tools/install_elden_toolkit.sh --lock-rotation on|off
#   bash tools/install_elden_toolkit.sh --dry-run --install all
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

ACTION=""
ITEMS_ARG=""
BATCH_ACTIONS=()
BATCH_ITEMS=()
SERVICE_FAILURES=()
ROTATION_ARG=""
AUTOSTART_MODE="default"   # default | on | off
DRY_RUN=0
ASSUME_YES=0
KEEP_LEGACY_APPS=0
CENTER_ACTION=""
CENTER_SELECTED=0
CENTER_FIRST_INSTALL=0
LEGACY_TOOLBOX_WAS_RUNNING=0
EXTERNAL_CENTER_SRC=""
CENTER_SELF_UPDATE_UI=0
LEGACY_AUTOSTART_PRESENT=0
STATUS_NEW_INSTALL=0
UNLOCK_NEW_INSTALL=0
TCC_REFRESH_APPS=()

ALL_TOOLS=(toolbox status keyboard powerkey ota haptics unlock)
CENTER_ALL_TOOLS=(powerkey ota haptics unlock center)

usage() {
  cat <<'EOF'
联想拯救者 Y700 四代 (TB322FC / elden) macOS 配套工具统一安装 / 卸载与自启管理脚本

用法:
  bash tools/install_elden_toolkit.sh                         # 进入中文交互式菜单
  bash tools/install_elden_toolkit.sh --status                # 查看 7 套工具当前安装层级与自启状态
  bash tools/install_elden_toolkit.sh --install <清单|all>    # 安装指定工具（逗号分隔，如 status,keyboard,powerkey）
  bash tools/install_elden_toolkit.sh --update <清单>         # 更新指定组件，保留用户和系统自启设置
  bash tools/install_elden_toolkit.sh --repair <清单>         # 修复文件并补齐缺失的服务配置，保留自启选择
  bash tools/install_elden_toolkit.sh --uninstall <清单|all>  # 卸载指定工具（安全清理 LaunchAgent/Daemon）
  bash tools/install_elden_toolkit.sh --autostart-on <清单>   # 为指定工具开启开机/登录自启
  bash tools/install_elden_toolkit.sh --autostart-off <清单>  # 为指定工具关闭开机/登录自启
  bash tools/install_elden_toolkit.sh --init-rotation <角度>  # 可选初始化内屏方向（0/90/180/270，不锁定自动旋转）
  bash tools/install_elden_toolkit.sh --lock-rotation <on|off> # 可选开启或关闭自动旋转锁定

选项:
  --no-autostart     安装时仅拷贝程序/CLI，不注册或禁用开机自启（适合手动按需运行）
  --autostart        安装时同时为应用级工具（EldenStatus / EldenKeyboard）注册登录自启
  --keep-legacy-apps 升级单权限宿主时不自动卸载旧版独立 EldenKeyboard.app / EldenPad.app
  --yes              跳过确认提示
  --dry-run        仅打印将执行的安装/卸载命令，不修改系统文件
  -h, --help       显示本帮助

可选工具代号与默认层级 / 自启策略:
  自启开关：center、status 仅控制登录时启动应用，refreshd、npud 分别控制刷新率和 NPU 后台服务。
  center    [推荐·统一单 App] EldenCenter.app (/Applications) + elden-refreshd / elden-npud
            · 整合状态栏控制中心、主设置/插件中心、软键盘、触控板、人脸解锁设置及官方内置插件（离线语音 + 旋转 HUD）
            · 仅 1 个可见 App 与 1 套 TCC 权限身份（本机证书封签防升级掉权）；升级时自动安全清理旧版 5 个独立 App
            · 快捷组合代号 center-all = center,powerkey,ota,haptics,unlock（一步装齐全部用户必需组件）
  toolbox   [兼容旧版·应用级] EldenToolbox.app (/Applications)
            · 独立管理中心与权限设置页（实时检测未授权项并一键跳转系统设置、组件自启与排障，无后台常驻）
  status    [应用级 + 系统级] EldenStatus.app (/Applications) + elden-refreshd / elden-npud（NPU 默认关闭）
            · EldenStatus.app 默认不自启（加 --autostart 写入 ~/Library/LaunchAgents/org.elden.EldenStatus.plist）
            · elden-refreshd 默认开机自启（系统级 /Library/LaunchDaemons/org.elden.refreshd.plist）
  keyboard  [应用级] EldenKeyboard.app (/Applications)
            · 默认不自启（按需手动或经 EldenStatus 菜单唤起；加 --autostart 注册用户级登录自启）
  powerkey  [系统级] elden-powerkey-sleep (/usr/local/libexec + /Library/LaunchDaemons/org.elden.powerkey-sleep.plist)
            · 默认开机自启（强烈推荐，保障电源键息屏/锁屏及扩展坞睡眠握手）
  ota       [系统级 CLI + 可选一次性 Agent] elden-ota (/usr/local/bin) + org.elden.boot-healthy.plist
            · boot-healthy 仅在开机/登录时执行一次 clear-attempts 即退出（非常驻）；若系统自带 org.erhai.boot-healthy.plist 则不重复安装
  haptics   [系统级 CLI] elden-haptic (/usr/local/bin)
            · 无后台进程，永不自启
  unlock    [强系统级] EldenUnlock.app + EldenUnlockPlugin.bundle (/Library/Security/SecurityAgentPlugins) + elden-unlockd (LaunchDaemon) + 内置人脸识别组件 (Face/)
            · 部署设置应用、插件、守护进程与离线人脸识别组件（如工具包已内置），不自动修改 AuthorizationDB；卸载时自动先调用 restore_authdb.sh 还原原生锁屏
            · 首次同时安装 EldenStatus 和解锁组件时开启登录自启，可用 --no-autostart 跳过
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --status) ACTION="status"; shift ;;
    --install|--repair|--update)
      ACTION="${1#--}"
      ITEMS_ARG="${2:-}"
      [ -n "$ITEMS_ARG" ] || { echo "ERROR: $1 缺少组件清单" >&2; exit 2; }
      BATCH_ACTIONS+=("$ACTION")
      BATCH_ITEMS+=("$ITEMS_ARG")
      shift 2
      ;;
    --uninstall) ACTION="uninstall"; ITEMS_ARG="${2:-}"; shift 2 ;;
    --autostart-on) ACTION="autostart-on"; ITEMS_ARG="${2:-}"; shift 2 ;;
    --autostart-off) ACTION="autostart-off"; ITEMS_ARG="${2:-}"; shift 2 ;;
    --init-rotation) ACTION="init-rotation"; ROTATION_ARG="${2:-}"; shift 2 ;;
    --lock-rotation) ACTION="lock-rotation"; ROTATION_ARG="${2:-}"; shift 2 ;;
    --no-autostart) AUTOSTART_MODE="off"; shift ;;
    --autostart) AUTOSTART_MODE="on"; shift ;;
    --keep-legacy-apps) KEEP_LEGACY_APPS=1; shift ;;
    --yes) ASSUME_YES=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: 未知参数: $1 (使用 --help 查看帮助)" >&2; exit 2 ;;
  esac
done

# Resolve real non-root user when invoked via sudo
TARGET_USER="${SUDO_USER:-$(id -un)}"
if [ "$TARGET_USER" = root ] && [ "$(uname -s)" = Darwin ]; then
  console_user="$(stat -f %Su /dev/console)"
  if [ "$console_user" != loginwindow ] && [ "$console_user" != _mbsetupuser ]; then
    TARGET_USER="$console_user"
  fi
fi
TARGET_UID="$(id -u "$TARGET_USER")"
TARGET_GROUP="$(id -gn "$TARGET_USER")"
TARGET_HOME="$HOME"
if [ "$TARGET_USER" != "$(id -un)" ]; then
  TARGET_HOME="$(dscl . -read "/Users/$TARGET_USER" NFSHomeDirectory | cut -d ' ' -f 2-)"
fi
APPS_DIR="${ELDEN_APPS_DIR:-/Applications}"
RECEIPTS="${ELDEN_RECEIPTS_DIR:-/Library/Application Support/org.elden.Toolbox/Receipts}"
USER_AGENTS_DIR="$TARGET_HOME/Library/LaunchAgents"
SYSTEM_DAEMONS_DIR="${ELDEN_LAUNCHD_DAEMONS_DIR:-/Library/LaunchDaemons}"
AGENTS_DIR="${ELDEN_LAUNCHD_AGENTS_DIR:-/Library/LaunchAgents}"
SYSTEM_AGENTS_DIR="${ELDEN_SYSTEM_AGENTS_DIR:-/System/Library/LaunchAgents}"

escape_ere() {
  printf '%s' "$1" | sed 's/[][(){}.^$*+?|\\]/\\&/g'
}

run_cmd() {
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '[DRY-RUN]'
    printf ' %q' "$@"
    printf '\n'
    return 0
  fi
  "$@"
}

run_root() {
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '[DRY-RUN][root]'
    printf ' %q' "$@"
    printf '\n'
    return 0
  fi
  if [ "$(id -u)" -eq 0 ]; then
    "$@"
  else
    sudo "$@"
  fi
}

run_as_user() {
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '[DRY-RUN][user:%s]' "$TARGET_USER"
    printf ' %q' "$@"
    printf '\n'
    return 0
  fi
  if [ "$(id -u)" -eq 0 ] && [ "$TARGET_USER" != "root" ]; then
    sudo -u "$TARGET_USER" "$@"
  else
    "$@"
  fi
}

install_user_app_bundle() {
  local src="$1"
  local dst="$2"
  # Strip foreign builder UID/GID from prebuilt archives and assign ownership to TARGET_USER.
  run_root mkdir -p "$dst"
  run_root rsync -ac --no-owner --no-group --delete "$src/" "$dst/"
  run_root chown -R "${TARGET_USER}:${TARGET_GROUP}" "$dst"
  run_root chmod -R u+rwX,go+rX,go-w "$dst"
}

install_root_app_bundle() {
  local src="$1"
  local dst="$2"
  # Root-owned bundle (required by elden-unlockd strict lstat root:wheel non-group-writable verification).
  if [ "$DRY_RUN" -eq 1 ]; then
    run_root mkdir -p "$dst"
    run_root rsync -ac --no-owner --no-group --delete "$src/" "$dst/"
    run_root chown -R root:wheel "$dst"
    run_root chmod -R u+rwX,go+rX,go-w "$dst"
    return 0
  fi
  local stage_dst="${dst}.stage.$$"
  local old_dst="${dst}.old.$$"
  run_root rm -rf "$stage_dst" "$old_dst"
  run_root mkdir -p "$stage_dst"
  run_root rsync -ac --no-owner --no-group "$src/" "$stage_dst/"
  run_root chown -R root:wheel "$stage_dst"
  run_root chmod -R u+rwX,go+rX,go-w "$stage_dst"
  if [ -e "$dst" ]; then
    run_root mv "$dst" "$old_dst"
  fi
  if ! run_root mv "$stage_dst" "$dst"; then
    if [ -e "$old_dst" ]; then
      run_root mv "$old_dst" "$dst" || true
    fi
    run_root rm -rf "$stage_dst"
    return 1
  fi
  run_root rm -rf "$old_dst"
}

find_artifact() {
  # Search packaged toolkit layout first (tools/<Dir>/<name>), then local build/ outputs
  local rel_pkg="$1"
  local rel_build="$2"
  if [ -e "$SCRIPT_DIR/$rel_pkg" ]; then
    echo "$SCRIPT_DIR/$rel_pkg"
    return 0
  fi
  if [ -e "$SCRIPT_DIR/$rel_build" ]; then
    echo "$SCRIPT_DIR/$rel_build"
    return 0
  fi
  if [ -e "$REPO_ROOT/.build/$rel_pkg" ]; then
    echo "$REPO_ROOT/.build/$rel_pkg"
    return 0
  fi
  return 1
}

write_user_app_agent() {
  local label="$1"
  local app_exec="$2"
  local extra_arg="${3:-}"
  local dst="$USER_AGENTS_DIR/${label}.plist"
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "[DRY-RUN][user:$TARGET_USER] write LaunchAgent $dst -> $app_exec ${extra_arg}"
    return 0
  fi
  run_as_user mkdir -p "$USER_AGENTS_DIR"
  if [ ! -f "$dst" ]; then
    local extra_xml=""
    if [ -n "$extra_arg" ]; then
      extra_xml="    <string>${extra_arg}</string>"
    fi
    cat <<PLIST | run_as_user tee "$dst" >/dev/null
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${label}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${app_exec}</string>
${extra_xml}
  </array>
  <key>LimitLoadToSessionType</key>
  <string>Aqua</string>
  <key>RunAtLoad</key>
  <true/>
</dict>
</plist>
PLIST
    run_as_user chmod 644 "$dst"
  fi
  local target="gui/${TARGET_UID}/${label}"
  if ! run_as_user launchctl enable "$target"; then
    service_failed "$label"
  elif [ "$label" = org.elden.EldenCenter ] && [ "$CENTER_SELF_UPDATE_UI" -eq 1 ]; then
    echo "    [就地更新] 当前管理窗口继续运行，重新打开应用后加载新版。"
  elif launchctl print "$target" >/dev/null 2>&1; then
    run_as_user launchctl kickstart -k "$target" || service_failed "$label"
  else
    run_as_user launchctl bootstrap "gui/${TARGET_UID}" "$dst" || service_failed "$label"
  fi
}

service_failed() {
  SERVICE_FAILURES+=("$1")
  echo "    [服务未就绪] $1。请在「系统设置 → 通用 → 登录项与扩展」允许后台运行，再到组件页重试。" >&2
}

disable_user_app_agent() {
  local label="$1"
  # Pitfall #59 BTM-safe: disable & bootout without deleting the plist (preserves macOS BTM UUID)
  run_as_user launchctl bootout "gui/${TARGET_UID}/${label}" 2>/dev/null || true
  run_as_user launchctl disable "gui/${TARGET_UID}/${label}" 2>/dev/null || true
}

# An absent plist is intentional only if the user opted out or launchd has an override.
# Receipts describe installed files independently of per-service registration.
skip_registration() {
  local label="$1" plist="$2" marker="$RECEIPTS/$1.no-autostart"
  if [ "$AUTOSTART_MODE" = off ]; then
    if [ ! -f "$plist" ]; then
      run_root install -d -m 755 "$RECEIPTS" || exit 1
      run_root touch "$marker" || exit 1
    fi
    echo "    [自启已跳过] $label"
    return 0
  fi
  if [ "$ACTION" = autostart-on ]; then return 1; fi
  if [ ! -f "$plist" ] && [ -f "$marker" ]; then
    echo "    [保留关闭] $label"
    return 0
  fi
  return 1
}

daemon_running() {
  local job
  job="$(launchctl print "$1" 2>/dev/null)" || return 1
  daemon_job_running "$job" && daemon_has_program "$job" "$2"
}

daemon_job_running() {
  # The job has nested resource coalitions with their own state fields.
  [ "$(awk '$1 == "state" && $2 == "=" {print $3; exit}' <<< "$1")" = running ]
}

daemon_has_program() {
  local program
  program="$(sed -n 's/^[[:space:]]*program = //p' <<< "$1" | head -n 1)"
  [ "$program" = "$2" ]
}

wait_for_daemon() {
  local attempt
  for attempt in {1..15}; do
    if daemon_running "$1" "$2"; then
      sleep 0.2
      if daemon_running "$1" "$2"; then return 0; fi
    fi
    sleep 0.2
  done
  return 1
}

install_system_daemon_btm_safe() {
  local label="$1" plist_src="$2"
  local plist_dst="${SYSTEM_DAEMONS_DIR}/${label}.plist" target="system/$1"
  local overrides program job changed=0
  if skip_registration "$label" "$plist_dst"; then return 0; fi
  if [ "$ACTION" != autostart-on ] && [ "$DRY_RUN" -eq 0 ]; then
    if ! overrides="$(launchctl print-disabled system)"; then
      service_failed "$label"
      return 0
    fi
    if launchd_label_is_disabled "$overrides" "$label"; then
      echo "    [保留关闭] $label"
      return 0
    fi
  fi
  if [ "$ACTION" = update ] && [ "$DRY_RUN" -eq 1 ]; then return 0; fi
  if [ "$ACTION" = update ] && ! launchctl print "$target" >/dev/null 2>&1; then
    if [ -f "$plist_dst" ]; then service_failed "$label"; fi
    return 0
  fi
  if [ "$DRY_RUN" -eq 0 ]; then
    program="$(plutil -extract ProgramArguments.0 raw "$plist_src")"
    if [ -L "$plist_dst" ] || [ "$(plutil -extract Label raw "$plist_src")" != "$label" ]; then
      echo "ERROR: 启动配置异常 $plist_dst" >&2
      return 1
    fi
  fi
  # Pitfall #59: repair in place, preserving the existing plist inode and BTM identity.
  if [ "$ACTION" != update ]; then
    if [ ! -f "$plist_dst" ]; then
      run_root install -o root -g wheel -m 644 "$plist_src" "$plist_dst"
    elif ! cmp -s "$plist_src" "$plist_dst"; then
      run_root cp "$plist_src" "$plist_dst"
      changed=1
    fi
  fi
  if [ "$ACTION" = install ] || [ "$ACTION" = autostart-on ]; then
    if ! run_root launchctl enable "$target"; then
      service_failed "$label"
      return 0
    fi
    if [ -f "$RECEIPTS/$label.no-autostart" ]; then run_root rm -f "$RECEIPTS/$label.no-autostart"; fi
  fi
  if job="$(launchctl print "$target" 2>/dev/null)"; then
    if [ "$ACTION" = repair ] && [ "$DRY_RUN" -eq 0 ] && ! daemon_has_program "$job" "$program"; then
      changed=1
    fi
    if [ "$changed" -eq 0 ]; then
      if ! run_root launchctl kickstart -k "$target" || { [ "$DRY_RUN" -eq 0 ] && ! wait_for_daemon "$target" "$program"; }; then
        service_failed "$label"
      fi
      return 0
    fi
    if ! run_root launchctl bootout "$target"; then
      service_failed "$label"
      return 0
    fi
  fi
  # launchd may have picked up the new plist before bootstrap. Check the actual job.
  run_root launchctl bootstrap system "$plist_dst" || echo "    [检查启动状态] $target" >&2
  if [ "$DRY_RUN" -eq 0 ] && ! wait_for_daemon "$target" "$program"; then
    service_failed "$label"
  fi
}

register_boot_healthy() {
  local label=org.elden.boot-healthy
  local dst="$AGENTS_DIR/$label.plist"
  if [ -f "$SYSTEM_AGENTS_DIR/org.erhai.boot-healthy.plist" ] || [ -f "$AGENTS_DIR/org.erhai.boot-healthy.plist" ]; then
    if [ "$ACTION" = autostart-on ]; then
      run_as_user launchctl enable "gui/$TARGET_UID/org.erhai.boot-healthy" || service_failed org.erhai.boot-healthy
    fi
    echo "    系统已内置启动健康打卡。"
    return 0
  fi
  if skip_registration "$label" "$dst"; then return 0; fi
  if [ "$ACTION" != autostart-on ] && [ "$DRY_RUN" -eq 0 ]; then
    local overrides
    if ! overrides="$(launchctl print-disabled "gui/$TARGET_UID")"; then
      service_failed "$label"
      return 0
    fi
    if launchd_label_is_disabled "$overrides" "$label"; then return 0; fi
  fi
  if [ ! -f "$dst" ]; then
    run_root install -o root -g wheel -m 644 "$SCRIPT_DIR/EldenOta/$label.plist" "$dst"
  fi
  if [ "$ACTION" != repair ]; then
    if run_as_user launchctl enable "gui/${TARGET_UID}/$label"; then
      run_root rm -f "$RECEIPTS/$label.no-autostart"
    else
      service_failed "$label"
    fi
  fi
}

launchd_label_is_disabled() {
  local overrides="$1"
  local label="$2"
  printf '%s\n' "$overrides" | grep -Eq "\"${label}\"[[:space:]]*=>[[:space:]]*(disabled|true)"
}

format_launchd_autostart_state() {
  local plist_path="$1"
  local overrides="$2"
  local label="$3"
  local on_text="${4:-开}"
  local off_text="${5:-关}"
  local disabled_text="${6:-已禁用}"
  if [ ! -f "$plist_path" ]; then
    printf '%s' "$off_text"
  elif launchd_label_is_disabled "$overrides" "$label"; then
    printf '%s' "$disabled_text"
  else
    printf '%s' "$on_text"
  fi
}

disable_system_daemon() {
  local label="$1"
  # Pitfall #59 BTM-safe: bootout & disable without deleting the plist (prevents duplicate BTM alerts on reinstall)
  run_root launchctl bootout "system/${label}" 2>/dev/null || true
  run_root launchctl disable "system/${label}" 2>/dev/null || true
}

queue_tcc_refresh_app() {
  local app_path="$1"
  local existing
  [ -n "$app_path" ] || return 0
  for existing in "${TCC_REFRESH_APPS[@]:-}"; do
    if [ "$existing" = "$app_path" ]; then return 0; fi
  done
  TCC_REFRESH_APPS+=("$app_path")
}

extract_app_bundle_id() {
  local app_path="$1"
  local plist="$app_path/Contents/Info.plist"
  local bid=""
  [ -f "$plist" ] || return 1
  if [ -x /usr/libexec/PlistBuddy ]; then
    bid="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist" 2>/dev/null || true)"
  fi
  if [ -z "$bid" ] && [ -x /usr/bin/defaults ]; then
    bid="$(/usr/bin/defaults read "$plist" CFBundleIdentifier 2>/dev/null || true)"
  fi
  [[ "$bid" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
  printf '%s\n' "$bid"
}

extract_app_csreq_hex() {
  local app_path="$1"
  local req_str tmp_req hex
  req_str="$(/usr/bin/codesign -d -r- "$app_path" 2>&1 | /usr/bin/sed -n 's/^# designated => //p' | /usr/bin/head -n 1)"
  [ -n "$req_str" ] || return 1
  tmp_req="$(mktemp "${TMPDIR:-/tmp}/elden-csreq.XXXXXX")" || return 1
  if ! /usr/bin/csreq -r="$req_str" -b "$tmp_req" >/dev/null 2>&1; then
    rm -f "$tmp_req"
    return 1
  fi
  hex="$(/usr/bin/od -An -tx1 "$tmp_req" 2>/dev/null | /usr/bin/tr -d ' \t\r\n' | /usr/bin/tr 'a-f' 'A-F')"
  rm -f "$tmp_req"
  [[ "$hex" =~ ^FADE0C00[0-9A-F]+$ ]] || return 1
  printf '%s\n' "$hex"
}

discover_tcc_dbs() {
  local db legacy_user p
  if [ -n "${ELDEN_TCC_DBS:-}" ]; then
    local IFS=':'
    for db in $ELDEN_TCC_DBS; do
      [ -f "$db" ] && printf 'test:%s\n' "$db"
    done
    return 0
  fi
  if [ -f "/Library/Application Support/com.apple.TCC/TCC.db" ]; then
    printf 'system:%s\n' "/Library/Application Support/com.apple.TCC/TCC.db"
  fi
  legacy_user="$TARGET_HOME/Library/Application Support/com.apple.TCC/TCC.db"
  if [ -f "$legacy_user" ]; then
    printf 'user:%s\n' "$legacy_user"
  fi
  if [ -x /usr/sbin/lsof ] && [ "$TARGET_USER" != "root" ]; then
    while IFS= read -r p; do
      [ -f "$p" ] || continue
      [ "$p" = "$legacy_user" ] && continue
      printf 'user:%s\n' "$p"
    done < <(/usr/sbin/lsof -Fn -a -c tccd -u "$TARGET_USER" 2>/dev/null | /usr/bin/sed -n 's/^n//p' | /usr/bin/grep '/TCC\.db$' | /usr/bin/sort -u || true)
  fi
}

refresh_tcc_csreqs_after_install() {
  [ "$(uname -s)" = Darwin ] || return 0
  [ "${#TCC_REFRESH_APPS[@]}" -gt 0 ] || return 0
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "[DRY-RUN][root] refresh existing TCC grants (auth_value=2 only) for: ${TCC_REFRESH_APPS[*]}"
    return 0
  fi
  if [ ! -x /usr/bin/codesign ] || [ ! -x /usr/bin/csreq ] || [ ! -x /usr/bin/sqlite3 ] || [ ! -x /usr/bin/od ]; then
    return 0
  fi
  local dbs=() line
  while IFS= read -r line; do
    [ -n "$line" ] && dbs+=("$line")
  done < <(discover_tcc_dbs)
  [ "${#dbs[@]}" -gt 0 ] || return 0

  local sys_changed=0 usr_changed=0 total_changed=0
  local app_path bid hex entry kind db_path sql changed
  for app_path in "${TCC_REFRESH_APPS[@]}"; do
    [ -d "$app_path" ] || continue
    bid="$(extract_app_bundle_id "$app_path" || true)"
    hex="$(extract_app_csreq_hex "$app_path" || true)"
    [ -n "$bid" ] && [ -n "$hex" ] || continue
    sql="PRAGMA busy_timeout = 3000; UPDATE access SET csreq = X'${hex}', last_modified = CAST(strftime('%s','now') AS INTEGER) WHERE client = '${bid}' AND client_type = 0 AND auth_value = 2 AND (csreq IS NULL OR upper(hex(csreq)) != '${hex}'); SELECT changes();"
    for entry in "${dbs[@]}"; do
      kind="${entry%%:*}"
      db_path="${entry#*:}"
      if [ "$kind" = "test" ]; then
        changed="$(/usr/bin/sqlite3 -batch -noheader -init /dev/null "$db_path" "$sql" 2>/dev/null | /usr/bin/tail -n 1 || true)"
      else
        changed="$(run_root /usr/bin/sqlite3 -batch -noheader -init /dev/null "$db_path" "$sql" 2>/dev/null | /usr/bin/tail -n 1 || true)"
      fi
      if [[ "$changed" =~ ^[1-9][0-9]*$ ]]; then
        total_changed=$((total_changed + changed))
        if [ "$kind" = "system" ]; then sys_changed=1; fi
        if [ "$kind" = "user" ]; then usr_changed=1; fi
      fi
    done
  done

  if [ "$sys_changed" -eq 1 ]; then
    run_root launchctl kickstart -k system/com.apple.tccd.system 2>/dev/null || true
  fi
  if [ "$usr_changed" -eq 1 ]; then
    run_as_user launchctl kickstart -k "gui/${TARGET_UID}/com.apple.tccd" 2>/dev/null || true
  fi
  if [ "$total_changed" -gt 0 ]; then
    echo "    [权限续期] 已同步 ${total_changed} 条既有 TCC 授权签名（仅延续已授权项，未新增权限）"
  fi
}

install_tool() {
  local item="$1"
  case "$item" in
    center)
      echo "==> [center] 安装统一单 App EldenCenter.app（含软键盘/触控板/设置/人脸入口/内置插件）+ 系统守护..."
      local app_src daemon_src plist_src npu_src
      daemon_src="$(find_artifact "EldenStatus/elden-refreshd" "EldenStatus/build/elden-refreshd")" || return 1
      npu_src="$(find_artifact "EldenStatus/elden-npud" "EldenStatus/build/elden-npud")" || return 1
      if [[ "$REPO_ROOT" == *EldenCenter.app/Contents/Resources/Toolkit ]]; then
        app_src="$(cd "$REPO_ROOT/../../.." && pwd)"
        if [ "$app_src" != "$APPS_DIR/EldenCenter.app" ]; then
          EXTERNAL_CENTER_SRC="$app_src"
        fi
      else
        app_src="$(find_artifact "EldenCenter/EldenCenter.app" "EldenCenter/build/EldenCenter.app")" || {
          echo "ERROR: 找不到预编译的 EldenCenter.app，请运行 tools/EldenCenter/build_elden_center.sh" >&2
          return 1
        }
      fi
      if [ ! -f "$RECEIPTS/center.json" ] && [ ! -x /usr/local/bin/elden-refreshd ]; then
        CENTER_FIRST_INSTALL=1
      fi
      login_overrides="$(launchctl print-disabled "gui/$TARGET_UID" 2>/dev/null || true)"
      if [ "$KEEP_LEGACY_APPS" -eq 0 ] && [ "$(uname -s)" = Darwin ]; then
        local legacy_label
        for legacy_label in org.elden.EldenStatus org.elden.EldenKeyboard; do
          if [ -f "$USER_AGENTS_DIR/$legacy_label.plist" ] && ! launchd_label_is_disabled "$login_overrides" "$legacy_label"; then
            LEGACY_AUTOSTART_PRESENT=1
          fi
        done
        legacy_apps=(
          "EldenStatus.app:org.elden.EldenStatus"
          "EldenToolbox.app:org.elden.EldenToolbox"
          "EldenKeyboard.app:org.elden.EldenKeyboard"
          "EldenPad.app:org.elden.EldenPad"
          "EldenUnlock.app:org.elden.EldenUnlock"
          "ErhaiOSK.app:org.erhai.osk"
          "ErhaiStatus.app:org.erhai.status"
        )
        local pair app_name bid
        for pair in "${legacy_apps[@]}"; do
          app_name="${pair%%:*}"
          bid="${pair#*:}"
          if [ -d "$APPS_DIR/$app_name" ]; then
            echo "    [单 App 升级迁移] 先重置旧权限 $bid 再移除 $app_name..."
            run_as_user /usr/bin/tccutil reset All "$bid" >/dev/null 2>&1 || run_root /usr/bin/tccutil reset All "$bid" >/dev/null 2>&1 || true
          fi
        done
        for legacy_label in org.elden.EldenStatus org.elden.EldenKeyboard org.erhai.osk org.erhai.status; do
          if [ -f "$USER_AGENTS_DIR/$legacy_label.plist" ] && ! launchd_label_is_disabled "$login_overrides" "$legacy_label"; then
            disable_user_app_agent "$legacy_label"
          fi
        done
      fi

      if [ "$DRY_RUN" -eq 0 ] && [ "$(uname -s)" = Darwin ]; then
        local escaped_dst escaped_src
        escaped_dst="$(escape_ere "$APPS_DIR/EldenCenter.app")"
        escaped_src="$(escape_ere "$app_src")"
        if run_as_user pgrep -f "^(${escaped_dst}|${escaped_src})/Contents/Helpers/EldenCenter( |$)" >/dev/null 2>&1; then
          # Let the active manager verify the result and hand off to the installed host.
          CENTER_SELF_UPDATE_UI=1
        fi
        if [ -n "$EXTERNAL_CENTER_SRC" ] && ! run_as_user pgrep -f "^${escaped_src}/Contents/(MacOS|Helpers)/" >/dev/null 2>&1; then
          EXTERNAL_CENTER_SRC=""
        fi
      fi
      if [ "$app_src" != "$APPS_DIR/EldenCenter.app" ]; then
        install_root_app_bundle "$app_src" "$APPS_DIR/EldenCenter.app"
        # When deployed offline from EldenToolbox.app's embedded tools/EldenCenter/EldenCenter.app,
        # seed Contents/Resources/Toolkit from $REPO_ROOT (excluding nested tools/EldenCenter) so
        # the installed EldenCenter.app stays self-contained for offline repairs and updates.
        if [ ! -f "$APPS_DIR/EldenCenter.app/Contents/Resources/Toolkit/tools/install_elden_toolkit.sh" ] && \
           [ -f "$REPO_ROOT/tools/install_elden_toolkit.sh" ]; then
          run_root mkdir -p "$APPS_DIR/EldenCenter.app/Contents/Resources/Toolkit"
          run_root rsync -ac --no-owner --no-group --exclude='/tools/EldenCenter' \
            "$REPO_ROOT/" "$APPS_DIR/EldenCenter.app/Contents/Resources/Toolkit/"
          run_root chown -R root:wheel "$APPS_DIR/EldenCenter.app/Contents/Resources/Toolkit"
          run_root chmod -R u+rwX,go+rX,go-w "$APPS_DIR/EldenCenter.app/Contents/Resources/Toolkit"
        fi
      else
        # Manually dragged EldenCenter.app in /Applications has user uid (501), which causes
        # elden-unlockd to reject settings changes as unauthorized; normalize ownership in place.
        run_root chown -R root:wheel "$APPS_DIR/EldenCenter.app"
        run_root chmod -R u+rwX,go+rX,go-w "$APPS_DIR/EldenCenter.app"
      fi
      if [ "$DRY_RUN" -eq 0 ] && [ "$(uname -s)" = Darwin ] && [ -f "$SCRIPT_DIR/elden_codesign.sh" ]; then
        # shellcheck source=/dev/null
        source "$SCRIPT_DIR/elden_codesign.sh"
        local local_sign_id
        local_sign_id="$(run_root bash -c "cd /tmp && source '$SCRIPT_DIR/elden_codesign.sh' && elden_ensure_local_signing_cert" 2>/dev/null | tail -n 1 || true)"
        if [ -n "$local_sign_id" ] && [ "$local_sign_id" != "-" ]; then
          run_root bash -c "cd /tmp && source '$SCRIPT_DIR/elden_codesign.sh' && elden_seal_sign_status_app '$APPS_DIR/EldenCenter.app' '$local_sign_id'" >/dev/null 2>&1 || true
          echo "    [固定签名] 已使用本机证书 ($ELDEN_LOCAL_CERT_CN) 密封签名 EldenCenter.app、Helpers 与 BuiltinPlugins"
        fi
      fi
      queue_tcc_refresh_app "$APPS_DIR/EldenCenter.app"
      run_root rm -f "$RECEIPTS/status.json" "$RECEIPTS/keyboard.json" 2>/dev/null || true

      run_root install -d -m 755 /usr/local/bin
      run_root install -o root -g wheel -m 755 "$daemon_src" /usr/local/bin/elden-refreshd
      install_system_daemon_btm_safe "org.elden.refreshd" "$SCRIPT_DIR/EldenStatus/org.elden.refreshd.plist"
      local warmup_src
      warmup_src="$(find_artifact "EldenStatus/elden-shader-warmup" "EldenStatus/build/elden-shader-warmup" || true)"
      if [ -n "${warmup_src:-}" ] && [ -e "$warmup_src" ]; then
        run_root install -o root -g wheel -m 755 "$warmup_src" /usr/local/bin/elden-shader-warmup
      fi
      run_root install -o root -g wheel -m 755 "$npu_src" /usr/local/bin/elden-npud
      install_system_daemon_btm_safe "org.elden.npud" "$SCRIPT_DIR/EldenStatus/org.elden.npud.plist"
      CENTER_ACTION="$ACTION"
      echo "    [已安装] $APPS_DIR/EldenCenter.app"
      ;;

    toolbox)
      echo "==> [toolbox] 安装 EldenToolbox.app（独立管理中心与权限设置页，应用级无后台常驻）..."
      local tb_src
      if [[ "$REPO_ROOT" == */Contents/Resources/Toolkit ]]; then
        tb_src="$(cd "$REPO_ROOT/../../.." && pwd)"
      else
        tb_src="$(find_artifact "EldenToolbox/EldenToolbox.app" "EldenToolbox/build/EldenToolbox.app")" || {
          echo "ERROR: 找不到预编译的 EldenToolbox.app" >&2
          return 1
        }
      fi
      if [ "$tb_src" = "$APPS_DIR/EldenToolbox.app" ]; then
        queue_tcc_refresh_app "$APPS_DIR/EldenToolbox.app"
        return 0
      fi
      install_user_app_bundle "$tb_src" "$APPS_DIR/EldenToolbox.app"
      queue_tcc_refresh_app "$APPS_DIR/EldenToolbox.app"
      echo "    [提示] EldenToolbox.app 已装到 $APPS_DIR/EldenToolbox.app（可随时从启动台打开检查权限与组件）"
      ;;

    status)
      echo "==> [status] 安装 EldenStatus.app（应用级）+ elden-refreshd（系统级）..."
      local app_src daemon_src plist_src npu_src
      app_src="$(find_artifact "EldenStatus/EldenStatus.app" "EldenStatus/build/EldenStatus.app")" || {
        echo "ERROR: 找不到预编译的 EldenStatus.app，请先下载 Releases toolkit 包或运行 tools/EldenStatus/build_elden_status.sh" >&2
        return 1
      }
      daemon_src="$(find_artifact "EldenStatus/elden-refreshd" "EldenStatus/build/elden-refreshd")" || {
        echo "ERROR: 找不到预编译的 elden-refreshd" >&2
        return 1
      }
      npu_src="$(find_artifact "EldenStatus/elden-npud" "EldenStatus/build/elden-npud")" || {
        echo "ERROR: 找不到预编译的 elden-npud" >&2
        return 1
      }
      plist_src="$SCRIPT_DIR/EldenStatus/org.elden.refreshd.plist"

      # Upgrade migration: when installing single-permission microkernel EldenStatus.app (with hosted workers),
      # reset legacy TCC grants BEFORE deleting old .app bundles (avoids LaunchServices OSStatus -10814 orphans),
      # then unload legacy LaunchAgents and remove redundant standalone apps while preserving user preferences.
      if [ "$KEEP_LEGACY_APPS" -eq 0 ] && [ -x "$app_src/Contents/Helpers/elden-kbd-worker" ] && [ "$(uname -s)" = Darwin ]; then
        local manual_tcc_orphans=()
        local legacy_found=0
        if [ -d "$APPS_DIR/EldenStatus.app/Contents/PlugIns/EldenPad.app" ] || [ -d "$APPS_DIR/EldenPad.app" ]; then
          legacy_found=1
          echo "    [升级迁移] 清理旧版 EldenPad 权限记录（先于删包，防止孤儿残留）..."
          if [ "$DRY_RUN" -eq 0 ]; then
            if ! run_as_user /usr/bin/tccutil reset All org.elden.EldenPad >/dev/null 2>&1; then
              if ! run_root /usr/bin/tccutil reset All org.elden.EldenPad >/dev/null 2>&1; then
                manual_tcc_orphans+=("EldenPad (org.elden.EldenPad)")
              fi
            fi
          fi
        fi
        if [ -d "$APPS_DIR/EldenKeyboard.app" ] || [ -f "$TARGET_HOME/Library/LaunchAgents/org.elden.EldenKeyboard.plist" ] || [ -f "/Library/LaunchAgents/org.elden.EldenKeyboard.plist" ]; then
          legacy_found=1
          echo "    [升级迁移] 清理旧版独立 EldenKeyboard 权限、自启项与冗余程序（保留个人键盘配置）..."
          if [ "$DRY_RUN" -eq 0 ]; then
            if [ -d "$APPS_DIR/EldenKeyboard.app" ]; then
              if ! run_as_user /usr/bin/tccutil reset All org.elden.EldenKeyboard >/dev/null 2>&1; then
                if ! run_root /usr/bin/tccutil reset All org.elden.EldenKeyboard >/dev/null 2>&1; then
                  manual_tcc_orphans+=("EldenKeyboard (org.elden.EldenKeyboard)")
                fi
              fi
            fi
            disable_user_app_agent "org.elden.EldenKeyboard"
            disable_user_app_agent "org.erhai.osk"
            disable_user_app_agent "org.erhai.status"
            run_as_user pkill -x EldenKeyboard 2>/dev/null || true
            run_as_user pkill -x EldenPad 2>/dev/null || true
            run_root rm -rf "$APPS_DIR/EldenKeyboard.app" "$APPS_DIR/EldenPad.app" "$APPS_DIR/ErhaiOSK.app" "$APPS_DIR/ErhaiStatus.app"
          else
            echo "    [DRY-RUN] tccutil reset All org.elden.EldenKeyboard && rm -rf $APPS_DIR/EldenKeyboard.app $APPS_DIR/EldenPad.app $APPS_DIR/ErhaiOSK.app $APPS_DIR/ErhaiStatus.app"
          fi
        fi
        if [ -d "$APPS_DIR/ErhaiOSK.app" ] || [ -d "$APPS_DIR/ErhaiStatus.app" ]; then
          legacy_found=1
          if [ "$DRY_RUN" -eq 0 ]; then
            [ -d "$APPS_DIR/ErhaiOSK.app" ] && { run_as_user /usr/bin/tccutil reset All org.erhai.osk >/dev/null 2>&1 || true; }
            [ -d "$APPS_DIR/ErhaiStatus.app" ] && { run_as_user /usr/bin/tccutil reset All org.erhai.status >/dev/null 2>&1 || true; }
            disable_user_app_agent "org.erhai.osk"
            disable_user_app_agent "org.erhai.status"
            run_root rm -rf "$APPS_DIR/ErhaiOSK.app" "$APPS_DIR/ErhaiStatus.app"
          fi
        fi
        if [ "${#manual_tcc_orphans[@]}" -gt 0 ]; then
          echo "    [强提示] 以下旧权限条目无法自动移除（旧包已提前删除）：${manual_tcc_orphans[*]}"
          echo "             请打开「系统设置 → 隐私与安全性 → 系统与App保护覆盖」，选中上述旧条目并点击左下角「-」号手动移除（或打开 Elden 工具箱 → 权限与授权 按弹窗指引操作）。"
        elif [ "$legacy_found" -eq 1 ]; then
          echo "    [升级迁移] 旧版多余独立组件与旧权限已清理完毕，仅保留单权限宿主 EldenStatus。"
        fi
      fi

      install_user_app_bundle "$app_src" "$APPS_DIR/EldenStatus.app"
      if [ "$DRY_RUN" -eq 0 ] && [ "$(uname -s)" = Darwin ] && [ -f "$SCRIPT_DIR/elden_codesign.sh" ]; then
        # Stage 2: anchor EldenStatus.app + Contents/Helpers/* to a stable local certificate when
        # available (or create one on-device) so future updates never invalidate TCC grants.
        # shellcheck source=/dev/null
        source "$SCRIPT_DIR/elden_codesign.sh"
        local local_sign_id
        local_sign_id="$(run_root bash -c "cd /tmp && source '$SCRIPT_DIR/elden_codesign.sh' && elden_ensure_local_signing_cert" 2>/dev/null | tail -n 1 || true)"
        if [ -n "$local_sign_id" ] && [ "$local_sign_id" != "-" ]; then
          run_root bash -c "cd /tmp && source '$SCRIPT_DIR/elden_codesign.sh' && elden_seal_sign_status_app '$APPS_DIR/EldenStatus.app' '$local_sign_id'" >/dev/null 2>&1 || true
          echo "    [固定签名] 已使用本机证书 ($ELDEN_LOCAL_CERT_CN) 密封签名 EldenStatus.app 及其内置 Worker"
        fi
      fi
      queue_tcc_refresh_app "$APPS_DIR/EldenStatus.app"
      if [ -d "$APPS_DIR/EldenStatus.app/Contents/PlugIns/EldenPad.app" ]; then
        queue_tcc_refresh_app "$APPS_DIR/EldenStatus.app/Contents/PlugIns/EldenPad.app"
      fi
      if [ -x "$APPS_DIR/EldenStatus.app/Contents/Helpers/elden-kbd-worker" ]; then
        # Avoid duplicate keyboard instances when EldenStatus hosts elden-kbd-worker directly:
        # bootout AND remove the legacy LaunchAgent plist so it never respawns after reboot.
        if [ "$DRY_RUN" -eq 0 ]; then
          disable_user_app_agent "org.elden.EldenKeyboard"
          run_as_user pkill -x EldenKeyboard 2>/dev/null || true
        fi
        echo "    [单权限宿主] 触控板与悬浮键盘已内置托管于 EldenStatus.app，仅需为 EldenStatus 开启一次「系统与App保护覆盖」权限"
      fi
      run_root install -d -m 755 /usr/local/bin
      run_root install -o root -g wheel -m 755 "$daemon_src" /usr/local/bin/elden-refreshd
      local warmup_src
      warmup_src="$(find_artifact "EldenStatus/elden-shader-warmup" "EldenStatus/build/elden-shader-warmup")" || true
      if [ -n "${warmup_src:-}" ] && [ -e "$warmup_src" ]; then
        run_root install -o root -g wheel -m 755 "$warmup_src" /usr/local/bin/elden-shader-warmup
      fi
      install_system_daemon_btm_safe "org.elden.refreshd" "$plist_src"
      run_root install -o root -g wheel -m 755 "$npu_src" /usr/local/bin/elden-npud
      install_system_daemon_btm_safe "org.elden.npud" "$SCRIPT_DIR/EldenStatus/org.elden.npud.plist"
      if [ "$ACTION" = install ] && { [ "$AUTOSTART_MODE" = on ] || [ ! -f "$RECEIPTS/status.json" ]; }; then
        STATUS_NEW_INSTALL=1
      fi
      ;;

    keyboard)
      if [ "$KEEP_LEGACY_APPS" -eq 0 ] && [ -x "$APPS_DIR/EldenStatus.app/Contents/Helpers/elden-kbd-worker" ]; then
        echo "==> [keyboard] 悬浮键盘已内置托管于 EldenStatus.app，自动跳过安装冗余独立版 EldenKeyboard.app（如需强制安装请加 --keep-legacy-apps）"
        return 0
      fi
      echo "==> [keyboard] 安装 EldenKeyboard.app（应用级）..."
      local kbd_src
      kbd_src="$(find_artifact "EldenKeyboard/EldenKeyboard.app" "EldenKeyboard/build/EldenKeyboard.app")" || {
        echo "ERROR: 找不到预编译的 EldenKeyboard.app，请先下载 Releases toolkit 包或运行 tools/EldenKeyboard/build_elden_keyboard.sh" >&2
        return 1
      }
      install_user_app_bundle "$kbd_src" "$APPS_DIR/EldenKeyboard.app"
      queue_tcc_refresh_app "$APPS_DIR/EldenKeyboard.app"
      if [ "$AUTOSTART_MODE" = "on" ]; then
        if [ -x "$APPS_DIR/EldenStatus.app/Contents/Helpers/elden-kbd-worker" ]; then
          echo "    [提示] 悬浮键盘已由 EldenStatus.app 同包托管，跳过重复注册 org.elden.EldenKeyboard 登录自启"
        else
          write_user_app_agent "org.elden.EldenKeyboard" "$APPS_DIR/EldenKeyboard.app/Contents/MacOS/EldenKeyboard"
        fi
      else
        echo "    [提示] EldenKeyboard.app 已装到 $APPS_DIR/EldenKeyboard.app（默认不自启，可随时在程序坞或 EldenStatus 菜单中打开）"
      fi
      ;;

    powerkey)
      echo "==> [powerkey] 安装 elden-powerkey-sleep（系统级守护进程）..."
      local pks_src plist_src
      pks_src="$(find_artifact "EldenPowerKeySleep/elden-powerkey-sleep" "EldenPowerKeySleep/build/elden-powerkey-sleep")" || {
        echo "ERROR: 找不到预编译的 elden-powerkey-sleep，请先下载 Releases toolkit 包或运行 tools/EldenPowerKeySleep/build_elden_powerkey_sleep.sh" >&2
        return 1
      }
      plist_src="$SCRIPT_DIR/EldenPowerKeySleep/org.elden.powerkey-sleep.plist"
      run_root install -d -m 755 /usr/local/libexec
      run_root install -o root -g wheel -m 755 "$pks_src" /usr/local/libexec/elden-powerkey-sleep
      install_system_daemon_btm_safe "org.elden.powerkey-sleep" "$plist_src"
      ;;

    ota)
      echo "==> [ota] 安装 elden-ota（系统级 CLI）与启动健康打卡 Agent..."
      local ota_src plist_src
      ota_src="$(find_artifact "EldenOta/elden-ota" "EldenOta/build/elden-ota")" || {
        echo "ERROR: 找不到预编译的 elden-ota" >&2
        return 1
      }
      plist_src="$SCRIPT_DIR/EldenOta/org.elden.boot-healthy.plist"
      if [ -f "$SCRIPT_DIR/components.json" ]; then
        run_root /bin/bash "$REPO_ROOT/scripts/elden-install-runtime.sh" "$SCRIPT_DIR/EldenOta" /opt/elden
      fi
      run_root install -d -m 755 /usr/local/bin /usr/local/libexec
      run_root install -o root -g wheel -m 755 "$ota_src" /usr/local/bin/elden-ota
      local mi_src
      mi_src="$(find_artifact "EldenOta/elden-macho-inventory" "EldenOta/build/elden-macho-inventory")" || true
      if [ -n "${mi_src:-}" ] && [ -e "$mi_src" ]; then
        run_root install -o root -g wheel -m 755 "$mi_src" /usr/local/libexec/elden-macho-inventory
      fi
      local files="$REPO_ROOT/scripts/elden-ota-files.txt"
      if [ ! -f "$files" ]; then
        echo "ERROR: 找不到 OTA 文件清单: $files" >&2
        return 1
      fi
      local missing_ota=() ota_rel
      while IFS= read -r ota_rel || [ -n "$ota_rel" ]; do
        ota_rel="${ota_rel#"${ota_rel%%[![:space:]]*}"}"
        ota_rel="${ota_rel%"${ota_rel##*[![:space:]]}"}"
        if [ -z "$ota_rel" ] || [[ "$ota_rel" == \#* ]]; then continue; fi
        if [ ! -e "$REPO_ROOT/$ota_rel" ]; then
          missing_ota+=("$ota_rel")
        fi
      done < "$files"
      if [ "${#missing_ota[@]}" -gt 0 ]; then
        echo "ERROR: 工具箱内置 OTA 清单缺少文件: ${missing_ota[*]}" >&2
        return 1
      fi
      run_root install -d -m 755 /opt/elden/repo
      run_root rsync -rltc --exclude=__pycache__ --exclude='*.pyc' --files-from="$files" "$REPO_ROOT/" /opt/elden/repo/
      run_root install -o root -g wheel -m 755 "$REPO_ROOT/scripts/elden-self-update.sh" /usr/local/bin/elden-self-update
      # Old system updaters check identity before downloading their replacement.
      # Component alignment is the first point where the new CLI is available.
      if [ "$DRY_RUN" -eq 1 ] || /usr/sbin/ioreg -r -c EldenEspDisk -d 1 | grep -q EldenEspDisk; then
        run_root /usr/local/bin/elden-ota ensure-identity --for-update ||
          echo "[提示] 设备身份检查未完成，系统更新时会自动重试。" >&2
      fi
      if [ "$ACTION" != update ]; then register_boot_healthy; fi
      ;;

    haptics)
      echo "==> [haptics] 安装 elden-haptic（纯 CLI，无自启）..."
      local hap_src
      hap_src="$(find_artifact "EldenHaptics/elden-haptic" "EldenHaptics/build/elden-haptic")" || {
        echo "ERROR: 找不到预编译的 elden-haptic" >&2
        return 1
      }
      run_root install -d -m 755 /usr/local/bin
      run_root install -o root -g wheel -m 755 "$hap_src" /usr/local/bin/elden-haptic
      ;;

    unlock)
      echo "==> [unlock] 安装 EldenUnlock（强系统级锁屏插件 + 内置人脸组件，默认不改写 AuthorizationDB）..."
      local pam_src settings_src bundle_src d_src ctl_src prev_src plist_src restore_src face_bin face_src
      bundle_src="$(find_artifact "EldenUnlock/EldenUnlockPlugin.bundle" "EldenUnlock/build/EldenUnlockPlugin.bundle")" || {
        echo "ERROR: 找不到预编译的 EldenUnlockPlugin.bundle" >&2
        return 1
      }
      admin_src="$(find_artifact "EldenUnlock/EldenAdmin.bundle" "EldenUnlock/build/EldenAdmin.bundle")" || return 1
      pam_src="$(find_artifact "EldenUnlock/pam_elden.so" "EldenUnlock/build/pam_elden.so")" || return 1
      settings_src="$(find_artifact "EldenUnlock/EldenUnlock.app" "EldenUnlock/build/EldenUnlock.app")" || {
        echo "ERROR: 缺少 EldenUnlock.app，请重新构建解锁工具" >&2
        return 1
      }
      d_src="$(find_artifact "EldenUnlock/elden-unlockd" "EldenUnlock/build/elden-unlockd")" || return 1
      ctl_src="$(find_artifact "EldenUnlock/elden-unlock-ctl" "EldenUnlock/build/elden-unlock-ctl")" || return 1
      prev_src="$(find_artifact "EldenUnlock/elden-unlock-preview" "EldenUnlock/build/elden-unlock-preview")" || true
      face_bin="$(find_artifact "EldenUnlock/Face/elden-face" "EldenUnlock/build/Face/elden-face")" || true
      plist_src="$SCRIPT_DIR/EldenUnlock/org.elden.unlockd.plist"
      restore_src="$SCRIPT_DIR/EldenUnlock/restore_authdb.sh"

      run_root mkdir -p "/Library/Application Support/org.elden.EldenUnlock" /usr/local/bin /Library/Security/SecurityAgentPlugins
      run_root chmod 0700 "/Library/Application Support/org.elden.EldenUnlock"
      run_root chown root:wheel "/Library/Application Support/org.elden.EldenUnlock"
      run_root install -d -m 0755 -o root -g wheel /Library/Security/EldenUnlock
      run_root install -o root -g wheel -m 0755 "$pam_src" /Library/Security/EldenUnlock/pam_elden.so
      run_root rsync -ac --delete "$admin_src/" /Library/Security/SecurityAgentPlugins/EldenAdmin.bundle/
      run_root chown -R root:wheel /Library/Security/SecurityAgentPlugins/EldenAdmin.bundle
      run_root chmod -R u+rwX,go+rX,go-w /Library/Security/SecurityAgentPlugins/EldenAdmin.bundle
      if [ "$KEEP_LEGACY_APPS" -eq 1 ] || { [ "$CENTER_SELECTED" -eq 0 ] && ! { [ "$DRY_RUN" -eq 0 ] && [ -x "$APPS_DIR/EldenCenter.app/Contents/Helpers/EldenUnlock" ]; }; }; then
        run_root rsync -ac --delete "$settings_src/" /Applications/EldenUnlock.app/
        run_root chown -R root:wheel /Applications/EldenUnlock.app
        run_root chmod -R u+rwX,go+rX,go-w /Applications/EldenUnlock.app
        queue_tcc_refresh_app /Applications/EldenUnlock.app
      else
        echo "    [单 App 整合] 人脸解锁设置已内置于 EldenCenter.app，跳过安装独立 EldenUnlock.app"
      fi
      run_root rsync -ac --delete "$bundle_src/" /Library/Security/SecurityAgentPlugins/EldenUnlockPlugin.bundle/
      run_root chown -R root:wheel /Library/Security/SecurityAgentPlugins/EldenUnlockPlugin.bundle
      run_root chmod -R 755 /Library/Security/SecurityAgentPlugins/EldenUnlockPlugin.bundle
      run_root install -o root -g wheel -m 0755 "$ctl_src" /usr/local/bin/elden-unlock-ctl
      if [ -n "${prev_src:-}" ] && [ -e "$prev_src" ]; then
        run_root install -o root -g wheel -m 0755 "$prev_src" /usr/local/bin/elden-unlock-preview
      fi
      run_root install -o root -g wheel -m 0700 "$restore_src" "/Library/Application Support/org.elden.EldenUnlock/restore_authdb.sh"
      run_root install -o root -g wheel -m 0700 "$d_src" "/Library/Application Support/org.elden.EldenUnlock/elden-unlockd"
      if [ -n "${face_bin:-}" ] && [ -e "$face_bin" ]; then
        face_src="$(dirname "$face_bin")"
        run_root install -d -m 0700 -o root -g wheel "/Library/Application Support/org.elden.EldenUnlock/Face"
        run_root rsync -ac --delete "$face_src/" "/Library/Application Support/org.elden.EldenUnlock/Face/"
        run_root chown -R root:wheel "/Library/Application Support/org.elden.EldenUnlock/Face"
        run_root chmod -R u+rwX,go+rX,go-w "/Library/Application Support/org.elden.EldenUnlock/Face"
        run_root chmod 0700 "/Library/Application Support/org.elden.EldenUnlock/Face"
        run_root chmod 0755 "/Library/Application Support/org.elden.EldenUnlock/Face/elden-face"
        if [ -e "$face_src/libonnxruntime.1.24.4.dylib" ]; then
          run_root chmod 0755 "/Library/Application Support/org.elden.EldenUnlock/Face/libonnxruntime.1.24.4.dylib"
        fi
        echo "    [已内置] 离线人脸识别组件已安装至 /Library/Application Support/org.elden.EldenUnlock/Face"
      else
        echo "    [提示] 当前目录未包含预编译人脸识别组件（EldenUnlock/Face/elden-face），已跳过人脸组件安装。"
      fi
      install_system_daemon_btm_safe "org.elden.unlockd" "$plist_src"
      if [ "$ACTION" = install ]; then UNLOCK_NEW_INSTALL=1; fi
      echo "    [安全提示] 已部署但未替换系统锁屏；需先通过 'sudo /usr/local/bin/elden-unlock-ctl backup-authdb' 备份后再按需启用。"
      ;;

    runtime)
      echo "==> [runtime] 安装系统级内置 Python 3.14 运行时（/opt/elden/python，免 Homebrew / 免 zstd）..."
      if [ ! -f "$REPO_ROOT/scripts/elden_runtime.py" ]; then
        echo "ERROR: 找不到 $REPO_ROOT/scripts/elden_runtime.py" >&2
        return 1
      fi
      if [ -f "$SCRIPT_DIR/EldenOta/runtime.tar.gz" ]; then
        run_root /bin/bash "$REPO_ROOT/scripts/elden-install-runtime.sh" "$SCRIPT_DIR/EldenOta" /opt/elden
      else
        run_root /usr/bin/python3 "$REPO_ROOT/scripts/elden_runtime.py" ensure --system
      fi
      run_root install -d -m 755 /opt/elden/bin /usr/local/bin
      run_root ln -sfn /opt/elden/python/bin/python3 /opt/elden/bin/python3
      run_root ln -sfn /opt/elden/python/bin/python3 /usr/local/bin/elden-python3
      ;;

    *)
      echo "ERROR: 未知工具代号 '$item'（合法值: center center-all ${ALL_TOOLS[*]} runtime）" >&2
      return 1
      ;;
  esac
}

reset_elden_power_sysctls() {
  # Restore default CPU/GPU/thermal sysctls in case daemon termination bypassed its exit handler.
  run_root /bin/sh -c 'for kv in \
    kern.erhai_cpu.thermal_profile=0 \
    kern.erhai_cpu.all_clusters=0 \
    kern.erhai_cpu.cap0_khz=0 \
    kern.erhai_cpu.cap1_khz=0 \
    kern.erhai_cpu.min0_khz=0 \
    kern.erhai_cpu.min1_khz=0 \
    kern.erhai_cpu.down_rate_limit_us=1000 \
    machdep.sm8750_gpu_min_mhz=0 \
    machdep.sm8750_gpu_busy_target=750 \
    machdep.sm8750_gpu_max_mhz=0; do
    sysctl -w "$kv" >/dev/null 2>&1 || true
  done'
}

uninstall_tool() {
  local item="$1"
  case "$item" in
    center)
      echo "==> [center] 卸载 EldenCenter.app 与 elden-refreshd / elden-npud（BTM 安全禁用自启）..."
      disable_user_app_agent "org.elden.EldenCenter"
      disable_system_daemon "org.elden.refreshd"
      disable_system_daemon "org.elden.npud"
      run_root rm -f /usr/local/bin/elden-npud
      reset_elden_power_sysctls
      run_root rm -rf "$APPS_DIR/EldenCenter.app"
      run_root rm -f /usr/local/bin/elden-refreshd /usr/local/bin/elden-shader-warmup
      ;;
    toolbox)
      echo "==> [toolbox] 卸载 EldenToolbox.app..."
      run_root rm -rf "$APPS_DIR/EldenToolbox.app"
      ;;
    status)
      echo "==> [status] 卸载 EldenStatus.app 与 elden-refreshd（BTM 安全禁用自启）..."
      disable_user_app_agent "org.elden.EldenStatus"
      disable_system_daemon "org.elden.refreshd"
      disable_system_daemon "org.elden.npud"
      run_root rm -f /usr/local/bin/elden-npud
      reset_elden_power_sysctls
      run_root rm -rf "$APPS_DIR/EldenStatus.app"
      run_root rm -f /usr/local/bin/elden-refreshd /usr/local/bin/elden-shader-warmup
      ;;
    keyboard)
      echo "==> [keyboard] 卸载 EldenKeyboard.app..."
      disable_user_app_agent "org.elden.EldenKeyboard"
      run_root rm -rf "$APPS_DIR/EldenKeyboard.app"
      ;;
    powerkey)
      echo "==> [powerkey] 卸载 elden-powerkey-sleep..."
      disable_system_daemon "org.elden.powerkey-sleep"
      run_root rm -f /usr/local/libexec/elden-powerkey-sleep
      ;;
    ota)
      echo "==> [ota] 卸载 elden-ota 并禁用 org.elden.boot-healthy..."
      disable_user_app_agent "org.elden.boot-healthy"
      run_root rm -f /usr/local/bin/elden-ota /usr/local/bin/elden-self-update /usr/local/libexec/elden-macho-inventory
      run_root rm -rf /opt/elden/repo
      ;;
    haptics)
      echo "==> [haptics] 卸载 elden-haptic..."
      run_root rm -f /usr/local/bin/elden-haptic
      ;;
    unlock)
      # Quiesce org.elden.unlockd before privileged guard checks so concurrent
      # configuration requests cannot re-enable admin/sudo rules mid-uninstall.
      local unlockd_was_loaded=0
      if [ "$DRY_RUN" -eq 0 ] && launchctl print system/org.elden.unlockd >/dev/null 2>&1; then
        unlockd_was_loaded=1
        run_root launchctl bootout system/org.elden.unlockd 2>/dev/null || true
      fi
      restore_unlockd_if_needed() {
        if [ "$unlockd_was_loaded" -eq 1 ] && [ -f /Library/LaunchDaemons/org.elden.unlockd.plist ]; then
          run_root launchctl enable system/org.elden.unlockd 2>/dev/null || true
          run_root launchctl bootstrap system /Library/LaunchDaemons/org.elden.unlockd.plist 2>/dev/null || true
        fi
      }
      # A simulated run prints the guard and succeeds without reading the device.
      if ! run_root /bin/sh -c '
        base="/Library/Application Support/org.elden.EldenUnlock"
        if [ -d "$base" ]; then
          cd "$base" || exit 1
          for item in admin-*.plist admin-face.enabled; do
            if [ -e "$item" ]; then exit 1; fi
          done
        fi
        exit 0'; then
        restore_unlockd_if_needed
        echo "请先在 EldenUnlock 中关闭管理员快捷验证，恢复系统授权规则。" >&2
        return 1
      fi
      # Check /etc/pam.d/sudo_local as root and distinguish read errors from clean absence.
      local sudo_rc=0
      run_root /bin/sh -c '
        cd /etc/pam.d || exit 11
        if [ ! -e sudo_local ] && [ ! -L sudo_local ]; then
          # Confirm absence even if the metadata lookup failed.
          files=$(/bin/ls -A1) || exit 11
          printf "%s\n" "$files" | /usr/bin/grep -Fx sudo_local >/dev/null
          [ "$?" -eq 1 ] && exit 0
          exit 11
        fi
        [ -f sudo_local ] || exit 11
        /usr/bin/grep -F pam_elden sudo_local >/dev/null
        case $? in
          1) exit 0 ;;
          0) exit 10 ;;
          *) exit 11 ;;
        esac' || sudo_rc=$?
      if [ "$sudo_rc" -ne 0 ]; then
        restore_unlockd_if_needed
        if [ "$sudo_rc" -eq 10 ]; then
          echo "请先在 EldenUnlock 中关闭终端 sudo。" >&2
        else
          echo "无法读取 sudo_local。" >&2
        fi
        echo "已停止卸载，保留现有 PAM 模块。" >&2
        return 1
      fi
      echo "==> [unlock] 还原 AuthorizationDB 并卸载 EldenUnlock..."
      if [ -x "/Library/Application Support/org.elden.EldenUnlock/restore_authdb.sh" ]; then
        run_root bash "/Library/Application Support/org.elden.EldenUnlock/restore_authdb.sh"
      elif [ -x "$SCRIPT_DIR/EldenUnlock/restore_authdb.sh" ]; then
        run_root bash "$SCRIPT_DIR/EldenUnlock/restore_authdb.sh"
      fi
      disable_system_daemon "org.elden.unlockd"
      run_root rm -rf /Library/Security/SecurityAgentPlugins/EldenAdmin.bundle
      run_root rm -f /Library/Security/EldenUnlock/pam_elden.so
      run_root rm -rf /Applications/EldenUnlock.app
      run_root rm -rf /Library/Security/SecurityAgentPlugins/EldenUnlockPlugin.bundle
      run_root rm -f /usr/local/bin/elden-unlock-ctl /usr/local/bin/elden-unlock-preview
      run_root rm -rf "/Library/Application Support/org.elden.EldenUnlock"
      ;;
    *)
      echo "ERROR: 未知工具代号 '$item'" >&2
      return 1
      ;;
  esac
}

set_autostart() {
  local mode="$1"  # on | off
  local item="$2"
  case "$item" in
    center)
      if [ "$mode" = "on" ]; then
        write_user_app_agent "org.elden.EldenCenter" "$APPS_DIR/EldenCenter.app/Contents/MacOS/EldenCenter" "--background"
      else
        disable_user_app_agent "org.elden.EldenCenter"
      fi
      ;;
    refreshd|npud)
      if [ "$mode" = on ]; then
        if [ "$DRY_RUN" -eq 0 ] && [ ! -x "/usr/local/bin/elden-$item" ]; then
          echo "ERROR: 缺少 elden-$item，请先修复状态中心。" >&2
          return 1
        fi
        install_system_daemon_btm_safe "org.elden.$item" "$SCRIPT_DIR/EldenStatus/org.elden.$item.plist"
      else
        disable_system_daemon "org.elden.$item"
        if [ "$item" = refreshd ]; then reset_elden_power_sysctls; fi
      fi
      ;;
    toolbox)
      echo "    [toolbox] EldenToolbox.app 为按需打开的独立管理中心，无后台自启项。"
      ;;
    status)
      if [ "$mode" = "on" ]; then
        write_user_app_agent "org.elden.EldenStatus" "$APPS_DIR/EldenStatus.app/Contents/MacOS/EldenStatus"
      else
        disable_user_app_agent "org.elden.EldenStatus"
      fi
      ;;
    keyboard)
      if [ "$mode" = "on" ]; then
        write_user_app_agent "org.elden.EldenKeyboard" "$APPS_DIR/EldenKeyboard.app/Contents/MacOS/EldenKeyboard"
      else
        disable_user_app_agent "org.elden.EldenKeyboard"
      fi
      ;;
    powerkey)
      if [ "$mode" = "on" ]; then
        if [ "$DRY_RUN" -eq 0 ] && [ ! -x /usr/local/libexec/elden-powerkey-sleep ]; then
          echo "ERROR: 未检测到已安装的 /usr/local/libexec/elden-powerkey-sleep，请先运行 --install powerkey。" >&2
          return 1
        fi
        AUTOSTART_MODE="on"
        install_system_daemon_btm_safe "org.elden.powerkey-sleep" "$SCRIPT_DIR/EldenPowerKeySleep/org.elden.powerkey-sleep.plist"
      else
        disable_system_daemon "org.elden.powerkey-sleep"
      fi
      ;;
    ota)
      if [ "$mode" = "on" ]; then
        register_boot_healthy
      else
        disable_user_app_agent "org.elden.boot-healthy"
      fi
      ;;
    haptics)
      echo "    [haptics] elden-haptic 是纯命令行工具，无后台自启项。"
      ;;
    unlock)
      if [ "$mode" = "on" ]; then
        if [ "$DRY_RUN" -eq 0 ] && ! run_root test -x "/Library/Application Support/org.elden.EldenUnlock/elden-unlockd"; then
          echo "ERROR: 未检测到已安装的 elden-unlockd，请先运行 --install unlock。" >&2
          return 1
        fi
        AUTOSTART_MODE="on"
        install_system_daemon_btm_safe "org.elden.unlockd" "$SCRIPT_DIR/EldenUnlock/org.elden.unlockd.plist"
      else
        disable_system_daemon "org.elden.unlockd"
      fi
      ;;
    *)
      echo "ERROR: 未知工具代号 '$item'" >&2
      return 1
      ;;
  esac
}

show_status() {
  echo "=== TB322FC (elden) 配套工具当前安装与自启状态 ==="
  printf "%-10s %-14s %-12s %-20s %s\n" "代号" "层级" "已安装" "开机/登录自启" "主要路径"
  printf "%-10s %-14s %-12s %-20s %s\n" "----" "----" "------" "-------------" "--------"

  local user_overrides="" sys_overrides=""
  user_overrides="$(launchctl print-disabled "gui/${TARGET_UID}" 2>/dev/null || true)"
  sys_overrides="$(launchctl print-disabled system 2>/dev/null || true)"

  local ct_app="否" ct_app_auto ct_daemon_auto ct_auto
  [ -d "$APPS_DIR/EldenCenter.app" ] && ct_app="是"
  ct_app_auto="$(format_launchd_autostart_state "$USER_AGENTS_DIR/org.elden.EldenCenter.plist" "$user_overrides" "org.elden.EldenCenter" "App:开" "App:关" "App:已禁用")"
  ct_daemon_auto="$(format_launchd_autostart_state "${SYSTEM_DAEMONS_DIR}/org.elden.refreshd.plist" "$sys_overrides" "org.elden.refreshd" "Daemon:开" "Daemon:关" "Daemon:已禁用")"
  ct_auto="${ct_app_auto}/${ct_daemon_auto}"
  printf "%-10s %-14s %-12s %-20s %s\n" "center" "统一单App" "$ct_app" "$ct_auto" "$APPS_DIR/EldenCenter.app + BuiltinPlugins"

  local tb_app="否"
  [ -d "$APPS_DIR/EldenToolbox.app" ] && tb_app="是"
  printf "%-10s %-14s %-12s %-20s %s\n" "toolbox" "应用级" "$tb_app" "无(按需打开)" "$APPS_DIR/EldenToolbox.app"

  local st_app="否" st_app_auto st_daemon_auto st_auto
  [ -d "$APPS_DIR/EldenStatus.app" ] && st_app="是"
  st_app_auto="$(format_launchd_autostart_state "$USER_AGENTS_DIR/org.elden.EldenStatus.plist" "$user_overrides" "org.elden.EldenStatus" "App:开" "App:关" "App:已禁用")"
  st_daemon_auto="$(format_launchd_autostart_state "${SYSTEM_DAEMONS_DIR}/org.elden.refreshd.plist" "$sys_overrides" "org.elden.refreshd" "Daemon:开" "Daemon:关" "Daemon:已禁用")"
  st_auto="${st_app_auto}/${st_daemon_auto}"
  printf "%-10s %-14s %-12s %-20s %s\n" "status" "应用+系统级" "$st_app" "$st_auto" "$APPS_DIR/EldenStatus.app + elden-refreshd + elden-npud"

  local kb_app="否" kb_auto
  [ -d "$APPS_DIR/EldenKeyboard.app" ] && kb_app="是"
  kb_auto="$(format_launchd_autostart_state "$USER_AGENTS_DIR/org.elden.EldenKeyboard.plist" "$user_overrides" "org.elden.EldenKeyboard" "开" "关" "已禁用")"
  printf "%-10s %-14s %-12s %-20s %s\n" "keyboard" "应用级" "$kb_app" "$kb_auto" "$APPS_DIR/EldenKeyboard.app"

  local pk_bin="否" pk_auto
  [ -x /usr/local/libexec/elden-powerkey-sleep ] && pk_bin="是"
  pk_auto="$(format_launchd_autostart_state "${SYSTEM_DAEMONS_DIR}/org.elden.powerkey-sleep.plist" "$sys_overrides" "org.elden.powerkey-sleep" "开(系统级)" "关" "已禁用(系统级)")"
  printf "%-10s %-14s %-12s %-20s %s\n" "powerkey" "系统级" "$pk_bin" "$pk_auto" "/usr/local/libexec/elden-powerkey-sleep"

  local ota_bin="否" ota_auto="关"
  [ -x /usr/local/bin/elden-ota ] && ota_bin="是"
  if [ -f "$AGENTS_DIR/org.elden.boot-healthy.plist" ]; then
    ota_auto="$(format_launchd_autostart_state "$AGENTS_DIR/org.elden.boot-healthy.plist" "$user_overrides" "org.elden.boot-healthy" "开(elden一次性)" "关" "已禁用")"
  fi
  if [ -f "$SYSTEM_AGENTS_DIR/org.erhai.boot-healthy.plist" ] || [ -f "$AGENTS_DIR/org.erhai.boot-healthy.plist" ]; then
    if ! launchd_label_is_disabled "$user_overrides" org.erhai.boot-healthy; then
      ota_auto="系统内置(erhai)"
    elif [ "$ota_auto" = 关 ]; then
      ota_auto="已禁用"
    fi
  fi
  printf "%-10s %-14s %-12s %-20s %s\n" "ota" "系统级CLI" "$ota_bin" "$ota_auto" "/usr/local/bin/elden-ota"

  local hap_bin="否"
  [ -x /usr/local/bin/elden-haptic ] && hap_bin="是"
  printf "%-10s %-14s %-12s %-20s %s\n" "haptics" "系统级CLI" "$hap_bin" "无(纯CLI)" "/usr/local/bin/elden-haptic"

  local ul_bin="否" ul_auto
  [ -d /Library/Security/SecurityAgentPlugins/EldenUnlockPlugin.bundle ] && ul_bin="是"
  if [ "$ul_bin" = "是" ] && [ -x "/Library/Application Support/org.elden.EldenUnlock/Face/elden-face" ]; then
    ul_bin="是(+人脸)"
  fi
  ul_auto="$(format_launchd_autostart_state "${SYSTEM_DAEMONS_DIR}/org.elden.unlockd.plist" "$sys_overrides" "org.elden.unlockd" "Daemon:开" "关" "Daemon:已禁用")"
  printf "%-10s %-14s %-12s %-20s %s\n" "unlock" "强系统级" "$ul_bin" "$ul_auto" "/Library/Security/SecurityAgentPlugins/EldenUnlockPlugin.bundle"

  if [ -x /opt/erhai/libexec/sm8750-rotated ]; then
    local locked_val
    locked_val="$(defaults read org.erhai.sm8750-rotated Locked 2>/dev/null || echo 0)"
    echo "屏幕方向初始化工具: /opt/erhai/libexec/sm8750-rotated (方向锁定: $([ "$locked_val" = "1" ] && echo "已锁定" || echo "未锁定/自动旋转"))"
  fi
}

apply_init_rotation() {
  local deg="$1"
  case "$deg" in
    0|90|180|270) ;;
    *) echo "ERROR: 屏幕方向角度仅支持 0 / 90 / 180 / 270（收到: '$deg'）" >&2; exit 2 ;;
  esac
  local bin="/opt/erhai/libexec/sm8750-rotated"
  if [ "$DRY_RUN" -eq 0 ] && [ ! -x "$bin" ]; then
    echo "ERROR: 未找到 ${bin}（请在 Y700 四代 macOS 实机上运行）" >&2
    exit 1
  fi
  echo "==> 初始化内置屏幕方向为 ${deg}°（不锁定自动旋转，BackBoard 原生触控坐标自动跟随）..."
  run_as_user "$bin" --set "$deg"
  echo "DONE ✅ 已切换内置屏幕至 ${deg}°（如需锁定当前方向不再自动旋转，可运行 --lock-rotation on）"
}

apply_lock_rotation() {
  local mode="$1"
  local bool_val=""
  case "$mode" in
    on|1|true) bool_val="true" ;;
    off|0|false) bool_val="false" ;;
    *) echo "ERROR: --lock-rotation 仅支持 on 或 off（收到: '$mode'）" >&2; exit 2 ;;
  esac
  echo "==> 设置自动旋转锁定为: $mode ..."
  run_as_user defaults write org.erhai.sm8750-rotated Locked -bool "$bool_val"
  run_as_user notifyutil -p org.erhai.sm8750-rotated.prefs
  echo "DONE ✅ 自动旋转锁定已设置为: $mode"
}

expand_items() {
  local raw="$1"
  if [ "$raw" = "all" ]; then
    printf '%s\n' "${ALL_TOOLS[@]}"
    return 0
  fi
  if [ "$raw" = "center-all" ]; then
    printf '%s\n' "${CENTER_ALL_TOOLS[@]}"
    return 0
  fi
  local IFS=','
  for x in $raw; do
    x="$(echo "$x" | tr -d '[:space:]')"
    [ -n "$x" ] && printf '%s\n' "$x"
  done
}

interactive_menu() {
  show_status
  local has_center=0
  if find_artifact "EldenCenter/EldenCenter.app" "EldenCenter/build/EldenCenter.app" >/dev/null 2>&1; then
    has_center=1
  fi
  if [ "$has_center" -eq 1 ]; then
    cat <<'MENU'

请选择操作:
  1) 推荐一键安装统一单 App 全家桶（EldenCenter.app + 电源键 + OTA + 震动 + 锁屏人脸服务）
  2) 仅安装统一单 App 基础套件（EldenCenter.app + 电源键 + OTA，不含锁屏插件）
  3) 自定义选择安装（输入代号，逗号分隔，如: center,powerkey,ota 或 center-all）
  4) 卸载指定工具或全部卸载
  5) 单独开启/关闭某工具的开机自启
  6) 初始化屏幕方向（横屏 90° / 270° 或竖屏 0°，默认不锁定自动旋转）
  7) 更新指定组件，保留当前自启设置
  0) 退出
MENU
  else
    cat <<'MENU'

请选择操作:
  1) 推荐一键安装常用 5 件套（toolbox + status + keyboard + powerkey + ota，含安全自启）
  2) 安装全部 7 套工具（含 haptics + unlock 触控锁屏插件）
  3) 自定义选择安装（输入代号，逗号分隔，如: toolbox,status,keyboard,powerkey）
  4) 卸载指定工具或全部卸载
  5) 单独开启/关闭某工具的开机自启
  6) 初始化屏幕方向（横屏 90° / 270° 或竖屏 0°，默认不锁定自动旋转）
  7) 更新指定组件，保留当前自启设置
  0) 退出
MENU
  fi
  read -r -p "输入序号 [0-7]: " choice
  case "$choice" in
    1)
      ACTION="install"
      if [ "$has_center" -eq 1 ]; then
        ITEMS_ARG="center-all"
      else
        ITEMS_ARG="toolbox,status,keyboard,powerkey,ota"
      fi
      ;;
    2)
      ACTION="install"
      if [ "$has_center" -eq 1 ]; then
        ITEMS_ARG="center,powerkey,ota"
      else
        ITEMS_ARG="all"
      fi
      ;;
    3)
      ACTION="install"
      read -r -p "输入要安装的工具代号（toolbox,status,keyboard,powerkey,ota,haptics,unlock 或 all）: " ITEMS_ARG
      read -r -p "是否为应用级工具开启登录自启？[y/N]: " ans
      if [[ "$ans" =~ ^[Yy]$ ]]; then AUTOSTART_MODE="on"; fi
      ;;
    4)
      ACTION="uninstall"
      read -r -p "输入要卸载的工具代号（逗号分隔，或 all）: " ITEMS_ARG
      ;;
    5)
      read -r -p "输入 on(开启自启) 或 off(关闭自启): " sw
      [ "$sw" = "on" ] && ACTION="autostart-on" || ACTION="autostart-off"
      read -r -p "输入工具代号（center,status,keyboard,refreshd,npud,powerkey,ota,unlock）: " ITEMS_ARG
      ;;
    6)
      ACTION="init-rotation"
      read -r -p "输入初始屏幕方向角度（90=横屏默认, 270=反向横屏, 0=竖屏）[90]: " ROTATION_ARG
      if [ -z "$ROTATION_ARG" ]; then ROTATION_ARG="90"; fi
      ;;
    7)
      ACTION="update"
      read -r -p "输入要更新的组件代号（逗号分隔）: " ITEMS_ARG
      ;;
    0|"") exit 0 ;;
    *) echo "无效序号" >&2; exit 2 ;;
  esac
}

if [ -z "$ACTION" ]; then
  interactive_menu
fi

if [ "$ACTION" = "status" ]; then
  show_status
  exit 0
fi

if [ "$ACTION" = "init-rotation" ]; then
  apply_init_rotation "$ROTATION_ARG"
  exit 0
fi

if [ "$ACTION" = "lock-rotation" ]; then
  apply_lock_rotation "$ROTATION_ARG"
  exit 0
fi

if [ -z "$ITEMS_ARG" ]; then
  echo "ERROR: 请指定工具代号（如 status,keyboard,powerkey 或 all）" >&2
  exit 2
fi

if [ "${#BATCH_ACTIONS[@]}" -eq 0 ]; then
  BATCH_ACTIONS=("$ACTION")
  BATCH_ITEMS=("$ITEMS_ARG")
elif [ "$ACTION" != install ] && [ "$ACTION" != update ] && [ "$ACTION" != repair ]; then
  echo "ERROR: 安装、修复和更新不能与其他操作混用。" >&2
  exit 2
fi
ITEMS=()
ACTIONS=()
for index in "${!BATCH_ITEMS[@]}"; do
  while IFS= read -r line; do
    if [ "$line" = center ]; then CENTER_SELECTED=1; fi
    ITEMS+=("$line")
    ACTIONS+=("${BATCH_ACTIONS[$index]}")
  done < <(expand_items "${BATCH_ITEMS[$index]}")
done

if [ "$ASSUME_YES" -eq 0 ] && [ "$DRY_RUN" -eq 0 ] && [ -t 0 ]; then
  echo "即将执行: $ACTION -> ${ITEMS[*]} (自启策略: $AUTOSTART_MODE)"
  read -r -p "确认继续？[Y/n]: " confirm
  if [[ "$confirm" =~ ^[Nn]$ ]]; then
    echo "已取消。"
    exit 0
  fi
fi

for index in "${!ITEMS[@]}"; do
  item="${ITEMS[$index]}"
  ACTION="${ACTIONS[$index]}"
  case "$ACTION" in
    install|repair|update)
      install_tool "$item"
      if [ "$item" != toolbox ] && [ "$item" != runtime ] && [ -f "$SCRIPT_DIR/components.json" ]; then
        run_root install -d -m 755 "$RECEIPTS"
        run_root install -o root -g wheel -m 644 "$SCRIPT_DIR/components.json" "$RECEIPTS/$item.json"
      fi
      ;;
    uninstall)
      uninstall_tool "$item"
      run_root rm -f "$RECEIPTS/$item.json"
      ;;
    autostart-on) set_autostart "on" "$item" ;;
    autostart-off) set_autostart "off" "$item" ;;
  esac
done

if [ "$ACTION" = install ] || [ "$ACTION" = repair ] || [ "$ACTION" = update ]; then
  refresh_tcc_csreqs_after_install
fi

# Only initialize login on first install or an enabled legacy migration.
if [ -n "$CENTER_ACTION" ]; then
  if [ "$KEEP_LEGACY_APPS" -eq 0 ] && [ "$(uname -s)" = Darwin ]; then
    # A legacy toolbox can be the source of the embedded installer. Retire it only
    # after copying all payloads and receipts. Limit termination to the old bundles.
    for pair in "${legacy_apps[@]}"; do
      app_name="${pair%%:*}"
      if [ ! -d "$APPS_DIR/$app_name" ]; then continue; fi
      pattern="^$(escape_ere "$APPS_DIR/$app_name")/Contents/"
      if [ "$DRY_RUN" -eq 0 ]; then
        if [ "$app_name" = EldenToolbox.app ] && run_as_user pgrep -f "$pattern" >/dev/null 2>&1; then
          LEGACY_TOOLBOX_WAS_RUNNING=1
        fi
        run_as_user pkill -f "$pattern" 2>/dev/null || true
      fi
      run_root rm -rf "$APPS_DIR/$app_name"
    done
  fi
  label=org.elden.EldenCenter
  if [ "$AUTOSTART_MODE" != off ] && ! launchd_label_is_disabled "${login_overrides:-}" "$label"; then
    if [ "$CENTER_ACTION" = install ] && { [ "$CENTER_FIRST_INSTALL" -eq 1 ] || [ "$AUTOSTART_MODE" = on ] ||
         { [ "$LEGACY_AUTOSTART_PRESENT" -eq 1 ] && [ ! -f "$USER_AGENTS_DIR/$label.plist" ]; }; }; then
      write_user_app_agent "$label" "$APPS_DIR/EldenCenter.app/Contents/MacOS/EldenCenter" "--background"
    elif [ "$CENTER_SELF_UPDATE_UI" -eq 0 ] && [ -f "$USER_AGENTS_DIR/$label.plist" ] && launchctl print "gui/$TARGET_UID/$label" >/dev/null 2>&1; then
      run_as_user launchctl kickstart -k "gui/$TARGET_UID/$label" || service_failed "$label"
    fi
  fi
  if [ "$LEGACY_TOOLBOX_WAS_RUNNING" -eq 1 ] && [ "$DRY_RUN" -eq 0 ] && [ "$(uname -s)" = Darwin ] && [ -d "$APPS_DIR/EldenCenter.app" ]; then
    echo "    [窗口切换] 正在拉起全新的 EldenCenter 管理中心窗口..."
    run_as_user /usr/bin/open -a "$APPS_DIR/EldenCenter.app" >/dev/null 2>&1 || true
  fi
  if [ "$CENTER_SELF_UPDATE_UI" -eq 0 ] && [ -n "$EXTERNAL_CENTER_SRC" ] && [ "${#SERVICE_FAILURES[@]}" -eq 0 ] && [ "$DRY_RUN" -eq 0 ] && [ "$(uname -s)" = Darwin ] && [ -d "$APPS_DIR/EldenCenter.app" ]; then
    echo "    [防双开切换] 正在关闭临时目录旧进程并切到 /Applications/EldenCenter.app..."
    escaped_ext_src="$(escape_ere "$EXTERNAL_CENTER_SRC")"
    (
      sleep 0.4
      run_as_user pkill -f "^${escaped_ext_src}/Contents/(MacOS|Helpers)/" 2>/dev/null || true
      sleep 0.3
      run_as_user /usr/bin/open -a "$APPS_DIR/EldenCenter.app" >/dev/null 2>&1 || true
    ) >/dev/null 2>&1 &
  fi
elif [ "$STATUS_NEW_INSTALL" -eq 1 ] && [ "$AUTOSTART_MODE" != off ]; then
  login_overrides="$(launchctl print-disabled "gui/$TARGET_UID" 2>/dev/null || true)"
  if ! launchd_label_is_disabled "$login_overrides" org.elden.EldenStatus &&
       { [ "$AUTOSTART_MODE" = on ] || [ "$UNLOCK_NEW_INSTALL" -eq 1 ] ||
         [ -d /Library/Security/SecurityAgentPlugins/EldenUnlockPlugin.bundle ]; }; then
    write_user_app_agent "org.elden.EldenStatus" "$APPS_DIR/EldenStatus.app/Contents/MacOS/EldenStatus"
  fi
fi

if [ "${#SERVICE_FAILURES[@]}" -gt 0 ]; then
  echo "服务未就绪：${SERVICE_FAILURES[*]}。请在「登录项与扩展」允许后台运行后回到组件页重试。" >&2
  exit 3
fi

echo "DONE ✅ 操作完成 ($ACTION: ${ITEMS[*]})"
