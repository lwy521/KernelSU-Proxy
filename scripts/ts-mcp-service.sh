#!/system/bin/sh
# 模块被禁用（KernelSU 的 disable 标记）时 service.d 不应继续运行
[ -f /data/adb/modules/ts_mcp_gateway/disable ] && exit 0
# ts-mcp-service.sh v6.3 — Tailscale MCP Gateway 统一服务（原生 node + mihomo 系统直连）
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

# ---- v6.2: 网卡模式开关（config/tun.conf）----
# userspace = 进程内 SOCKS5，不建网卡（默认，最稳）
# tun       = 创建 tailscale0 网卡，系统可直接访问 100.x（需 root 打开 /dev/tun）
TUN_CONF=/data/adb/modules/ts_mcp_gateway/config/tun.conf
TUN_MODE=$(sed -n 's/^[[:space:]]*TUN_MODE[[:space:]]*=[[:space:]]*//p' "$TUN_CONF" 2>/dev/null | head -1 | tr -d ' \r"' | tr 'A-Z' 'a-z')
case "$TUN_MODE" in
  tun) ;;
  *) TUN_MODE=userspace ;;
esac

# ---- v6.3: 系统直连（mihomo tun，仅接管 100.64.0.0/10）----
MIHOMO_DIR=/data/adb/modules/ts_mcp_gateway/mihomo
MIHOMO_BIN=$MIHOMO_DIR/mihomo
MIHOMO_CFG=$MIHOMO_DIR/config.yaml
MIHOMO_DISABLED=$MIHOMO_DIR/disabled
mihomo_enabled() {
  [ -x "$MIHOMO_BIN" ] && [ -f "$MIHOMO_CFG" ] || return 1
  [ -e "$MIHOMO_DISABLED" ] && return 1
  return 0
}
mihomo_alive() { [ -d /sys/class/net/mihomo0 ]; }

TS_BIN=/data/adb/tailscale/tailscaled
TS_STATE=/data/adb/tailscale
TS_SOCK=$TS_STATE/tailscaled.sock
TS_LOG=$TS_STATE/tailscaled.log
SOCKS5_PORT=1080
LOCAL_PORT=13102
TARGETS_FILE=/data/adb/modules/ts_mcp_gateway/config/targets.json
TS_IP=100.126.173.70
TS_PORT=3100
PID_DIR=/data/adb/tailscale
LOG=/data/local/tmp/ts-mcp-service.log
HEALTH_INTERVAL=30
TOKEN_FILE=$PID_DIR/bearer_token.conf

# ---- v6.0 分级健康检查配置 ----
# 判据设计(三层归因): 失败时不盲目重启, 先分清是谁的锅
#   L1 网络层: 手机自己还有没有网(默认路由 + 对外连通)
#   L2 对端层: Windows 服务还活着吗(经 SOCKS5 打第二个端口 3000 做交叉验证)
#   L3 隧道层: SOCKS5 本身通不通
# 退避: 连续失败时重启间隔指数拉长(30s->2m->8m->30m), 避免重启风暴耗电
# 对端故障: 判定为 Windows 挂了时, 本地只告警不重启, 等对端恢复自动复位
E2E_TIMEOUT=5
PROBE_TIMEOUT=4
FC_RESET_OK=2          # 连续2次成功才复位(避免抖动误判恢复)
BACKOFF_STEPS="30 120 480 1800"   # 重试间隔阶梯(秒), 用完最后一级
PEER_ALIVE_PORT=3000   # 对端存活探针端口(与主目标3100不同, 用于交叉验证)
PEER_ALIVE_PATH=/
MAX_LOG_LINES=400
STATE_FILE=$PID_DIR/health.state
# 启动状态契约 v5.7：双文件语义分离
#   MAIN_STATUS    —— 主服务真实状态，仅由「持有单例锁的主实例」或模块 watchdog 写
#   ATTEMPT_STATUS —— 最近一次启动尝试的结果（含候选实例被单例锁拒绝）
# 分离原因：单文件多写者会把两种语义混在一起（新实例的 SINGLETON_HELD 冲掉主实例的
# RUNNING，或候选实例的 FATAL 污染主状态），是 v5.6 疑似误报的根因。
MAIN_STATUS=/data/local/tmp/ts_mcp_service.status
# 子系统身份记录（watchdog 用它校验端口归属，防「主进程死、子进程孤儿占端口」假阳性）
TS_PIDFILE=/data/local/tmp/ts_tailscaled.pid
PROXY_PIDFILE=/data/local/tmp/ts_proxy.pid
ATTEMPT_STATUS=/data/local/tmp/ts_mcp_attempt.status
STATUS_FILE=$MAIN_STATUS        # 兼容旧引用
SERVICE_D_VER=7.0               # 版本标记：模块据此判断是否覆盖，防旧版冲掉现场补丁

# 进程身份校验：pid + starttime，排除 pid 复用与僵尸
# kill -0 对僵尸进程返回成功（实测 pid=1863 state=Z 仍 alive），故必须看 /proc/pid/stat
proc_token() {
  # 输出 "pid:starttime"，失败/僵尸输出空
  # 解析要点：comm(第2字段) 被括号包裹且内部可能有空格或右括号，
  # 不能按空格简单切分，须先定位最后一个以 ) 结尾的字段作为基准。
  _p=$1
  case "$_p" in ''|*[!0-9]*) return 1 ;; esac
  [ -r "/proc/$_p/stat" ] || return 1
  _r=$(awk '{
    e=0
    for(i=1;i<=NF;i++) if(substr($i,length($i),1)==")") e=i
    if(e==0) exit 1
    st=$(e+1)
    if(st ~ /^Z/) exit 1
    print $(e+20)
  }' "/proc/$_p/stat" 2>/dev/null)
  [ -n "$_r" ] || return 1
  echo "$_p:$_r"
}

