#!/system/bin/sh
# KernelSU 开机自启入口 v5.11 (module self-contained)
# 1) 部署模块内脚本到 service.d + rootfs
# 2) 等 rootfs/node 就绪后启动 ts-mcp-service.sh
# 3) 后台 watchdog 二次确认服务真正就绪
#
# 版本演进：
# v5.3  FBE 路径 + cp 静默失败 + 版本保护 + .bak 兜底
# v5.4  可写探测替代 -d、输出落盘、md5+版本戳（弃用 -nt）、原子替换
# v5.5  单例锁 INFO 分级、日志字节偏移、$RANDOM 探针、版本白名单、服务日志轮转
# v5.6  （DeepSeek 四审）
#  A. service.d 部署加版本标记：内置版本 > 现场才覆盖，防旧版冲掉现场补丁
#  B. 轮转后重置 LOG_OFFSET，防 offset 超界导致漏读日志
#  C. get_ver 改 trim 首尾空白，不再 tr -d 全部（1.0.0 1 会变 1.0.01 蒙混过关）
#  D. .bak 恢复后写 0.0.0 强制下次更新，防卡在旧版
#  E. STATUS_FILE 不盲 rm：先查旧实例存活，存活则只读不删
#  F. 模块日志加轮转
#  G. 新增后台 watchdog：120s 后复查 1080 监听 + 状态 RUNNING
#  H. "alive after 5s" 改为 "started"（5s 只证明启动器存活，不等于服务就绪）
# v5.11  （DeepSeek 五审）
#  I. 状态双文件分离：MAIN(主服务真实状态) / ATTEMPT(启动尝试结果)，防互相污染
#  J. proc_token：pid+starttime 身份校验，排除 pid 复用与僵尸（kill -0 对僵尸返回成功）
#  K. mark_fatal：老服务真活时降级写 attempt，不污染主状态
#  L. 状态写改原子（tmp+mv）
#  M. watchdog 改常驻循环 + 2 次失败阈值 + 恢复检测
MODDIR=${0%/*}
[ "$MODDIR" = "$0" ] && MODDIR=.          # 无斜杠相对路径调用时的兜底
LOG=/data/local/tmp/ts-mcp-module.log
SERVICE_LOG=/data/local/tmp/ts-mcp-service.log
STATUS_FILE=/data/local/tmp/ts_mcp_service.status
LOCKDIR=/data/adb/tailscale/ts-mcp.lock.d
MAX_LOG_BYTES=$((512 * 1024))
SERVICE_D_VER=5.11                         # 内置 service.d 版本标记
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> $LOG; }

# /data/data 是真实挂载点，/data/user/0 只是软链；开机早期软链目标可能不可达
ROOTFS=/data/data/com.ai.assistance.operit/files/usr/var/lib/proot-distro/installed-rootfs/ubuntu
ROOTFS_LINK=/data/user/0/com.ai.assistance.operit/files/usr/var/lib/proot-distro/installed-rootfs/ubuntu
TARGET_DIR=

# ---- 模块日志轮转（开机一次，保留 .1）----
if [ -f "$LOG" ]; then
  LSZ=$(wc -c < "$LOG" 2>/dev/null | tr -cd '0-9'); [ -z "$LSZ" ] && LSZ=0
  [ "$LSZ" -gt "$MAX_LOG_BYTES" ] && mv -f "$LOG" "$LOG.1" 2>/dev/null
fi

log "=== module boot start (v5.11) ==="

# ---- 0. 等 app data 真正可写（最多 120s）----
# 判据是能创建并删除探针文件，而非目录存在：FBE 未完全解锁时 -d 可能为真但 open 仍失败
i=0
while [ $i -lt 60 ]; do
  for D in "$ROOTFS/home/operit" "$ROOTFS_LINK/home/operit"; do
    [ -d "$D" ] || continue
    PROBE="$D/.bootprobe.$$.$RANDOM"
    if ( : > "$PROBE" ) 2>/dev/null; then
      rm -f "$PROBE" 2>/dev/null
      TARGET_DIR=$D
      break
    fi
  done
  [ -n "$TARGET_DIR" ] && break
  i=$((i+1)); sleep 2
done
if [ -n "$TARGET_DIR" ]; then
  ROOTFS=$(echo "$TARGET_DIR" | sed 's|/home/operit$||')
  case "$TARGET_DIR" in
    "$ROOTFS_LINK"/*) log "appdata writable after ${i}x2s (via /data/user/0 fallback)" ;;
    *)                log "appdata writable after ${i}x2s (via /data/data)" ;;
  esac
else
  log "ERROR: appdata NOT writable after ${i}x2s, deploy will likely fail"
fi

# ---- 1. 部署主服务脚本 -> service.d（版本标记优先，防旧版覆盖现场新补丁）----
# 仅比 md5 不够：内置旧版与现场新版 md5 不同时仍会覆盖，冲掉现场补丁。
# 改为版本标记判定：现场版本更高则保留现场。
SRC_SVC=$MODDIR/scripts/ts-mcp-service.sh
DST_SVC=/data/adb/service.d/ts-mcp-service.sh

# SERVICE_D_VER 不再双份维护：从模块侧脚本动态读取（第33行的硬编码只作兜底）
_sdv=$(grep -m1 '^SERVICE_D_VER=' "$SRC_SVC" 2>/dev/null | cut -d= -f2 | tr -cd '0-9.')
[ -n "$_sdv" ] && SERVICE_D_VER=$_sdv
log "service.d version: $SERVICE_D_VER"
svc_ver() { grep -m1 '^SERVICE_D_VER=' "$1" 2>/dev/null | cut -d= -f2 | tr -cd '0-9.'; }
if [ -f "$SRC_SVC" ]; then
  SMD5=$(md5sum "$SRC_SVC" 2>/dev/null | cut -d' ' -f1)
  DMD5=$(md5sum "$DST_SVC" 2>/dev/null | cut -d' ' -f1)
  if [ -n "$SMD5" ] && [ "$SMD5" = "$DMD5" ]; then
    log "skip service script deploy (identical content)"
    chmod 755 "$DST_SVC" 2>/dev/null
  else
    SV_=$(svc_ver "$SRC_SVC"); DV_=$(svc_ver "$DST_SVC")
    # 现场版本更高 → 保留现场（有人在现场打了更新的补丁）
    if [ -n "$SV_" ] && [ -n "$DV_" ] && [ "$DV_" != "$SV_" ] && \
       [ "$(printf '%s\n%s\n' "$SV_" "$DV_" | sort -V | tail -1)" = "$DV_" ]; then
      log "KEEP local service.d (v$DV_ > builtin v$SV_), not overwriting"
    else
      TMP_SVC=$DST_SVC.tmp.$$
      if cp "$SRC_SVC" "$TMP_SVC" 2>>$LOG && chmod 755 "$TMP_SVC" 2>>$LOG && mv -f "$TMP_SVC" "$DST_SVC" 2>>$LOG; then
        log "deployed service script -> service.d (v${SV_:-?}, atomic)"
      else
        rm -f "$TMP_SVC" 2>/dev/null
        log "ERROR: deploy service script FAILED (kept existing)"
      fi
    fi
  fi
else
  log "WARN: module scripts/ts-mcp-service.sh missing"
fi

# ---- 2. 部署 Node 反代 -> rootfs（md5 内容比对 + 显式版本戳，不做降级）----
# 为什么不用 -nt 比较 mtime：cp 会刷新目标 mtime，导致下次开机时目标永远比源新，
# 后续真正的新版本反而被判为"不更新"，版本从此冻结。故用「内容 md5 + 版本戳文件」。
PROXY_JS=$ROOTFS/home/operit/ts_mcp_proxy.js
VER_JS=$ROOTFS/home/operit/.ts_mcp_proxy.version
SRC_JS=$MODDIR/scripts/ts_mcp_proxy.js
SRC_VER=$MODDIR/scripts/ts_mcp_proxy.version
md5f() { md5sum "$1" 2>/dev/null | cut -d' ' -f1; }
# 版本号白名单：只 trim 首尾空白，内部任何非数字点字符（含空格）一律拒绝。
# 不能用 tr -d ' ' 删全部空白：'1.0.0 1' 会变成 '1.0.01' 蒙混过关。
get_ver() {
  [ -f "$1" ] || { echo ""; return; }
  V=$(sed -n '1{s/^[[:space:]]*//;s/[[:space:]]*$//;p;}' "$1" 2>/dev/null)
  case "$V" in
    ''|.*|*.|*..*) echo "" ;;
    *[!0-9.]*)      echo "" ;;
    *)              echo "$V" ;;
  esac
}
if [ -f "$SRC_JS" ]; then
  mkdir -p "$ROOTFS/home/operit" 2>>$LOG
  if [ -f "$PROXY_JS" ]; then
    if [ "$(md5f "$SRC_JS")" = "$(md5f "$PROXY_JS")" ]; then
      log "skip proxy js deploy (identical content)"
    else
      SV=$(get_ver "$SRC_VER"); DV=$(get_ver "$VER_JS")
      DO_UPDATE=0
      if [ -n "$SV" ] && [ -n "$DV" ]; then
        # 两侧都是合法纯数字版本号，才用 sort -V 比较
        if [ "$SV" = "$DV" ]; then
          DO_UPDATE=0
        elif [ "$(printf '%s\n%s\n' "$SV" "$DV" | sort -V | tail -1)" = "$SV" ]; then
          DO_UPDATE=1
        fi
      else
        # 版本戳缺失或非法：保守策略，仅当模块侧内容更大才更新
        SZ_S=$(wc -c < "$SRC_JS" 2>/dev/null | tr -cd '0-9'); SZ_D=$(wc -c < "$PROXY_JS" 2>/dev/null | tr -cd '0-9')
        [ -z "$SZ_S" ] && SZ_S=0; [ -z "$SZ_D" ] && SZ_D=0
        [ "$SZ_S" -gt "$SZ_D" ] && DO_UPDATE=1
      fi
      if [ "$DO_UPDATE" -eq 1 ]; then
        if cp "$SRC_JS" "$PROXY_JS" 2>>$LOG; then
          [ -n "$SV" ] && echo "$SV" > "$VER_JS" 2>/dev/null
          log "deployed proxy js (version ${DV:-?} -> ${SV:-?})"
        else
          log "ERROR: deploy proxy js FAILED (kept existing)"
        fi
      else
        log "skip proxy js deploy (existing ${DV:-newer} >= module ${SV:-older}, no downgrade)"
      fi
    fi
  else
    if cp "$SRC_JS" "$PROXY_JS" 2>>$LOG; then
      SV=$(get_ver "$SRC_VER"); [ -n "$SV" ] && echo "$SV" > "$VER_JS" 2>/dev/null
      log "deployed proxy js (fresh, version ${SV:-unknown})"
    else
      log "ERROR: deploy proxy js FAILED (target missing)"
    fi
  fi
  chmod 755 "$PROXY_JS" 2>/dev/null
