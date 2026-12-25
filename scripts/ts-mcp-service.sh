#!/system/bin/sh
# 模块被禁用（KernelSU 的 disable 标记）时 service.d 不应继续运行
[ -f /data/adb/modules/ts_mcp_gateway/disable ] && exit 0
# ts-mcp-service.sh v8.12 — 网络代理统一服务（双引擎，由 config/engine.conf 选择）
#   engine.conf=1（默认）concord 单进程：tsnet 组网 + 代理 + TUN 合一
#   engine.conf=0        旧行为：tailscaled + mihomo 双进程
# 原生 node 辅助 + 网络切换感知 + 分级自愈；KernelSU /data/adb/service.d/ 开机自启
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
# 进程名是 loader(ld-linux-aarch64.so.1)，pidof FlClashCore 抓不到
concord_running() {
  [ -n "$(ps -A -o args 2>/dev/null | grep -F 'FlClashCore run' | grep -v grep)" ]
}
# 核心当前绑定的出站网卡：由 ts-concord-service.sh 每次 start 写入小文件。
#   注意这是「核心真正会 bind 的那块」，不是配置里期望的值 —— 两者会不一致：
#   开机时 WiFi 还没拿到 IPv4，detect_iface 失败后配置留旧值，核心内部 fallback
#   到别的接口，于是配置看着对、核心其实是坏的（23:51 内核 panic 的前因）。
concord_iface() {
  head -1 /data/local/tmp/ts_concord_iface 2>/dev/null | tr -d ' \r\n'
}
# 找一块「有 IPv4 且真能出网」的物理网卡，输出网卡名；找不到返回 1。
#   为什么必须 ping：rmnet 移动数据口的 link flags 完全不可靠（实测可用时
#   连 UP 位都没有），只有实际发包才能证明它能出网。
# 性能：先按 IPv4 筛候选，再 ping，避免对没地址的网卡白等超时。
#   调用点每轮健康检查只跑一次，代价是一次 ~3s 的 ping（失败时）。
phys_iface_usable() {
  for _i in wlan0 rmnet_data0 rmnet_data1 rmnet_data2 rmnet_data3 rmnet_data4; do
    ip -4 addr show "$_i" 2>/dev/null | grep -q 'inet ' || continue
    if ping -c 1 -W 3 -I "$_i" 223.5.5.5 >/dev/null 2>&1; then
      echo "$_i"; return 0
    fi
  done
  return 1
}

mihomo_alive() {
  if [ "${CONCORD_MODE:-1}" = "1" ]; then
    [ -d /sys/class/net/concord0 ]
    return
  fi
  [ -d /sys/class/net/mihomo0 ]
}

TS_BIN=/data/adb/tailscale/tailscaled
TS_STATE=/data/adb/tailscale
TS_SOCK=$TS_STATE/tailscaled.sock
TS_LOG=$TS_STATE/tailscaled.log
# [2026-12-15] 端口反代已下线：SOCKS5_PORT/LOCAL_PORT/TARGETS_FILE 全部移除。
#   组网由 Concord 直接接管 100.64.0.0/10，探针一律直连 tailnet 地址，不再经 SOCKS5 中转。
# [FIX 2026-12-15] 旧值 100.126.173.70 已不在 tailnet 里，e2e 每轮必超时(rc=28)。
#   现指向 DESKTOP-FU7FCRE，同时跑 mcp-gateway:3100 与 new-api:3000。
TS_IP=100.110.118.123
TS_PORT=3100
PID_DIR=/data/adb/tailscale
LOG=/data/local/tmp/ts-mcp-service.log
HEALTH_INTERVAL=30
# ---- v8.3: 数据同步间隔（页面「设置 → 数据同步间隔」可改，每轮动态读取）----
SYNC_CONF=/data/adb/modules/ts_mcp_gateway/proxy/sync.conf
sync_iv() {   # $1=KEY $2=默认秒
  _sv=$(sed -n "s/^$1=//p" "$SYNC_CONF" 2>/dev/null | head -1 | tr -cd '0-9')
  case "$_sv" in ''|0) _sv=$2 ;; esac
  [ "$_sv" -lt 10 ] && _sv=10
  [ "$_sv" -gt 86400 ] && _sv=86400
  echo "$_sv"
}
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
ATTEMPT_STATUS=/data/local/tmp/ts_mcp_attempt.status
STATUS_FILE=$MAIN_STATUS        # 兼容旧引用
# ---- Concord 模式 ----
# 1 = 用 FlClash 的 Concord 单进程替代 tailscaled + mihomo（组网/代理/TUN 合一）。
# 保留本脚本其余全部能力：端口反代、UI 状态快照、看门狗、开机自启。
# 0 = 旧行为（tailscaled + mihomo 双进程）。
# 引擎选择：读 config/engine.conf，1=concord（默认）, 0=旧 mihomo+tailscaled。
# 出问题时可 `echo 0 > config/engine.conf` 并重启服务，立刻切回旧内核。
if [ -z "$CONCORD_MODE" ]; then
  CONCORD_MODE=$(tr -cd '0-9' < /data/adb/modules/ts_mcp_gateway/config/engine.conf 2>/dev/null | head -c1)
  [ -z "$CONCORD_MODE" ] && CONCORD_MODE=1
fi
CONCORD_CTL=/data/adb/modules/ts_mcp_gateway/scripts/ts-concord-service.sh

SERVICE_D_VER=8.13              # 版本标记：模块据此判断是否覆盖，防旧版冲掉现场补丁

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

# ---- 防 OOM（v6.5）----
# KernelSU 会给模块进程继承 oom_score_adj=-950，但 2026-12-15 实测：内存被
# 挤到 14.5G/15.1G 时，继承值仍会被 lmkd 清掉（watchdog 就是这么没的）。
# 显式提到 -1000（永不回收）；失败则退回 -950，权限不足绝不中断主流程。
harden_oom() {
  _hp=${1:-$$}
  [ -w "/proc/$_hp/oom_score_adj" ] || return 1
  printf '%s\n' "-1000" > "/proc/$_hp/oom_score_adj" 2>/dev/null && return 0
  printf '%s\n' "-950"  > "/proc/$_hp/oom_score_adj" 2>/dev/null && return 0
  return 1
}
harden_oom $$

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

# ---- P3-5: curl 依赖检查（缺失则降级 TCP 探测） ----
HAVE_CURL=1
command -v curl >/dev/null 2>&1 || HAVE_CURL=0

[ -x "$TS_BIN" ] || { echo "FATAL: tailscaled missing: $TS_BIN"; mark_fatal "FATAL:TAILSCALED_MISSING"; exit 1; }
[ -x "$NODE_BIN" ] || { echo "FATAL: native node missing: $NODE_BIN"; mark_fatal "FATAL:NODE_MISSING"; exit 1; }
[ -d "$NODE_LIB" ] || { echo "FATAL: native node libs missing: $NODE_LIB"; mark_fatal "FATAL:NODE_LIB_MISSING"; exit 1; }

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
    mihomo*|tailscale*|tun*|dummy*|vgate*|ppp*|tap*|concord*) dev="" ;;
  esac
  # 兜底 1: table all 里的真实默认路由(排除虚拟接口)
  if [ -z "$dev" ]; then
    dev=$(ip route show table all 2>/dev/null | awk '
      $1=="default" {
        for (i=1; i<=NF; i++) if ($i=="dev") { d=$(i+1); break }
        if (d != "" && d !~ /^(dummy|vgate|tun|ppp|tap|tailscale|mihomo|concord)/) { print d; exit }
      }')
  fi
  # 兜底 2: /proc/net/route
  if [ -z "$dev" ]; then
    dev=$(awk '$2=="00000000"{print $1; exit}' /proc/net/route 2>/dev/null)
    case "$dev" in mihomo*|tailscale*|tun*|dummy*|vgate*|ppp*|tap*|concord*) dev="" ;; esac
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

# ---- v9.3: L2 对端层判据(对端机器还活着吗) ----
# [2026-12-15] 改为直连探针：端口反代已下线，链路里没有 SOCKS5 中转，
#   直接打 tailnet 地址。打对端的另一个端口(3000 new-api)做交叉验证。
#   若 3000 通而 3100 不通 → 对端 MCP 服务挂了
#   若 3000 也不通 → 要么对端整机下线, 要么隧道坏(交给 L3 区分)
peer_alive() {
  [ "$HAVE_CURL" -eq 1 ] || return 2   # 2=无法判断
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time $PROBE_TIMEOUT \
    "http://$TS_IP:$PEER_ALIVE_PORT$PEER_ALIVE_PATH" 2>/dev/null)
  [ $? -eq 0 ] && [ -n "$code" ] && [ "$code" != "000" ]
}

# ---- v9.3: L3 隧道层判据(组网本身通不通) ----
# [2026-12-15] 原判据靠 SOCKS5 握手探测，反代下线后改为读核心自己的 tailnet 状态：
#   日志末条 `state: Running` = 组网在线；NeedsLogin/Stopped = 未登录或已停。
#   这比探针更直接：反映的是核心认可的通断，不依赖对端是否可达。
tailnet_alive() {
  local st
  st=$(grep -oE 'state: [A-Za-z]+' /data/local/tmp/ts-concord.log 2>/dev/null | tail -1 | sed 's/state: //')
  [ "$st" = "Running" ]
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
  # v8.8: concord 模式下 tailscaled/mihomo 都不在了，原来只统计这两者会恒为 0。
  #   改为按 cmdline 识别「核心/反代」两类真实进程，避免依赖 ps 格式。
  # [FIX 2026-12-19] 原来对 /proc/[0-9]* 逐个 fork 一个 `tr '\0' ' ' < cmdline`：
  #   1) 几百个进程就是几百次 fork，每 30s 一轮，白白吃 CPU；
  #   2) 进程恰好在遍历中退出时 cmdline 打不开，实测留下了一批「sh 卡在
  #      pipe_read + 子进程 tr \0」的僵尸外壳（当天就有 3 个，其中两个已经挂了
  #      5 小时，全在主循环里并发跑 health_check，随时可能把核心重启成多实例）。
  #   改成一次 ps 取命令行，只对命中的几个 pid 读 RSS。
  _tot=0
  # ps/awk 用绝对路径：开机早期 PATH 可能不含 /system/bin，命令名解析会失败，
  #   结果是「匹配列表为空 → 内存恒为 0」，和上面 busybox sh 是同一类坑。
  _mps=$(/system/bin/ps -A -o PID,ARGS 2>/dev/null \
    | /system/bin/awk '$1 ~ /^[0-9]+$/ && /FlClashCore run|ts_mcp_proxy\.js|tailscale\/tailscaled|mihomo\/mihomo/ {print $1}')
  for _p in $_mps; do
    # ps 输出的是纯 pid，必须补 /proc/ 前缀（原实现遍历的是 /proc/<pid> 全路径）
    _r=$(/system/bin/awk '/^VmRSS:/{print $2}' "/proc/$_p/status" 2>/dev/null)
    [ -n "$_r" ] && _tot=$((_tot + _r))
  done
  printf '%s\n' "$_tot" > /data/local/tmp/ts_mem_status 2>/dev/null
}