# 读主状态并校验身份：仅当 RUNNING:<pid>:<starttime> 且进程真活时返回成功
main_running() {
  _cur=$(head -n1 "$MAIN_STATUS" 2>/dev/null)
  case "$_cur" in RUNNING:*) ;; *) return 1 ;; esac
  _rest=${_cur#RUNNING:}
  _pid=${_rest%%:*}
  _st=${_rest#*:}
  [ "$_st" = "$_rest" ] && return 1          # 旧格式 RUNNING:pid（无 starttime）不支持
  [ "$(proc_token "$_pid")" = "$_pid:$_st" ] || return 1
  return 0
}

# 原子写（tmp + mv），避免读者读到半行/空文件
_write_status() {
  _f=$1; _v=$2
  printf '%s\n' "$_v" > "$_f.$$.tmp" 2>/dev/null || return 1
  mv -f "$_f.$$.tmp" "$_f" 2>/dev/null
}

# 候选实例写「尝试结果」，绝不碰主状态
# 带 epoch 前缀，读方按时间判新旧；不用 rm 清理（避免与主实例启动清文件产生 race）
# 格式：<epoch>|<结果>
# 用 | 而非 : 作顶层分隔符：结果本身常含冒号（FATAL:XXX / ERR:timeout:3000），
# 用 | 后 ${x#*|} 只切第一个 |，结果段内的冒号原样保留，不会歧义。
mark_attempt() { _write_status "$ATTEMPT_STATUS" "$(date +%s)|$1"; }

# 唯一的 attempt 解析入口：所有读方都调它，格式变更只需改这里
# 注意：toybox ash 的 ${v%%|*} 不工作（| 被当控制符），必须写成 ${v%%\|*}
# 无分隔符时 %% 返回原串，据此判断
parse_attempt() {
  _v=$1
  ATT_EPOCH=${_v%%\|*}
  if [ "$ATT_EPOCH" = "$_v" ]; then
    ATT_EPOCH=""
    ATT_RESULT=$_v
  else
    ATT_RESULT=${_v#*\|}
  fi
}

read_attempt() {
  parse_attempt "$(head -n1 "$ATTEMPT_STATUS" 2>/dev/null)"
  echo "$ATT_RESULT"
}

# 主实例/模块写「主状态」：强制覆盖（调用方须确认自己有权写主状态）
mark_main() { _write_status "$MAIN_STATUS" "$1"; }

# 主实例启动失败专用：若当前主状态是「别人真的在跑」，则降级写 attempt，不污染主状态
mark_fatal() {
  if main_running; then
    mark_attempt "$1"
  else
    mark_main "$1"
  fi
}

# ---- P3: 路径校验（v6.0 原生 node，无需 proot / Operit） ----
TS_MODDIR=/data/adb/modules/ts_mcp_gateway
NODE_BIN=$TS_MODDIR/native/bin/node
NODE_LIB=$TS_MODDIR/native/lib
PROXY_SCRIPT=$TS_MODDIR/scripts/ts_mcp_proxy.js

# ---- P3-5: curl 依赖检查（缺失则降级 TCP 探测） ----
HAVE_CURL=1
command -v curl >/dev/null 2>&1 || HAVE_CURL=0

[ -x "$TS_BIN" ] || { echo "FATAL: tailscaled missing: $TS_BIN"; mark_fatal "FATAL:TAILSCALED_MISSING"; exit 1; }
[ -x "$NODE_BIN" ] || { echo "FATAL: native node missing: $NODE_BIN"; mark_fatal "FATAL:NODE_MISSING"; exit 1; }
[ -d "$NODE_LIB" ] || { echo "FATAL: native node libs missing: $NODE_LIB"; mark_fatal "FATAL:NODE_LIB_MISSING"; exit 1; }
[ -f "$PROXY_SCRIPT" ] || { echo "FATAL: proxy script missing: $PROXY_SCRIPT"; mark_fatal "FATAL:PROXY_JS_MISSING"; exit 1; }

# ---- P2-4: 代理变量清理移到脚本顶部（所有网络操作之前） ----
unset HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY http_proxy https_proxy all_proxy 2>/dev/null

# ---- P3: 确保目录存在（必须在 token/header 写入之前） ----
mkdir -p "$PID_DIR" || { echo "FATAL: cannot create $PID_DIR"; mark_fatal "FATAL:PIDDIR_CREATE"; exit 1; }

# ---- P3: token 外部化（不存在则用内置默认，首次自动生成） ----
if [ -f "$TOKEN_FILE" ]; then
  BEARER_TOKEN=$(cat "$TOKEN_FILE" 2>/dev/null | tr -d ' \r\n')
else
  BEARER_TOKEN="gw_cb170c8b2311e2c7f12a0daa74a58587e7d6b2da"
  echo -n "$BEARER_TOKEN" > "$TOKEN_FILE" 2>/dev/null
  chmod 600 "$TOKEN_FILE" 2>/dev/null
fi
[ -n "$BEARER_TOKEN" ] || { echo "FATAL: bearer token empty"; mark_fatal "FATAL:BEARER_EMPTY"; exit 1; }
# E-5: token 字符集校验，防止畸形 header 导致假故障循环
case "$BEARER_TOKEN" in
  *[!A-Za-z0-9_.~-]*) echo "FATAL: token contains invalid chars"; mark_fatal "FATAL:TOKEN_INVALID"; exit 1 ;;
esac
# B: header 文件方式（避免 @- stdin 版本门槛 + ps 泄露）
HEADER_FILE=$PID_DIR/curl_headers.conf
printf 'Authorization: Bearer %s' "$BEARER_TOKEN" > "$HEADER_FILE" 2>/dev/null
chmod 600 "$HEADER_FILE" 2>/dev/null
[ -s "$HEADER_FILE" ] || { echo "FATAL: header file empty"; mark_fatal "FATAL:HEADER_EMPTY"; exit 1; }

export LD_LIBRARY_PATH="$NODE_LIB:/system/lib64"
export TMPDIR=/data/local/tmp

# ---- P1-3: 日志轮转（超 1MB 转 .1） ----
log() {
  # [FIX 2026-10-25] 移除按字节(1MB)的旧轮转逻辑:
  #   1) log_rotate() 已按行数(400行≈26KB)轮转, 1MB 阈值永远到不了, 是死代码
  #   2) 每次打日志都 wc -c 读整个文件, 纯浪费 IO
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "$LOG"
}

# ---- P0-1: 网络签名（不依赖 ip 命令格式；多级兜底） ----
get_net_sig() {
  local dev ip sig
  # [FIX 2026-10-25] 原实现用 `ip route show default | head -1` 取 dev,
  #   但该命令在 Android 上输出不稳定: 有时是 vgate0(VPN), 有时是 rmnet_data4,
  #   网关变化就误判 "NET CHANGE" → 白白重启 tailscaled, 断掉整条通道。
  #   (实测日志: NET CHANGE: rmnet_data4 -> vgate0 → restarting tailscaled)
  #
  #   改为 `ip route get` 探测真实出口, 它直接返回内核选路结果, 最可靠。
  #   并显式排除 VPN/虚拟接口, 避免 VPN 存在时签名失真。
  dev=$(ip route get 8.8.8.8 2>/dev/null | sed -n 's/.*dev \([^ ]*\).*/\1/p' | head -1)
  # [FIX 2026-12-08] mihomo 全接管后默认路由是 mihomo0，会被误判成网络切换，
  #   导致每次重启 mihomo 都白重启 tailscaled+proxy。虚拟接口一律忽略，回退找物理接口。
  case "$dev" in
    mihomo*|tailscale*|tun*|dummy*|vgate*|ppp*|tap*) dev="" ;;
  esac
  # 兜底 1: table all 里的真实默认路由(排除虚拟接口)
  if [ -z "$dev" ]; then
    dev=$(ip route show table all 2>/dev/null | awk '
      $1=="default" {
        for (i=1; i<=NF; i++) if ($i=="dev") { d=$(i+1); break }
        if (d != "" && d !~ /^(dummy|vgate|tun|ppp|tap|tailscale|mihomo)/) { print d; exit }
      }')
  fi
  # 兜底 2: /proc/net/route
  if [ -z "$dev" ]; then
    dev=$(awk '$2=="00000000"{print $1; exit}' /proc/net/route 2>/dev/null)
    case "$dev" in mihomo*|tailscale*|tun*|dummy*|vgate*|ppp*|tap*) dev="" ;; esac
  fi
  # 兜底 3: 取带 IP 的物理接口（wlan/rmnet）
  if [ -z "$dev" ]; then
    for d in $(ls /sys/class/net 2>/dev/null); do
      case "$d" in
        wlan*|rmnet*)
          _ip=$(ip -4 addr show "$d" 2>/dev/null | sed -n 's/.*inet \([^ ]*\).*/\1/p' | head -1)
          [ -n "$_ip" ] && { echo "$d:$_ip"; return; }
          ;;
      esac
    done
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

