# KernelSU Web Proxy

> Android (KernelSU) 网络代理模块：单进程 Concord 核心（FlClash 内核）提供
> Tailscale 组网(tsnet) + 代理 + TUN 三合一，带完整 WebUI 可视化管理。
>
> 从 v7.0 的 mihomo + tailscaled 双进程方案演进为 Concord 单进程，
> 少一个常驻进程，CPU / 内存占用更低。

## 功能

- **Concord 单进程引擎**：tsnet 组网 + HTTP/SOCKS 代理 + TUN 全局接管
- **WebUI 管理**（KernelSU WebUI）：节点选择、分流规则、订阅管理、
  实时速度 / 连接 / 流量统计、应用级排除（ip rule 绕过）
- **订阅**：provider 自动更新、节点延迟测速、固定节点
- **GEO 资源**：geoip / geosite 按需下载与更新（引擎目录自动识别）
- **adblock**：rule-provider 域名 / classical 规则集 + hosts_blocker 双重拦截
- **无线调试**：可信 WiFi 自动开启 ADB 的授权管理
- **看门狗**：核心卡死自愈（队列积压 + API 无响应 → 自动重启）

## 模块结构

```
service.sh                  # 开机自启入口
action.sh                   # KernelSU Action 按钮
module.prop                 # 模块信息
config/
  concord.yaml              # 核心配置模板（订阅 URL 需自行填入）
  proxy.sh                  # WebUI 后端命令入口（status/sub/geox/...）
  concord-route.sh          # TUN 路由与 ip rule 维护
  tun.conf                  # TUN 默认参数
scripts/
  ts-concord-service.sh     # Concord 核心启停
  ts-mcp-service.sh         # 引擎编排（concord / 旧版 tailscaled+mihomo）
  ts_mcp_watchdog.sh        # 看门狗
  applabel.js                   # 应用列表（包名→中文名）
  applabels.sh                  # 应用列表生成入口
  ts_req_stats.js                # 连接级流量统计
webroot/index.html          # WebUI 单页
proxy/                      # 运行时状态 conf（端口/模式/排除清单）
docs/                       # 设计与迁移文档
hosts_blocker/              # hosts 去广告（独立自启）
```

## 使用

1. 安装模块到 KernelSU，重启后自动拉起。
2. WebUI 里填入自己的订阅 URL（`config/concord.yaml` 的
   `proxy-providers.sub.url`，或 WebUI 订阅页）。
3. 二进制（Concord 核心 / node）与 GEO 资源按需放置，不入库。

## 已知限制

- KernelSU WebUI 的 `ksu.exec` 是同步阻塞调用：所有联网或长任务
  必须后台化 + 轮询，否则 UI 前台卡死（本模块已全面改造）。
- concord standalone 不支持 `tun.exclude-package`，应用排除用
  ip rule 绕过实现。
- watchdog 被 `kill -TERM` 杀不死（有 trap），需 `kill -9` + 清锁。

## License

MIT
