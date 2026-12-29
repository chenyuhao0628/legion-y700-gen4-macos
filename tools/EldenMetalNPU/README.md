<!-- SPDX-License-Identifier: BSD-2-Clause-Patent -->
# Y700 Gen 4 的 TurnipMetal 统一计算实验

本目录适配 `main` 分支中 v1.0.0-elden 使用的独立 TurnipMetal 源码。一加基线仍为 `4c19514fc7847b5dd0d81e6828c0347e28923fb3`。应用 [Elden 板级补丁](../../patches/v1.0.0-elden/01-board-and-pins.patch) 后，`pins/turnipmetal.lock.toml` 与一加 v1.0.1 一致，固定 [TurnipMetal](https://github.com/yzddmr6/TurnipMetal/tree/20f51840c8c2849e208c6e60def9065c5ec51d14) 的 `20f51840c8c2849e208c6e60def9065c5ec51d14`，Mesa 为 `410402205e4a54f6b596f30afbfa48903b2a574b`。常规诊断构建只在单个进程中加载。发布版通过独立出包命令同时更新内核与系统驱动，保留默认板级补丁和应用二进制。

## 随 v1 发布的实验开关

安装配套启动镜像和 Toolkit 的 `status` 组件后，在 EldenStatus 功耗模式下方切换 **NPU 加速（实验性）**。系统重启或服务重新启动后默认关闭，退出菜单栏应用不会更改服务状态。旧内核、旧驱动或传感器未就绪时不可开启。NPU 路由可以在线切换，无需注销或重启系统。应用若在启动时按设备能力选择内核，需要在开启后重新打开，才能选择新路径。

* 发布内核自动启动传感器，不依赖状态栏或控制服务。只在开启时分配计算缓冲区并加载设备自带的工厂固件。首次成功开启后，内核保留已隔离的映射和 DSP 会话直到重启。关闭会撤下计算入口，排空队列、清零缓冲区并释放租约。它不强制断电或回收全部常驻内存。
* [服务](runtime/npud.cpp) 仅接受本机管理员进程（UID 0）或当前前台用户，先验证固件、队列和已知矩阵结果，再接收有界计算请求。状态中心显示成功完成的应用请求数，含资格检查，不计启用自检。超时或失败时保留完整 GPU 路径。硬件初始化失败后，单次启动保护可能要求重启后才能再次尝试。
* 默认使用原生家族。仅在开关开启期间创建、线程组上限至少为 1024 的设备才报告 Apple4 至 Apple7。设备存续期间保持家族不变，关闭后停止 NPU 分工。已经选择的向量内核继续在 GPU 执行。该选项会影响同一时段打开的其他应用。Metal 家族查询也涵盖图形能力，本实验只验证部分计算路径，不能据此宣称符合 Apple7 的全部规范。
* [AIR 编译器补丁](runtime/compiler.patch) 在普通计算内核中将未定义的值具体化为零，保留 poison 和指针处理，避免未定义值经 SIMD 组运算传播。半精度矩阵点积内部使用 FP32，按指令声明的类型返回。浮点计算内核在跨线程交换前选取同一行公用的分量，16×16 路径展开一次浮点输入，保留乘加顺序和打包整数路径。验证这项优化要同时更换匹配的 AIR 插件和编译缓存标识，单独更换隔离驱动无法生效。TurnipMetal 已有线程组异步复制、矩阵乘加和归约的降级实现。MPS 自行选择着色器。驱动没有应用名、模型、函数名或特定矩阵大小白名单。
* 支持单平面分块、批量平面和相邻网格输入复用。驱动将每个进程的 16 MiB [共享区](runtime/SharedArena.h) 包装成 Metal 缓冲区。服务验证共享对象后，由[内核](native/ArenaBinding.inc)固定物理页并映射到 DSP 数据窗口。队列空闲时才能换页，切换前清除旧映射并刷新该上下文的 TLB。GPU 写入的面板和 DSP 读写的是同一组页，套接字只传控制信息。释放时数据窗口取消映射，不再预留第二块 16 MiB 的内核面板。绑定失败时由 GPU 完成原网格。矩阵打包、布局转换和结果写回仍消耗内存带宽。保留的旧诊断协议允许显式传输数据，不用于系统 Metal 分工。
* [权重缓存](runtime/Layers.inc)保留原先的连续复用，也能跨提交保留多个交替使用的权重。限同一进程、连接和 Metal 资源的单深度块、一至两个槽。键还包含起始地址、行数、行跨度、深度和格式。先观察，隔层再次出现时才保存，最多 64 个候选，源字节和重排结果合计上限 16 MiB。激活转换栅栏完成后精确比对源字节。写入、别名变更、资源释放、连接变化和内存压力均会阻止旧值复用。路径保留 CPU 复查与预排布结果恢复成本，按实测亏损暂停。可运行 `gridprobe --reuse` 或 `graphprobe`。
* [调度器](runtime/Graph.h)在一次提交的可见范围内为直接计算建立读写依赖。使用同一串行编码器的资源区间，考虑部分别名和读写、写读、写写冲突。可越过依赖于当前投影的消费者提前提交其他独立 GPU 工作。依赖链只有在所有需要移动的前驱都归属同一 GPU 前缀时才能整体提前，按原序提交。直接网格复用原命令缓冲区。只有所有活动绑定都能确定范围的共享数组才参与移动。跨录制、间接资源、事件、纹理或无法判断依赖时停止移动。受限于向前最多检查 4096 个网格。失败时重算当前算子，不重复已发出的独立节点。
* 同一批里，驱动把各槽的准备命令合并提交一次。GPU 前缀与独立算子共用一次提交，可与 DSP 并行。所有槽返回后，各列的写回再合并提交一次。存在缓存校验、首次完整核验或回退时，提交数会变化。可在 GPU 完成的独立投影只有在实测整网格耗时能放进剩余并行时间时才提前运行。多批平面用 GPU 屏障隔开上一批写回和下一批准备，两者共用一次提交。小范围校验的 GPU 时间单独计入分工成本。
* 可在纯 GPU、按列分工与完整 HMX 输出之间选择。优先考虑实际 GPU 和 DSP 耗时、队列占用、格式转换及同步。首次完整核验保留 GPU 结果。整算子采纳时，GPU 仍重复计算一个校验组，最终所有输出来自 HMX。普通归约、归一化、直接卷积、深度卷积、Softmax、注意力的非矩阵部分及图像滤波可参与 GPU 调度，保留应用的原始着色器。
* HVX 的 Q8 点积按相邻的两个 32 行分组共享激活广播，奇数个分组时单独处理尾组。已有足够 VTCM 时才暂存激活块，权重仍直接从共享页读取。选择路径时包含准备、服务、GPU 前缀、同步、写回和校验，冷态亏损不能靠一次热态结果覆盖。发布构建会跳过计算本身已经比 GPU 慢的二次试算。带追踪的隔离构建会记录这次热态试算。
* [传输协议](runtime/Wave.h) 每波最多四槽。共享页模式下，驱动先校验整批描述符，一起发送请求头和各槽描述符。服务仍能按原协议逐槽接收并提交给常驻队列。非共享模式保持描述符和载荷交替传输。服务按固定布局计算长度，拒绝普通文件、不同用户的共享区、非法槽位及跨连接复用。中断时排空已提交的槽并保留 GPU 重算路径。停用后已分配的进程私有 Metal 缓冲区可保留至进程退出。关闭状态下服务阻塞等待命令或退出信号。计算期间申请防空闲睡眠，空闲约两秒后随租约释放，不影响手动睡眠。
* 关闭时已录制的候选任务仍能提交原始 GPU 网格。切换不会撤销已经执行完的计算。用户切换、睡眠唤醒、不同固件布局及长时间混合负载需要各自验证。

[v1 实机记录](HARDWARE.md)包含开关计数、回退检查及原版 llama.cpp 对照结果。可在装有 Swift 工具链的前台用户桌面运行 `bash tools/EldenStatus/test_npu_switch.sh`，通过 AppKit 操作开关两轮。测试要求初始状态为关闭，退出时请求关闭。

### 出包与回归

在仓库根目录执行。使用与上面固定版本相符的原始 v1 预编译目录、上游源码、TurnipMetal、Mesa 头文件及 arm64e 后端。另需 IOHIDFamily 提交 `777ccd9698845aadf711e32d843c8c9b777431d9`、macOS 26.5 内核头、macOS 27 SDK、支持 Hexagon V79 的 LLVM 和 lld。目标目录必须是新路径。

请用新版 TurnipMetal 的 `tools/metal_backend.py` 从同一份打过补丁的 Mesa 源码重建 `libadreno.a` 和 `libturnip.a`。Mesa 基线提交未变，但新增的 0057 至 0059 号补丁需要重新编译才能生效。

编译器还需要以下两项本机构建输入。

* `TURNIP_COMPILER` 是上游 `tools/metal_backend.py` 生成的编译器目录，包括 arm64e 的 `libturnip.a` 和 `flags`。保留生成的 Mesa 头文件及 `flags` 所列的可用路径。
* `LLVM_ROOT` 对应 TurnipMetal 的 `pins/metal-compiler.lock.toml` 所固定的 LLVM 21.1.8。按上游 `tools/metal_compiler.py` 的 LLVM 配置生成 arm64e 静态库，保留 `llvm/include`、`build/include` 和 `build/lib`。在 macOS 上交叉编译时还要给 CMake 指定 `-DCMAKE_OSX_ARCHITECTURES=arm64e`，使用可在构建机运行的 TableGen。

[构建器](runtime/air.py) 核对编译器源码、ABI 头和 LLVM 版本，在临时副本上应用补丁，链接并签名插件，以签名后的插件和 ABI 头重新生成着色器缓存标识。第三方静态库和头文件须来自同一可信构建。

```bash
python3 -B scripts/builder/elden-pack-prebuilt.py pack-npu \
  --base "$PREBUILT" --repo "$UPSTREAM" --turnip "$TURNIP" --hid "$HID" \
  --vulkan "$MESA_INCLUDE" --backend "$ADRENO" \
  --compiler-backend "$TURNIP_COMPILER" --llvm "$LLVM_ROOT" --dist "$DIST"
bash scripts/package_toolkit_release.sh --npu --out "$DIST"
python3 -B scripts/builder/elden-pack-prebuilt.py verify --dist "$DIST"
```

把同一目录中的三份预编译归档、清单、校验文件和 Toolkit 一起交付。内核和 Metal 驱动随本机组装的 BOOT.BIN 更新，状态中心和服务随 Toolkit 安装。保持同版编译器和 ABI，按 v1 流程用本机固件、传感器包和原系统盘组装，执行发布校验并保留回滚镜像。使用 12 GB 机型原有的显存预留值。仅给旧系统更新 Toolkit 不会安装新内核。

在平板解压 Toolkit 后运行 `bash tools/install_elden_toolkit.sh --install status`。回归时从关闭状态开始，在同版系统上执行以下命令。测试复用同一个 Metal 设备和进程，轮流切换两次，检查每个输出元素、后续 GPU 消费者、启动时间和累计任务数。

```bash
bash tools/EldenMetalNPU/runtime/build.sh
bash tools/EldenMetalNPU/runtime/check-switch.sh tools/EldenMetalNPU/build
bash tools/EldenMetalNPU/runtime/check-native.sh tools/EldenMetalNPU/build
tools/EldenMetalNPU/build/simdprobe
tools/EldenMetalNPU/build/simdprobe --scalar
tools/EldenMetalNPU/build/planeprobe
```

[原生计算测试](runtime/SimdProbe.mm) 使用普通 Metal 设备和并发编码器。它测试转置读取、FP16 输入与 FP32 累加、四个 SIMD 组内的独立归约和逐元素网格。可分别在关闭和开启时运行，对照输出及状态中心请求增量。测试无需应用选择器或环境变量。

[MPS 布局测试](runtime/MPSLayouts.mm) 覆盖两种精度、非整齐的行列数、填充步长、转置和非零 β。在关闭和开启状态分别运行 `mpslayouts 0`、`mpslayouts 1`，校验家族查询和全部输出。用 `printf D | nc -U -w 2 /var/run/elden-npu-control-v1.sock` 查询服务的直连、旧协议中转、切换、拒绝及活动绑定计数。计数按服务进程累计，不能直接等同于最终采纳次数。

## 系统驱动与隔离实验的适配范围

[GPU 耗时分析与复测](GPU_DIAGNOSIS.md)拆分了历史去噪的队列空档、GPU 忙碌及矩阵吞吐，并记录保留 Apple7 的浮点矩阵展开、二维复制、内核带宽请求及两份签名插件的离线对照。

* [驱动补丁](runtime/v1.patch) 按 v1 的 `StageArguments::Rest` 写入参数表，处理 imageblock 的共享内存边界。遇到动态步长、tile、间接区域、间接资源或在提交时遇到回调、等待、信号、显示表面，会保留原始矩阵网格。普通非 NPU 包和参考包只使用 [SDK 声明适配](runtime/sdk.patch)。
* [原生网格](runtime/NativeGrid.h) 接受直接二维分派及无动态线程组内存的任务。除带步长的布局外，支持三个内联 32 位范围（行数、列数、内积长度）和三个大小精确的缓冲区（按行存储的权重、输入、输出）。按列截取时要求完整线程组。并发编码器的分工在向后续任务发布结果前完成同步。
* 单个默认逻辑设备。以可验证的缓冲区布局、步长、绑定权限和网格范围筛选候选。支持 FP16 或分块 Q8 的矩阵乘、FP16 权重批量乘与广播、向量点积与归约、能写作矩阵乘的展开卷积。任意着色器的计算语义不能由参数布局证明。首次比对全部候选输出，随后比对重叠区域和检查有限值，失败时恢复完整 GPU 计算。重叠校验不能发现所有非重叠区域的语义变化。
* [队列](runtime/Queue.inc) 以四个 4 MiB 槽提交有效的 32×32 数据块，分别测量 GPU、DSP、转换、排队与等待。相邻网格须同编码器、输入相同、无写入冲突且持有连续的队列使用权才复用转换结果。后续写回依赖 GPU 队列顺序。批量乘按独立输出平面分工，每波最多四个平面。系统分工共享物理页后仍有格式转换、片上存储搬运、缓存维护和同步成本。
* [向量路径](runtime/Vector.inc) 在第一次运行时保留原网格结果，校验替代归约的全部输出和时间戳。只有结果有限、有变化、误差合格且实测节省超过 10% 才在该流水线使用。隔离诊断构建仅在 `ELDEN_VECTOR_AUDIT=1` 时额外测 HMX，保留 GPU 原结果。该开关只能用于诊断。没有按应用名、模型名、函数名或固定矩阵清单选择路径。

### 原生框架与大图内存

[离线验证记录](OFFLINE.md)列出编译器指令统计、流式计划、Mac 数值和完整出图对照，以及待在平板上验证的指标。

同一个 Metal 设备还识别 [NDArray 的紧密 FP16 投影](runtime/NativeGrid.h)。以实际活动的读写掩码、常量来源、形状、转置与行跨度、缩放、网格及无别名的精确资源范围作为准入条件。当前实测覆盖 macOS 27.3 的一种绑定方式。其他框架版本、填充、广播、未知常量和不透明融合可能走原 GPU。应用仍通过 Core ML、MPSGraph 或 Metal 提交。系统不会将这个设备显示为 Apple Neural Engine。

串行编码器上的紧密 FP16 矩阵可按[流式计划](runtime/Stream.h)循环使用四个共享槽。每个面板至多 512 行、1024 列、内积长度 1024。一次直接分派最多为后缀安排 256 个面板，更多行保留在 GPU。若一组 512 行就超过此预算，或不满足整组边界、对齐和跨度要求，则保留原网格。完整矩阵不必同时装入共享区。

* 内积不超过四个槽时，同组列遍历多个行块复用权重。相邻列组反向遍历行块，边界激活可直接复用。更长的内积逐块按原次序累加，只增加一个按需分配的 2 MiB GPU 私有 FP32 面板。中间结果不发布。
* [队列执行](runtime/BandQueue.inc)把上次写回和下次准备合并提交，等栅栏完成才循环使用槽。仅首波与 GPU 前缀重叠。调度器按实测前缀、服务、转换、栅栏及队列负载选择行数，不以短校验前缀外推整网格速度。收益不足时保留 GPU，定期重试。
* 常规行块、多列组和跨波累加分别进行首次全量比对，保留 GPU 结果。通过后 GPU 计算前缀和额外 64 行，每个列块检查非有限值并用原始输入独立复算 8×8 结果。异常时停用对应路径，已写回的部分由原网格完整重算。

[独立 MPSGraph 程序](runtime/ArrayProbe.mm)仅使用公共 API，变化输入并逐元素检查。隔离构建可用 `driver.py --compare-npu ROOT OUT VULKAN BACKEND`。只在该测试构建中，用 `TEST_GPU_ONLY=1` 保持 SIMD 能力相同并禁止分工。设备加载器同时覆盖默认设备与枚举入口。发布构建不读取这一环境变量。

大模型的内存占用还包括 Core ML 预先创建的图、常量和临时堆。底层 Metal 调度器无法释放上层仍拥有的堆。另提供显式选择的[离线分段器](runtime/mil_stages.py)。它只接受来自可信来源的、单一静态入口的 ios17 文本 MIL 子集，要求原始的 `weights/weight.bin` 和匹配的 Xcode 编译器、Python 3.11+、coremltools 的 protobuf 定义。转换前保留源包，在新目录生成同名测试副本。当前不支持动态形状、控制流、任意扩展常量格式或模型状态。

```sh
python3 runtime/mil_stages.py --budget-mib 450 prepared source/*.mlmodelc
python3 runtime/mil_stages.py --budget-mib 450 --pointwise projected source/*.mlmodelc
python3 runtime/mil_stages.py --budget-mib 450 --pointwise --mapped-weights all mapped source/*.mlmodelc
python3 runtime/mil_stages.py --budget-mib 450 --pointwise --live-workspace --mapped-weights all live source/*.mlmodelc
python3 runtime/mil_stages.py --budget-mib 450 --pointwise --live-workspace --streaming-projections --attention-matmul --mapped-weights all streamed source/blocks/*.mlmodelc
python3 runtime/mil_stages.py --budget-mib 450 --spatial-norm compact source/encoder.mlmodelc
python3 runtime/mil_stages.py --budget-mib 450 --query-tiles tiled source/decoder.mlmodelc
```

默认只指定需要分段的程序。预算针对解压后的常量，允许单个操作跨越目标，实际峰值还取决于临时张量。分段器在新目录生成同名外层 Core ML 流水线和共同的 `stages` 目录。默认每个原始权重文件只保留一个副本，分段图通过相对符号链接引用它。运行期间须保持这份目录不可变。

* `--dense-weights` 使用 [FP16 调色板展开器](runtime/palette.py) 离线展开静态标量查找表，每段保存独立的权重文件。要求 NumPy 和 coremltools 的 MIL 存储读写模块。支持每索引 1、2、4、6、8 位，按原始二进制位保留半精度值。遇到未知文件常量、索引长度或形状不匹配时终止转换。展开会增加磁盘占用，#177 的 12 段共约 4.8 GiB。
* `--mapped-weights` 隐含上述展开。分段器把超过 16,384 个元素且只有允许的只读用途的 FP16 常量变为段内输入。三个选项均覆盖卷积滤波器。`filters` 保留矩阵常量，`shared` 额外映射左操作数相同且右操作数不同的一组投影，`all` 扩展至所有符合条件的矩阵右操作数。转换器校验权重头和范围。加载器按 `external.json` 建立只读映射并将其生命周期绑定到数组。外层输入输出保持不变。框架仍可另行复制和重排，映射不保证 DSP 参与。仅对新生成、可信且不可变的目录启用。
* 可选的 [1×1 卷积转换](runtime/pointwise.py) 只处理静态 FP16、单组、单位步长和膨胀、无有效填充的卷积。把图像位置展平成行，权重按输出通道排布，一次矩阵乘之后按通道加偏置。恢复原布局和输出名，保留后续激活。相邻分支可共用输入转置。单一消费者的调色板权重可直接去掉两个单位卷积轴，索引和表内容不变。其他权重保留原始描述。
* 转换按工作量、估计的算术强度、共享队列容量和每段 64 MiB 的输入重排与矩阵输出预算筛选。预算不包含编译器内部临时堆。超出范围的计算保留原卷积。生成矩阵乘后，Core ML 仍可选择不同的内核。先按实测代价筛选，再为选中的运算切分命令缓冲区。静态转换数、`ARRAY` 匹配及计划槽数、`SLOT` 回执与 `ALLOC` 采纳数分别统计。
* `--live-workspace` 与 `--pointwise` 配合使用，按原图中最后一个消费者的位置释放重排和矩阵输出所占的预算。跨视图传递存活期，未知操作保守处理，段输出保留到末尾。共享输入只计入一次。此选项改变可转换的候选数量，实际调度仍须通过驱动的布局、别名、收益及精度检查。默认保持逐段累计预算。
* `--streaming-projections` 与 `--pointwise --live-workspace` 同用。超出单波容量的投影仍只生成一次矩阵乘，行、列及内积分块留给驱动。按 512 行、1024 列、1024 个内积元素计算，一个后缀至多 256 个面板，至少要能容纳一个完整行块。过短的行尾或列尾、越界的字节范围及超出原布局预算的矩阵保留卷积。不会把重叠的空间卷积展开为大补丁矩阵。
* `--attention-matmul` 识别[两次收缩组成的闭合链](runtime/attention.py)。仅在静态 FP16 的两个输入具有相同批次、共享单例轴、缩放为标量且中间结果不外露时生效。通过视图移除单例轴，用两个批量矩阵乘连接原有缩放和完整 softmax，逐头消费分数。输入或输出通道布局不明、掩码或多用户中间结果均保留原运算。批量矩阵乘是否可由 DSP 执行仍须单独验证。
* `--query-tiles` 对已有的 FP32 `softmax(Q Kᵀ) V` 沿查询行切分，键和值共用，尾块单独处理。要求静态三维或四维、无广播、无掩码、完整末轴归约、无外露中间结果。FP16 的原生路径可能随行数改变归约精度，保持原图。每个分数张量至多 64 MiB，每段总计最多 16 个查询块。另限制切片和拼接的额外布局空间。编译器仍可并行执行或保留临时堆，单张量限制不代表实际峰值。只有一个阶段时，匹配的注意力转换可直接生成原生模型副本，须使用原始权重。
* `--spatial-norm` 可独立使用。[归一化转换](runtime/spatial_norm.py) 识别 FP32 张量的减均值、平方求均值、加正标量、开方和除法。两次归约必须覆盖批次和通道以外的所有轴，保留维度，且中间结果没有其他读者。以等元素量的视图将空间维合并到四维，保留原 epsilon，调用原生 `instance_norm` 后恢复形状。未匹配的链保持不变，整个程序无匹配时终止转换。若只需一段，直接输出原生模型，不用加载分段库，也不支持混用权重展开或映射。归约次序可能影响舍入，需对比数值和内存峰值。编译器仍自行决定临时堆大小。
* 私有激活只允许从独立、存活且完整覆盖输入的 GPU 缓冲区读取，CPU 不解引用私有地址。驱动校验完整资源跨度和末行工作组边界后，长矩阵由 GPU 计算前段，HMX 候选按 512 行分块处理后缀。两边重叠 64 行，写回时保留这些 GPU 值并核对误差。其余行同时检查有限性，另有独立小块复算。首次审计保留完整 GPU 输出。预计转换、排队和同步开销抵消收益时回到 GPU。可运行 `bash runtime/check.sh --metal` 检查分界、损坏校验和末行保护，该检查使用人工生成的面板。
* [分段加载器](runtime/StageModel.mm) 独占借出模型，复制跨段输出，异步预加载紧邻的后继。空闲模型按载入耗时与空间成本保留，空闲预算取物理内存的 1/7，至多 1536 MiB。另一个预加载槽最多占该预算的一半，且不超过 512 MiB。后台加载与当前段预测重叠，预加载先按权重字节预留，首次执行后再按实际增量计费。进程驻留、物理占用、GPU 锁页和系统内存压力限制准入。压力警告会清空空闲项并丢弃在途预加载。退出流水线时释放对应条目。使用 `ELDEN_STAGE_COLD=1` 关闭进程内复用和预加载，系统编译缓存仍可命中。
* 仅隔离对照构建尝试通过 GPU 读取带少量尾部空间的单平面 IOSurface 矩阵权重，同时允许权重与可验证的 GPU 私有输入配对。输入和权重的设备地址、输出地址与有效范围必须逐一匹配且互不重叠。实测见 [硬件记录](HARDWARE.md)。正式构建在没有可验证的共享权重时保留原 GPU 调度。只使用预加载不等于可以跨步保留所有已编译子模型。
* `STAGE` 的 `hit` 取 0、1、2，分别表示按需加载、复用和预加载。预测临时对象释放后记录驻留成本、预算及准入原因 `admission`。等待、同步加载、预测、复制、释放均以微秒记录，编译可能计入加载或首次预测。后台预加载与执行可能重叠，不能重复累加。可用的 `GPU` 记录来自全系统 busy 计数和时钟档位驻留，不能单独归属于当前进程。

在测试副本中保留其余输入资产和原有可执行文件，在同一个测试进程中加载 `stage.dylib` 并将 `ELDEN_STAGE_DIRECTORY` 指向 `stages` 的绝对路径。库只在提供上述自定义模型声明的流水线中使用，不修改全局 MLModel 方法。外层负责生命周期，内层使用 CPU 与 GPU 配置，经 Metal 进入同一设备的分工判定。不要在整机全局设置注入变量。未发现支持的绑定或未通过校验时按 GPU 执行。完整的测试范围与风险见[硬件档案](HARDWARE.md)。

### 分块量化矩阵向量乘

系统驱动在开关开启时，先校验原始网格与 GPU 归约。如果 GPU 归约通过，首次校准还能试算满足共享区容量和对齐条件的 Q8 投影。调度只读取布局、访问范围、精度和耗时，不读取应用或模型名称。

* [GPU 准备](runtime/VectorGPU.inc) 将每 32 行的量化字节和块缩放因子转置到共享页，保留每个权重 8 位。[HVX](native/VectorDSP.inc) 直接对有符号字节执行整数点积。每 32 个输入用共同的二进制缩放因子表示，分成三个有符号字节平面。GPU 在写回时合成三组整数部分和并应用输入和权重的缩放因子，用 FP32 累加，不生成整块 FP16 权重。分块量化输入可能引入舍入误差。深度不超过一个 HMX 面板时，也计时原有 FP16 分块路径。两者均要支付准备及写回成本。
* [调度](runtime/VectorQueue.inc) 先保留完整 GPU 结果，校验候选区域的全部元素。准备完成后，GPU 计算前段并与 DSP 尾段重叠 32 行。只对已测过的深度和输出行数启用耗时低于 GPU 基准 90% 的候选。后续按实际耗时更新，检查重叠行及尾段有限性。精度失败、队列忙或连接中断时保留完整 GPU 网格。未命中的形状继续使用 GPU。校准采用 GPU 时间戳对比分工的主机墙钟时间，后者包括提交与等待。
* 在安静的平板上执行 `printf V | nc -U -w 2 /var/run/elden-npu-control-v1.sock`，在服务持续运行时比较测试前后的计数差。两行的 `calls`、`dsp_us`、`cache_us` 来自队列完成记录，HMX 包含普通矩阵任务。其余数据由客户端上报，只统计向量候选。`reports` 包括校准，`invalid` 是误差超限或数值无效，`adopted` 仅统计实际使用结果的网格。`gpu`、`prepare`、`service`、`store` 和 `total` 为累计微秒数。服务阶段与 GPU 前段重叠，含等待，不应与 DSP 时间相加。`peak_ppm` 为进程启动以来的最大相对均方根误差，单位为百万分之一。用 `printf D` 查询同一套接字可区分共享页和暂存传输。

## 信号处理器与内核

本目录还包含内核、DSP 模块和用户态服务的源码。它们是可选的诊断构建，默认的八个板级补丁和启动配置保持原样。上游 CDSP 代码依赖、许可与版本见 [NOTICE](../../NOTICE)。[硬件档案](HARDWARE.md) 汇总 v0.17 下的实验及负结果。v1 发布版使用独立的配套打包和验证流程。

| 组件 | 职责 |
| --- | --- |
| [内存布局检查](../../scripts/check_cdsp_layout.py)、[传感器窗口](native/SensorWindow.h) | 按固件段的内存跨度检查重叠，分别管理传感器 IOVA 和 CDSP 物理保留区 |
| [内核入口](native/SensorClient.inc)、[硬件调用](native/CdspProbe.cpp) | 受限客户端、传感器延迟启用、固定方法、退出及错误处理 |
| [进程与模块](native/UserPd.h)、[传输](native/UserTransport.inc) | 核对本机工厂 shell 摘要，限定文件服务、映射权限与 FastRPC 请求 |
| [共享页](native/DmaBuffer.inc)、[生产者](native/ResidentQueue.inc)、[消费者](native/QueueDSP.inc) | 管理四槽共享区、序号、有效块、缓存一致性与结束排空 |
| [HVX 运算](native/mix.c)、[矩阵内核](native/matrix.c)、[HMX 指令](native/hmx.S) | 向量混合、滤波和半精度矩阵分块 |
| [矩阵服务](runtime/broker.cpp)、[Metal 传输](runtime/Hybrid.inc)、[Core ML 自定义层](runtime/CustomLayer.inc) | 固定协议的本地服务、普通应用测试、同步 DMA 对照和验证 |

### 从干净的 v1 源码生成队列实验

从本目录执行。上游目录应是未打板级补丁的原始 Git 检出，提交必须为 `4c19514fc7847b5dd0d81e6828c0347e28923fb3`。默认使用本仓库的 [协议与 SCM 补丁](native/cdsp-support.patch) 和 [硬件辅助代码](native/CdspHardware.inc)，不需要下载单独的 PR。两者来自 [snwct 的 #510](https://github.com/yzddmr6/onepluspad-2pro-macos/pull/510) 固定版本，保留了本机所需部分，增加映射检查和错误清理。使用 Python 3.11 以上、支持 V79 的 LLVM 与 ld.lld，可分别通过 `LLVM_BIN` 和 `HEXAGON_LD` 指定。

```sh
python3 -B native/stage.py "$UPSTREAM" "$OUT/queue" --queue
bash native/check.sh "$OUT/queue"
bash native/check-arm64e.sh "$OUT/queue"
bash build.sh "$OUT/queue"
bash runtime/check.sh
bash runtime/build.sh
```

如需核对来源，可将原始差异文件作为额外的位置参数插入源目录与新输出目录之间。脚本只接受提交 `53c686a6b673e1479d9b1296edbf9a1bf57986ce` 对应的差异文件，SHA-256 为 `8f2c1ea8f94b10b6b0ba2e23e86227a986da725690dba858022eaef9a8864ef8`。这个路径会重新提取硬件代码，并校验其与内置版本的摘要一致。

[生成脚本](native/stage.py) 从指定提交导出临时目录，顺序应用 [板级补丁](../../patches/v1.0.0-elden/series)，复制本仓库板级文件，检查 TurnipMetal 固定版本，再加入隔离和计算代码。未传选项时只生成传感器隔离测试。单独使用 `--caps`、`--mix`、`--hmx`、`--shared-dma` 或 `--queue` 可逐级生成能力查询、HVX、矩阵服务、单槽共享或常驻队列，分别指定新的输出目录。

如有从自有设备取得的拆分固件目录，可将其作为第二个参数传给 `native/check.sh`。主机检查加载段、元数据和地址冲突，不能确认设备端认证。工厂 shell 的 SHA-256 由 [配置](../../config/elden_config.toml) 固定，同时由 [发布检查](../../scripts/verify_release.py) 核对。仓库不含固件、预编译内核、模型或私有密钥。

[离线重链接](native/relink.py) 只接受与设备和源树匹配的本地组装目录、头文件及基准摘要，要求先复现原始内核集合，再替换传感器和 ADSP 对象。工具依赖本机 SDK 和构建目录布局，不会刷写设备。发布流程直接以新对象组装内核，保留此脚本用于诊断对照。旧版镜像不可代替 v1 基准。

### 运行时与回归

* 无 DSP 时先用 `probe metal` 和 `probe loopback` 检查本机 Metal 和协议。诊断内核不自动启用传感器映射。必须先恢复并核对已知可启动的下一次启动项，再在专用机使用 `probe arm-sensors`，确认隔离、传感器服务和故障状态后才能执行能力或运算测试。
* `--hmx` 构建可通过受限时长的 `elden-matrixd 300` 和本地套接字做对照。显式选择实验驱动和计算模式、未启用共享 DMA 时使用矩阵服务。`ELDEN_SHARED_DMA=1` 对应单槽诊断内核，再加 `ELDEN_RESIDENT=1` 对应四槽诊断内核。三种路径互斥，不要同时运行代理服务和直接 DMA。跨进程服务只传固定计算请求，不向普通客户端开放 DMA 描述符。
* `runtime/models.py build` 和 `runtime/program.py` 使用本地 coremltools 生成测试模型。借助 `bash runtime/verify.sh` 及其 `--standard`、`--mps` 选项检查显式计算、错误隔离和普通客户端没有被旧逻辑接管。系统服务的安装、升级、移除脚本只供单独审核，不在构建、测试或打包时执行。
* 可选 [Adreno 调度补丁](runtime/adreno.patch) 用 `python3 -B runtime/adreno.py "$MESA" "$MESON" "$ADRENO" "$OUT/rebuilt" --ar "$LLVM_AR"` 单独构建。要求匹配的 Darwin Mesa 源码、可信的驱动构建目录和同一次构建的归档。只替换命令编码对象，再用生成的 libadreno.a 构建实验驱动。

## Metal 驱动构建和验证

从本目录执行。环境变量分别指向上述 TurnipMetal 原始源码根、全新的输出父目录、匹配的 Mesa include 目录和同版 arm64e 后端归档 libadreno.a。使用 macOS 27 SDK。脚本核对驱动、后端源码、ABI 头和构建器的 SHA-256，复制到输出目录再应用补丁。外部归档及已安装编译器的版本由构建环境保证。

```sh
bash runtime/check.sh
python3 -B runtime/check_air.py "$TURNIP"
bash runtime/build.sh
python3 -B runtime/driver.py "$TURNIP" "$OUT/experiment" "$MESA_INCLUDE" "$ADRENO" --simdgroup-trial
python3 -B runtime/driver.py "$TURNIP" "$OUT/reference" "$MESA_INCLUDE" "$ADRENO" --reference
python3 -B runtime/driver.py "$TURNIP" "$OUT/normal" "$MESA_INCLUDE" "$ADRENO" --candidate
```

三个 arm64e 驱动已离线编译链接，主机侧 ASan、UBSan 和测试探针编译通过。v1 GPU 接口版本为 2，旧版为 1。请勿把两版驱动、编译器或内核混用。需要使用上文的诊断构建提供 `ELDEN_QTILES`。硬件档案 #167 的成绩来自旧 GPU ABI。

## 匹配诊断系统上的复测

专用实验机需要相同版本的 GPU 驱动栈、带四槽队列和 `ELDEN_QTILES` 的受限诊断内核及 DSP 模块，并独占队列。只在受信任、由 root 持有且其他用户不可写的临时目录运行。将已签名的 experiment/trialdriver、build 下的选择器及探针、runtime/bench.sh、原版 stock 目录及校验清单 hashes 和自备模型放入该目录。不要对桌面进程、MPS 或全局环境打开实验能力。先执行独立 DMA 往返检查。两组必须使用同一个 trialdriver，按 GPU、并行、并行、GPU 交错，分别记录进程耗时、各轮速度和队列事件。

```sh
ELDEN_RESIDENT=1 ./dmaprobe
(
  export ELDEN_RESIDENT=1 ELDEN_SHARED_DMA=1
  for mode in gpu parallel parallel gpu; do
    bash bench.sh "$mode" m.gguf 512 3
    bash bench.sh "$mode" m.gguf 0 3 32
    for exe in './gridprobe --bench' ./convprobe ./planeprobe ./vectorprobe; do
      env DYLD_INSERT_LIBRARIES="$PWD/select.dylib" ELDEN_COMPUTE_PROFILE="$mode" $exe
    done
  done
)
ELDEN_RESIDENT=1 ./dmaprobe stop
```

经守护进程测试的隔离版可运行 `python3 -B runtime/check_queue.py parallel run.log --broker`。新记录使用 `STREAM` 和 `TILES`，按波验证物理槽号、面板尺寸、GPU 写回顺序、下次准备时间、服务与转换耗时。检查器也能读取历史 `BANDS` 记录。每次分派只计一次 `ALLOC`，`SLOT` 条数包含首轮校验。该模式只验证客户端记录，不能单凭它确认 DMA 映射和内核归属。客户端序号从本连接的本地计数产生，内核序号跨客户端共享。另取内核采样，核验序号偏移、槽号、等待、耗时和 DSP 计算时长。直接映射的试验继续使用原检查器的默认模式。

用 [检查器](runtime/check_queue.py) 对单次运行的标准错误和对应内核抽样执行 `python3 -B runtime/check_queue.py parallel run.log --kernel kernel.log`。常规 GPU 或没有 NPU 投递的生成测试用 `gpu`。独立故障探针 `./gridprobe` 和 `./planeprobe` 故意改变运算，预期日志含一次拒绝，必须另验所有输出。对照 `ELDEN_REPACK=1` 禁用输入复用，`ELDEN_NO_BATCH=1` 关闭批量分工，均不改变应用。