# ---- v6.0: L1 网络层判据(手机自己还有没有网) ----
# 只看默认路由 + TCP 连通, 不用 DNS(避免 DNS 故障污染判据)
net_online() {
  # [FIX 2026-10-25] 原判断 `ip route show default` 输出非空即可,
  #   但本机该命令会输出 scope link 路由(如 10.100.128.44/30) 和 VPN 主机路由,
  #   导致门闩形同虚设, 永远判定"有网"。
  #   注意: Android 的默认路由在独立路由表(wlan0/rmnet_*/dummy0), 主表看不到,
  #   必须用 `table all` 才能查到。dummy0 是 Android 占位表, 需排除。
  ip route show table all 2>/dev/null \
    | grep -E '^default ' \
    | grep -vqE 'dummy0' || return 1
  # 有路由但 TCP 不通 → 假连接(常见于 captive portal)
  # [FIX 2026-10-25] 原用 raw.githubusercontent.com, 国内常被墙/超时,
  #   一旦不通会误判"手机没网"→ 放弃自愈, 该救不救。
  #   改用国内稳定双锤点: 百度(主) -> 阿里DNS 443(备)
  [ "$HAVE_CURL" -eq 1 ] || return 0
  if curl -s -o /dev/null --connect-timeout 3 --max-time 4 \
       https://www.baidu.com/ >/dev/null 2>&1; then
    return 0
  fi
  # 备锤点: 阿里 DNS 的 443 (DoH 端口, 国内可达性高)
  if curl -s -o /dev/null --connect-timeout 3 --max-time 4 \
       --resolve dns.alidns.com:443:223.5.5.5 \
       https://dns.alidns.com/ >/dev/null 2>&1; then
    return 0
  fi
  # 最后兜底: 一个国内大站
  curl -s -o /dev/null --connect-timeout 3 --max-time 4 \
    https://www.qq.com/ >/dev/null 2>&1
  [ $? -eq 0 ] || return 1
  return 0
}

# ---- v6.0: L2 对端层判据(Windows 还活着吗) ----
# 经 SOCKS5 打另一个端口(3000 new-api)。若 3000 通而 3100 不通 → 对端 MCP 服务挂了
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
# 用一个必然超时的公网地址测 SOCKS5 握手: 能完成握手=隧道层健康
# 选 10.255.255.1(RFC1918 保留段, 公网不可达), 期望连接超时而非 SOCKS 拒绝
socks5_alive() {
  [ "$HAVE_CURL" -eq 1 ] || return 2
  local code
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
  local n
  if [ -f "$LOG" ]; then
    n=$(wc -l < "$LOG" 2>/dev/null)
    if [ -n "$n" ] && [ "$n" -gt "$MAX_LOG_LINES" ]; then
      # [FIX] copytruncate：不用 mv（会换 inode，导致 tailscaled/proxy 持有的旧 fd
      #   写入孤儿 inode，日志丢失）。保留原 inode，把尾部内容原地回写。
      tail -n $((MAX_LOG_LINES / 2)) "$LOG" > "$LOG.rot.$$" 2>/dev/null || return 0
      : > "$LOG" 2>/dev/null || { rm -f "$LOG.rot.$$"; return 0; }
      cat "$LOG.rot.$$" >> "$LOG" 2>/dev/null
      rm -f "$LOG.rot.$$"
    fi
  fi
  # tailscaled.log 限容：tailscaled 以 O_APPEND 写，同样适用 copytruncate。
  #   阈值 10MB，保留最近 1MB；否则这个文件会无限增长（实测 19 天 59MB）。
  if [ -f "$TS_LOG" ]; then
    _tsz=$(wc -c < "$TS_LOG" 2>/dev/null | tr -cd '0-9')
    [ -z "$_tsz" ] && _tsz=0
    if [ "$_tsz" -gt $((10 * 1024 * 1024)) ]; then
      tail -c 1048576 "$TS_LOG" > "$TS_LOG.rot.$$" 2>/dev/null || return 0
      : > "$TS_LOG" 2>/dev/null || { rm -f "$TS_LOG.rot.$$"; return 0; }
      cat "$TS_LOG.rot.$$" >> "$TS_LOG" 2>/dev/null
      rm -f "$TS_LOG.rot.$$"
      log "tailscaled.log rotated (was ${_tsz}B, kept last 1MB)"
    fi
  fi
  # mihomo.log 限容（广告统计靠增量，轮转后 offset 会自动重置）
  _ml=$MIHOMO_DIR/mihomo.log
  if [ -f "$_ml" ]; then
    _msz=$(wc -c < "$_ml" 2>/dev/null | tr -cd '0-9'); [ -z "$_msz" ] && _msz=0
    if [ "$_msz" -gt $((5 * 1024 * 1024)) ]; then
      tail -c 524288 "$_ml" > "$_ml.rot.$$" 2>/dev/null || return 0
      : > "$_ml" 2>/dev/null || { rm -f "$_ml.rot.$$"; return 0; }
      cat "$_ml.rot.$$" >> "$_ml" 2>/dev/null
      rm -f "$_ml.rot.$$"
      log "mihomo.log rotated (was ${_msz}B, kept last 512KB)"
    fi
  fi
}

# ---- v6.9: 模块内存占用（tailscaled + mihomo + 反代 node 的 RSS 合计）----
mem_stats() {
  _tot=0
  _pids=$(ps -A -o PID,ARGS 2>/dev/null | awk '/[t]ailscaled --/ || /[m]ihomo -d/ || /ts_mcp_proxy\.js/ {print $1}')
  for _p in $_pids; do
    _r=$(awk '/^VmRSS:/{print $2}' "/proc/$_p/status" 2>/dev/null)
    [ -n "$_r" ] && _tot=$((_tot + _r))
  done
  printf '%s\n' "$_tot" > /data/local/tmp/ts_mem_status 2>/dev/null
}

# ---- v6.7: 无线调试（授权 WiFi 自动开 adb tcp 5555）----
ADB_WIFI_CONF=/data/adb/modules/ts_mcp_gateway/config/adb_wifi.conf
ADB_STATUS_FILE=/data/local/tmp/ts_adb_status
adb_get_ssid() {
  cmd wifi status 2>/dev/null | sed -n 's/^Wifi is connected to "\(.*\)"$/\1/p' | head -1
}
adb_wifi_status() {
  _ssid=$(adb_get_ssid)
  _listen=0
  ss -ltn 2>/dev/null | grep -q ":5555 " && _listen=1
  mkdir -p /data/adb/modules/ts_mcp_gateway/config 2>/dev/null
  _authed=0
  if [ -n "$_ssid" ] && [ -f "$ADB_WIFI_CONF" ] && grep -qxF "$_ssid" "$ADB_WIFI_CONF" 2>/dev/null; then
    _authed=1
  fi
  # 已连上（5555 在听）→ 把当前 SSID 记为已授权
  if [ "$_listen" -eq 1 ] && [ -n "$_ssid" ]; then
    grep -qxF "$_ssid" "$ADB_WIFI_CONF" 2>/dev/null || printf '%s\n' "$_ssid" >> "$ADB_WIFI_CONF" 2>/dev/null
    _authed=1
  fi
  # 授权过的 WiFi：自动开启 adb tcp
  if [ "$_listen" -eq 0 ] && [ "$_authed" -eq 1 ]; then
    setprop service.adb.tcp.port 5555 2>/dev/null
    setprop persist.adb.tcp.port 5555 2>/dev/null
    # 优先直接拉起 adbd（开发者模式关闭、adb_enabled=0 时实测也能用）
    setprop ctl.start adbd 2>/dev/null
    sleep 3
    if ! ss -ltn 2>/dev/null | grep -q ":5555 "; then
      # 兜底：强制打开调试开关再重启 adbd
      settings put global adb_enabled 1 2>/dev/null
      setprop ctl.restart adbd 2>/dev/null
      sleep 2
    fi
    ss -ltn 2>/dev/null | grep -q ":5555 " && _listen=1
    log "adb tcp auto-start for wifi [$_ssid] (listen=$_listen)"
  fi
  if [ "$_listen" -eq 1 ]; then _st=connected
  elif [ -z "$_ssid" ]; then _st=nolan
  else _st=disconnected
  fi
  _n=0
  [ -f "$ADB_WIFI_CONF" ] && _n=$(grep -c . "$ADB_WIFI_CONF" 2>/dev/null | tr -cd '0-9')
  [ -z "$_n" ] && _n=0
  printf 'ADB=%s\nSSID=%s\nAUTHED=%s\nCOUNT=%s\n' "$_st" "${_ssid:-}" "$_authed" "$_n" > "$ADB_STATUS_FILE.tmp.$$" 2>/dev/null \
    && mv -f "$ADB_STATUS_FILE.tmp.$$" "$ADB_STATUS_FILE" 2>/dev/null \
    || rm -f "$ADB_STATUS_FILE.tmp.$$" 2>/dev/null
}

