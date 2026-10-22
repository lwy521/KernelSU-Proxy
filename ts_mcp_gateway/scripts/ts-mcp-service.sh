#!/system/bin/sh
# ts-mcp-service.sh v6.0 — Tailscale MCP Gateway 统一服务
# 原生 tailscaled + Node.js 反代 + 网络切换感知 + 分级自愈
# KernelSU /data/adb/service.d/ 开机自启
#
# v6.0 变更（核心：分级健康检查，取代 v5.2 的"失败就重启整套"）：
#   三层归因: L1本地网络 / L2对端存活 / L3 SOCKS5隧道
#   指数退避: 30s -> 2m -> 8m -> 30m，杜绝重启风暴
#   防误判:   对端服务挂时本地只告警不重启（本次真实事故的教训）
#   恢复检测: 连续2次成功才复位，避免抖动
#   日志轮转: 按行数截断，不再无限增长
#
# v5.2 及以前的修复（保留）：
#  A: tcp_alive awk 正则 -> substr 纯字符串匹配
#  E1: kill_port_user 单点 ss -> netstat + /proc 反查兜底
#  E2: setsid -- 选项边界隔离
#  B: curl -H @- -> 600 权限 header 文件
#  E3: get_net_sig 加 /proc/net/route 兜底
#  D: HAVE_CURL=0 分支不再污染 FC；http_code 空值兜底
#  E4: 变量全部加引号
#  E5: token 字符集校验
#
# 部署前需替换:
#   TS_IP=YOUR_TS_PEER_IP   -> 实际 Tailscale 对端 IP
#   BEARER_TOKEN 默认值      -> 实际 MCP Gateway token (或放 $TOKEN_FILE)

TS_BIN=/data/adb/tailscale/tailscaled
TS_STATE=/data/adb/tailscale
TS_SOCK=$TS_STATE/tailscaled.sock
TS_LOG=$TS_STATE/tailscaled.log
SOCKS5_PORT=1080
LOCAL_PORT=13102
TS_IP=YOUR_TS_PEER_IP
TS_PORT=3100
PID_DIR=/data/adb/tailscale
LOG=/data/local/tmp/ts-mcp-service.log
HEALTH_INTERVAL=30
TOKEN_FILE=$PID_DIR/bearer_token.conf

# ---- v6.0 分级健康检查配置 ----
# 判据设计(三层归因): 失败时不盲目重启, 先分清是谁的锅
#   L1 网络层: 手机自己还有没有网(默认路由 + 对外连通)
#   L2 对端层: 对端服务还活着吗(经 SOCKS5 打第二个端口做交叉验证)
#   L3 隧道层: SOCKS5 本身通不通
# 退避: 连续失败时重启间隔指数拉长(30s->2m->8m->30m), 避免重启风暴耗电
# 对端故障: 判定为对端挂了时, 本地只告警不重启, 等对端恢复自动复位
E2E_TIMEOUT=5
PROBE_TIMEOUT=4
FC_RESET_OK=2          # 连续2次成功才复位(避免抖动误判恢复)
BACKOFF_STEPS="30 120 480 1800"   # 重试间隔阶梯(秒), 用完最后一级
PEER_ALIVE_PORT=3000   # 对端存活探针端口(与主目标3100不同, 用于交叉验证)
PEER_ALIVE_PATH=/
MAX_LOG_LINES=400
STATE_FILE=$PID_DIR/health.state

# ---- P3: 路径校验（P3-2: dirname 加引号 + readlink 兜底） ----
PROOT=/data/user/0/com.ai.assistance.operit/files/usr/bin/proot
PROOT_REAL=$(readlink -f "$PROOT" 2>/dev/null || echo "$PROOT")
OPERIT_APP=$(dirname "$PROOT_REAL")
ROOTFS=/data/user/0/com.ai.assistance.operit/files/usr/var/lib/proot-distro/installed-rootfs/ubuntu
# Android 视角的实路径（校验用） vs proot 内路径（node 参数用）
PROXY_REAL=$ROOTFS/home/operit/ts_mcp_proxy.js
PROXY_SCRIPT=/home/operit/ts_mcp_proxy.js

# ---- P3-5: curl 依赖检查（缺失则降级 TCP 探测） ----
HAVE_CURL=1
command -v curl >/dev/null 2>&1 || HAVE_CURL=0

