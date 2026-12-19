# ts_mcp_gateway 维护笔记

内核：Concord（FlClash 的 Rust 重写内核）· 最后更新 2026-12-15

## 一、内核来源与更新

来源：FlClash 官方 release 的 `FlClash-<ver>-linux-arm64.deb`

解包链路：`busybox ar x` → `busybox unxz` → `tar -xf` → 取包内 `opt/FlClash/`

| 包内文件 | 大小 | 用途 |
|---|---|---|
| `FlClashCore` | 31.7MB | Rust 主程序 |
| `libconcord_tsnet.so` | 16.5MB | Go c-shared，tsnet 数据面 |
| `manifest.json` | 167B | 官方 coreSha256 校验清单 |
| `FlClashHelperService` | 1.1MB | 桌面 TUN 辅助，模块不用 |
| `data/.../GEOSITE.dat` + `GEOIP.metadb` | 4.4 / 9.6MB | geo 库（模块现有的与包内**不同源**，可不跟） |

**必须同批替换** `FlClashCore` + `libconcord_tsnet.so`。后者有 `cts_abi_version` 与共享内存 ring buffer 布局校验，单换 core 会崩或拒载。

**glibc 不在包里**：模块自带 Ubuntu 24.04 的 GLIBC 2.39，而 core 最高正好要求 2.39（零余量）。新版 core 若用 2.40+ 符号，得连 libc 一起换。

界面「更新」页已接好，后台是 `proxy.sh concord-check / concord-info / concord-update / concord-update-bg`。

## 二、启动参数

`scripts/ts-concord-service.sh` 的启动命令带两个参数：

    setsid "$LOADER" --library-path "$CD/lib" "$BIN" run \
      -c "$CDH/config.yaml" -d "$CDH" \
      --memory-watchdog --memory-report-only >> "$LOG" 2>&1 &

`concord run --help` 暴露的全部参数：

| 参数 | 说明 |
|---|---|
| `-c / --config` | 配置文件路径 |
| `-d / --directory` | home 目录（geo、provider 缓存） |
| `--memory-watchdog` | 按系统**可用内存**判断的看门狗（Available 模式） |
| `--memory-limit <bytes>` | 进程内存上限，超限会**主动断连接** |
| `--memory-safety-margin <bytes>` | 看门狗安全余量 |
| `--memory-report-only` | 只记录内存压力，不断连接 |

当前跑 report-only，日志里能看到：

    [INFO] [OOM] memory watchdog started policy=Available report_only=true

想真正干预就把 `--memory-report-only` 去掉并加 `--memory-limit`，但那样超限会断连接，要先观察一段时间。

## 三、配置项（config/concord.yaml）

### 已启用

| 键 | 值 | 作用 |
|---|---|---|
| `log-level` | `warning` | info 会为每条连接写一行日志（约 2.5MB/小时），warning 只留告警 |
| `tcp-concurrent` | `true` | 域名解析出多 IP 时并发拨号取最快（FlClash 自身默认开） |
| `unified-delay` | `true` | 延迟剥离协议握手开销，避免 url-test 挑到"握手少但链路慢"的节点 |
| `find-process-mode` | `off` | 本模块无 PROCESS-NAME/PATH 规则，关掉省每条连接一次进程查找 |
| `stack` | `system` | **concord 只实现 system**；gvisor/mixed/mips 是 mihomo 概念，写在这里完全不生效 |
| `interface-name` | `wlan0` | 启动时由脚本按检测结果自动改写 |
| `tun.device` | `concord0` | TUN 设备名，路由脚本写死了它 |
| `tun.auto-route` | `false` | 路由全交给 `config/concord-route.sh` 管（Android 的 TUN 是 linkdown，必须 onlink） |
| `route-address` / `route-exclude-address` | `0.0.0.0/0` + `::/0` | 配合 auto-route:false，告诉核心别自己动路由 |

### 可启用（二进制里确认键存在，尚未开）

