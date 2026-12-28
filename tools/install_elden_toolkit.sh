#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Unified interactive installer, uninstaller & auto-start manager for the
# Lenovo Legion Y700 Gen 4 (TB322FC / elden) macOS companion toolkit.
#
# Usage:
#   bash tools/install_elden_toolkit.sh                       # Interactive menu
#   bash tools/install_elden_toolkit.sh --status              # Inspect installed status & auto-start
#   bash tools/install_elden_toolkit.sh --install all         # Install all 6 tools (BTM-safe)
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
ROTATION_ARG=""
AUTOSTART_MODE="default"   # default | on | off
DRY_RUN=0
ASSUME_YES=0

ALL_TOOLS=(status keyboard powerkey ota haptics unlock)

usage() {
  cat <<'EOF'
联想拯救者 Y700 四代 (TB322FC / elden) macOS 配套工具统一安装 / 卸载与自启管理脚本

用法:
  bash tools/install_elden_toolkit.sh                         # 进入中文交互式菜单
  bash tools/install_elden_toolkit.sh --status                # 查看 6 套工具当前安装层级与自启状态
  bash tools/install_elden_toolkit.sh --install <清单|all>    # 安装指定工具（逗号分隔，如 status,keyboard,powerkey）
  bash tools/install_elden_toolkit.sh --uninstall <清单|all>  # 卸载指定工具（安全清理 LaunchAgent/Daemon）
  bash tools/install_elden_toolkit.sh --autostart-on <清单>   # 为指定工具开启开机/登录自启
  bash tools/install_elden_toolkit.sh --autostart-off <清单>  # 为指定工具关闭开机/登录自启
  bash tools/install_elden_toolkit.sh --init-rotation <角度>  # 可选初始化内屏方向（0/90/180/270，不锁定自动旋转）
  bash tools/install_elden_toolkit.sh --lock-rotation <on|off> # 可选开启或关闭自动旋转锁定

选项:
  --no-autostart   安装时仅拷贝程序/CLI，不注册或禁用开机自启（适合手动按需运行）
  --autostart      安装时同时为应用级工具（EldenStatus / EldenKeyboard）注册登录自启
  --yes            跳过确认提示
  --dry-run        仅打印将执行的安装/卸载命令，不修改系统文件
  -h, --help       显示本帮助

可选工具代号与默认层级 / 自启策略:
  status    [应用级 + 系统级] EldenStatus.app (/Applications) + elden-refreshd (/usr/local/bin + LaunchDaemon)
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
  unlock    [强系统级] EldenUnlock.app + EldenUnlockPlugin.bundle (/Library/Security/SecurityAgentPlugins) + elden-unlockd (LaunchDaemon)
            · 部署设置应用、插件与守护进程，不自动修改 AuthorizationDB；卸载时自动先调用 restore_authdb.sh 还原原生锁屏
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --status) ACTION="status"; shift ;;
    --install) ACTION="install"; ITEMS_ARG="${2:-}"; shift 2 ;;
    --uninstall) ACTION="uninstall"; ITEMS_ARG="${2:-}"; shift 2 ;;
    --autostart-on) ACTION="autostart-on"; ITEMS_ARG="${2:-}"; shift 2 ;;
    --autostart-off) ACTION="autostart-off"; ITEMS_ARG="${2:-}"; shift 2 ;;
    --init-rotation) ACTION="init-rotation"; ROTATION_ARG="${2:-}"; shift 2 ;;
    --lock-rotation) ACTION="lock-rotation"; ROTATION_ARG="${2:-}"; shift 2 ;;
    --no-autostart) AUTOSTART_MODE="off"; shift ;;
    --autostart) AUTOSTART_MODE="on"; shift ;;
    --yes) ASSUME_YES=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: 未知参数: $1 (使用 --help 查看帮助)" >&2; exit 2 ;;
  esac
done