fi

# ---- 2.5 部署 targets.json（反代配置）----
# 配置是 v3.0 起的唯一真源：proxy.js 无内置默认值，缺配置直接 FATAL 退出。
# 部署前必须校验（结构/d锚点），否则坏配置会被持久化，开机后 proxy 起不来。
# 校验用 proot 内 node 跑（node 是 glibc 二进制，Android shell 直起会报 No such file）。
CFG_SRC2=$MODDIR/config/targets.json
CFG_DST2=$ROOTFS/home/operit/targets.json
deploy_targets() {
  [ -f "$CFG_SRC2" ] || { log "WARN: module config/targets.json missing"; return 0; }
  if [ "$(md5f "$CFG_SRC2")" = "$(md5f "$CFG_DST2")" ]; then
    log "skip targets.json deploy (identical)"
    return 0
  fi
  # 校验：结构完整 + 13102 锚点存在
  VJ=$ROOTFS/tmp/cfgval.boot.$$
  VS2=$ROOTFS/tmp/cfg.$$
  cat > "$VJ" << 'VEOF2'
const fs=require('fs');
try{
  const c=JSON.parse(fs.readFileSync(process.argv[2],'utf8'));
  if(typeof c.socks5Host!=='string'||!c.socks5Host)throw new Error('socks5Host');
  if(!Number.isInteger(c.socks5Port)||c.socks5Port<1||c.socks5Port>65535)throw new Error('socks5Port');
  if(!Number.isInteger(c.idleTimeoutMs)||c.idleTimeoutMs<1000||c.idleTimeoutMs>86400000)throw new Error('idleTimeoutMs');
  if(!Array.isArray(c.targets)||!c.targets.length)throw new Error('targets empty');
  const seen=new Set(); let anchor=false;
  for(let i=0;i<c.targets.length;i++){
    const t=c.targets[i],at='t['+i+']';
    if(!t||typeof t!=='object')throw new Error(at+' not object');
    if(!Number.isInteger(t.local)||t.local<1||t.local>65535)throw new Error(at+'.local');
    if(typeof t.remoteHost!=='string'||!t.remoteHost||t.remoteHost.length>255)throw new Error(at+'.remoteHost');
    if(/[\s\x00-\x1f\x7f]/.test(t.remoteHost))throw new Error(at+'.remoteHost charset');
    if(!Number.isInteger(t.remotePort)||t.remotePort<1||t.remotePort>65535)throw new Error(at+'.remotePort');
    if(typeof t.name!=='string'||!/^[a-z0-9][a-z0-9-]{0,31}$/.test(t.name))throw new Error(at+'.name');
    if(seen.has(t.local))throw new Error('dup '+t.local);
    seen.add(t.local);
    if(t.local===c.socks5Port)throw new Error(at+'.local conflicts with socks5Port');
    if(t.injectAuth!==undefined&&t.injectAuth!==null&&t.injectAuth!==''){
      if(typeof t.injectAuth!=='string')throw new Error(at+'.injectAuth');
      if(/[\r\n]/.test(t.injectAuth)||t.injectAuth.length>1024)throw new Error(at+'.injectAuth charset');
    }
    if(t.probeType!==undefined&&['auto','http','tcp'].indexOf(t.probeType)===-1)
      throw new Error(at+'.probeType invalid');
    if(t.desc!==undefined&&t.desc!==null&&t.desc!==''){
      if(typeof t.desc!=='string')throw new Error(at+'.desc not string');
      if(!t.desc.trim())throw new Error(at+'.desc whitespace-only');
      if(/[\x00-\x1f\x7f]/.test(t.desc))throw new Error(at+'.desc charset');
      if(t.desc.length>200)throw new Error(at+'.desc too long');
    }
    if(t.local===13102)anchor=true;
  }
  if(!anchor)throw new Error('anchor 13102 missing');
  console.log('OK');
}catch(e){console.log('ERR:'+e.message);process.exit(1);}
VEOF2
  if ! cp "$CFG_SRC2" "$VS2" 2>/dev/null; then
    rm -f "$VJ" "$VS2" 2>/dev/null
    log "ERROR: cannot copy config for validation"
    return 1
  fi
  # 注意：-r "$ROOTFS" 之后 proot 内的 / 就是 rootfs，因此必须用 proot 内路径 /usr/bin/node
  NODEBIN=/usr/bin/node
  # 加超时：proot/node 挂起时不能拖死开机流程
  RES=$( timeout 20 "$OPERIT_PROOT" -0 -r "$ROOTFS" -b /dev -b /proc -b /sys --link2symlink \
    $NODEBIN "/tmp/$(basename "$VJ")" "/tmp/$(basename "$VS2")" 2>&1 )
  rm -f "$VJ" "$VS2" 2>/dev/null
  if [ "$RES" != "OK" ]; then
    log "ERROR: targets.json validate FAILED ($RES), keep existing rootfs copy"
    return 1
  fi
  TMP_C=$CFG_DST2.tmp.$$
  if cp "$CFG_SRC2" "$TMP_C" 2>>$LOG && chmod 644 "$TMP_C" 2>/dev/null && mv -f "$TMP_C" "$CFG_DST2" 2>>$LOG; then
    log "deployed targets.json -> rootfs (validated)"
  else
    rm -f "$TMP_C" 2>/dev/null
    log "ERROR: deploy targets.json FAILED"
    return 1
  fi
  return 0
}
OPERIT_PROOT=/data/user/0/com.ai.assistance.operit/files/usr/bin/proot
deploy_targets || log "WARN: targets.json deploy skipped, proxy may use old config"