[ -x "$TS_BIN" ] || { echo "FATAL: tailscaled missing: $TS_BIN"; exit 1; }
[ -n "$OPERIT_APP" ] && [ -d "$OPERIT_APP" ] || { echo "FATAL: OPERIT_APP invalid: '$OPERIT_APP'"; exit 1; }
[ -x "$PROOT" ] || { echo "FATAL: proot missing: $PROOT"; exit 1; }
[ -d "$ROOTFS" ] || { echo "FATAL: rootfs missing: $ROOTFS"; exit 1; }
[ -f "$PROXY_REAL" ] || [ -f "$ROOTFS/home/operit/.l2s.ts_mcp_proxy.js" ] \
  || { echo "FATAL: proxy script missing: $PROXY_REAL"; exit 1; }

# ---- P2-4: 代理变量清理移到脚本顶部（所有网络操作之前） ----
unset HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY http_proxy https_proxy all_proxy 2>/dev/null

# ---- P3: 确保目录存在（必须在 token/header 写入之前） ----
mkdir -p "$PID_DIR" || { echo "FATAL: cannot create $PID_DIR"; exit 1; }

# ---- P3: token 外部化（不存在则用内置默认，首次自动生成） ----
# 生产环境建议: 将真实 token 写入 $TOKEN_FILE (chmod 600), 不要硬编码在脚本里
if [ -f "$TOKEN_FILE" ]; then
  BEARER_TOKEN=$(cat "$TOKEN_FILE" 2>/dev/null | tr -d ' \r\n')
else
  BEARER_TOKEN="REPLACE_WITH_YOUR_MCP_GATEWAY_TOKEN"
  echo -n "$BEARER_TOKEN" > "$TOKEN_FILE" 2>/dev/null
  chmod 600 "$TOKEN_FILE" 2>/dev/null
fi
[ -n "$BEARER_TOKEN" ] || { echo "FATAL: bearer token empty"; exit 1; }
# E-5: token 字符集校验，防止畸形 header 导致假故障循环
case "$BEARER_TOKEN" in
  *[!A-Za-z0-9_.~-]*) echo "FATAL: token contains invalid chars"; exit 1 ;;
esac
# B: header 文件方式（避免 @- stdin 版本门槛 + ps 泄露）
HEADER_FILE=$PID_DIR/curl_headers.conf
printf 'Authorization: Bearer %s' "$BEARER_TOKEN" > "$HEADER_FILE" 2>/dev/null
chmod 600 "$HEADER_FILE" 2>/dev/null
[ -s "$HEADER_FILE" ] || { echo "FATAL: header file empty"; exit 1; }

export LD_LIBRARY_PATH="$OPERIT_APP:/system/lib64"
export TMPDIR=/data/user/0/com.ai.assistance.operit/files/usr/tmp

# ---- P1-3: 日志轮转（超 1MB 转 .1） ----
log() {
  if [ -f "$LOG" ] && [ "$(wc -c < "$LOG" 2>/dev/null)" -gt 1048576 ]; then
    mv "$LOG" "$LOG.1" 2>/dev/null
  fi
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "$LOG"
}

# ---- P0-1: 网络签名（不依赖 ip 命令格式；多级兜底） ----
get_net_sig() {
  local dev ip sig
  # 首选 /proc/net/route（不依赖 ip 二进制，Android 通用）
  dev=$(awk '$2=="00000000"{print $1; exit}' /proc/net/route 2>/dev/null)
  # 兜底 1: ip route show default
  if [ -z "$dev" ]; then
    dev=$(ip route show default 2>/dev/null | head -1 | sed -n 's/.*dev \([^ ]*\).*/\1/p')
  fi
  # 兜底 2: ip route get 探测出口
  if [ -z "$dev" ]; then
    dev=$(ip route get 8.8.8.8 2>/dev/null | sed -n 's/.*dev \([^ ]*\).*/\1/p' | head -1)
  fi
  if [ -z "$dev" ]; then echo "none:noip"; return; fi
  ip=$(ip -4 addr show "$dev" 2>/dev/null | sed -n 's/.*inet \([^ ]*\).*/\1/p' | head -1)
  echo "${dev}:${ip:-noip}"
}

# ---- P1-1: 端口探测（只认 LISTEN 状态 0A；纯字符串匹配，不依赖 awk 正则） ----
tcp_alive() { # $1=port
  local port="$1" hex
  hex=$(printf '%04X' "$port" 2>/dev/null) || return 1
  [ -n "$hex" ] || return 1
  # 在 /proc/net/tcp 中找 local_addr:port 且状态为 0A(LISTEN)
  # 用 awk 字符串比（substr 判断端口后缀），不依赖正则和字段序号
  awk -v port=":$hex" '
    {
      # $2=local_address st；$2 形如 0100007F:1F90，$4 是状态
      if (substr($2, length($2)-length(port)+1) == port && $4 == "0A") { f=1; exit }
    }
    END { exit !f }
  ' /proc/net/tcp /proc/net/tcp6 2>/dev/null
}

