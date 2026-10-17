#!/usr/bin/env node
/**
 * ts_mcp_proxy.js v2.0 — Tailscale 多端口反代
 * 支持多目标端口转发：
 *   13102 -> __TS_IP__:3100 (MCP Gateway)
 *   13103 -> __TS_IP__:3000 (new-api)
 * 保持 v5.1 全部修复：粘包/背压/优雅退出/backlog 511/setKeepAlive/uncaughtException
 */
const net = require('net');

const SOCKS5_HOST = '127.0.0.1';
const SOCKS5_PORT = 1080;

// 转发目标表：新增端口只需在此加一行
const TARGETS = [
  { local: 13102, remoteHost: '__TS_IP__', remotePort: 3100, name: 'mcp-gateway' },
  { local: 13103, remoteHost: '__TS_IP__', remotePort: 3000, name: 'new-api' }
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
        if (atyp === 0x01) skip = 4 + 4 + 2;
        else if (atyp === 0x03) { if (buf.length < 5) return; skip = 4 + 1 + buf[4] + 2; }
        else if (atyp === 0x04) skip = 4 + 16 + 2;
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

