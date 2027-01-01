# macOS 宿主经 Gunyah 运行虚拟机：开源进展核对与起步方案（TB322FC / elden）

> 资料核对于 2026-12-29，实机结果更新于 2026-12-30。硬件为联想拯救者 Y700 四代（TB322FC，SM8750，`elden`）。
> 范围：EL2 被原厂 Gunyah 占用时，macOS（XNU at EL1）经 Gunyah 资源管理器（RM）创建/运行子虚拟机，并为后续
> Hypervisor.framework / Virtualization.framework 兼容做前置评估。
> 结构化基线：[`config/virt_research.toml`](../config/virt_research.toml)；
> 复查脚本：[`scripts/check_virt_upstream.py`](../scripts/check_virt_upstream.py)、
> [`scripts/check_virt_port.py`](../scripts/check_virt_port.py)。

## 1. 当前结论

2026-12-29 从 `origin/main` 的 `9c54326` 分出 `feat/elden-docker-virt`。这条分支用板级原生驱动和用户态 VMM，
通过固件 Gunyah 启动 ARM64 Linux，在来宾里运行 Docker Engine。构建、实机只读检查和分级验收见
[配套与验证指南](../tools/EldenVirt/README.md)。这条路径不使用 QEMU，也不会使 Docker Desktop 的虚拟化接口自动可用。