# ---- v6.0: L1 网络层判据(手机自己还有没有网) ----
# 只看默认路由 + TCP 连通, 不用 DNS(避免 DNS 故障污染判据)
net_online() {
  # 无默认路由 → 必然没网
  ip route show default >/dev/null 2>&1 || return 1
  [ -n "$(ip route show default 2>/dev/null)" ] || return 1
  # 有路由但 TCP 不通 → 假连接(常见于 captive portal)
  # 用 raw.githubusercontent.com:443 做连通锚点, 不依赖对端是否开机
  [ "$HAVE_CURL" -eq 1 ] || return 0
  curl -s -o /dev/null --connect-timeout 3 --max-time 4 \
    https://raw.githubusercontent.com/ >/dev/null 2>&1
  [ $? -eq 0 ] || return 1
  return 0
}

# ---- v6.0: L2 对端层判据(对端还活着吗) ----
# 经 SOCKS5 打另一个端口(3000)。若 3000 通而主目标不通 → 对端主服务挂了
# 若 3000 也不通 → 要么对端整机下线, 要么隧道坏(交给 L3 区分)
peer_alive() {
  [ "$HAVE_CURL" -eq 1 ] || return 2   # 2=无法判断
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time $PROBE_TIMEOUT \
    --socks5-hostname 127.0.0.1:$SOCKS5_PORT \
    "http://$TS_IP:$PEER_ALIVE_PORT$PEER_ALIVE_PATH" 2>/dev/null)
  [ $? -eq 0 ] && [ -n "$code" ] && [ "$code" != "000" ]
}

# ---- v6.0: L3 隧道层判据(SOCKS5 本身通不通) ----
# 用一个必然超时的保留段地址测 SOCKS5 握手: 能完成握手=隧道层健康
# 选 10.255.255.1(RFC1918 保留段, 公网不可达), 期望连接超时而非 SOCKS 拒绝
socks5_alive() {
  [ "$HAVE_CURL" -eq 1 ] || return 2
  # 关键: 看 curl 退出码而不是 http_code
  # rc=28 超时 = SOCKS5 握手成功但目标不可达 → 隧道健康
  # rc=97/7 等 = SOCKS5 握手失败 → 隧道坏
  curl -s -o /dev/null --max-time 3 \
    --socks5-hostname 127.0.0.1:$SOCKS5_PORT \
    "http://10.255.255.1/" >/dev/null 2>&1
  local rc=$?
  # 28(超时)/56(recv fail) 都说明握手过了
  [ "$rc" -eq 28 ] || [ "$rc" -eq 56 ] && return 0
  return 1
}

# ---- v6.0: 退避间隔(指数拉长, 避免重启风暴) ----
backoff_delay() {
  local idx=$1 step
  # BACKOFF_STEPS 按空格遍历, 越界取最后一个
  local i=0
  for step in $BACKOFF_STEPS; do
    if [ "$i" -eq "$idx" ]; then echo "$step"; return; fi
    i=$((i+1))
  done
  echo "$step"   # 超出阶梯 → 用最后一级
}

# ---- v6.0: 日志轮转(按行数, 避免无限增长) ----
log_rotate() {
  [ -f "$LOG" ] || return 0
  local n
  n=$(wc -l < "$LOG" 2>/dev/null)
  [ -n "$n" ] && [ "$n" -gt "$MAX_LOG_LINES" ] || return 0
  tail -n $((MAX_LOG_LINES / 2)) "$LOG" > "$LOG.tmp" 2>/dev/null && mv -f "$LOG.tmp" "$LOG"
}

# ---- P0/E1: 精确杀掉占用指定端口的进程（多级兜底，避免单点依赖 ss -p） ----
kill_port_user() {
  local p=$1 pid
  # 首选: ss -tlnp
  pid=$(ss -tlnp 2>/dev/null | grep ":$p " | sed -n 's/.*pid=\([0-9]*\).*/\1/p' | head -1)
  # 兜底 1: netstat -tlnp
  if [ -z "$pid" ]; then
    pid=$(netstat -tlnp 2>/dev/null | awk -v port=":$p" 'index($4, port) == length($4)-length(port)+1 {split($7,a,"/"); print a[1]; exit}')
  fi
  if [ -n "$pid" ]; then
    log "kill port $p pid=$pid"
    kill -9 "$pid" 2>/dev/null
    sleep 1
  fi
}