# Resolve real non-root user when invoked via sudo
TARGET_USER="${SUDO_USER:-$(id -un)}"
TARGET_UID="$(id -u "$TARGET_USER")"
TARGET_HOME="$(eval echo "~$TARGET_USER")"
USER_AGENTS_DIR="$TARGET_HOME/Library/LaunchAgents"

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
  local dst="$USER_AGENTS_DIR/${label}.plist"
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "[DRY-RUN][user:$TARGET_USER] write LaunchAgent $dst -> $app_exec"
    return 0
  fi
  run_as_user mkdir -p "$USER_AGENTS_DIR"
  if [ ! -f "$dst" ]; then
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
  </array>
  <key>LimitLoadToSessionType</key>
  <string>Aqua</string>
  <key>RunAtLoad</key>
  <true/>
</dict>
</plist>
PLIST
    run_as_user chmod 644 "$dst"
    run_as_user launchctl enable "gui/${TARGET_UID}/${label}" 2>/dev/null || true
    run_as_user launchctl bootstrap "gui/${TARGET_UID}" "$dst" 2>/dev/null || true
  else
    # Pitfall #59 BTM-safe: keep existing plist in place and kickstart
    run_as_user launchctl enable "gui/${TARGET_UID}/${label}" 2>/dev/null || true
    run_as_user launchctl kickstart -k "gui/${TARGET_UID}/${label}" 2>/dev/null || \
      run_as_user launchctl bootstrap "gui/${TARGET_UID}" "$dst" 2>/dev/null || true
  fi
}

disable_user_app_agent() {
  local label="$1"
  # Pitfall #59 BTM-safe: disable & bootout without deleting the plist (preserves macOS BTM UUID)
  run_as_user launchctl bootout "gui/${TARGET_UID}/${label}" 2>/dev/null || true
  run_as_user launchctl disable "gui/${TARGET_UID}/${label}" 2>/dev/null || true
}

install_system_daemon_btm_safe() {
  local label="$1"
  local plist_src="$2"
  local plist_dst="/Library/LaunchDaemons/${label}.plist"
  if [ "$AUTOSTART_MODE" = "off" ]; then
    echo "    [自启已跳过] 未注册系统守护进程 $label（如需后续启用请运行 --autostart-on）"
    return 0
  fi
  if [ ! -f "$plist_dst" ]; then
    run_root install -o root -g wheel -m 644 "$plist_src" "$plist_dst"
    run_root launchctl enable "system/${label}" 2>/dev/null || true
    run_root launchctl bootstrap system "$plist_dst"
  else
    # Pitfall #59 BTM-safe: never unlink/recreate existing plist on in-place update
    run_root launchctl enable "system/${label}" 2>/dev/null || true
    run_root launchctl kickstart -k "system/${label}" 2>/dev/null || run_root launchctl bootstrap system "$plist_dst"
  fi
}

disable_system_daemon() {
  local label="$1"
  # Pitfall #59 BTM-safe: bootout & disable without deleting the plist (prevents duplicate BTM alerts on reinstall)
  run_root launchctl bootout "system/${label}" 2>/dev/null || true
  run_root launchctl disable "system/${label}" 2>/dev/null || true
}

