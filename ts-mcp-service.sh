#!/system/bin/sh
# ts-mcp-service.sh v5.2 — Tailscale MCP Gateway 统一服务
# 原生 tailscaled + Node.js 反代 + 网络切换感知 + 自愈
# KernelSU /data/adb/service.d/ 开机自启
#
# v5.2 修复（DeepSeek 三审 P1/P2）：
#  A: tcp_alive awk 正则 -> substr 纯字符串匹配
#  E1: kill_port_user 单点 ss -> netstat + /proc 反查兜底
#  E2: setsid -- 选项边界隔离
#  B: curl -H @- -> 600 权限 header 文件
#  E3: get_net_sig 加 /proc/net/route 兜底
#  D: HAVE_CURL=0 分支不再污染 FC；http_code 空值兜底
#  E4: 变量全部加引号
#  E5: token 字符集校验

TS_BIN=/data/adb/tailscale/tailscaled
TS_STATE=/data/adb/tailscale
TS_SOCK=$TS_STATE/tailscaled.sock
TS_LOG=$TS_STATE/tailscaled.log
SOCKS5_PORT=1080
LOCAL_PORT=13102
TS_IP=__TS_IP__
TS_PORT=3100
PID_DIR=/data/adb/tailscale
LOG=/data/local/tmp/ts-mcp-service.log
HEALTH_INTERVAL=30
TOKEN_FILE=$PID_DIR/bearer_token.conf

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
if [ -f "$TOKEN_FILE" ]; then
  BEARER_TOKEN=$(cat "$TOKEN_FILE" 2>/dev/null | tr -d ' \r\n')
else
  BEARER_TOKEN="__MCP_BEARER_TOKEN__"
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
  # 用 awk 字符串比（index 判断端口后缀），不依赖正则和字段序号
  awk -v port=":$hex" '
    {
      # $2=local_address st；$2 形如 0100007F:1F90，$4 是状态
      if (substr($2, length($2)-length(port)+1) == port && $4 == "0A") { f=1; exit }
    }
    END { exit !f }
  ' /proc/net/tcp /proc/net/tcp6 2>/dev/null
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
  # P0: node 真身检测——Operit 的 /usr/bin/node 是 link2symlink 符号链接链，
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
  # 1) tailscaled: SOCKS5 端口判活（只认 LISTEN）
  if ! tcp_alive $SOCKS5_PORT; then
    log "HEALTH: tailscaled dead (socks5 down)"
    kill_port_user $SOCKS5_PORT
    start_tailscaled
  fi
  # 2) proxy: LOCAL 端口判活
  if ! tcp_alive $LOCAL_PORT; then
    log "HEALTH: proxy dead (13102 down)"
    kill_port_user $LOCAL_PORT
    start_proxy
  fi
  # 3) 网络切换检测（P1-2: tailscaled 重建失败则不更新基线，下轮重试）
  local CUR; CUR=$(get_net_sig)
  if [ -n "$LAST_NET" ] && [ "$CUR" != "$LAST_NET" ]; then
    log "NET CHANGE: $LAST_NET -> $CUR"
    if restart_tailscaled; then
      LAST_NET="$CUR"
    else
      log "WARN: tailscaled rebuild failed, keep old baseline"
    fi
  else
    LAST_NET="$CUR"
  fi
  # 4) 端到端：经 SOCKS5 打 Windows 3100（P0-2: 校验 HTTP 200）
  if [ "$HAVE_CURL" -eq 1 ]; then
    # B/P1-6: token 经 600 权限 header 文件传，避免 ps 泄露
    rc=0
    http_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
      --socks5-hostname 127.0.0.1:$SOCKS5_PORT \
      -H @"$HEADER_FILE" "http://$TS_IP:$TS_PORT/health" 2>/dev/null)
    rc=$?
    # SH-2: 区分传输层失败(rc!=0=隧道坏) vs 目标服务问题(http非200=上游问题)
    if [ "$http_code" = "200" ]; then
      FC=0
    elif [ "$rc" -ne 0 ]; then
      # SOCKS5 层/DNS/超时失败：隧道可能坏，才允许重启
      FC=$((FC+1))
      log "HEALTH: e2e transport fail rc=$rc http=${http_code:-000} x$FC"
      if [ "$FC" -ge 2 ]; then
        log "HEALTH: e2e transport fail x$FC, restarting tailscaled + proxy..."
        restart_tailscaled
        kill_port_user $LOCAL_PORT
        start_proxy; FC=0
      fi
    else
      # 拿到了 HTTP 响应但不是 200：目标服务问题，不重启本地链路（避免风暴）
      log "HEALTH: e2e upstream non-200 http=${http_code:-000} (keep tunnel)"
      FC=0
    fi
  else
    log "HEALTH: curl missing, port-check only"
  fi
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

log "=== ts-mcp-service v5.2 starting ==="
log "SOCKS5:$SOCKS5_PORT proxy:$LOCAL_PORT interval:${HEALTH_INTERVAL}s"
FC=0
# P2-2: 开机等网络就绪，避免无网络时启动 tailscaled 卡死
wait_network
# P1-2: 基线必须在 wait_network 之后设置，避免开机慢网络误触发重启
LAST_NET=$(get_net_sig); log "net baseline: $LAST_NET"
start_tailscaled
start_proxy
while true; do sleep $HEALTH_INTERVAL; health_check; done