| 键 | 建议值 | 说明 | 顾虑 |
|---|---|---|---|
| `keep-alive-idle` | 600 | TCP 空闲多久后可回收 | 需观察长连接复用会不会受影响 |
| `keep-alive-interval` | 30 | keepalive 探测间隔 | 同上 |
| `geo-auto-update` | `true` | geo 库自动追新 | 会周期性联网下载 |
| `geo-update-interval` | 24 | 更新间隔，**单位是小时**（默认 24） | 同上 |
| `sniffing` | — | 域名嗅探，分流更准 | 需额外配 `sniff:` 段，会动分流逻辑 |
| `routing-mark` | — | 给核心流量打 fwmark | 我们用 ip rule 已解决，加这个可能冲突 |

**默认值（从 `/configs` 实测）**：`keep-alive-idle: 0`、`keep-alive-interval: 0`（0 = 禁用）、`geo-auto-update: false`、`geo-update-interval: 24`、`sniffing: false`、`routing-mark: 0`。

### 已确认不支持

- `gvisor` / `mixed` / `mips` —— `strings FlClashCore | grep gvisor` 结果为 **0**
- `global-client-fingerprint` —— 社区文档标注已从 Concord 移除

## 四、REST API（实测结果）

基址 `http://127.0.0.1:9090`，`secret: ""` 无需认证。

**路径必须写全，少一层就 404**（`/providers` 是 404，`/providers/proxies` 才是 200）。

| 路径 | 状态 | 返回 / 用途 |
|---|---|---|
| `/` | 200 | 根路径 |
| `/version` | 200 | `{"meta":true,"version":"v0.1.0"}` |
| `/configs` | 200 | **完整生效配置**，可核对配置有没有真的生效 |
| `/connections` | 200 | 连接列表，`ts_req_stats.js` 在用 |
| `/traffic` | 200 | `{"up","down","upTotal","downTotal"}`（**核心自身**流量，非全机） |
| `/memory` | 200 | `{"inuse":74452992,"oslimit":0}`，**SSE 流式** |
| `/proxies` | 200 | 节点 |
| `/rules` | 200 | 规则列表 |
| `/group` | 200 | 策略组 |
| `/providers/proxies` | 200 | **订阅 provider**（节点数、延迟历史）← `subinfo` 在用 |
| `/providers/proxies/{name}` | 200 | 单个 provider |
| `/providers/rules` | 200 | 规则集 provider（本模块没配，返回 `{"providers":{}}`） |
| `/logs` | 200 | 日志流 |
| `/dns/query` | 200 | DNS 查询测试 |
| `/restart` `/upgrade` | 501 | 声明了但没实现 |

**确实不存在的**：`/stats` `/runtime` `/tailscale` `/mesh` `/cache` `/events` `/heartbeat` `/connect`

**为什么 `/tailscale` 拼不出来**：`RuntimeStats`、`TailscaleStats`、`ConnectionStats` 这些是核心**内部 RPC 层**的结构体名（`answered by the RPC layer`、`message does not fit a frame`、`concord-ipc/1`），走的是带 session token 的 IPC 通道，不是 HTTP。所以组网状态只能继续从日志 `grep 'state: [A-Za-z]+'` 解析。

**`/memory` 的坑**：SSE 流，约 1~2 秒推一条，`curl -m 1/2` 只能拿到第一行（`inuse:0`），要 `-m 3` 才有真值。而且数值和 `ps` 的 RSS 基本重合（74MB vs 72MB），**接入价值低，已放弃**。

**观望项**：`/tailscale`、`/mesh`、`/runtime` 目前没有，等下个内核版本再看会不会补。

## 四之二、已接入的 API

`proxy.sh subinfo` —— 从 `/providers/proxies` 提取：

```
COUNT=29                                  节点总数
TRAFFIC=剩余流量：138.78 GB                机场流量信息节点
EXPIRE=套餐到期：长期有效                   机场到期信息节点
```

机场普遍把流量/到期做成"信息节点"塞进订阅，所以能从节点名里抓出来。
服务主循环每 300 秒刷新一次，写到 `/data/local/tmp/ts_subinfo`。

## 五、内核内置但模块用不到

从 `strings` 挖到一整套 **MITM 框架**：证书管理、`MitmRuleSet`、`MitmScript`、body 改写、`MitmRateBucket`，还内置 **QuickJS 脚本引擎 + jq**。功能很全，但需要证书链和额外配置，对纯代理场景是纯负担，不碰。

## 六、脚本部署规则