# ---- v6.7: 无线调试（授权 WiFi 自动开 adb tcp，端口跟随系统设置）----
ADB_WIFI_CONF=/data/adb/modules/ts_mcp_gateway/config/adb_wifi.conf
ADB_STATUS_FILE=/data/local/tmp/ts_adb_status
adb_get_ssid() {
  cmd wifi status 2>/dev/null | sed -n 's/^Wifi is connected to "\(.*\)"$/\1/p' | head -1
}
adb_wifi_status() {
  _ssid=$(adb_get_ssid)
  # v8.8: 端口跟随系统已有设置（persist.adb.tcp.port），不再写死 5555 ——
  #   之前用户把 adbd 改到 5554，本函数每轮检测到 5555 没在听就强制改回 5555 + 重启 adbd。
  _ap=$(getprop persist.adb.tcp.port 2>/dev/null | tr -cd '0-9')
  [ -z "$_ap" ] && _ap=$(getprop service.adb.tcp.port 2>/dev/null | tr -cd '0-9')
  [ -z "$_ap" ] && _ap=5555
  _listen=0
  ss -ltn 2>/dev/null | grep -q ":$_ap " && _listen=1
  mkdir -p /data/adb/modules/ts_mcp_gateway/config 2>/dev/null
  _authed=0
  if [ -n "$_ssid" ] && [ -f "$ADB_WIFI_CONF" ] && grep -qxF "$_ssid" "$ADB_WIFI_CONF" 2>/dev/null; then
    _authed=1
  fi
  # 已连上（目标端口在听）→ 把当前 SSID 记为已授权
  if [ "$_listen" -eq 1 ] && [ -n "$_ssid" ]; then
    grep -qxF "$_ssid" "$ADB_WIFI_CONF" 2>/dev/null || printf '%s\n' "$_ssid" >> "$ADB_WIFI_CONF" 2>/dev/null
    _authed=1
  fi
  # 授权过的 WiFi：自动开启 adb tcp
  if [ "$_listen" -eq 0 ] && [ "$_authed" -eq 1 ]; then
    setprop service.adb.tcp.port "$_ap" 2>/dev/null
    setprop persist.adb.tcp.port "$_ap" 2>/dev/null
    # 优先直接拉起 adbd（开发者模式关闭、adb_enabled=0 时实测也能用）
    setprop ctl.start adbd 2>/dev/null
    sleep 3
    if ! ss -ltn 2>/dev/null | grep -q ":$_ap "; then
      # 兜底：强制打开调试开关再重启 adbd
      settings put global adb_enabled 1 2>/dev/null
      setprop ctl.restart adbd 2>/dev/null
      sleep 2
    fi
    ss -ltn 2>/dev/null | grep -q ":$_ap " && _listen=1
    log "adb tcp auto-start for wifi [$_ssid] (listen=$_listen)"
  fi
  if [ "$_listen" -eq 1 ]; then _st=connected
  elif [ -z "$_ssid" ]; then _st=nolan
  else _st=disconnected
  fi
  _n=0
  [ -f "$ADB_WIFI_CONF" ] && _n=$(grep -c . "$ADB_WIFI_CONF" 2>/dev/null | tr -cd '0-9')
  [ -z "$_n" ] && _n=0
  # 详情：IP / 端口 / MAC / IPv6 / 调试开关
  _ifc=wlan0
  _ip=$(ip -4 addr show "$_ifc" 2>/dev/null | sed -n 's/.*inet \([^ ]*\).*/\1/p' | head -1)
  if [ -z "$_ip" ]; then
    _ip=$(ip -4 addr show rmnet_data0 2>/dev/null | sed -n 's/.*inet \([^ ]*\).*/\1/p' | head -1)
    [ -n "$_ip" ] && _ifc=rmnet_data0
  fi
  _mac=$(ip link show "$_ifc" 2>/dev/null | sed -n 's/.*link\/ether \([^ ]*\).*/\1/p' | head -1)
  _ipv6=$(ip -6 addr show "$_ifc" 2>/dev/null | sed -n 's/.*inet6 \([^ ]*\).*/\1/p' | grep -v '^fe80' | head -1)
  [ -z "$_ipv6" ] && _ipv6=$(ip -6 addr show "$_ifc" 2>/dev/null | sed -n 's/.*inet6 \([^ ]*\).*/\1/p' | head -1)
  # v8.7: 优先取实际监听端口（用户可能手改成 5554 之类），再退回系统设置/prop
  _aport=$(ss -ltn 2>/dev/null | awk '/:555[0-9] /{n=split($4,a,":"); print a[n]; exit}')
  [ -z "$_aport" ] && _aport=$(settings get global adb_wifi_persistent_port 2>/dev/null | tr -cd '0-9')
  case "$_aport" in ''|0) _aport=$(getprop service.adb.tcp.port 2>/dev/null | tr -cd '0-9') ;; esac
  [ -z "$_aport" ] && _aport=5555
  _en=$(settings get global adb_enabled 2>/dev/null | tr -cd '0-9'); [ -z "$_en" ] && _en=0
  printf 'ADB=%s\nSSID=%s\nAUTHED=%s\nCOUNT=%s\nIP=%s\nPORT=%s\nMAC=%s\nIPV6=%s\nENABLED=%s\n' \
    "$_st" "${_ssid:-}" "$_authed" "$_n" "${_ip:-}" "$_aport" "${_mac:-}" "${_ipv6:-}" "$_en" > "$ADB_STATUS_FILE.tmp.$$" 2>/dev/null \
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
  if [ $((_now_es - _last_es)) -lt "$(sync_iv ESCAPED 300)" ]; then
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

# ---- v7.5: 每小时检查内核/Tailscaled 更新状态 ----
req_stats() {
  # 「请求」页的域名/节点流量排行：/connections 只给活跃连接的累计字节，
  #   连接一关就消失，所以交给 node 脚本做增量累加，历史才留得住。
  [ "${CONCORD_MODE:-1}" = "1" ] || return 0
  concord_running 2>/dev/null || return 0
  [ -x "$NODE_BIN" ] || return 0
  [ -f "$TS_MODDIR/scripts/ts_req_stats.js" ] || return 0
  _now_rq=$(date +%s)
  _last_rq=0
  [ -f /data/local/tmp/ts_req_ts ] && _last_rq=$(cat /data/local/tmp/ts_req_ts 2>/dev/null | tr -cd '0-9')
  [ -z "$_last_rq" ] && _last_rq=0
  [ $((_now_rq - _last_rq)) -lt 30 ] && return 0
  printf '%s\n' "$_now_rq" > /data/local/tmp/ts_req_ts 2>/dev/null
  # 用 curl 抓（原生 node 的 http.get 在本机静默失败），node 只做增量计算。
  _rq_tmp=/data/local/tmp/.conn.$$
  curl -s -m 8 http://127.0.0.1:9090/connections > "$_rq_tmp" 2>/dev/null
  if [ -s "$_rq_tmp" ]; then
    LD_LIBRARY_PATH="$NODE_LIB" TMPDIR=/data/local/tmp \
      timeout 8 "$NODE_BIN" "$TS_MODDIR/scripts/ts_req_stats.js" "$_rq_tmp" >> "$LOG" 2>&1
  fi
  rm -f "$_rq_tmp"
}

# ---- v9.2: 订阅信息（机场流量 / 到期 / 节点数）----
# 从核心 REST /providers/proxies 取，节流 300s（订阅本身也不会变这么快）。
# 注意路径是 /providers/proxies，只写 /providers 会 404。
sub_stats() {
  _now_sb=$(date +%s)
  _last_sb=0
  [ -f /data/local/tmp/ts_subinfo_ts ] && _last_sb=$(cat /data/local/tmp/ts_subinfo_ts 2>/dev/null | tr -cd '0-9')
  [ -z "$_last_sb" ] && _last_sb=0
  [ $((_now_sb - _last_sb)) -lt 300 ] && return 0
  printf '%s\n' "$_now_sb" > /data/local/tmp/ts_subinfo_ts 2>/dev/null
  sh "$TS_MODDIR/config/proxy.sh" subinfo > /data/local/tmp/ts_subinfo.tmp.$$ 2>/dev/null
  if [ -s /data/local/tmp/ts_subinfo.tmp.$$ ]; then
    mv -f /data/local/tmp/ts_subinfo.tmp.$$ /data/local/tmp/ts_subinfo 2>/dev/null
  else
    rm -f /data/local/tmp/ts_subinfo.tmp.$$ 2>/dev/null
  fi
}

