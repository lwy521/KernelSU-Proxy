// ts_req_stats.js —— 按域名/IP 与节点累计流量（增量法）
// 由 ts-mcp-service.sh 每 30 秒调用：curl 抓 /connections 写到临时文件，
//   再把文件路径作为 argv[2] 交给本脚本处理。
// 为什么不由 node 自己发请求：本机这套原生 node 里 http.get 会静默失败
//   （回调既不 resolve 也不 reject），而 curl 稳定可用，所以外围用 curl。
// 原理：/connections 只给「当前活跃连接」的累计字节，连接一关就消失，
//   所以每次采样与上次比较算增量，累加到域名/节点桶里，历史才留得住。
'use strict';
const fs = require('fs');

const STATE = '/data/local/tmp/ts_req_state.json';
const OUT = '/data/local/tmp/ts_req_stats.json';
const src = process.argv[2];

function readJSON(p, dflt) {
  try { return JSON.parse(fs.readFileSync(p, 'utf8')); } catch (e) { return dflt; }
}
function writeAtomic(p, obj) {
  const tmp = p + '.' + process.pid + '.tmp';
  try {
    fs.writeFileSync(tmp, JSON.stringify(obj));
    fs.renameSync(tmp, p);
  } catch (e) {
    try { fs.unlinkSync(tmp); } catch (e2) {}
  }
}

function pickName(c) {
  const m = c.metadata || {};
  let h = String(m.host || '').trim();
  if (!h) h = String(m.destinationIP || '').trim();
  if (!h) h = '未知目标';
  return h.replace(/:\d+$/, '');
}
function pickNode(c) {
  const ch = c.chains || [];
  if (!ch.length) return 'DIRECT';
  const f = ch[0] || 'DIRECT';
  return f === '' ? 'DIRECT' : f;
}

(function main() {
  if (!src) { console.error('usage: ts_req_stats.js <connections.json>'); process.exit(1); }

  const st = readJSON(STATE, { conns: {}, domains: {}, nodes: {}, total: { up: 0, down: 0 }, since: 0 });
  if (!st.conns) st.conns = {};
  if (!st.domains) st.domains = {};
  if (!st.nodes) st.nodes = {};
  if (!st.total) st.total = { up: 0, down: 0 };
  if (!st.since) st.since = Math.floor(Date.now() / 1000);

  const data = readJSON(src, null);
  if (!data || !Array.isArray(data.connections)) {
    // 核心没起来 / 抓取失败：保留历史，不写坏数据
    process.exit(0);
  }

  const list = data.connections;
  const nextConns = {};

  for (const c of list) {
    const id = String(c.id);
    const curUp = Number(c.upload) || 0;
    const curDown = Number(c.download) || 0;
    const prev = st.conns[id] || { up: 0, down: 0 };
    let dUp = curUp - (prev.up || 0);
    let dDown = curDown - (prev.down || 0);
    if (dUp < 0) dUp = curUp;      // 连接 id 复用/重建，按新值算
    if (dDown < 0) dDown = curDown;

    nextConns[id] = { up: curUp, down: curDown };

    if (dUp > 0 || dDown > 0) {
      const buckets = [[st.domains, pickName(c)], [st.nodes, pickNode(c)]];
      for (const pair of buckets) {
        const b = pair[0], k = pair[1];
        if (!b[k]) b[k] = { up: 0, down: 0 };
        b[k].up += dUp;
        b[k].down += dDown;
      }
      st.total.up += dUp;
      st.total.down += dDown;
    }
  }
  // 只保留当前连接作为基线：已关闭连接的增量都已入桶
  st.conns = nextConns;

  function sorted(obj) {
    return Object.keys(obj)
      .map(k => [k, (obj[k].up || 0) + (obj[k].down || 0), obj[k].up || 0, obj[k].down || 0])
      .filter(x => x[1] > 0)
      .sort((a, b) => b[1] - a[1]);
  }

  writeAtomic(STATE, st);
  writeAtomic(OUT, {
    updatedAt: Math.floor(Date.now() / 1000),
    since: st.since,
    total: { up: st.total.up, down: st.total.down },
    live: list.length,
    domains: sorted(st.domains),
    nodes: sorted(st.nodes),
  });
})();
