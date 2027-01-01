<!-- SPDX-License-Identifier: BSD-2-Clause-Patent -->

# 发版流程 / Release Process（`TB322FC` / `elden`）

[PR 审查与合并标准](MAINTAINER_REVIEW.md) · [实机冒烟测试](SMOKE_TEST.md) · [贡献指南](../CONTRIBUTING.md) · [开发者指南](DEVELOPERS.zh.md)

New PRs land on `dev`. Prereleases are cut from `dev`. After the soak period and the smoke test, `dev` is merged into `main`, and the stable release is published from `main`.

## 1. 分支与渠道

```text
PR → dev（集成）→ 测试版（GitHub Pre-release，从 dev 发布）→ 实机试用 + 完整冒烟测试 → 合并 dev 到 main → 正式版（Latest，从 main 发布）
```

| 分支 / 渠道 | 内容 | 谁使用 |
| --- | --- | --- |
| `dev` | 默认分支，接收所有新 PR | 维护者和贡献者 |
| 测试版 / Pre-release | `dev` 在某个提交上的快照 | 维护者和愿意尝鲜的 TB322FC 用户 |
| `main` | 稳定分支，只接收已通过试用的 `dev`，以及正式版紧急修复 | 维护者 |
| 正式版 / Latest | 合入 `main` 的稳定快照 | 默认推荐给所有用户 |

- **贡献者的 PR 以 `dev` 为目标分支**。`dev` 是仓库默认分支，新建 PR 时会自动选中。
- 测试版从 `dev` 发布。试用期间 `dev` 可以继续合并新 PR，这些改动留给下一个测试版。
- 转正时把测试版对应的 `dev` 提交合并到 `main`，再从 `main` 发布正式版。
- 正式版和测试版同时存在。同一时间只保留一个正在试用的测试版。

渠道由 GitHub Release 的 **Pre-release** 标记决定，不由标签后缀决定。EldenCenter 的「接收测试版（Pre-release）」默认关闭，普通用户默认只收到 GitHub Latest。相关实现见 [`tools/EldenOta/elden-self-update.py`](../tools/EldenOta/elden-self-update.py) 和 [`tools/EldenToolbox/ToolboxUpdates.swift`](../tools/EldenToolbox/ToolboxUpdates.swift)。

### 分支之间的合并方式

`dev` 与 `main` 之间只用普通合并提交同步，**不对 `main` 或 `dev` 强制推送，也不在这两个分支上 squash 或 rebase 对方的提交**，否则两边历史分叉，下次合并会出现大量冲突。

```bash
git fetch origin
git checkout main && git merge --no-ff origin/dev && git push origin main   # 转正
git checkout dev  && git merge --no-ff origin/main && git push origin dev    # 把 main 上的修复同步回 dev
```

也可以开一个 `dev` → `main` 的 PR，用 **Create a merge commit** 合并。

## 2. 版本号与批次

- 使用现有格式 **`vX.Y.Z-elden`**，例如 `v1.1.0-elden`。较多新功能升次版本号，小修复升修订号。
- 更新工具自动发现版本时只识别 `v数字-elden`。历史标签 `v1.0.0-elden-beta.1` 和早期 `v0.17.0-elden-toolkit5.x` 带后缀，新的系统版本不要使用这类后缀。
- 每个测试版建议包含 **3～5 个相关 PR**，其中涉及刷机、分区或引导链的改动一次只放一个。纯文档和荣誉墙更新不计入数量。
- 测试版需要修复时，撤销或修复对应 PR，用**下一个版本号**重新发布测试版，并重新计时。例如 `v1.1.0-elden` 需要重打，就发 `v1.1.1-elden`。
- **已公开的版本不可变**：不移动已公开的标签，不覆盖同名附件，不替换校验文件（见 [CONTRIBUTING.md](../CONTRIBUTING.md)，Pitfall #137、#159）。

## 3. 试用时长

