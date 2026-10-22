#!/usr/bin/env node
/**
 * ts_mcp_proxy.js v2.0 — Tailscale 多端口反代
 *
 * 架构: 本地监听 -> SOCKS5(127.0.0.1:1080) -> Tailscale 对端
 *
 * v2.0 变更: 从单端口(13102)扩展为4端口转发表, 新增端口只需在 TARGETS 加一行
 *
 * 保持 v5.1 全部修复:
 *   - SOCKS5 握手完整处理 atyp 0x01(IPv4)/0x03(域名)/0x04(IPv6)
 *   - 粘包: 握手成功后 unshift 剩余 buffer, 不丢已到达数据
 *   - 背压: 用 pipe 天然处理, 不手动 pause/resume
 *   - 优雅退出: SIGTERM/SIGINT 统一处理
 *   - backlog 511 + setKeepAlive(30s) + setNoDelay
 *   - uncaughtException/unhandledRejection 兜底, 单连接错误不崩进程
 *   - 单端口 EADDRINUSE 只降级该端口, 不影响其他端口
 *   - IDLE_TIMEOUT 30min, 不误杀 SSE/长连接
 *
 * 部署注意: 需将 YOUR_TS_PEER_IP 替换为实际 Tailscale 对端 IP
 */
const net = require('net');

const SOCKS5_HOST = '127.0.0.1';
const SOCKS5_PORT = 1080;

// 转发目标表：新增端口只需在此加一行
const TARGETS = [
  { local: 13102, remoteHost: 'YOUR_TS_PEER_IP', remotePort: 3100, name: 'mcp-gateway' },
  { local: 13103, remoteHost: 'YOUR_TS_PEER_IP', remotePort: 3000, name: 'new-api' },
  { local: 13104, remoteHost: 'YOUR_TS_PEER_IP', remotePort: 7890, name: 'clash-proxy' },
  { local: 13105, remoteHost: 'YOUR_TS_PEER_IP', remotePort: 9097, name: 'clash-panel' }
];

const IDLE_TIMEOUT = 1800000; // 30min，SSE/长连接不误杀
const MAX_RETRY = 5;

let active = 0;

process.on('uncaughtException', (e) => {
  console.error('[proxy] uncaught:', e && e.message);
});
process.on('unhandledRejection', (e) => {
  console.error('[proxy] unhandledRejection:', e && e.message);
});

function socks5Connect(remoteHost, remotePort, cb) {
  const s = net.connect(SOCKS5_PORT, SOCKS5_HOST);
  let buf = Buffer.alloc(0), phase = 0, done = false, onData;

  const cleanupHandler = () => { if (onData) { s.removeListener('data', onData); onData = null; } };
  const fail = (e) => { if (done) return; done = true; cleanupHandler(); s.destroy(); cb(e); };
  const succeed = () => {
    done = true;
    cleanupHandler();
    s.setTimeout(0);
    cb(null, s);
    // 关键: 握手期间可能已收到业务数据, 必须 unshift 回去否则丢包
    if (buf.length) { const rest = buf; buf = Buffer.alloc(0); s.unshift(rest); }
  };

  s.setNoDelay(true);
  s.setKeepAlive(true, 30000);
  s.setTimeout(10000, () => fail(new Error('SOCKS5 timeout')));
  s.on('error', fail);
  s.on('close', () => { if (!done) fail(new Error('SOCKS5 closed before handshake')); });
  s.on('connect', () => s.write(Buffer.from([0x05, 0x01, 0x00])));

  onData = (chunk) => {
    buf = Buffer.concat([buf, chunk]);
    try {
      if (phase === 0) {
        if (buf.length < 2) return;
        if (buf[0] !== 0x05 || buf[1] !== 0x00) return fail(new Error('SOCKS5 auth fail'));
        buf = buf.subarray(2); phase = 1;
        const h = Buffer.from(remoteHost, 'utf8');
        const p = Buffer.alloc(2); p.writeUInt16BE(remotePort);
        s.write(Buffer.concat([Buffer.from([0x05, 0x01, 0x00, 0x03, h.length]), h, p]));
      }
      if (phase === 1) {
        if (buf.length < 4) return;
        if (buf[1] !== 0x00) return fail(new Error('SOCKS5 connect fail rep=' + buf[1]));
        const atyp = buf[3];
        let skip;
        if (atyp === 0x01) skip = 4 + 4 + 2;                                    // IPv4
        else if (atyp === 0x03) { if (buf.length < 5) return; skip = 4 + 1 + buf[4] + 2; } // 域名
        else if (atyp === 0x04) skip = 4 + 16 + 2;                               // IPv6
        else return fail(new Error('SOCKS5 bad ATYP ' + atyp));
        if (buf.length < skip) return;
        buf = buf.subarray(skip);
        phase = 2;
        succeed();
      }
    } catch (e) { fail(e); }
  };
  s.on('data', onData);
}

function createServer(t) {
  const server = net.createServer({}, (client) => {
    active++;
    client.setNoDelay(true);
    client.setKeepAlive(true, 30000);
    client.setTimeout(IDLE_TIMEOUT, () => client.destroy());
    client.on('error', () => {});
    let closed = false;
    let remote = null;
    function cleanup() {
      if (closed) return;
      closed = true;
      active--;
      client.destroy();
      if (remote) remote.destroy();
    }
    client.on('close', cleanup);
    socks5Connect(t.remoteHost, t.remotePort, (err, r) => {
      if (err || client.destroyed) { if (r) r.destroy(); cleanup(); return; }
      remote = r;
      remote.setNoDelay(true);
      remote.setKeepAlive(true, 30000);
      remote.setTimeout(IDLE_TIMEOUT, () => remote.destroy());
      remote.on('error', () => {});
      remote.on('close', cleanup);
      client.pipe(remote);
      remote.pipe(client);
    });
  });

  const retries = { n: 0 };
  server.on('error', (e) => {
    if (e.code === 'EADDRINUSE') {
      if (retries.n >= MAX_RETRY) {
        console.error('[proxy:' + t.name + '] EADDRINUSE after ' + MAX_RETRY + ' retries, giving up. This port degraded, others keep running.');
        return;
      }
      retries.n++;
      console.error('[proxy:' + t.name + '] port ' + t.local + ' in use, retry ' + retries.n + '/' + MAX_RETRY + ' in 2s');
      server.close(() => {
        setTimeout(() => server.listen(t.local, '127.0.0.1'), 2000);
      });
    } else {
      console.error('[proxy:' + t.name + '] ' + e);
      // 单服务器错误只降级该端口，不杀整个进程（另一个端口保持运行）
      server.close();
      return;
    }
  });
  server.on('listening', () => {
    retries.n = 0;
    console.log('[proxy:' + t.name + '] node listening on 127.0.0.1:' + t.local + ' -> socks5://' + SOCKS5_HOST + ':' + SOCKS5_PORT + ' -> ' + t.remoteHost + ':' + t.remotePort);
  });
  server.listen(t.local, '127.0.0.1');
  return server;
}

TARGETS.forEach((t) => createServer(t));

setInterval(() => {
  if (active > 0) console.log('[proxy] active=' + active);
}, 60000);

function shutdown() {
  console.log('[proxy] SIGTERM, shutting down active=' + active);
  process.exit(0);
}
process.once('SIGTERM', shutdown);
process.once('SIGINT', shutdown);