# ---- 3. 兜底：proxy js 仍缺失时从任意 .bak 恢复（取最新）----
# 关键：恢复后必须把版本戳降为 0.0.0。.bak 是旧版，若沿用旧版本戳（等于模块版本），
# 下次会比出"版本相同 → 不更新"，永远卡在 .bak 的旧内容上。
if [ ! -f "$PROXY_JS" ]; then
  log "WARN: proxy js still missing, trying .bak recovery"
  BAK=$(ls -t "$PROXY_JS".bak* 2>/dev/null | head -1)
  if [ -n "$BAK" ] && cp "$BAK" "$PROXY_JS" 2>>$LOG; then
    chmod 755 "$PROXY_JS" 2>/dev/null
    echo "0.0.0" > "$VER_JS.tmp" 2>/dev/null && mv -f "$VER_JS.tmp" "$VER_JS" 2>/dev/null
    log "recovered proxy js from $(basename "$BAK"), version stamp reset to 0.0.0 (forces re-upgrade)"
  else
    log "ERROR: no usable .bak for proxy js"
  fi
fi

# ---- 4. 等 rootfs 就绪（最多 90s）----
i=0
while [ $i -lt 45 ]; do
  [ -f "$PROXY_JS" ] && break
  i=$((i+1)); sleep 2