| 本批内容 | 试用时长（从测试版全部附件上传完成算起） |
| --- | --- |
| 一般功能、驱动、工具修复 | **48 小时**，至少包括一次拔电隔夜休眠 |
| 刷机、分区、引导链（EDL、GPT、`boot_a`/`boot_b`、Stage 0、`vbmeta`、`abl`/`xbl`） | **72 小时**，至少包括一次拔电隔夜休眠 |
| 仅文档 | 不单独发版，随下一批发布 |

试用期间查看 GitHub Issues 和社区反馈。只有一台平板时，可以请社区测试者帮忙覆盖另一种安装方式（单系统或双系统）：在任务 Issue 中标记 `status: needs-hw-test`，完成后用 `/credit @user hw-test <说明>` 登记。

## 4. 现在的构建方式

目前发布由维护者手动完成：预编译包、安装器和配套工具在本地构建，GitHub Release 也由维护者创建。标签以 `v*` 命名。

- **配套工具**：[`scripts/package_toolkit_release.sh`](../scripts/package_toolkit_release.sh)，完整构建需要 macOS；`--skip-build` 仅用于自检。
- **系统预编译包**：Linux 构建机上的 [`scripts/builder/elden-pack-prebuilt.py`](../scripts/builder/elden-pack-prebuilt.py)。
- **Linux 多系统与安装器**：[`scripts/builder/elden-pack-linux-prebuilt.py`](../scripts/builder/elden-pack-linux-prebuilt.py)、[`scripts/builder/elden-installer-build.py`](../scripts/builder/elden-installer-build.py)。
- **电脑向导**：[`.github/workflows/build-wizard-apps.yml`](../.github/workflows/build-wizard-apps.yml)。推送 `v*` 标签会构建 macOS 和 Windows 的 EldenWizard，并上传到**同名的已有 Release**；它不会创建 Release。手动运行时不填 `release_tag`，只生成 Actions 附件；填写 `release_tag` 时，构建的仍是运行工作流时选中的分支或标签。该工作流使用 `--clobber` 上传，发布后重跑会覆盖已有的向导附件。