update_check_stats() {
  _now_u=$(date +%s)
  _last_u=0
  [ -f /data/local/tmp/ts_update_check_ts ] && _last_u=$(cat /data/local/tmp/ts_update_check_ts 2>/dev/null | tr -cd '0-9')
  [ -z "$_last_u" ] && _last_u=0
  if [ $((_now_u - _last_u)) -lt "$(sync_iv UPDATE_CHECK 3600)" ]; then
    return 0
  fi
  printf '%s\n' "$_now_u" > /data/local/tmp/ts_update_check_ts 2>/dev/null
  # concord 模式下 mihomo/tailscale 的「检查更新」没有意义（它们都不再运行），
  # 直接写 concord 自身版本，避免界面显示旧内核号。
  if concord_running 2>/dev/null; then
    _cv=$(curl -s -m 3 http://127.0.0.1:9090/version 2>/dev/null | sed -n 's/.*"version":"\([^"]*\)".*/\1/p' | head -1)
    # concord 内核跟着 FlClash 官方 release 走（atom 不撞 API 限流）。
    #   tsnet 与 core 同包同批替换，不单独判版本，界面按「随内核」展示。
    _knew=0; _ktag=""
    # 后台轮询用短超时、不重试（cc_latest_tag 默认 30s×3 会把这轮循环拖住）；
    # 界面上的手动检查/更新才走 30s + 2 次重试。
    _cc=$(CC_TAG_TRIES=1 CC_TAG_TIMEOUT=20 timeout 25 sh "$TS_MODDIR/config/proxy.sh" concord-check 2>/dev/null)
    case "$_cc" in
      NEW\ *) _knew=1; _ktag=$(echo "$_cc" | awk '{print $2}') ;;
    esac
    _ctag=$(sed -n 's/^TAG=//p' "$TS_MODDIR/concord/installed.meta" 2>/dev/null | head -1 | tr -d ' \r')
    printf 'KERNELVER=%s\nKERNELNEW=%s\nKERNELTAG=%s\nTSVER=%s\nTSNEW=0\nTSTAG=\nCCVER=%s\n' \
      "${_cv:-concord}" "$_knew" "$_ktag" "tsnet(concord)" "${_ctag:-}" \
      > /data/local/tmp/ts_update_status.tmp.$$ 2>/dev/null \
      && mv -f /data/local/tmp/ts_update_status.tmp.$$ /data/local/tmp/ts_update_status 2>/dev/null
    return 0
  fi
  _kc=$(sh /data/adb/modules/ts_mcp_gateway/config/proxy.sh kernel-check 2>/dev/null)
  _tc=$(sh /data/adb/modules/ts_mcp_gateway/config/proxy.sh tailscale-check 2>/dev/null)
  _kver=$(sh /data/adb/modules/ts_mcp_gateway/config/proxy.sh status 2>/dev/null | sed -n 's/^KERNELVER=//p' | head -1)
  _tver=$(sh /data/adb/modules/ts_mcp_gateway/config/proxy.sh status 2>/dev/null | sed -n 's/^TAILSCALEDVER=//p' | head -1)
  case "$_kc" in
    NEW*) _knew=1; _ktag=$(echo "$_kc" | awk '{print $2}') ;;
    *) _knew=0; _ktag="" ;;
  esac
  case "$_tc" in
    NEW*) _tnew=1; _ttag=$(echo "$_tc" | awk '{print $2}') ;;
    *) _tnew=0; _ttag="" ;;
  esac
  printf 'KERNELVER=%s\nKERNELNEW=%s\nKERNELTAG=%s\nTSVER=%s\nTSNEW=%s\nTSTAG=%s\n' \
    "${_kver:-}" "$_knew" "$_ktag" "${_tver:-}" "$_tnew" "$_ttag" > /data/local/tmp/ts_update_status.tmp.$$ 2>/dev/null \
    && mv -f /data/local/tmp/ts_update_status.tmp.$$ /data/local/tmp/ts_update_status 2>/dev/null
}

# ---- v7.8: Tailnet 状态缓存（60s 一次，页面读文件，避免 ksu.exec 慢）----
# [2026-12-18] Tailscale 官方 API 缓存。
#   UI 里直接调 API 会阻塞 15 秒（ksu.exec 是同步的），这里后台每 5 分钟刷一次，
#   页面只 cat 本地文件，几十毫秒返回。
TS_API_TOKEN=/data/adb/modules/ts_mcp_gateway/proxy/ts-api-token
ts_api_cache() {
  _tok=$(head -1 "$TS_API_TOKEN" 2>/dev/null | tr -d ' \r\n')
  [ -z "$_tok" ] && return 0
  _now=$(date +%s)
  _last=$(cat /data/local/tmp/ts_tsapi.ts 2>/dev/null | tr -cd '0-9')
  [ -n "$_last" ] && [ $((_now - _last)) -lt 300 ] && return 0
  _tmp=/data/local/tmp/ts_tsapi.json.tmp
  curl -s -m 15 -H "Authorization: Bearer $_tok" \
    "https://api.tailscale.com/api/v2/tailnet/-/devices" > "$_tmp" 2>/dev/null
  if [ -s "$_tmp" ] && grep -q '"devices"' "$_tmp" 2>/dev/null; then
    mv -f "$_tmp" /data/local/tmp/ts_tsapi.json 2>/dev/null
    date +%s > /data/local/tmp/ts_tsapi.ts 2>/dev/null
  fi
  rm -f "$_tmp" 2>/dev/null
}
tailnet_stats() {
  # concord 模式下没有 tailscaled CLI，也没有 JSON-RPC（standalone 只开 REST API），
  # 只能从日志解析组网状态，生成界面能解析的最小结构（Self + 空 Peer）。
  if concord_running 2>/dev/null; then
    _now_c=$(date +%s)
    _last_c=0
    [ -f /data/local/tmp/ts_tailnet_ts ] && _last_c=$(cat /data/local/tmp/ts_tailnet_ts 2>/dev/null | tr -cd '0-9')
    [ -z "$_last_c" ] && _last_c=0
    [ $((_now_c - _last_c)) -lt "$(sync_iv TAILNET 60)" ] && return 0
    printf '%s\n' "$_now_c" > /data/local/tmp/ts_tailnet_ts 2>/dev/null
    _st=$(grep -oE '\[Tailscale\]\(TAILSCALE\) state: [A-Za-z]+' /data/local/tmp/ts-concord.log 2>/dev/null | tail -1 | awk '{print $NF}')
    if [ -z "$_st" ]; then
      # [2026-12-18] 新内核不再打印 "state: Xxx" 行，但仍会打印
      #   "dial TAILSCALE (match Tailscale/PEER)" 和 peer 子网路由告警。
      #   只要出现这类记录，就说明 tsnet 已连上（否则不会有 peer 名字）。
      if grep -qE 'match Tailscale\(|\[Tailscale\].*(route|left out)' /data/local/tmp/ts-concord.log 2>/dev/null; then
        _st=Running
      else
        _st=Unknown
      fi
    fi
    # 本机 tailnet IP：日志里只出现 peer 的地址，拿不到可靠的自有 IP。
    #   宁可不显示，也不要错显示成对端地址（之前误显示成 100.126.173.70）。
    _ip=""
    # [2026-12-18] 新内核不再打印 "tsnet starting with hostname"，只 grep 日志会永远拿到
    #   默认名 ts-mcp-gateway。优先读 concord.yaml 的 mesh.tailscale.hostname。
    _host=$(sed -n '/^mesh:/,/^[a-z]/p' /data/adb/modules/ts_mcp_gateway/config/concord.yaml 2>/dev/null \
      | sed -n 's/^[[:space:]]*hostname:[[:space:]]*//p' | head -1 | tr -d '\r"')
    [ -z "$_host" ] && _host=$(grep -oE 'tsnet starting with hostname "[^"]+"' /data/local/tmp/ts-concord.log 2>/dev/null | tail -1 | sed -E 's/.*hostname "([^"]+)"/\1/')
    [ -z "$_host" ] && _host=ts-mcp-gateway
    # 只有真正连上(Running)时才采信日志里的 100.x，否则会误抓端口反代目标的 IP
    # peer 名单：concord standalone 无 RPC，只能从日志里的 "ip:port match Tailscale(NAME)" 提取
    # 用文件拼接再取出：变量在 while 里赋值再读，实测在本机 shell 下会丢，改落盘最稳
    : > /data/local/tmp/.pj.$$
    # [2026-12-18] 实际日志格式是：
    #   [TCP] dial TAILSCALE (match Tailscale/PEER) local:port --> 100.x.x.x:port
    #   旧正则按 "100.x:port match Tailscale(NAME)" 写，一条都匹配不到，peer 列表恒为空。
    grep -oE 'dial TAILSCALE \(match Tailscale/[A-Za-z0-9-]+\)[^>]*--> 100\.[0-9]+\.[0-9]+\.[0-9]+' /data/local/tmp/ts-concord.log 2>/dev/null \
      | sed -E 's/.*match Tailscale\/([A-Za-z0-9-]+)\).*--> (100\.[0-9.]+)$/\2|\1/' \
      | awk -F'|' '!seen[$1]++' | head -20 > /data/local/tmp/.peers.$$
    while IFS='|' read -r _pip _pnm; do
      [ -z "$_pip" ] && continue
      printf '"%s":{"HostName":"%s","Online":true},' "$_pip" "$_pnm" >> /data/local/tmp/.pj.$$
    done < /data/local/tmp/.peers.$$
    _pj=$(cat /data/local/tmp/.pj.$$ 2>/dev/null | sed 's/,$//')
    rm -f /data/local/tmp/.peers.$$ /data/local/tmp/.pj.$$
    if [ "$_st" = "Running" ] && [ -n "$_ip" ]; then _ips="[\"$_ip\"]"; else _ips="[]"; fi
    # ---- 子网路由诊断（2026-12-16）----
    # 背景：concord 只有 accept-routes，没有 advertise-routes；核心 API 也没有
    #   /tailscale 端点，所以"到底接受了哪些网段、哪些被拒、为什么被拒"只能
    #   自己拼：已接受看路由表，被拒看日志里的 "is left out"。
    #   典型场景：对端 broadcast 的网段和本机网段重叠 → 核心主动忽略（防环路），
    #   界面上要能看出这是"正常忽略"而不是"功能坏了"。
    # 已接受：走 concord0 的非默认网段。
    #   要排除 TUN 自己的直连网段（配置里的 198.19.0.1/30）—— 那不是"子网路由"。
    #   不用硬编码 198.19 判：核心换 TUN 网段（撞段时会改 198.18 等）就失效了。
    #   办法：先取 TUN 接口的直连网段（proto kernel 那条），再从结果里剔除。
    _tunnet=$(ip route show dev concord0 2>/dev/null \
      | awk '$1!="default" && /proto kernel/ {print $1; exit}')
    _acc=""
    for _r in $(ip route show dev concord0 2>/dev/null | awk '$1!="default"{print $1}'); do
      [ "$_r" = "$_tunnet" ] && continue
      _acc="$_acc\"$_r\","
    done
    _acc=$(printf '%s' "$_acc" | sed 's/,$//')
    # 被忽略：日志里 "the route X of PEER is left out" 的条目（去重、取最近 10 条）
    #   只用尾部 256KB，避免每次扫全文件
    # 临时文件用固定名：单例锁保证同一时刻只有一个服务在跑，
    #   不需要 $$（管道子 shell 里它还指向父进程，加了也没用）。
    #   固定名 + 每轮先清空，进程被杀最多残留一个固定文件，下轮覆盖，
    #   不会像带 PID/时间戳的名字那样在流程中途中断时越积越多。
    _ignf=/data/local/tmp/ts_route_ign.tmp
    : > "$_ignf"
    tail -c 262144 /data/local/tmp/ts-concord.log 2>/dev/null \
      | grep -oE 'the route [0-9a-fA-F.:]+/[0-9]+ of [A-Za-z0-9._-]+ is left out' \
      | sed -E 's/the route (.+) of (.+) is left out/\1|\2/' \
      | awk -F'|' '!seen[$1"|"$2]++' | tail -10 \
      | while IFS='|' read -r _c _p; do
          [ -z "$_c" ] && continue
          printf '{"Cidr":"%s","Peer":"%s"},' "$_c" "$_p" >> "$_ignf"
        done
    _ign=$(sed 's/,$//' "$_ignf" 2>/dev/null)
    rm -f "$_ignf"
    printf '{"Self":{"HostName":"%s","TailscaleIPs":%s,"Online":%s},"Peer":{%s},"State":"%s","Concord":true,"Routes":{"Accepted":[%s],"Ignored":[%s]}}\n' \
      "$_host" "$_ips" "$([ "$_st" = "Running" ] && echo true || echo false)" "$_pj" "$_st" \
      "$_acc" "$_ign" \
      > /data/local/tmp/ts_tailnet.json.tmp.$$ 2>/dev/null \
      && mv -f /data/local/tmp/ts_tailnet.json.tmp.$$ /data/local/tmp/ts_tailnet.json 2>/dev/null
    return 0
  fi
  _now_ts2=$(date +%s)
  _last_ts2=0
  [ -f /data/local/tmp/ts_tailnet_ts ] && _last_ts2=$(cat /data/local/tmp/ts_tailnet_ts 2>/dev/null | tr -cd '0-9')
  [ -z "$_last_ts2" ] && _last_ts2=0
  if [ $((_now_ts2 - _last_ts2)) -lt "$(sync_iv TAILNET 60)" ]; then
    return 0
  fi
  printf '%s\n' "$_now_ts2" > /data/local/tmp/ts_tailnet_ts 2>/dev/null
  /data/adb/tailscale/tailscale --socket=/data/adb/tailscale/tailscaled.sock status --json 2>/dev/null \
    > /data/local/tmp/ts_tailnet.json.tmp.$$ 2>/dev/null \
    && mv -f /data/local/tmp/ts_tailnet.json.tmp.$$ /data/local/tmp/ts_tailnet.json 2>/dev/null \
    || rm -f /data/local/tmp/ts_tailnet.json.tmp.$$ 2>/dev/null
}

