# Contributing / 贡献指南 (`legion-y700-gen4-macos`)

Thank you for helping bring up native macOS 27.3 on the Lenovo Legion Y700 Gen 4 (`TB322FC` / `elden`)!  
感谢参与联想拯救者 Y700 四代（`TB322FC` / `elden`）原生 macOS 27.3 的适配与改进！

---

## Current Baseline & Open Tracks / 当前基线与开放方向

Full machine-readable track specs, safety gates, and acceptance criteria live in [`config/roadmap.toml`](config/roadmap.toml).  
完整的路线图、安全门禁与验收标准见 [`config/roadmap.toml`](config/roadmap.toml)。

- **Verified `KNOWN_GOOD` baseline (`b80c3c3f`, upstream `v1.0.0` `4c19514f` + `v1.0.0-elden` 222-file active series; legacy `v0.17.0` `8ba1bacd` `218`-file patch series)**:
  - Native macOS System Settings 60/90/120/144/165 Hz switching (`get_block(0x41)` `s2idle` retention), Smart VRR, USB-C DisplayPort Alt-Mode native 2K 60Hz dual-display (`elden-dp-mode=6`, 100% hardware UBWC 5.0 zero-copy, physical hotplug, `Sm8750Policy` docked sleep guard) + in-kernel external DP audio (`sm8750-audio-dp`, Gate A PASS)
  - 3K 60–165 Hz DPU UBWC 5.0 zero-copy flip + direct location-9 Night Shift + 2-LM `singlePair` HW cursor, Adreno 830 TurnipMetal (`device_type="sgx"`, `1.88 TFLOPS`) + 6 MiB LLCC/IFPC, Wi-Fi 6 PCIe0 MSI + 1-copy direct-to-DMA TX (`259.6 Mbps`) + DTIM stick PS fix, Bluetooth 6 (BLE subrating disabled), Iris VPU 3.5 (Open-GOP seek fix), KeyStore/SecureToken fixes, +11 on-demand Apple KC kexts (incl. USB Ethernet/DriverKit/BPF/Billboard), `ml-timeout-debug-ack=0`, UFS 4.1 runtime WriteBooster (`native-ufs-wb=1`) + pri-93 delivery pool (`native-ufs-deliver=1`, `140K IOPS`) + Hibern8 resume guard
  - Hardware QUPv3 GENI SE4 SE-DMA 16 MHz touch (`elden-touch-dma=1 elden-touch-dma-hz=16000000`, `101 µs` read / `131 ms` cold-wake reload, `AP501U` active stylus + 200 ms palm rejection)
  - Front `GC08A8` + Rear `S5KJNS` dual 30 fps CMIO cameras with Rear GT9764 VCM autofocus (`elden-cam-af=1`, NEON CDAF), runtime per-unit EEPROM LSC/AWB/AF calibration, and 5-CCT NEON Chromatix color pipeline
  - Dual `AW88461` speakers + `WCD9395` dual mics, dual `AW86937` haptics, 2-ch rear torch, ~50 W dual-port PD/PPS charging, firmware 80% charge-limit observer + explicit clear (`0x31 prop=24=0`), zero-spam UCSI/thermal debounce & low-wakeup `EldenStatus`, atomic `elden-ota`, and `s2idle state=3` deep sleep.
