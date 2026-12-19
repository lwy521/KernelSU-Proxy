# 回滚到旧内核（mihomo + tailscaled）

## 一键切回

```sh
echo 0 > /data/adb/modules/ts_mcp_gateway/config/engine.conf
# 停掉 concord 并清路由
sh /data/adb/modules/ts_mcp_gateway/scripts/ts-concord-service.sh stop
# 重启服务（会按 engine.conf 走旧内核）
sh /data/adb/service.d/ts-mcp-service.sh
```

切回 concord：

```sh
echo 1 > /data/adb/modules/ts_mcp_gateway/config/engine.conf
sh /data/adb/service.d/ts-mcp-service.sh
```

## 注意

- `engine.conf` 内容：`1` = concord（默认），`0` = mihomo + tailscaled
- 切到 0 之前务必先停 concord，否则两者会抢 7890/9090 端口
- 旧内核的文件都还在（mihomo/ 172MB、native/ 94MB 未删除），确认稳定后可删