# ---- v7.3: 节点实时延迟（mihomo 组测速，5 分钟一次）----
group_delay_stats() {
  _now_gd=$(date +%s)
  _last_gd=0
  [ -f /data/local/tmp/ts_group_delay_ts ] && _last_gd=$(cat /data/local/tmp/ts_group_delay_ts 2>/dev/null | tr -cd '0-9')
  [ -z "$_last_gd" ] && _last_gd=0
  if [ $((_now_gd - _last_gd)) -lt "$(sync_iv GROUP_DELAY 300)" ]; then
    return 0
  fi
  printf '%s\n' "$_now_gd" > /data/local/tmp/ts_group_delay_ts 2>/dev/null
  # 超时从 25s 降到 10s：节点全挂时这一步会把主循环拖死
  _gd=$(curl -s -m 10 "http://127.0.0.1:9090/group/PROXY/delay?timeout=5000&url=http%3A%2F%2Fcp.cloudflare.com%2Fgenerate_204" 2>/dev/null)
  if [ -n "$_gd" ]; then
    printf '%s\n' "$_gd" > /data/local/tmp/ts_group_delay.json.tmp.$$ 2>/dev/null \
      && mv -f /data/local/tmp/ts_group_delay.json.tmp.$$ /data/local/tmp/ts_group_delay.json 2>/dev/null
  fi
}

# ---- v8.0: UI 状态快照（页面只 cat 文件，不再每次开页跑采集命令）----
# [2026-12-22] 快照格式 schema 2：
#   首行 JSON 头（schema/updatedAt/intervalMs/lastAttemptAt/lastError），
#   其后各节用「具名标记」@@name@@ 分隔，页面按名字取段，增删段不会再错位。
#   schema 1（旧的 @@SEP@@ 位置分段）页面仍然能读，两边谁先升级都不会读崩。
UI_SEP=@@SEP@@
UI_CORE=/data/local/tmp/ts_ui_core.txt
UI_PROXY=/data/local/tmp/ts_ui_proxy.txt
ui_hdr() {
  _un=$(date +%s)
  printf '{"schema":2,"updatedAt":%s,"intervalMs":%s,"lastAttemptAt":%s,"lastError":null}\n' \
    "$_un" "$(( $(sync_iv HEALTH 30) * 1000 ))" "$_un"
}
ui_state() {
  _M=/data/adb/modules/ts_mcp_gateway
  # ---- core：配置 / 端口 / 版本 / 多目标 / 看门狗 / TUN / mihomo / 内存 ----
  # [2026-12-22] 标记放在每段内容之前，页面按「@@name@@ → 下一个标记」取段
  _t=$UI_CORE.tmp.$$
  {
    ui_hdr
    echo "@@netstat@@"
    netstat -tln 2>/dev/null | grep LISTEN
    echo "@@version@@"
    grep ^version= "$_M/module.prop" 2>/dev/null
    echo "@@multi@@"
    cat /data/local/tmp/ts_mcp_multi.state 2>/dev/null
    _d=$(date +%F)
    echo "@@watchdog@@"
    tail -n 120 "$LOG" 2>/dev/null | grep -F "[$_d " \
      | sed -n 's/^\[[0-9-]* \([0-9:]*\)\] \[watchdog\] /\1 /p' | tail -n 50
    echo "@@tun@@"
    cat "$_M/config/tun.conf" 2>/dev/null
    echo "@@mihomo@@"
    if [ -e "$MIHOMO_DISABLED" ]; then echo MIHOMO:off; else echo MIHOMO:on; fi
    ip link show mihomo0 2>/dev/null | grep -c mihomo0
    echo "@@mem@@"
    cat /data/local/tmp/ts_mem_status 2>/dev/null
    :
  } > "$_t" 2>/dev/null \
    && { mv -f "$_t" "$UI_CORE" 2>/dev/null && chmod 644 "$UI_CORE" 2>/dev/null; } \
    || rm -f "$_t" 2>/dev/null
  # ---- proxy：状态 / 节点 / provider / 广告 / ADB / 测速 / 更新 / 端口统计 ----
  _t=$UI_PROXY.tmp.$$
  {
    ui_hdr
    echo "@@status@@"
    sh "$_M/config/proxy.sh" status 2>/dev/null
    echo "@@nodes@@"
    sh "$_M/config/proxy.sh" nodes 2>/dev/null | head -40
    echo "@@providers@@"
    curl -s -m 3 "http://127.0.0.1:9090/providers/proxies/sub" 2>/dev/null
    echo "@@adblock@@"
    cat /data/local/tmp/ts_adblock_stats 2>/dev/null
    echo "@@adb@@"
    cat /data/local/tmp/ts_adb_status 2>/dev/null
    echo "@@delay@@"
    cat /data/local/tmp/ts_group_delay.json 2>/dev/null
    echo "@@update@@"
    cat /data/local/tmp/ts_update_status 2>/dev/null
    echo "@@stats@@"
    cat /data/local/tmp/ts_proxy_stats.json 2>/dev/null
    echo "@@traffic@@"
    # 最后一段：实时流量。前端直接读快照，省掉每几秒一次的 ksu.exec（同步阻塞会卡界面）
    curl -s -m 3 http://127.0.0.1:9090/traffic 2>/dev/null | grep -o '{.*}' | head -1
    :
  } > "$_t" 2>/dev/null \
    && { mv -f "$_t" "$UI_PROXY" 2>/dev/null && chmod 644 "$UI_PROXY" 2>/dev/null; } \
    || rm -f "$_t" 2>/dev/null
}

# ---- v8.1: netcheck 后台刷新（页面只读文件，避免同步阻塞 5~20s）----
netcheck_stats() {
  _now_nc=$(date +%s)
  _req_nc=$(cat /data/local/tmp/ts_netcheck_req 2>/dev/null | tr -cd '0-9')
  [ -z "$_req_nc" ] && _req_nc=0
  # 空结果（只有时间戳、无正文）不算数：2 分钟后就允许重试，避免卡 30 分钟
  _lines_nc=$(grep -c . /data/local/tmp/ts_netcheck.txt 2>/dev/null)
  [ -z "$_lines_nc" ] && _lines_nc=0
  _cool_nc=$(sync_iv NETCHECK 1800)
  [ "$_lines_nc" -le 1 ] && _cool_nc=120
  [ $((_now_nc - _req_nc)) -lt "$_cool_nc" ] && return 0
  printf '%s\n' "$_now_nc" > /data/local/tmp/ts_netcheck_req 2>/dev/null
  setsid sh /data/adb/modules/ts_mcp_gateway/config/proxy.sh ts-netcheck-bg </dev/null >/dev/null 2>&1 &
}