install_tool() {
  local item="$1"
  case "$item" in
    status)
      echo "==> [status] 安装 EldenStatus.app（应用级）+ elden-refreshd（系统级）..."
      local app_src daemon_src plist_src
      app_src="$(find_artifact "EldenStatus/EldenStatus.app" "EldenStatus/build/EldenStatus.app")" || {
        echo "ERROR: 找不到预编译的 EldenStatus.app，请先下载 Releases toolkit 包或运行 tools/EldenStatus/build_elden_status.sh" >&2
        return 1
      }
      daemon_src="$(find_artifact "EldenStatus/elden-refreshd" "EldenStatus/build/elden-refreshd")" || {
        echo "ERROR: 找不到预编译的 elden-refreshd" >&2
        return 1
      }
      plist_src="$SCRIPT_DIR/EldenStatus/org.elden.refreshd.plist"

      run_cmd mkdir -p /Applications/EldenStatus.app
      run_cmd rsync -a --delete "$app_src/" /Applications/EldenStatus.app/
      run_root install -d -m 755 /usr/local/bin
      run_root install -o root -g wheel -m 755 "$daemon_src" /usr/local/bin/elden-refreshd
      install_system_daemon_btm_safe "org.elden.refreshd" "$plist_src"

      if [ "$AUTOSTART_MODE" = "on" ]; then
        write_user_app_agent "org.elden.EldenStatus" "/Applications/EldenStatus.app/Contents/MacOS/EldenStatus"
      elif [ "$AUTOSTART_MODE" = "off" ]; then
        echo "    [提示] EldenStatus.app 已装到 /Applications/EldenStatus.app（未设置登录自启）"
      else
        echo "    [提示] EldenStatus.app 已装到 /Applications/EldenStatus.app（默认不自启；如需开机自动显示菜单栏，请运行 --autostart-on status）"
      fi
      ;;

    keyboard)
      echo "==> [keyboard] 安装 EldenKeyboard.app（应用级）..."
      local kbd_src
      kbd_src="$(find_artifact "EldenKeyboard/EldenKeyboard.app" "EldenKeyboard/build/EldenKeyboard.app")" || {
        echo "ERROR: 找不到预编译的 EldenKeyboard.app，请先下载 Releases toolkit 包或运行 tools/EldenKeyboard/build_elden_keyboard.sh" >&2
        return 1
      }
      run_cmd mkdir -p /Applications/EldenKeyboard.app
      run_cmd rsync -a --delete "$kbd_src/" /Applications/EldenKeyboard.app/
      if [ "$AUTOSTART_MODE" = "on" ]; then
        write_user_app_agent "org.elden.EldenKeyboard" "/Applications/EldenKeyboard.app/Contents/MacOS/EldenKeyboard"
      else
        echo "    [提示] EldenKeyboard.app 已装到 /Applications/EldenKeyboard.app（默认不自启，可随时在程序坞或 EldenStatus 菜单中打开）"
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
      run_root install -d -m 755 /usr/local/bin
      run_root install -o root -g wheel -m 755 "$ota_src" /usr/local/bin/elden-ota
      if [ "$AUTOSTART_MODE" = "off" ]; then
        echo "    [自启已跳过] 仅安装 /usr/local/bin/elden-ota，未安装 boot-healthy LaunchAgent"
      elif [ -f /System/Library/LaunchAgents/org.erhai.boot-healthy.plist ] || [ -f /Library/LaunchAgents/org.erhai.boot-healthy.plist ]; then
        echo "    [已跳过重复项] 检测到系统镜像已自带 org.erhai.boot-healthy.plist，无需重复安装 org.elden.boot-healthy.plist"
      else
        if [ ! -f /Library/LaunchAgents/org.elden.boot-healthy.plist ]; then
          run_root install -o root -g wheel -m 644 "$plist_src" /Library/LaunchAgents/org.elden.boot-healthy.plist
        fi
        echo "    [已安装] /Library/LaunchAgents/org.elden.boot-healthy.plist（登录时一次性打卡后即退出，非常驻）"
      fi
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
      echo "==> [unlock] 安装 EldenUnlock（强系统级锁屏插件，默认不改写 AuthorizationDB）..."
      local pam_src settings_src bundle_src d_src ctl_src prev_src plist_src restore_src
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
      plist_src="$SCRIPT_DIR/EldenUnlock/org.elden.unlockd.plist"
      restore_src="$SCRIPT_DIR/EldenUnlock/restore_authdb.sh"

      run_root mkdir -p "/Library/Application Support/org.elden.EldenUnlock" /usr/local/bin /Library/Security/SecurityAgentPlugins
      run_root chmod 0700 "/Library/Application Support/org.elden.EldenUnlock"
      run_root chown root:wheel "/Library/Application Support/org.elden.EldenUnlock"
      run_root install -d -m 0755 -o root -g wheel /Library/Security/EldenUnlock
      run_root install -o root -g wheel -m 0755 "$pam_src" /Library/Security/EldenUnlock/pam_elden.so
      run_root rsync -a --delete "$admin_src/" /Library/Security/SecurityAgentPlugins/EldenAdmin.bundle/
      run_root chown -R root:wheel /Library/Security/SecurityAgentPlugins/EldenAdmin.bundle
      run_root chmod -R u+rwX,go+rX,go-w /Library/Security/SecurityAgentPlugins/EldenAdmin.bundle
      run_root rsync -a --delete "$settings_src/" /Applications/EldenUnlock.app/
      run_root chown -R root:wheel /Applications/EldenUnlock.app
      run_root chmod -R u+rwX,go+rX,go-w /Applications/EldenUnlock.app
      run_root rsync -a --delete "$bundle_src/" /Library/Security/SecurityAgentPlugins/EldenUnlockPlugin.bundle/
      run_root chown -R root:wheel /Library/Security/SecurityAgentPlugins/EldenUnlockPlugin.bundle
      run_root chmod -R 755 /Library/Security/SecurityAgentPlugins/EldenUnlockPlugin.bundle
      run_root install -o root -g wheel -m 0755 "$ctl_src" /usr/local/bin/elden-unlock-ctl
      if [ -n "${prev_src:-}" ] && [ -e "$prev_src" ]; then
        run_root install -o root -g wheel -m 0755 "$prev_src" /usr/local/bin/elden-unlock-preview
      fi
      run_root install -o root -g wheel -m 0700 "$restore_src" "/Library/Application Support/org.elden.EldenUnlock/restore_authdb.sh"
      run_root install -o root -g wheel -m 0700 "$d_src" "/Library/Application Support/org.elden.EldenUnlock/elden-unlockd"
      install_system_daemon_btm_safe "org.elden.unlockd" "$plist_src"
      echo "    [安全提示] 已部署但未替换系统锁屏；需先通过 'sudo /usr/local/bin/elden-unlock-ctl backup-authdb' 备份后再按需启用。"
      ;;

    *)
      echo "ERROR: 未知工具代号 '$item'（合法值: ${ALL_TOOLS[*]}）" >&2
      return 1
      ;;
  esac
}

