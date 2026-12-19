# 端口反代链路验证方法（不依赖 tailnet）

组网未登录时也能验证 `ts_mcp_proxy.js` 的转发链路是否完好——把某个 target
临时指向本机回环上的测试服务即可。

## 步骤

1. 起本地测试服务（模块自带 node 需要带库路径）：

```sh
setsid env LD_LIBRARY_PATH=/data/adb/modules/ts_mcp_gateway/native/lib \
  /data/adb/modules/ts_mcp_gateway/native/bin/node /data/local/tmp/testysrv.js \
  > /data/local/tmp/testysrv.log 2>&1 &
```

`testysrv.js`：

```js
require('http').createServer((q,s)=>{
  s.writeHead(200,{'Content-Type':'text/plain'});
  s.end('PROXY-OK:'+(q.url||'/'));
}).listen(19999,'127.0.0.1');
```

2. 把任意一个 target 的 `remoteHost/remotePort` 改成 `127.0.0.1:19999`（改前先备份
   `targets.json`），重启反代进程让配置生效。

3. 通过该 target 的本地端口访问：

```sh
curl -s http://127.0.0.1:13104/via-proxy
```

## 实测结果（2026-12-15）

```
[proxy:ssh] node listening on 127.0.0.1:13104 -> socks5://127.0.0.1:1080 -> 127.0.0.1:19999
[proxy:ssh] health UP (8ms)

经 13104 转发  -> PROXY-OK:/via-proxy
直连对照       -> PROXY-OK:/direct
```

说明完整链路 `client → 13104 → node反代 → socks5 1080 → concord → 目标:19999` 通畅。

tailnet 目标（100.x）未验证的部分只剩「最后一跳」，那是组网登录后才能连通的，
与反代机制无关。验证完记得还原 `targets.json` 并重启反代。

## 注意

`node` 二进制在 Android 上依赖模块自带的 `native/lib`（缺 `libz.so.1` 会报
`CANNOT LINK EXECUTABLE`），必须带 `LD_LIBRARY_PATH` 才能直接调用。