参考最近的完整版本 [v1.1.0-elden](https://github.com/chenyuhao0628/legion-y700-gen4-macos/releases/tag/v1.1.0-elden)，一个完整发布包含系统预编译包及清单、两个安装器及其校验文件、Linux 预编译包及清单、配套工具包、EldenCenter/EldenToolbox、`SHA256SUMS.txt`，以及两个电脑向导和 `WIZARD-APPS-SHA256SUMS.txt`。

## 5. 发布测试版

1. **选定提交**：从 `dev` 选一个已通过 [Safety Gate & Compliance CI](../.github/workflows/ci.yml) 的提交，用 `git log --oneline <上一个发布标签>..<提交>` 列出本批改动。
2. **核对版本号**：打包前检查以下位置，确保各组件指向同一版本：
   - `scripts/package_toolkit_release.sh` 的 `--version`（默认值 `VERSION`）；
   - `scripts/elden_wizard/network.py` 的 `DEFAULT_RELEASE_TAG`；
   - `scripts/builder/elden-installer-build.py` 的 `--version` 参数，以及 `--release-url`（默认值 `DEFAULT_RELEASE_URL`）。

   需要修改代码中的默认值时，先通过 PR 合入 `dev`，再确定最终提交。给普通用户的 README 下载入口保持指向 `releases/latest`。
3. **构建**：在同一提交上构建全部组件。先在 Mac 上打配套工具，取得其中的 EldenCenter.app，再在 Linux 构建机上把它打进预编译包，保证两个包内的配套工具完全一致。

   ```bash
   TAG=v1.1.1-elden
   OUT=/tmp/elden-$TAG

   # macOS：配套工具
   bash scripts/package_toolkit_release.sh --version "$TAG" --out "$OUT"

   # Linux 构建机：系统预编译包
   python3 scripts/builder/elden-pack-prebuilt.py pack --repo <已打补丁的上游仓库> --out <上游构建输出> --dist "$OUT" --center-app <同版本 EldenCenter.app>
   ```

   如果配套工具和预编译包的输出顺序不同，也可以先打基础预编译包，再执行 `python3 scripts/builder/elden-pack-prebuilt.py inject-toolbox --help` 查看注入用法。安装器和 Linux 包按 [PREBUILT_AND_INSTALLER_SPEC.md](PREBUILT_AND_INSTALLER_SPEC.md) 及各脚本的说明构建；安装器要显式传入 `--version "$TAG"` 和对应版本的 `--release-url`。最后把两个平台的产物汇总到同一目录。
4. **本地校验**：

   ```bash
   python3 scripts/check_docs_and_pitfalls.py
   python3 scripts/verify_release.py --xml templates/qdl/flash_esp.xml
   python3 scripts/verify_release.py --xml templates/qdl/flash_stage2b_full.xml --allow-boot-a
   python3 scripts/builder/elden-pack-prebuilt.py verify --dist "$OUT" --toolkit-dir "$OUT" --require-current-drivers
   python3 scripts/builder/elden-installer-build.py --audit-image "$OUT/elden-installer.img" --elden-repo . --prebuilt-sums "$OUT/PREBUILT-SHA256SUMS"
   python3 scripts/builder/elden-installer-build.py --audit-image "$OUT/elden-installer-gki-v4.img" --elden-repo . --prebuilt-sums "$OUT/PREBUILT-SHA256SUMS"
   ```

   确认 `prebuilt-manifest.json` 的 `release_tag` 与标签一致，核对所有 SHA-256。发布内容不得包含 Apple 二进制或联想/高通原厂固件。
5. **发布前实机测试**：用本地产物在 TB322FC 上跑 [SMOKE_TEST.md](SMOKE_TEST.md) 中的开机、休眠唤醒，以及本批改动相关的项目。可以提前手动运行一次向导工作流（不填 `release_tag`），确认 macOS 和 Windows 向导都能构建成功。
6. **创建标签和测试版**：工作流只在构建结束时上传，所以推送标签后要立即创建 Release。

   ```bash
   git tag "$TAG" <提交>
   git push origin "$TAG"
   gh release create "$TAG" --verify-tag --prerelease --latest=false --title "$TAG — <简短标题>" --notes-file <发布说明.md> <发布目录中的各个文件>
   ```

   在 GitHub 网页上创建 Release 也可以，记得勾选 Pre-release。发布说明沿用现有格式：中文升级步骤、本批 PR 列表、已知问题、简短英文摘要和 SHA-256。
7. **收尾**：确认向导工作流成功，向导压缩包和 `WIZARD-APPS-SHA256SUMS.txt` 已上传。若向导附件缺失，在**该标签**上手动运行工作流并填写 `release_tag`。然后在平板上确认：默认渠道仍显示原来的正式版，勾选测试版后能看到新版本。

## 6. 转为正式版

试用时间结束、完整冒烟测试通过，且没有未解决的严重回归（无法开机、数据丢失、无法唤醒、OTA 失败、多系统无法切回）时：

1. 将冒烟测试记录附在对应测试 Issue 或发布说明中；按贡献指南把实机结论追加到 `config/experiments.jsonl`。
2. **把测试版对应的提交合入 `main`**。如果测试版发布后 `dev` 又合入了新 PR，只合入测试版标签指向的提交，或者等这些新 PR 进入下一个测试版并完成试用后再合并 `dev`：

   ```bash
   git fetch origin
   git checkout main
   git merge --no-ff <测试版标签>      # dev 没有新提交时也可以直接 git merge --no-ff origin/dev
   git push origin main
   ```

3. **从 `main` 发布正式版**。预编译包内的 `release_tag`、配套工具清单和安装器都绑定版本标签，所以正式版使用新的版本号，在 `main` 上按第 5 节第 2～5 步重新构建和校验，然后创建正式 Release：

   ```bash
   STABLE=v1.1.2-elden
   git tag "$STABLE" <main 上的合并提交>
   git push origin "$STABLE"
   gh release create "$STABLE" --verify-tag --latest --title "$STABLE — <简短标题>" --notes-file <发布说明.md> <发布目录中的各个文件>
   ```

   发布说明写明对应的测试版标签和本批 PR。已公开的测试版保持不变，不移动标签，不覆盖附件。
4. 确认 `releases/latest` 指向该版本，并在平板默认渠道检查一次更新。官方镜像索引（`scripts/elden_wizard/network.py` 中的 `OFFICIAL_INDEX`）也保存渠道信息，转正后确认镜像显示的版本一致。
5. 如果发布正式版时在 `main` 上提交了版本号等改动，把 `main` 合并回 `dev`。

## 7. 回滚

1. **关闭功能**：默认关闭的功能或插件，先让受影响用户关闭功能或停用插件，无需发版。
2. **撤销代码**：每个 PR 单独提交一个撤销 PR，目标分支与原 PR 相同（通常是 `dev`；已转正的问题按下面的紧急修复处理）。先用 `git log` 找到该 PR 在对应分支上的提交：
   - 单个普通提交：`git revert <提交>`
   - 合并提交：`git revert -m 1 <合并提交>`（第一父提交应是合并前的目标分支）
   - 一个合并提交包含多个 PR（例如 `d22eca0`）：只撤销其中有问题的提交；如果这些提交依赖其他提交，再处理依赖。

   有依赖关系时，先撤销依赖它的 PR。撤销 PR 通过 CI 后合入。
3. **给用户发修复版**：用新的、更高的版本号发布修复版，并在出问题的发布说明顶部写明情况和修复版本。不覆盖旧附件，不强制推送 `main` 或 `dev`。
4. **已经出问题的平板**：
   - 新系统启动失败时，UEFI 会自动回滚到 `EFI/DARWIN/BOOT.PREV.BIN`（Pitfall #35、#151）。
   - 能进桌面但功能异常：关闭相关功能，或安装包含修复的新版本。机内更新默认不会降级到更旧的系统。
   - 无法开机：按 [TROUBLESHOOTING.md §6](TROUBLESHOOTING.md#recovery) 使用本机备份恢复。
   - `git revert` 不会还原已经改写的 GPT、缩容过的 Android `userdata` 或其他已写入分区，这类情况需要按安装文档用备份恢复。
5. 把新发现的问题登记到 `config/pitfall_registry.toml`，补上自动检查，并按需加入冒烟清单。

### 正式版紧急修复

只修复正式版上的严重问题时：

1. 从 `main` 开修复分支，提交目标为 `main` 的 PR。针对 `main` 的 PR 同样会运行 CI。
2. 在 `main` 上发布修复版，版本号高于当前正式版。修复版可以先作为测试版试用 12～24 小时；遇到无法开机等严重问题，维护者可以在实机验证后直接发布正式版，并在发布说明中注明。发布前在 TB322FC 上测过相关项目、开机、唤醒和 OTA。
3. **把 `main` 合并回 `dev`**（`git checkout dev && git merge --no-ff origin/main && git push origin dev`），否则下一次 `dev` 转正时可能丢失或冲突这个修复。

如果修复同时也适用于 `dev`，也可以先在 `dev` 修复，再把修复提交 cherry-pick 到从 `main` 开出的分支并提交到 `main`。

## 8. 合并后

确认 [`credit-contributor.yml`](../.github/workflows/credit-contributor.yml) 已把贡献者写入 [CONTRIBUTORS.md](../CONTRIBUTORS.md)。推送到 `dev` 或 `main` 时，工作流会登记目标分支为 `dev` 或 `main`、且合并提交已在该分支上的外部 PR，并把登记提交推到被推送的分支。因此在 `dev` 上登记的贡献会随 `dev` → `main` 的合并进入 `main`；已登记的 PR 不会重复登记。目标为其他分支的 PR（例如 `feat/plugin-architecture`）不会自动登记，用 `/credit @user code <说明>` 补登记，并合并生成的登记 PR。`/credit` 生成的登记 PR 以默认分支（`dev`）为目标。

## 9. 后续改进（提案，尚未实现）

以下改进需要新增工具或修改工作流：

- 新增手动触发的发布工作流，汇总全部发布文件并创建草稿 Release，文件齐全后再公开为测试版。
- 修改向导工作流：Release 不存在时给出明确提示；目标 Release 已有同名附件时拒绝覆盖。
- 统一版本号来源，自动同步打包脚本、安装器和向导中的默认版本。
- 自动生成每个版本的本批 PR 列表。