uninstall_tool() {
  local item="$1"
  case "$item" in
    status)
      echo "==> [status] 卸载 EldenStatus.app 与 elden-refreshd（BTM 安全禁用自启）..."
      disable_user_app_agent "org.elden.EldenStatus"
      disable_system_daemon "org.elden.refreshd"
      # Restore default CPU frequency ceilings in case daemon termination bypassed its exit handler.
      run_root /bin/sh -c 'sysctl -w kern.erhai_cpu.cap0_khz=0 kern.erhai_cpu.cap1_khz=0 >/dev/null 2>&1 || true'
      run_cmd rm -rf /Applications/EldenStatus.app
      run_root rm -f /usr/local/bin/elden-refreshd
      ;;
    keyboard)
      echo "==> [keyboard] 卸载 EldenKeyboard.app..."
      disable_user_app_agent "org.elden.EldenKeyboard"
      run_cmd rm -rf /Applications/EldenKeyboard.app
      ;;
    powerkey)
      echo "==> [powerkey] 卸载 elden-powerkey-sleep..."
      disable_system_daemon "org.elden.powerkey-sleep"
      run_root rm -f /usr/local/libexec/elden-powerkey-sleep
      ;;
    ota)
      echo "==> [ota] 卸载 elden-ota 并禁用 org.elden.boot-healthy..."
      disable_user_app_agent "org.elden.boot-healthy"
      run_root rm -f /usr/local/bin/elden-ota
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
      if ! run_root /bin/sh -c '
        cd /etc/pam.d || exit 1
        if [ ! -e sudo_local ] && [ ! -L sudo_local ]; then
          # Confirm absence even if the metadata lookup failed.
          files=$(/bin/ls -A1) || exit 1
          printf "%s\n" "$files" | /usr/bin/grep -Fx sudo_local >/dev/null
          [ "$?" -eq 1 ]
          exit
        fi
        [ -f sudo_local ] || exit 1
        /usr/bin/grep -F pam_elden sudo_local >/dev/null
        case $? in
          1) exit 0 ;;
          0) echo "请先在 EldenUnlock 中关闭终端 sudo。" >&2 ;;
          *) echo "无法读取 sudo_local。" >&2 ;;
        esac
        exit 1'; then
        restore_unlockd_if_needed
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
    status)
      if [ "$mode" = "on" ]; then
        write_user_app_agent "org.elden.EldenStatus" "/Applications/EldenStatus.app/Contents/MacOS/EldenStatus"
        AUTOSTART_MODE="on"
        install_system_daemon_btm_safe "org.elden.refreshd" "$SCRIPT_DIR/EldenStatus/org.elden.refreshd.plist"
      else
        disable_user_app_agent "org.elden.EldenStatus"
        disable_system_daemon "org.elden.refreshd"
        run_root /bin/sh -c 'sysctl -w kern.erhai_cpu.cap0_khz=0 kern.erhai_cpu.cap1_khz=0 >/dev/null 2>&1 || true'
      fi
      ;;
    keyboard)
      if [ "$mode" = "on" ]; then
        write_user_app_agent "org.elden.EldenKeyboard" "/Applications/EldenKeyboard.app/Contents/MacOS/EldenKeyboard"
      else
        disable_user_app_agent "org.elden.EldenKeyboard"
      fi
      ;;
    powerkey)
      if [ "$mode" = "on" ]; then
        AUTOSTART_MODE="on"
        install_system_daemon_btm_safe "org.elden.powerkey-sleep" "$SCRIPT_DIR/EldenPowerKeySleep/org.elden.powerkey-sleep.plist"
      else
        disable_system_daemon "org.elden.powerkey-sleep"
      fi
      ;;
    ota)
      if [ "$mode" = "on" ]; then
        if [ ! -f /Library/LaunchAgents/org.elden.boot-healthy.plist ]; then
          run_root install -o root -g wheel -m 644 "$SCRIPT_DIR/EldenOta/org.elden.boot-healthy.plist" /Library/LaunchAgents/org.elden.boot-healthy.plist
        fi
        run_as_user launchctl enable "gui/${TARGET_UID}/org.elden.boot-healthy" 2>/dev/null || true
      else
        disable_user_app_agent "org.elden.boot-healthy"
      fi
      ;;
    haptics)
      echo "    [haptics] elden-haptic 是纯命令行工具，无后台自启项。"
      ;;
    unlock)
      if [ "$mode" = "on" ]; then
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
  printf "%-10s %-14s %-12s %-18s %s\n" "代号" "层级" "已安装" "开机/登录自启" "主要路径"
  printf "%-10s %-14s %-12s %-18s %s\n" "----" "----" "------" "-------------" "--------"

  local st_app="否" st_auto="App:关"
  [ -d /Applications/EldenStatus.app ] && st_app="是"
  [ -f "$USER_AGENTS_DIR/org.elden.EldenStatus.plist" ] && st_auto="App:开"
  [ -f /Library/LaunchDaemons/org.elden.refreshd.plist ] && st_auto="${st_auto}/Daemon:开" || st_auto="${st_auto}/Daemon:关"
  printf "%-10s %-14s %-12s %-18s %s\n" "status" "应用+系统级" "$st_app" "$st_auto" "/Applications/EldenStatus.app + /usr/local/bin/elden-refreshd"

  local kb_app="否" kb_auto="关"
  [ -d /Applications/EldenKeyboard.app ] && kb_app="是"
  [ -f "$USER_AGENTS_DIR/org.elden.EldenKeyboard.plist" ] && kb_auto="开"
  printf "%-10s %-14s %-12s %-18s %s\n" "keyboard" "应用级" "$kb_app" "$kb_auto" "/Applications/EldenKeyboard.app"

  local pk_bin="否" pk_auto="关"
  [ -x /usr/local/libexec/elden-powerkey-sleep ] && pk_bin="是"
  [ -f /Library/LaunchDaemons/org.elden.powerkey-sleep.plist ] && pk_auto="开(系统级)"
  printf "%-10s %-14s %-12s %-18s %s\n" "powerkey" "系统级" "$pk_bin" "$pk_auto" "/usr/local/libexec/elden-powerkey-sleep"

  local ota_bin="否" ota_auto="关"
  [ -x /usr/local/bin/elden-ota ] && ota_bin="是"
  if [ -f /Library/LaunchAgents/org.elden.boot-healthy.plist ]; then
    ota_auto="开(elden一次性)"
  elif [ -f /System/Library/LaunchAgents/org.erhai.boot-healthy.plist ] || [ -f /Library/LaunchAgents/org.erhai.boot-healthy.plist ]; then
    ota_auto="系统内置(erhai)"
  fi
  printf "%-10s %-14s %-12s %-18s %s\n" "ota" "系统级CLI" "$ota_bin" "$ota_auto" "/usr/local/bin/elden-ota"

  local hap_bin="否"
  [ -x /usr/local/bin/elden-haptic ] && hap_bin="是"
  printf "%-10s %-14s %-12s %-18s %s\n" "haptics" "系统级CLI" "$hap_bin" "无(纯CLI)" "/usr/local/bin/elden-haptic"

  local ul_bin="否" ul_auto="关"
  [ -d /Library/Security/SecurityAgentPlugins/EldenUnlockPlugin.bundle ] && ul_bin="是"
  [ -f /Library/LaunchDaemons/org.elden.unlockd.plist ] && ul_auto="Daemon:开"
  printf "%-10s %-14s %-12s %-18s %s\n" "unlock" "强系统级" "$ul_bin" "$ul_auto" "/Library/Security/SecurityAgentPlugins/EldenUnlockPlugin.bundle"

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
    echo "ERROR: 未找到 $bin（请在 Y700 四代 macOS 实机上运行）" >&2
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
  local IFS=','
  for x in $raw; do
    x="$(echo "$x" | tr -d '[:space:]')"
    [ -n "$x" ] && printf '%s\n' "$x"
  done
}

