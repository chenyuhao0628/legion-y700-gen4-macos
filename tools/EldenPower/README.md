# EldenPower — 自定义功耗 / 频率释放工具

独立于 **EldenStatus / elden-refreshd** 的新工具，不修改原控制工具源码，直接接管内核暴露的
`kern.erhai_cpu.*` 与 `machdep.sm8750_gpu_*` sysctl，提供可自由调节的 CPU / GPU 频率与 Boost 策略。

## 功能

- **CPU 频率**
  - Cluster 0（6× 性能核）最大频率：384 MHz – 3.53 GHz
  - Cluster 1（2× 超大核）最大频率：1.02 GHz – 4.32 GHz
  - 模式：动态调度 / 定频锁定 / 固件默认
- **GPU 频率**
  - Adreno 830 上限：160 – 1100 MHz（最高 = 无上限）
  - GPU Boost 开关、DCVS 忙时目标、最低频率（内核支持时自动显示）
- **Boost / 睿频方式**
  - 全核加速 `all_clusters`
  - 交互保底 `interactive_floor_mode`：关闭 / 仅前台 / 全部非后台
  - 升频间隔、降频保持
  - 热控平滑 `thermal_smooth`
  - 预设：省电 / 标准 / 激进 / 自定义
- **接管原控制**
  - 默认停止并禁用 `org.elden.refreshd`，防止其每 2 秒覆盖自定义设置
  - 关闭接管、停用或卸载时恢复 `elden-refreshd`
- **开机后应用**开关
- 实时状态：CPU 两簇当前/上限频率、GPU 上限/近似当前频率、CPU/GPU/机身温度、电池

## 安装

```bash
# 在平板上以 root 运行
sudo bash tools/EldenPower/install_elden_power.sh
open /Applications/EldenPower.app
```

安装脚本会：

1. 如尚未构建，调用 `build_elden_power.sh` 生成 `build/EldenPower.app` 与 `build/elden-powerd`；
2. 安装 daemon 到 `/usr/local/bin/elden-powerd`，LaunchDaemon 到 `/Library/LaunchDaemons/org.elden.powerd.plist`；
3. 安装 App 到 `/Applications/EldenPower.app`；
4. 写入默认配置 `/Users/Shared/elden-power.json`（标准预设）；
5. 启动 `org.elden.powerd`，由 daemon 接管并停止 `org.elden.refreshd`。

## 卸载 / 恢复原控制

```bash
sudo bash tools/EldenPower/uninstall_elden_power.sh
```

卸载会停止 daemon、恢复 sysctl 默认值、启用并重新启动 `org.elden.refreshd`。

## sysctl 对照

| UI 项 | sysctl | 说明 |
| --- | --- | --- |
| CPU 模式 | `kern.erhai_cpu.mode` | 0 固件默认 / 1 定频 / 2 动态调度 |
| Cluster 0 最大 | `kern.erhai_cpu.cap0_khz` | 0 = 固件最大（3.53 GHz） |
| Cluster 1 最大 | `kern.erhai_cpu.cap1_khz` | 0 = 固件最大（4.32 GHz） |
| 定频 | `kern.erhai_cpu.fixed0_khz` / `fixed1_khz` | 仅 mode=1 生效 |
| 最小频率 | `kern.erhai_cpu.min0_khz` / `min1_khz` | 当前内核无此节点时 UI 自动禁用 |
| GPU 最大 | `machdep.sm8750_gpu_max_mhz` | 0 = 无上限（1100 MHz） |
| GPU 最小 / DCVS / Boost | `machdep.sm8750_gpu_min_mhz` / `_busy_target` / `_boost` | 内核支持时才显示 |
| 全核加速 | `kern.erhai_cpu.all_clusters` | 允许后台/工具线程上超大核 |
| 交互保底 | `kern.erhai_cpu.interactive_floor_mode` | 0 关 / 1 仅前台 / 2 全部非后台 |
| 升频间隔 | `kern.erhai_cpu.up_rate_limit_us` | 0–50000 µs |
| 降频间隔 | `kern.erhai_cpu.down_rate_limit_us` | 0–50000 µs，越大越保持高频 |
| 热控平滑 | `kern.erhai_cpu.thermal_smooth` | 1 = 阻尼包络，0 = 传统 step_wise |

## 说明

- 当前实机内核（v0.17 系列）只暴露 CPU 上限/定频、GPU 上限、GPU Boost、`all_clusters` 与四个调度调优节点，
  没有 `min0_khz/min1_khz/gpu_min_mhz/gpu_busy_target`。daemon 会在启动时探测，缺失的节点自动跳过，
  App 对应滑杆显示为「内核未提供」；换到支持这些节点的新内核（如 v1.0.0-elden 补丁系列）时无需改代码即可生效。
- 内核 85°C 热保护、SCMI DVFS 与硬件保护始终保留，本工具只调整策略与上限，不关闭热控。
- 配置由 App 直接写入 `/Users/Shared/elden-power.json`（权限 666），daemon 每 0.2 秒检查变更并在 1 秒内重施，
  防止被其他工具改回。

## 构建与测试

```bash
bash tools/EldenPower/build_elden_power.sh
bash tools/EldenPower/test_power_core.sh
```

## 文件

- `PowerCore.swift` — 共享配置/状态模型、OPP 表、预设与归一化。
- `elden-powerd.swift` — root LaunchDaemon，负责校验、写 sysctl、接管与遥测。
- `EldenPowerApp.swift` — SwiftUI 控制面板。
- `IconGen.swift` — 应用图标生成。
- `org.elden.powerd.plist` — LaunchDaemon 配置。
- `build_elden_power.sh` / `install_elden_power.sh` / `uninstall_elden_power.sh`。
- `test_power_core.sh` — 纯逻辑单元测试。