# ---- P2-2: 开机等待网络就绪（最多 120s，超时仍启动但记 WARN） ----
wait_network() {
  local i=0
  while [ $i -lt 60 ]; do
    [ "$(get_net_sig)" != "none:noip" ] && { log "network ready after ${i}x2s"; return 0; }
    i=$((i+1)); sleep 2
  done
  log "WARN: no network after 120s, starting anyway"
  return 1
}

start_tailscaled() {
  log "Starting tailscaled..."
  kill_port_user $SOCKS5_PORT
  # P0-3: setsid 孤儿化；E-2: `--` 隔离 setsid 与程序参数
  setsid -- "$TS_BIN" --tun=userspace-networking \
    --socks5-server=127.0.0.1:$SOCKS5_PORT \
    --statedir="$TS_STATE" --socket="$TS_SOCK" \
    >> "$TS_LOG" 2>&1 < /dev/null &
  TS_PID=$!
  # P0: 等 SOCKS5 端口就绪（TCP 探测，最多 30s）
  local i=0
  while [ $i -lt 30 ]; do
    if tcp_alive $SOCKS5_PORT; then
      log "tailscaled ready (pid=$TS_PID) after ${i}s"
      return 0
    fi
    i=$((i+1)); sleep 1
  done
  log "WARN: tailscaled not ready after 30s (pid=$TS_PID)"
  return 1
}

restart_tailscaled() {
  log "NET CHANGE: restarting tailscaled..."
  kill_port_user $SOCKS5_PORT
  sleep 1
  start_tailscaled
  return $?
}

start_proxy() {
  log "Starting Node.js proxy..."
  kill_port_user $LOCAL_PORT
  # P1: 环境白名单——清掉代理等可能干扰 proot/网络的变量，保留 LD_LIBRARY_PATH/TMPDIR
  # P0: node 真身检测——Operit 的 /usr/bin/node 是 link2symlink 符号链接链,
  #     在 KernelSU 原生启动的 proot 里解析会失败（/data/data 绝对路径不可见），
  #     直接调用真实二进制 .l2s.node0001.0002 可绕过
  NODE_BIN=/usr/bin/.l2s.node0001.0002
  [ -e "$ROOTFS$NODE_BIN" ] || NODE_BIN=/usr/bin/node
  # P1-5: proxy 脚本 l2s 兜底——rootfs 内脚本可能也被 link2symlink 处理
  # P1-4: 优先检测 .l2s 真身（若 rootfs 内脚本被 link2symlink 处理），否则用普通路径
  PSCRIPT=/home/operit/ts_mcp_proxy.js
  [ -e "$ROOTFS/home/operit/.l2s.ts_mcp_proxy.js" ] && PSCRIPT=/home/operit/.l2s.ts_mcp_proxy.js
  # P0-3: setsid 孤儿化；E-2: `--` 隔离 setsid 与 proot 参数
  setsid -- "$PROOT" -0 -r "$ROOTFS" --link2symlink \
    -b /dev -b /proc -b /sys \
    -b /data/user/0/com.ai.assistance.operit/files/tmp:/dev/shm \
    -b /proc/self/fd:/dev/fd \
    -b /storage/emulated/0:/sdcard \
    -b /data/local/tmp \
    -b /data/user/0/com.ai.assistance.operit \
    -b /data/user/0/com.ai.assistance.operit/files \
    -b "$ROOTFS/proc/.stat:/proc/stat" \
    -b "$ROOTFS/proc/.loadavg:/proc/loadavg" \
    -b "$ROOTFS/proc/.uptime:/proc/uptime" \
    -b "$ROOTFS/proc/.version:/proc/version" \
    -b "$ROOTFS/proc/.vmstat:/proc/vmstat" \
    -b "$ROOTFS/proc/.sysctl_entry_cap_last_cap:/proc/sys/kernel/cap_last_cap" \
    -b "$ROOTFS/proc/.sysctl_inotify_max_user_watches:/proc/sys/fs/inotify/max_user_watches" \
    -w /root "$NODE_BIN" "$PSCRIPT" >> "$LOG" 2>&1 < /dev/null &
  PROXY_PID=$!
  echo $PROXY_PID > $PID_DIR/proxy.pid
  sleep 1
  # P0: 端口探测代替 kill -0
  if tcp_alive $LOCAL_PORT; then
    log "Proxy started (pid=$PROXY_PID, node=$NODE_BIN, script=$PSCRIPT)"
    return 0
  fi
  log "ERROR: proxy failed (pid=$PROXY_PID)"
  return 1
}

