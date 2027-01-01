# Elden 插件与开放生态开发指南（Protocol v2）

本文档面向希望为 Lenovo Legion Y700 Gen 4 (TB322FC / macOS) 的 `EldenCenter` 生态编写皮肤包、布局/手势包、控制中心小组件或整套替换型插槽插件的开发者。

---

## 1. 总体架构：微内核宿主 + 三层开放生态

`EldenCenter.app` 作为唯一持有 TCC 系统权限的微内核宿主，通过 **Broker v2**（本地 `0600` Unix Domain Socket + 单次启动随机令牌 + `getpeereid` 校验）托管全部功能插槽；官方内置实现与社区扩展遵循同一套公开契约，且宿主始终保留官方默认实现作为秒级兜底。

| 层级 | `kind` | 是否执行代码 | 适用场景 | 审批策略 |
|---|---|---|---|---|
| **Layer 1** | `theme_pack` / `layout_pack` | 否 | 键盘皮肤、键位布局、触控板外观与手势、控制中心主题、悬浮窗样式、锁屏视觉主题 | 校验 Schema 与路径安全后直接生效，零权限弹窗 |
| **Layer 2** | `widget` | 是（进程隔离） | 控制中心磁贴小组件（`1x1` / `2x1` / `2x2` / `full`，支持滑块、圆环、折线、按钮网格） | SHA-256 摘要固定 + 能力确认 |
| **Layer 3** | `slot_provider` | 是（进程隔离） | 整套替换官方软键盘、触控板、控制中心面板、悬浮 HUD / 语音输入引擎 | SHA-256 摘要固定 + 分级能力审批；启动 `>3s` 未握手或 `30s` 内连崩 `3` 次自动熔断回退官方默认 |
| **兼容 v1** | `extension` | 是（进程隔离） | 通用状态栏/卡片/独立面板插件（缺省 `api_version` 自动视为 v1） | 与 v1 审批策略完全一致 |

---

## 2. 清单契约 `manifest.json`（v2）

```json
{
  "api_version": 2,
  "id": "com.example.my-keyboard-theme",
  "name": "我的透明玻璃键盘皮肤",
  "version": "1.0.0",
  "author": "Community",
  "description": "高透无边框键盘样式示例",
  "kind": "theme_pack",
  "slot": "keyboard.theme",
  "payload": "theme.json",
  "assets": ["sounds/click.wav"],
  "preview": "preview.png",
  "entrypoint": null,
  "capabilities": [],
  "min_host_version": "3.1.0"
}
```

### 支持的 `slot` 与 `kind` 对应关系

| `slot` | 允许的 `kind` | 说明 |
|---|---|---|
| `keyboard.theme` | `theme_pack` | 软键盘材质、圆角、边框、配色、字重与按键音效包 |
| `keyboard.layout` | `layout_pack` | 标准布局开关或自定义声明式键位网格（多布局共存） |
| `trackpad.theme` | `theme_pack` | 虚拟触控板透明度、边框与触控波纹外观 |
| `trackpad.gestures` | `layout_pack` | 单/双/三/四指点击与滑动手势映射、速度倍率 |
| `center.theme` | `theme_pack` | 控制中心弹窗材质、圆角、边框与配色 |
| `overlay.theme` | `theme_pack` | 悬浮提示样式（顶部胶囊 / 居中卡片 / 底部极简条） |
| `lockscreen.theme` | `theme_pack` | **仅限零代码声明式视觉主题**，由已签名 `EldenUnlockPlugin` 只读加载（强制 `lstat` 常规文件 + `≤16 KiB` + 越界钳制，拒绝符号链接与任何可执行代码） |
| `center.widget` | `widget` | 控制中心声明式 UI v2 磁贴小组件 |
| `slot.keyboard` | `slot_provider` | 整套替换软键盘引擎（密码框默认自动切回官方键盘） |
| `slot.trackpad` | `slot_provider` | 整套替换触控板 / 悬浮球 / 手柄映射引擎 |
| `slot.control_center` | `slot_provider` | 整套替换控制中心面板（按住 `Option` 点击状态栏图标始终可应急打开官方控制中心） |
| `slot.overlay.rotation` / `slot.overlay.hud` | `slot_provider` | 整套替换旋转提示或系统悬浮 HUD |
| `slot.voice` | `slot_provider` | 整套替换语音输入引擎 |

