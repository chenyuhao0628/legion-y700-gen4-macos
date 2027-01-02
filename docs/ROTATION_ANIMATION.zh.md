<!-- SPDX-License-Identifier: BSD-2-Clause-Patent -->
# 屏幕方向旋转模糊过渡插件 `rotation-blur-transition`（TB322FC / macOS 27.3）

> 已在 Y700 四代（TB322FC / `elden`）的 macOS 27.3 + EldenCenter 3.0.0 上完成多方向切换与快速连续旋转实机验证（见第 5 节）。
>
> **插件化**：本功能是 **EldenCenter 进程插件**（Protocol v2 `extension` 风格，参照 `plugins/examples/rotation-hud`）。不提供 `/Library/LaunchAgents` 或 `/usr/local/libexec` 的安装方式；默认不启用，用户需自行构建/安装并在插件管理中批准开启。

## 1. 功能说明

`rotation-blur-transition` 是常驻在 EldenCenter 插件宿主下的进程插件：屏幕方向切换（`CGDisplayRotation` 变化，0/90/180/270 任意变化）时，用一个最高层级的**透明**全屏 `NSWindow` 做一次“全屏模糊遮罩”过渡：

1. **回调 + 60 Hz 轻量 watchdog**：`CGDisplayRegisterReconfigurationCallback` 与 `NSApplicationDidChangeScreenParametersNotification` 作为事件源；由于 TB322FC 的 `sm8750-rotated` 两者都不触发（实机日志无任何 rotate 记录），另有 60 Hz `NSTimer` 只读取一次 `CGDisplayRotation()`（无采集、无进程扫描）。息屏/休眠由 `NSWorkspace` 通知暂停，禁用插件或关闭卡片开关时也会停止 watchdog。
2. **按需单帧抓取 + 缓存旧画面**：启动就绪、每次淡出结束、前台应用切换时用 `SCScreenshotManager` 抓一帧。抓帧尺寸始终取主屏当前的 `CGDisplayBounds`（屏幕旋转后旧 `SCDisplay` 对象的 `width/height` 不会更新，沿用旧尺寸会把新方向截成错误比例，下一次切换的遮罩就变形）。截图由 CPU 缩到 1/8 后做 3 遍可分离盒式模糊（边缘 clamp，等效高斯 σ≈100 px @ 952×1520），缓存为强模糊位图；旋转发生时立即用缓存的旧方向画面作遮罩，无缓存时才异步补抓一帧兜底。**没有** 30 FPS 常驻流、没有 CoreImage/CIContext。
3. **淡出**：0.45 s 内遮罩整体轻微放大（1.0 → 1.04）并淡出（ease `[0.30,0,0.20,1]`），随后 `orderOut`，露出新方向界面。
4. **等比铺满、不拉伸**旧图：模糊位图以 `kCAGravityResizeAspectFill` 铺满遮罩层，保持长宽比（旧帧与新方向比例不同时居中裁剪）。遮罩窗口是固定的超大 `CoverWindow`（1920×2600，原点 (-200,-800)，重写 `constrainFrameRect:toScreen:` 不做屏幕内约束），横屏 1520×952 与竖屏 952×1520 两种主屏都完整落在窗口内部。方向切换时**不再** `setFrame` 或改图层 bounds——主屏旋转时 CG 坐标高度会变（1520×952 ↔ 952×1520）而窗口的 CG 位置不变；固定为屏幕大小或方形窗口会让遮罩在屏幕一边只盖住约 75%，留下明显的“切割线”。动画窗口透明（`opaque=NO`），没有黑罩。
5. **不触碰 Assistive Control / 键盘进程**；旧版中杀进程、扫描 PID、重新拉起键盘等逻辑已删除。
6. **抓帧失败即不动**：没有屏幕录制权限或截图失败时直接交给系统原生切换（无过渡）；`CGDisplayCreateImage` 在 macOS 15 已 obsolete，不再使用。

### 插件集成与评审修复