done
log "rootfs ready check: proxy_js=$([ -f "$PROXY_JS" ] && echo OK || echo MISSING) after ${i}x2s"

# ---- 5. 等网络就绪（最多 60s）----
i=0
while [ $i -lt 30 ]; do
  [ -n "$(ip route show default 2>/dev/null)" ] && break
  i=$((i+1)); sleep 2
done
log "network check after ${i}x2s"

# ---- 6. 服务日志轮转 + LOG_OFFSET 基准 ----
if [ -f "$SERVICE_LOG" ]; then
  SZ=$(wc -c < "$SERVICE_LOG" 2>/dev/null | tr -cd '0-9'); [ -z "$SZ" ] && SZ=0
  if [ "$SZ" -gt "$MAX_LOG_BYTES" ]; then
    mv -f "$SERVICE_LOG" "$SERVICE_LOG.old" 2>/dev/null
    log "rotated service log (${SZ}B > ${MAX_LOG_BYTES}B) -> .old"
  fi
fi
# 轮转后重新取大小，保证 offset 不会超界（超界会导致 tail -c 一直输出空、漏读日志）
LOG_OFFSET=$(wc -c < "$SERVICE_LOG" 2>/dev/null | tr -cd '0-9')
[ -z "$LOG_OFFSET" ] && LOG_OFFSET=0