- **Open for contribution / 欢迎参与的方向**:
  - **Built-in microSD / TF card validation (`SDCC2`)**：两个 dpuflip 配置默认读写。请用已备份的测试卡补充不同卡型、重新挂载后的数据校验、热插拔和睡眠唤醒测试。
  - **TB322FC 12GB+256GB / 不同 ZUXOS 版本分区模板**：详见 [Issue #1](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/1)，无需解锁 BL，仅需提交只读分区体检报告。
  - **External Display Mirror Scaling (`VIG2` + QSEED)**：目前外接 DP 扩展模式完美，若需“镜像并优化内建显示器”的硬件缩放可探索切换外接通道至 `VIG2`。
  - **Wi-Fi TSO/LRO / 802.11be (EHT)** 与 **多系统启动切换器**。

---

## Spec Task Board & Anti-Duplicate Claiming / Spec 任务看板与防撞车认领

To avoid duplicated work across contributors, all open engineering and hardware-verification tasks are tracked on the **Spec Task Board** (driven by [`config/roadmap.toml`](config/roadmap.toml) + `docs/*_SPEC.md` + GitHub Issues):

- 📋 **[Elden Spec Task Board / 可视化任务看板](https://github.com/users/chenyuhao0628/projects/1)** — check before starting so you don't overlap with someone else.
- 🟢 **[Open to Claim / 可直接认领池 (`status: ready`)](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues?q=is%3Aissue+is%3Aopen+label%3Aspec-task+label%3A%22status%3A+ready%22)**
- 🧪 **[Needs Hardware Test / 待实机验证 (`status: needs-hw-test`)](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues?q=is%3Aissue+is%3Aopen+label%3Aspec-task+label%3A%22status%3A+needs-hw-test%22)** — great if you have a TB322FC, TF card, or DP monitor and want to help test without writing kernel code.
- ➕ **[Post a New Task or Self-Claim / 主动发布任务或登记自认领](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/new?template=spec_task.yml)** — external contributors can proactively add new tasks to the board! Pick **"Self-claim"** if you plan to start immediately (locks the task to prevent duplicates), or **"Open to claim"** / **"Needs spec review"** to put an idea into the shared pool.
- 🏆 **[Contributors Hall of Fame / 贡献者荣誉墙](CONTRIBUTORS.md)** — recognizes **both code PRs and non-code contributions** (real-hardware testing, SKU/cross-gen dossiers, docs). Managed via [`config/contributors.toml`](config/contributors.toml) and `/credit`.

### Slash Commands on Any `spec-task` Issue / 评论区快捷指令

External contributors do **not** need repo write permissions — GitHub Actions handles assignment and status labels automatically:

| Command / 指令 | Effect / 作用 |
| --- | --- |
| `/claim` (or `/take`) | Lock & assign the task to yourself (`status: claimed`); rejects if someone else already claimed it. / 认领并防撞车锁定，已被他人认领时会自动提醒避免重复工作。 |
| `/unclaim` (or `/release`) | Release your claimed task back to `status: ready`. / 释放任务回到可认领池。 |
| `/needs-hw-test` | Mark code/patch ready and call for real-device testing (`status: needs-hw-test`). / 补丁就绪，切换为待实机验证。 |
| `/ready` | Promote a `status: needs-spec` proposal to `status: ready` (author or maintainer). / Spec 明确后放入可认领池。 |
| `/credit @user <role> <summary>` | *(Maintainer only)* Add a contributor to [`CONTRIBUTORS.md`](CONTRIBUTORS.md) via auto-PR (`role`: `code` / `hw-test` / `dossier` / `docs` / `security`). / 维护者一键将代码或实测贡献者写入荣誉墙。 |

When opening a PR for a claimed task, include `Closes #<issue_number>` in the PR description so the board stays clean automatically.

---

## Hard Rules for Every PR / 提交 PR 必守红线

1. **Source & Text Only / 严禁上传专有二进制**：Never commit `.img`, `.bin`, `.mbn`, `.elf`, `.dmg`, `BOOT.BIN`, or secrets (CI blocks them automatically).
2. **Preserve Safety Gates / 保持门禁同步**：Any new boot-arg, firmware pin, or profile must be updated in `config/elden_config.toml` and covered by `scripts/verify_release.py` and `tests/`.
3. **Hardware Evidence & Privacy / 实机证据与隐私脱敏**：Hardware claims should append one sanitized JSON line to `config/experiments.jsonl` and register new pitfalls + automated guards in `config/pitfall_registry.toml` (zero personal paths, serials, SSIDs, or LAN IPs).
4. **License / 协议与归属**：Add `SPDX-License-Identifier: BSD-2-Clause-Patent` (or matching upstream SPDX header) to new files and update `NOTICE` when referencing third-party work.
5. **Zero-Experience UX & Immutable Releases / 零门槛体验与不可变版本发布**：Default to one-click GUI wizard, on-device touch installer, or `EldenToolbox` flows so non-technical users without local CLI tools rarely need to write code or run shell commands. Never overwrite online/mirrored Release artifacts (`EldenToolbox`, toolkit archives, `elden-installer-gki-v4.img`, `PREBUILT-*`) under an existing tag—always bump the version tag.

---

## Branches / 分支

- **`dev`** is the default branch and the integration branch: open pull requests against `dev`. / **`dev`** 是默认分支和集成分支，PR 请以 `dev` 为目标分支。
- **`main`** is the stable branch. Prereleases are built from `dev`; after the soak period and the [smoke test](docs/SMOKE_TEST.md), `dev` is merged into `main` and the stable release is published from `main`. / **`main`** 是稳定分支。测试版从 `dev` 发布；试用和[冒烟测试](docs/SMOKE_TEST.md)通过后，把 `dev` 合入 `main`，再从 `main` 发布正式版。详见[发版流程](docs/RELEASE_PROCESS.md)。

## Review, Releases & Hardware Testing / 审查、发版与实机测试

- [`docs/MAINTAINER_REVIEW.md`](docs/MAINTAINER_REVIEW.md) — PR review verdicts and merge criteria / PR 审查结论与合并标准
- [`docs/RELEASE_PROCESS.md`](docs/RELEASE_PROCESS.md) — dev/main branches, prerelease, stable promotion and rollback / dev 与 main 分支、测试版、转正式版与回滚
- [`docs/SMOKE_TEST.md`](docs/SMOKE_TEST.md) — real-device checklist on TB322FC / TB322FC 实机冒烟测试清单

## Local Checks Before Opening a PR / 提交前本地自检

```bash
python3 scripts/check_docs_and_pitfalls.py
python3 -m unittest discover -s tests -v
bash -n scripts/*.sh scripts/builder/*.sh
python3 scripts/verify_release.py --xml templates/qdl/flash_esp.xml
```