- **Broker 握手与卡片**：由 EldenCenter 启动时通过 `ELDEN_BROKER_SOCK` / `ELDEN_PLUGIN_ID` / `ELDEN_PLUGIN_TOKEN` 连接 Broker 并发送 `hello`；注册「插件页」卡片 `ui.card.set`（声明 `ui.card` 能力）：显示状态、**启用/停用切换**（`transition_enabled`）与**预览**按钮（`preview_transition`）。宿主断开 Broker 时插件自动退出。不设置 broker 环境变量时可直接独立运行用于调试。
- **主显示器变化**：检测到 `CGMainDisplayID()` 变化时，重新解析并绑定 `SCDisplay`、递增 `captureEpoch` 并使所有在途截图失效、清空旧显示器缓存并重新准备抓帧；遮罩窗口是固定尺寸的超大窗口，无需重建。
- **非旋转的显示配置变化**：完成回调（非 begin 的 `CGDisplayRegisterReconfigurationCallback`）或屏幕参数通知到达时若方向未变，立即清除已显示的 precover 遮罩并取消其待处理超时，不再等 0.6 s 超时，同时刷新该分辨率下的缓存帧。
- **截图时序**：每次 `SCScreenshotManager` 请求分配递增的序号（`captureSeq`）；只有“仍是最新请求且主显示器未变”的回调才能发布画面到缓存或遮罩，旧请求晚到会被丢弃并释放，避免旧方向帧覆盖新帧。
- **默认不启用**：插件文件位于 `plugins/examples/rotation-blur-transition/`，不在默认安装/启用列表；只有用户自行构建/复制到插件目录并在插件管理中批准/开启后才会运行。

## 2. 构建

macOS（需 Command Line Tools / clang）：

```bash
bash plugins/examples/rotation-blur-transition/build.sh
# 产物：plugins/examples/rotation-blur-transition/rotation-blur-transition
```

WSL / Linux 交叉编译（clang + lld + macOS SDK）：

```bash
SDK=/path/to/MacOSX.sdk bash plugins/examples/rotation-blur-transition/build.sh
```

部署目标为 `arm64-apple-macos15.0`（`SCRecordingOutput` 调试录屏与 ScreenCaptureKit 截图 API 需要 macOS 15+）；链接 Cocoa/QuartzCore/CoreGraphics/Foundation/ScreenCaptureKit/AVFoundation/CoreMedia，不链接 CoreImage。macOS 上脚本会自动 `codesign --force --sign -`；交叉编译产物需复制到 macOS 后执行 `codesign -s - -f` 自签。

## 3. 安装与启用（手动，默认不启用）

```bash
# 构建并复制 manifest.json + 可执行文件到用户插件目录
bash plugins/examples/rotation-blur-transition/build.sh --install
# 即复制到：
#   ~/Library/Application Support/Elden/Plugins/rotation-blur-transition/
#     manifest.json
#     rotation-blur-transition
```

1. 打开 EldenCenter / EldenToolbox 的「插件管理 / 插件与外观生态」页面，找到「旋转模糊过渡」。
2. 阅读能力声明（`ui.card`）并**批准/启用**该插件。启用后它出现在扩展插件页的卡片中，可在此关闭/开启过渡、预览动画。
3. 权限：需要 **屏幕录制** 授权（`SCShareableContent` / `SCScreenshotManager`）。未授权时不会抓帧、动画退化为系统原生切换；请按系统提示或到 系统设置 → 隐私与安全 → 屏幕录制 授权，然后重启 EldenCenter（或重新启用插件）。插件更新/重新构建后签名（cdhash）变化，可能需要在系统设置中重新确认。

安装后插件的启用状态由 EldenCenter 插件管理保存；升级插件文件后若需重新批准，请按插件管理提示操作。

## 4. 功能关闭 / 卸载

- **临时停用过渡（保留插件）**：在插件卡片中关闭「启用旋转模糊过渡」开关；或在该插件管理页停用插件。停用后动画窗口立即隐藏、watchdog 停止，系统回到原生切换。
- **卸载插件**：在插件管理页移除/禁用后，删除插件目录即可：
  ```bash
  rm -rf "$HOME/Library/Application Support/Elden/Plugins/rotation-blur-transition"
  ```
  然后重启 EldenCenter（或刷新插件管理）使其从列表消失。
