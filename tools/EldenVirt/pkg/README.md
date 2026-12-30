<!-- SPDX-License-Identifier: BSD-2-Clause-Patent -->

# Y700 四代 Docker 命令安装包

适用于 **TB322FC 的 macOS**。在平板上打开其中一个包，输入管理员密码。安装后用部署 Docker 的账户打开新终端。

| 包 | 适用情况 |
| --- | --- |
| `EldenDocker-CLI` | 此前已实测通过的平板。已有 `/Library/EldenDocker/docker` 和对应驱动，只需添加全局命令。 |
| `EldenDocker-Offline` | 已有兼容的 VM 驱动，但缺少用户态组件。底层引导配套须与预装包一致。对已有的完整安装仍只添加命令。 |

两者都不安装驱动，不刷引导、不重启、不添加开机任务。原厂安卓、缺少 VM 驱动的 macOS 以及普通开发 Mac 无法使用。包会检查机型、运行中的驱动状态、接口版本及命令冲突。遇到其他来源的同名命令或缺损安装时会停止，可在安装器的「窗口 → 安装日志」中查找 `EldenDocker:`。本地构建没有 Developer ID Installer 签名或公证，分发前应完成签名、公证和第三方许可核对。

## 使用

在已有运行环境的 TB322FC 上，[实测 #212](../../../config/experiments.jsonl) 确认安装命令包后，新开的 macOS「终端」能直接执行以下命令。来宾关机时也能检查版本和状态。

```sh
command -v docker
docker --version
docker vm-status
```

要单独验证引擎，请逐条执行下列命令。[实测 #213、#214](../../../config/experiments.jsonl) 中记录了早期 2 GiB 配套的三次启动失败。具体阶段和回收检查见[验证结论](../README.md#验证结论与边界)。如果启动失败，先用 `docker vm-status` 确认状态，避免反复启动。

```sh
docker vm-start
docker info
docker run --rm --pull=never elden/alpine:local uname -m
docker vm-stop
```

命令入口为 `/usr/local/bin/docker`，使用包含 `/usr/local/bin` 的终端。显示版本和查询状态都不会启动来宾。如果有别名或同名工具排在前面，用完整路径。刚开机请先等启动守卫进入健康状态，通常约五分钟。首次手动启动空白模板时需要管理员验证，会在本机生成私有身份及最大 8 GiB 的稀疏盘。已有安装保留原磁盘、账户与密钥。完成工作后用 `docker vm-stop` 关机。

**已有安装不会因重装 pkg 自动升级到 1 GiB。** 早期部署仍使用 2 GiB。1.1.0 的命令入口会拒绝将内存参数传给不支持它们的旧脚本。需要同版启动器、驱动、VMM 和启动工具才能使用[按需 1 GiB、显式 2 GiB 和可选预留](../README.md#内存选择和故障处理)。早期 1.0.0 入口可能忽略额外参数，请先核对配套版本。

## 在开发 Mac 构建

在仓库根目录使用系统的 `pkgbuild` 和 `productbuild` 构建。下列第一个命令不读取设备、磁盘、密钥或用户主目录。第二个命令另需同版本的[预装组件](../README.md#普通版发行包的制作与验证)。

```sh
python3 tools/EldenVirt/pkg/build.py --out .build/EldenDocker-CLI.pkg
python3 tools/EldenVirt/pkg/build.py --dist "$DIST" --out .build/EldenDocker-Offline.pkg
python3 -m unittest tests.test_docker_pkg -v
```

安装器将小型启动脚本放在 `/Library/EldenDockerCLI/docker` 并创建命令链接。它把 `--version` 和 `--help` 直接交给本机 CLI，其余参数原样交给 `/Library/EldenDocker/docker`。不修改 shell 配置。离线包仅在后端目录完全不存在且活动驱动匹配时，从经过校验的空白模板创建新目录。它不更新现有后端，也不会把旧版实测 VMM 与另一版驱动混用。
