# CLI golden（`--demo` 输出冻结面 + 错误与辅助面）

26 号票（2026-10-27）冻结：五动作金样 = 列表 / `-v` 树 / control in /
control out / watch。格式基线 = 真机 `lsusb -v` 逐行对拍定稿（记录见
[tool/probe/records/2026-10-27-lsusb-parity-batch.md](../../../tool/probe/records/2026-10-27-lsusb-parity-batch.md)，
lsusb-tool §7(a)）。

**规则：CLI 输出格式此后任何变更（字段、排版、措辞）须走票**——直接改
bin/dusb.dart 打印层使金样红验即违反冻结面；回归载体 =
[test/cli_golden_test.dart](../../cli_golden_test.dart)。watch 金样的
`[HH:MM:SS]` 为时间戳归一占位（真实输出为时钟值）。

## 0158 错误与辅助面扩面（2026-12-09）

0158 号票（26 号票冻结面扩大）新增金样——错误与辅助面既有代码路径
（零新增功能）自此有红验：

| 金样 | 载体动作 | 钉住的面 |
|---|---|---|
| `help-usage.txt` | `--help`（退出码 0） | usage 体（`_printUsage` 手写三行 + 空行 + `parser.usage`）；用法错误面（退出码 2）各路径 stdout 与此**同源复用**（错误分支人话行进 stderr、usage 体进 stdout） |
| `version.txt` | `--version`（退出码 0） | 版本行**结构归一**形态 `dusb <VERSION>（<STATUS>）`——版本号与括号散文段（随里程碑改写）替换为占位，前缀/括号形态漂移仍红（0158 票内裁定，与 watch 时间戳归一同款） |
| `demo-filter-vid.txt` | `--demo -d 0951` | `-d` VID 形态命中（主锚一行） |
| `demo-filter-vidpid.txt` | `--demo -d 16c0:05e1` | `-d` VID:PID 形态命中（手柄一行） |
| `demo-watch-filter.txt` | `watch --demo -d 16c0:05e1` | watch 过滤命中（手柄三事件，时间戳归一）；不命中回退主锚形态复用 `demo-watch.txt` |

退出码面（非金样、直接断言）：用法错误十四路径 → 2（stdout = usage 体）；
control 无匹配真路径 → 1（stdout 恰一行请求回显——运行错误不打 usage 的
stdout 侧旁证；stderr 人话行不逐字钉，stderr 非 zone 可捕）；`-d` 不命中
list 路径 → 0 + 零行输出（空集非错误）。立档不测两面：`_SilentUsageError`
runCli catch 分支零抛出点（死分支）；`-v` 深视图单台 open 失败置 1 不可
确定性构造（需真设备 open 失败态，CLI 直调公开 API 无 fake 注入缝）。

26 号票原「不冻结的动作」段（`--version` 与 `-h`）自此作废——0158 将
两者纳入冻结面（`--version` 归一化钉法 / usage 体逐字钉；参数面演进
改 usage 体同须走票）。
