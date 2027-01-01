# Y700 四代原生 Gunyah 与 Docker Engine 实验

适用主机为 TB322FC / elden，系统为 macOS 27.3（26C62）。当前构建使用上游 v1.1.0（`7e6ee045`）和 v1.1.3-elden 内核归档。下文的真机结果来自早期 v1.0.0-elden 配套。
能启动容器的是 ARM64 Linux 来宾里的 Docker Engine。Y700 上的 macOS 使用原生 IOKit 驱动和用户态 VMM。
此方案不使用 QEMU，不提供 Docker Desktop 所依赖的 Apple 虚拟化接口。

**草稿评审中。** 实机曾在首次启用 VM 驱动后、启动来宾前保护复位。即便不开 Docker，驱动也随内核加载。
旧版 2 GiB 来宾曾两次运行容器，后来三次在启动阶段失败。新版默认按需分配 1 GiB，保留显式的 2 GiB 模式。
开发 Mac 的容器测试不能代替 Y700 的物理内存分配和借出验证。新版尚未完成整机新装和冷启动验收，详见[验证结论](#验证结论与边界)。
普通 v1.1.3-elden 发布包没有这份预装内容。与任务 #41 的关系见[研究记录](../../docs/VIRT_GUNYAH_RESEARCH.md)。

## 已安装的 Y700 怎么用

重刷普通发布版后，先检查当前系统是否还有完整配套。以下命令只查询状态。

```sh
ioreg -rc Sm8750Gunyah -d 1 | grep -E 'EldenGunyah(State|ABI)'
test -x /Library/EldenDocker/docker && echo "Docker runtime present"
command -v docker
```

驱动需显示 `vm-enabled`，且运行环境与驱动的 ABI 必须匹配。没有驱动时，CLI 和离线 pkg 都无法补上内核和引导器。保留现有系统盘的开发者应先以**本次刷机后的完整备份**核对基线，再依次验证下文的 probe、RM、VM。旧系统的备份不能用来替代新系统的基线。

**使用本分支制作的普通版新装包**。VM 驱动已编入内核。Docker 入口是 `/usr/local/bin/docker`，指向
`/Library/EldenDocker/docker`。使用包含 `/usr/local/bin` 的终端，或直接执行绝对路径。没有开机服务。
第一次 `vm-start` 通过 sudo 验证本地管理员，准备 8 GiB 上限的稀疏盘，生成设备独有的 SSH 身份并绑定该账户。
初次启动会在来宾内离线安装 Docker Engine。查询状态、版本和帮助不会初始化磁盘。无需连接开发 Mac。
如果刚启动 macOS，等约 5 分钟，让启动守卫进入 `healthy`。发现意外重启时先按[真机验收步骤](#第四步已授权且-vm-模式通过后的验收)重新检查。

```sh
docker --version
docker --help
docker vm-status
docker vm-start
docker info
docker run --rm --pull=never elden/alpine:local uname -m
docker vm-stop
```

容器应输出 `aarch64`。离线模板自带 Alpine。要试 `hello-world`，先按下文导入镜像。

### 内存选择和故障处理

以下命令需要同一版的 `UniXNU.efi`、`BOOT.BIN`、`erhai-virt`、`spawn-guest` 和 `docker` 启动脚本。
早期实机驱动只接受 512 MiB 测试来宾和 2 GiB 来宾。只安装命令包不会改变原来的容量。
新版本保持 4 个虚拟 CPU 和 4 MiB 共享区。停机后再选择容量，切换时继续使用原盘和账户。

| 命令 | 作用 |
| --- | --- |
| `docker vm-start` 或 `docker vm-start --memory 1024` | 按需分配 1 GiB。普通安装没有预留和开机启动任务。 |
| `docker vm-start --memory 2048` | 本次申请 2 GiB。失败后不会自动降级或重试。 |
| `docker vm-reserve on` | 空闲时向驱动预留 1 GiB，供下一次 1 GiB 启动使用。尚未初始化也可操作，不建盘、不分配 VMID。 |
| `docker vm-reserve status` | 查询未使用的预留。与查询来宾是否运行的 `docker vm-status` 分开。 |
| `docker vm-reserve off` | 释放未使用的预留。改用 2 GiB 或只读测试来宾前先释放。 |

预留需要管理员权限。分配成功后，这部分内存不能供 macOS 使用，直到手动释放、来宾使用后正常退出或主机重启。
重复预留不叠加。启动取走预留后即使失败也不会重新预留。借出结果不明时，驱动隔离可能仍由 RM 持有的页并拒绝继续启动。

要在每次开机时提前预留，管理员可以单独安装[一次性任务示例](guest/local.elden.docker.reserve.plist)。
先确认配套驱动正常冷启动，手动预留和释放都成功。常规安装和两个 pkg 都不会安装此文件。
任务只执行一次 `erhai-virt --reserve on`，不启动 Linux 或 Docker，不创建客户盘或密钥。驱动未就绪时不重试。
在 Y700 上从经过核对的源码目录执行下面的命令，下次启动生效。

```sh
sudo install -o root -g wheel -m 0644 tools/EldenVirt/guest/local.elden.docker.reserve.plist /Library/LaunchDaemons/
```

要恢复默认行为，移除 `/Library/LaunchDaemons/local.elden.docker.reserve.plist`，再用 `docker vm-reserve off` 释放本次尚未使用的预留。

遇到 `Cannot allocate` 时，先用 `docker vm-status` 确认来宾已停。若正在申请 2 GiB，可手动改用 1 GiB。
1 GiB 仍失败时，保存工作、退出占用大量内存的应用，或在下次正常重启且守卫健康后尽早尝试。
控制台日志仅允许管理员读取。启动器会给出正确的 `sudo tail` 路径。不要修改磁盘目录权限，也不要连续重复启动。

### 早期部署和日常使用

**此前分阶段手动部署的机器**。使用部署时指定的账户和完整路径，或安装[全局命令包](pkg/README.md)。已验证的测试盘另导入了 `hello-world`。

```sh
D=/Library/EldenDocker/docker
"$D" vm-start
"$D" vm-status
"$D" run --rm --pull=never hello-world
"$D" run --rm --pull=never elden/alpine:local uname -m
```

预期看到 `Hello from Docker!` 与 `aarch64`。这两个镜像已保存在已验收的来宾盘中。
尚未安装命令包时，要在当前终端简写，可执行 `alias docker=/Library/EldenDocker/docker`。

- **停机与省电**。来宾运行时 `caffeinate -i` 阻止自动空闲睡眠。
  先用 `"$D" ps` 检查并停止需要保存的工作，再用 `"$D" vm-stop` 关闭来宾。确认 `"$D" vm-status` 显示已停止。
  这不会重启 macOS。关机后镜像和数据卷保留，建议在平板睡眠、升级或备份前执行。
- **镜像和端口**。来宾没有外部网卡。可用 `"$D" load -i ./image.tar` 导入 ARM64 镜像。
  宿主可访问镜像仓库时，`"$D" host-pull hello-world:latest` 可匿名下载公开 ARM64 镜像并导入。此联网路径只在开发 Mac 验证过。
  容器若用 `-p 127.0.0.1:18080:80` 发布服务，在另一个终端运行 `"$D" forward 8080:18080`，
  即可从平板访问 `http://127.0.0.1:8080`。用 Ctrl+C 关闭转发。
- **数据和更新**。按 Linux 来宾的路径解释绑定挂载，尚未提供 macOS 目录共享、Compose 插件或 Desktop 图形界面。
  备份应在来宾停机后进行，保护好整个 `/Library/EldenDocker` 目录的权限与密钥。稀疏盘上限为 8 GiB。
  作者的新引导包可能覆盖实验驱动。升级前须重新确认该系统的 EFI、BOOT 和 VMM 配套，切勿用旧内核覆盖新系统。

## 验证结论与边界

[实测 #232 至 #234](../../config/experiments.jsonl) 在同一台平板的新终端中确认了命令、版本和停机状态。
旧版 2 GiB 来宾一次被 RM 拒绝 `MEM_APPEND`，已借出的内存和 VMID 都成功归还。
另两次分别在分配到 899 MiB 和 490 MiB 后无法再取得所需的连续内存块，尚未申请 VMID。三次都没有进入 `VM_INIT`。
以 2 MiB 块分配 1 GiB 只需 512 个块，单次 `MEM_LEND` 可容纳 512 个区间。碎片多时仍可能需要追加区间，或在借出前耗尽可用块。
不能由客户端版本推断引擎可用，也不能仅根据系统总空闲内存判断能否启动。可在开发机执行
`bash tools/EldenVirt/host-check.sh --memory-only` 验证以上清理路径、预留、消费和所有权不明时的隔离，无需连接平板。

| 层次 | 目前的证据 |
|---|---|
| 原版 TB322FC | [只读记录 #225、#226](../../config/experiments.jsonl) 显示 VZ 不可用，原版启动器没传入 RM 属性，系统无 Sm8750Gunyah 和 VMM。 |
| 真机 probe | [实测 #227](../../config/experiments.jsonl) 使用 EFI `fa0205d0` 和 BOOT `58e7b193`。重启后驱动和启动器 ABI 一致，RM 属性长 40 字节，驱动状态为 `handoff-ready`。全分区读回、10 个文件校验、FAT 检查和写租约关闭均通过。此次未调用 Gunyah。 |
| 真机 rm | [实测 #228](../../config/experiments.jsonl) 使用同一 EFI 和 BOOT `408987df`。Gunyah API 检查和 GET_VMID 成功，队列中断随后被屏蔽。日志、系统注册表均确认 `rm-ready`。重启后全分区摘要与读回一致。该阶段不创建虚拟机。 |
| 真机 vm 启动 | [实测 #229](../../config/experiments.jsonl) 使用同一 EFI 和 BOOT `02665398`。首次发布 `vm-enabled` 后，CPU 3 停留在空闲状态，系统保护复位一次。事发时尚未运行来宾。复位后仍为 `vm-enabled`。原因未定。 |
| 真机只读 Linux | [实测 #230](../../config/experiments.jsonl) 守卫进入健康状态且八核计数均增长后，1 核、512 MiB 来宾进入 PID 1 并正常关机。磁盘摘要未变。VM_INIT、VM_START、两次内存回收、VMID 释放均返回成功。 |
| 真机 Docker | [实测 #231](../../config/experiments.jsonl) 4 核、2 GiB 来宾运行 ARM64 Docker Engine 29.10.2。普通账户经私有 vsock 操作成功。两次启动用时 12.1 秒和 7.9 秒，均运行官方 hello-world。已验证 Alpine、本机 HTTP 转发和卷持久化。两次正常停机均耗时 5.7 秒，内存和 VMID 已归还。 |
| 文件配套 | 对比本机活动 BOOT，先逐字节重建 113,917,952 字节的原内核集合，再添加驱动。原命令行、ADT、信任缓存和种子盘保持不变。用真实 76,120 字节 ADT 加合成 RM 节点测试引导交接。 |
| 开发 Mac 上的硬件虚拟化 | 使用 Hypervisor.framework 执行 ARM64 指令，复用本目录的设备树、MMIO、virtio 和磁盘代码。通过只读 PID 1、Docker 29.10.2、虚拟网卡回环、私有 vsock、4 路各 16 MiB 回传、96 MiB 数据卷重启校验和关机后的 ext4 检查。官方 hello-world 在无网卡的来宾中连续两次冷启动运行成功。 |
| 尚待真机验证 | 宿主反复开机的稳定性、运行中休眠与恢复、vmnet 出网。旧版 elden Linux 的 [VM_INIT 0xA](https://github.com/xiaquwan1001/lenovo-legion-y700-gen4-tb322fc-elden-linux/blob/main/kernel/virtualization/archive/20261219-reports-old/gunyah-b15-iceland-rmdrv-20261113.md) 在此次测试中未出现。 |

**不要拿此目录生成的任意单文件做普通 OTA。** 此设备的活动 ESP 从 LBA 39526824 开始，示例 XML 是 86835200。
数值仅用于解释此次差异，不得复用为目标地址。旧 EFI 两处相同，DARWIN 和 UNIXNU 下的 BOOT 则不同。
本实验按具名的 `EldenEspDisk` 和全盘只读摘要识别设备。普通 OTA 的新版本会拒绝拆开实验配套，旧版本不具备这项保护。

## 普通版发行包的制作与验证

使用配套版本的安装工具和预编译包。Mac、Linux 新建系统盘和机内安装器的 `install` 模式默认选择预装。
Mac 和 Linux 组装命令加 `--no-docker` 可以使用原始引导配置。复用旧系统盘、机内的 `update` 和
`reinstall-macos` 模式不会自动加装。保留旧盘更新前必须先停机和备份。普通 OTA 无法更新现有 Gunyah 配套。
不要用旧版安装器或单独的 BOOT.BIN 更新这种系统。

以下步骤供发行维护者在 Apple silicon Mac 上离线组装，不需要平板、ESP 备份或已部署的来宾盘。
工具要求和 `CACHE/base.tar.gz` 见下节。按第三步生成 `G/Image`、`G/build/.config` 和 `G/first.img` 即可，
不需要创建第三步中的测试密钥和私有盘。固定的 Image 和配置摘要对应 Homebrew clang 23.1.6。
`BASE_DIST` 指向已核验的同版本普通版预编译包目录，可替换为同版本构建输出并省略第一次 `hydrate`。
基础包必须支持当前休眠协议和启动菜单。打包和严格校验会分别检查普通版与 Docker 版 EFI 能否读取并保存上次启动的系统。
需要随本分支重新构建 EldenCenter 或旧版 EldenToolbox。打包、归档校验和安装文件清单都会检查内嵌 `elden-ota` 的配套保护。
工具箱构建还需要 Rust、Cargo 和项目要求的运行时及人脸组件。已有同版本人脸组件时可传 `--face-dir` 复用。

```bash
set -euo pipefail
umask 077
V="$PWD/tools/EldenVirt"
P="$PWD/scripts/builder/elden-pack-prebuilt.py"
W="$PWD/.build/docker-factory"
mkdir -p "$W"
export PROJECT_REVISION=7e6ee045c7da64aacc8f24fb7ec8e6a7ea2e34e0
python3 "$V/stage.py" "$CACHE/base.tar.gz" "$W/src" --mode vm
bash "$V/host-check.sh" "$W/src"
python3 "$V/build_loader.py" --tree "$W/src" --cache "$CACHE/firmware" --fetch --output "$W/UniXNU.efi"
python3 "$P" hydrate --dist "$BASE_DIST" --out "$W/out"
python3 "$V/build_factory.py" --tree "$W/src" --efi "$W/UniXNU.efi" \
    --image "$G/Image" --config "$G/build/.config" --cache "$CACHE" --fetch \
    --output "$W/out/factory-docker"
(umask 022 && bash scripts/package_toolkit_release.sh --version v1.1.3-elden-docker-local \
    --out "$W/kit" --upstream "$W/src")
ditto -xk "$W"/kit/EldenCenter-*-macos-arm64.zip "$W/apps"
python3 "$P" pack --repo "$W/src" --out "$W/out" --dist "$W/dist" \
    --center-app "$W/apps/EldenCenter.app"
python3 "$P" verify --dist "$W/dist" --require-current-drivers --toolkit-dir "$W/kit"
python3 "$P" hydrate --dist "$W/dist" --out "$W/check"
export ELDEN_FACTORY_INSTALL="$W/check/factory-docker/install"
export ELDEN_FIRST_IMG="$G/first.img"
(cd "$V/guest/provision" && GOOS=darwin GOARCH=arm64 GO111MODULE=off GOWORK=off \
    GOPROXY=off go test -count=1 -v -run '^TestFactoryBoot$' .)
```

`--fetch` 仅补齐固定摘要的公开依赖，缓存齐全可去掉。离线测试只在临时目录生成身份并运行来宾。
`pack` 对 v1 普通版要求完整的 `factory-docker` 目录。要生成不含 VM 的原始配置包，另选输出目录并加
`--without-docker`。现有三个归档中的普通版文件仍用于旧盘。额外文件在独立目录，清单限定路径、摘要、
权限、驱动与 EFI 交接版本，拒绝已初始化的磁盘和私钥。

配套文件包含两个路径的 EFI 和两个路径的 BOOT.BIN。用 `scripts/verify_release.py --factory-docker`
同时传入 `--boot-bin`、`--unixnu-efi` 和 `--esp-fat` 核对四份读回。机内安装器写后比对文件，失败时尝试回滚。
这些检查不覆盖突然掉电。单独记录整机新装、重复冷启动、待机唤醒及故障恢复结果后再评估正式发布。
发布二进制前请核对 [NOTICE](../../NOTICE)、`SOURCES.txt`、CLI 许可证和 Linux、Alpine 包对应的源码与许可材料。

## 第一步，在开发 Mac 制作配套

下列命令在仓库根目录运行。需要 Apple silicon、Xcode/macOS SDK、Python 3.12 以上及 BaseTools 的 python3.11、
GNU make 4、GNU patch、LLVM、lld、dtc、zstd、mtools、Go、e2fsprogs、OpenSSH。
使用不含空格的私有路径，输出目录必须是新目录。`CACHE`、`BACKUP` 是本机的绝对路径。
`BACKUP` 须含这台机器的 `esp.fat` 和 `verified.json`，后者需记录来源、实际 LBA、扇区数、长度、读回状态和 SHA-256。
`CACHE` 保留[固定版本](../../config/virt_research.toml)的缓存。缺失时可从
[上游源码归档](https://codeload.github.com/yzddmr6/onepluspad-2pro-macos/tar.gz/7e6ee045c7da64aacc8f24fb7ec8e6a7ea2e34e0)取得 `base.tar.gz`，
从 [elden 发布页](https://github.com/chenyuhao0628/legion-y700-gen4-macos/releases/tag/v1.1.3-elden)取得 `elden-prebuilt-kernel.tar.zst`。
脚本会核对摘要，并按仓库装配流程读取或获取 26C62 的 Apple 内核输入。

```bash
set -euo pipefail
umask 077
test -d "$CACHE"
test -f "$BACKUP/esp.fat"
export PATH="$(brew --prefix make)/libexec/gnubin:$(brew --prefix gpatch)/libexec/gnubin:$(brew --prefix llvm)/bin:$(brew --prefix lld)/bin:$(brew --prefix e2fsprogs)/sbin:$PATH"
V=tools/EldenVirt
OUT="$PWD/.build/virt-run"
mkdir -p "$OUT/trees"
python3 scripts/check_virt_upstream.py --offline
python3 scripts/check_virt_live.py --esp-backup "$BACKUP"
mcopy -i "$BACKUP/esp.fat" ::/EFI/DARWIN/BOOT.BIN "$OUT/stock-boot"

for mode in probe rm vm; do
    python3 "$V/stage.py" "$CACHE/base.tar.gz" "$OUT/trees/$mode" --mode "$mode"
    bash "$V/host-check.sh" "$OUT/trees/$mode"
done
python3 "$V/build_loader.py" --tree "$OUT/trees/probe" \
    --cache "$CACHE/firmware" --fetch --output "$OUT/UniXNU.efi"
for mode in probe rm vm; do
    python3 "$V/build_pair.py" --tree "$OUT/trees/$mode" --efi "$OUT/UniXNU.efi" \
        --base-boot "$OUT/stock-boot" --kernel-archive "$CACHE/elden-prebuilt-kernel.tar.zst" \
        --apple-cache "$CACHE/apple" --output "$OUT/$mode"
done
```

`check_virt_live.py` 是上面唯一访问设备的命令，仅在获准时通过 USB DBG3 只读执行。已有受信备份时，离线构建可跳过它。
`--fetch` 只用于补齐按摘要固定的公开源码。`build_loader.py` 只生成 ESP 上的 EFI 应用，不编写固件分区。

`stage.py` 从固定的 `7e6ee045` 应用当前 series 中的 elden 补丁和 [#858](https://github.com/yzddmr6/onepluspad-2pro-macos/pull/858) 适配，
在独立树生成实验 profile，同步板级模块清单和显式构建列表。构建前复核暂存源码、模式和配套版本。
配套标识覆盖当前补丁集、板级配置、引导交接和驱动接口。合并其他驱动补丁后，维护者应先检查所用源码和补丁，运行
`python3 -c 'from tools.EldenVirt.stage import handoff_id; print(handoff_id())'` 得到新标识。
更新 `config/elden_config.toml` 的 `gunyah_experiment.factory_abi` 后重新生成各模式的源码树、EFI、驱动和 VMM。不能把旧包的标识直接改成新值。
`mac_driver.py` 使用 macOS arm64e 内核目标。错误的 iOS 目标会改变 IOKit 方法表长度。
`scripts/elden_gunyah_kc.py` 逐项核对实际链接后的链式指针属性、覆盖方法和本驱动代码段中的 HVC 条数。

| 配套 | IOService / IOUserClient 槽数 | HVC 指令数 | 本阶段只接受的状态 |
|---|---|---|---|
| probe | 272 / 0 | 0 | `handoff-ready`。校验 ABI、40 字节 RM 描述和 SPI 960/961 |
| rm | 272 / 0 | 3 | `rm-ready`。确认 API 与 GET_VMID，随后屏蔽队列中断 |
| vm | 272 / 306 | 5 | `vm-enabled`。允许有权限的 VMM 申请 512 MiB、1 GiB 或 2 GiB，另有 4 MiB 共享区 |

每组 `pair.json` 包含源内核和组内文件摘要。EFI 与 BOOT 共享交接版本，只有 vm 组包含 `erhai-virt`。
`probe` 没有可启动来宾的客户端。没有交接属性、出现模式错配或中断不符时应停在当前阶段。禁止复用前一次开机的队列 ID。

## 第二步，离线演练 ESP 更新与回退

```bash
python3 "$V/prepare_esp.py" --backup "$BACKUP" --pair "$OUT/probe" --output "$OUT/probe-stage"
python3 "$V/test_transaction.py" --backup "$BACKUP" --pair "$OUT/probe" --rehearsal "$OUT/probe-stage"
# 9008 恢复预检需要 qdl 和原厂 Firehose 的绝对路径
python3 "$V/check_recovery.py" --backup "$BACKUP" --probe "$OUT/probe" --firehose "$FIREHOSE"
bash "$V/build-pair-ota.sh" "$OUT/elden-pair" device
plan="$OUT/probe-stage/transition.json"
"$OUT/elden-pair" verify "$OUT/probe" "$plan" "$(shasum -a 256 "$plan" | cut -c1-64)"
```

`prepare_esp.py` 只修改备份的副本，检查 FAT、四个活动路径、两份 PREV 和四项固定内容。
`test_transaction.py` 对普通目录中的文件执行真实 Swift 更新逻辑，分别在六个发布点和四个回退点注入异常。
`verify` 只验证配套文件及指定摘要的计划。以上命令都不写平板。测试中的异常回退不能保证突然掉电时 FAT 的一致性。

`check_recovery.py` 只接收原始 ESP 和对应的 probe 基线。脚本用读回几何信息临时构造单分区描述，
对原始文件执行 `verify_release.py --custom-gpt` 和 `qdl -n`，退出时移除副本及描述。它没有实刷入口。
本地 ZUXOS .259 包中 `xbl_s_devprg_ns.melf` 的 SHA-256 前八位为 `75e9eb2d`，与 .096 参考值 `a3899380` 不同。
重新从原厂压缩包读取可以复现这个差异。空跑不会装载 programmer，也不能证明设备会接受它。

| 内容 | 处理 |
|---|---|
| `EFI/BOOT/BOOTAA64.EFI` 和 `EFI/UNIXNU/UniXNU.efi` | 同一个实验启动器 |
| `EFI/DARWIN/BOOT.BIN` 和 `EFI/UNIXNU/BOOT.BIN` | 同一模式的内核包，最后发布 DARWIN 主文件 |
| `EFI/BOOT/BOOTAA64.PREV.EFI` 和 `EFI/DARWIN/BOOT.PREV.BIN` | 保存原先活动的启动器和主内核 |
| IDENTITY、touch.bin、unixnu.toml 和传感器包 | SHA-256 必须保持一致 |

**真机另行确认。** 写入前须有本机原厂 `boot_a`、`vbmeta_a`、GPT 和当前完整 ESP 备份，确认型号、绿锁、
电量至少 50%、恢复通道可用，遵守 [SECURITY.md](../../SECURITY.md)。不得使用固定 LBA 的 XML，也不得写其他分区。
`device` 版的 `apply` 和 `restore` 是实际写操作，须经授权才可用。后者将两套活动路径都恢复到上一次有效的主配套，
不会还原旧的过期镜像，也不替代原始全盘备份。若上电失败，不能依赖 macOS 下的工具，需要单独确认恢复方案。

每次只进入下一阶段，成功重启后用 `python3 scripts/check_virt_live.py --expect-mode probe` 检查。
检查同时要求启动器和驱动 ABI 一致、RM 描述恰好 40 字节、服务唯一、写租约归零。
DBG3 上的 `nohup` 曾在启动程序之前报无法脱离控制台。使用前台执行，等明确退出后再复查。
串口失联时不要再次发起写入。先确认进程状态和写租约，再比对完整读回。USB 重新枚举和诊断 shell 就绪之间可能相隔数十秒。
后续分别改为 `rm` 和 `vm`，每次获得新授权并取得新的全盘读回，使用 `--previous-pair` 指定前一组。
工具复核实际分区、原始摘要、前置驱动状态及所有文件，更新后复核 FAT 和写租约。工具不自动重启。
发生任何异常先停止写入，不强行切换到下一阶段。`no-handoff` 应先核对启动器输入的 FDT。
`rm-unavailable` 应核对 RM 队列与中断。明确拒绝和超时要区分记录，禁止猜测内存句柄。

## 第三步，制作 ARM64 来宾

可与前两步独立进行。`CACHE` 中的 `linux-6.1.196.tar.xz` 和 musl v1.2.5 的 `elf.h`
分别取自配置的 `guest_linux_url`、`guest_elf_header_url`。先校验摘要再解压到新的区分大小写的源码目录。
所有来宾文件和密钥仅保存在本地。

```bash
G="$OUT/guest"
mkdir -m 700 "$G" "$OUT/client"
python3 - "$CACHE" <<'PY'
import hashlib, pathlib, sys, tomllib
pins = tomllib.loads(pathlib.Path('config/virt_research.toml').read_text())['experimental_port']
for name, field in [('linux-6.1.196.tar.xz', 'guest_linux_sha256'), ('elf.h', 'guest_elf_header_sha256')]:
    with (pathlib.Path(sys.argv[1]) / name).open('rb') as src:
        if hashlib.file_digest(src, 'sha256').hexdigest() != pins[field]:
            raise SystemExit('Wrong digest for ' + name)
PY
tar -xJf "$CACHE/linux-6.1.196.tar.xz" -C "$G"
bash "$V/guest/build-macos.sh" "$G/linux-6.1.196" "$CACHE/elf.h" "$G/build"
cp "$G/build/arch/arm64/boot/Image" "$G/Image"
bash "$V/guest/first.sh" "$G/probe"
cp "$G/probe/first.img" "$G/first.img"
KEY="$OUT/client/id_ed25519"
ssh-keygen -q -t ed25519 -N '' -C elden-local -f "$KEY"
python3 "$V/guest/disk.py" --cache "$CACHE/apk" --fetch --public-key "$KEY.pub" --output "$G/docker"
python3 "$V/guest/build_client.py" --cache "$CACHE" --fetch --output "$OUT/cli"
python3 "$V/guest/check_mmio.py" --image "$G/Image" --first "$G/first.img" --disk "$G/docker" \
    --key "$KEY" --client "$OUT/cli/elden-docker"
```

`first.img` 的静态 PID 1 只输出 `ELDEN_GUEST_PID1_OK` 并关闭来宾。`docker.img` 是 8 GiB 的 ext4 稀疏文件。
`alpine.sha256` 固定 Alpine 3.25.1 根文件系统与 20 个 APK。首次启动在来宾内离线安装并校验 Alpine 签名，导入
`elden/alpine:local`，用 bridge、内存和进程数限制验证容器。内核包含 cgroup v2、命名空间、seccomp、overlayfs 和网络功能，
引擎在独立的 cgroup 叶节点运行，以便识别 `memory.swap.max`。实测进程、CPU、内存、swap 限额和 seccomp 均生效。
磁盘含来宾 SSH 主机私钥，关联的 `known_hosts` 和专用客户端身份不得丢失或公开。
输出摘要会随密钥和文件系统标识变化。

`check_mmio.py` 需要支持 GIC 的 Apple silicon 开发 Mac、APFS、Homebrew dtc 和上一步生成的客户端。
它仅使用来宾盘的写时复制副本，不访问平板。测试包括 1 核只读启动、4 核容器、隔离以太网回环和容器 HTTP 端口。
vsock 测试依次以 1 GiB、2 GiB、1 GiB 启动，检查 Docker 报告的可用内存、数据卷和每次关机后的文件系统。
默认离线。可追加 `--hello-world`，由开发 Mac 从 Docker Hub 拉取官方 ARM64 镜像，导入后在每个启动周期中断网运行。
4 MiB 共享 DMA 区在来宾线性映射内单独保留，私有内存借出长度不变。检查 SWIOTLB 耗尽、内核 panic 和磁盘错误。
另可用 `guest/mac-smoke.sh` 的 `first`、`docker`、`ssh` 模式配合一次性盘副本独立对照 Apple VZ 的 PCI 和 NAT。
开发 Mac 的普通账户直接打开 vmnet 曾返回 1001，此路径与 Y700 真机联网仍需分别验证。

## 第四步，已授权且 vm 模式通过后的验收

在首次启动来宾前，先从开发 Mac 执行以下只读检查。使用本次 vm 更新后的真实读回目录。

```bash
python3 scripts/check_virt_live.py --expect-mode vm --esp-backup "$VM_READBACK" --require-healthy
```

本配置的启动守卫在运行满 300 秒后检查 WindowServer。确认当前为 `healthy`、启动会话未变化、
看门狗计数和 8 个 CPU 的空闲进出计数持续增长。上一轮的复位原因与当前健康状态分开记录。
如发生额外复位，先检查 `machdep.sm8750_last_reset` 和 `machdep.sm8750_last_console`。
不要关闭看门狗或自动重启重试。若仍有异常，停止启动来宾。一次健康检查无法证明长期稳定。

下列为首次在 Y700 用户空间验收的运行示例，不执行刷写。须先核对传输摘要及磁盘剩余空间。程序只接收普通磁盘文件。
用已验证的 `Image`、`first.img` 和单独的工作盘副本。先在含配套 VMM 的目录中以管理员权限运行第一条，
确认来宾输出和 `ELDEN_VM_STOPPED`、宿主日志的 VM_INIT / VM_START、两次 MEM_RECLAIM 与 DEALLOC_VMID 全部成功，
再分别进行后两项。出现内存未归还、丢包或意外退出时保留诊断，停止重试。

```bash
./erhai-virt -n -r -c 1 -m 512 Image first.img
./erhai-virt -n -c 4 -m 1024 -a elden.test=docker Image docker.img
./erhai-virt -s -c 4 -m 1024 Image docker.img
```

客户端目录由 `build_client.py` 生成，内含 [Docker 官方 macOS ARM64 CLI](https://docs.docker.com/engine/install/binaries/)、
原生 `elden-docker`、[crane](https://github.com/google/go-containerregistry/releases/tag/v0.22.1) 和上游许可证。
构建时核对归档、arm64 架构和签名，未复制任何私钥。客户端运行无需 Python 或 Desktop。
`ELDEN_KEY` 指向专用客户端私钥，`ELDEN_HOSTS` 指向该来宾盘的 `known_hosts`，两者均须当前用户独占读写。
也可分别放在工具同目录下的 `id_ed25519` 和 `known_hosts`。仅在获准后才向设备部署私有材料。

最后一条保持来宾运行。`-s` 以私有 Unix socket 连接 virtio-vsock，来宾只有本地 SSH，无需网卡。
主机使用 `ELDEN_SSH_SOCKET` 日志中的路径和同一用户的专用密钥。套接字在受限目录，未开放 TCP 2375。
来宾 SSH 限定公钥，命令只允许 Docker 通道及来宾关机。vsock 还允许连接来宾回环端口。按 [Docker SSH 访问说明](https://docs.docker.com/engine/security/protect-access/)
保护该密钥，拥有 Docker API 等同于拥有来宾管理权限。

```bash
export ELDEN_KEY="$KEY" ELDEN_HOSTS="$KNOWN_HOSTS"
./elden-docker "$SOCKET" version
./elden-docker "$SOCKET" run --rm --pull=never elden/alpine:local uname -m
# 可以访问 Docker Hub 的宿主还可执行这两行
./elden-docker "$SOCKET" host-pull hello-world:latest
./elden-docker "$SOCKET" run --rm --network=none --pull=never hello-world
./elden-docker "$SOCKET" elden-poweroff
```

预期服务端架构为 `arm64`，容器输出 `aarch64`。离线模式可通过 `./elden-docker "$SOCKET" load` 导入自备 ARM64 镜像。
`host-pull` 用宿主的 HTTPS 网络匿名取得公开的 Linux ARM64 镜像，经过私有临时文件和 Docker load 导入。
宿主需要足够的临时空间。它不改写普通 `pull` 或 `run` 的行为，不提供容器出网。
在开发 Mac 的 VZ NAT 对照环境里，来宾 DNS 正常，直连 Docker Hub 被拒绝，宿主导入路径已实测通过。

如需从 macOS 访问容器服务，在 `-s` 模式下让容器使用 `-p 127.0.0.1:18080:8080` 发布来宾端口，
再在另一终端运行 `./elden-docker "$SOCKET" forward 8080:18080`。访问 `http://127.0.0.1:8080` 即可。
前台进程只在本机回环地址监听，以 Ctrl+C 关闭。起止端只接受端口号，不接受任意主机或公网监听地址。
SSH 服务将目标限制为来宾回环地址，关闭远程转发、Unix socket 转发和交互式 shell。以太网模式关闭全部 SSH 转发。

若要验证 vmnet，单独启动时省略 `-n` 和 `-s`，使用 DHCP 输出的来宾私网 IPv4 代替 `"$SOCKET"`。
不要提交设备路径、地址、受保护的内核与固件、完整日志、ESP、引导文件、来宾磁盘、私钥或更新计划。

## 手动启动工具的构建和布局

平板使用 [tablet-docker.sh](guest/tablet-docker.sh) 作为入口。[spawn-guest.c](guest/spawn-guest.c)
创建独立会话，将输出写入专用日志，避免终端断开影响来宾。这两项只管理用户空间的来宾进程。

```sh
sh -n "$V/guest/tablet-docker.sh"
xcrun clang -std=c11 -D_DARWIN_C_SOURCE -arch arm64 -mmacosx-version-min=15.0 -O2 \
    -Wall -Wextra -Werror "$V/guest/spawn-guest.c" -o "$OUT/spawn-guest"
codesign --force --sign - "$OUT/spawn-guest"
codesign --verify --strict "$OUT/spawn-guest"
```

以下是实机手动部署的 `/Library/EldenDocker` 布局。新版预装将 `account`、`machine/`、`client/`
放到 `instance/` 下，并增加 `bin/elden-init`、`Image` 和无密钥的 `guest.ext4.gz`。
顶层和可执行文件归 root 所有，禁止普通用户写入。
不要设置 setuid。只在首次部署时写入新盘，更新工具时不得覆盖已有磁盘和密钥。

| 相对路径 | 内容与权限 |
|---|---|
| `docker`、`account` | 上述脚本可执行，账户文件只写部署用户的十进制 UID。启动时通过 sudo 提权，其余命令由指定账户执行。 |
| `bin/` | `erhai-virt`、`spawn-guest`、`build_client.py` 输出的 CLI、crane、elden-docker 和许可证。 |
| `machine/` | root 专用，模式 0700。含 Linux `Image`、`docker.img` 和最近一次启动的 `console.log`。 |
| `client/` | 账户专用，模式 0700。含 `id_ed25519`、`known_hosts` 和 `config/`。两份身份文件模式 0600。实际部署时在平板生成新客户端密钥，仅用其公钥制作来宾盘。 |
| `endpoint` | 启动时生成，只记录本次私有套接字的路径。应以套接字是否存在和 `vm-status` 判断运行状态。 |