health_check() {
  log_rotate
  # 1) tailscaled: SOCKS5 端口判活（只认 LISTEN）
  if ! tcp_alive $SOCKS5_PORT; then
    log "HEALTH: tailscaled dead (socks5 down)"
    kill_port_user $SOCKS5_PORT
    start_tailscaled
    FC=0; FC_OK=0; BIDX=0
    return 0
  fi
  # 2) proxy: LOCAL 端口判活
  if ! tcp_alive $LOCAL_PORT; then
    log "HEALTH: proxy dead (13102 down)"
    kill_port_user $LOCAL_PORT
    start_proxy
    FC=0; FC_OK=0; BIDX=0
    return 0
  fi
  # 3) 网络切换检测（tailscaled 重建失败则不更新基线，下轮重试）
  local CUR; CUR=$(get_net_sig)
  if [ -n "$LAST_NET" ] && [ "$CUR" != "$LAST_NET" ]; then
    log "NET CHANGE: $LAST_NET -> $CUR"
    if restart_tailscaled; then
      LAST_NET="$CUR"
      FC=0; FC_OK=0; BIDX=0
    else
      log "WARN: tailscaled rebuild failed, keep old baseline"
    fi
  else
    LAST_NET="$CUR"
  fi

  # 4) 端到端探测 + 三层归因（v6.0 核心）
  [ "$HAVE_CURL" -eq 1 ] || { log "HEALTH: curl missing, port-check only"; return 0; }

  local http_code rc
  http_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time $E2E_TIMEOUT \
    --socks5-hostname 127.0.0.1:$SOCKS5_PORT \
    -H @"$HEADER_FILE" "http://$TS_IP:$TS_PORT/health" 2>/dev/null)
  rc=$?

  # ---- 成功: 累计 FC_RESET_OK 次才复位(防抖动) ----
  if [ "$http_code" = "200" ]; then
    FC_OK=$((FC_OK+1))
    if [ "$FC_OK" -ge "$FC_RESET_OK" ]; then
      # 从故障态恢复 → 记一条, 并清零所有计数
      if [ "$FC" -gt 0 ] || [ "$BIDX" -gt 0 ]; then
        log "HEALTH: recovered after $FC fail(s), backoff level $BIDX -> 0"
      fi
      FC=0; FC_OK=0; BIDX=0
    fi
    return 0
  fi

  # ---- 失败: 三层归因, 决定动不动手 ----
  FC_OK=0
  FC=$((FC+1))
  log "HEALTH: e2e fail rc=$rc http=${http_code:-000} x$FC (backoff lvl $BIDX)"

  # L1: 手机自己没网 → 不是我们的锅, 什么都不做, 等网络恢复
  #     (此时重启 tailscaled 只会更糟)
  if ! net_online; then
    log "HEALTH: L1 local network offline, skip restart (wait for net)"
    return 0
  fi

  # 没到退避间隔 → 本轮不动作
  local delay; delay=$(backoff_delay $BIDX)
  if [ "$FC" -lt 2 ]; then
    log "HEALTH: fail x$FC, waiting for x$FC_RESET_OK before action (delay would be ${delay}s)"
    return 0
  fi

  # L2: 对端存活探针(经同一条隧道打 3000)
  peer_alive; local pr=$?
  # L3: SOCKS5 隧道本身健康吗
  socks5_alive; local sr=$?

  # 判定矩阵:
  #   pr=0(对端活) + sr=0(隧道好) → 只有 3100 挂 → 对端 MCP 服务问题, 本地不重启
  #   pr=0 + sr=1                  → 诡异: 隧道判坏但 3000 通 → 重启 tailscaled 试试
  #   pr!=0 + sr=0                 → 隧道好但对端整机不可达 → 对端下线, 本地不重启
  #   pr!=0 + sr!=0                → 隧道真坏 → 重启 tailscaled + proxy
  #   pr=2 或 sr=2                 → 无法判断(无curl) → 保守重启
  if [ "$pr" -eq 0 ] && [ "$sr" -eq 0 ]; then
    log "HEALTH: L2 peer alive(3000 ok) but 3100 fail -> peer MCP service issue, NOT restarting local"
    log "HEALTH: (this is the peer-side problem, local chain is healthy)"
    return 0
  fi
  if [ "$pr" -eq 0 ] && [ "$sr" -ne 0 ]; then
    log "HEALTH: L3 socks5 degraded but peer reachable -> restart tailscaled only"
    restart_tailscaled
  elif [ "$pr" -ne 0 ] && [ "$sr" -eq 0 ]; then
    log "HEALTH: L2 peer unreachable but socks5 healthy -> peer offline, NOT restarting local"n    return 0
  else
    log "HEALTH: L3 tunnel broken -> restart tailscaled + proxy (delay ${delay}s)"
    restart_tailscaled
    kill_port_user $LOCAL_PORT
    start_proxy
  fi

  # 退避升级: 重启后进入下一级等待, 指数拉长间隔
  BIDX=$((BIDX+1))
  FC=0
  log "HEALTH: backoff level -> $BIDX (next delay $(backoff_delay $BIDX)s)"

  # 持久化状态(便于排查和重启后续跑)
  printf 'FC=%s\nFC_OK=%s\nBIDX=%s\nLAST_NET=%s\nTS=%s\n' \
    "$FC" "$FC_OK" "$BIDX" "$LAST_NET" "$(date '+%Y-%m-%d %H:%M:%S')" > "$STATE_FILE" 2>/dev/null
}

