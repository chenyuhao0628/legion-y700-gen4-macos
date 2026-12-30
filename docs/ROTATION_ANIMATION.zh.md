<!-- SPDX-License-Identifier: BSD-2-Clause-Patent -->
# 屏幕方向旋转过渡动画 `rotanim`（TB322FC / macOS 27.3）— 社区预览

> **⚠️ 状态声明：本功能尚未经过大量测试。** 仅在 Y700 四代（TB322FC / `elden`）的 macOS 27.3 上做过有限的实机验证（0→90、90→180、180→0、270→0 等若干次方向切换），**不保证**在其它系统版本、多显示器、睡眠唤醒或上游内核/驱动更新后仍正常。可能出现动画不生效、崩溃、黑屏或短暂硬切；如遇问题请直接按下方“功能关闭方式”停用并反馈。请自行评估风险后使用。

## 1. 功能说明

`rotanim` 是一个常驻 LaunchAgent：方向切换（`CGDisplayRotation` 变化，无论 0/90/180/270 任意两两组合）时，立刻用一个最高层级的**透明**全屏 `NSWindow` 做一次“全屏高强度模糊遮罩”过渡：

1. 方向变化瞬间盖屏：把上一帧屏幕画面缩小到 1/32 再放大铺满（纯 CPU、无 CoreImage/GPU），整屏是一层明亮的**强模糊**；
2. 0.45s 内：模糊层整体轻微放大（1.0 → 1.04）并淡出（ease `[0.30,0,0.20,1]`）；
3. 淡出结束 → 窗口 `orderOut`，露出**真实的新方向界面**。

特点：
- **不旋转、不裁切、不变形、不放大旧图**；全程只有“强模糊 + 微微放大 + 淡出”。
- 动画窗口透明（`opaque=NO`），不会出现“黑底/黑罩”；无黑色半透明层。
- 任意方向变化使用同一套逻辑（旋转角度差归一化后只用于日志/兼容旧代码，实际不做图片旋转）。
- 旧画面来自 ScreenCaptureKit 的实时帧缓存（`FrameCache`，断流会自愈重启）；动画期间可临时停掉 Assistive Control 键盘（旧逻辑，`restoreAssistiveKeyboard` 现为 no-op，不再自动拉起它）。
- 附带调试用 `--record N path.mov` / `--record-only N path.mov`（ScreenCaptureKit 录屏）、`--demo N`、`--red --demo N`。

文件：
- `tools/EldenRotate/rotanim.m`：源码（Objective-C，ARC）。
- `tools/EldenRotate/build_rotanim.sh`：构建脚本（macOS clang，或 WSL/Linux 交叉编译，见下）。

## 2. 构建

macOS（需 Command Line Tools）：

```bash
bash tools/EldenRotate/build_rotanim.sh
# 产物（仓库相对路径）：tools/EldenRotate/rotanim
```

WSL / Linux 交叉编译（clang + lld + macOS SDK）：

```bash
SDK=/path/to/MacOSX.sdk bash tools/EldenRotate/build_rotanim.sh
```

## 3. 安装与启用（手动，可选）

```bash
sudo mkdir -p /usr/local/libexec
sudo cp tools/EldenRotate/rotanim /usr/local/libexec/rotanim
sudo chmod 755 /usr/local/libexec/rotanim
sudo codesign -s - -f /usr/local/libexec/rotanim

sudo tee /Library/LaunchAgents/org.elden.rotanim.plist >/dev/null <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>org.elden.rotanim</string>
  <key>ProgramArguments</key><array><string>/usr/local/libexec/rotanim</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardErrorPath</key><string>/var/log/elden-rotanim.log</string>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
</dict></plist>
PLIST

# launchd 需要能打开 StandardErrorPath；/var/log 默认普通用户不可写，先创建日志并交给当前 GUI 用户
sudo touch /var/log/elden-rotanim.log
sudo chown "$(id -u):$(id -g)" /var/log/elden-rotanim.log
sudo chmod 644 /var/log/elden-rotanim.log

launchctl enable gui/$(id -u)/org.elden.rotanim
launchctl bootstrap gui/$(id -u) /Library/LaunchAgents/org.elden.rotanim.plist
launchctl print gui/$(id -u)/org.elden.rotanim | grep -E 'state =|last exit code'
# 应能看到进程状态；若出现 `last exit code = 78` 说明 launchd 打不开日志文件或 plist 有误，检查属主/权限
```
> 注意：若之前执行过卸载（`launchctl disable`），重新安装时必须先 `launchctl enable gui/$(id -u)/org.elden.rotanim` 再 `bootstrap`，否则会因持久化的 disabled 状态而加载失败。
> 日志路径 `/var/log/elden-rotanim.log` 必须在 `bootstrap` 前由安装者创建并 chown 给启动该 LaunchAgent 的 GUI 用户；否则 launchd 会以 `exit 78` 反复失败且没有日志。

权限：需要 **屏幕录制（ScreenCaptureKit）** 授权（系统设置 → 隐私与安全 → 屏幕录制，勾选 `rotanim`；或给自签二进制对应的 TCC 记录）。未授权时帧缓存为空、动画会退化为无过渡或无效。

## 4. 功能关闭方式（任选其一，立即生效/重启后生效）

- **临时停止（本次开机有效）**：`launchctl bootout gui/$(id -u)/org.elden.rotanim`（或 `launchctl bootout gui/501 /Library/LaunchAgents/org.elden.rotanim.plist`）。不要用 `killall rotanim`：plist 的 `KeepAlive=true` 会让 launchd 立刻把它重新拉起，不算停止。
- **卸载并禁止自启**：
  ```bash
  launchctl bootout gui/$(id -u)/org.elden.rotanim 2>/dev/null || true
  launchctl disable gui/$(id -u)/org.elden.rotanim 2>/dev/null || true
  sudo rm -f /Library/LaunchAgents/org.elden.rotanim.plist
  sudo rm -f /usr/local/libexec/rotanim
  ```
- 卸载后系统回到原生「方向切换即切界面」行为，无任何过渡动画。

## 5. 已知限制 / 注意

- **尚未经过大量测试**（见顶部声明）。
- 依赖 ScreenCaptureKit 屏幕录制授权；无权限时无动画。
- 有极少数日志 `FrameCache didStopWithError` 后自动重启的路径；若持续失败，屏幕可能回退到无过渡。
- 若在多显示器或外接显示场景使用，请自行测试；本工具以 `CGMainDisplayID()` 的主屏为准。
- 请勿在睡眠/唤醒临界状态频繁切换方向。