# ---- 7. 启动前检查旧实例（不盲删主状态，只清「尝试」文件）----
# 主状态只在确认旧实例已死时才清；attempt 是每轮启动尝试的记录，可以直接清。
ATTEMPT_FILE=/data/local/tmp/ts_mcp_attempt.status
if [ -d "$LOCKDIR" ]; then
  OLD_PID=$(cat "$LOCKDIR/pid" 2>/dev/null)
  OLD_ALIVE=0
  if [ -n "$OLD_PID" ] && [ -r "/proc/$OLD_PID/stat" ]; then
    # 排除僵尸：kill -0 对僵尸仍返回成功
    OLD_ST=$(awk '{e=0; for(i=1;i<=NF;i++) if(substr($i,length($i),1)==")") e=i; print $(e+1)}' "/proc/$OLD_PID/stat" 2>/dev/null)
    case "$OLD_ST" in Z*) OLD_ALIVE=0 ;; *) OLD_ALIVE=1 ;; esac
  fi
  if [ "$OLD_ALIVE" -eq 1 ]; then
    log "INFO: old instance alive (pid=$OLD_PID), keeping main status"
  else
    rm -f "$STATUS_FILE" 2>/dev/null
  fi
else
  rm -f "$STATUS_FILE" 2>/dev/null