# ---- P0: singleton lock via mkdir (POSIX atomic, toybox-safe) ----
LOCKDIR=/data/adb/tailscale/ts-mcp.lock.d
if ! mkdir "$LOCKDIR" 2>/dev/null; then
  # 锁已存在：读 pid 判断僵死（进程不存在 = 僵死，可接管）
  LOCKPID=$(cat "$LOCKDIR/pid" 2>/dev/null)
  # 空 pid 可能只是创建窗口（mkdir 成功但 echo 未执行），再等一次确认
  if [ -z "$LOCKPID" ]; then
    sleep 0.5
    LOCKPID=$(cat "$LOCKDIR/pid" 2>/dev/null)
  fi
  if [ -z "$LOCKPID" ] || ! kill -0 "$LOCKPID" 2>/dev/null || ! grep -q 'ts-mcp-service' /proc/$LOCKPID/cmdline 2>/dev/null; then
    # 僵死锁：先删 pid 再删目录（目录非空 rmdir 会失败）
    rm -f "$LOCKDIR/pid" 2>/dev/null
    rmdir "$LOCKDIR" 2>/dev/null
    mkdir "$LOCKDIR" 2>/dev/null || { log "lock race lost, exit"; exit 0; }
  else
    log "another instance running, exit"
    exit 0
  fi
fi
echo $$ > "$LOCKDIR/pid" 2>/dev/null || { rm -f "$LOCKDIR/pid" 2>/dev/null; rmdir "$LOCKDIR" 2>/dev/null; log "lock pid write failed, exit"; exit 0; }
# 二次校验：防 rmdir/mkdir 竞态导致锁被偷
sleep 0.1
if [ "$(cat "$LOCKDIR/pid" 2>/dev/null)" != "$$" ]; then
  log "lock stolen, exit"
  exit 0
fi
log "singleton lock acquired pid=$$"

log "=== ts-mcp-service v6.0 starting (graded health check) ==="
log "SOCKS5:$SOCKS5_PORT proxy:$LOCAL_PORT interval:${HEALTH_INTERVAL}s"
log "graded: L1=net L2=peer($PEER_ALIVE_PORT) L3=socks5 backoff=[$BACKOFF_STEPS]s"
FC=0; FC_OK=0; BIDX=0
# P2-2: 开机等网络就绪，避免无网络时启动 tailscaled 卡死
wait_network
# P1-2: 基线必须在 wait_network 之后设置，避免开机慢网络误触发重启
LAST_NET=$(get_net_sig); log "net baseline: $LAST_NET"
start_tailscaled
start_proxy
# v6.0 动态间隔主循环: 故障态时按退避阶梯拉长睡眠, 不再每30s重启一次
while true; do
  sleep $HEALTH_INTERVAL
  health_check
  # 故障态(BIDX>0)且刚做过重启动作 → 按退避间隔多睡, 跳过若干常规周期
  if [ "$BIDX" -gt 0 ] && [ "$FC" -eq 0 ]; then
    local_extra=$(backoff_delay $BIDX)
    [ "$local_extra" -gt "$HEALTH_INTERVAL" ] && sleep $((local_extra - HEALTH_INTERVAL))
  fi
done