- 服务脚本**两份必须同步**：
  - `scripts/ts-mcp-service.sh`
  - `/data/adb/service.d/ts-mcp-service.sh`（开机跑的是这个）
- watchdog：改完 `scripts/ts_mcp_watchdog.sh` 后要同步到 `/data/local/tmp/ts_mcp_watchdog.sh`
  （`service.sh` 启动时按 md5 比较后自动复制，手动改时别忘）
- 核心启动脚本：`scripts/ts-concord-service.sh`（只有一份）

## 七、状态文件

| 用途 | 路径 |
|---|---|
| 服务状态 | `/data/local/tmp/ts_mcp_service.status` |
| 已装内核版本 | `concord/installed.meta`（TAG / SHA256 / COREMTIME） |
| 断网保护标记 | `/data/local/tmp/ts_bypass.on` |
| 卡死现场快照 | `/data/local/tmp/ts_stuck/`（负载 > 2×核数触发，留最近 5 份） |
| 模块内存合计 | `/data/local/tmp/ts_mem_status`（单位 KB） |
| 订阅信息 | `/data/local/tmp/ts_subinfo`（COUNT/TRAFFIC/EXPIRE，300s 刷新） |
| 核心日志 | `/data/local/tmp/ts-concord.log`（超 5MB 轮转为最后 1MB） |
| 服务日志 | `/data/local/tmp/ts-mcp-service.log` |
| watchdog 日志 | `/data/local/tmp/ts-mcp-module.log` |

## 九、UI 直连核心 API（2026-12-15）

核心 API 的 CORS 是 `access-control-allow-origin: *`，WebUI 可以**直接 fetch**，不必经过 `ksu.exec`。

**为什么重要**：`ksu.exec` 是同步阻塞的，每次调用界面都会发涩。凡是能从 API 拿到的数据都该走 fetch。

| 页面 | 数据来源 |
|---|---|
| 首页 实时速度 / 流量 | fetch `/traffic` + `/connections`，失败自动回退 ksu.exec |
| 流量详情页 | 同上 |
| 请求页 域名/IP 排行 | **只能读 `ts_req_stats.json`**——历史累加，API 给不了 |
| 订阅页 剩余流量/到期 | 读 `ts_subinfo`（服务端每 300s 从 `/providers/proxies` 刷新） |

### 两个踩过的坑

**1. `/traffic` 是 chunked 流**
每秒推一条、永不结束，`r.json()` 会一直等下去。必须读到第一块就 `cancel`，见 `apiJson()`。

**2. 子页异步竞态导致"要返回两次"**
`openTrafficPage` 先 `openSub` 压一层显示"读取中"，回调里再 `openSub(..., replace)` 替换。若用户中途返回，栈已清空，`replace` 条件不成立 → 走 else 分支重新 push + pushState → **页面又弹回来**。
解法：`_subSeq` 会话序号，`closeSub` 和 `popstate` 真正关闭页面时递增；异步回调先比对，序号变了就丢弃结果。

其他"先显示读取中、再异步渲染"的页面都可能有同样竞态，改的时候记得套这个守卫。

### 请求页轮询

5 秒 → **5 分钟**（300000ms）。数据是历史累加，不需要实时。
但服务端累加器必须保持 30 秒：再慢会漏掉活不到下一次扫描的短连接。

## 十、端口反代已下线（2026-12-15）

组网改由 Concord 的 TUN 直连接管 `100.64.0.0/10` 后，原来的「本地端口 → tailnet 服务」反代就成了多余的一段中转，整体移除。

**删掉的东西**

| 位置 | 内容 |
|---|---|
| `scripts/ts_mcp_proxy.js` | Node 反代进程（监听 13102 锚点，经 SOCKS5 1080 转发） |
| `config/targets.json` | 映射表（socks5Host/Port、idleTimeout、healthCheck*、targets 数组） |
| `config/concord.yaml` | `socks-in` 入站（1080）；`http-in`（1081）保留 |
| `ts-mcp-service.sh` | `start_proxy`、`mt_probe_*` 多目标探测、SOCKS5 健康检查、1080/13102 判活 |
| `ts_mcp_watchdog.sh` | 1080 端口判活 → 改用核心 API 9090 |
| WebUI | 端口映射页、映射编辑/删除、全局设置的 SOCKS5 参数、备份与恢复、仪表盘「网络接管」卡 |

