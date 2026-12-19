#!/usr/bin/env node
/* applabel.js — 从 APK 读应用显示名（设备没有 aapt 时的替代实现）
 * 用法: node applabel.js <apk路径>
 * 输出: 应用名（解析失败输出空行，调用方回退到包名）
 *
 * 原理: 解 AndroidManifest.xml(binary XML) 拿 application 的 label 属性；
 *       若 label 是资源引用，再解 resources.arsc 把资源 ID 换成字符串。
 */
const fs = require('fs');
const zlib = require('zlib');

function zipEntry(buf, want) {
  let eocd = -1;
  for (let i = buf.length - 22; i >= 0 && i > buf.length - 66000; i--) {
    if (buf.readUInt32LE(i) === 0x06054b50) { eocd = i; break; }
  }
  if (eocd < 0) return null;
  const count = buf.readUInt16LE(eocd + 10);
  let off = buf.readUInt32LE(eocd + 16);
  for (let i = 0; i < count; i++) {
    if (buf.readUInt32LE(off) !== 0x02014b50) return null;
    const nl = buf.readUInt16LE(off + 28);
    const el = buf.readUInt16LE(off + 30);
    const cl = buf.readUInt16LE(off + 32);
    const lho = buf.readUInt32LE(off + 42);
    const name = buf.toString('utf8', off + 46, off + 46 + nl);
    if (name === want) {
      if (buf.readUInt32LE(lho) !== 0x04034b50) return null;
      const lnl = buf.readUInt16LE(lho + 26);
      const lel = buf.readUInt16LE(lho + 28);
      const method = buf.readUInt16LE(lho + 8);
      const csize = buf.readUInt32LE(lho + 18);
      const ds = lho + 30 + lnl + lel;
      const data = buf.slice(ds, ds + csize);
      if (method === 0) return data;
      if (method === 8) return zlib.inflateRawSync(data);
      return null;
    }
    off += 46 + nl + el + cl;
  }
  return null;
}

function readStringPool(buf, off) {
  const hs = buf.readUInt16LE(off + 2);
  const size = buf.readUInt32LE(off + 4);
  const count = buf.readUInt32LE(off + 8);
  const flags = buf.readUInt32LE(off + 16);
  const stringsStart = buf.readUInt32LE(off + 20);
  const utf8 = (flags & 0x100) !== 0;
  const out = new Array(count);
  for (let i = 0; i < count; i++) {
    const idx = buf.readUInt32LE(off + hs + i * 4);
    const p = off + stringsStart + idx;
    if (p >= off + size) { out[i] = ''; continue; }
    if (utf8) {
      let q = p;
      let l = buf[q++];
      if (l & 0x80) q++;
      let l2 = buf[q++];
      if (l2 & 0x80) q++;
      const end = buf.indexOf(0, q);
      out[i] = buf.toString('utf8', q, end < 0 ? buf.length : end);
    } else {
      let q = p;
      let l = buf.readUInt16LE(q); q += 2;
      if (l & 0x8000) { l = ((l & 0x7fff) << 16) | buf.readUInt16LE(q); q += 2; }
      out[i] = buf.toString('utf16le', q, q + l * 2);
    }
  }
  return out;
}

function parseManifest(buf) {
  let off = 8;
  let strings = [];
  let resIds = [];
  let labelStr = null;
  let labelId = null;
  while (off + 8 <= buf.length) {
    const type = buf.readUInt16LE(off);
    const hs = buf.readUInt16LE(off + 2);
    const size = buf.readUInt32LE(off + 4);
    if (size <= 0 || off + size > buf.length) break;
    if (type === 0x0001) {
      strings = readStringPool(buf, off);
    } else if (type === 0x0180) {
      const n = Math.floor((size - hs) / 4);
      for (let i = 0; i < n; i++) resIds.push(buf.readUInt32LE(off + hs + i * 4));
    } else if (type === 0x0102) {
      const nameIdx = buf.readUInt32LE(off + 20);
      const attrStart = buf.readUInt16LE(off + 24);
      const attrSize = buf.readUInt16LE(off + 26);
      const attrCount = buf.readUInt16LE(off + 28);
      const name = strings[nameIdx] || '';
      if (name === 'application') {
        for (let a = 0; a < attrCount; a++) {
          const ao = off + 16 + attrStart + a * attrSize;
          if (ao + 20 > buf.length) break;
          const aName = strings[buf.readUInt32LE(ao + 4)] || '';
          const dataType = buf[ao + 15];
          const data = buf.readUInt32LE(ao + 16);
          if (aName === 'label') {
            if (dataType === 0x03) labelStr = strings[data];
            else if (dataType === 0x01) labelId = data;
            else if (dataType === 0x00 && resIds[data] != null) labelId = resIds[data];
          }
        }
      }
    }
    off += size;
  }
  return { labelStr, labelId };
}

