#!/system/bin/sh
# ts_mcp_watchdog.sh — 由模块 service.sh 生成并启动，常驻监护主服务
# 判据分级：
#   DEAD     —— pid 不存在/僵尸  → 第 1 轮立即告警
#   DEGRADED —— pid 活但端口/功能异常 → 连续 2 轮才告警
MAIN=/data/local/tmp/ts_mcp_service.status
ATTEMPT=/data/local/tmp/ts_mcp_attempt.status
LOCK=/data/adb/tailscale/ts-mcp.lock.d
LOG=/data/local/tmp/ts-mcp-module.log
WD_LOCK=/data/local/tmp/ts_mcp_watchdog.lock
RECOVER_FILE=/data/local/tmp/ts_mcp_recovering
HB_FILE=/data/local/tmp/ts_mcp_watchdog.hb
INTERVAL=${WD_INTERVAL:-120}
MAX_ROUNDS=${WD_MAX_ROUNDS:-0}
# 假死锁阀值：默认 3 倍轮询间隔，但不低于 15 分钟。
# 原因：Android Doze 把后台唤醒压到约 9 分钟一次，更深 Doze 可达数小时。
# 360s 阔值在 Doze 期间几乎必被越过，会误杀一个其实只是被冻结的进程。
# 代价：真被 kill -9 后，新实例最多多等 15 分钟才能抢占——这比误杀安全得多。
STALE_SEC=$((INTERVAL * 3))
[ "$STALE_SEC" -lt 900 ] && STALE_SEC=900
# 端到端探测目标可配置（对端关机/换 IP 时无需改脚本）
# [FIX 2026-12-15] 旧值 100.126.173.70 已不在 tailnet，会每轮探测超时并误报 PEER_DOWN。
PROBE_HOST=${TS_PROBE_HOST:-100.110.118.123}
PROBE_PORT=${TS_PROBE_PORT:-3000}
# PEER_DOWN 报警冷却（秒）：对端反复抖动时不再逐条刷屏
PEER_MUTE_SEC=${WD_PEER_MUTE:-900}
peer_last_alert=0
# [2026-12-15] 端口反代下线后不再有 1080 SOCKS5 入口，改用核心 API 端口判活。
CORE_PORT=${TS_CORE_PORT:-9090}

# ---- 自动重启（v6.2 新增）----
# 原 DEAD 分支只告警不重启，服务被杀后无人拉起。
# 现加入指数退避的自动重启，避免服务起不来时形成重启风暴。
SVC=${WD_SVC:-/data/adb/service.d/ts-mcp-service.sh}
SVC_LOG=/data/local/tmp/ts-mcp-service.log
# [FIX 2026-12-25] DEGRADED 自愈要用：核心卡死时重启核心本身，
#   而不是把整个服务拉倒（服务进程是好的，重启它只会多断一次网）。
CONCORD_CTL=${WD_CONCORD_CTL:-/data/adb/modules/ts_mcp_gateway/scripts/ts-concord-service.sh}
RESTART_SETTLE=${WD_SETTLE:-30}          # 重启后最长等待秒数（上限）
RESTART_MIN_WAIT=${WD_MIN_WAIT:-10}       # 最短等待期，期内不判失败（防启动初期误判）
RESTART_STEPS=${WD_RESTART_STEPS:-60 120 300 900 1800}   # 连续失败的退避阶梯

# 时间戳函数必须在使用之前定义（STALE_LOCK 日志会用到）
ts() { date '+%Y-%m-%d %H:%M:%S'; }

# ---- 防 OOM（v6.5）----
# 2026-12-15 实测：内存被挤到 14.5G/15.1G 时，本进程（继承 -950）被 lmkd 清掉，
# 服务随后失去监护。这里把 oom_score_adj 显式提到 -1000，并在每轮巡检时为
# 受监护进程重设（系统可能在内存压力下把它重置回继承值）。
harden_oom() {
  _hp=${1:-$$}
  [ -w "/proc/$_hp/oom_score_adj" ] || return 1
  printf '%s\n' "-1000" > "/proc/$_hp/oom_score_adj" 2>/dev/null && return 0
  printf '%s\n' "-950"  > "/proc/$_hp/oom_score_adj" 2>/dev/null && return 0
  return 1
}

