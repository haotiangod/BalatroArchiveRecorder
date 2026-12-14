# Balatro Archive Recorder

Balatro 对局记录器是一个只依赖 Lovely 的后台模组。它把每局的盲注、出牌、商店报价和卡包选择保存在本地，供对局历史、账本和其他模组读取。它适合复盘一局的决策，也可以用来开发统计或导出工具。

当前版本 **1.1.0**。

## 记录什么

- **对局概览**记录种子、卡组、赌注、结果、最高单手得分和结束时的牌组、小丑、优惠券及牌型等级。牌型等级同时保存等级、筹码、倍率、出牌次数和是否已经解锁。
- **中断前的状态**：开局、进入盲注、跳过盲注时都会更新当前牌组和牌型快照；被新一局替换前再保存一次，所以没有正常结算的对局也能查看最后状态。
- **盲注和出牌**包括进入或跳过的盲注、每手打出的牌及其得分、弃牌、盲注结束时的筹码和余下次数。
- **商店和卡包**保留初始报价、每次重掷后的新报价、实际交易、商店结算，以及打开卡包后可选的全部候选牌和最终选择。账本按实际交易或使用统计，报价和候选牌保留在盲注明细里。
- **续玩和回退**通过随游戏存档写入的检查点实现。加载旧检查点可以恢复当时的记录。旧版档案也可以读取。
- **未操作盲注的重开**：进入任何盲注之前就另开一局，会保留记录并把摘要标为 `unplayed = true`；结果仍沿用 `abandoned`。是否显示和计入统计由读取档案的界面决定。

## 安装与使用

1. 安装 Lovely。项目在 Windows 上使用 Lovely 0.10.0 测试，覆盖了单独安装记录器、搭配对局历史与账本，以及同时启用 Steamodded 的环境。[Lovely Injector](https://github.com/ethangreen-dev/lovely-injector)
2. 下载并解压仓库源码，把里面的 `BalatroArchiveRecorder` 模组文件夹复制到 `%APPDATA%\Balatro\Mods`。安装后应能找到 `%APPDATA%\Balatro\Mods\BalatroArchiveRecorder\lovely.toml`。
3. 重启游戏，开始一局。需要在游戏里查看记录时，可按需安装两个独立界面。[对局历史](https://github.com/haotiangod/BalatroRunArchive) · [账本浏览器](https://github.com/haotiangod/BalatroArchiveBrowser) · [三个模组整合包](https://github.com/haotiangod/BalatroRunArchive/releases/latest)

仓库现已公开。欢迎下载源码试用、提交 Issue 反馈兼容性问题，或发起 Pull Request。[下载源码 ZIP](https://github.com/haotiangod/BalatroArchiveRecorder/archive/refs/heads/main.zip)

## 存档位置

Windows 上的档案位于 `%APPDATA%\Balatro\comfort-run-history\pN`，其中 `N` 对应 Balatro 档位。备份时复制整个 `comfort-run-history` 文件夹。

| 文件 | 内容 |
| --- | --- |
| `index.data` | 档位的对局列表与摘要 |
| `runs/<id>/report.data` | 单局报告、盲注目录及交易摘要 |
| `runs/<id>/blinds/<序号>-<哈希>.data` | 单个盲注的出牌、交易、报价和卡包明细 |

盲注按局内序号定位。`1-1`、`1-2` 等是用于显示的标签，同一局里可能重复。旧版 `index.lua` 和 `runs/<id>.lua` 可以直接读取。

## 常见问题

- **装好以后在哪里看？** 记录器在后台运行。游戏内浏览入口由对局历史和账本提供。[对局历史](https://github.com/haotiangod/BalatroRunArchive) · [账本浏览器](https://github.com/haotiangod/BalatroArchiveBrowser)
- **能补录过去的对局吗？** 记录从启用模组后开始。此前已经由兼容版本写下的档案可以继续读取。
- **长局的开销有多大？** 1.0.2 复用已保存盲注的编码结果，索引内容相同时跳过写盘。在本机的 240 个盲注、500 条历史记录基准里，连续修改末尾盲注时，记录器单次保存的中位耗时从约 167 ms 降到 9.3 ms。商店报价和卡包候选仍会增加档案体积，单局报告和原版存档中的完整检查点也会随对局增长。
- **中途重开还能看到牌组和牌型吗？** 1.1.0 起会保存开局和每个盲注的当前状态；旧版本已经写下的残缺记录无法补回真实数据，只能由界面按基础牌组和牌型保底显示。
- **`unplayed` 是什么？** 只表示这局在进入任何盲注之前就被新局替换了，不是结算失败。它仍保留在档案里，界面默认可以隐藏，用户打开选项后再作为弃局显示和统计。
- **其他模组会影响记录吗？** 记录器通过 Lovely 接入游戏事件。改写商店、卡包或结算流程的模组如果绕过这些事件，对应记录可能缺失。
- **遇到缺记录、卡顿或启动问题怎么办？** 提交 Issue 时请附上 Balatro、Lovely、记录器的版本，启用的相关模组、复现步骤，以及 `%APPDATA%\Balatro\Mods\lovely\log` 下的对应日志片段。能复现时，也欢迎附上种子、底注和盲注。[报告问题](https://github.com/haotiangod/BalatroArchiveRecorder/issues)

## 开发与接入

采集逻辑源自 ZhiSunian 的 Balatro Comfort Pack 对局历史模块，由 tinycat 拆成独立记录器，随后加入逐盲注存储、续玩检查点和商店报价采集。Battle Records 的本地合并补充了开局/盲注快照、重开分类和牌型字段。[上游项目](https://github.com/kekeasure/balatro-custom-mods)

`lovely.toml` 负责加载模块，`recorder.lua` 采集游戏事件并提供 API，`storage.lua` 管理按档位写入的档案，`codec.lua` 读写档案数据。其他模组可以在游戏启动后检查 `BalatroArchiveRecorder.api`，通过版本 2 的接口读取当前档位的数据。

```lua
local recorder = rawget(_G, 'BalatroArchiveRecorder')
local api = recorder and recorder.api
if api and api.version == 2 then
    local latest = api.runs()[1]
    local report = latest and api.report(latest.id)
    local first = report and report.nodes and report.nodes[1]
    local blind = first and api.blind(latest.id, first.ordinal)
    if blind then print(blind.label, blind.chips) end
end
```

| 接口 | 用途 |
| --- | --- |
| `runs()` | 读取当前档位的对局摘要，最新记录在前；新记录的摘要包含 `unplayed` |
| `report(id)` | 读取单局报告和盲注目录 |
| `blind(id, ordinal)` | 按局内序号读取一个盲注的完整明细 |
| `load(id)` | 读取完整对局，适合按局导出 |
| `purchases()` | 按类别汇总实际交易与使用记录 |
| `purchase_nodes(key, set)` | 查找指定卡牌的交易或使用发生在哪几局和哪些盲注 |
| `purchase_set(item)` | 按账本口径判定单个事件的统计类别 |
| `revision()` | 获取档案变更编号，供调用方判断何时刷新缓存 |

提交修复或新功能时，请在 Pull Request 里写明涉及哪些游戏流程、使用了什么加载环境，以及如何验证。

## 许可证

项目采用 GPL-3.0。使用、修改和分发请遵循许可证条款。[完整许可证](LICENSE)
