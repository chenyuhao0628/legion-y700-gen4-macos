<!-- SPDX-License-Identifier: BSD-2-Clause-Patent -->
# 可选横屏双系统菜单

供引导开发者在单独的构建副本试用。极乐计划主题包含开场动画、Android 与 macOS 图标、倒计时和触摸反馈。默认构建仍用团队菜单。

![横屏菜单模拟预览](menu.png)

## 离线生成

1. 按[构建说明](../../README.md)检出 `yzddmr6/onepluspad-2pro-macos` 的 `7e6ee045c7da64aacc8f24fb7ec8e6a7ea2e34e0`，应用本仓库 `patches/v1.1.0-elden` 下的补丁和 elden 板级配置。
2. 单独下载[固定版本的主题图集](https://raw.githubusercontent.com/BlissBabel/Y700Gen4-Update/d31a16564816af23baa3c536a13c445f31211ae1/picker/tiles.bin)，保存在仓库外。图集仅含独立压缩的像素块。脚本核对 7,968,253 字节和 SHA-256 `3379f588c0a20813d4489a7aa69b804342c7fd76f24ba621e8910a954f52f979`。
3. 在本目录以 Python 3.10 或更高版本执行下列命令，替换示例路径。输出目录须为新路径，父目录须已存在。

```sh
python3 prepare.py /path/to/firmware/boot-manager /path/to/new-overlay --art /path/to/tiles.bin
```

脚本校验三个输入文件，在新目录生成 `UiPicker.c` 与 `unixnu-boot-manager.patch`。基线变动会中止生成，此时需重新审查补丁。将两个输出放入另一份已打补丁的构建副本的 `firmware/boot-manager/`，从源码重新构建引导。需要撤销时使用原始副本重新构建。预编译引导不会加载这些源码。

## 验收范围

仅在 1904×3040、旋转 270°、恰好识别 Android 和 macOS 两项且无确认或错误提示时启用。检查两张卡片的触摸热区、动画中断、倒计时、语言及工具按钮。对其他方向、额外系统、安装与恢复界面逐一核对原菜单。新构建的镜像大小、可用内存、触控与双系统启动仍需实机复测。
