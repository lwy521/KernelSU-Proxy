# 界面命令在 concord 模式下的兼容性

`config/proxy.sh` 是网页界面调用的命令入口。以下是逐条实测结果（2026-12-15）。

## 完全兼容（走 Clash REST API，与 mihomo 一致）

| 命令 | 说明 |
|---|---|
| `status` | 状态快照，版本/栈类型已改为 concord 真值 |
| `nodes` | 节点列表（含伪节点过滤） |
| `provider` | 订阅详情、流量用量 |
| `rules-get` | 用户自定义规则读取 |
| `fixed-node` | 固定/取消固定节点 |
| `mode-bg` | 模式切换 rule/global/direct（写 concord.yaml 后重启） |
| `set-port` | 端口修改（同步 mixed-port 后重启） |
| `healthcheck` | 触发健康检查 |
| `geox` | geo 数据更新 |
| `logstat` | 日志文件统计 |
| `set-interval` | 自动更新间隔 |
| `login-url` | **新增** 取组网登录链接 |

## 已适配（concord 模式下改走等价实现）

| 命令 | 处理 |
|---|---|
| `restart` | 改重启 concord（loader 进程） |
| `escaped-sync` | 只落文件，**不重启核心**（escaped 是 mihomo 广告拦截，concord 不读） |
| `ts-ping` | 改用 socks 代理做 TCP 可达性探测（无 ICMP，语义一致） |
| `ts-netcheck` | 返回 concord 组网状态 |

## 不适用（concord 没有对应概念，已跳过调用）

| 命令 | 原因 |
|---|---|
| `kernel-check` / `kernel-update` | mihomo 内核更新，concord 版本随二进制走 |
| `tailscale-check` / `tailscale-update` | 不再有独立 tailscaled |
| `autoupdate` | concord 的 proxy-provider 自带 interval |
| `generate` | 生成的是 mihomo 配置，concord 用自己的 yaml |

## 进程识别注意

进程名为 **loader**，不是 FlClashCore：

```sh
ps -A -o args | grep -F "FlClashCore run"    # 正确
pidof FlClashCore                            # 抓不到 → 会残留多实例抢端口
```