- **为什么原版开不了**。实机 26C62 能加载 Virtualization.framework，但 `VZVirtualMachine.isSupported` 为假，
  `kern.hv_support` 不存在。原版启动器未向 `/chosen` 传入 RM 队列，内核没有 Sm8750Gunyah 服务，也没有原生 VMM。
  `kern.hv_vmm_present=0` 单独不能判定虚拟化能力。见 [Apple 支持判定](https://developer.apple.com/documentation/virtualization/vzvirtualmachine/issupported)
  和 [Docker Desktop 虚拟机管理器](https://docs.docker.com/desktop/features/vmm/)。
- **完成的部分**。已在本分支配套构建实验 EFI、三种 BOOT、原生 VMM 与 Linux 来宾。开发 Mac 已实跑 ARM64 Docker
  容器、并发 I/O 与跨重启卷校验。2026-12-30 真机 `probe` 已验证启动器能把本次开机的 40 字节 RM 描述交给驱动，
  交接版本和中断检查通过，状态为 `handoff-ready`。随后 `rm` 内核确认 Gunyah API，成功取回非零 VMID 并发布 `rm-ready`。
- **真机运行结果**。2026-12-30 在 TB322FC 上先运行 1 核、512 MiB 的只读 Linux，再运行 4 核、2 GiB 的 Docker Engine 29.10.2。
  两次独立启动来宾均能通过私有 vsock 使用官方 hello-world，验证了数据卷持久性、本机 HTTP 端口转发和关机后的资源回收。
  初次启动宿主发生过一次保护复位。长期稳定性、带来宾休眠和来宾直接联网仍未验证。
- **后续复测**。同一台平板安装[全局命令包](../tools/EldenVirt/pkg/README.md)后，新开的终端能查询版本和停机状态。
  随后两次启动 2 GiB 来宾均在 `VM_INIT` 之前失败。第一次 RM 在 `MEM_APPEND` 返回 10，已借内存和 VMID 均已归还。
  第二次只分配到 899 MiB 就无法再取得连续内存块，尚未申请 VMID。旧版 elden Linux 的 `0xA MEM_INVALID`
  出现在 `VM_INIT`，与这次 RM 拒绝发生在不同阶段。现有证据无法确认拒绝原因或证明启动稳定。
- **内存调整**。后续只读诊断记录到另一次启动在 490 / 2048 MiB 耗尽连续块。日志目录只允许管理员读取，
  放宽权限不会解决分配失败。新配套默认按需 1 GiB，保留显式 2 GiB。一次性的 1 GiB 预留默认关闭，不会启动来宾。
  完整 2 MiB 块足够时，1 GiB 最多需要 512 个区间，可在一条 `MEM_LEND` 内描述。碎片化时仍可能需要 `MEM_APPEND`。
  参见[使用与验证边界](../tools/EldenVirt/README.md#内存选择和故障处理)。

### 与 [任务 #41](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/41) 的对应关系

macOS 作为 Primary VM，经驱动与 RM 通信，由原厂 Gunyah 在 EL2 调度同层的 ARM64 Linux Secondary VM。
没有嵌套虚拟化，保持原厂 Gunyah、TZ 和 XBL 不变。

| 提案 | 已有证据与剩余问题 |
|---|---|
| Phase 0 可行性 | 实机支持本次普通 ARM64 来宾所需的 VMID、内存借还和 vCPU 执行。没有枚举全部 RM 权限。Apple 接口差异见第 5 节。 |
| Phase 1 最小验证 | #225 至 #229 覆盖交接、RM、来宾执行、退出与资源回收。#227 曾在创建来宾前保护复位，#231、#232 又出现启动失败，新容量与稳定性仍待验收。 |
| Phase 2 运行环境 | 使用原生 VMM 和 virtio 运行 Linux 与 Docker Engine。未移植 QEMU 或接入 UTM。容器可经 vsock 转发本机端口，来宾直接出网待验。 |
| Phase 3 应用兼容 | Y700 上没有实现 Hypervisor.framework 或 Virtualization.framework 兼容层。开发 Mac 仅用前者测试设备模型。 |

建议分开验收打包后的冷启动、来宾重复启停和异常回收、休眠唤醒、网络以及 Apple API 兼容。
本分支的普通版预装提案属于发行集成，超出 #41 的初步验收范围。当前证据不足以将任务整体标为完成。

## 2. 证据范围

- 下表记录上游快照，各项目的实现与接口范围不代表本分支功能。上游移植基线和输入摘要见结构化配置。
- [实验记录](../config/experiments.jsonl) #223、#224 是 TB322FC 原版只读基线，#225 是真机被动交接实测，#226 是 RM 查询实测。
  #227 首次启动 vm 模式时，CPU 3 曾未退出空闲状态，触发启动守卫复位。当时没有来宾，不能确定触发原因。
  #228 记录同一次恢复开机后的小来宾启动和内存归还，#229 记录 Docker、卷、端口转发和正常停机。
  #230 验证命令安装和终端查找，#231、#232 记录三次启动失败与资源回收。复测期间未更换引导文件、VMM 或来宾配置。
  开发 Mac 上的来宾、合成 RM 回包、真实 ADT 与 ESP 副本测试均单独标注。

## 3. 开源项目最新状态（2026-12-29）

| 项目 | 最新状态 | 可复用什么 | 与 TB322FC 的关系 / 限制 |
|---|---|---|---|
| `yzddmr6/onepluspad-2pro-macos` PR #858 / 设计 #859 / 任务 #500 | PR open、mergeable；5 commits、48 files、+3316/-71；设计 12-27 接受；合入排在 0.17.1 之后；`dev` 尚无 `drivers/soc/virt` | XNU 宿主 Gunyah VM：`boot/darwin` 转交 40 字节 RM 节点、`drivers/soc/virt/Sm8750Gunyah`、`userland/virt/erhai-virt`、`IOUserEthernet` 保留、主机测试 | **首选蓝图**。只验证了 erhai（SM8750）；不含 HVF/VZ、GPU、vsock/9p、macOS/Windows 来宾、暂停迁移；elden 需要移植与 RM 门复测 |
| `TongHuaQWQ/UniXNU-Gunyah` | 12-22 最新：`Gunyah-VK` Vulkan-over-vsock、virtio-gpu 2D、`gunyah-vfkit`、`uke-docker` | `UkeGunyahProbe/Service` kext、`hv-compat/libGunyahHV`、`vz-compat/libGunyahVZ`、`uke-vmm`、`uke-docker`、guest Linux 6.12 配置 | 唯一现成的 HVF/VZ 风格兼容参考；SM7675 专用（SCM `MP_ASSIGN` + 2 GiB pseudo-CMA 的 XNU 补丁）；`hv_vcpu_set_reg` 启动后仅 MMIO 写回可用、无动态 `hv_vm_unmap`、无 `VZMacOSBootLoader`、无暂停/恢复 |
| `TongHuaQWQ/UniXNU-uke-macOS` | 12-28 最新；16 KiB 页原生 macOS；把 `UkeGunyahService` ABI v2（`gunyah-probe=1`，16 KiB 宿主→4 KiB Linux SMP）列为已硬件验证 | 16 KiB 设备仓库与内核集合如何集成 Gunyah VMM | 仅作集成参考；Gunyah 实现仍在 UniXNU-Gunyah |
| `Droid-VM/gunyah-kvm-bridge` | 12-23 初始提交；`gunyah_kvm.ko` 提供 `/dev/kvm` 兼容接口 | vGICv3/timer/PSCI/MSI-MBI/irqfd/ioeventfd/内存热插拔语义表；证明未改 QEMU `-accel kvm`、crosvm 可在 Gunyah 上跑 | 测试过 SM8750 + 6.6 内核；仅 Linux 内核模块，不能直接在 XNU 加载；是后续“类 HVF/KVM 接口”的语义清单与坑表来源 |
| `AnyLaySys/qemu-gunyah` | 12-16 最新；QEMU 10 分支 `-accel gunyah`；Android 用 `/dev/gunyah`，Windows 用 `\\.\Gh` 驱动 | QEMU Gunyah accelerator（MMIO/退出处理、virtio-blk/gpu/net/input/snd 设备模型） | 说明 hypercall 层可在任意 EL1 上下文使用；尚无 macOS 宿主后端。未来“给 QEMU/Android Emulator 写 Gunyah 后端”路线的参照 |
| `Droid-VM/crosvm` + `Droid-VM/edk2-gunyah` | 12-27 最新；`edk2-gunyah` README 把 Lenovo Y700 Gen4（`tb322fc`，SM8750）列为 tested platform | crosvm `--hypervisor gunyah` 与 Gunyah EDK2 固件 | 证明 tb322fc 的 Gunyah 在 Android 厂商栈下可跑来宾；依赖厂商内核/root，不是 macOS 组件 |
| `yzddmr6/GunyahVM` | 11-30 最新；支持设备表只有小米平板 8 Pro、一加平板 2 Pro | Linux 宿主上的 crosvm 调用、来宾内核与 macOS 来宾创建流程 | 对 tb322fc 的 macOS 宿主路线是参考，不是现成方案 |
| `quic/gunyah-resource-manager` / 上游 Linux | RM 公开头文件可查（`MEM_DONATE/LEND/SHARE/APPEND/RECLAIM`、`VM_SET_FIRMWARE_MEM/DEMAND_PAGING/ADDRESS_LAYOUT`）；`torvalds/linux` 仍无 `drivers/virt/gunyah`（12-29 复核） | RM 消息号与结构权威定义 | 上游合入无时间表；本机固件 RM 一代是否与公开参考一致需实测 |

### 3.1 PR #858 / 设计 #859 的要点

- **启动链**：`boot/darwin/ErhaiMemoryFdt.c` 从固件 FDT 的 `/hypervisor` 子节点取 `compatible = "gunyah-resource-manager"` 的
  `reg`（16 字节：tx/rx capability ID）与 `interrupts`（24 字节），共 40 字节；`DarwinLoader.c` 写入 ADT
  `/chosen/gunyah-resource-manager`。kext 从该属性读取。
- **驱动**（`drivers/soc/virt/Gunyah{Abi,Rm,Machine}.cpp`、`Sm8750Gunyah.cpp`、`Sm8750GunyahClient.h`）：
  - HVC：`0xc6008000`（IDENTIFY）、`0xc6008012`（BELL_SEND）、`0xc600801b/1c`（MSGQ_SEND/RECV）、`0xc6008065`（VCPU_RUN）。
  - RM 消息：`MEM_LEND 0x51000012`、`MEM_SHARE 0x51000013`、`MEM_RECLAIM 0x51000015`、`MEM_APPEND 0x51000018`；
    `VM_ALLOC_VMID 0x56000001`、`VM_DEALLOC_VMID 0x02`、`VM_START 0x04`、`VM_STOP 0x05`、`VM_RESET 0x06`、
    `VM_CONFIG_IMAGE 0x09`、`VM_INIT 0x0b`、`VM_GET_HYP_RESOURCES 0x20`、`VM_GET_VMID 0x24`。
  - 来宾内存：`cpm_allocate()` 取连续物理块（2 MiB 优先、最小 64 KiB），不映射进内核；按段 `MEM_LEND` 为一个 memparcel；
    全部 VM 合计不超过物理内存一半。
  - 共享区：单段 4 MiB（`SM8750_GUNYAH_SHARED_LABEL = 0x53484d31`，“SHM1”）`MEM_SHARE` 给来宾；PR 描述提到 RM 拒绝了
    约 1000 段的碎片共享区，因此驱动保留一整块。
  - 启动：`VM_CONFIG_IMAGE`（`auth = 0`，`imageBytes = 0`，带 DTB 偏移/长度）→ `VM_INIT` → `VM_GET_HYP_RESOURCES`
    → `VM_START`；不调用 SCM 改内存归属（erhai 的 Ubuntu 内核同样没开 `CONFIG_GUNYAH_QCOM_PLATFORM`）。
  - vCPU：每个 vCPU 是一个用户线程，在 `VCPU_RUN` 中运行；MMIO 读写/睡眠/下电作为退出事件交给 `erhai-virt`。
  - 中断：RM 队列中断（SPI）与 vCPU 中断都经 `armcpu_spi_attach/distribute` 挂接；vCPU 线程等待前把中断路由到当前 CPU。
  - 电源/空闲：睡眠时屏蔽来宾中断并停用空闲延迟限制；有 vCPU 运行及之后 10 ms 内宿主空闲只进 WFI（复用 `UfsCpuQos` 机制）。
  - 生命周期：仅 root 可打开 user client；进程退出/被杀走与 Linux `_gunyah_vm_put` 相同的 `STOP → RESET → MEM_RECLAIM → DEALLOC_VMID`；
    RM 未归还的内存保持锁定不还给系统。
- **VMM**（`userland/virt/erhai-virt.c` + `Devices.h`、`GuestTree.h`、`Virtio.h`）：virtio-mmio 控制台、磁盘、vmnet 网络；
  16 KiB 页进程适配（共享区按 2 MiB 对齐、经 `IOConnectMapMemory64` 映射）。
- **验证**：4 vCPU / 2 GiB 来宾进 shell；20/20 开关机；10/10 强杀 VMM 后内存可回收；10/10 空闲来宾睡眠唤醒、
  6/6 满载来宾睡眠唤醒；可启动 4 GiB / 6 GiB 来宾；sysbench CPU（5 s）中位数 14754 vs 同机 Ubuntu GunyahVM 15639（约 94%）；
  4 KiB 随机读 19.9k vs 18.3k IOPS；空闲来宾整机电池 1.48 W vs 无来宾 1.45 W；16 KiB 页进程做了简单验证。
- **明确不在范围**：Hypervisor.framework / Virtualization.framework 兼容、macOS/Windows 来宾、GPU、vsock 与目录共享、
  来宾挂起/迁移。PR #859 评论区已有 AndroMeld（`VZVirtualMachine.isSupported == false`）与 Android Emulator
  （`hv_vm_create` → `hv_trap` → `SIGSYS`；`kern.hv_support` 不存在）的实机日志，但维护者尚未开后续 issue。

## 4. TB322FC 的缺口与移植清单

### 4.1 标准配置和实验配置

标准 `boards/elden/modules.toml`、板级补丁及 KNOWN_GOOD 保持不变。
新装入口可从含 `docker` 清单的普通版预编译包派生 `gunyah_vm` 配置。设备记录基于 v1.0.0-elden。
当前开发版使用 v1.1.2-elden 的内核归档，仅完成离线配套验证。[发行说明](../tools/EldenVirt/README.md)列出默认行为和退回选项。
驱动移植源自 PR #858 的 `490580ff`，原始基线是 `4c19514f`（v1.0.0）。当前移植目标是 `7e6ee045`（v1.1.0）。
`stage.py` 在独立目录先应用当前 series 中的 elden 补丁，再应用实验补丁和驱动代码。
默认运行 `check_virt_port.py` 检查标准配置，实验树另传 `--tree` 和 `--strict`。

### 4.2 必须核对的两个 elden 特有门槛

1. **启动器输入**。旧 Linux 记录中，原厂 Android 运行时存在 `/hypervisor`，主线 Linux 的独立 DTB 缺少该节点。
   实验 EFI 只解析引导阶段传入的 FDT。若 probe 报 `no-handoff`，先确认传入的是哪一份 FDT、固件是否已经应用 overlay。
   不使用其他开机周期的 capability ID。当前未引入额外的固件调用。
2. **RM 与内存归属**。先验证只查询 VMID 的阶段，再验证 `MEM_LEND`、`MEM_SHARE`、`VM_CONFIG_IMAGE`、
   `VM_INIT` 和 `VM_START`。若明确拒绝，记录请求号、错误码与回收结果。若回包丢失，驱动会封锁后续请求，
   避免把所有权未明的物理页重新交给 XNU。当前没有启用额外的 SCM 归属变更。

### 4.3 板级移植落点

| 组件 | 本分支处理 |
|---|---|
| DarwinLoader 与 ErhaiMemoryFdt | 转交 40 字节 RM 队列描述和独立的配套版本标记，保留板级启动菜单与 Android 复位检查 |
| Sm8750Gunyah | 区分 probe、RM 与 VM，验证中断、API、内存尺寸、桌面 XNU 的方法表和实际 HVC 指令 |
| erhai-virt | 使用现有 IOKit 设备，验证就绪状态和配套版本，支持独占磁盘、控制台、vmnet 或私有 vsock |
| 驱动构建 | 同时更新实验模块清单和显式构建列表，复用 IOUserEthernet，不变更标准发布模块 |
| 主机验证 | ABI、RM 拒绝及超时、FDT、virtio、真实内核集合、EFI 与 FAT 副本、Swift 发布及回退 |
| 来宾 | Linux 6.1.196、Alpine ARM64、Docker Engine、受限 SSH 命令和私有客户端 |

## 5. Hypervisor.framework / Virtualization.framework 兼容评估

- **为什么不在第一阶段**：`hv_vm_create`/`hv_vcpu_run` 是 XNU 自己控制 EL2/stage-2/vGIC 的 API；Gunyah Proxy-VM 启动后
  vCPU 上下文固定，仅支持 MMIO 写回；没有 `hv_gic_*` 那套内核内 GICv3。先让 Gunyah VM 底座稳定，才有东西可兼容。
- **现有资产边界**：
  - `libGunyahHV`：仅有 `hv_vm_create`、`hv_vm_map/unmap`、`hv_vcpu_create/run`、X0/X1/PC 寄存器读写和 MMIO 退出；
    不是完整 HVF，也未验证过 QEMU/UTM。
  - `libGunyahVZ`：进程内 ObjC 翻译层，覆盖 `VZVirtualMachine`、`VZVirtualMachineConfiguration`、`VZLinuxBootLoader`、
    virtio 块/网络/文件系统/控制台/socket/图形、delegate 等子集；不支持 `VZMacOSBootLoader`、暂停/恢复；不是系统
    `Virtualization.framework` 的替代品，闭源应用注入仍需额外工作。
  - `Droid-VM/gunyah-kvm-bridge`：完整的 KVM ioctl 语义清单与可运行实现（Linux），可当“HVF 需要哪些语义”的对照表。
  - Apple 的 VZ 还涉及系统支持判定和虚拟机 XPC 服务。这里不替换系统框架，不向应用注入兼容层。

## 6. 验收顺序

1. 完成[配套与验证指南](../tools/EldenVirt/README.md)里的离线校验。在主机验证日志和真机证据之间保持区分。
2. 真机写入必须经过使用者确认，备份、分区与电量要求见仓库安全规则。依次验证 `handoff-ready`、`rm-ready`、
   `vm-enabled`。不同阶段分别确认，每次用新读回的 ESP 制作下一份计划。
3. 验证本次启动会话和看门狗状态，见 `check_virt_live.py --require-healthy`。按授权范围先运行
   1 vCPU / 512 MiB 只读来宾，确认 PID 1、正常退出、两个内存区回收和 VMID 释放。
4. 通过后先用 4 vCPU / 1 GiB 和专用来宾磁盘测试 Docker、容器和持久卷，正常退出后再测 2 GiB 和可选预留。单次成功只算功能验证，
   后续还需多次开关机、异常退出和睡眠唤醒测试。

## 7. 复跑与维护

```bash
# 离线校验基线文件
python3 scripts/check_virt_upstream.py --offline

# 联网核对上游最新状态（需要 gh 已登录或 GITHUB_TOKEN）
python3 scripts/check_virt_upstream.py

# 有变化时退出码 1，便于 CI 或人工巡检
python3 scripts/check_virt_upstream.py --strict

# 检查本仓（补丁模式）或完整源码树（--tree）还缺哪些移植落点
python3 scripts/check_virt_port.py
python3 scripts/check_virt_port.py --tree /path/to/elden-source-tree --strict

# 脚本自测
python3 -m unittest discover -s tests -p 'test_virt_research.py'
```

改动上游基线时只更新 `config/virt_research.toml` 中的 `watch` 项与本文件的日期；每次设备验证按仓库门禁追加
`config/experiments.jsonl`。复跑脚本只读 GitHub API，不会修改任何仓库。

## 8. 参考链接

- PR #858：<https://github.com/yzddmr6/onepluspad-2pro-macos/pull/858>
- 设计 #859：<https://github.com/yzddmr6/onepluspad-2pro-macos/issues/859>
- 任务 #500：<https://github.com/yzddmr6/onepluspad-2pro-macos/issues/500>
- UniXNU-Gunyah：<https://github.com/TongHuaQWQ/UniXNU-Gunyah>
- UniXNU-uke-macOS：<https://github.com/TongHuaQWQ/UniXNU-uke-macOS>
- gunyah-kvm-bridge：<https://github.com/Droid-VM/gunyah-kvm-bridge>
- qemu-gunyah：<https://github.com/AnyLaySys/qemu-gunyah>
- edk2-gunyah：<https://github.com/Droid-VM/edk2-gunyah>
- crosvm（DroidVM）：<https://github.com/Droid-VM/crosvm>
- GunyahVM：<https://github.com/yzddmr6/GunyahVM>
- Gunyah resource manager：<https://github.com/quic/gunyah-resource-manager>
- 本仓 elden-linux 对照：<https://github.com/xiaquwan1001/lenovo-legion-y700-gen4-tb322fc-elden-linux>
