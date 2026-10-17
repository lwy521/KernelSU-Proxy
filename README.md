# Tailscale MCP Gateway 通道服务 (v5.2)

> 手机 Operit 通过 Tailscale P2P 直连 Windows 备用通道，作为 Cloudflare 隧道的备用线路。
> 已通过 5 轮 DeepSeek 严格复审，最终复审无 P0/P1 阻断，实测双通道 HTTP 200。

---

## 项目简介

本服务在 **Android (KernelSU)** 上运行原生 `tailscaled`（userspace-networking + SOCKS5），
通过一个 **Node.js 多端口反代** 把手机本地端口转发到 Windows 上的远端服务，
让 Operit 走 Tailscale P2P 直连（~37-75ms）替代 Cloudflare 隧道（~800ms-1.5s）。

支持多目标转发：

| 本地端口 | 远端目标 | 用途 |
|----------|----------|------|
| `13102` | Windows `:3100` | Operit MCP Gateway 备用线路 |
| `13103` | Windows `:3000` | new-api 备用通道 |
| `1080` | — | tailscaled SOCKS5 代理（内部） |

可选开启 **Tailscale Funnel 公网**，把 new-api 暴露成公网域名。

---

## 架构图

```
┌─ 手机 (KernelSU) ────────────────────────────────────────┐
│                                                          │
│  Operit → 127.0.0.1:13102 (MCP 反代) ─┐                 │
│           127.0.0.1:13103 (new-api) ──┤                 │
│                                        ↓                 │
│                       SOCKS5 127.0.0.1:1080             │
│                            (tailscaled)                  │
│                                 │   ↑                    │
└─────────────────────────────────┼───┼────────────────────┘
                                   ↓   │ UDP P2P / DERP
                          ┌────────────┼────────┐
                          │ Windows (Tailscale) │
                          │  :3100 MCP Gateway  │
                          │  :3000 new-api      │
                          └─────────────────────┘

  Funnel 公网（可选）:
  公网 → https://<host>.<tailnet>.ts.net → 手机 tailscaled → :13103 → Windows:3000
```

---

## 文件结构

| 文件 | 运行位置 | 说明 |
|------|----------|------|
| `ts-mcp-service.sh` | `/data/adb/service.d/ts-mcp-service.sh` | 主服务脚本（开机自启 + 自愈 + 单例锁） |
| `ts_mcp_proxy.js` | rootfs `/home/operit/ts_mcp_proxy.js` | Node.js 多端口反代 |
| — | `/data/adb/modules/ts_mcp_gateway/` | KernelSU 模块（自包含部署） |
| — | `/data/adb/tailscale/` | tailscaled 二进制 + state + token |

关键文件路径：

| 文件 | 路径 |
|------|------|
| 主脚本 | `/data/adb/service.d/ts-mcp-service.sh` |
| KernelSU 模块 | `/data/adb/modules/ts_mcp_gateway/` |
| Node 反代 | rootfs `/home/operit/ts_mcp_proxy.js` |
| tailscaled | `/data/adb/tailscale/tailscaled` |
| state 持久化 | `/data/adb/tailscale/tailscaled.state` |
| 日志 | `/data/local/tmp/ts-mcp-service.log` |
| token | `/data/adb/tailscale/bearer_token.conf` (chmod 600) |
| 单例锁 | `/data/adb/tailscale/ts-mcp.lock.d/` |

---

## 快速部署

### 1. 手动部署（KernelSU service.d）

```bash
# 部署主脚本（root）
cp ts-mcp-service.sh /data/adb/service.d/ts-mcp-service.sh
chmod 755 /data/adb/service.d/ts-mcp-service.sh

# 部署 Node 反代到 rootfs
cp ts_mcp_proxy.js <rootfs路径>/home/operit/ts_mcp_proxy.js

# 启动（含单例锁，重复启动自动退出）
setsid sh /data/adb/service.d/ts-mcp-service.sh > /dev/null 2>&1 &
```

### 2. KernelSU 模块安装（推荐）

把本仓库打包成标准 KernelSU 模块 zip（`module.prop` + `service.sh` + `scripts/`），
在 KernelSU Manager 里安装。模块开机自动：

1. 部署主脚本到 `/data/adb/service.d/`
2. 部署反代到 rootfs `/home/operit/`（Operit 重装 rootfs 会自动补齐）
3. 等 rootfs + 网络就绪后拉起服务

### 3. 参数配置（重要！）

本仓库已**脱敏**，使用前需替换成你的真实值：

