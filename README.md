# 网络代理（KernelSU 模块）

![界面预览](docs/images/preview.jpg)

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
- **adblock**：rule-provider 域名 / classical 规则集双重拦截
- **无线调试**：可信 WiFi 自动开启 ADB 的授权管理
- **看门狗**：核心卡死自愈（队列积压 + API 无响应 → 自动重启）

## 安装

1. 从 [Releases](https://github.com/lwy521/KernelSU-Proxy/releases) 下载 `ts_mcp_gateway-*.zip`。
2. KernelSU 管理器 → 模块 → 从本地安装，选择该 ZIP。
3. 重启设备，模块开机自动拉起。

本 ZIP 已包含运行所需全部二进制（Concord 核心 + node 运行时 + GEO 资源），
装完即可用，无需额外下载。

## 使用

1. WebUI 里填入自己的订阅 URL（订阅页，或 `config/concord.yaml` 的
   `proxy-providers.sub.url`）。
2. 选择节点与分流模式（全局 / 规则 / 直连）。
3. 需要应用级排除时，在 WebUI 的应用列表里勾选（底层用 ip rule 绕过）。

## 可选配置：对端探针

看门狗默认只做本机自检（进程 / 核心 API / 组网状态），**开箱即用无需配置**。

若想额外监测 tailnet 里另一台机器是否在线，把探针地址指向它：

| 位置 | 变量 | 说明 |
|---|---|---|
| `scripts/ts-mcp-service.sh` | `TS_IP` | 对端 tailnet 地址，默认 `100.64.0.1`（占位，不探测） |
| `scripts/ts_mcp_watchdog.sh` | `PROBE_HOST` | 同上；亦可用环境变量 `TS_PROBE_HOST` 覆盖 |

两者仍是默认占位值时，模块会跳过对端探测、不报警；填了地址才会真正探测
并在对端掉线时记录 `PEER_DOWN`。

## 模块结构

```
service.sh                  # 开机自启入口
action.sh                   # KernelSU Action 按钮
module.prop                 # 模块信息
module.yaml                 # KernelSU Modules 上架元数据
config/
  concord.yaml              # 核心配置模板（订阅 URL 需自行填入）
  proxy.sh                  # WebUI 后端命令入口（status/sub/geox/...）
  concord-route.sh          # TUN 路由与 ip rule 维护
  tun.conf                  # TUN 默认参数
scripts/
  ts-concord-service.sh     # Concord 核心启停
  ts-mcp-service.sh         # 引擎编排
  ts_mcp_watchdog.sh        # 看门狗
  applabel.js               # 应用列表（包名→中文名）
  applabels.sh              # 应用列表生成入口
  ts_req_stats.js           # 连接级流量统计
webroot/index.html          # WebUI 单页
proxy/                      # 运行时状态 conf（端口/模式/排除清单）
concord/                    # Concord 核心二进制与 GEO 资源
native/                     # node 运行时
docs/                       # 设计文档与截图
```

## 已知限制

- KernelSU WebUI 的 `ksu.exec` 是同步阻塞调用：所有联网或长任务
  必须后台化 + 轮询，否则 UI 前台卡死（本模块已全面改造）。
- concord standalone 不支持 `tun.exclude-package`，应用排除用
  ip rule 绕过实现。
- watchdog 被 `kill -TERM` 杀不死（有 trap），需 `kill -9` + 清锁。
- 仅支持 arm64-v8a。

## License

MIT