interactive_menu() {
  show_status
  cat <<'MENU'

请选择操作:
  1) 推荐一键安装常用 4 件套（status + keyboard + powerkey + ota，含安全自启）
  2) 安装全部 6 套工具（含 haptics + unlock 触控锁屏插件）
  3) 自定义选择安装（输入代号，逗号分隔，如: status,keyboard,powerkey）
  4) 卸载指定工具或全部卸载
  5) 单独开启/关闭某工具的开机自启
  6) 初始化屏幕方向（横屏 90° / 270° 或竖屏 0°，默认不锁定自动旋转）
  0) 退出
MENU
  read -r -p "输入序号 [0-6]: " choice
  case "$choice" in
    1) ACTION="install"; ITEMS_ARG="status,keyboard,powerkey,ota" ;;
    2) ACTION="install"; ITEMS_ARG="all" ;;
    3)
      ACTION="install"
      read -r -p "输入要安装的工具代号（status,keyboard,powerkey,ota,haptics,unlock 或 all）: " ITEMS_ARG
      read -r -p "是否为应用级工具开启登录自启？[y/N]: " ans
      [[ "$ans" =~ ^[Yy]$ ]] && AUTOSTART_MODE="on"
      ;;
    4)
      ACTION="uninstall"
      read -r -p "输入要卸载的工具代号（逗号分隔，或 all）: " ITEMS_ARG
      ;;
    5)
      read -r -p "输入 on(开启自启) 或 off(关闭自启): " sw
      [ "$sw" = "on" ] && ACTION="autostart-on" || ACTION="autostart-off"
      read -r -p "输入工具代号（status,keyboard,powerkey,ota,unlock）: " ITEMS_ARG
      ;;
    6)
      ACTION="init-rotation"
      read -r -p "输入初始屏幕方向角度（90=横屏默认, 270=反向横屏, 0=竖屏）[90]: " ROTATION_ARG
      [ -z "$ROTATION_ARG" ] && ROTATION_ARG="90"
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

ITEMS=()
while IFS= read -r line; do
  [ -n "$line" ] && ITEMS+=("$line")
done < <(expand_items "$ITEMS_ARG")

if [ "$ASSUME_YES" -eq 0 ] && [ "$DRY_RUN" -eq 0 ] && [ -t 0 ]; then
  echo "即将执行: $ACTION -> ${ITEMS[*]} (自启策略: $AUTOSTART_MODE)"
  read -r -p "确认继续？[Y/n]: " confirm
  if [[ "$confirm" =~ ^[Nn]$ ]]; then
    echo "已取消。"
    exit 0
  fi
fi

for item in "${ITEMS[@]}"; do
  case "$ACTION" in
    install) install_tool "$item" ;;
    uninstall) uninstall_tool "$item" ;;
    autostart-on) set_autostart "on" "$item" ;;
    autostart-off) set_autostart "off" "$item" ;;
  esac
done

echo "DONE ✅ 操作完成 ($ACTION: ${ITEMS[*]})"
