# 开发者与 AI Agent 协作指南（`TB322FC` / `elden`）

[English](DEVELOPERS.md) · [中文 README](../README.md) · [安全红线](../SECURITY.md) · [排错指南](TROUBLESHOOTING.md)

本仓库采用 **可执行配置 + 刷前门禁 + 自动化单测** 管理全部硬件约束，避免散文文档过时漂移。二次开发或让 AI Agent 协助时，请直接读取下方单一真源文件。

有关 v1 默认关闭的 NPU 开关、配套出包、实机回归和隔离实验的适用范围，见 [Metal 与 Hexagon 实验](../tools/EldenMetalNPU/README.md)。

## 面向零经验用户的产品与发布铁律

- **零工具、少敲命令优先**：面向无开发经验、未装命令行工具的普通用户；安装、备份、恢复、升级与排障优先收口为图形向导 / 3K 触控界面 / `EldenToolbox` 一键操作，尽量减少手写代码与手动敲命令（CLI 仅作底层兜底）。
- **不可变版本发布**：凡更新在线自更新或镜像站分发的构建包（`EldenToolbox`、工具包、`elden-installer-gki-v4.img`、`PREBUILT-*`），必须升版本号发新 Tag，禁止原地覆盖旧 Tag 同名文件，防止镜像缓存错配与 `ota_revision` 互锁失败。

## 单一真源索引

| 文件 | 用途 |
| --- | --- |
| [`boards/elden/board.toml`](../boards/elden/board.toml) + [`gop.toml`](../boards/elden/gop.toml) | TB322FC 硬件定义：CSOT `1904×3040` HiDPI 屏（`gop.toml`/`pins/`）、双 USB-C 温控（`0x747`/`0x147`）、传感器（`a-x+y-z`）、RTC（`0xb0`）、SIP（`0x86f`）、WCD9395 双麦、前后双摄 |
| [`config/elden_config.toml`](../config/elden_config.toml) | 分区 LBA（`sda1..sda15` 禁写、`sda17..sda19` macOS）、AVB 绿锁、固件 SHA-256、禁用黑名单与 Profile |
| [`config/pitfall_registry.toml`](../config/pitfall_registry.toml) | 全部 173 条实机踩坑记录的可校验索引及对应防护规则。 |
| [`config/experiments.jsonl`](../config/experiments.jsonl) | 实机试验台账（`#1..#N`、Profile、8 位 SHA-256、状态与结果） |
| [`config/roadmap.toml`](../config/roadmap.toml) | 路线图规范（`T1_near` / `T2_mid` / `T3_long`）：轨道、门禁与验收标准 |
| [`patches/v1.0.0-elden/`](../patches/v1.0.0-elden/series) · [`v0.17.0-elden/`](../patches/v0.17.0-elden/series) | 现行 `v1.0.0`（`4c19514f`，见 [split_elden_patch.py](../scripts/split_elden_patch.py)）与旧版 `v0.17.0`（`8ba1bacd`，8 份补丁、218 个文件） |
| [`docs/PERFORMANCE_OPTIMIZATION_SPEC.md`](PERFORMANCE_OPTIMIZATION_SPEC.md) · [`USB_HOST_DEBUG_SPEC.md`](USB_HOST_DEBUG_SPEC.md) · [`PREBUILT_AND_INSTALLER_SPEC.md`](PREBUILT_AND_INSTALLER_SPEC.md) | 性能/功耗台账、USB-C 调试手册与零 Linux 预构建/机内安装器 Spec（方案 A & B） |
| [`SECURITY.md`](../SECURITY.md) | 硬件安全红线、禁用驱动清单与无损还原原厂安卓流程 |

## 标准构建、门禁与刷写流程

1. **增量编译单个内核驱动（Linux 构建机）**：
   ```bash
   scripts/builder/elden-compile-driver.sh <Driver> <RelativeCpp> <DescriptorJson>
   ```
   按需核对 `tools/build-support/drivers.py` 与 `drivers/soc/power/compile.py` 中的板级宏（`ERHAI_BOARD=elden`、`ELDEN_POWER_READONLY=1`、`ELDEN_BT_WCN7861=1`、`NATIVE_GOP_IOMFB_ABI=2`）。
2. **重链内核并打包 `BOOT.BIN`**（仅当 `project.img` 负载或显示方向变化时加 `--rebuild-project`，严禁改动 `disk.img`）：
   ```bash
   scripts/builder/elden-pack-boot.sh --profile gpu_touch_wifi_usb_v017_dpuflip [--rebuild-project]
   ```
3. **拉回镜像、跑预刷门禁并生成 `esp.fat`（宿主机）**：
   ```bash
   scripts/stage_esp.sh --profile gpu_touch_wifi_usb_v017_dpuflip
   ```
4. **更新启动分区 — 推荐机内 OTA，或 6 秒 9008 线刷**：
   ```bash
   scripts/ota_push.sh --profile gpu_touch_wifi_usb_v017_dpuflip --reboot
   # 首次安装或救砖使用 9008（彻底关机 -> 仅按住音量+键插长边 USB-C 3~5 秒）：
   scripts/flash_esp.sh --profile gpu_touch_wifi_usb_v017_dpuflip
   ```
5. **在 macOS 上编译配套工具**：
   ```bash
   bash tools/EldenOta/build_elden_ota.sh && bash tools/EldenHaptics/build_elden_haptic.sh && bash tools/EldenStatus/build_elden_status.sh
   ```
   `EldenStatus` 监测固件 80% 限充（`0x30 prop=24..26`）并支持一键解除（`elden-clear-fw-charge-ctrl=1`）。原地升级守护进程时直接覆盖并用 `launchctl kickstart -k` 重启，不删除现有 plist。
6. **核心板级 boot-args、运行时 sysctl 与相机 CLI（`KNOWN_GOOD b80c3c3f`，实机自检）**：
   - 存储 / 触控 / CPU / 对焦：`native-ufs-wb=1 native-ufs-deliver=1`、`elden-touch-dma=1 elden-touch-dma-hz=16000000`、`ml-timeout-debug-ack=0`、`elden-cam-af=1`。
   - 调优 sysctl：`machdep.native_ufs_deliver={0,1,2}`、`kern.erhai_cpu.*`、`machdep.sm8750_wifi_*`、`kern.elden_dp_audio={0,1}`。
   - 相机 CLI：`erhai-camera --rear|--front OUT.png [--frames N] [--focus 0..1023|--af]`，只读导出 `erhai-camera --dump-eeprom rear|front [OUT.bin]`；CMIO 开关：`EepromCalibration` / `ChromatixPipeline`。
7. **提交前必跑全部门禁与宿主机单测**（文档/踩坑门禁、Python 安全单测及上游 C++ ASan+UBSan 测试）：
   ```bash
   python3 scripts/check_docs_and_pitfalls.py && python3 -m unittest discover -s tests && bash scripts/run_upstream_host_tests.sh
   ```

## 新增硬件适配或防坑规则

1. 先在 `scripts/verify_release.py`、`scripts/tablet_selfcheck.py` 或 `tests/test_verify_release.py` 中写可执行守卫；
2. 在 `config/pitfall_registry.toml` 注册对应条目与 `guards` 引用；
3. 实机验证后向 `config/experiments.jsonl` 追加一行 JSON 记录；
4. 严禁向 `boards/elden/`、`config/`、`patches/` 或文档中泄露个人路径、设备序列号、Wi-Fi 名称或局域网 IP。

双击亮屏：`elden-double-tap=1` 默认关（`v1.0.0`/`v1.1.0`），睡眠/合盖停触控。