proc_tok() {
  _p=$1
  case "$_p" in ''|*[!0-9]*) return 1 ;; esac
  [ -r "/proc/$_p/stat" ] || return 1
  _r=$(awk '{e=0; for(i=1;i<=NF;i++) if(substr($i,length($i),1)==")") e=i; if(e==0) exit 1; st=$(e+1); if(st ~ /^Z/) exit 1; print $(e+20)}' "/proc/$_p/stat" 2>/dev/null)
  [ -n "$_r" ] || return 1
  echo "$_p:$_r"
}

# ---- 单例保护：已有存活 watchdog 则本次退出 ----
# [FIX 2026-12-25] 原来「读 WD_LOCK → 判断 → 写 WD_LOCK」三步之间没有互斥：
#   service.sh 每次执行都会拉起一个 watchdog，服务反复重启时会同时起两个，
#   双双读到空锁、双双写入、双双跑起来（实测见过 9031/12787 并存）。
#   两个 watchdog 各自拉起服务实例，是「服务关不掉 / 多实例」的源头。
#   改为 mkdir 原子占位：同一时刻只有一个实例能进入临界区。
WD_MUTEX=/data/local/tmp/.ts_wd_starting
_me=$(proc_tok $$)
if [ -n "$_me" ]; then
  # 互斥目录若被 kill -9 残留，超过 60s 就清掉，否则后续实例永远进不来
  if [ -d "$WD_MUTEX" ]; then
    _mt=$(stat -c %Y "$WD_MUTEX" 2>/dev/null | tr -cd '0-9')
    _nw=$(date +%s)
    if [ -n "$_mt" ] && [ $((_nw - _mt)) -gt 60 ]; then rm -rf "$WD_MUTEX" 2>/dev/null; fi
  fi
  _got=0; _w=0
  while [ "$_w" -lt 25 ]; do
    if mkdir "$WD_MUTEX" 2>/dev/null; then _got=1; break; fi
    sleep 0.2; _w=$((_w + 1))
  done
  if [ "$_got" -eq 1 ]; then
    _cur=$(cat "$WD_LOCK" 2>/dev/null)
    if [ -n "$_cur" ] && [ "$_cur" != "$_me" ]; then
      _cp=${_cur%%:*}
      if [ "$(proc_tok "$_cp" 2>/dev/null)" = "$_cur" ]; then
        # 假死检测：心跳超过 3 倍轮询间隔未更新（Doze 冻结等）则抢占
        _hb=$(cat "$HB_FILE" 2>/dev/null)
        _nowsec=$(date +%s)
        case "$_hb" in ''|*[!0-9]*) _hb=0 ;; esac
        if [ "$_hb" -gt 0 ] && [ $((_nowsec - _hb)) -gt "$STALE_SEC" ]; then
          kill -TERM "$_cp" 2>/dev/null
          sleep 2
          kill -KILL "$_cp" 2>/dev/null
          rm -f "$HB_FILE" 2>/dev/null
          echo "[$(ts)] [watchdog] STALE_LOCK: pid=$_cp hb $((_nowsec - _hb))s old (>${STALE_SEC}s), preempted" >> "$LOG"
        else
          rmdir "$WD_MUTEX" 2>/dev/null
          exit 0
        fi
      else
        # 锁里的 pid 已死：直接接管
        :
      fi
    fi
    printf '%s\n' "$_me" > "$WD_LOCK" 2>/dev/null
    printf '%s\n' "$(date +%s)" > "$HB_FILE" 2>/dev/null
    rmdir "$WD_MUTEX" 2>/dev/null
    # [FIX 2026-12-25] TERM/INT/HUP 必须自己退出。
    #   原来四者共用一个 trap：`'rm -f "$WD_LOCK" "$HB_FILE"'`，
    #   收到 TERM 只删了锁文件、没有 exit，shell 处理完 trap 继续跑主循环 ——
    #   于是 action.sh 的 `kill -TERM $watchdog_pid` 永远杀不死 watchdog，
    #   它被删了锁还活着，回头又把刚停掉的服务拉起来。
    #   实测：20263 这个实例被 TERM 后锁文件消失了，进程却一直活到第二天早上。
    #   这就是「点了关闭服务，过一会儿又自己跑起来」的真正原因。
    trap 'rm -f "$WD_LOCK" "$HB_FILE" 2>/dev/null; exit 0' INT TERM HUP
    trap 'rm -f "$WD_LOCK" "$HB_FILE" 2>/dev/null' EXIT
  else
    # 5 秒内拿不到互斥权：说明有别的实例正在初始化，本次退出
    exit 0
  fi
