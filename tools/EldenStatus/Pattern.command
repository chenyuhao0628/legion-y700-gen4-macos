#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
set -eu
ctl=/usr/local/bin/elden-unlock-ctl
if [[ ! -t 0 || ! -x "$ctl" || "$(id -u)" != "$(stat -f %u /dev/console)" ]]; then
  echo '请在平板已登录账户的终端中运行。'
  exit 1
fi
echo '图案解锁   ·   EldenUnlock'
echo '仅用于登录窗口。sudo、管理员授权和其他密码框继续使用密码。'
echo '请先在系统设置中设置非空登录密码，确认登录时可以使用键盘。'
echo '本机会用图案加密保存登录密码。图案的保护强度低于强密码。'
echo '如需继续，请按回车。按 Control-C 可取消。'
read -r _
/usr/bin/sudo "$ctl" setup-pattern "$(id -un)" --interactive
echo '图案已保存并核对。下一步会更改登录窗口，关闭自动登录，并清除登录窗口的辅助功能配置。'
echo '请确认已准备好备用键盘，且记得账户密码。恢复原登录界面的命令为'
echo 'sudo /usr/local/bin/elden-unlock-ctl disable-authdb'
echo '仅当要启用图案登录时输入 YES 并回车，直接回车则只保存图案。'
read -r answer
if [[ "$answer" == YES ]]; then
  /usr/bin/sudo "$ctl" enable-authdb
  echo '已启用。请通过状态中心的「立即锁屏」测试，保留账户密码。'
else
  echo '未更改登录方式。'
fi