# ---- v8.9: mihomo 卡死自愈 ----
#   现象：进程还在、端口仍 LISTEN，但不再 accept 新连接；9090/7890 的 Recv-Q 持续堆积，
#         线程全落到 get_signal（epoll 线程消失）。因 TUN(auto-route) 仍接管全部流量，
#         表现就是「整机外网全断、切模式也没用」。
#   已确认触发：gvisor 栈处理 STUN(3478) 类 UDP 后 netpoller 停摆（2026-12-12 21:39:57）。
#   判据：监听队列 Recv-Q 积压「且」API /version 无响应（双条件，避免瞬时繁忙误判）。
#   动作：调 proxy.sh restart 重启 mihomo，日志留痕。
MIHOMO_GUARD_BAD=0
MIHOMO_GUARD_PID=
mihomo_guard() {
  _mg_pid=$(pidof mihomo 2>/dev/null | awk '{print $1}')
  # 进程不存在属另一类故障（health_check 管），这里只处理「活着但不应答」
  [ -z "$_mg_pid" ] && { MIHOMO_GUARD_BAD=0; MIHOMO_GUARD_PID=; return 0; }
  # pid 变了＝刚被切模式/规则重载重启过，重新计数
  if [ "$_mg_pid" != "$MIHOMO_GUARD_PID" ]; then
    MIHOMO_GUARD_PID=$_mg_pid; MIHOMO_GUARD_BAD=0; return 0
  fi
  # Recv-Q 积压是卡死的第一手信号（正常时恒为 0）
  _mg_q=$(ss -tln 2>/dev/null | awk '$1=="LISTEN" && $4 ~ /127\.0\.0\.1:9090$/ {print $2; exit}')
  case "$_mg_q" in ''|*[!0-9]*) _mg_q=0 ;; esac
  [ "$_mg_q" -lt 5 ] && { MIHOMO_GUARD_BAD=0; return 0; }
  # 队列积压成立，再用 API 复核：能答 200 说明只是忙
  _mg_code=
  if [ "${HAVE_CURL:-0}" -eq 1 ]; then
    _mg_code=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 3 \
      http://127.0.0.1:9090/version 2>/dev/null)
  fi
  if [ "$_mg_code" = "200" ]; then MIHOMO_GUARD_BAD=0; return 0; fi
  # 双条件已足够严（正常时 Recv-Q 恒为 0、API 必 200），一次判定即动手，
  #   避免「等第二轮」把恢复时间拖到 90 秒以上。
  log "mihomo-guard: api=${_mg_code:-none} backlog=${_mg_q} 判定卡死，自动重启 mihomo"
  sh /data/adb/modules/ts_mcp_gateway/config/proxy.sh restart >> /data/local/tmp/ts-mcp-service.log 2>&1
  MIHOMO_GUARD_PID=$(pidof mihomo 2>/dev/null | awk '{print $1}')
  log "mihomo-guard: 重启完成 pid=${MIHOMO_GUARD_PID:-none}"
}

# ---- v7.1: 订阅自动更新（间隔由 proxy/autoupdate.conf 控制）----
auto_update_check() {
  # concord 的 proxy-provider 自带 interval 自动更新订阅，这里再下一次只会
  # 触发一次无用的 concord 重启，concord 模式下直接跳过。
  [ "${CONCORD_MODE:-1}" = "1" ] && return 0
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
  # 兜底 2: 扫 /proc/*/cmdline 找含端口号的进程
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
  if [ "${CONCORD_MODE:-1}" = "1" ]; then
    log "Starting Concord (tailscale+proxy+tun, single process)"
    if sh "$CONCORD_CTL" start; then
      log "concord started"
      # v6.5: concord 是本模块内存占用最大的进程，被 lmkd 清掉会直接断网，
      #   拉起后立刻把 oom_score_adj 提到 -1000（失败退回 -950，不影响启动）。
      _cp=$(cat /data/local/tmp/ts_concord.pid 2>/dev/null | tr -cd '0-9')
      [ -n "$_cp" ] && harden_oom "$_cp"
      return 0
    fi
    log "ERROR: concord start failed"
    return 1
  fi
  if [ "$TUN_MODE" = "tun" ]; then
    log "Starting tailscaled (mode=tun, tailscale0)..."
    _tun_args="--tun=tailscale0"
  else
    log "Starting tailscaled (mode=userspace)..."
    _tun_args="--tun=userspace-networking"
  fi
  _ts_prev=$(cat "$TS_PIDFILE" 2>/dev/null)
  # P0-3: setsid 孤儿化；E-2: `--` 隔离 setsid 与程序参数
  # [2026-12-15] 不再开 --socks5-server：反代下线后没有消费者，
  #   少一个本地监听面。组网功能本身不依赖它。
  setsid -- "$TS_BIN" $_tun_args \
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
  # P0: 等 tailscaled 就绪（最多 30s）
  # [2026-12-15] 原来以 SOCKS5 端口 LISTEN 作就绪信号；该端口已移除，
  #   改为等它自己的 unix socket 出现，这是 tailscaled 真正开始服务的标志。
  local i=0
  while [ $i -lt 30 ]; do
    if [ -S "$TS_SOCK" ]; then
      log "tailscaled ready (pid=$TS_PID) after ${i}s"
      # 记录子系统身份（pid:starttime），供 watchdog 校验进程归属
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
  if [ "${CONCORD_MODE:-1}" = "1" ]; then
    # concord 模式下核心负责组网+代理+TUN，重启入口是 CC_CTL；
    #   它的 start 会先自动检测出站网卡并写回配置，切网后能跟上新网络。
    log "NET CHANGE: restarting concord (iface will be re-detected)"
    sh "$CONCORD_CTL" restart >> "$LOG" 2>&1
    return $?
  fi
  log "NET CHANGE: restarting tailscaled..."
  sleep 1
  start_tailscaled
  return $?
}

# ---- v6.3: 系统直连启动 ----
apply_fixed_node() {
  _fn=/data/adb/modules/ts_mcp_gateway/proxy/fixed-node.conf
  [ -f "$_fn" ] || return 0
  _fnm=$(head -1 "$_fn" 2>/dev/null)
  [ -n "$_fnm" ] || return 0
  curl -s -m 5 -X PUT --data-binary "{\"name\":\"$_fnm\"}" http://127.0.0.1:9090/proxies/PROXY >/dev/null 2>&1
  log "fixed node applied: $_fnm"
}

start_mihomo() {
  # concord 模式：代理已包含在 concord 里，不再起 mihomo
  [ "${CONCORD_MODE:-1}" = "1" ] && return 0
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
      apply_fixed_node
      return 0
    fi
    _i=$((_i+1)); sleep 1
  done
  log "WARN: mihomo0 not present after 15s"
  return 1
}

# 恢复状态持久化：watchdog 读到 RECOVERING 且未过期时，不把 DEAD 当非预期死亡
RECOVER_FILE=/data/local/tmp/ts_mcp_recovering
# 格式：<BIDX>|<next_retry_epoch>|<writer_pid>
# 带 writer_pid 的原因：service.d 若在 backoff 途中被 kill，文件会残留，
# watchdog 会整个窗口内都误报 RECOVERING 掩盖真实故障。读方校验 pid 存活即可识别。
# [FIX 2026-12-15] 原定义误嵌在 health_check 的 socks5 死分支内，只有在
#   socks5 掉过之后才存在；1315/1323/1338 调用时可能 not found。移到顶层。
write_recovering() {
  printf '%s|%s|%s\n' "$1" "$2" "$$" > "$RECOVER_FILE.$$.tmp" 2>/dev/null \
    && mv -f "$RECOVER_FILE.$$.tmp" "$RECOVER_FILE" 2>/dev/null
}
# 仅在文件确实存在时才清（避免无意义写入抖动）
clear_recovering() {
  [ -f "$RECOVER_FILE" ] || return 0
  rm -f "$RECOVER_FILE" 2>/dev/null
}

# ---- [FIX 2026-12-15] 断网保护（bypass）----
# 16:38 的 ANR 现场：WiFi 掉线后默认路由仍指向 concord0，所有应用的连接被灌进
#   TUN 里无限重试，核心 63% CPU 全在内核态，最后把桌面输入饿死（上滑解锁卡 5s）。
#   断网期间撤掉 TUN 默认路由，connect 会立刻拿到「网络不可达」而不是干等超时。
BYPASS_FLAG=/data/local/tmp/ts_bypass.on
# 慢速统计任务（订阅、节点测延迟、检查更新）的运行中标志。
#   这些函数会走网络，实测能把主循环一轮拖到 4 分钟；健康检查必须每 30s 准时，
#   否则断网/绑错网卡这些几十秒就能触发内核 panic 的故障根本来不及响应。
#   它们只写自己的状态文件、不依赖返回值，放后台串行跑即可；上一批没跑完就跳过。
STATS_FLAG=/data/local/tmp/ts_stats.running
# UI 数据生成（ui_state）也在后台跑：它内部有 netstat、两次 proxy.sh 调用、
#   以及 curl -m 3 打核心 API，串在前台同样会拖慢健康检查的节拍。
#   它用 tmp+mv 原子替换文件，后台写不会让前端读到半截内容。
UI_FLAG=/data/local/tmp/ts_ui.running

# 绕过 TUN、直接用物理网卡探活：用来区分「真没网」和「TUN 卡死但网是好的」
phys_online() {
  [ "$HAVE_CURL" -eq 1 ] || return 0
  _po=""
  for _pi in wlan0 rmnet_data0 rmnet_data1 rmnet_data2 rmnet_data3 rmnet_data4; do
    if ip -4 addr show "$_pi" 2>/dev/null | grep -q 'inet '; then _po=$_pi; break; fi
  done
  [ -n "$_po" ] || return 1
  curl -s -o /dev/null --interface "$_po" --connect-timeout 3 --max-time 5 \
    https://www.baidu.com/ 2>/dev/null
}

