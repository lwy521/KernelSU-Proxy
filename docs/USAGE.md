# 使用与收尾指南（v9.0 / Concord）

当前状态：concord 已部署并在运行，代理侧全部可用；
**只剩组网登录**这一步需要人工完成（需要 tailscale 账号）。

## 一、完成组网登录（唯一剩余步骤）

1. 打开模块网页（KernelSU 里点 `<>` 图标），**刷新一次**
2. 找到「组网」卡片，会显示：

```
组网未登录 · 状态 NeedsLogin
[ 点击登录 Tailscale ]
https://login.tailscale.com/a/xxxxx
```

3. 点按钮（或手动复制链接到浏览器）
4. 浏览器里**先登录 tailscale 账号**，再确认授权
5. 设备会以 `ts-mcp-gateway` 名字加入 tailnet

也可以用命令行拿当前链接：

```sh
sh /data/adb/modules/ts_mcp_gateway/config/proxy.sh login-url
```

> 注意：链接每次重启核心都会变；界面会自动取最新的，不用记。
> 登录状态会持久化到 `concord/home/tailscale/`，以后重启不需要再登。

## 二、验证组网是否生效

```sh
# 组网状态应为 Running
grep 'state:' /data/local/tmp/ts-concord.log | tail -1

# 端口反代目标应能连通（不再 timeout）
curl -s http://127.0.0.1:13102/health
```

## 三、启用模块（开机自启）

模块目前是**禁用**状态（`disable` 文件存在）。
concord 进程仍在跑，但重启手机后不会自动启动。

在 KernelSU 里启用模块后重启，即走完整自启链路：

```
KSU → service.sh → service.d/ts-mcp-service.sh → concord + 路由 + 反代 + watchdog
```

该链路已实测通过。

## 四、回滚到旧内核（万一要切回 mihomo）

```sh
echo 0 > /data/adb/modules/ts_mcp_gateway/config/engine.conf
sh /data/adb/modules/ts_mcp_gateway/scripts/ts-concord-service.sh stop
sh /data/adb/service.d/ts-mcp-service.sh
```

切回 concord：`echo 1 > .../config/engine.conf` 再重启服务。

旧内核文件（mihomo 172MB、native 94MB）都还在，随时可回退。
确认长期稳定后可删这两个目录，省约 266 MB。

## 五、日常维护

- 核心日志：`/data/local/tmp/ts-concord.log`，超 5MB 自动轮转为 1MB
- 服务日志：`/data/local/tmp/ts-mcp-service.log`
- 模块状态：`sh /data/adb/modules/ts_mcp_gateway/scripts/ts-concord-service.sh status`
- 模式切换、节点选择、规则编辑：网页界面里操作（已适配 concord）