**健康检查怎么变的**

原来是三层：L1 本机网络 → L3 SOCKS5 握手 → L2 经 SOCKS5 打对端 3000。现在：

- **e2e**：`curl -H @curl_headers.conf http://100.100.100.100:3100/health`，直连，不再加 `--socks5-hostname`
- **L2**：直连 `$TS_IP:3000`（对端存活探针）
- **L3**：读核心日志末条 `state: Running` 判组网状态（`tailnet_alive`），不依赖对端

归因矩阵不变：3000 通 + 3100 挂 → 对端 MCP 服务问题，本地不重启；都不通 → 看 tailnet 状态，Running 判对端下线，否则重启核心。

**注意**：`ui_state` 里原来 `cat targets.json` 那一段换成了空段占位。WebUI 的 `parseAll` 按段序号取数（`parts[2]` 版本、`parts[4]` watchdog、`parts[7]` 内存），少一段会让后面全部错位，所以不能直接删。

**如果将来要恢复反代**：从备份里取回 `ts_mcp_proxy.js` + `targets.json`，并把 `concord.yaml` 的 `socks-in` 监听加回 1080。

## 十一、卡死排查：内核 panic 根因（2026-12-16）

### 现象

模块开着打游戏，还没进对局就卡死黑屏、随后重启；关掉模块打游戏正常。

一开始按"负载过高"查（load 冲到 109、CPU 内核态 99%），方向错了 —— **真正发生的是内核 panic，不是卡顿**。

### 证据

panic 日志副本在 `/data/persist_log/backup/SYSTEM_LAST_KMSG.txt`：

```
Kernel panic - not syncing: Handle a watchdog bite! - Falling back to kernel panic!
msm_watchdog 17600000.qcom,wdt: Causing a QCOM Apps Watchdog bite!
dump-reason-pidbuffer: PID 31113, Process Name: tokio-rt-worker
CPU0-7 next event is 939520000000          ← 8 个 CPU 都停在 bark 同一时刻
Watchdog work is pending at CPU(3)
```

`tokio-rt-worker` 是核心的 Rust 运行时线程 —— panic 那一刻 CPU 上跑的就是它。

重启计数：`persist.sys.oplus.total_abnormalreboot_count: total_9_dump_8_pmic_1`
（9 次异常重启，8 次 `dump` = 内核崩溃）。当晚 23:08 / 23:33 / 23:37 / 23:53 各一次。

panic 前 10 秒内核日志完全静默，8 个 CPU 的 next event 全部等于 bark 时间戳 —— 整机没有任何工作推进，不是"忙死"，是"卡死"。

### 根因（三层叠加，缺一层都不会触发）

**第一层：`detect_iface` 的判据对移动数据口完全失效**

原判据 `ip -o link show | grep 'state UP'`。实测（WiFi 关闭、移动数据可用时）：

```
wlan0        flags=<NO-CARRIER,BROADCAST,MULTICAST,UP>   无 IPv4（已关）
rmnet_data3  flags=<>                                   有 10.88.52.30，ping 223.5.5.5 通
```

rmnet 是点对点链路，内核报的 state/flags 跟"能不能出网"没关系，连 UP 位都没有也可能完全可用。于是检测永远失败 → 回退绑死配置里的 `interface-name` → 核心拿一块**已经断开的网卡**去 bind。

后果链：每条连接报 `interface wlan0 not found` → 全机 DNS 走核心 DoH，一起超时 → 所有 App 请求堆在核心里等超时 → 内核态 CPU 打满 → QCOM 看门狗 bite → panic。

**第二层：健康检查间隔 180 秒**

`proxy/sync.conf` 里 `HEALTH=180`，主循环一轮 3 分钟才探测一次。而 panic 只需要几十秒 —— 等它反应过来已经重启了。

（启动日志里的 `interval:30s` 只是变量默认值，实际用的是 `_hi=$(sync_iv HEALTH 30)` 读到的 180。）

**第三层：统计函数把主循环拖到 4 分钟**

