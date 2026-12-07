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
NODE_BIN=$MODDIR/native/bin/node
NODE_LIB=$MODDIR/native/lib
PROXY_PIDFILE=/data/adb/tailscale/proxy.pid
LOG=/data/local/tmp/ts-mcp-sync.log
DO_RESTART=0
RESTART_ONLY=0
FROM_TMP=''
TUN_SET=''
MIHOMO_SET=''
TUN_CONF=$MODDIR/config/tun.conf
SVC_SCRIPT=/data/adb/service.d/ts-mcp-service.sh

for ARG in "$@"; do
  case "$ARG" in
    --restart)       DO_RESTART=1 ;;
    --restart-only)  RESTART_ONLY=1; DO_RESTART=1 ;;
    --from-tmp=*)    FROM_TMP=${ARG#--from-tmp=} ;;
    --tun=*)         TUN_SET=${ARG#--tun=} ;;
    --mihomo=*)      MIHOMO_SET=${ARG#--mihomo=} ;;
  esac
done

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "$LOG"; echo "$1"; }

# ---- 重启段：可独立执行 ----
do_restart() {
  KILLED=0
  # 1) proxy.pid 记的是原生 node 进程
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

  # 3) 兜底：命令行匹配原生 node 启动的代理
  CMDPIDS=$(ps -A -o PID,ARGS 2>/dev/null | grep -E '[n]ative/bin/node.*ts_mcp_proxy' | awk '{print $1}')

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

# ---- v6.2: 切换网卡模式后重启整个服务（不是只重启 proxy）----
do_restart_svc() {
  _p=$(cat /data/adb/tailscale/ts-mcp.lock.d/pid 2>/dev/null)
  if [ -n "$_p" ] && kill -0 "$_p" 2>/dev/null; then
    log "stopping service pid=$_p"
    kill -TERM "$_p" 2>/dev/null
  fi
  sleep 2
  rm -rf /data/adb/tailscale/ts-mcp.lock.d 2>/dev/null
  rm -f /data/local/tmp/ts_mcp_service.status 2>/dev/null
  if [ ! -f "$SVC_SCRIPT" ]; then
    log "FATAL: $SVC_SCRIPT missing"
    return 1
  fi
  nohup sh "$SVC_SCRIPT" >> /data/local/tmp/ts-mcp-service.log 2>&1 &
  _i=0
  while [ "$_i" -lt 45 ]; do
    if ss -ltn 2>/dev/null | grep -q ':13102 '; then
      log "service ready after ${_i}s (mode=$TUN_SET)"
      echo "__TUN_OK__"
      return 0
    fi
    _i=$((_i+1)); sleep 1
  done
  log "WARN: service not ready after 45s (mode=$TUN_SET)"
  echo "__TUN_SLOW__"
  return 0
}

# ---- v6.3: 系统直连（mihomo tun）启停 ----
MIHOMO_DIR=$MODDIR/mihomo
mihomo_running() { [ -d /sys/class/net/mihomo0 ]; }
do_mihomo() {
  case "$1" in
    on)
      rm -f "$MIHOMO_DIR/disabled" 2>/dev/null
      if mihomo_running; then
        log "mihomo already running"
        echo "__MIHOMO_OK__"; return 0
      fi
      [ -x "$MIHOMO_DIR/mihomo" ] || { log "FATAL: mihomo binary missing"; echo "__MIHOMO_FAIL__"; return 1; }
      setsid -- "$MIHOMO_DIR/mihomo" -d "$MIHOMO_DIR" -f "$MIHOMO_DIR/config.yaml" \
        >> "$MIHOMO_DIR/mihomo.log" 2>&1 < /dev/null &
      _i=0
      while [ "$_i" -lt 15 ]; do
        if mihomo_running; then log "mihomo ready after ${_i}s"; echo "__MIHOMO_OK__"; return 0; fi
        _i=$((_i+1)); sleep 1
      done
      log "WARN: mihomo0 not present after 15s"
      echo "__MIHOMO_SLOW__"; return 0
      ;;
    off)
      touch "$MIHOMO_DIR/disabled" 2>/dev/null
      _pids=$(ps -A -o PID,ARGS 2>/dev/null | grep -E '(^|[ /])mihomo( |$)' | grep -v grep | awk '{print $1}')
      for _p in $_pids; do
        [ "$_p" = "$$" ] && continue
        kill -TERM "$_p" 2>/dev/null
      done
      _i=0
      while [ "$_i" -lt 10 ]; do
        mihomo_running || break
        _i=$((_i+1)); sleep 1
      done
      log "mihomo stopped"
      echo "__MIHOMO_OK__"; return 0
      ;;
    status)
      if mihomo_running; then echo "__MIHOMO_ON__"; else echo "__MIHOMO_OFF__"; fi
      return 0 ;;
    *)
      log "FATAL: --mihomo expects on|off|status"; exit 1 ;;
  esac
}
if [ -n "$MIHOMO_SET" ]; then
  do_mihomo "$MIHOMO_SET"
  exit 0
fi

# ---- v6.2: --tun=on|off 切换网卡模式 ----
if [ -n "$TUN_SET" ]; then
  case "$TUN_SET" in
    on|tun)        NEW_MODE=tun ;;
    off|userspace) NEW_MODE=userspace ;;
    *) log "FATAL: --tun expects on|off"; exit 1 ;;
  esac
  printf 'TUN_MODE=%s\n' "$NEW_MODE" > "$TUN_CONF" 2>/dev/null \
    || { log "FATAL: cannot write $TUN_CONF"; exit 2; }
  log "tun mode -> $NEW_MODE"
  do_restart_svc
  exit 0
fi

if [ "$RESTART_ONLY" -eq 1 ]; then
  do_restart
  log "sync done (restart-only)"
  exit 0
fi

# ---- 校验来源：--from-tmp 优先，其次 config/targets.json ----
CHECK_SRC=${FROM_TMP:-$CFG_SRC}
[ -f "$CHECK_SRC" ] || { log "FATAL: config missing: $CHECK_SRC"; exit 1; }

[ -x "$NODE_BIN" ] || { log "FATAL: native node missing: $NODE_BIN"; exit 1; }

# ---- 1. 结构校验（原生 node 直接读配置，无需 rootfs）----
VP=/data/local/tmp/cfgval.$$.js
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
RES=$( LD_LIBRARY_PATH="$NODE_LIB" timeout 20 "$NODE_BIN" "$VP" "$CHECK_SRC" 2>&1 )
rm -f "$VP" 2>/dev/null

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

# ---- 3. v6.0：配置即模块内 config/targets.json，proxy 直接读取，无需部署副本 ----
log "config in place (native mode, no rootfs deploy)"

# ---- 4. 可选重启 ----
if [ "$DO_RESTART" -eq 1 ]; then
  do_restart
fi

log "sync done"
exit 0