# Concord 核心移植（v9.0）

用 FlClash v0.9.6-pre.4 的 Concord 核心替代 tailscaled + mihomo 双进程。

## 架构

```
之前：tailscaled(1080) + mihomo(7890/9090) + node反代(13102+)  = 3 进程
现在：concord(1080/1081/7890/9090/TUN/组网) + node反代        = 2 进程
```

## 运行时

官方 `linux-arm64` 二进制 + 自带 glibc（5MB），在 Android 原生跑，不用 proot、不编译 Rust。

```
concord/
├── FlClashCore            31MB
└── lib/
    ├── ld-linux-aarch64.so.1
    ├── libc.so.6 / libm.so.6 / libstdc++.so.6 / libgcc_s.so.1
    └── libconcord_tsnet.so   16MB，组网必需，缺了 tailscale 起不来
```

启动：`ld-linux --library-path ./lib ./FlClashCore run -c home/config.yaml -d home`

## 三个关键点（都已验证）

### 1. Android TUN 路由必须 onlink

TUN 接口是 linkdown 状态，`ip route add default via <gw> dev <tun>` 会报
`Network is unreachable` / `No route to host`，IPv4 和 IPv6 都一样，必须加 `onlink`。

concord 不加 onlink，所以配置里用「显式 route-address 再全量 exclude」把范围减为空：

```yaml
tun:
  auto-route: false
  route-address: [0.0.0.0/0, "::/0"]
  route-exclude-address: [0.0.0.0/0, "::/0"]
```

路由由 `config/concord-route.sh` 管理（含 `ip rule pref 10000`，因为 Android 默认
pref 11000 会让 root 流量先走 wlan0 表）。

### 2. IPv6 fake-ip 必须落在 TUN 网段内

默认 fake-ip6 是 `2001::1/64`，不在 TUN 的 `fdfe:dcba:9876::/126` 内，
流量进不了核心 → 访问 Google 等站点超时。必须显式配：

```yaml
dns:
  fake-ip-range: 198.19.0.1/16      # 避开 TUN 的 198.18.0.1/30
  fake-ip-range6: "fdfe:dcba:9876::/64"
```

### 3. 进程名是 loader 不是 FlClashCore

```sh
ps -A -o args | grep -F "FlClashCore run"    # 正确
pidof FlClashCore                            # 抓不到，会残留多实例抢端口
```

## 兼容性

- Clash REST API 完全兼容：`/version` `/proxies` `/configs` `/rules` `/connections` `/providers`
- 节点切换 `PUT /proxies/PROXY` 返回 204 正常
- 保留 socks 1080 入站（端口反代脚本 ts_mcp_proxy.js 无需改动）
- 订阅里的「剩余流量」等伪节点必须用 `exclude-filter` 排除，否则 url-test 会选中它们

## 已知问题

- tsnet 登录无法复用 tailscaled 的 state（tsnet 只写精简 state，必须交互登录或 authkey）
- url-test 组在节点实际连接失败时不立即切换（按 interval 测速），偶发超时

## 开机自启链路（已实测）

```
KSU 开机 → service.sh(模块入口)
         → 部署 scripts/* 到 service.d
         → 启动 service.d/ts-mcp-service.sh
         → start_tailscaled() 改走 concord 分支
         → ts-concord-service.sh start（起 concord + 加路由）
         → 启动 watchdog 常驻监护
```

实测日志：

```
=== module boot start (v6.0 native) ===
service.d version: 8.12
skip service script deploy (identical content)
service started pid=7735
launcher alive after 5s
=== module boot done ===
```

之后进程为：`service.d/ts-mcp-service.sh`(主) + `ld-linux...FlClashCore run`(concord)
+ `ts_mcp_watchdog.sh`(看门狗)，单例锁持在 7735。

## 功能验收（2026-12-15 实测）

| 项目 | 结果 |
|---|---|
| IPv4 代理（Google） | 204 |
| IPv6 代理 | 204 |
| 国内直连（百度） | 200 |
| socks5 1080 | 200 |
| REST API 9090 | 200 |
| 端口反代 13102 监听 | ✅ |
| 崩溃自动恢复 | ✅ 杀掉 concord 后自动重启 |
| 模式切换 rule↔global | ✅ |
| 界面自定义规则 | ✅ 注入生效 |
| 开机自启全链路 | ✅ |

## 崩溃恢复实测（2026-12-15）

连续强杀 concord 两次，均在 45 秒内自动拉起（实测更快），网络随之恢复：

```
[02:27:56] Starting Concord (tailscale+proxy+tun, single process)
[02:27:57] concord started
[02:28:40] Starting Concord (tailscale+proxy+tun, single process)
[02:28:41] concord started
```

恢复后 `google=204 / 0.52s`、`baidu=200`。

watchdog 带退避，不会无限重启：

```
[watchdog] RESTART ready in 23s (pid=16620)
[watchdog] restart ok, next allowed in 60s (level=1)
```

## 日志与磁盘

| 项 | 实测 |
|---|---|
| `ts-concord.log` | 运行 1.5 小时约 193 KB |
| 服务/模块日志 | 92 KB / 20 KB |
| `concord/home` | 约 12 MB（GeoSite 4MB + geoip 8MB，核心自动下载） |
| 模块总体积 | 332 MB（concord 64 + mihomo 172 + native 94，后者可回收） |

核心日志已加轮转：超过 5 MB 只保留最后 1 MB。实测造 8 MB 日志后重启，
轮转为 1025 KB 并记录一行 `log rotated`。
