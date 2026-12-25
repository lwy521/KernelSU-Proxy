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
#  G. 新增后台 watchdog：120s 后复查核心 API :9090 监听 + 状态 RUNNING
#  H. "alive after 5s" 改为 "started"（5s 只证明启动器存活，不等于服务就绪）
# v5.11  （DeepSeek 五审）
#  I. 状态双文件分离：MAIN(主服务真实状态) / ATTEMPT(启动尝试结果)，防互相污染
#  J. proc_token：pid+starttime 身份校验，排除 pid 复用与僵尸（kill -0 对僵尸返回成功）
#  K. mark_fatal：老服务真活时降级写 attempt，不污染主状态
#  L. 状态写改原子（tmp+mv）
#  M. watchdog 改常驻循环 + 2 次失败阈值 + 恢复检测
MODDIR=${0%/*}
[ "$MODDIR" = "$0" ] && MODDIR=.          # 无斜杠相对路径调用时的兜底

# [FIX 2026-12-25] 执行权限兜底。
#   adb push、zip 解压、部分文件管理器都不会保留 +x 位，实测 alpha.4 通过
#   KernelSU 更新后 FlClashCore 变成 -rw-r--r--，核心起不来，日志只报
#   "FlClashCore missing"（其实是不可执行，不是不存在），排查方向很容易被带偏。
#   这里每次启动补一遍，成本可忽略，也顺带兜住别的安装途径。
chmod 755 "$MODDIR/concord/FlClashCore" \
          "$MODDIR/concord/lib/ld-linux-aarch64.so.1" \
          "$MODDIR/native/bin/node" 2>/dev/null
chmod 755 "$MODDIR/service.sh" "$MODDIR/action.sh" 2>/dev/null
for _xf in "$MODDIR"/scripts/*.sh "$MODDIR"/config/*.sh; do
  [ -f "$_xf" ] && chmod 755 "$_xf" 2>/dev/null
done
unset _xf

LOG=/data/local/tmp/ts-mcp-module.log
SERVICE_LOG=/data/local/tmp/ts-mcp-service.log
STATUS_FILE=/data/local/tmp/ts_mcp_service.status
LOCKDIR=/data/adb/tailscale/ts-mcp.lock.d
MAX_LOG_BYTES=$((512 * 1024))
SERVICE_D_VER=6.0                         # 内置 service.d 版本标记
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> $LOG; }

# v6.0 原生 node：不再依赖 Operit rootfs / proot
MODDIR_ABS=$MODDIR
case "$MODDIR_ABS" in
  /*) ;;
  *) MODDIR_ABS=/data/adb/modules/ts_mcp_gateway ;;
esac
NATIVE=$MODDIR_ABS/native
md5f() { md5sum "$1" 2>/dev/null | cut -d' ' -f1; }

# ---- 模块日志轮转（开机一次，保留 .1）----
if [ -f "$LOG" ]; then
  LSZ=$(wc -c < "$LOG" 2>/dev/null | tr -cd '0-9'); [ -z "$LSZ" ] && LSZ=0
  [ "$LSZ" -gt "$MAX_LOG_BYTES" ] && mv -f "$LOG" "$LOG.1" 2>/dev/null
fi

log "=== module boot start (v6.0 native) ==="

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
# 版本比较：$1 严格大于 $2 时返回 0。
# [FIX 2026-12-25] 原来用 `printf ... | sort -V | tail -1`，但 Android 的
#   toybox sort 不支持 -V（实测 1.9 / 1.10 / 2.0 原样输出，等于按字典序），
#   于是 1.9 会被判成比 1.10 新 —— 「现场版本更高就保留现场」这条保护
#   在 1.9 vs 1.10 这种跨位版本上会判反，用内置旧版覆盖现场补丁。
#   改成 awk 逐段比数字，toybox 与 GNU 结果一致。
ver_gt() {
  [ "$1" = "$2" ] && return 1
  awk -F. -v a="$1" -v b="$2" 'BEGIN{
    n = split(a, x, "."); m = split(b, y, ".")
    for (i = 1; i <= n || i <= m; i++) {
      if ((x[i] + 0) > (y[i] + 0)) exit 0
      if ((x[i] + 0) < (y[i] + 0)) exit 1
    }
    exit 1
  }'
}
if [ -f "$SRC_SVC" ]; then
  SMD5=$(md5sum "$SRC_SVC" 2>/dev/null | cut -d' ' -f1)
  DMD5=$(md5sum "$DST_SVC" 2>/dev/null | cut -d' ' -f1)
  if [ -n "$SMD5" ] && [ "$SMD5" = "$DMD5" ]; then
    log "skip service script deploy (identical content)"
    chmod 755 "$DST_SVC" 2>/dev/null
  else
    SV_=$(svc_ver "$SRC_SVC"); DV_=$(svc_ver "$DST_SVC")
    # 现场版本更高 → 保留现场（有人在现场打了更新的补丁）
    if [ -n "$SV_" ] && [ -n "$DV_" ] && ver_gt "$DV_" "$SV_"; then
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

# ---- 2. 原生运行环境检查（node，直接读模块内文件） ----
# [2026-12-15] 端口反代下线：ts_mcp_proxy.js / targets.json 已删除，
#   原来「等 proxy 脚本就绪」的 90 秒循环会把每次开机拖慢一分半，一并去掉。
NODE_BIN=$NATIVE/bin/node
NODE_LIB=$NATIVE/lib
[ -x "$NODE_BIN" ] || log "WARN: native node missing: $NODE_BIN"
[ -d "$NODE_LIB" ] || log "WARN: native node libs missing: $NODE_LIB"

# ---- 3. 等原生 node 就绪（最多 90s） ----
i=0
while [ $i -lt 45 ]; do
  [ -x "$NODE_BIN" ] && break
  i=$((i+1)); sleep 2
done
log "native ready check: node=$([ -x "$NODE_BIN" ] && echo OK || echo MISSING) after ${i}x2s"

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
  # [FIX 2026-12-19] 显式 /system/bin/sh。
  #   开机早期 PATH 里 /data/adb/ksu/bin 可能排在 /system/bin 之前，
  #   `sh` 会解析成 busybox sh；实测那次开机起来的主服务就是 busybox sh，
  #   而 mem_stats 在里面恒取不到进程（UI 内存一直 0MB），手动重启就正常。
  setsid /system/bin/sh "$DST_SVC" >> "$SERVICE_LOG" 2>&1 < /dev/null &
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
    setsid /system/bin/sh "$WD_SCRIPT" >/dev/null 2>&1 &
  else
    nohup sh "$WD_SCRIPT" >/dev/null 2>&1 &
  fi
  # 不打印 started：watchdog 内部有单例锁，本次可能直接退出。
  # 是否真的在跑由 watchdog 自己写 OK/DEAD 日志体现。
else
  log "WARN: watchdog script missing in module, skip monitoring"
fi