`group_delay_stats`（节点测延迟 `curl -m 10`）、`sub_stats`、`auto_update_check`、`netcheck_stats`、`ui_state`（两次 `proxy.sh` + `curl -m 3`）全部串在前台。实测 01:00:42 起动、01:03:46 才轮了一圈 —— 关 WiFi 发生在 01:01，中间两分多钟健康检查一次都没跑。

### 修复

| 文件 | 改动 |
|---|---|
| `scripts/ts-concord-service.sh` | `detect_iface` 判据改为「有 IPv4 + 该网卡真能 ping 通」；分两阶段（先等地址再验证），避免 ping 超时被轮次放大；结果写入 `/data/local/tmp/ts_concord_iface` 供服务层判断 |
| `scripts/ts-mcp-service.sh` | ① 每轮检查「核心绑定的网卡还有没有 IPv4」，**且必须存在另一块能出网的网卡**才重启（否则空转）；② 加 DNS 探针打核心 `/dns/query`，连续两次无 Answer 就重启；③ 健康检查间隔封顶 30s；④ 统计类任务全部挪到后台（标志文件防堆积），前台只留 `health_check`；⑤ 启动时清理后台标志（防止 kill -9 后永久跳过 UI 刷新） |
| `config/concord.yaml` | 删掉 `auto-detect-interface`（顶层和 `tun:` 段都试过，核心一律报 `unknown key`，它根本没有这个能力） |

### 验证（实测）

```
01:10:07  关 WiFi
01:10:15  HEALTH: 核心绑定的 wlan0 已无 IPv4，但 rmnet_data4 可用 → 重启核心换网卡
01:10:49  bound=rmnet_data4 up, api=200, no restart
```

检测 8 秒、切换 24 秒内完成，全程无 panic（uptime 78 分钟未断）。反向再开 WiFi 也自动切回 wlan0。用户实测确认切到移动数据后网络正常。

### 排查时踩过的坑

- **别信"负载高"**：load 109 是结果不是原因。真正信号是 `Kernel panic`、`watchdog bite` 和 panic 前 10 秒的日志静默。
- **`ip -o link` 的 flags 不能用来判网卡可用性**，尤其是 rmnet。只有真正 ping 一次才知道。
- **改完脚本要重启服务进程**才生效。中途有一次断网排查其实是旧进程还在跑旧代码，白折腾了一轮。
- **`grep -c "A\|B"` 在 busybox grep 下行为不可靠**，检查代码是否存在时分开 grep。
- 后台任务的标志文件必须在启动时清，否则服务被强杀后永久残留。

## 八、调试

`adb connect 127.0.0.1:5554` —— 本地回环，不依赖网络

路由上走 `rule 0: from all lookup local` + `local 127.0.0.0/8 dev lo`，任何默认路由/TUN 改动都碰不到它。

备用：DSH Go 的 Android Shell（Shizuku 模式）。

## 十二、mihomo 网卡移除（2026-12-18）

concord 只有一张网卡 `concord0`，默认路由与 tailnet 流量共用它，不需要额外的 mihomo TUN。

**移除内容**

| 位置 | 处理 |
|---|---|
| `mihomo/` 整个目录（172MB） | 已删除，模块 378MB → 206MB |
| WebUI「虚拟网卡 · Mihomo」开关 | 删除，改为 concord0 只读状态 |
| WebUI「虚拟网卡 · Tailscaled」开关 | 删除（concord 下不存在 tailscale0） |
| WebUI「代理设置」页 | 改为只读展示 concord 实际参数 |
| `proxy.sh cmd_set_tun` | 加二进制存在性兜底，缺失时直接返回成功 |

**为什么 concord 不依赖 mihomo/**

concord 有独立的 home 目录，自带 geo 库与订阅缓存：

    concord/home/GeoSite.dat
    concord/home/geoip.metadb
    concord/home/providers/       ← 订阅缓存
    concord/home/config.yaml      ← 实际生效配置

**回退**

工作区备份 `backup/mihomo-20261218.tar`（180MB）
SHA256 `71aa6ee3a79d77a0ddab80db876e10b5876fcc9b1ccb2a7a294806be3938c1e9`
解压回模块根目录即可恢复旧引擎（同时把 `config/engine.conf` 置 0）。

**注意**：`engine.conf=0` 现在会失败（mihomo 二进制不存在），concord 是唯一可用引擎。