function arscLookup(buf, resId) {
  const pkgWant = (resId >>> 24) & 0xff;
  const typeWant = (resId >>> 16) & 0xff;
  const entryWant = resId & 0xffff;
  let o = 12;
  let strings = null;
  if (buf.readUInt16LE(o) === 0x0001) {
    strings = readStringPool(buf, o);
    o += buf.readUInt32LE(o + 4);
  }
  if (!strings) return null;
  while (o + 8 <= buf.length) {
    const type = buf.readUInt16LE(o);
    const hs = buf.readUInt16LE(o + 2);
    const size = buf.readUInt32LE(o + 4);
    if (size <= 0 || o + size > buf.length) break;
    if (type === 0x0200) {
      const pkgId = buf.readUInt32LE(o + 8);
      if (pkgId === pkgWant) {
        let q = o + hs;
        while (q + 8 <= o + size) {
          const t = buf.readUInt16LE(q);
          const ths = buf.readUInt16LE(q + 2);
          const tsz = buf.readUInt32LE(q + 4);
          if (tsz <= 0 || q + tsz > o + size) break;
          if (t === 0x0201) {
            const typeId = buf[q + 8];
            const entryCount = buf.readUInt32LE(q + 12);
            const entriesStart = buf.readUInt32LE(q + 16);
            if (typeId === typeWant && entryWant < entryCount) {
              const eo = buf.readUInt32LE(q + ths + entryWant * 4);
              if (eo !== 0xffffffff) {
                const ep = q + entriesStart + eo;
                const esz = buf.readUInt16LE(ep);
                const ev = ep + esz;
                const vType = buf[ev + 3];
                const vData = buf.readUInt32LE(ev + 4);
                if (vType === 0x03) return strings[vData];
              }
            }
          }
          q += tsz;
        }
      }
    }
    o += size;
  }
  return null;
}

function labelOf(apk) {
  try {
    const buf = fs.readFileSync(apk);
    const mf = zipEntry(buf, 'AndroidManifest.xml');
    if (!mf) return '';
    const r = parseManifest(mf);
    let label = r.labelStr;
    if (!label && r.labelId) {
      const arsc = zipEntry(buf, 'resources.arsc');
      if (arsc) label = arscLookup(arsc, r.labelId);
    }
    return (label || '').trim();
  } catch (e) {
    return '';
  }
}

// --all: 一次启动解析所有用户应用，输出 "包名|应用名" 每行一条。
//   逐个启动 node 会有 60+ 次进程开销，这里合并成一次。
if (process.argv[2] === '--all') {
  let out = '';
  try {
    out = require('child_process').execFileSync('pm', ['list', 'packages', '-f', '-3'], { encoding: 'utf8' });
  } catch (e) {
    process.exit(0);
  }
  for (const line of out.split('\n')) {
    if (line.indexOf('package:') !== 0) continue;
    const p = line.slice(8);
    const eq = p.lastIndexOf('=');
    if (eq < 0) continue;
    const apk = p.slice(0, eq);
    const pkg = p.slice(eq + 1).trim();
    if (!pkg) continue;
    process.stdout.write(pkg + '|' + labelOf(apk) + '\n');
  }
  process.exit(0);
}

const apk = process.argv[2];
if (apk) {
  const l = labelOf(apk);
  if (l) process.stdout.write(l);
}