# ---- v6.8: 逃逸广告统计（anti-AD 对照：命中广告库但没被 REJECT）----
ESC_OFF_FILE=/data/local/tmp/ts_escaped_offset
ESC_LIST=/data/adb/modules/ts_mcp_gateway/mihomo/adblock/escaped.list
ESC_CONF=/data/adb/modules/ts_mcp_gateway/mihomo/adblock/escaped-confirmed.list
ANTI_AD=/data/adb/modules/ts_mcp_gateway/mihomo/adblock/anti-ad-domains.txt
escaped_stats() {
  [ -f "$ANTI_AD" ] || return 0
  [ -f "$MIHOMO_DIR/mihomo.log" ] || return 0
  # 降频：5 分钟一次（awk 对照 10 万行库，避免每 30s 跑）
  _now_es=$(date +%s)
  _last_es=0
  [ -f /data/local/tmp/ts_escaped_ts ] && _last_es=$(cat /data/local/tmp/ts_escaped_ts 2>/dev/null | tr -cd '0-9')
  [ -z "$_last_es" ] && _last_es=0
  if [ $((_now_es - _last_es)) -lt 300 ]; then
    return 0
  fi
  printf '%s\n' "$_now_es" > /data/local/tmp/ts_escaped_ts 2>/dev/null
  _off=0
  [ -f "$ESC_OFF_FILE" ] && _off=$(cat "$ESC_OFF_FILE" 2>/dev/null | tr -cd '0-9')
  [ -z "$_off" ] && _off=0
  _sz=$(wc -c < "$MIHOMO_DIR/mihomo.log" 2>/dev/null | tr -cd '0-9'); [ -z "$_sz" ] && _sz=0
  [ "$_sz" -lt "$_off" ] && _off=0
  [ "$_sz" -eq "$_off" ] && return 0
  _tmp=/data/local/tmp/.esc_new.$$
  tail -c +$((_off+1)) "$MIHOMO_DIR/mihomo.log" 2>/dev/null \
    | grep -v "using REJECT" \
    | sed -n 's/.* --> \([^:]*\):[0-9]* match .*/\1/p' \
    | grep -E "^[A-Za-z0-9][A-Za-z0-9.-]*\.[A-Za-z][A-Za-z0-9-]*$" \
    | sort -u > "$_tmp" 2>/dev/null
  if [ -s "$_tmp" ]; then
    awk 'NR==FNR{db[$0]=1;next}{d=$0;while(d!=""&&length(d)>3){if(db[d]){print $0;break};i=index(d,".");if(i==0)break;d=substr(d,i+1)}}' \
      "$ANTI_AD" "$_tmp" 2>/dev/null | sort -u > "$_tmp.hit" 2>/dev/null
    if [ -s "$_tmp.hit" ]; then
      mkdir -p "$(dirname "$ESC_LIST")" 2>/dev/null
      touch "$ESC_LIST" 2>/dev/null
      while IFS= read -r _d; do
        [ -z "$_d" ] && continue
        grep -qxF "$_d" "$ESC_LIST" 2>/dev/null || echo "$_d" >> "$ESC_LIST"
      done < "$_tmp.hit"
    fi
    rm -f "$_tmp.hit" 2>/dev/null
  fi
  rm -f "$_tmp" 2>/dev/null
  printf '%s\n' "$_sz" > "$ESC_OFF_FILE" 2>/dev/null
}

# ---- v7.3: 节点实时延迟（mihomo 组测速，5 分钟一次）----
group_delay_stats() {
  _now_gd=$(date +%s)
  _last_gd=0
  [ -f /data/local/tmp/ts_group_delay_ts ] && _last_gd=$(cat /data/local/tmp/ts_group_delay_ts 2>/dev/null | tr -cd '0-9')
  [ -z "$_last_gd" ] && _last_gd=0
  if [ $((_now_gd - _last_gd)) -lt 300 ]; then
    return 0
  fi
  printf '%s\n' "$_now_gd" > /data/local/tmp/ts_group_delay_ts 2>/dev/null
  _gd=$(curl -s -m 25 "http://127.0.0.1:9090/group/PROXY/delay?timeout=5000&url=http%3A%2F%2Fcp.cloudflare.com%2Fgenerate_204" 2>/dev/null)
  if [ -n "$_gd" ]; then
    printf '%s\n' "$_gd" > /data/local/tmp/ts_group_delay.json.tmp.$$ 2>/dev/null \
      && mv -f /data/local/tmp/ts_group_delay.json.tmp.$$ /data/local/tmp/ts_group_delay.json 2>/dev/null
  fi
}

# ---- v7.1: 订阅自动更新（间隔由 proxy/autoupdate.conf 控制）----
auto_update_check() {
  _f=/data/adb/modules/ts_mcp_gateway/proxy/autoupdate.conf
  [ -f "$_f" ] || return 0
  _en=$(sed -n 's/^ENABLED=//p' "$_f" 2>/dev/null | head -1 | tr -cd '0-9')
  [ "$_en" = "1" ] || return 0
  _iv=$(sed -n 's/^INTERVAL=//p' "$_f" 2>/dev/null | head -1 | tr -cd '0-9')
  [ -z "$_iv" ] && _iv=21600
  # 旧版本存毫秒，>86400 视为毫秒并迁移
  [ "$_iv" -gt 86400 ] && _iv=$((_iv / 1000))
  [ "$_iv" -lt 60 ] && _iv=60
  [ "$_iv" -gt 86400 ] && _iv=86400
  _last=$(sed -n 's/^LAST=//p' "$_f" 2>/dev/null | head -1 | tr -cd '0-9')
  [ -z "$_last" ] && _last=0
  _now=$(date +%s)
  _ivs=$_iv
  if [ $((_now - _last)) -ge "$_ivs" ]; then
    log "auto-update: fetching subscription (interval ${_iv}s)"
    sh /data/adb/modules/ts_mcp_gateway/config/proxy.sh update >> /data/local/tmp/ts-mcp-service.log 2>&1
    _now2=$(date +%s)
    printf 'ENABLED=1\nINTERVAL=%s\nLAST=%s\n' "$_iv" "$_now2" > "$_f" 2>/dev/null
    log "auto-update: done"
  fi
}

