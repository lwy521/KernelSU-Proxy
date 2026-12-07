#!/usr/bin/env node
/**
 * ts_mcp_proxy.js v3.1 — Tailscale 多端口反代（配置外置 + 状态面板）
 *
 * v3.1 变更：
 *  1. 新增后台健康探测（healthCheckIntervalMs，默认 20s 一轮）
 *  2. 上游不可达时不再白屏/转圈，直接返回 HTML 状态面板（列出全部端口状态）
 *  3. 已知离线走快速路径：毫秒级出页面，不再等 SOCKS5 超时
 *  4. 探测超时可配（healthCheckTimeoutMs，默认 4s，比转发超时更短）
 *  5. 状态页默认不展示上游 host:port（showUpstream=true 才显示），避免拓扑泄露
 *
 * 配置来源：/home/operit/targets.json（由模块 config/targets.json 部署）
 * 无内置默认值：配置缺失/损坏 → 直接退出，不静默降级。
 *
 * 配置格式：
 * {
 *   "socks5Host": "127.0.0.1",
 *   "socks5Port": 1080,
 *   "idleTimeoutMs": 1800000,
 *   "healthCheckIntervalMs": 20000,
 *   "healthCheckTimeoutMs": 4000,
 *   "targets": [
 *     { "local": 13102, "remoteHost": "100.126.173.70", "remotePort": 3100,
 *       "name": "mcp-gateway", "locked": true },
 *     { "local": 13103, "remoteHost": "100.126.173.70", "remotePort": 3000,
 *       "name": "new-api" },
 *     { "local": 13105, "remoteHost": "100.126.173.70", "remotePort": 9097,
 *       "name": "clash-panel", "injectAuth": "Bearer xxx" }
 *   ]
 * }
 *
 * 保持 v3.0 全部修复：粘包/背压/优雅退出/backlog 511/setKeepAlive/uncaughtException
 */
const net = require('net');
const fs = require('fs');

// 优先级：环境变量（测试用）> 默认路径
const CONFIG_PATHS = [
  process.env.TS_TARGETS_JSON || '',
  '/home/operit/targets.json'
].filter(Boolean);

const DEFAULT_HEALTH_INTERVAL = 20000;
const DEFAULT_HEALTH_TIMEOUT = 4000;
// 缓存的“离线”状态在此时长内有效 → 走快速路径，直接出状态页
const FAST_PATH_WINDOW = 90000;

function die(msg) {
  console.error('[proxy] FATAL: ' + msg);
  process.exit(1);
}

