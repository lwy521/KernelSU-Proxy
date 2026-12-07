#!/system/bin/sh
# sync.sh — 将模块 config/targets.json 应用到运行环境
#
# 用法：
#   sh sync.sh                          只校验+部署（不重启）
#   sh sync.sh --restart                校验+部署+重启 proxy
#   sh sync.sh --restart-only           跳过校验部署，仅重启 proxy
#   sh sync.sh --restart --from-tmp=F   用临时文件 F 校验，通过后才覆盖 config/targets.json 并重启
#
# 返回：0=成功  1=配置校验失败  2=写入失败
set -u

CFG_DIR=${0%/*}
MODDIR=${CFG_DIR%/config}
CFG_SRC=$MODDIR/config/targets.json
ROOTFS_A=/data/data/com.ai.assistance.operit/files/usr/var/lib/proot-distro/installed-rootfs/ubuntu
ROOTFS_B=/data/user/0/com.ai.assistance.operit/files/usr/var/lib/proot-distro/installed-rootfs/ubuntu
PROOT_BIN=/data/user/0/com.ai.assistance.operit/files/usr/bin/proot
PROXY_PIDFILE=/data/adb/tailscale/proxy.pid
LOG=/data/local/tmp/ts-mcp-sync.log
DO_RESTART=0
RESTART_ONLY=0
FROM_TMP=''

for ARG in "$@"; do
  case "$ARG" in
    --restart)       DO_RESTART=1 ;;
    --restart-only)  RESTART_ONLY=1; DO_RESTART=1 ;;
    --from-tmp=*)    FROM_TMP=${ARG#--from-tmp=} ;;
  esac
done

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "$LOG"; echo "$1"; }

# ---- 重启段：可独立执行 ----
do_restart() {
  KILLED=0
  # 1) proxy.pid 记的是 proot 父进程
  PID=$(cat "$PROXY_PIDFILE" 2>/dev/null)
  if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
    kill -TERM "$PID" 2>/dev/null; KILLED=1
    log "sent TERM to proxy.pid=$PID"
  fi

  # 2) 按端口反查真正的监听者。端口集合从配置读（用户可能不只用 131xx）。
  PORTS=''
  if [ -f "$CFG_SRC" ]; then
    PORTS=$(grep -o '"local"[[:space:]]*:[[:space:]]*[0-9]*' "$CFG_SRC" 2>/dev/null | grep -o '[0-9]*$')
  fi
  [ -z "$PORTS" ] && PORTS='13102 13103 13104 13105 13106 13107 13108 13109'

  LISTENER_PIDS=''
  for LP in $PORTS; do
    P=$(netstat -tlnp 2>/dev/null | awk -v port=":$LP" '$NF=="LISTEN" && index($4,port)==length($4)-length(port)+1 {split($7,a,"/"); if(a[1] ~ /^[0-9]+$/) print a[1]}')
    [ -n "$P" ] && LISTENER_PIDS="$LISTENER_PIDS $P"
  done

  # 3) 兜底：命令行匹配（proot 与 l2s.node 两种形态都覆盖）
  CMDPIDS=$(ps -A -o PID,ARGS 2>/dev/null | grep -E '[t]s_mcp_proxy\.js|[l]2s\.node.*ts_mcp_proxy' | awk '{print $1}')

  for P in $LISTENER_PIDS $CMDPIDS; do
    [ -z "$P" ] && continue
    [ "$P" = "$$" ] && continue
    log "killing pid=$P"
    kill -TERM "$P" 2>/dev/null; KILLED=1
  done

  sleep 2

  # 4) 复查：只统计 LISTEN，不能被 TIME_WAIT 误判
  LEFT=0
  for LP in $PORTS; do
    L=$(netstat -tln 2>/dev/null | awk -v port=":$LP" '$NF=="LISTEN" && index($4,port)==length($4)-length(port)+1 {c++} END{print c+0}')
    LEFT=$((LEFT + ${L:-0}))
  done
  if [ "$LEFT" -gt 0 ]; then
    log "WARN: $LEFT listener(s) still up after TERM, force kill"
    for LP in $PORTS; do
      for P in $(netstat -tlnp 2>/dev/null | awk -v port=":$LP" '$NF=="LISTEN" && index($4,port)==length($4)-length(port)+1 {split($7,a,"/"); if(a[1] ~ /^[0-9]+$/) print a[1]}'); do
        kill -9 "$P" 2>/dev/null
      done
    done
  fi

  log "restart signal sent (killed=$KILLED), self-heal within 30s"
  return 0
}

if [ "$RESTART_ONLY" -eq 1 ]; then
  do_restart
  log "sync done (restart-only)"
  exit 0
fi

# ---- 校验来源：--from-tmp 优先，其次 config/targets.json ----
CHECK_SRC=${FROM_TMP:-$CFG_SRC}
[ -f "$CHECK_SRC" ] || { log "FATAL: config missing: $CHECK_SRC"; exit 1; }

ROOTFS=
for D in "$ROOTFS_A" "$ROOTFS_B"; do
  if [ -d "$D/home/operit" ]; then ROOTFS=$D; break; fi
done
[ -n "$ROOTFS" ] || { log "FATAL: rootfs/home/operit not found"; exit 1; }
[ -x "$PROOT_BIN" ] || { log "FATAL: proot missing: $PROOT_BIN"; exit 1; }

# ---- 1. 结构校验（脚本与配置都拷进 rootfs/tmp，proot 看不到 /data/local/tmp）----
VP=$ROOTFS/tmp/cfgval.$$.js
VS=$ROOTFS/tmp/cfgsrc.$$.json
cat > "$VP" << 'VEOF'
const fs = require('fs');
try {
  const c = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
  if (typeof c.socks5Host !== 'string' || !c.socks5Host) throw new Error('socks5Host invalid');
  if (!Number.isInteger(c.socks5Port) || c.socks5Port < 1 || c.socks5Port > 65535) throw new Error('socks5Port invalid');
  if (!Number.isInteger(c.idleTimeoutMs) || c.idleTimeoutMs < 1000 || c.idleTimeoutMs > 86400000) throw new Error('idleTimeoutMs invalid (1000..86400000)');
  if (!Array.isArray(c.targets) || !c.targets.length) throw new Error('targets empty');
  const seen = new Set();
  let anchor = false;
  for (let i = 0; i < c.targets.length; i++) {
    const t = c.targets[i], at = 'targets[' + i + ']';
    if (!t || typeof t !== 'object') throw new Error(at + ' not object');
    if (!Number.isInteger(t.local) || t.local < 1 || t.local > 65535) throw new Error(at + '.local invalid');
    if (typeof t.remoteHost !== 'string' || !t.remoteHost) throw new Error(at + '.remoteHost invalid');
    if (t.remoteHost.length > 255) throw new Error(at + '.remoteHost too long');
    if (/[\s\x00-\x1f\x7f]/.test(t.remoteHost)) throw new Error(at + '.remoteHost charset');
    if (!Number.isInteger(t.remotePort) || t.remotePort < 1 || t.remotePort > 65535) throw new Error(at + '.remotePort invalid');
    if (typeof t.name !== 'string' || !/^[a-z0-9][a-z0-9-]{0,31}$/.test(t.name)) throw new Error(at + '.name invalid');
    if (seen.has(t.local)) throw new Error('duplicate local port ' + t.local);
    seen.add(t.local);
    if (t.local === c.socks5Port) throw new Error(at + '.local conflicts with socks5Port');
    if (t.injectAuth !== undefined && t.injectAuth !== null && t.injectAuth !== '') {
      if (typeof t.injectAuth !== 'string') throw new Error(at + '.injectAuth not string');
      if (/[\r\n]/.test(t.injectAuth)) throw new Error(at + '.injectAuth CR/LF');
      if (t.injectAuth.length > 1024) throw new Error(at + '.injectAuth too long');
    }
    if (t.probeType !== undefined && ['auto','http','tcp'].indexOf(t.probeType) === -1)
      throw new Error(at + '.probeType invalid (auto|http|tcp)');
    if (t.desc !== undefined && t.desc !== null && t.desc !== '') {
      if (typeof t.desc !== 'string') throw new Error(at + '.desc not string');
      if (!t.desc.trim()) throw new Error(at + '.desc is whitespace-only; omit the field');
      if (/[\x00-\x1f\x7f]/.test(t.desc)) throw new Error(at + '.desc has control chars');
      if (t.desc.length > 200) throw new Error(at + '.desc too long (max 200)');
    }
    if (t.local === 13102) anchor = true;
  }
  if (!anchor) throw new Error('anchor port 13102 missing (health check would loop)');
  console.log('OK');
} catch (e) {
  console.log('ERR:' + e.message);
  process.exit(1);
}
VEOF
cp "$CHECK_SRC" "$VS" 2>/dev/null
RES=$( timeout 20 "$PROOT_BIN" -0 -r "$ROOTFS" -b /dev -b /proc -b /sys --link2symlink \
  /usr/bin/node "/tmp/$(basename "$VP")" "/tmp/$(basename "$VS")" 2>&1 )
rm -f "$VP" "$VS" 2>/dev/null

if [ "$RES" != "OK" ]; then
  log "VALIDATE FAILED: $RES"
  if [ -n "$FROM_TMP" ]; then rm -f "$FROM_TMP" 2>/dev/null; fi
  exit 1
fi
log "config validated OK"

# ---- 2. 提交：--from-tmp 时先原子覆盖模块侧配置 ----
if [ -n "$FROM_TMP" ]; then
  T=$CFG_SRC.tmp.$$
  cp "$FROM_TMP" "$T" 2>>"$LOG" || { rm -f "$T"; log "FATAL: commit tmp failed"; exit 2; }
  chmod 644 "$T" 2>/dev/null
  mv -f "$T" "$CFG_SRC" 2>>"$LOG" || { rm -f "$T"; log "FATAL: mv tmp failed"; exit 2; }
  rm -f "$FROM_TMP" 2>/dev/null
  log "committed tmp -> config/targets.json"
fi

# ---- 3. 原子部署到 rootfs ----
DEPLOY() {
  SRC=$1; DST=$2
  T=$DST.tmp.$$
  cp "$SRC" "$T" 2>>"$LOG" || { rm -f "$T"; log "FATAL: cp failed -> $DST"; return 1; }
  chmod 644 "$T" 2>/dev/null
  mv -f "$T" "$DST" 2>>"$LOG" || { rm -f "$T"; log "FATAL: mv failed -> $DST"; return 1; }
  return 0
}

DEPLOY "$CFG_SRC" "$ROOTFS/home/operit/targets.json" || exit 2
log "deployed targets.json"

MODVER=$MODDIR/scripts/ts_mcp_proxy.version
if [ -f "$MODVER" ]; then
  DEPLOY "$MODVER" "$ROOTFS/home/operit/.ts_mcp_proxy.version" || exit 2
  log "version stamp synced: $(cat "$MODVER" 2>/dev/null)"
fi

# ---- 4. 可选重启 ----
if [ "$DO_RESTART" -eq 1 ]; then
  do_restart
fi

log "sync done"
exit 0