fi

# v6.5: 启动即硬化自身（循环内的那份要等满一个 INTERVAL 才轮到）
harden_oom $$

port_ok() {
  _h=$(printf '%04X' "$1" 2>/dev/null) || return 1
  awk -v pat=":$_h\$" 'NR>1 && $4=="0A" && $2 ~ pat {f=1} END{exit !f}' /proc/net/tcp 2>/dev/null && return 0
  [ -f /proc/net/tcp6 ] && awk -v pat=":$_h\$" 'NR>1 && $4=="0A" && $2 ~ pat {f=1} END{exit !f}' /proc/net/tcp6 2>/dev/null && return 0
  return 1
}

# 三层判定：区分「本隧坏」「对端不可达」「正常」
#   0 = OK（端到端通，4xx/5xx 也算通）
#   1 = PEER_UNREACHABLE（直连超时，但对端不可控）——不归本隧故障
#   2 = TUNNEL_DEAD（本机链路不通）——本隧真故障
# [2026-12-15] 改为直连探针：不再经 127.0.0.1:1080 的 SOCKS5 中转，
#   100.64/10 由核心 TUN 直接接管，curl 直连即可。
probe3() {
  command -v curl >/dev/null 2>&1 || return 0
  _r=$(timeout 14 curl -s -o /dev/null \
        -w '%{http_code} %{exitcode}' --max-time 12 \
        "http://$PROBE_HOST:$PROBE_PORT/" 2>/dev/null)
  _h=${_r%% *}
  _e=${_r##* }
  case "$_e" in
    0)  case "$_h" in 2*|3*|4*|5*) return 0 ;; *) return 1 ;; esac ;;
    7)  return 2 ;;
    97) return 1 ;;
    28) return 1 ;;
    *)  return 2 ;;
  esac
}

# 取退避等待秒数：$1=连续失败次数
# 服务是否「刚启动」（主状态文件在 STARTUP_GRACE 内更新过）
# 服务是否「刚启动」。mtime 不可用时返回 0（视为刚启动→延后），
#   但由调用侧用 UNKNOWN_MAX 控制最多延后几次，避免永久不重启。
svc_just_started() {
  if [ ! -f "$MAIN" ]; then
    # [FIX 2026-12-25] 这里原来 return 0（当作「刚启动」）。
    #   问题：调用侧是 `if svc_just_started; then _defer=1; unknown_n=0
    #         elif [ "$SVC_MTIME_UNKNOWN" -eq 1 ]; then ...`
    #   第一个分支一旦命中，unknown_n 就被清零，后面的 UNKNOWN_MAX 兜底
    #   永远走不到 —— 状态文件不存在时 watchdog 会无限期「延后重启」。
    #   实测：02:50–04:55 连续 11 小时每两分钟打一条 "restart deferred
    #   (service started within 90s)"，而服务 23:04 就已经停了。
    #   改成 return 1（不延后），让调用侧去数 UNKNOWN_MAX，最多延后 3 轮。
    SVC_MTIME_UNKNOWN=1
    return 1
  fi
  _mt=$(stat -c "%Y" "$MAIN" 2>/dev/null)
  case "$_mt" in
    ''|*[!0-9]*) SVC_MTIME_UNKNOWN=1; return 1 ;;
  esac
  SVC_MTIME_UNKNOWN=0
  [ $(( $(date +%s) - _mt )) -le "$STARTUP_GRACE" ]
}