bypass_on() {
  [ -f "$BYPASS_FLAG" ] && return 0
  # 路由实际形态是 "default via 198.19.0.2 dev concord0 onlink"，
  #   末尾带 onlink/metric，所以只能匹配中间字段，不能拿整行结尾做锚点。
  ip route show table main 2>/dev/null \
    | awk '/^default/ && /dev concord0/ && /via/ {print $3}' \
    | while read -r _bg; do ip route del default via "$_bg" dev concord0 2>/dev/null; done
  ip route del default dev concord0 2>/dev/null
  ip -6 route show table main 2>/dev/null \
    | awk '/^default/ && /dev concord0/ && /via/ {print $3}' \
    | while read -r _bg6; do ip -6 route del default via "$_bg6" dev concord0 2>/dev/null; done
  ip -6 route del default dev concord0 2>/dev/null
  date '+%Y-%m-%d %H:%M:%S' > "$BYPASS_FLAG" 2>/dev/null
  log "BYPASS: ON — tun 默认路由已撤，流量改走物理网卡直连"
}

bypass_off() {
  [ -f "$BYPASS_FLAG" ] || return 0
  sh "$TS_MODDIR/config/concord-route.sh" up >/dev/null 2>&1
  rm -f "$BYPASS_FLAG" 2>/dev/null
  log "BYPASS: OFF — tun 路由已恢复"
}

# zram 调优：Android 默认 swappiness=100，会把 concord 的 31MB 二进制和
#   13MB geo 数据反复换出换入；每次 major fault 都要在内核态解压 zram，
#   断网时再叠加 TUN 收发包，内核态 CPU 就被顶穿了（实测 63%）。
#   本机 MemAvailable 常驻 9GB，没必要这么激进换页。
vm_tune() {
  _cur=$(cat /proc/sys/vm/swappiness 2>/dev/null)
  if [ "${_cur:-0}" != "20" ]; then
    echo 20 > /proc/sys/vm/swappiness 2>/dev/null \
      && log "vm: swappiness ${_cur:-?} -> 20"
  fi
}