function loadConfig() {
  let raw = null, used = null;
  for (const p of CONFIG_PATHS) {
    try {
      raw = fs.readFileSync(p, 'utf8');
      used = p;
      break;
    } catch (e) {
      if (e.code !== 'ENOENT') {
        die('cannot read config ' + p + ': ' + e.message);
      }
    }
  }
  if (raw === null) {
    die('config not found, tried: ' + CONFIG_PATHS.join(', '));
  }

  let cfg;
  try {
    cfg = JSON.parse(raw);
  } catch (e) {
    die('config is not valid JSON (' + used + '): ' + e.message);
  }

  if (!cfg || typeof cfg !== 'object') die('config root must be an object');

  const socks5Host = cfg.socks5Host;
  const socks5Port = cfg.socks5Port;
  const idleTimeoutMs = cfg.idleTimeoutMs;

  if (typeof socks5Host !== 'string' || !socks5Host) die('socks5Host missing or invalid');
  if (!Number.isInteger(socks5Port) || socks5Port < 1 || socks5Port > 65535) die('socks5Port invalid');
  if (!Number.isInteger(idleTimeoutMs) || idleTimeoutMs < 1000 || idleTimeoutMs > 86400000) {
    die('idleTimeoutMs invalid (1000..86400000 ms)');
  }

  let healthCheckIntervalMs = DEFAULT_HEALTH_INTERVAL;
  if (cfg.healthCheckIntervalMs !== undefined) {
    if (!Number.isInteger(cfg.healthCheckIntervalMs) ||
        cfg.healthCheckIntervalMs < 5000 || cfg.healthCheckIntervalMs > 600000) {
      die('healthCheckIntervalMs invalid (5000..600000 ms)');
    }
    healthCheckIntervalMs = cfg.healthCheckIntervalMs;
  }

  let healthCheckTimeoutMs = DEFAULT_HEALTH_TIMEOUT;
  if (cfg.healthCheckTimeoutMs !== undefined) {
    if (!Number.isInteger(cfg.healthCheckTimeoutMs) ||
        cfg.healthCheckTimeoutMs < 500 || cfg.healthCheckTimeoutMs > 30000) {
      die('healthCheckTimeoutMs invalid (500..30000 ms)');
    }
    healthCheckTimeoutMs = cfg.healthCheckTimeoutMs;
  }

  if (!Array.isArray(cfg.targets) || cfg.targets.length === 0) {
    die('targets must be a non-empty array');
  }

  const seenLocal = new Set();
  const targets = cfg.targets.map((t, i) => {
    const at = 'targets[' + i + ']';
    if (!t || typeof t !== 'object') die(at + ' must be an object');
    if (!Number.isInteger(t.local) || t.local < 1 || t.local > 65535) die(at + '.local invalid');
    if (typeof t.remoteHost !== 'string' || !t.remoteHost) die(at + '.remoteHost invalid');
    // SOCKS5 域名长度字段只有 1 字节，超 255 会错位；含空白/控制字符必然握手失败
    if (t.remoteHost.length > 255) die(at + '.remoteHost too long (max 255)');
    // hostname 不需要引号/尖括号/amp，一并禁止（纵深防御，防 HTML 注入）
    if (/[\s\x00-\x1f\x7f"'<>&]/.test(t.remoteHost)) {
      die(at + '.remoteHost has whitespace/ctrl/html chars');
    }
    if (!Number.isInteger(t.remotePort) || t.remotePort < 1 || t.remotePort > 65535) die(at + '.remotePort invalid');
    if (typeof t.name !== 'string' || !/^[a-z0-9][a-z0-9-]{0,31}$/.test(t.name)) {
      die(at + '.name invalid (lowercase a-z0-9-, max 32)');
    }
    if (seenLocal.has(t.local)) die('duplicate local port ' + t.local);
    if (t.local === socks5Port) die(at + '.local conflicts with socks5Port ' + socks5Port);
    seenLocal.add(t.local);
    const out = {
      local: t.local,
      remoteHost: t.remoteHost,
      remotePort: t.remotePort,
      name: t.name
    };
    if (t.injectAuth !== undefined && t.injectAuth !== null && t.injectAuth !== '') {
      if (typeof t.injectAuth !== 'string') die(at + '.injectAuth must be a string');
      // 防 HTTP 头注入：CR/LF 会截断头部，注入任意头
      if (/[\r\n]/.test(t.injectAuth)) die(at + '.injectAuth contains CR/LF (header injection)');
      if (t.injectAuth.length > 1024) die(at + '.injectAuth too long (max 1024)');
      out.injectAuth = t.injectAuth;
    }
    // locked 仅作元数据透传，供 WebUI/sync.sh 判定锚点；proxy.js 本身不消费
    if (t.locked === true) out.locked = true;
    return out;
  });

  return {
    socks5Host, socks5Port, idleTimeoutMs,
    healthCheckIntervalMs, healthCheckTimeoutMs,
    showUpstream: cfg.showUpstream === true,
    targets, source: used
  };
}

const CFG = loadConfig();
const SOCKS5_HOST = CFG.socks5Host;
const SOCKS5_PORT = CFG.socks5Port;
const IDLE_TIMEOUT = CFG.idleTimeoutMs;
const HEALTH_INTERVAL = CFG.healthCheckIntervalMs;
const HEALTH_TIMEOUT = CFG.healthCheckTimeoutMs;
const TARGETS = CFG.targets;
const MAX_RETRY = 5;
// 状态页是否展示上游 host:port（默认关闭，避免向任意访问者泄露拓扑）
const SHOW_UPSTREAM = CFG.showUpstream === true;

let active = 0;

process.on('uncaughtException', (e) => {
  console.error('[proxy] uncaught:', e && e.message);
});
process.on('unhandledRejection', (e) => {
  console.error('[proxy] unhandledRejection:', e && e.message);
});

function socks5Connect(remoteHost, remotePort, cb, timeoutMs) {
  const to = (Number.isInteger(timeoutMs) && timeoutMs > 0) ? timeoutMs : 10000;
  const s = net.connect(SOCKS5_PORT, SOCKS5_HOST);
  let buf = Buffer.alloc(0), phase = 0, done = false, onData;

  const cleanupHandler = () => { if (onData) { s.removeListener('data', onData); onData = null; } };
  const fail = (e) => { if (done) return; done = true; cleanupHandler(); s.destroy(); cb(e); };
  const succeed = () => {
    done = true;
    cleanupHandler();
    s.setTimeout(0);
    // 必须先回灌残留字节再回调：cb 可能同步销毁 socket（如 probeTarget），
    // 那时再 unshift 会抛 ERR_STREAM_DESTROYED
    if (buf.length) { const rest = buf; buf = Buffer.alloc(0); s.unshift(rest); }
    cb(null, s);
  };

  s.setNoDelay(true);
  s.setKeepAlive(true, 30000);
  s.setTimeout(to, () => fail(new Error('SOCKS5 timeout')));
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

// 对需要注入认证头的端口，拦截客户端首个 HTTP 请求，注入 Authorization 后透传
function createAuthInjector(authValue) {
  let headerInjected = false;
  let buf = Buffer.alloc(0);

  return {
    onData(chunk) {
      if (headerInjected) return chunk;

      buf = Buffer.concat([buf, chunk]);
      const headerEnd = buf.indexOf('\r\n\r\n');
      if (headerEnd === -1) {
        if (buf.length > 65536) {
          // 超长 header：不再等 CRLFCRLF，把已有数据原样透传（不能丢弃）
          const out = buf;
          buf = Buffer.alloc(0);
          headerInjected = true;
          return out;
        }
        return null;
      }

      const headerPart = buf.subarray(0, headerEnd).toString('utf8');
      const bodyPart = buf.subarray(headerEnd + 4);
      const firstLineEnd = headerPart.indexOf('\r\n');
      if (firstLineEnd === -1) { headerInjected = true; return Buffer.concat([buf]); }
      const injected = headerPart.slice(0, firstLineEnd + 2)
        + 'Authorization: ' + authValue + '\r\n'
        + headerPart.slice(firstLineEnd + 2)
        + '\r\n\r\n';
      headerInjected = true;
      buf = Buffer.alloc(0);
      return Buffer.concat([Buffer.from(injected, 'utf8'), bodyPart]);
    }
  };
}

/* ------------------------------------------------------------------ *
 * 健康探测：缓存各 target 的可达性，供快速路径与状态面板使用
 * ------------------------------------------------------------------ */
const health = new Map();   // local port -> { ok: boolean|null, latency: number, lastCheck: number, error: string }
function setHealth(t, ok, latency, err, startedAt) {
  const prev = health.get(t.local);
  // 并发探测时完成顺序不可控：只接受"发起时间更新"的结果，避免旧结果覆盖新结果
  if (prev && prev.startedAt && startedAt && prev.startedAt > startedAt) return;
  const changed = !prev || prev.ok !== ok;
  health.set(t.local, {
    ok: ok,
    latency: ok ? latency : 0,
    lastCheck: Date.now(),
    startedAt: startedAt || Date.now(),
    error: ok ? '' : (err && err.message ? err.message : 'unreachable')
  });
  if (changed) {
    console.log('[proxy:' + t.name + '] health ' + (ok ? 'UP' : 'DOWN')
      + (ok ? ' (' + latency + 'ms)' : ' (' + (err && err.message || 'unreachable') + ')'));
  }
}

function probeTarget(t) {
  const startedAt = Date.now();
  socks5Connect(t.remoteHost, t.remotePort, (err, sock) => {
    const dt = Date.now() - startedAt;
    if (sock) sock.destroy();
    setHealth(t, !err, dt, err, startedAt);
  }, HEALTH_TIMEOUT);
}

function probeAll() {
  TARGETS.forEach(probeTarget);
}

/* ------------------------------------------------------------------ *
 * 状态面板
 * ------------------------------------------------------------------ */
function escapeHtml(s) {
  return String(s).replace(/[&<>"']/g, (c) => (
    { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]
  ));
}

function renderStatusPage(cur, showTopology) {
  const now = Date.now();
  const rows = TARGETS.map((t) => {
    const h = health.get(t.local);
    let stateHtml, latHtml, ageHtml;
    if (!h || h.ok === null) {
      stateHtml = '<span class="w">检测中</span>';
      latHtml = '-';
      ageHtml = '-';
    } else if (h.ok) {
      stateHtml = '<span class="ok">在线</span>';
      latHtml = h.latency + ' ms';
      ageHtml = Math.round((now - h.lastCheck) / 1000) + 's 前';
    } else {
      stateHtml = '<span class="bad">离线</span>';
      latHtml = '-';
      ageHtml = Math.round((now - h.lastCheck) / 1000) + 's 前';
    }
    const isCur = cur && cur.local === t.local;
    return '<tr' + (isCur ? ' class="cur"' : '') + '>'
      + '<td class="mono">' + t.local + (isCur ? ' <span class="tag">当前</span>' : '') + '</td>'
      + '<td>' + escapeHtml(t.name) + '</td>'
      + (showTopology ? ('<td class="mono">'
          + escapeHtml(t.remoteHost) + ':' + t.remotePort + '</td>') : '')
      + '<td>' + stateHtml + '</td>'
      + '<td class="mono">' + latHtml + '</td>'
      + '<td class="dim">' + ageHtml + '</td>'
      + '</tr>';
  }).join('');

  const upCount = TARGETS.filter((t) => { const h = health.get(t.local); return h && h.ok === true; }).length;
  const stamp = new Date().toLocaleString('zh-CN', { hour12: false });

  return '<!DOCTYPE html>\n<html lang="zh-CN"><head>\n'
    + '<meta charset="utf-8">\n'
    + '<meta name="viewport" content="width=device-width,initial-scale=1">\n'
    + '<meta http-equiv="refresh" content="5">\n'
    + '<title>TS Gateway · 端口状态</title>\n'
    + '<style>\n'
    + ':root{color-scheme:dark}\n'
    + '*{box-sizing:border-box}\n'
    + 'body{margin:0;padding:24px 16px;background:#0d1117;color:#c9d1d9;font:14px/1.6 -apple-system,'
    + 'BlinkMacSystemFont,"Segoe UI",Roboto,"PingFang SC","Microsoft YaHei",sans-serif}\n'
    + '.wrap{max-width:820px;margin:0 auto}\n'
    + 'h1{font-size:19px;margin:0 0 4px;color:#e6edf3;font-weight:600}\n'
    + '.sub{color:#8b949e;font-size:13px;margin:0 0 18px}\n'
    + '.banner{background:#3d1f1f;border:1px solid #7a2e2e;color:#ffb4b4;padding:10px 14px;'
    + 'border-radius:8px;margin-bottom:18px;font-size:13px}\n'
    + 'table{width:100%;border-collapse:collapse;background:#161b22;border:1px solid #30363d;'
    + 'border-radius:8px;overflow:hidden}\n'
    + 'th{background:#1c2128;color:#8b949e;font-weight:600;font-size:11px;text-align:left;'
    + 'padding:9px 12px;border-bottom:1px solid #30363d;letter-spacing:.05em}\n'
    + 'td{padding:11px 12px;border-bottom:1px solid #21262d;font-size:13px}\n'
    + 'tr:last-child td{border-bottom:none}\n'
    + 'tr.cur{background:#1a2233}\n'
    + '.tag{background:#1f6feb;color:#fff;font-size:10px;padding:1px 6px;border-radius:10px;vertical-align:middle}\n'
    + '.ok{color:#3fb950;font-weight:600}\n'
    + '.bad{color:#f85149;font-weight:600}\n'
    + '.w{color:#d29922}\n'
    + '.dim{color:#6e7681;font-size:12px}\n'
    + '.mono{font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;font-size:12px;color:#a5b3c4}\n'
    + '.foot{margin-top:16px;color:#6e7681;font-size:12px;display:flex;justify-content:space-between;'
    + 'gap:12px;flex-wrap:wrap}\n'
    + '</style>\n</head><body><div class="wrap">\n'
    + '<h1>Tailscale 反代网关</h1>\n'
    + '<p class="sub">本机 SOCKS5 &rarr; tailnet 上游 · 在线 ' + upCount + '/' + TARGETS.length + '</p>\n'
    + '<div class="banner">上游服务当前不可达，已切换到状态面板。</div>\n'
    + '<table>\n<thead><tr><th>端口</th><th>服务</th>'
    + (showTopology ? '<th>上游</th>' : '')
    + '<th>状态</th><th>延迟</th><th>探测</th></tr></thead>\n'
    + '<tbody>' + rows + '</tbody>\n</table>\n'
    + '<div class="foot"><span>每 5 秒自动刷新</span><span>本页生成于 ' + escapeHtml(stamp) + '</span></div>\n'
    + '</div></body></html>\n';
}

// 判断首包是否 HTTP 请求（用于决定失败时能否返回状态页）
const HTTP_METHODS = ['GET ', 'POST', 'HEAD', 'PUT ', 'DELE', 'OPTI', 'PATC', 'CONN'];
function isHttpRequest(buf) {
  if (buf.length < 4) return false;
  return HTTP_METHODS.indexOf(buf.subarray(0, 4).toString('latin1')) !== -1;
}

/**
 * 向客户端返回状态页。
 * initialBuf: 已经读到的客户端数据（可能含完整请求头）
 * done: 结束后回调
 */
function serveStatus(client, target, initialBuf, done) {
  if (client.destroyed) { done(); return; }
  let buf = initialBuf || Buffer.alloc(0);
  let finished = false;
  let guardTimer = null;

  const finish = (send) => {
    if (finished) return;
    finished = true;
    if (guardTimer) { clearTimeout(guardTimer); guardTimer = null; }
    client.removeListener('data', onData);
    client.removeListener('close', onClose);
    if (send && !client.destroyed) {
      // 拓扑（上游 host:port）默认不展示：
      // 本模块只 listen 127.0.0.1，remoteAddress 恒为本机，无法区分真实远端，
      // 因此不靠来源 IP 判断，改为配置项 showUpstream 显式开启（默认 false）。
      const html = renderStatusPage(target, SHOW_UPSTREAM);
      const resp = 'HTTP/1.1 503 Service Unavailable\r\n'
        + 'Content-Type: text/html; charset=utf-8\r\n'
        + 'Content-Length: ' + Buffer.byteLength(html) + '\r\n'
        + 'Cache-Control: no-store, no-cache, must-revalidate\r\n'
        + 'Retry-After: 5\r\n'
        + 'Connection: close\r\n\r\n'
        + html;
      // 必须等写完再 cleanup：cleanup 会 destroy，abort 掉未 flush 的写缓冲
      // → 客户端收到 RST 而非 503 页面（违背设计目标）
      client.end(resp, function () { done(); });
      // 兜底：写回调因网络异常永不触发时，靠 close 事件收尾
      client.once('close', function () { done(); });
    } else {
      if (!client.destroyed) client.destroy();
      done();
    }
  };

  const onData = (chunk) => {
    buf = Buffer.concat([buf, chunk]);
    if (isHttpRequest(buf)) { finish(true); return; }
    if (buf.length >= 8) { finish(false); return; }   // 非 HTTP，不必再等
  };
  const onClose = () => finish(false);

  client.on('data', onData);
  client.on('close', onClose);

  if (isHttpRequest(buf)) { finish(true); return; }
  // 兜底：3s 内没等到足够数据就不发页面（句柄在 finish 内清理）
  guardTimer = setTimeout(() => finish(isHttpRequest(buf)), 3000);
}

function createServer(t) {
  const server = net.createServer({}, (client) => {
    active++;
    client.setNoDelay(true);
    client.setKeepAlive(true, 30000);
    client.setTimeout(IDLE_TIMEOUT, () => client.destroy());
    client.on('error', () => {});
    let closed = false;

    function cleanup() {
      if (closed) return;
      closed = true;
      active--;
      client.destroy();
    }

    // 快速路径：已知上游离线 → 直接出状态页，不再等 SOCKS5 超时
    const h = health.get(t.local);
    const knownDown = h && h.ok === false && (Date.now() - h.lastCheck) < FAST_PATH_WINDOW;
    if (knownDown) {
      serveStatus(client, t, null, cleanup);
      return;
    }

    let remote = null;
    const injector = t.injectAuth ? createAuthInjector(t.injectAuth) : null;
    // 缓冲客户端首包：转发失败时用来判断能否返回状态页
    let clientBuf = Buffer.alloc(0);
    let buffering = true;
    const onClientData = (chunk) => {
      if (!buffering) return;
      clientBuf = Buffer.concat([clientBuf, chunk]);
      if (clientBuf.length > 8192) buffering = false;   // 太多数据就不留了
    };
    client.on('data', onClientData);

    client.on('close', cleanup);

    socks5Connect(t.remoteHost, t.remotePort, (err, r) => {
      // 转发成功 → 移除缓冲监听，把已读数据还回去
      if (!err && r) {
        buffering = false;
        client.removeListener('data', onClientData);
        if (client.destroyed) { r.destroy(); cleanup(); return; }
        remote = r;
        remote.setNoDelay(true);
        remote.setKeepAlive(true, 30000);
        remote.setTimeout(IDLE_TIMEOUT, () => remote.destroy());
        remote.on('error', () => {});
        remote.on('close', cleanup);
        if (clientBuf.length) { client.unshift(clientBuf); clientBuf = Buffer.alloc(0); }
        if (injector) {
          // 背压：remote.write 返回 false 时暂停 client，drain 后恢复（原 v5.1 修复漏了这条路径）
          client.on('data', (chunk) => {
            const out = injector.onData(chunk);
            if (out && !remote.destroyed && !remote.write(out)) client.pause();
          });
          remote.on('drain', () => { if (!client.destroyed) client.resume(); });
          remote.pipe(client);
        } else {
          client.pipe(remote);
          remote.pipe(client);
        }
        return;
      }

      // 转发失败：标记录，若对方是 HTTP 客户端 → 出状态页（而不是白屏）
      buffering = false;
      client.removeListener('data', onClientData);
      // 转发失败按当前事件时间参与探测排序
      setHealth(t, false, 0, err, Date.now());
      if (r) r.destroy();
      if (client.destroyed) { cleanup(); return; }
      serveStatus(client, t, clientBuf, cleanup);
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
      console.error('[proxy:' + t.name + '] ' + (e && (e.code || e.message) || e));
      if (server.listening) server.close();
      return;
    }
  });
  server.on('listening', () => {
    retries.n = 0;
    console.log('[proxy:' + t.name + '] node listening on 127.0.0.1:' + t.local + ' -> socks5://' + SOCKS5_HOST + ':' + SOCKS5_PORT + ' -> ' + t.remoteHost + ':' + t.remotePort + (t.injectAuth ? ' (auth injected)' : ''));
  });
  server.listen(t.local, '127.0.0.1');
  return server;
}

console.log('[proxy] v3.1 config loaded from ' + CFG.source + ', ' + TARGETS.length + ' target(s), health every ' + HEALTH_INTERVAL + 'ms (timeout ' + HEALTH_TIMEOUT + 'ms)');
TARGETS.forEach((t) => { health.set(t.local, { ok: null, latency: 0, lastCheck: 0, error: '' }); });
TARGETS.forEach((t) => createServer(t));

// 启动即探一轮，之后按间隔轮询
setTimeout(probeAll, 1000);
const healthTimer = setInterval(probeAll, HEALTH_INTERVAL);
if (healthTimer.unref) healthTimer.unref();

setInterval(() => {
  if (active > 0) console.log('[proxy] active=' + active);
}, 60000).unref();

function shutdown() {
  console.log('[proxy] SIGTERM, shutting down active=' + active);
  process.exit(0);
}
process.once('SIGTERM', shutdown);
process.once('SIGINT', shutdown);