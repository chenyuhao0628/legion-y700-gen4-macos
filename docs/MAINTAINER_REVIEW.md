<!-- SPDX-License-Identifier: BSD-2-Clause-Patent -->

# PR 审查与合并标准 / PR Review（`TB322FC` / `elden`）

[发版流程](RELEASE_PROCESS.md) · [实机冒烟测试](SMOKE_TEST.md) · [贡献指南](../CONTRIBUTING.md) · [插件开发指南](plugin-development.md)

Every pull request gets one of three verdicts: green (merge), yellow (changes requested), or red (declined). New pull requests target `dev`; `main` only receives promoted `dev` snapshots and stable hotfixes.

## 1. 三色结论

按下面顺序看：先看是否踩到红线，再看实际 diff，最后看 CI 和影响范围。审查结论以实际代码为准，PR 描述只作参考。

| 结论 | 含义 | 情况 |
| --- | --- | --- |
| 🟢 **可以合并** | 维护者直接合并 | 满足第 2 节全部适用条件，影响范围已检查，没有发现会导致回归的问题 |
| 🟡 **请作者修改** | 写下具体要改的地方，改完再审 | 方向可以接受，但有冲突、CI 未通过、缺少实机证据、存在逻辑问题，或需要改成默认关闭、拆分 |
| 🔴 **不接收** | 说明原因后关闭 | 违反仓库红线，例如分发专有二进制、绕过 DRM、写入受保护分区，或与项目方向不符且无法修改 |

草稿 PR 暂不审查合并。拿不准时给出黄色结论，写明是哪一处代码、需要补什么。黄色回复一次列全需要修改的点。

## 2. 合并条件

### 刷机、分区与引导链

涉及 **9008 EDL / Firehose / qdl XML、GPT 与分区规划、`boot_a`/`boot_b`、Stage 0、UEFI/UniXNU、ESP、`vbmeta`、`abl`/`xbl`** 的改动，必须有 **TB322FC 真机测试证据**：

- 写明设备型号 TB322FC、ZUXOS 版本、当前 A/B 槽、Bootloader 是否锁定，以及单系统还是多系统；
- 写明测试的是哪个提交或构建，实际做了哪些写入和重启，结果如何；附脱敏日志或截图；
- 同时保留原来的锁 BL 绿锁启动路径。

CI、QEMU 或其他机型上的测试不能代替真机证据。作者没有设备时，可以请社区测试者代测。刷写检查仍须遵守 [SECURITY.md](../SECURITY.md)：LUN0 `sda1..sda15` 禁写，刷前运行 `verify_release.py` 和 `qdl -n`。

### 所有 PR

- **目标分支是 `dev`**：新 PR 合入 `dev`，不直接合入 `main`。目标为其他分支时，请作者改到 `dev`。
- **CI 通过，且与目标分支无冲突**：最新提交的 [Safety Gate & Compliance CI](../.github/workflows/ci.yml) 全部通过。Fork PR 需要维护者批准运行 CI 时，先看一眼 diff 和其中对工作流的改动，再批准。CI 对目标分支为 `dev` 或 `main` 的 PR 运行；目标是其他分支的 PR，合并前要确认 CI 结果。
- **不破坏数据**：日常更新、卸载和默认行为保留用户数据、现有分区和其他系统。首次安装这类需要分区的操作，必须先备份、明确告知用户并在执行前确认。
- **默认行为**：真实的新功能和 Bug 修复可以直接合并。主观的界面、外观、动画、交互改动，以及有持续性能或功耗开销的功能（轮询、常驻进程、动画等），必须**默认关闭**，或者做成 v1.1 插件（见 [插件开发指南](plugin-development.md)），也可以拆成独立模块。键盘工具栏目前还没有开放给插件，这类改动可做成默认关闭的开关。
- **不分发专有内容**：不接收 Apple 二进制，也不接收联想/高通原厂固件或 Firehose 引导文件，详见 [PREBUILT_AND_INSTALLER_SPEC.md](PREBUILT_AND_INSTALLER_SPEC.md)。
- **不绕过 DRM**：不接收 FairPlay 解密等绕过 DRM 的功能。
- **符合贡献指南**：新增 boot-arg、固件固定值或 Profile 同步到 `config/elden_config.toml`、`scripts/verify_release.py` 和 `tests/`；实机记录脱敏；保留许可证和上游作者署名。

纯文档、翻译类 PR 只需检查内容准确和 CI 通过。修复可复现的 Bug 时，建议附上回归测试。

## 3. 影响范围检查

没有 Git 冲突、CI 通过，仍然可能改变其他功能的行为。合并前花几分钟做下面四步：

1. **查调用方**：找出改动的函数、配置项、boot-arg、sysctl 和共享文件还被谁使用（`rg '<名称>'`）。同一逻辑常同时存在于电脑向导、机内安装器、OTA 和多系统打包脚本中，几处都要看。
2. **查跨状态场景**：改动会不会影响开机、休眠与唤醒、息屏与锁屏、触控与软键盘、外接显示器、双 USB-C 口、充电、多系统切换和 OTA？在 [pitfall_registry.toml](../config/pitfall_registry.toml) 中按相关子系统搜索历史问题。
3. **查其他开放 PR**：有没有其他 PR 改了同一文件、同一功能或同一默认值？能自动合并也可能互相覆盖行为。有关联时约定合并顺序，后合并的那个基于新的 `dev` 再测一次。
4. **想好怎么关、怎么撤**：确认这个 PR 能单独 `git revert`，或能通过开关关闭。范围太大时请作者拆分。

在审查记录里用一两句话写下结论即可，例如：「改了 Wi-Fi 轮询；调用方还有唤醒路径；与 #93 重叠，需先合 #93。」

## 4. 合并

- 一次合并一个 PR，合并前再确认一次最新提交的 CI。
- 几个改动可以尽量单独合并，方便日后按 PR 撤销。
- 合入 `dev` 的改动按 [发版流程](RELEASE_PROCESS.md) 进入测试版，试用通过后再随 `dev` 合入 `main` 成为正式版。
- 合并后确认贡献者已登记到荣誉墙。

## 5. 回复模板

- 🟢 感谢！改动和测试记录都看过了，CI 已通过，准备合并。
- 🟡 感谢提交！合并前还需要处理：<具体问题 1>；<具体问题 2>。
- 🔴 感谢投入！本项目不接收<具体类型>的改动，详见 <对应文档>，因此先关闭这个 PR。