health_check() {
  log_rotate
  # ---- v9.4: swappiness 运行中巡检 ----
  # OPPO 的省内存策略会在进游戏 / 内存压力上来时把 swappiness 拉到 100，
  #   换页变成激进模式：22:36 卡死现场 swap 冲到 2.9G，zram_comp 与 crtc_commit
  #   同时堵在 D 状态，屏幕先黑、随后整机停摆（连 10s 采样都写不出来）。
  #   启动时 vm_tune 设过一次 20，运行中会被改走；巡检放在主循环的分段睡眠里
  #   （固定 30s 一次），这里不再重复。实测手动设 20 后 60s 内无持续覆盖，
  #   说明是事件触发式改动，不是常驻进程在改写。
  # bypass 自愈：物理网卡恢复了就把 TUN 路由加回来，否则会一直停在直连态
  if [ -f "$BYPASS_FLAG" ] && phys_online; then
    bypass_off
    FC=0; FC_OK=0
  fi
  # 1) 核心/组网守护判活
  # [2026-12-15] 原来靠 SOCKS5 端口 LISTEN 判 tailscaled 死活，反代下线后没有代理端口；
  #   改为看进程本身：concord 模式看核心进程，旧模式看 tailscaled 的 unix socket。
  if [ "${CONCORD_MODE:-1}" = "1" ]; then
    if ! concord_running 2>/dev/null; then
      log "HEALTH: concord dead"
      start_tailscaled
      FC=0; FC_OK=0; BIDX=0
      return 0
    fi
  elif [ ! -S "$TS_SOCK" ]; then
    log "HEALTH: tailscaled dead (socket gone)"
    start_tailscaled
    FC=0; FC_OK=0; BIDX=0
    return 0
  fi

  # ---- [FIX 2026-12-16] 核心绑定网卡存活检查（内核 panic 的直接前因）----
  # 23:51 那个 panic 的完整链条：核心启动时按 detect_iface 绑死一块物理网卡，
  #   运行中这块网卡消失（打游戏时 OPPO 把流量切到移动数据 / wlan0 休眠断开），
  #   核心仍按旧接口 dial，每条连接都报 "interface wlan0 not found"；
  #   全机 DNS 走核心 DoH，于是所有解析一起超时 → 每个 App 的请求都堆在核心里
  #   等超时 → 内核态 CPU 被顶满 → QCOM 看门狗 bite → Kernel panic 重启。
  #   核心自身不会重新选网卡，只有重启它才会重跑 detect_iface。
  #
  # [FIX 2026-12-16 二次] 必须同时确认「存在另一块可用网卡」才重启。
  #   实测关掉 WiFi 时：wlan0 无 IPv4、rmnet_data3 有 IP 且能出网 →
  #   重启有意义（核心会选到 rmnet_data3）。但如果所有网卡都没网，
  #   重启核心只会每 4 分钟崩一次、什么也解决不了（实测 00:13/17/21/25/29
  #   就是这个空转循环）。那种情况交给下面的 L1「真断网 → bypass」分支。
  if [ "${CONCORD_MODE:-1}" = "1" ] && concord_running 2>/dev/null; then
    _bl=$(concord_iface)
    if [ -n "$_bl" ] && ! ip -4 addr show "$_bl" 2>/dev/null | grep -q 'inet '; then
      _alt=""
      for _pi in wlan0 rmnet_data0 rmnet_data1 rmnet_data2 rmnet_data3 rmnet_data4; do
        [ "$_pi" = "$_bl" ] && continue
        ip -4 addr show "$_pi" 2>/dev/null | grep -q 'inet ' || continue
        # 光有 IPv4 不够：rmnet 口可能拿到地址却出不了网（实测关 WiFi 后
        #   某个 rmnet 口有 10.x 地址但 ping 不通）。必须真能发包才算可用，
        #   否则重启核心后 detect_iface 还是选不到它，又回到空转循环。
        ping -c 1 -W 3 -I "$_pi" 223.5.5.5 >/dev/null 2>&1 && { _alt=$_pi; break; }
      done
      if [ -n "$_alt" ]; then
        log "HEALTH: 核心绑定的 $_bl 已无 IPv4，但 $_alt 可用 → 重启核心换网卡"
        restart_tailscaled
        DNS_FAIL=0; FC=0; FC_OK=0; BIDX=0
        return 0
      fi
      # 没有替代网卡：真断网，重启核心只会白白崩一次，留给 L1 断网分支处理
      log "HEALTH: 核心绑定的 $_bl 已无 IPv4，且无其他可用网卡 → 等网络恢复（不重启）"
    fi
    # DNS 探针：/dns/query 是核心自己的解析入口，有 Answer 才代表解析链路可用。
    #   比 e2e（走 tailnet 100.x 隧道）更早暴露「接口绑错 / 上游 DNS 不通」，
    #   是 23:51 那次卡死前最先坏掉的一环。连续两次才动手，避开偶发超时。
    # 注意：先确认物理网卡真的能出网，否则「解析不通」只是没网的表现，
    #   不该归咎于核心 —— 那种情况重启核心也没用。
    _pip=$(phys_iface_usable)
    if [ -n "$_pip" ]; then
      if curl -s --connect-timeout 2 --max-time 4 \
           "http://127.0.0.1:9090/dns/query?name=www.baidu.com&type=A" 2>/dev/null \
           | grep -q '"Answer"'; then
        DNS_FAIL=0
      else
        DNS_FAIL=$((${DNS_FAIL:-0}+1))
        log "HEALTH: dns probe fail x$DNS_FAIL (物理网卡 $_pip 能出网，核心解析不通)"
        if [ "$DNS_FAIL" -ge 2 ]; then
          log "HEALTH: DNS 连续失败 → 核心解析链路坏了，重启核心"
          restart_tailscaled
          DNS_FAIL=0; FC=0; FC_OK=0; BIDX=0
          return 0
        fi
      fi
    else
      # 所有网卡都出不了网 → 真断网，不是核心的问题
      DNS_FAIL=0
    fi
  fi

  # 3) 网络切换检测（tailscaled 重建失败则不更新基线，下轮重试）
  local CUR; CUR=$(get_net_sig)
  _need_rebuild=0
  if [ -n "$LAST_NET" ] && [ "$CUR" != "$LAST_NET" ]; then
    log "NET CHANGE: $LAST_NET -> $CUR"
    # [FIX 2026-12-08] 手机在移动数据/WiFi 间抖动时，原逻辑每次都重启
    #   tailscaled+proxy，反复断流且加重负载（实测一次抖动要断 30~120s）。
    #   120s 冷却窗口内的二次变化只合并基线，不重复重启。
    _now_nc=$(date +%s)
    _last_nc=${NET_CHANGE_LAST:-0}
    if [ "$_last_nc" -gt 0 ] && [ $((_now_nc - _last_nc)) -lt 120 ]; then
      log "NET CHANGE: jitter within 120s cooldown, merge baseline only"
      LAST_NET="$CUR"
      return 0
    fi
    NET_CHANGE_LAST=$_now_nc
    # [FIX 2026-12-15] 双通道（游戏同时开 WiFi 与移动数据加速）下，
    #   `ip route get 8.8.8.8` 的出口会在两条链路间抖动，而核心自己每轮
    #   按接口状态选出站网卡（口径不同）。实测 23:36:01 服务判定切到
    #   rmnet_data4、核心日志却是「iface: wlan0 (unchanged)」，白重启一次 TUN；
    #   23:37:43 又因 iface detect failed 再重启一次，游戏反复断线重连，
    #   两个主循环同时开跑后 fork 冲到 1437/10s，整机拖死。
    #   新策略：核心 API 还活着就不动它，让它自己跟；只有核心死了才重建。
    # 核心绑定的出站网卡是否还有 IP。三通道共存时 ip route get 会在 WiFi
    #   与移动数据之间跳，但每条链路都通，核心绑着那条照样能出；
    #   只有它绑的那条真没了才需要重建。核心没绑死（auto）时按默认路由判断。
    # [FIX 2026-12-16] 原来读配置里的 interface-name（期望值），但核心真正绑的是
    #   启动时 detect_iface 的结果，两者会长时间不一致（启动时 wlan0 还没拿到 IP，
    #   detect_iface 失败后配置保持 wlan0，核心内部却 fallback 到别的接口）。
    #   判定必须用核心自己报的 iface，否则「配置看着对、核心其实是坏的」会漏判。
    _bound=$(concord_iface)
    [ -z "$_bound" ] && _bound=$(sed -n 's/^interface-name:[[:space:]]*//p' "$TS_MODDIR/config/concord.yaml" 2>/dev/null | head -1)
    _bound_ok=0
    if [ -n "$_bound" ] && [ "$_bound" != "auto" ]; then
      # 用 -4 显式只取 IPv4：与上面 1185 行的判据保持同一口径，
      #   也不依赖 "inet " 后面那个空格去排除 inet6。
      ip -4 addr show "$_bound" 2>/dev/null | grep -q 'inet ' && _bound_ok=1
    else
      ip route show table all 2>/dev/null | grep -q '^default ' && _bound_ok=1
    fi
    if concord_running 2>/dev/null; then
      _cc_api=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 3 \
        http://127.0.0.1:9090/version 2>/dev/null)
      if [ "$_cc_api" = "200" ] && [ "$_bound_ok" = "1" ]; then
        log "NET CHANGE: $LAST_NET -> $CUR (bound=${_bound:-auto} up, api=200, no restart)"
        LAST_NET="$CUR"
        FC=0; FC_OK=0
        # 不 return：双通道下签名可能频繁变化，若每次都跳过探测，
        #   健康检查会长期不跑。这里只是不重启，本轮照常往下探测。
        _need_rebuild=0
      else
        log "NET CHANGE: core api=${_cc_api:-none} bound=${_bound:-auto} up=$_bound_ok, rebuild"
        _need_rebuild=1
      fi
    else
      _need_rebuild=1
    fi
    if [ "${_need_rebuild:-0}" = "1" ]; then
      if restart_tailscaled; then
        LAST_NET="$CUR"
        FC=0; FC_OK=0; BIDX=0
        # [FIX 2.4] 重建后核心需要时间稳定（实测 ready 后 37s 才 7/7）。
        #   若不跳过，本轮第 4 步探测失败会进 L3 分支再重启一次刚起的核心，
        #   形成抖动。直接返回，下轮从头检查。
        log "NET CHANGE: rebuilt, skip probe this round"
        return 0
      fi
      # [FIX 2026-12-16] 原来这里和上面共用一条 if-else，导致 _need_rebuild=0
      #   （本来就决定不重启）时也会打 "rebuild failed"，日志里 23:56:52 那条
      #   WARN 就是这么来的 —— 实际没失败，纯误导，排查时浪费了一轮。
      log "WARN: tailscaled rebuild failed, keep old baseline"
    fi
  else
    LAST_NET="$CUR"
  fi

  # 4) 端到端探测 + 三层归因（v6.0 核心）
  [ "$HAVE_CURL" -eq 1 ] || { log "HEALTH: curl missing, port-check only"; return 0; }

  # concord 模式下组网还没登录时，e2e 探测的是 tailnet 内的 100.x 服务，必然超时。
  # 这属于「还没配置好」而不是「服务坏了」，不能计入失败次数，否则会反复重启核心。
  # 只看最新一条状态：日志是累积的，历史 NeedsLogin 记录会永远存在，
  #   用 grep -q 会一直误判「还没登录」而跳过所有 e2e 探测。
  # [FIX 2026-12-16] 只扫日志尾部 512KB。原来每轮 grep 整个核心日志，
  #   日志涨到 5MB 轮转上限后，一天 2880 轮就是十几 GB 的读取量，
  #   白白吃掉 CPU 和页缓存，也会拖慢这一拍的响应。
  #   state 只在状态变化时打印、频率很低，尾部足以覆盖；
  #   万一没覆盖到（日志被刷屏），_live_st 为空，下面的 NeedsLogin 判断不成立，
  #   行为与原来一致，不会误跳过探测。
  _live_st=$(tail -c 524288 /data/local/tmp/ts-concord.log 2>/dev/null \
    | grep -oE 'state: [A-Za-z]+' | tail -1 | sed 's/state: //')
  if concord_running 2>/dev/null && [ "$_live_st" = "NeedsLogin" ]; then
    log "HEALTH: concord tailnet not logged in yet, skip e2e (not counted as failure)"
    FC=0; FC_OK=0
    return 0
  fi

  # [2026-12-15] 直连探针：100.64/10 已由核心 TUN 接管，无需 SOCKS5 中转。
  local http_code rc
  http_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time $E2E_TIMEOUT \
    -H @"$HEADER_FILE" "http://$TS_IP:$TS_PORT/health" 2>/dev/null)
  rc=$?

  # ---- 成功: 累计 FC_RESET_OK 次才复位(防抖动) ----
  if [ "$http_code" = "200" ]; then
    bypass_off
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

  # L1: 先分清「真没网」和「TUN 卡死」——现象一样，处置相反
  if ! net_online; then
    if phys_online; then
      log "HEALTH: L1 tun 不通但物理网卡正常 → 判为 TUN 卡死，重启核心"
      bypass_off
      restart_tailscaled
      FC=0; FC_OK=0
      return 0
    fi
    # 真断网：撤掉 TUN 默认路由，别让全机连接堆在核心里干等超时（16:38 ANR 的成因）
    log "HEALTH: L1 本机断网，开 bypass 等网络恢复"
    bypass_on
    return 0
  fi

  # 没到退避间隔 → 本轮不动作
  local delay; delay=$(backoff_delay $BIDX)
  if [ "$FC" -lt 2 ]; then
    log "HEALTH: fail x$FC, waiting for x$FC_RESET_OK before action (delay would be ${delay}s)"
    return 0
  fi

  # L2: 对端存活探针(直连 3000)
  peer_alive; local pr=$?
  # L3: 组网状态(核心自己认为 tailnet 通不通)
  local sr=0; tailnet_alive || sr=1

  # 判定矩阵:
  #   pr=0(对端活) + sr=0(组网好) → 只有 3100 挂 → 对端 MCP 服务问题, 本地不重启
  #   pr=0 + sr=1                  → 诡异: 组网判坏但 3000 通 → 重启核心试试
  #   pr!=0 + sr=0                 → 组网好但对端整机不可达 → 对端下线, 本地不重启
  #   pr!=0 + sr!=0                → 隧道真坏 → 重启核心
  #   pr=2                         → 无法判断(无curl) → 保守重启
  if [ "$pr" -eq 0 ] && [ "$sr" -eq 0 ]; then
    log "HEALTH: L2 peer alive(3000 ok) but 3100 fail -> peer MCP service issue, NOT restarting local"
    log "HEALTH: (this is the peer-side problem, local chain is healthy)"
    BIDX=0; clear_recovering
    return 0
  fi
  if [ "$pr" -eq 0 ] && [ "$sr" -ne 0 ]; then
    log "HEALTH: L3 tailnet state abnormal but peer reachable -> restart core"
    restart_tailscaled
  elif [ "$pr" -ne 0 ] && [ "$sr" -eq 0 ]; then
    log "HEALTH: L2 peer unreachable but tailnet running -> peer offline, NOT restarting local"
    BIDX=0; clear_recovering
    return 0
  else
    log "HEALTH: L3 tunnel broken -> restart core (delay ${delay}s)"
    restart_tailscaled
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
      # [FIX 2026-12-15] 原判据只认 cmdline 里的 "ts-mcp-service" 子串，
      #   导致同一脚本的改名副本（如 /data/local/tmp/test-svc.sh）互不认识：
      #   每个副本都判定对方是「PID 复用的假锁」，全部抢占成功，
      #   当天就是这样跑出 14 个并发实例把 CPU 烧满的。
      #   改为先用脚本自身真实路径比对，副本之间也能互斥。
      _self=$(readlink -f "$0" 2>/dev/null)
      [ -n "$_self" ] || _self=$0
      if [ -n "$_cmd" ]; then
        case "$_cmd" in
          *"$_self"*) : ;;
          *ts-mcp-service*) : ;;
          *)
            # [FIX 2026-12-15] 系统卡顿时 /proc/<pid>/cmdline 可能只读到残片，
            #   据此抢锁会造成双实例：实测 23:37:36 抢锁成功后 3239 仍在跑，
            #   两个主循环同时跑 stats/health_check，fork 速率冲到 1437/10s，
            #   紧接着整机卡死重启。proc_token 已能排除僵尸与 pid 复用（校验 starttime），
            #   这里不再用 cmdline 决定抢锁——宁可保守保留锁，也不要脑裂。
            log "lock holder pid=$LOCKPID cmdline unrecognized, keeping lock (avoid split-brain)" ;;
        esac
      fi
    fi
  fi
  if [ "$LOCK_ALIVE" -eq 1 ]; then
    log "another instance running (pid=$LOCKPID), exit"
    mark_attempt "SINGLETON_HELD"
    exit 0
  fi
  # 僵死锁/空锁/pid 被复用：保留目录，直接改写 pid（下面统一写+校验）。
  # [FIX 2026-12-19] 原来是 rm pid → rmdir → mkdir 三步，中间存在空窗：
  #   两个实例同时进 stale 分支时会双双 mkdir 成功，各自跑起主循环，
  #   并发 health_check 把核心重启成多份。实测 03:08 就这样并存了两个实例
  #   （日志里两条 singleton lock acquired 中间没有任何 stale lock）。
  #   目录不再删除，抢占只发生在 pid 文件上，用 rename 保证写入原子。
  log "stale lock (pid=${LOCKPID:-none}), taking over"
