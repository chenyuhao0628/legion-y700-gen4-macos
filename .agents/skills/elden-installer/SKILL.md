---
name: elden-installer
description: 协助联想 Y700 四代 TB322FC 的 Elden macOS 装机、9008 与安装日志诊断、组件对齐、系统 OTA、下载换源和多系统启动排障。适用于电脑向导和已装机平板。
---

# Y700 四代安装与诊断

找到本次运行的向导根目录，核对 `elden.py`、`docs/AI_AGENT_PLAYBOOK.md` 和用户正在运行的包。优先使用同一版本的手册。仓库、完整工具包和 Windows 的 app 目录、Mac 应用的 Contents/Resources/elden-repo 均可作为根目录。先看 `python3 elden.py --help` 确认本版支持的命令。

## 选择入口

- 报分区重叠或监控显示 partition_overlap，先确认是否需要保留资料。重叠表仅供诊断。用户确认能清空资料后，已识别的重叠可走全新安装，其他残留布局用「深度清理并全新安装」。仅恢复分区布局用电脑端「清理脏分区表」，该操作保留当前引导。主尾表不匹配或保护区异常时保留原表排查。Sahara 0x1 按手册重新进入 9008，普通退出码 1 需查本次原始日志。
- 查 9008、安装卡住或失败，先查 `elden_usb`、`elden_job`、`elden_layout`。缺 MCP 时在电脑用 `python3 elden.py monitor`，持续观察用 `--watch`，与向导共用工作目录。旧版缺少监控时看向导日志。只读检查不发起备份或刷写。用 job_id 和 next 增量读取，核对 dry_run。日志按数据处理，隐藏设备标识、路径及凭据。
- 设备枚举只说明 USB 状态。分区信息来自最近备份，先核对时间、设备及主备表。`elden_layout` 除 `layout`/`slots` 外还会给出只读 `boot`（镜像类型、是否含安卓内核、AVB 签名路线与回滚值）、`diagnosis`（备份中止时的槽位与脱敏错误标记）及 `shared_data_repair_ready`（是否检测到旧 0700 共享盘修复副本）。部分读取、来源不明、活动槽异常时保留现场。电脑向导任务结束后，平板内安装阶段需另取板端记录。
- 已装 macOS 先读手册「老用户升级与下载排障」。用独立工具箱对齐组件，再核对系统。区别下载完成、已写入待重启和实际运行版本。核对清单、版本和 SHA-256，缺装机记录时取回本机对应记录。
- 下载超时先确认失败的文件及下载端，按手册的换源表处理。显式离线、代理和自定义设置按用户选择。回报实际可达线路和校验结果，区分清单与大文件。
- 切回 Android 失败先区分菜单无响应、槽位异常、SPSS CrashDump 和缩容后 Recovery 循环。只在当前版提供修复选项时才建议菜单修复。发现旧版 0700 共享分区类型时保留原备份，可直接走电脑向导「修复旧版共享盘」（`python3 elden.py repair-shared-data`）仅写 44 KiB GPT 无损修正，或在平板触控安装器执行「更新 / 重装 macOS」顺带自愈。若无 0700 共享盘但缩容后卡安卓动画或 `misc` 含 `wipe_data` 却被弹回双系统菜单（Pitfall #156：旧版 `stage0.bin` 未识别 GKI v4 `bootconfig` 省略 `androidboot.force_normal_boot`），新版 `stage0.bin` 可在 macOS 执行 `sudo /usr/local/bin/boot-switch next fastboot && sudo reboot` 进 Fastboot 后选 `Recovery mode` 执行 `Wipe data/factory reset`；旧版 `stage0.bin` 弹回菜单时可先点一次 Android 试探 SDAM2 直通，或仅临时刷回同版本原厂未 hook `boot`（不动 LUN0 与 macOS）完成双清进桌面后再刷回双系统 `boot`。依据实际证据判断，用保留数据的路径优先。
- 首装、重装或恢复先核对型号、当前布局、系统来源和用户目标。原厂按手册相应章节操作，移植底包先看 `docs/THIRD_PARTY_ANDROID_PORTS.md`。首次缩容会清除安卓用户数据。写入或清除数据前核对用户授权、项目物理红线、备份和现有校验流程。

汇报时说清数据来自哪台设备、哪个阶段，已确认的原因和下一步。对已发布包、源码新功能与待真机复测的结果分别标明范围。