# ---- v6.6: 广告拦截统计（规则数 + 累计命中 REJECT）----
AD_STATE=/data/local/tmp/ts_adblock_stats
adblock_stats() {
  _ad=$MIHOMO_DIR/adblock
  [ -d "$_ad" ] || return 0
  _rr=0; _rb=0
  [ -f "$_ad/reject.txt" ] && _rr=$(wc -l < "$_ad/reject.txt" 2>/dev/null | tr -cd '0-9')
  [ -f "$_ad/BanAD.list" ] && _rb=$(grep -cvE "^[[:space:]]*(#|$)" "$_ad/BanAD.list" 2>/dev/null | tr -cd '0-9')
  _ra=0
  [ -f "$_ad/app-ad.list" ] && _ra=$(grep -cvE "^[[:space:]]*(#|$)" "$_ad/app-ad.list" 2>/dev/null | tr -cd '0-9')
  _rules=$(( ${_rr:-0} - 1 + ${_rb:-0} + ${_ra:-0} ))
  [ "$_rules" -lt 0 ] && _rules=0
  _off=0; _prev=0
  if [ -f "$AD_STATE" ]; then
    _off=$(sed -n 's/^OFF=//p' "$AD_STATE" 2>/dev/null | tr -cd '0-9'); [ -z "$_off" ] && _off=0
    _prev=$(sed -n 's/^BLOCKED=//p' "$AD_STATE" 2>/dev/null | tr -cd '0-9'); [ -z "$_prev" ] && _prev=0
  fi
  _sz=0; [ -f "$MIHOMO_DIR/mihomo.log" ] && _sz=$(wc -c < "$MIHOMO_DIR/mihomo.log" 2>/dev/null | tr -cd '0-9')
  [ -z "$_sz" ] && _sz=0
  [ "$_sz" -lt "$_off" ] && _off=0
  _new=0
  if [ -f "$MIHOMO_DIR/mihomo.log" ]; then
    _new=$(tail -c +$((_off+1)) "$MIHOMO_DIR/mihomo.log" 2>/dev/null | grep -c "using REJECT")
  fi
  _blocked=$(( ${_prev:-0} + ${_new:-0} ))
  _synced=0
  [ -f /data/adb/modules/ts_mcp_gateway/mihomo/adblock/escaped-confirmed.list ] && _synced=$(grep -c . /data/adb/modules/ts_mcp_gateway/mihomo/adblock/escaped-confirmed.list 2>/dev/null | tr -cd '0-9')
  [ -z "$_synced" ] && _synced=0
  _esc_pending=0
  [ -f /data/adb/modules/ts_mcp_gateway/mihomo/adblock/escaped.list ] && _esc_pending=$(grep -c . /data/adb/modules/ts_mcp_gateway/mihomo/adblock/escaped.list 2>/dev/null | tr -cd '0-9')
  [ -z "$_esc_pending" ] && _esc_pending=0
  _escaped=$(( ${_esc_pending:-0} + ${_synced:-0} ))
  printf 'RULES=%s\nBLOCKED=%s\nESCAPED=%s\nSYNCED=%s\nOFF=%s\n' "$_rules" "$_blocked" "$_escaped" "$_synced" "$_sz" > "$AD_STATE.tmp.$$" 2>/dev/null \
    && mv -f "$AD_STATE.tmp.$$" "$AD_STATE" 2>/dev/null \
    || rm -f "$AD_STATE.tmp.$$" 2>/dev/null
}

# ---- P0/E1: 精确杀掉占用指定端口的进程（多级兜底，避免单点依赖 ss -p） ----
# 端口是否仍处于 LISTEN（不依赖 ss/netstat，proot 下 netlink 常被拒）
port_listen() {
  local p=$1 hex
  hex=$(printf '%04X' "$p" 2>/dev/null) || return 1
  awk -v pat=":$hex\$" 'NR>1 && $4=="0A" && $2 ~ pat {f=1} END{exit !f}' /proc/net/tcp 2>/dev/null && return 0
  [ -f /proc/net/tcp6 ] && awk -v pat=":$hex\$" 'NR>1 && $4=="0A" && $2 ~ pat {f=1} END{exit !f}' /proc/net/tcp6 2>/dev/null && return 0
  return 1
}

kill_port_user() {
  local p=$1 pid i=0
  # [FIX 1.3] 空参守卫：空端口会让正则退化成匹配一切，乱杀进程
  case "$p" in ''|*[!0-9]*) return 1 ;; esac
  # 首选: ss -tlnp（proot 下 netlink 可能被拒，失败则走兜底）
  pid=$(ss -tlnp 2>/dev/null | grep ":$p " | sed -n 's/.*pid=\([0-9]*\).*/\1/p' | head -1)
  # 兜底 1: netstat -tlnp
  if [ -z "$pid" ]; then
    pid=$(netstat -tlnp 2>/dev/null | awk -v port=":$p" 'index($4, port) == length($4)-length(port)+1 {split($7,a,"/"); print a[1]; exit}')
  fi
  # 兜底 2: pid 文件（proxy 的端口写在 JS 配置里，cmdline 里没有；
  #   start_proxy 会写 $PID_DIR/proxy.pid，比扫 cmdline 可靠）
  if [ -z "$pid" ] && [ "$p" = "$LOCAL_PORT" ] && [ -f "$PID_DIR/proxy.pid" ]; then
    _pp=$(cat "$PID_DIR/proxy.pid" 2>/dev/null)
    case "$_pp" in ''|*[!0-9]*) ;; *)
      if kill -0 "$_pp" 2>/dev/null; then pid=$_pp; fi ;;
    esac
  fi
  # 兜底 3: 扫 /proc/*/cmdline 找含端口号的进程（tailscaled --socks5-server=...:1080 等）
  if [ -z "$pid" ]; then
    for d in /proc/[0-9]*; do
      [ -r "$d/cmdline" ] || continue
      # [FIX] 原写法 grep ":$p\\b" 中 \b 是 GNU 扩展，toybox/busybox 报
      #   "bad regex: trailing backslash" 直接失败 → 这条兜底从未生效。
      #   改用 POSIX ERE：端口后接非数字或行尾，同时避免误匹配 :10800。
      # [FIX v6.1] 不用 tr 直接读 /proc/<pid>/cmdline：进程在读取瞬间退出时，
      #   toybox tr 会卡在已消失的 proc 文件上空转（实测 96% CPU 持续数小时）。
      #   先 cat 再管道，cat 遇 EOF/ESRCH 正常退出。
      _cl=$(timeout 2 cat "$d/cmdline" 2>/dev/null | tr '\0' ' ')
      if printf '%s' "$_cl" | grep -qE ":$p([^0-9]|$)"; then
        pid=${d#/proc/}
        break
      fi
    done
  fi
  if [ -n "$pid" ]; then
    log "kill port $p pid=$pid"
    kill -9 "$pid" 2>/dev/null
  fi
  # 等端口真正释放（kill 与内核释放 socket 之间有时间窗，否则新进程 bind 会失败）
  while [ $i -lt 6 ]; do
    port_listen "$p" || { [ -n "$pid" ] && log "port $p released after ${i}x0.5s"; return 0; }
    i=$((i+1)); sleep 0.5
  done
  [ -n "$pid" ] && log "ERROR: port $p still LISTEN after 3s (PORT_NOT_RELEASED, owner may be unkillable)"
  return 1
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
  if [ "$TUN_MODE" = "tun" ]; then
    log "Starting tailscaled (mode=tun, tailscale0)..."
    _tun_args="--tun=tailscale0"
  else
    log "Starting tailscaled (mode=userspace)..."
    _tun_args="--tun=userspace-networking"
  fi
  _ts_prev=$(cat "$TS_PIDFILE" 2>/dev/null)
  kill_port_user $SOCKS5_PORT
  # P0-3: setsid 孤儿化；E-2: `--` 隔离 setsid 与程序参数
  setsid -- "$TS_BIN" $_tun_args \
    --socks5-server=127.0.0.1:$SOCKS5_PORT \
    --statedir="$TS_STATE" --socket="$TS_SOCK" \
    >> "$TS_LOG" 2>&1 < /dev/null &
  TS_PID=$!
  # tun 模式：记录网卡是否真建起来（失败时 tailscaled 会自己退出，这里只做观测）
  if [ "$TUN_MODE" = "tun" ]; then
    sleep 2
    if [ -d /sys/class/net/tailscale0 ]; then
      log "tailscale0 up: $(ip -4 addr show tailscale0 2>/dev/null | sed -n 's/.*inet \([^ ]*\).*/\1/p' | head -1)"
    else
      log "WARN: TUN_MODE=tun but tailscale0 not present yet (check /dev/tun permission)"
    fi
  fi
  # P0: 等 SOCKS5 端口就绪（TCP 探测，最多 30s）
  local i=0
  while [ $i -lt 30 ]; do
    if tcp_alive $SOCKS5_PORT; then
      log "tailscaled ready (pid=$TS_PID) after ${i}s"
      # 记录子系统身份（pid:starttime），供 watchdog 校验 1080 归属
      _tk=$(proc_token "$TS_PID" 2>/dev/null)
      [ -n "$_tk" ] && _write_status "$TS_PIDFILE" "$_tk"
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
  log "Starting Node.js proxy (native node)..."
  kill_port_user $LOCAL_PORT
  # v6.0: Android 原生 node（Termux arm64 构建 + 自带 so），不再依赖 proot/Operit。
  # TS_TARGETS_JSON 让 proxy 直接读模块内配置，无需部署到 rootfs。
  setsid -- env -i \
    PATH=/system/bin:/system/xbin \
    LD_LIBRARY_PATH="$NODE_LIB" \
    TMPDIR=/data/local/tmp \
    ANDROID_DATA=/data \
    TS_TARGETS_JSON="$TS_MODDIR/config/targets.json" \
    "$NODE_BIN" "$PROXY_SCRIPT" >> "$LOG" 2>&1 < /dev/null &
  PROXY_PID=$!
  echo $PROXY_PID > $PID_DIR/proxy.pid
  sleep 1
  # P0: 端口探测代替 kill -0
  if tcp_alive $LOCAL_PORT; then
    log "Proxy started (pid=$PROXY_PID, node=native)"
    # 记录 node 身份，供 watchdog 校验 13102 归属
    _pk=$(proc_token "$PROXY_PID" 2>/dev/null)
    [ -n "$_pk" ] && _write_status "$PROXY_PIDFILE" "$_pk"
    return 0
  fi
  log "ERROR: proxy failed (pid=$PROXY_PID)"
  return 1
}