---

## 3. Broker v2 能力与 JSON-RPC 接口

宿主在启动子进程插件时注入以下环境变量：
- `ELDEN_BROKER_SOCK`：Unix Domain Socket 路径
- `ELDEN_PLUGIN_ID`：插件 ID
- `ELDEN_PLUGIN_TOKEN`：单次启动随机认证令牌
- `ELDEN_PLUGIN_API_VERSION`：`2`
- `ELDEN_PLUGIN_SLOT`：绑定的插槽名

连接后第一行必须发送 `hello` 完成握手（`slot_provider` 超过 `3s` 未握手自动熔断回退）：

```json
{"id":"1","method":"hello","params":{"plugin_id":"...","token":"..."}}
```

### 能力列表（`capabilities`）

| 能力 | 风险 | 对应 RPC / 事件 | 说明 |
|---|---|---|---|
| `telemetry.read` | 低 | `telemetry.get` / `telemetry.update` | 只读获取电量、功耗、温度、刷新率等遥测 |
| `ui.statusbar` | 低 | `ui.statusbar.set` | 状态栏短文本/图标 |
| `ui.card` | 低 | `ui.card.set` / `ui.action` | 声明式 UI v2 卡片（`metric`/`toggle`/`segmented`/`button`/`note`/`slider`/`ring`/`sparkline`/`grid`，支持 `1x1`/`2x1`/`2x2`/`full`） |
| `ui.overlay` | 低 | `ui.overlay.show` | 调用宿主无焦点悬浮提示（自动应用当前 `overlay.theme`） |
| `ui.panel` | 低 | `ui.panel.set` / `ui.panel.open` | 注册专属二级页或独立窗口入口 |
| `hardware.haptic` | 低 | `hardware.haptic.trigger` | 触发双线性马达震动（受频控保护） |
| `display.observe` | 低 | `display.get` / `display.subscribe` / `display.changed` | 只读订阅多屏分辨率、缩放与旋转角度 |
| `focus.observe` | 中 | `focus.get` / `focus.subscribe` / `focus.changed` | 只读订阅输入框状态、`secure_input` 与矩形区域（绝不回传输入内容） |
| `input.insert_text` | 高 | `input.insert_text` | 向非密码框插入纯文本（锁屏与密码框强制拦截） |
| `input.key_event` | 高 | `input.key_event` | 仅对激活的 `slot.keyboard` 开放，60/s 令牌桶流控；锁屏拦截；密码框默认拦截并切回官方键盘 |
| `input.secure_field` | 高（默认关） | 需用户在信任页显式单独勾选 | 仅对激活的 `slot.keyboard` 生效，清单或入口摘要变更自动收回 |
| `input.pointer_event` | 高 | `input.pointer_event` | 仅对激活的 `slot.trackpad` 开放，240/s 令牌桶流控；NaN/Inf 拦截；锁屏拦截 |
| `system.control` | 高 | `system.control.invoke` | 白名单硬件控制：`torch.set`、`refresh.set`、`performance.set`、`keyboard.toggle/show/hide`、`trackpad.toggle`、`rotation.lock`、`brightness.set`、`volume.set`、`volume.mute`、`wifi_low_latency.set`、`sleep_save.set`、`screen.lock`、`system.sleep`、`boot.switch_prompt`（锁屏全拦截） |

---

## 4. 打包 `.eldenpack` 与发布社区源

### 一键校验并打包

使用仓库自带的校验打包脚本（自动检查命名空间、路径穿越、符号链接、大小上限、JSON Schema 并输出 SHA-256 与索引片段）：