fi
# pid 写入用「临时文件 + rename」：echo > 会截断重写，两个实例同时写可能互相截断出半行。
_locktmp="$LOCKDIR/.pid.$$"
printf '%s\n' "$$" > "$_locktmp" 2>/dev/null
mv -f "$_locktmp" "$LOCKDIR/pid" 2>/dev/null || {
  rm -f "$_locktmp" 2>/dev/null
  log "lock pid write failed, exit"
  mark_fatal "FATAL:LOCK_PID_WRITE"; exit 0
}
# 二次校验：rename 之后只有最后写入者能读到自己的 pid
sleep 0.2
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
  # [FIX 2026-12-19] 原来在 trap 安装后又用一行 `trap 'log ...; exit 143' TERM INT`
  #   覆盖了本函数，导致清理逻辑是死代码：收到 TERM 时既不写 STOPPED 也不放锁，
  #   新实例只能走「stale lock」分支（日志里看不到 cleanup on signal 就是这个原因）。
  #   现在统一从这里退出，SIGNAL 日志也在这里打。
  log "SIGNAL: TERM/INT received, pid=$$, cleaning up"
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
  # [FIX 2026-12-24] 服务退出时核心也跟着停。
  #   原来这里明确「不主动杀 tailscaled/proxy」，结果 do_stop 只 kill 服务进程后
  #   FlClashCore 仍在跑、concord0 网卡还在、代理仍在工作 —— 用户点「关闭服务」
  #   看到的就是「没关掉」。复用 ts-concord-service.sh stop：它先撤路由再杀进程，
  #   不会出现「进程死了流量还进 TUN」的整机断网。
  #   注意：watchdog 已被 do_stop 先停掉，这里停核心不会触发「STOPPED→立刻拉起」。
  [ -x "$CONCORD_CTL" ] && sh "$CONCORD_CTL" stop >> "$LOG" 2>&1
  exit 0
}
trap '_cleanup' INT TERM
# HUP 通常是"重载"语义，守护进程不该因 HUP 退出；这里忽略。
trap '' HUP

# 版本号只维护 SERVICE_D_VER 一处，避免日志里出现过期版本
log "=== ts-mcp-service v$SERVICE_D_VER starting (graded health check) ==="
log "direct-probe:$TS_IP interval:${HEALTH_INTERVAL}s"
log "graded: L1=net L2=peer($PEER_ALIVE_PORT) L3=tailnet backoff=[$BACKOFF_STEPS]s"
vm_tune
rm -f "$BYPASS_FLAG" 2>/dev/null
# [FIX 2026-12-16] 清理上一轮遗留的后台任务标志。
#   后台子 shell 只有正常跑完才会执行 rm；服务要是被 kill -9、被 OOM 带走、
#   或者整机 panic 重启，标志就留在磁盘上，下次启动会永久跳过 ui_state
#   和统计刷新（表现为面板数据一直不动、也不报错）。启动时无条件清一次。
rm -f "$UI_FLAG" "$STATS_FLAG" 2>/dev/null
FC=0; FC_OK=0; BIDX=0
# P2-2: 开机等网络就绪，避免无网络时启动 tailscaled 卡死
wait_network
# P1-2: 基线必须在 wait_network 之后设置，避免开机慢网络误触发重启
LAST_NET=$(get_net_sig); log "net baseline: $LAST_NET"
# [FIX 2026-12-08] 服务曾无故消失（watchdog 报"已退出/僵尸"，无 OOM 记录）。
#   加信号/退出日志，下次能看出是被 TERM 还是自身退出。
# [FIX 2026-12-19] 这里原来又装了一个 TERM/INT trap，把上面的 _cleanup 顶掉了。
#   信号日志已并入 _cleanup，此处只保留 EXIT 用于记录退出码。
trap 'log "EXIT: pid=$$ code=$?"' EXIT
start_tailscaled
start_mihomo
# [2026-12-18] 恢复按应用排除的 ip rule：系统 ip rule 重启后会清空，
#   这里按 exclude-packages.conf 重建（无排除项时是空操作）。
sh /data/adb/modules/ts_mcp_gateway/config/proxy.sh apply-exclude >/dev/null 2>&1
EXCL_IFACE_LAST=$(cat /data/local/tmp/ts_concord_iface 2>/dev/null | head -1)
ui_state   # 启动即写一次，页面首开不必等 30s
setsid sh /data/adb/modules/ts_mcp_gateway/config/proxy.sh ts-netcheck-bg </dev/null >/dev/null 2>&1 &
# v6.0 动态间隔主循环: 故障态时按退避阶梯拉长睡眠, 不再每30s重启一次
while true; do
  # [2026-12-18] 网络切换后物理网卡表会变（wlan0 ↔ rmnet_dataX），
  #   排除规则指向的表失效，这里检测出口网卡变化后重建。
  _ex_if=$(cat /data/local/tmp/ts_concord_iface 2>/dev/null | head -1)
  if [ -n "$_ex_if" ] && [ "$_ex_if" != "$EXCL_IFACE_LAST" ]; then
    sh /data/adb/modules/ts_mcp_gateway/config/proxy.sh apply-exclude >/dev/null 2>&1
    EXCL_IFACE_LAST="$_ex_if"
  fi
  # 后台 sleep + wait：记录 pid 供 trap 唤醒用。
  #   前台 `sleep N` 会让 trap 最多延迟 N 秒才执行（实测 26-30s 才退出）。
  _hi=$(sync_iv HEALTH 30)
  # [FIX 2026-12-16] 健康检查间隔封顶 30s。
  #   sync.conf 里 HEALTH=180，一轮循环真要 3 分钟才探测一次：
  #   实测关掉 WiFi 后 80 秒内核心仍然绑着已断开的 wlan0、全机 DNS 全挂，
  #   等它反应过来内核看门狗早咬死了（panic 只需要几十秒）。
  #   探测本身都是本地操作（ps / ip / curl 127.0.0.1），正常时一轮不到 1 秒，
  #   30s 一次的代价可以忽略；统计类任务已经挪到后台，不再拖慢这一拍。
  [ "$_hi" -gt 30 ] && _hi=30
  # [v9.4] 分段睡眠：swappiness 巡检不能等满整轮——OPPO 的省内存策略在内存
  #   吃紧时会把它拉到 100，换页立刻变激进。这里按 30s 一段切开，每段结束
  #   巡检一次。（_hi 已在上面封顶 30，所以现在通常就是一段。）
  _left=$_hi
  while [ "$_left" -gt 0 ]; do
    _seg=30
    [ "$_left" -lt 30 ] && _seg=$_left
    sleep $_seg &
    LOOP_SLEEP_PID=$!
    wait $LOOP_SLEEP_PID 2>/dev/null
    LOOP_SLEEP_PID=
    _left=$((_left - _seg))
    vm_tune
  done
  # concord 卡死自愈：与当年 mihomo 同一症状——进程活着、转发还能跑，
  #   但 API 线程停摆，导致面板全挂、TUN 流量无人处理（表现为整机断网）。
  #   判据：9090 监听队列积压 且 API 不响应，立即重启核心。
  if concord_running 2>/dev/null; then
    _cq=$(ss -tln 2>/dev/null | awk '$1=="LISTEN" && $4 ~ /127\.0\.0\.1:9090$/ {print $2; exit}')
    case "$_cq" in ''|*[!0-9]*) _cq=0 ;; esac
    if [ "$_cq" -ge 5 ]; then
      _cc=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 3 \
            http://127.0.0.1:9090/version 2>/dev/null)
      if [ "$_cc" != "200" ]; then
        log "concord-guard: api=${_cc:-none} backlog=$_cq 判定卡死，重启 concord"
        sh "$CONCORD_CTL" restart >> "$LOG" 2>&1
        sh "$CC_CTL" status >/dev/null 2>&1
        log "concord-guard: 已重启"
      fi
    fi
  fi
  # 先查 mihomo 死活：它只用本地 ss+curl（毫秒级），若排在 health_check 后面，
  #   断网时 health_check 自身要逐个 curl 到超时，会把卡死检测拖到 90 秒以上。
  mihomo_guard
  health_check
  # [FIX 2026-12-16] 除 health_check 外全部放后台。
  #   实测这些函数（节点测延迟 curl -m 10、订阅拉取、检查更新、netcheck、
  #   ui_state 里的 proxy.sh + curl）叠加后把一轮循环拖到 4 分钟：
  #   01:00:42 起动、01:03:46 才轮了一圈，而关掉 WiFi 是在 01:01，
  #   中间两分多钟健康检查一次都没跑，绑错网卡/断网这类故障完全没机会纠正。
  #   它们只写自己的状态文件、不用返回值，后台跑不影响主循环判断；
  #   各自用标志文件保证同一时刻只有一批在跑，上一批没结束就跳过本轮。
  if [ ! -f "$UI_FLAG" ]; then
    : > "$UI_FLAG" 2>/dev/null
    ( ui_state; rm -f "$UI_FLAG" 2>/dev/null ) >/dev/null 2>&1 &
  fi
  if [ ! -f "$STATS_FLAG" ]; then
    : > "$STATS_FLAG" 2>/dev/null
    (
      # [FIX 2026-12-16] 快的放前面、慢的放后面。
      #   这一批是串行跑的，group_delay_stats 的 curl -m 10 会把后面全堵住，
      #   实测 tailnet_stats 排在其后，界面上的设备列表/子网路由要等好几分钟
      #   才刷新一次（外部看到的 ts_tailnet.json 一直不更新）。
      #   纯本地读写的先跑完，联网的留给末尾。
      tailnet_stats; req_stats; mem_stats; adb_wifi_status
      ts_api_cache
      adblock_stats; escaped_stats
      auto_update_check; group_delay_stats
      update_check_stats; sub_stats; netcheck_stats
      rm -f "$STATS_FLAG" 2>/dev/null
    ) >/dev/null 2>&1 &
  fi
  # 故障态(BIDX>0)且刚做过重启动作 → 按退避间隔多睡, 跳过若干常规周期
  if [ "$BIDX" -gt 0 ] && [ "$FC" -eq 0 ]; then
    local_extra=$(backoff_delay $BIDX)
    [ "$local_extra" -gt "$_hi" ] && sleep $((local_extra - _hi))
  fi
done
