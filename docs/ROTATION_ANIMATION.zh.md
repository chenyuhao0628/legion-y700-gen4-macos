<!-- SPDX-License-Identifier: BSD-2-Clause-Patent -->
# 屏幕方向旋转过渡动画 `rotanim`（TB322FC / macOS 27.3）— 社区预览

> **⚠️ 状态声明：本功能尚未经过大量测试。** 早期版本仅在 Y700 四代（TB322FC / `elden`）的 macOS 27.3 上做过有限的实机方向切换观察（0→90、90→180、180→0、270→0 等若干次），**不保证**在其它系统版本、多显示器、睡眠唤醒或上游内核/驱动更新后仍正常。可能出现动画不生效或短暂硬切；如遇问题请直接按下方“功能关闭方式”停用并反馈。请自行评估风险后使用。
>
> **本次（v26）为响应评审的重构**：改为事件驱动并去掉常驻采集流/死代码（见第 1 节）；已完成交叉编译与静态检查，**尚未在 TB322FC 真机上复测动画效果与空载功耗对比**（待设备可用后补测）。

## 1. 功能说明

`rotanim` 是一个常驻 LaunchAgent：屏幕方向切换（`CGDisplayRotation` 变化，0/90/180/270 任意变化）时，用最高层级的**透明**全屏 `NSWindow` 做一次“全屏模糊遮罩”过渡。当前实现（v26）：

1. **事件驱动，无空闲轮询**：只通过 `CGDisplayRegisterReconfigurationCallback`（`BeginConfiguration` 时开始遮罩、结束时比较方向）和 `NSApplicationDidChangeScreenParametersNotification`（兜底）感知变化；没有 250 Hz 之类的周期定时器，窗口隐藏用 `dispatch_after`（带 generation 编号防止旧事件误隐藏新遮罩）。
2. **按需单帧抓取，无 ScreenCaptureKit 常驻流、无 CoreImage/CIContext**：方向切换开始时调用一次 `SCScreenshotManager`（macOS 14+ 的单帧截图 API）抓当前画面，由 CPU 把画面缩到 1/32（`CGBitmapContext`，`CGContextDrawImage`）作为模糊位图，再让 `CALayer` 拉伸铺满整屏；
3. **淡出**：0.45 s 内遮罩整体轻微放大（1.0 → 1.04）并淡出（ease `[0.30,0,0.20,1]`），随后 `orderOut`，露出新方向界面；
4. **不旋转、不裁切、不变形、不放大旧图**：只有“模糊位图 + 微微放大 + 淡出”，动画窗口透明（`opaque=NO`），没有黑罩；
5. **不触碰 Assistive Control / 键盘进程**：旧版中杀进程、扫描 PID、重新拉起键盘等逻辑已全部删除；
6. **抓帧失败即不动**：没有屏幕录制权限或截图失败时直接交给系统原生切换（无过渡）；`CGDisplayCreateImage` 在 macOS 15 已 obsolete，不再使用；
7. `--record` / `--record-only` 调试录屏仍使用 ScreenCaptureKit（`SCRecordingOutput`，需要 macOS 15+；仅在该调试模式下才创建 60 fps 流与写文件）。`--demo` / `--red --demo` 仍用于调试。

**已知取舍**：`SCScreenshotManager` 是异步单帧，回复晚于重配时可能抓到新方向画面，此时会先模糊淡出新界面再稳定（可接受但非最初“旧画面”效果）；未授权 Screen Recording 时无动画。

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

部署目标为 `arm64-apple-macos15.0`（`SCRecordingOutput` 需要 macOS 15+）；不再链接 CoreImage，仅 CoCoa/QuartzCore/CoreGraphics/ScreenCaptureKit/AVFoundation/CoreMedia。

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
> 更新二进制后请 `codesign -s - -f` 重新自签并 `launchctl kickstart -k gui/$(id -u)/org.elden.rotanim` 或重新登录；二进制变化后屏幕录制（TCC）授权记录可能失效，需重新确认权限（系统设置 → 隐私与安全 → 屏幕录制，勾选 `rotanim` 或给新 cdhash 写入 TCC 记录）。

权限：需要 **屏幕录制** 授权（`SCShareableContent` / `SCScreenshotManager` 需要；系统设置 → 隐私与安全 → 屏幕录制）。未授权时不会抓帧，动画退化为无过渡（系统原生切换）。

## 4. 功能关闭方式（任选其一，立即生效/重启后生效）

- **临时停止（本次开机有效）**：`launchctl bootout gui/$(id -u)/org.elden.rotanim`（或 `launchctl bootout gui/501 /Library/LaunchAgents/org.elden.rotanim.plist`）。不要用 `killall rotanim`：plist 的 `KeepAlive=true` 会让 launchd 立刻把它重新拉起，不算停止。
- **卸载并禁止自启**：
  ```bash
  launchctl bootout gui/$(id -u)/org.elden.rotanim 2>/dev/null || true
  launchctl disable gui/$(id -u)/org.elden.rotanim 2>/dev/null || true
  sudo rm -f /Library/LaunchAgents/org.elden.rotanim.plist
  sudo rm -f /usr/local/libexec/rotanim
  ```
卸载后系统回到原生「方向切换即切界面」行为，无任何过渡动画。

## 5. 已知限制 / 注意

- **尚未经过大量测试**（见顶部声明）；v26 重构后**尚未真机复测**，也未提供 TB322FC 上的开启/关闭空载功耗对比数据（待设备可用后补测；验证时建议 `sudo powermetrics` / 电池电流采样对比 `launchctl bootout` 与 `bootstrap` 两种状态）。
- 仅有 **Aqua 图形会话**登录后才会运行；无屏幕录制权限或截图失败时无动画（回退原生切换）。
- 主屏：以 `CGMainDisplayID()` 为准，多显示器/外接显示场景未验证。
- 快速连续旋转、睡眠/唤醒临界状态刷新方向时，异步抓帧可能来自新方向画面；请勿依赖其作为高精度过渡。
- `--record` 调试录屏依赖 macOS 15+ 的 `SCRecordingOutput`，文件写入完成回调超时 15 s 视为失败并退出码 1；正常常驻模式不创建任何采集流。