```bash
python3 scripts/pack_eldenpack.py plugins/examples/theme-transparent-demo \
  --out ./keyboard-transparent-demo.eldenpack \
  --download-url "https://example.com/releases/keyboard-transparent-demo.eldenpack"
```

用户可通过 **双击 `.eldenpack`**、**拖入 EldenCenter「插件与外观生态」窗口**，或在「插件广场」一键下载安装（所有远端下载均强制 `https://` 与 SHA-256 校验，GitHub 源自动附加多路镜像回退）。

### 官方示例模板

- 零代码透明玻璃键盘皮肤：`plugins/examples/theme-transparent-demo/`
- 可替换软键盘插槽插件（Python 3）：`plugins/examples/keyboard-slot-demo/`
- 极简控制中心卡片（Python 3）：`plugins/examples/python-minimal-card/`
- 原生遥测卡片（Swift）：`plugins/examples/swift-telemetry-card/`
- 官方精选索引源：`registry/plugins-v2.json`

### Protocol v2.1 扩展能力（开放生态第二期）

1. **新增 7 个插槽（累计 21 个）**：
   - `keyboard.lexicon`（`layout_pack`）：零代码词库/码表包（支持 JSON `entries` 或 TSV/空格分隔词表，≤4 MiB / 100,000 条）
   - `keyboard.symbols`（`layout_pack`）：零代码符号与表情分组包
   - `keyboard.shortcuts`（`layout_pack`）：零代码快捷键组合方案（与用户个人快捷键只读叠加，不覆写用户配置）
   - `automation.profile`（`layout_pack`）：零代码场景自动化规则包（`trigger` 支持 `front_app_bundles`、`external_display_connected`、`on_ac_power`、`hour_start`/`hour_end`；`actions` 仅限白名单 `op`；上升沿去重 + 2s 冷却 + 安全模式禁用）
   - `menubar.widget`（`widget`/`extension`）：顶部菜单栏多槽位小组件（最多同时显示 4 个，经 `ui.menubar.set` / `ui.set_menubar` 2 Hz 限频推送）
   - `center.page`（`widget`/`extension`）：`EldenCenter` 左侧栏内联插件页（在 `ui.panel.set` 中指定 `"embed": "sidebar_inline"` 与 `"spec"` 声明式卡片）
   - `slot.keyboard.ime`（`slot_provider`）：可替换输入法候选引擎（需 `ime.compose` 能力；经宿主 `ime.compose` Unix socket 代理，120ms 超时自动回退；**密码框物理隔离**，绝不透传按键串）
2. **新增 Broker RPC**：
   - `hardware.haptic.pulse`（复用 `hardware.haptic` 能力，8/s 令牌桶，预设 `click` / `tick` / `confirm` / `warn`）
   - `ui.menubar.set` / `ui.set_menubar`（需 `ui.statusbar` 能力，2 Hz 限频）
   - `diagnostics.report`（需 `diagnostics.read` 能力，最多 8 条只读健康检查项，显示在「系统与排障」）
   - `ime.compose`（宿主 `elden-kbd-worker` 同 UID 直连代理，强制校验 `!IsSecureEventInputEnabled()`）
3. **新增示例插件**：
   - 小鹤双拼候选词引擎：`plugins/examples/ime-shuangpin-demo/`
   - 侧栏内联页 + 菜单栏小组件 + 诊断上报：`plugins/examples/inline-monitor-demo/`

### 自定义源格式

仅允许 `https://` 地址，返回 JSON 结构如下（详见 `registry/plugins-v2.json`）：

```json
{
  "schema_version": 2,
  "feed_name": "我的社区主题源",
  "updated_at": "2027-01-01",
  "items": [
    {
      "id": "com.example.my-theme",
      "name": "示例主题",
      "version": "1.0.0",
      "kind": "theme_pack",
      "slot": "keyboard.theme",
      "download_url": "https://example.com/my-theme.eldenpack",
      "sha256": "<64-char-hex>",
      "capabilities": []
    }
  ]
}
```