- 旧独立版本使用的 `launchctl bootout` / `/Library/LaunchAgents/org.elden.rotanim.plist` / `/usr/local/libexec/rotanim` 已不再需要，也不应由本插件创建。

## 5. 已知限制 / 实测数据

- **2027-01-02 v1.2.0 改进与复测**（TB322FC / macOS 27.3 / EldenCenter 3.0.0）：
  - 旧版把画面缩到 1/32 再直接拉伸（29×47 / 47×29 的块状）→ 改为 1/8 下采样 + 3 遍盒式模糊（`boxBlur3`，等效 σ≈100 px），过渡帧呈平滑的大色块。
  - 旧版 `SCDisplay.width/height` 在旋转后不更新，截出的新方向缓存尺寸与实际方向相反（例如 0° 竖屏截成 1520×952 横图）；改为每次抓帧都取主屏当前 `CGDisplayBounds`。修正后旋转完成后的缓存尺寸与新方向一致（270→0 后 `cache: seeded 952x1520`，0→270 后 `cache: seeded 1520x952`）。
  - 实机 0→270 的 20 ms 抽帧复测（1920×1920 窗口版，即把窗口从屏幕尺寸放大并重写 `constrainFrameRect:toScreen:` 之后）：过渡首帧起整屏为平滑模糊、无边缘露边（此前在 1520×952 左右边缘可见清晰带）。竖屏方向（270→0）当时仍发现窗口只盖住上方约 75%（下方 25% 露出清晰画面与 Dock）；已把窗口加长到 1920×2600（NS y 从 -800 到 1800），使主屏在两种方向下的 CG 高度（952 / 1520）都完整落在窗口内。
  - 方向轮询从 20 Hz 提高到 60 Hz（旋转后遮罩出现延迟从最多约 50 ms 降到 ≤16 ms）。
- **2027-01-01 插件版实机测试**（TB322FC / macOS 27.3 / EldenCenter 3.0.0）：
  - 以用户插件安装到 `~/Library/Application Support/Elden/Plugins/rotation-blur-transition/`，批准后插件状态 `running`；宿主已有屏幕录制权限（responsible = `org.elden.EldenCenter`），`SCShareableContent`/`SCScreenshotManager` 正常返回 1520×952 单帧。
  - 用 `sm8750-rotated --set` 依次实机切换 270→90、90→0、0→90、90→180、180→270（以及 0.15 s 内 90→270 快速连续切换）：插件日志每次都有 `rotate A -> B`、`anim A -> B dur=0.45 tiny=47x29`、`hidden (fade complete, animating=1)`，随后 `cache: seeded 1520x952` 刷新新方向缓存；快速连续切换两次都被检测到，没有卡在旧遮罩。
  - 旋转结束、空闲后 `top -l 3 -s 2 -pid` 末次采样：CPU 约 1.2%，top MEM 约 7.8 MB（`ps` RSS 约 72 MB）。
  - 本机单屏、未接外接显示器：主显示器切换与非旋转显示配置变化两条路径未能实机复测，按第 1 节的代码逻辑处理，需在有多屏/分辨率切换环境时再验证。
- 需要 EldenCenter 宿主运行在登录用户的 Aqua 图形会话中；无屏幕录制权限或截图失败时无动画（回退原生切换）。
- 多显示器：主屏切换时已按上文重绑 `SCDisplay` 并清理旧帧；但其它屏幕上的旋转/排列变化未在实机充分验证。
- 快速连续旋转、睡眠/唤醒临界状态刷新方向时，异步单帧抓取可能已是新方向画面；请勿依赖其作为高精度过渡。
- 电池功耗对照（动画开启/关闭）与息屏唤醒恢复尚未实机测量。
- 调试（不通过宿主，直接运行二进制）仍支持 `--demo` / `--red --demo` / `--record` / `--record-only`；调试录屏依赖 macOS 15+ 的 `SCRecordingOutput`，正常插件模式不创建任何采集流。