# ---- v6.3: 系统直连启动 ----
start_mihomo() {
  mihomo_enabled || return 0
  if mihomo_alive; then
    return 0
  fi
  log "Starting mihomo (system direct, tun 100.64/10)..."
  setsid -- "$MIHOMO_BIN" -d "$MIHOMO_DIR" -f "$MIHOMO_CFG" >> "$MIHOMO_DIR/mihomo.log" 2>&1 < /dev/null &
  local _i=0
  while [ "$_i" -lt 15 ]; do
    if mihomo_alive; then
      log "mihomo ready after ${_i}s (mihomo0 up)"
      return 0
    fi
    _i=$((_i+1)); sleep 1
  done
  log "WARN: mihomo0 not present after 15s"
  return 1
}

# ============================================================
# 多目标健康监控（v6.1 新增）
# ------------------------------------------------------------
# 原 health_check 只探 13102→3100 一条链路，其余 target
# （13105/13106/13108 指向 V2243A）断了不会感知。
#
# 判据用 curl 退出码，比 http_code 准：
#   rc=0  → HTTP 通（200/401/400 都算服务在）
#   rc=1  → 连上但非 HTTP（SSH 等），端口在
#   rc=97 → 连不上
#
# 不改变原 L1/L2/L3 归因与退避逻辑，只作补充观测。
# ============================================================
MT_STATE_FILE=/data/local/tmp/ts_mcp_multi.state
PROBE_STATE_FILE=/data/local/tmp/ts_probe_state.txt

# 单目标探活：$1=host $2=port $3=probeType(auto|http|tcp) → ok / down
# 判据用 curl 退出码，但 rc=1 需二次确认：
#   rc=0 → HTTP 通（200/401/400 都算服务在）
#   rc=1 → 可能有两种含义：
#          a) "Received HTTP/0.9 when not allowed"（对方是 SSH 等非 HTTP，端口在）
#          b) CURLE_UNSUPPORTED_PROTOCOL（协议/参数错误，端口状态未知）
#          只有 a 才判通；详见 DeepSeek 复审。
#   rc=52 → "Empty reply"：TCP 握手成功且请求已送达，对方不发 HTTP 应答直接断开。
#          典型如 adbd（收到 HTTP 请求立即 RST）。端口明确是活的，
#          仅 http 严格模式不认，auto/tcp 模式判活。
#   rc=97 → SOCKS5 cannot connect（连不上）
mt_probe_one() {
  local _rc _err _type
  _type="$3"
  # 大小写归一（防手改配置绕过校验）
  _type=$(printf %s "$_type" | tr 'A-Z' 'a-z')
  # 只取首词：read 兜底第 5 字段意外混入时截断
  _type="${_type%% *}"
  [ -z "$_type" ] && _type=auto
  _err=$(LC_ALL=C curl -sS -o /dev/null --max-time "$E2E_TIMEOUT" \
    --socks5-hostname 127.0.0.1:"$SOCKS5_PORT" \
    "http://$1:$2/" 2>&1 >/dev/null)
  _rc=$?
  if [ "$_rc" -eq 0 ]; then
    echo ok
    return
  fi
  if [ "$_rc" -eq 1 ]; then
    case "$_err" in
      # HTTP/0.9：端口在、对方回了非标准 HTTP 应答。
      # http 严格模式下这不是有效 HTTP 应答 → down；auto/tcp 判活。
      *"HTTP/0.9 when not allowed"*)
        [ "$_type" = "http" ] && echo down || echo ok ;;
      *) echo down ;;
    esac
    return
  fi
  # 52 = Empty reply / 56 = Recv failure：两者都表示 TCP 已建立后对端断开
  # （不同 curl 版本/对端行为会在 52/56 间摇摆）。仅 http 严格模式判 down。
  # 18 = Partial file 同理。注意：这证明"端口接受连接并主动关闭"，
  # 不证明服务功能正常（tcp/auto 语义）。
  if [ "$_type" != "http" ]; then
    case "$_rc" in
      52|56|18) echo ok; return ;;
    esac
  fi
  echo down
}

