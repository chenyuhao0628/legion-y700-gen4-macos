<!-- SPDX-License-Identifier: BSD-2-Clause-Patent -->
# 屏幕方向旋转过渡动画 `rotanim`（TB322FC / macOS 27.3）— 社区预览

> **⚠️ 状态声明：本功能尚未经过大量测试。** 早期版本仅在 Y700 四代（TB322FC / `elden`）的 macOS 27.3 上做过有限的实机方向切换观察（0→90、90→180、180→0、270→0 等若干次），**不保证**在其它系统版本、多显示器、睡眠唤醒或上游内核/驱动更新后仍正常。可能出现动画不生效或短暂硬切；如遇问题请直接按下方“功能关闭方式”停用并反馈。请自行评估风险后使用。
>
> **v26 重构 + v27 真机修正**：v26 按评审去掉常驻采集流/死代码并改为事件驱动；真机验证发现 TB322FC 的 `sm8750-rotated` 不触发 CG 重配回调与屏幕参数通知（v26 日志中没有任何 rotate 记录），且旋转后才抓到的单帧已是新方向画面，导致几乎看不到动画。v27 因此加入 **20 Hz 轻量 watchdog**（只读 `CGDisplayRotation`，息屏暂停）与**旧画面模糊帧缓存**（启动/每次淡出后/前台应用切换时用 `SCScreenshotManager` 单帧刷新）以确保动画可见。真机转屏观感与电池功耗对比仍待复测。

## 1. 功能说明

`rotanim` 是一个常驻 LaunchAgent：屏幕方向切换（`CGDisplayRotation` 变化，0/90/180/270 任意变化）时，用最高层级的**透明**全屏 `NSWindow` 做一次“全屏模糊遮罩”过渡。当前实现（v26）：

1. **回调 + 20 Hz 轻量 watchdog**：通过 `CGDisplayRegisterReconfigurationCallback` 与 `NSApplicationDidChangeScreenParametersNotification` 感知变化；由于 TB322FC 的 `sm8750-rotated` 两者都不触发（v26 实测日志无任何 rotate 记录），另有 20 Hz `NSTimer` 仅调用一次 `CGDisplayRotation()`（无采集、无进程扫描），息屏/休眠由 `NSWorkspace` 通知暂停；窗口隐藏用 `dispatch_after`（带 generation 编号防止旧事件误隐藏新遮罩）。没有 250 Hz 轮询与 4 Hz 进程扫描。
2. **按需单帧抓取 + 缓存旧画面，无 ScreenCaptureKit 常驻流、无 CoreImage/CIContext**：启动就绪、每次淡出结束、前台应用切换时用 `SCScreenshotManager`（macOS 14+ 单帧截图 API）抓一帧，由 CPU 把画面缩到 1/32（`CGBitmapContext`，`CGContextDrawImage`）缓存为模糊位图；旋转发生时立即用缓存的旧方向画面作遮罩，再让 `CALayer` 拉伸铺满整屏；无缓存时才异步补抓一帧兜底（此时可能已是新方向画面）；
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

- **尚未经过大量测试**（见顶部声明）；v27 已部署到 TB322FC 并确认 watchdog/缓存启动（日志 `callbacks+watchdog(20Hz)`、`cache: seeded`），真机转屏观感与开启/关闭电池功耗对比仍待复测。v27 空闲实测（`top -l 4 -s 2`）：**CPU 约 0.9–1.1%**（20 Hz `CGDisplayRotation` 读取）、top 内存约 6.2 MB（`ps` RSS 约 20 MB）；每次旋转额外抓 1 帧并做一次 0.45 s 图层淡出；没有 30 FPS 采集流。
- 仅有 **Aqua 图形会话**登录后才会运行；无屏幕录制权限或截图失败时无动画（回退原生切换）。
- 主屏：以 `CGMainDisplayID()` 为准，多显示器/外接显示场景未验证。
- 快速连续旋转、睡眠/唤醒临界状态刷新方向时，异步抓帧可能来自新方向画面；请勿依赖其作为高精度过渡。
- `--record` 调试录屏依赖 macOS 15+ 的 `SCRecordingOutput`，文件写入完成回调超时 15 s 视为失败并退出码 1；正常常驻模式不创建任何采集流。