# ---- [FIX 2026-12-15] 卡死现场快照 ----
# 卡死时主服务循环自己可能已被拖住，watchdog 是独立进程还能跑。
#   1 分钟负载超过 2 倍核数就存一份现场，事后不用靠回忆复盘。
SNAP_DIR=/data/local/tmp/ts_stuck
SNAP_LAST=0
snap_stuck() {
  mkdir -p "$SNAP_DIR" 2>/dev/null || return 0
  _sf="$SNAP_DIR/$(date +%Y%m%d-%H%M%S).log"
  {
    echo "=== time=$(ts)  load=$(cat /proc/loadavg 2>/dev/null)"
    echo "--- mem";      free -m 2>/dev/null
    echo "--- pressure"; cat /proc/pressure/cpu /proc/pressure/memory /proc/pressure/io 2>/dev/null
    echo "--- top";      top -b -n 1 -m 20 2>/dev/null
    echo "--- route";    ip route show table main 2>/dev/null
    echo "--- bypass";   ls -la /data/local/tmp/ts_bypass.on 2>/dev/null
    echo "--- D 状态进程"; ps -A -o pid,stat,args 2>/dev/null | awk '$2 ~ /^D/'
    echo "--- 主服务状态"; cat "$MAIN" 2>/dev/null
  } > "$_sf" 2>&1
  # 每份几十 KB，只留最近 5 份
  ls -1t "$SNAP_DIR"/*.log 2>/dev/null | tail -n +6 | while read -r _ob; do rm -f "$_ob" 2>/dev/null; done
}

restart_delay() {
  _i=$1
  _last=0
  for _s in $RESTART_STEPS; do
    _last=$_s
    if [ "$_i" -le 1 ]; then
      echo "$_s"
      return
    fi
    _i=$((_i - 1))
  done
  echo "$_last"
}

# 拉起主服务。成功返回 0，失败/跳过返回 1。
# 检查「锁里有活的主进程」
lock_alive_pid() {
  _p=$(cat "$LOCK/pid" 2>/dev/null)
  if [ -n "$_p" ] && proc_tok "$_p" >/dev/null 2>&1; then
    echo "$_p"
    return 0
  fi
  return 1
}

do_restart() {
  if [ ! -f "$SVC" ]; then
    echo "[$(ts)] [watchdog] RESTART aborted: $SVC missing" >> "$LOG"
    return 1
  fi
  # 二次确认没有活实例：proc_tok 已排除僵尸，可防双实例抢端口
  if _a=$(lock_alive_pid); then
    echo "[$(ts)] [watchdog] RESTART aborted: pid=$_a still alive" >> "$LOG"
    return 1
  fi
  # [FIX 2026-12-19] 显式 /system/bin/sh，和 service.sh 保持一致。
  #   watchdog 自己可能是被 busybox sh 拉起来的，直接写 `sh` 会继承成 busybox sh，
  #   开机早期那种 PATH 环境下 mem_stats 取不到进程（界面内存恒 0MB）。
  setsid /system/bin/sh "$SVC" >> "$SVC_LOG" 2>&1 < /dev/null &
  _child=$!
  echo "[$(ts)] [watchdog] RESTART: spawned $SVC, wait up to ${RESTART_SETTLE}s" >> "$LOG"

  # [P2 优化] 短轮询替代固定 sleep：
  #   就绪 → 提前返回 0；确定失败 → 提前返回 1；超时 → 返回 0（交给下一轮判定）
  _w=0
  while [ "$_w" -lt "$RESTART_SETTLE" ]; do
    sleep 1
    _w=$((_w + 1))
    if _np=$(lock_alive_pid); then
      if port_ok "$CORE_PORT"; then
        echo "[$(ts)] [watchdog] RESTART ready in ${_w}s (pid=$_np)" >> "$LOG"
        return 0
      fi
    elif [ "$_w" -ge "$RESTART_MIN_WAIT" ] && ! kill -0 "$_child" 2>/dev/null; then
      # 过了最短等待期，且启动器已退出、锁里无活 pid → 判定启动失败
      echo "[$(ts)] [watchdog] RESTART failed in ${_w}s (child exited, no live pid)" >> "$LOG"
      return 1
    fi
  done
  echo "[$(ts)] [watchdog] RESTART settle timeout after ${RESTART_SETTLE}s" >> "$LOG"
  return 0
}

fails=0; round=0; last_level=""
rfail=0            # 连续重启次数（退避等级）
next_restart=0     # 下次允许重启的 epoch；0 = 立即可重启
# [FIX 复审] 服务「起来又挂」时不得立即重置退避，否则形成短周期重启。
# 需连续 OK 达到该轮数才认为真稳定。
# 距上次故障稳定多久才重置退避（秒）
STABLE_SECS=${WD_STABLE_SECS:-180}
last_bad_ts=0     # 最近一次非 OK（不含 PEER_DOWN）的 epoch
# [FIX 复审] warming up 保护只能看「服务是否刚启动」，不能看 watchdog 自己的轮数。
#   新起的 watchdog 遇到早已死掉的服务时，若按 round<=2 延后，会白等 2 轮。
#   用主状态文件 mtime 判定：距今 <= STARTUP_GRACE 才算刚启动。
STARTUP_GRACE=${WD_STARTUP_GRACE:-90}
# stat/mtime 不可用时的最大延后次数（防保护失效变永不重启）
UNKNOWN_MAX=${WD_UNKNOWN_MAX:-3}
unknown_n=0
SVC_MTIME_UNKNOWN=0
while :; do
  # [FIX 2026-12-25] 后台 sleep + wait，让 trap 能立刻响应。
  #   前台 `sleep 120` 期间收到 TERM，toybox sh 要等 sleep 跑完才处理 trap
  #   （实测 kill -TERM 后 3 秒进程还在），于是「关闭服务」要等最多 2 分钟
  #   才真正停住；这期间 watchdog 很可能已经抢在 trap 之前把服务拉起来了。
  #   改用后台 sleep：wait 会被信号打断，trap 立即执行。
  sleep "$INTERVAL" &
  _wd_sleep=$!
  wait $_wd_sleep 2>/dev/null
  _wd_sleep=
  round=$((round+1))
  st=$(head -n1 "$MAIN" 2>/dev/null)
  att=$(head -n1 "$ATTEMPT" 2>/dev/null)
  _att_epoch=${att%%\|*}
  [ "$_att_epoch" != "$att" ] && att=${att#*\|}
  spid=""
  case "$st" in RUNNING:*) spid=${st#RUNNING:}; spid=${spid%%:*} ;; esac
  [ -z "$spid" ] && spid=$(cat "$LOCK/pid" 2>/dev/null)

  # 受控恢复窗口：service.d 处于 backoff 时不算非预期死亡
  # 格式 <BIDX>|<next_retry_epoch>|<writer_pid>；writer 已死则窗口作废
  rec_until=0
  if [ -f "$RECOVER_FILE" ]; then
    _rv=$(head -n1 "$RECOVER_FILE" 2>/dev/null)
    _rec_pid=""
    case "$_rv" in
      *\|*\|*) _rec_pid=${_rv##*\|}; rec_until=${_rv%\|*} ;;
      *)        rec_until=0 ;;
    esac
    rec_until=${rec_until##*\|}
    case "$rec_until" in ''|*[!0-9]*) rec_until=0 ;; esac
    if [ -n "$_rec_pid" ] && ! proc_tok "$_rec_pid" >/dev/null 2>&1; then
      rec_until=0
    fi
  fi
  now=$(date +%s)
  printf '%s\n' "$now" > "$HB_FILE" 2>/dev/null

  # v6.5: 每轮把自身与受监护进程拉回 -1000（用户态进程，非 root 时静默跳过）
  harden_oom $$
  [ -n "$spid" ] && harden_oom "$spid"
  _ccpid=$(cat /data/local/tmp/ts_concord.pid 2>/dev/null | tr -cd '0-9')
  [ -n "$_ccpid" ] && harden_oom "$_ccpid"

  if [ -z "$spid" ]; then
    # 区分「主动停止」与「异常死亡」：service 的 trap 会写 STOPPED:pid
    case "$st" in
      STOPPED:*) level=DEAD; reason="已按信号停止 (main=$st)，将重启" ;;
      *)         level=DEAD; reason="服务进程不存在 (main=$st)" ;;
    esac
  elif ! proc_tok "$spid" >/dev/null 2>&1; then
    level=DEAD; reason="服务进程 pid=$spid 已退出/僵尸 (main=$st)"
  elif ! port_ok "$CORE_PORT"; then
    level=DEGRADED; reason="进程活着但核心 API :$CORE_PORT 未监听"
  else
    probe3; _pr=$?
    if [ "$_pr" -eq 0 ]; then
      level=OK; reason=""
    elif [ "$_pr" -eq 1 ]; then
      level=PEER_DOWN; reason="隧道正常，对端 $PROBE_HOST:$PROBE_PORT 不可达"
    else
      level=DEGRADED; reason="核心 API 端口在但端到端探测失败（疑似核心卡死）"
    fi
  fi

  # DEAD 但处于 service.d 的受控 backoff 窗口内 -> 降级为 RECOVERING
  if [ "$level" = DEAD ] && [ "$rec_until" -gt "$now" ]; then
    level=RECOVERING; reason="$reason (退避恢复中，至 $(date -d @$rec_until +%H:%M:%S 2>/dev/null || echo $rec_until))"
  fi

  case "$level" in
    OK)
      if [ "$fails" -gt 0 ]; then
        echo "[$(ts)] [watchdog] 已恢复（此前 $fails 次异常）" >> "$LOG"
      elif [ "$round" -eq 1 ]; then
        echo "[$(ts)] [watchdog] 正常：pid=$spid，:$CORE_PORT+隧道通，state=$st" >> "$LOG"
      fi
      # 真正恢复（OK）才解除 PEER_DOWN 冷却
      peer_last_alert=0
      fails=0
      # [FIX 复审2] 用「距上次失败已稳定多久」判定，而不是「连续 OK 轮数」。
      #   原因：持续抖动时轮数可能永远达不到阈值 → 退避永不重置 → 后续恢复变慢。
      #   同时：PEER_DOWN 不算本服务不稳定，不清 last_bad_ts（见该分支注释）。
      if [ "$rfail" -gt 0 ] && \
         [ $(( $(date +%s) - last_bad_ts )) -ge "$STABLE_SECS" ]; then
        echo "[$(ts)] [watchdog] stable ${STABLE_SECS}s since last fault, restart backoff reset (was level=$rfail)" >> "$LOG"
        rfail=0
        next_restart=0
      fi ;;
    DEAD)
      echo "[$(ts)] [watchdog] 服务死亡：$reason" >> "$LOG"
      fails=0
      last_bad_ts=$(date +%s)
      # [FIX 复审] 延后条件只看「服务是否真的刚启动」（主状态文件 mtime），
      #   不看 watchdog 自己的 round —— 新起的 watchdog 遇到早已死掉的服务时
      #   若按 round 延后，会白等 2 轮（实测 4 分钟）。
      #   mtime 不可用（UNKNOWN）时 fail-safe 延后，但最多 UNKNOWN_MAX 次。
      _defer=0
      if svc_just_started; then
        _defer=1
        unknown_n=0
        echo "[$(ts)] [watchdog] restart deferred (service started within ${STARTUP_GRACE}s)" >> "$LOG"
      elif [ "$SVC_MTIME_UNKNOWN" -eq 1 ]; then
        unknown_n=$((unknown_n + 1))
        if [ "$unknown_n" -le "$UNKNOWN_MAX" ]; then
          _defer=1
          echo "[$(ts)] [watchdog] restart deferred (mtime unknown ${unknown_n}/${UNKNOWN_MAX})" >> "$LOG"
        else
          unknown_n=0
          echo "[$(ts)] [watchdog] mtime unknown x${UNKNOWN_MAX}, forcing restart" >> "$LOG"
        fi
      else
        unknown_n=0
      fi
      if [ "$_defer" -eq 0 ]; then
        if [ "$(date +%s)" -lt "$next_restart" ]; then
          echo "[$(ts)] [watchdog] restart suppressed, retry in $((next_restart - $(date +%s)))s (level=$rfail)" >> "$LOG"
        elif do_restart; then
          rfail=$((rfail + 1))
          _d=$(restart_delay "$rfail")
          next_restart=$(( $(date +%s) + _d ))
          echo "[$(ts)] [watchdog] restart ok, next allowed in ${_d}s (level=$rfail)" >> "$LOG"
        else
          rfail=$((rfail + 1))
          _d=$(restart_delay "$rfail")
          next_restart=$(( $(date +%s) + _d ))
          echo "[$(ts)] [watchdog] restart skipped/failed, backoff ${_d}s (level=$rfail)" >> "$LOG"
        fi
      fi ;;
    RECOVERING)
      last_bad_ts=$(date +%s)
      if [ "$round" -eq 1 ] || [ "$last_level" != "RECOVERING" ]; then
        echo "[$(ts)] [watchdog] 退避恢复中：$reason" >> "$LOG"
      fi
      fails=0 ;;
    PEER_DOWN)
      # peer 故障不归本服务，不改 last_bad_ts（重启本地也解决不了）
      # [FIX] 冷却机制：对端反复抖动（断→好→断）时不逐条刷屏。
      #   last_level 仍如实记录，只是日志行合并；真正 OK 后冷却解除。
      _now=$(date +%s)
      if [ "$round" -eq 1 ] || { [ "$last_level" != "PEER_DOWN" ] && [ $(( _now - peer_last_alert )) -ge "$PEER_MUTE_SEC" ]; }; then
        echo "[$(ts)] [watchdog] 对端不可达：$reason" >> "$LOG"
        peer_last_alert=$_now
      elif [ "$last_level" != "PEER_DOWN" ]; then
        echo "[$(ts)] [watchdog] 对端不可达（冷却中，同因 $(( PEER_MUTE_SEC - (_now - peer_last_alert) ))s 内不重复报）：$reason" >> "$LOG"
      fi
      fails=0 ;;
    *)
      last_bad_ts=$(date +%s)
      # 首轮尚未就绪（服务刚启动，tailscaled 绑端需 10s+），不当作故障
      if [ "$round" -eq 1 ] && [ "$fails" -eq 0 ]; then
        echo "[$(ts)] [watchdog] warming up: $reason" >> "$LOG"
        fails=0
      else
        fails=$((fails+1))
        # [FIX 2026-12-25] DEGRADED 原来只打日志、永不重启。
        #   实测 20:04–20:50 连续 46 分钟每 4 分钟报一次「核心 API 端口在但
        #   端到端探测失败」，核心一直卡死、代理全程不通 —— 自愈等于没有。
        #   改为连续 3 轮（约 6 分钟）后重启核心；重启走退避，防重启风暴。
        if [ "$fails" -ge 3 ] && [ "$(date +%s)" -ge "$next_restart" ]; then
          echo "[$(ts)] [watchdog] DEGRADED x$fails 持续，重启核心: $reason (main=$st)" >> "$LOG"
          fails=0
          if [ -x "$CONCORD_CTL" ]; then
            sh "$CONCORD_CTL" restart >> "$SVC_LOG" 2>&1
            echo "[$(ts)] [watchdog] core restart issued" >> "$LOG"
          else
            echo "[$(ts)] [watchdog] WARN: $CONCORD_CTL missing, cannot restart core" >> "$LOG"
          fi
          rfail=$((rfail + 1))
          _d=$(restart_delay "$rfail")
          next_restart=$(( $(date +%s) + _d ))
          echo "[$(ts)] [watchdog] core restart backoff ${_d}s (level=$rfail)" >> "$LOG"
        elif [ "$fails" -ge 2 ]; then
          echo "[$(ts)] [watchdog] DEGRADED x$fails: $reason (main=$st attempt=$att)" >> "$LOG"
        fi
      fi ;;
  esac
  last_level=$level
  # 卡死现场快照：1 分钟负载超过 2×核数就抓一份，5 分钟内不重复抓
  _la=$(awk '{print $1}' /proc/loadavg 2>/dev/null)
  _nc=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null)
  case "$_nc" in ''|*[!0-9]*) _nc=8 ;; esac
  [ "$_nc" -lt 1 ] && _nc=8
  _thr=$(( _nc * 2 ))
  _now_l=$(date +%s)
  if [ -n "$_la" ] && [ $(( _now_l - SNAP_LAST )) -ge 300 ] \
     && awk -v a="$_la" -v t="$_thr" 'BEGIN{exit !(a>t)}'; then
    SNAP_LAST=$_now_l
    snap_stuck
    echo "[$(ts)] [watchdog] 负载 ${_la} > ${_thr}，已抓现场快照" >> "$LOG"
  fi
  [ "$MAX_ROUNDS" -gt 0 ] && [ "$round" -ge "$MAX_ROUNDS" ] && break
done
