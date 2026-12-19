# UI 文件缓存架构（v8 设计基线）

> 目标：页面只读文件，不直接跑采集命令；断网、服务卡死时页面依旧秒开，并能明确告知数据是否陈旧。

## 1. 问题

- KSU WebUI 的 `ksu.exec` 是同步阻塞的，`tailscale status --json`、`mihomo` 查询这类 1~5 秒的命令会把页面卡住。
- 页面每次开都现场采集 → 同一个数据被反复重算，CPU 与电量白耗。
- 服务/网络异常时页面无法区分「真的没数据」和「读取失败」。

## 2. 架构

```
后台脚本（主循环周期函数）  --写-->  状态文件（JSON / 文本）
                                        |
页面（ksu.exec cat）  <-----读-----------+
```

- UI 侧只有 `cat`（毫秒级），不做解析以外的工作。
- 所有采集由服务主循环按频率分级执行，与 UI 是否打开无关。
- 唯一例外：日志按需读取（本来就要看实时内容，且 `tail` 足够轻）。

### 实现（v8.0）

快照文件不是纯 JSON，而是 **首行 JSON 头 + 分节纯文本**：

```
{"updatedAt":...,"intervalMs":30000,"lastAttemptAt":...,"lastError":null}
<targets.json 原文>
@@TSUI@@
<netstat -tln | grep LISTEN>
@@TSUI@@
...
```

理由：页面已有按 `@@SEP@@` 拆分的解析代码（`parseAll`、`loadProxyState`），
换成纯 JSON 要重写全部解析，风险大；分节文本可原样复用，只多了拆头一行。
`netstat` 在 Android 上会输出全部 tcp 连接（约 1300 行），故服务端先 `grep LISTEN` 再写，
快照从 109KB 降到 3KB。

## 3. 文件分层

| 类别 | 位置 | 格式 | 写入方 | 读取方 |
|---|---|---|---|---|
| 状态快照 | `/data/local/tmp/ts_ui_core.txt`、`ts_ui_proxy.txt` | JSON 头 + 分节文本 | 服务（30s） | 页面 |
| Tailnet | `/data/local/tmp/ts_tailnet.json` | JSON | 服务 60s | 页面 |
| 测速 | `/data/local/tmp/ts_group_delay.json` | JSON | 服务 5min | 页面 |
| 端口统计 | `/data/local/tmp/ts_proxy_stats.json` | JSON | proxy 5s | 页面 |
| 配置 | `config/*.conf`、`proxy/*.conf` | key=value | 页面写（短命令） | 服务/页面 |
| 规则 | `adblock/*.txt`、`proxy/rules/*.list` | 文本 | 更新任务 | mihomo |
| 规则元数据 | `adblock/index.json` | JSON | 更新任务/页面 | 页面 |
| 日志 | `/data/local/tmp/ts_*.log` | 文本 | 服务 | 页面（按需 tail） |

不引入 SQLite：数据量在「几十个 JSON + 几十万行规则文本」量级，文件足够且无依赖。

## 4. 陈旧检测

每个快照都带四个时间字段：

```json
{
  "updatedAt": 1765191600,
  "intervalMs": 30000,
  "lastAttemptAt": 1765191630,
  "lastError": null
}
```

- `updatedAt`：上次**成功**采集的时间（秒）。
- `intervalMs`：该数据的采集周期。
- `lastAttemptAt`：上次**尝试**采集的时间（失败也会更新）。
- `lastError`：上次失败原因，成功时置 `null`。

页面按 `now - updatedAt` 与 `intervalMs` 比较，分三级：

| 级别 | 条件 | 页面表现 |
|---|---|---|
| 正常 | 差值 ≤ intervalMs × 1.5 | 正常显示 |
| 延迟 | intervalMs × 1.5 < 差值 ≤ intervalMs × 3 | 显示数据 + 灰色「更新于 X 前」 |
| 陈旧 | 差值 > intervalMs × 3 或 lastError 非空 | 显示错误条「数据已过期」，附上次成功时间与 lastError |

注意判定用 `updatedAt`（成功时间），不是文件 mtime——文件可能被一次失败的写入刷新。

## 5. 采集频率分级

| 级别 | 周期 | 内容 |
|---|---|---|
| 快 | 5~10s | 代理连接数、服务存活 |
| 常规 | 30s | 端口监听、内存、健康检查、宽项 |
| 慢 | 60s | Tailnet 设备列表 |
| 低频 | 5min | 分组延迟、逃逸统计 |
| 很慢 | 1h | 订阅/更新检查、内核版本 |

合并原则：同一次唤醒里把多个小命令合并成一个 `sh -c`，减少 fork 次数。

## 6. 规则存储

规则实体保持文本文件（mihomo 的 rule-provider 只认 file/http），元数据单独存：

```json
{
  "reject.txt": {
    "source": "adblock",
    "group": "广告",
    "count": 249184,
    "updatedAt": 1765191600,
    "enabled": true
  }
}
```

- 去重/合并用 `sort -u`（25 万条约 0.3s，频率低可接受）。
- 查单条用 `grep`（<10ms）。
- 规则量到百万级仍是文件方案；只有千万级或需要复杂查询才考虑 SQLite，而那时 mihomo 自己也扛不住。

## 7. 写入安全

- 原子写：写 `xxx.tmp.$$` → `mv -f`，避免页面读到半截文件。
- 单文件限制 64KB 以内，写入耗时 1~3ms，30s 周期下 CPU 占用可忽略。
- 采集命令本身才是开销大头，因此靠频率分级控制，而不是省写文件。

## 8. 迁移步骤

1. 服务端新增 `write_state()`，按周期汇总写 `ts_ui_state.json`。
2. 页面各 `loadXxx()` 改成读文件 + 陈旧判定，保留命令兜底（文件不存在时触发一次采集）。
3. 逐个数据源迁移，每步单独可回滚（页面保留旧 `ksu.exec` 路径，用开关切换）。
4. 日志页不迁移，保持按需读取。