| 占位符 | 替换为 | 位置 |
|--------|--------|------|
| `__MCP_BEARER_TOKEN__` | 你的 MCP Gateway Bearer Token | `ts-mcp-service.sh`（或写入 token 文件） |
| `__TS_IP__` | 你 Windows 的 Tailscale IP | `ts-mcp-service.sh` + `ts_mcp_proxy.js` |

> token 优先级：若 `/data/adb/tailscale/bearer_token.conf` 已存在则读取该文件，
> 否则使用脚本内置默认值 `__MCP_BEARER_TOKEN__`。

---

## Operit MCP 配置（备用线路）

```json
{
  "mcpServers": {
    "本地服务-TS": {
      "endpoint": "http://127.0.0.1:13102/mcp",
      "connectionType": "bearerToken",
      "bearerToken": "<你的真实 token>"
    }
  }
}
```

---

## Funnel 公网模式（可选）

把 new-api 暴露到公网：

```bash
CLI=<rootfs>/usr/bin/tailscale
export LD_LIBRARY_PATH=<rootfs>/usr/bin:/system/lib64
S=/data/adb/tailscale/tailscaled.sock

# 开启（--bg 持久化到 state，重启自动恢复）
$CLI --socket=$S funnel --bg 13103

# 查看
$CLI --socket=$S funnel status

# 关闭
$CLI --socket=$S funnel --https=443 off
```

访问：`https://<hostname>.<tailnet>.ts.net`（实测公网 TTFB ~86-178ms）

---

## 自愈能力

```
每 30 秒 health_check:
  1. 1080 (tailscaled) / 13102 (proxy) 端口判活 → 死则重启
  2. 网络签名对比 (接口:IP，/proc/net/route 三级兜底) → 变化 → 重启 tailscaled 重建 P2P
  3. 端到端经 SOCKS5 探测 Windows 3100:
     - rc!=0（传输层失败）→ 隧道坏 → 连续 2 次重启 tailscaled+proxy
     - http 非 200（上游问题）→ 只 WARN 不重启（防重启风暴）
```

---

## 单例锁机制

用 **mkdir 原子锁**（`/data/adb/tailscale/ts-mcp.lock.d/`），防 service.d + 模块 + 手动三路并发启动。

- 禁用 `flock`（toybox 0.8.12 实测失效，全新文件也加锁失败）
- 僵死锁自动接管（`rm -f pid` → `rmdir` → `mkdir`）
- 空 pid 二次确认（防创建窗口误判）
- `/proc/<pid>/cmdline` 校验防 pid 重用
- 二次校验 pid == `$$` 防锁被偷

---

## 深度审核记录（DeepSeek 5 轮）

| 轮次 | 结果 | 修复要点 |
|------|------|----------|
| 1 | 13 条建议 | SOCKS5 粘包/背压/kill-0 误判/健康检查 |
| 2 | 22 条建议 | netstat 兜底/变量引号/网络基线 |
| 3 | 需修改 | kill_port_user /proc 兜底性能卡死 → 砍掉 |
| 4 | P0 修复 | mkdir 单例锁僵死接管 + proxy active 双递减/端口降级 |
| 5 | P0 重写 | socks5Connect 统一 fail/succeed 出口 + e2e 区分传输层/上游问题 + cmdline 防 pid 重用 + l2s 路径校验 |

**最终复审：可上线，无 P0/P1 阻断。**

---

## 性能对比

| 线路 | TTFB |
|------|------|
| Cloudflare 隧道 | ~800ms-1.5s |
| Tailscale P2P（Clash 关） | ~37-75ms |
| Tailscale DERP（Clash 开） | 1-3s |
| Funnel 公网（外部访问） | ~86-178ms |

> 注意：Clash/VPN 开启时 UDP 被劫持 → 退化 DERP（1-3s）；关闭后 P2P 直连。

---

## 安全说明

- token 外部化存储在 chmod 600 文件，不进日志/命令行
- e2e 检测用 header 文件方式（避免 `-H @-` 版本门槛 + ps 泄露）
- 本仓库已脱敏（token/IP 替换为占位符），公开安全
- 私有部署请务必替换为你自己的真实值，勿直接暴露 token

---

## 兼容性

- Android 已 root（KernelSU 3.x），`/data/adb/service.d` 可用
- Operit proot rootfs（Ubuntu），Node.js v24+
- tailscaled 静态 ARM64 二进制（v1.104+）

---

## 免责声明

本服务用于个人学习/自有设备管理的 MCP 通道备份，请遵守当地法律法规与 Tailscale 服务条款，勿用于非法用途或商业高频抓取。