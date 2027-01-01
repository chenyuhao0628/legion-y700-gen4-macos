# Elden 插件

用主仓库的 `python3 scripts/create_plugin_repo.py OWNER/REPO 输出目录` 生成此项目。生成器会写入仓库对应的插件 ID 和打包脚本。

1. 修改 `plugin/manifest.json` 和 `plugin/theme.json`，两处 ID 保持一致。提交到对应的 GitHub 公开仓库，在 About 的 Topics 中添加 `elden-plugin`。
2. 本地执行 `python3 pack_eldenpack.py plugin --out demo.eldenpack`，将文件拖进平板的「插件与外观」试用。
3. 将清单版本设为 `1.0.0`，推送标签 `v1.0.0`。Actions 在 Linux 上发布正式版，包含 `elden-plugin.json` 和 `plugin.eldenpack`。更新请递增版本和标签。
4. GitHub 索引后，打开「插件广场」点「同步广场」，按仓库名找到插件。安装后到「外观与插槽」选择皮肤。可执行扩展还需在「已安装与权限」确认能力。