fi
rm -f "$ATTEMPT_FILE" 2>/dev/null

# ---- 8. 启动服务 + 5s 存活探测 ----
if [ -f "$DST_SVC" ]; then
  nohup sh "$DST_SVC" >> "$SERVICE_LOG" 2>&1 &
  SVC_PID=$!
  log "service started pid=$SVC_PID, log -> $SERVICE_LOG"
  sleep 5
  if kill -0 "$SVC_PID" 2>/dev/null; then
    # 注意：5s 只证明启动器存活，不代表服务已就绪（可能还在 wait_network）
    log "launcher alive after 5s (watchdog will verify real readiness)"
  else
    wait "$SVC_PID" 2>/dev/null; SVC_RC=$?
    ST=$(head -n1 "$STATUS_FILE" 2>/dev/null)
    AT=$(head -n1 "$ATTEMPT_FILE" 2>/dev/null)
    _at_epoch=${AT%%\|*}
    [ "$_at_epoch" != "$AT" ] && AT=${AT#*\|}
    if [ "$SVC_RC" -eq 0 ] && [ "$AT" = "SINGLETON_HELD" ]; then
      log "INFO: another instance already running (singleton lock), nothing to do"
    else
      log "ERROR: service exited within 5s (rc=$SVC_RC${AT:+, attempt=$AT}${ST:+, main=$ST})"
      # 只展示本次启动新增的日志，避免掺入历史
      NEW=$(tail -c +$((LOG_OFFSET + 1)) "$SERVICE_LOG" 2>/dev/null | tail -n 20)
      if [ -n "$NEW" ]; then
        echo "$NEW" | while read -r L; do log "  | $L"; done
      else
        log "  | (no new output captured)"
      fi
    fi
  fi
else
  log "ERROR: service script missing after deploy"
fi
log "=== module boot done ==="

# ---- 9. 后台 watchdog v5.11：常驻循环 + 分级告警 + 功能性探测 ----
# 逻辑写在独立文件 ts_mcp_watchdog.sh，避免多层引号转义。
# 驱动包内自带该脚本（scripts/ts_mcp_watchdog.sh），
# 部署到 /data/local/tmp 后启动；若缺失则跳过（不影响主流程）。
WD_SCRIPT=/data/local/tmp/ts_mcp_watchdog.sh
WD_SRC=$MODDIR/scripts/ts_mcp_watchdog.sh
if [ -f "$WD_SRC" ]; then
  if [ "$(md5f "$WD_SRC")" != "$(md5f "$WD_SCRIPT")" ]; then
    cp "$WD_SRC" "$WD_SCRIPT.tmp" 2>>$LOG && chmod 755 "$WD_SCRIPT.tmp" 2>>$LOG && mv -f "$WD_SCRIPT.tmp" "$WD_SCRIPT" 2>>$LOG       && log "deployed watchdog script" || log "WARN: deploy watchdog script failed"
  fi
  if command -v setsid >/dev/null 2>&1; then
    setsid sh "$WD_SCRIPT" >/dev/null 2>&1 &
  else
    nohup sh "$WD_SCRIPT" >/dev/null 2>&1 &
  fi
  # 不打印 started：watchdog 内部有单例锁，本次可能直接退出。
  # 是否真的在跑由 watchdog 自己写 OK/DEAD 日志体现。
else
  log "WARN: watchdog script missing in module, skip monitoring"
fi