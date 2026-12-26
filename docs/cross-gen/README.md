# Y700 全系原生 macOS 跨代适配总览

[返回仓库首页](../../README.md) ｜ [交互式可视化看板（本地/Pages）](index.html) ｜ [跨机型源码级对比](COMPARISON.md) ｜ [GitHub 征集帖 #7](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/7)

本目录将原本堆在长评论楼里的跨代硬件体检与可行性结论拆成**“一屏总表 + 单机型短档案 + 交互看板”**，方便快速查看各代状态、避开跨代刷机雷区。

---

## 一屏机型红绿灯总表（2026-12-27）

| 机型 | 型号 / 代号 | SoC / GPU / 屏幕 | 可行性与当下能否开刷 | 引导方式与最大卡点 | 详情档案 |
| --- | --- | --- | --- | --- | --- |
| **Y700 四代** | `TB322FC` (`elden`) | `SM8750P` / Adreno 830 / 8.8" LCD 165Hz | ✅ **已完整支持（可直接装机）** | 脱机独立启动 + 绿锁/解 BL + 6 秒 OTA | [FIRST_INSTALL.md](../FIRST_INSTALL.md) |
| **Y700 五代** | `TB323FU` (`baldur`) | `SM8850P` / Adreno 840 / 8.8" LCD 165Hz | 🟢 **上游已跑通桌面**（需解 BL + Root） | 联机 `fastboot boot`；缺真深睡，仅单机样本 | [COMPARISON.md](COMPARISON.md) |
| **Y700 无极** | `TB324ZC` (`wuji`) | `SM8850P` / Adreno 840v2 / 8.4" OLED 5G | 🟡 **高可行 / 暂不可刷（M0 阶段）** | 缺 ZUXOS 2.5 线刷包与 DTB；`UniXNU-wuji-macos` CI 联调中 | [TB324ZC-wuji.md](TB324ZC-wuji.md) |
| **Y700 二代** | `TB320FC` (`asphalt`) | `SM8475` / Adreno 730 / 8.8" LCD 144Hz | 🟡 **有条件可推进 / 暂不可刷（M0 阶段）** | 需解 BL + Header v4 三镜像；缺 `asphaltPkg` 与实机 DTB/GPT 锚点 | [TB320FC-gen2.md](TB320FC-gen2.md) |
| **Y700 三代** | `TB321FU` | `SM8650` / Adreno 750 / 8.8" LCD 165Hz | 🔍 **征集实机只读体检** | 社区已有探索，尚缺本帖实机体检档案 | [Issue #7](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/7) |

---

## 目录导航

- **[index.html](index.html)**：零外部依赖交互式看板（支持五机型卡片联动、双机对比、无极/二代 M0 进度勾选与 Prompt/命令一键复制；已开启 GitHub Pages 公开访问）。
- **[TB324ZC-wuji.md](TB324ZC-wuji.md)**：Y700 无极（`TB324ZC`）一页式工程档案与 ZUXOS 2.5 M0 离线只读核验清单。
- **[TB320FC-gen2.md](TB320FC-gen2.md)**：Y700 二代（`TB320FC` / `asphalt`）一页式可行性档案与 M0 ADB+Root/9008 只读补齐清单。
- **[COMPARISON.md](COMPARISON.md)**：四代 `TB322FC` vs 五代 `TB323FU` vs 无极 `TB324ZC` vs 二代 `TB320FC` 源码级子系统对比、脱机启动路线与跨仓复用红线。

> **安全红线**：各代机型 SoC、页表粒度（四代 16 KiB vs 五代/无极 4 KiB-only）、分区 LBA 与功放硬件差异极大，**严禁跨代直刷任何镜像、GPT 分区表或脚本**。
