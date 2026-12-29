# FairPlay 内核按页透明解密（`HakiosFairPlay` kext）

本页记录在 Y700 四代（`TB322FC` / `elden`，macOS 27.3 / XNU-12377）上让 App Store 的 **iOS 包装应用**（`LC_ENCRYPTION_INFO_64.cryptid=1`）直接在内存中运行的完整方法、部署步骤和踩坑记录。磁盘上的密文、Apple CMS 签名、`CodeDirectory`、`TeamIdentifier` 与 entitlements 保持不变。

驱动来自 [GIT-LINCC/nx789j-hakios-ios26](https://github.com/GIT-LINCC/nx789j-hakios-ios26)（MIT），固定提交 `3eb1d045885fee477f614d2b696e014e57d9fba2`，本仓库通过 `patches/v1.0.0-elden/09-fairplay-kext.patch` 将其适配为 Y700 可链入的 native kext。

## 组成

| 位置 | 作用 |
| --- | --- |
| `patches/v1.0.0-elden/09-fairplay-kext.patch` | 向 `drivers/common/fairplay/` 添加 `HakiosFairPlayCore.h`、`HakiosFairPlay.c`、`HakiosFairPlayGlue.c`、`HakiosFairPlay.json`、`compile.py`；在 `tools/build-support/drivers.py` 调用编译；让 `ErhaiBootMailbox` 依赖 `org.erhai.driver.HakiosFairPlay` 以触发 OSKext 加载 |
| `boards/elden/modules.toml` | 模块列表末尾加入 `HakiosFairPlay` |
| `config/elden_config.toml` | 完整 profile 的 `modules` 与 `required_bundle_ids` 加入 `HakiosFairPlay` / `org.erhai.driver.HakiosFairPlay` |
| `scripts/elden-fairplay-register.sh` | 开机/安装触发时扫描 `/Applications/*.app/Wrapper/*.app`，用 `redwood_fpdec --kernel-register` 注册 |
| `templates/org.erhai.hakiosfp.plist` | LaunchDaemon 模板：`RunAtLoad` + `WatchPaths=/Applications` |
| 参考项目 userland | `redwood_fpdec`、`redwood_fp_enroll` 与凭据提取工具（见参考项目 `userland/` 与 `docs/fairplay_appstore_guide.md`） |

## 驱动适配要点

`09-fairplay-kext.patch` 相对参考项目原文件做了这些必要改动：

1. **锁改为动态分配**：SDK 的 `LCK_GRP_DECLARE` / `LCK_RW_DECLARE` 依赖完整 XNU startup 机制，kext 编译不可用。改用 `lck_grp_alloc_init()` + `lck_rw_alloc_init()`，调用点去掉取地址。
2. **移除 sysctl telemetry**：原 `SYSCTL_PROC(_hw, ...)` 链接时引用未导出的 `_sysctl__hw_children`，在 kext 中会失败。统计改由 `/dev/hakios_fp` 的 `GET_STATS` ioctl 读取。
3. **devfs 创建节点加重试线程**：kext `start()` 时 devfs 可能尚未就绪，`devfs_make_node()` 可能返回 NULL。`hakios_fp_make_dev()` 缓存 `cdevsw_add()` 返回的 major，失败时通过 `kernel_thread_start()` 每 100 ms 重试（最多 600 次）。
4. **fsid 回退匹配**：App Store Fast Path 会把 `/Applications/<App>.app/Wrapper` 通过 nullfs 挂到 `/private/var/folders/.../X/<UUID>`，文件 inode 不变但 `st_dev` 改变。`hakios_fp_lookup_handle_unlocked()` 第一遍严格匹配 `(fsid, fileid, file_size, cpu)`，第二遍忽略 `fsid`，仍要求 `fileid + file_size + cpu_type + cpu_subtype` 匹配。
5. **kext 启动入口**：`HakiosFairPlayGlue.c` 提供 `_hakios_fp_start` / `_hakios_fp_stop`；descriptor 的 `start`/`stop` 指向它们。`hakios_fairplay_init()` 在 start 中安装 `text_crypter_create_hook_set(hakios_fp_text_crypter_create)`。
6. **不提供 boot-arg kill-switch**：原 `hakios_fp_pager` tunable 在 kext 环境中不可用，已移除；需要禁用时从 `modules.toml` 移除模块并重链。

## 构建

### 源码构建（Docker / KDK）

应用补丁系列后正常执行仓库的源码构建流程即可；`tools/build-support/drivers.py` 的 `storage_group()` 会调用 `drivers/common/fairplay/compile.py` 编译驱动。

```bash
git checkout 4c19514fc7847b5dd0d81e6828c0347e28923fb3
git apply <this-repo>/patches/v1.0.0-elden/*.patch
cp -r <this-repo>/boards/elden boards/
```

### 预编译包路线（Linux 预构建组装）

`elden-assemble-linux.py` 从预编译内核包解出 `native-kexts/`。发布该功能的预编译包必须先用源码构建重新生成 `elden-prebuilt-kernel.tar.zst`，其中要包含 `native-kexts/HakiosFairPlay.json` 与 `native-kexts/HakiosFairPlay/` 对象。否则 `collection.py` 会报找不到 `HakiosFairPlay.json`。

在 Mac 上手动编译对象（复用已有预构建工作目录时）：

```bash
cd <kextbuild-dir>
SDK=$(xcrun --show-sdk-path)
KHD=$SDK/System/Library/Frameworks/Kernel.framework/Headers
xcrun clang -target arm64e-apple-macos26 -mkernel -O2 -fno-stack-protector \
  -D KERNEL=1 -D KERNEL_PRIVATE=1 -D XNU_TARGET_OS_OSX=1 \
  -I shim -I "$KHD" -I "$SDK/usr/include" \
  -c HakiosFairPlay.c -o HakiosFairPlay.o
xcrun clang -target arm64e-apple-macos26 -mkernel -O2 -fno-stack-protector \
  -I "$KHD" -I "$SDK/usr/include" \
  -c HakiosFairPlayGlue.c -o HakiosFairPlayGlue.o
```

`shim/` 需要补 `kern/kalloc.h`（声明 `kalloc_data`、`kfree_data`、`Z_WAITOK`）、`kern/page_decrypt.h`（来自 XNU 源）与 `kern/startup.h`（若源码仍用 `TUNABLE`；当前源码已移除该依赖）。把两个 `.o` 与 `objects.json` 放入 `<work>/out/native-kexts/HakiosFairPlay/`，把 `HakiosFairPlay.json` 放入 `<work>/out/native-kexts/`，再运行 `collection.py` 与 `boot-build-kc.py`。

## 部署与注册

1. 用 `elden-ota apply` 刷入包含 `HakiosFairPlay` 的 `BOOT.BIN`（`--force-battery` 仅用于低电量，正常应保持 ≥50% 或接 AC）。
2. 重启后确认：

```bash
kmutil showloaded --list-only | grep -i Hakios
ls -la /dev/hakios_fp
```

3. 准备 userland：从参考项目编译/取得 `redwood_fpdec`，并把该 Apple ID 对应的 FairPlay 凭据转换为 `.fpsenr2`/credential 文件。
4. 安装注册脚本与 LaunchDaemon：

```bash
sudo install -o root -g wheel -m 0755 scripts/elden-fairplay-register.sh /usr/local/libexec/elden-fairplay-register.sh
sudo install -o root -g wheel -m 0644 templates/org.erhai.hakiosfp.plist /Library/LaunchDaemons/org.erhai.hakiosfp.plist
# 按实际位置修改 plist 中 redwood_fpdec 与 credential 的路径
sudo launchctl bootstrap system /Library/LaunchDaemons/org.erhai.hakiosfp.plist
```

`WatchPaths=/Applications` 会在新 App 安装到 `/Applications` 时重新运行脚本。新下载的 iOS 包装应用第一次打开前需要完成注册；若脚本尚未触发，可手动执行：

```bash
sudo launchctl kickstart -k system/org.erhai.fairplay.register
```

5. 验证：

```bash
sudo <redwood_fpdec> --kernel-status
open -a "/Applications/<App>.app"
```

正常时 `hit_attach` 随 App 加载增长、`miss_attach` 不增长、`decrypt_errors=0`，且 `dmesg` 不再出现 `set_code_unprotect() error 10`。

## 踩坑记录

1. **安全策略提示是误导**：`需要设置安全策略为完整安全性或者降低安全策略` 不是 SIP 问题。真正日志是 `set_code_unprotect: unable to create decrypter com.apple.unfree, kr=-536870207` 与 `set_code_unprotect() error 10`。`kIOReturnNotPrivileged` 表示该 `(fsid, inode, size, cpu)` 切片未在 `/dev/hakios_fp` 注册。
2. **kext 无 IOKit personality 不会自动 start**：必须让一个已加载驱动依赖它。本补丁在 `ErhaiBootMailbox.json` 的 `OSBundleLibraries` 加入 `org.erhai.driver.HakiosFairPlay`。
3. **链接顺序**：`ELDEN_MODULES` 必须按 `boards/elden/modules.toml` 的顺序（`Sm8750Thermal` 在 `NativeUfs` 前），否则 `NativeUfs` 会报 `_sm8750_cpu_storage_boost` 未解析。新增模块追加在末尾。
4. **`SYSCTL_PROC` 符号未导出**：见“驱动适配要点 2”，不要尝试在 kext 中保留该 sysctl。
5. **devfs 时机**：见“驱动适配要点 3”，不要在 `start()` 中假定 `/dev` 已就绪。
6. **直接 exec 内层二进制会被 AMFI 杀掉**：`Binary with wrong platform`。必须通过 `open -a` / Finder 让 App Store Fast Path 走 LaunchServices。
7. **App Store Fast Path 的 nullfs 改变 `st_dev`**：只按原始 `/Applications` 路径注册会在首次启动时 miss；本补丁的 fsid 回退匹配解决该问题。若保留原版驱动，需要同时注册 nullfs 挂载路径，并在每次重启后重新注册。
8. **注册表是内存态**：每次重启 `/dev/hakios_fp` 清空，必须有开机注册（`RunAtLoad`）。
9. **新下载 App 不会自动出现在旧版脚本里**：旧脚本写死 CoolMarket/Via，Bark 等新 App 会继续弹误导提示；改为扫描 `*.app/Wrapper/*.app` 并加 `WatchPaths`。
10. **自动登录**：无头重启后若停在登录窗口，`sysadminctl -autologin set` 可能返回 `SACSetAutoLoginPassword error:22` 但已写 `autoLoginUser`；需按标准 kcpassword 算法生成 `/etc/kcpassword`（0600 root:wheel）。不要将真实密码写入仓库或日志。
11. **凭据与账号绑定**：同一 Apple ID 下的 App 共用 selector（形如 `<user8>:<key8>`，具体值随账号而异）；不同 Apple ID 需各自凭据，`credential_match=false` 时不要改安全策略。
12. **低电量 OTA**：`elden-ota apply` 低于 50% 且未接 AC 会 fail closed；`--force-battery` 是应急选项，不是常规流程。

## 参考

- [GIT-LINCC/nx789j-hakios-ios26](https://github.com/GIT-LINCC/nx789j-hakios-ios26) — 原始 `HakiosFairPlayCore.h`、`hakios_fairplay.c`、`redwood_fpdec` 与 FairPlay 研究文档。
- 本仓库 `patches/v1.0.0-elden/09-fairplay-kext.patch` — Y700 原生 kext 适配。