# 解析 targets.json 为 "name host port [probeType]" 行。
# 用 local 字段作对象分隔锚点（它是每个对象的首行），
# name/remoteHost/remotePort 顺序不固定故块内累积。
mt_parse_targets() {
  awk '
    /"local"[ \t]*:/ {
      if (n != "") print n, h, p, t
      n = ""; h = ""; p = ""; t = ""
    }
    {
      if (match($0, /"name"[ \t]*:[ \t]*"[^"]*"/)) {
        s = substr($0, RSTART, RLENGTH); sub(/.*:[ \t]*"/, "", s); sub(/"$/, "", s); n = s
      }
      if (match($0, /"remoteHost"[ \t]*:[ \t]*"[^"]*"/)) {
        s = substr($0, RSTART, RLENGTH); sub(/.*:[ \t]*"/, "", s); sub(/"$/, "", s); h = s
      }
      if (match($0, /"remotePort"[ \t]*:[ \t]*[0-9]+/)) {
        s = substr($0, RSTART, RLENGTH); sub(/.*:[ \t]*/, "", s); p = s
      }
      if (match($0, /"probeType"[ \t]*:[ \t]*"[^"]*"/)) {
        s = substr($0, RSTART, RLENGTH); sub(/.*:[ \t]*"/, "", s); sub(/"$/, "", s); t = s
      }
    }
    END { if (n != "") print n, h, p, t }
  ' "$1" 2>/dev/null
}

# 全量探活，结果写入 MT_OK / MT_TOTAL / MT_DOWN
mt_probe_all() {
  MT_OK=0
  MT_TOTAL=0
  MT_DOWN=""
  MT_PROBE=""
  # [FIX 复审] 提前返回一律 return 1（未完成探测），
  #   避免上层把 MT_TOTAL=0 误当「全部健康」或写出 0/0 状态。
  [ -f "$TARGETS_FILE" ] || return 1
  [ "$HAVE_CURL" -eq 1 ] || return 1

  local _rows
  _rows=$(mt_parse_targets "$TARGETS_FILE" 2>/dev/null)
  if [ -z "$_rows" ]; then
    log "MULTI: targets.json parse returned empty"
    return 1
  fi

  local _n _h _p _t
  # heredoc 不 fork 子 shell，计数变量得以保留
  while IFS=' ' read -r _n _h _p _t; do
    [ -z "$_n" ] && continue
    [ -z "$_h" ] && continue
    [ -z "$_p" ] && continue
    MT_TOTAL=$((MT_TOTAL + 1))
    _t0=$(awk '{print $1}' /proc/uptime 2>/dev/null)
    if [ "$(mt_probe_one "$_h" "$_p" "$_t")" = "ok" ]; then
      _t1=$(awk '{print $1}' /proc/uptime 2>/dev/null)
      _d=$(awk -v a="$_t0" -v b="$_t1" 'BEGIN{if(a==""||b==""){print 0;exit};printf "%d",(b-a)*1000}')
      MT_OK=$((MT_OK + 1))
      MT_PROBE="$MT_PROBE,$_n=UP:$_d"
    else
      MT_DOWN="$MT_DOWN $_n"
      MT_PROBE="$MT_PROBE,$_n=DN:0"
    fi
  done <<MTEOF
$_rows
MTEOF
  # 给 WebUI 读的每目标探活状态（避免页面自己起 node 探测造成卡顿）
  # 只保留最近 3 次状态（读取方只取最后一行），防止文件无限增长
  _tmp=$PROBE_STATE_FILE.tmp.$$
  { tail -n 2 "$PROBE_STATE_FILE" 2>/dev/null; printf 'PROBE:%s\n' "${MT_PROBE#,}"; } > "$_tmp" 2>/dev/null \
    && mv -f "$_tmp" "$PROBE_STATE_FILE" 2>/dev/null \
    || rm -f "$_tmp" 2>/dev/null
}

# 与上一轮比较，仅变化时写日志
mt_report() {
  local _prev="" _cur
  [ -f "$MT_STATE_FILE" ] && _prev=$(cat "$MT_STATE_FILE" 2>/dev/null)
  _cur="$MT_OK/$MT_TOTAL:[${MT_DOWN# }]"
  [ "$_cur" = "$_prev" ] && return 0
  printf '%s\n' "$_cur" > "$MT_STATE_FILE" 2>/dev/null
  if [ "$MT_TOTAL" -gt 0 ] && [ "$MT_OK" -eq "$MT_TOTAL" ]; then
    log "MULTI: all $MT_TOTAL/$MT_TOTAL targets UP"
  else
    log "MULTI: ${MT_OK}/${MT_TOTAL} up, DOWN=[${MT_DOWN# }]"
  fi
}

# 供 health_check 调用。全部健康返回 0，有降级返回 1。
mt_check() {
  [ "$HAVE_CURL" -eq 1 ] || return 0
  # [FIX 复审] 探测未完成时不写状态文件，不污染上一轮的有效结果
  if ! mt_probe_all; then
    return 1
  fi
  mt_report
  [ "$MT_TOTAL" -gt 0 ] && [ "$MT_OK" -eq "$MT_TOTAL" ] && return 0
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
# 恢复状态持久化：watchdog 读到 RECOVERING 且未过期时，不把 DEAD 当非预期死亡
RECOVER_FILE=/data/local/tmp/ts_mcp_recovering
# 格式：<BIDX>|<next_retry_epoch>|<writer_pid>
# 带 writer_pid 的原因：service.d 若在 backoff 途中被 kill，文件会残留，
# watchdog 会整个窗口内都误报 RECOVERING 掩盖真实故障。读方校验 pid 存活即可识别。
write_recovering() {
  printf '%s|%s|%s\n' "$1" "$2" "$$" > "$RECOVER_FILE.$$.tmp" 2>/dev/null \
    && mv -f "$RECOVER_FILE.$$.tmp" "$RECOVER_FILE" 2>/dev/null
}
# 仅在文件确实存在时才清（避免无意义写入抖动）
clear_recovering() {
  [ -f "$RECOVER_FILE" ] || return 0
  rm -f "$RECOVER_FILE" 2>/dev/null
}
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
      # [FIX] tailscaled 重建后，proxy 里所有 SOCKS5 连接已失效。
      #   以前这里不重建 proxy，靠 node 每次现开连接"自愈"，
      #   属于依赖巧合；重启瞬间的活跃连接会 RST，异常态也不会被纠正。
      #   现与 L3 tunnel broken 分支保持一致：重建 proxy。
      log "NET CHANGE: rebuilding proxy after tailscaled restart"
      kill_port_user $LOCAL_PORT
      start_proxy
      LAST_NET="$CUR"
      FC=0; FC_OK=0; BIDX=0
      # [FIX 2.4] 重建后 tailscaled/proxy 需要时间稳定（实测 ready 后 37s
      #   才 7/7）。若不跳过，本轮第 4 步探测失败会进 L3 分支再杀一次
      #   刚起的 proxy，形成抖动。直接返回，下轮从头检查。
      log "NET CHANGE: rebuilt, skip probe this round"
      return 0
    else
      log "WARN: tailscaled rebuild failed, keep old baseline"
    fi
  else
    LAST_NET="$CUR"
  fi

  # 4) 端到端探测 + 三层归因（v6.0 核心）
  # 3.5) multi-target probe (v6.1): cover targets other than 13102
  #      does not alter the attribution logic below, observation only
  mt_check || true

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
    log "HEALTH: (this is the Windows-side problem, local chain is healthy)"
    BIDX=0; clear_recovering
    return 0
  fi
  if [ "$pr" -eq 0 ] && [ "$sr" -ne 0 ]; then
    log "HEALTH: L3 socks5 degraded but peer reachable -> restart tailscaled only"
    restart_tailscaled
  elif [ "$pr" -ne 0 ] && [ "$sr" -eq 0 ]; then
    log "HEALTH: L2 peer unreachable but socks5 healthy -> peer offline, NOT restarting local"
    BIDX=0; clear_recovering
    return 0
  else
    log "HEALTH: L3 tunnel broken -> restart tailscaled + proxy (delay ${delay}s)"
    restart_tailscaled
    kill_port_user $LOCAL_PORT
    start_proxy
  fi

  # 退避升级: 重启后进入下一级等待, 指数拉长间隔
  BIDX=$((BIDX+1))
  FC=0
  _dl=$(backoff_delay $BIDX)
  log "HEALTH: backoff level -> $BIDX (next delay ${_dl}s)"
  # 记录受控恢复窗口：watchdog 在此窗口内不把 pid 缺失当非预期死亡
  write_recovering "$BIDX" "$(( $(date +%s) + _dl ))"

  # 持久化状态(便于排查和重启后续跑)
  printf 'FC=%s\nFC_OK=%s\nBIDX=%s\nLAST_NET=%s\nTS=%s\n' \
    "$FC" "$FC_OK" "$BIDX" "$LAST_NET" "$(date '+%Y-%m-%d %H:%M:%S')" > "$STATE_FILE" 2>/dev/null

  # v6.3: 系统直连守护（mihomo0 消失则重启，60s 冷却防风暴）
  if mihomo_enabled && ! mihomo_alive; then
    _nowm=$(date +%s)
    if [ $((_nowm - ${MIHOMO_LAST_TRY:-0})) -ge 60 ]; then
      MIHOMO_LAST_TRY=$_nowm
      log "HEALTH: mihomo0 gone, restarting mihomo"
      start_mihomo
    fi
  fi
}

# ---- P0: singleton lock via mkdir (POSIX atomic, toybox-safe) ----
LOCKDIR=/data/adb/tailscale/ts-mcp.lock.d
if ! mkdir "$LOCKDIR" 2>/dev/null; then
  # 锁已存在：判定持有者是否真的还活着
  LOCKPID=$(cat "$LOCKDIR/pid" 2>/dev/null)
  # 空 pid 可能只是创建窗口（mkdir 成功但 echo 未执行），再等一次确认
  if [ -z "$LOCKPID" ]; then
    sleep 0.5
    LOCKPID=$(cat "$LOCKDIR/pid" 2>/dev/null)
  fi
  # [FIX] 用 proc_token 替代 kill -0：kill -0 对**僵尸**返回成功，
  #   会导致已 kill -9 的实例被当成"仍在运行"，新实例永久 SINGLETON_HELD。
  #   proc_token 读 /proc/<pid>/stat，显式排除 Z 态并校验进程真活。
  LOCK_ALIVE=0
  if [ -n "$LOCKPID" ] && proc_token "$LOCKPID" >/dev/null 2>&1; then
    LOCK_ALIVE=1
    # 可选的身份二次校验（防 pid 复用）。
    # [FIX 复审] 只在 cmdline **非空**时才比对：
    #   内核线程/权限边界下 cmdline 可读但大小为 0，`grep -q` 必然失败，
    #   若此时判 pid 复用就会误杀活锁 → 双实例抢端口。
    #   空内容 = 无法判定身份，保守视为「就是它」，交给 proc_token 结论。
    if [ -r "/proc/$LOCKPID/cmdline" ]; then
      _cmd=$(timeout 2 cat "/proc/$LOCKPID/cmdline" 2>/dev/null | tr '\0' ' ')
      if [ -n "$_cmd" ]; then
        case "$_cmd" in
          *ts-mcp-service*) : ;;
          *)
            log "lock holder pid=$LOCKPID alive but is not ts-mcp-service (pid reuse), taking over"
            LOCK_ALIVE=0 ;;
        esac
      fi
    fi
  fi
  if [ "$LOCK_ALIVE" -eq 1 ]; then
    log "another instance running (pid=$LOCKPID), exit"
    mark_attempt "SINGLETON_HELD"
    exit 0
  fi
  # 僵死锁/空锁/pid 被复用：先删 pid 再删目录（目录非空 rmdir 会失败）
  log "stale lock (pid=${LOCKPID:-none}), taking over"
  rm -f "$LOCKDIR/pid" 2>/dev/null
  rmdir "$LOCKDIR" 2>/dev/null
  mkdir "$LOCKDIR" 2>/dev/null || { log "lock race lost, exit"; mark_attempt "SINGLETON_HELD"; exit 0; }
fi
echo $$ > "$LOCKDIR/pid" 2>/dev/null || { rm -f "$LOCKDIR/pid" 2>/dev/null; rmdir "$LOCKDIR" 2>/dev/null; log "lock pid write failed, exit"; mark_fatal "FATAL:LOCK_PID_WRITE"; exit 0; }
# 二次校验：防 rmdir/mkdir 竞态导致锁被偷
sleep 0.1
if [ "$(cat "$LOCKDIR/pid" 2>/dev/null)" != "$$" ]; then
  log "lock stolen, exit"
  mark_fatal "FATAL:LOCK_STOLEN"
  exit 0
fi
log "singleton lock acquired pid=$$"
mark_main "RUNNING:$(proc_token $$)"
# [FIX] 信号清理：被 TERM/INT/HUP 时不留残锁与假状态。
#   SIGKILL(-9) 不可捕获，由 watchdog 的 proc_tok 兜底。
#   顺序：先标 STOPPED（让 watchdog 立即知道），再清锁。
_cleanup() {
  # 用 trap '' 真正忽略信号防重入；
  #   `trap -` 是重置为默认动作（实测验证），重入时会直接按默认终止，清理不完整。
  trap '' INT TERM
  log "cleanup on signal, stopping"
  # 先放锁（且只放自己的锁）：watchdog 看到 STOPPED 会立刻拉起新实例，
  #   若无条件 rm 可能删掉新实例刚写的 pid（race）。
  if [ "$(cat "$LOCKDIR/pid" 2>/dev/null)" = "$$" ]; then
    rm -f "$LOCKDIR/pid" 2>/dev/null
    rmdir "$LOCKDIR" 2>/dev/null
  fi
  mark_main "STOPPED:$$"
  rm -f /data/local/tmp/ts_mcp_recovering 2>/dev/null
  # 唤醒前台 sleep，让 shell 立即走到 exit（toybox sh 的 trap 要等前台子进程返回）
  [ -n "${LOOP_SLEEP_PID:-}" ] && kill -TERM "$LOOP_SLEEP_PID" 2>/dev/null
  # 不主动杀 tailscaled/proxy：由下一轮 start 时的 kill_port_user 处理，
  #   避免信号风暴期间误杀正在工作的隧道
  exit 0
}
trap '_cleanup' INT TERM
# HUP 通常是"重载"语义，守护进程不该因 HUP 退出；这里忽略。
trap '' HUP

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
start_mihomo
# v6.0 动态间隔主循环: 故障态时按退避阶梯拉长睡眠, 不再每30s重启一次
while true; do
  # 后台 sleep + wait：记录 pid 供 trap 唤醒用。
  #   前台 `sleep N` 会让 trap 最多延迟 N 秒才执行（实测 26-30s 才退出）。
  sleep $HEALTH_INTERVAL &
  LOOP_SLEEP_PID=$!
  wait $LOOP_SLEEP_PID 2>/dev/null
  LOOP_SLEEP_PID=
  health_check
  adblock_stats
  escaped_stats
  adb_wifi_status
  mem_stats
  auto_update_check
  group_delay_stats
  # 故障态(BIDX>0)且刚做过重启动作 → 按退避间隔多睡, 跳过若干常规周期
  if [ "$BIDX" -gt 0 ] && [ "$FC" -eq 0 ]; then
    local_extra=$(backoff_delay $BIDX)
    [ "$local_extra" -gt "$HEALTH_INTERVAL" ] && sleep $((local_extra - HEALTH_INTERVAL))
  fi
done