#!/system/bin/sh
# ts-mcp-gateway: Concord 核心服务
# 用 FlClash 的 Concord 二进制（官方 linux-arm64 + 自带 glibc）在 Android 原生运行，
# 单进程提供 tailscale 组网(tsnet) + 代理 + TUN。

MOD=/data/adb/modules/ts_mcp_gateway
CD=$MOD/concord
CDH=$CD/home
CFG=$MOD/config/concord.yaml
LOADER=$CD/lib/ld-linux-aarch64.so.1
BIN=$CD/FlClashCore
ROUTE=$MOD/config/concord-route.sh
LOG=/data/local/tmp/ts-concord.log
PIDFILE=/data/local/tmp/ts_concord.pid
STATE=/data/local/tmp/ts_concord.status
# 核心实际绑定的出站网卡。服务层每 30s 的健康检查要据此判断「绑的那块还有没有网」，
#   不能去 grep 3MB 的核心日志（那样每轮扫全文件，反而加重负担）。
IFACE_F=/data/local/tmp/ts_concord_iface

# ---- 广告拦截规则集（concord 的 rule-providers）----
#   concord 只认 mrs / yaml / text 三种 rule-set 格式，且 path 必须在 HomeDir 内。
#   这里在启动前确规则文件存在：首次安装、用户清空、或下载失败时补一份，
#   避免核心启动时因为缺文件把整条 RULE-SET 静默丢掉（实测会静默忽略，不报错）。
ADBLOCK_DIR=$CDH/ruleset
adblock_sources() {
  # 从 config/concord.yaml 的 rule-providers 段里读出所有 url + path
  awk '
    /^rule-providers:/{inrp=1; next}
    inrp && /^[a-z-]+:/ && !/^rule-providers:/{inrp=0}
    inrp && /^[[:space:]]+[A-Za-z0-9_-]+:[[:space:]]*$/{name=$1; sub(/:$/,"",name)}
    inrp && /^[[:space:]]+url:/{u=$0; sub(/^[[:space:]]+url:[[:space:]]*/,"",u); gsub(/"/,"",u); url=u}
    inrp && /^[[:space:]]+path:/{p=$0; sub(/^[[:space:]]+path:[[:space:]]*/,"",p); gsub(/"/,"",p); path=p}
    inrp && /^[[:space:]]+path:/ && url!="" && path!=""{print name"|"url"|"path; url=""; path=""}
  ' "$CFG" 2>/dev/null
}
ensure_adblock_rules() {
  mkdir -p "$ADBLOCK_DIR" 2>/dev/null
  # 先把清单落到临时文件再读：管道会让循环体跑在子 shell 里，
  #   而且子 shell 的 stdin 是管道，curl 容易读到管道而不是 /dev/null。
  _al=/data/local/tmp/.adblock_list.$$
  adblock_sources > "$_al" 2>/dev/null
  while IFS='|' read -r _n _u _p; do
    [ -n "$_u" ] && [ -n "$_p" ] || continue
    _f=$CDH/${_p#./}
    [ -s "$_f" ] && continue
    mkdir -p "${_f%/*}" 2>/dev/null
    log "adblock: $_n 规则文件缺失，开始下载"
    curl -s -m 180 --retry 2 --retry-delay 2 < /dev/null -o "$_f.tmp" "$_u" 2>/dev/null
    _rc=$?
    if [ "$_rc" -eq 0 ] && [ -s "$_f.tmp" ]; then
      mv -f "$_f.tmp" "$_f"
      log "adblock: $_n 就绪（$(wc -l < "$_f" 2>/dev/null | tr -cd '0-9') 行）"
    else
      rm -f "$_f.tmp"
      # 不是错误：restart 时 TUN 正在拆，这一刻的 TLS 握手本来就可能失败；
      #   核心的 rule-provider 是 type:http，启动后会自己按 interval 补下来。
      #   所以这里只记 INFO，别让日志看起来像故障。
      log "adblock: $_n 预下载未完成（curl exit=$_rc），核心启动后会自行补齐"
    fi
  done < "$_al"
  rm -f "$_al" 2>/dev/null
}

# ---- 广告源 -> rule-providers 段生成 ----
# [2026-12-25] 源列表在 proxy/adblock-sources.conf（UI 里增删改），
#   这里每次启动按它重新生成 rule-providers 段，替换掉 config.yaml 里的旧段。
#   这样 UI 里加/删/改源不用手改模板，重启即生效。
ADBLOCK_SRC=$MOD/proxy/adblock-sources.conf

gen_adblock_block() {
  [ -f "$ADBLOCK_SRC" ] || return 1
  printf 'rule-providers:\n'
  while IFS='|' read -r _id _nm _u _bh _fm _iv _en _nt; do
    case "$_id" in ''|'#'*) continue ;; esac
    [ "${_en:-0}" = "1" ] || continue
    [ -n "$_u" ] || continue
    case "$_bh" in ipcidr) ;; *) _bh=domain ;; esac
    case "$_fm" in text|mrs) ;; *) _fm=yaml ;; esac
    case "$_iv" in ''|*[!0-9]*) _iv=86400 ;; esac
    [ "$_iv" -lt 300 ] && _iv=300
    printf '  %s:\n' "$_id"
    printf '    type: http\n'
    printf '    behavior: %s\n' "$_bh"
    printf '    format: %s\n' "$_fm"
    printf '    url: "%s"\n' "$_u"
    printf '    path: ./ruleset/%s.yaml\n' "$_id"
    printf '    interval: %s\n' "$_iv"
  done < "$ADBLOCK_SRC"
}

gen_adblock_rules() {
  [ -f "$ADBLOCK_SRC" ] || return 1
  while IFS='|' read -r _id _nm _u _bh _fm _iv _en _nt; do
    case "$_id" in ''|'#'*) continue ;; esac
    [ "${_en:-0}" = "1" ] || continue
    [ -n "$_u" ] || continue
    printf '  - RULE-SET,%s,REJECT\n' "$_id"
  done < "$ADBLOCK_SRC"
}

# 用户审核后「转正」的逃逸域名 → 放行规则（插在 RULE-SET 之前，优先级更高）
gen_escaped_allow() {
  _cf=$MOD/proxy/adblock/escaped-confirmed.list
  [ -f "$_cf" ] || return 1
  while IFS= read -r _d; do
    case "$_d" in ''|'#'*) continue ;; esac
    # 兼容旧数据：早期 escaped-sync 往这个文件里写的是 `DOMAIN-SUFFIX,x`，
    #   直接再拼前缀会得到 DOMAIN-SUFFIX,DOMAIN-SUFFIX,x（规则永不命中）。
    case "$_d" in DOMAIN-SUFFIX,*) _d=${_d#DOMAIN-SUFFIX,} ;; esac
    # 域名里不该有空白：有就跳过，否则会写出坏 YAML 把整段规则顶掉
    case "$_d" in *[[:space:]]*) continue ;; esac
    [ -n "$_d" ] || continue
    printf '  - DOMAIN-SUFFIX,%s,PROXY\n' "$_d"
  done < "$_cf"
}

apply_adblock_cfg() {
  _blk=$CDH/.adblock-block.$$
  _rul=$CDH/.adblock-rules.$$
  _alw=$CDH/.adblock-allow.$$
  gen_adblock_block > "$_blk" 2>/dev/null
  gen_adblock_rules > "$_rul" 2>/dev/null
  gen_escaped_allow > "$_alw" 2>/dev/null
  if [ ! -s "$_blk" ]; then
    rm -f "$_blk" "$_rul" "$_alw" 2>/dev/null
    return 0
  fi
  _new=$CDH/.cfg.ad.$$
  # 两处替换：rule-providers 段整体换掉；RULE-SET 行按标记区间换掉
  if awk -v blk="$_blk" -v rul="$_rul" -v alw="$_alw" '
    /^[[:space:]]*#[[:space:]]*>>>[[:space:]]*ADBLOCK_ALLOW/ {
      while ((getline l < alw) > 0) print l
      close(alw)
      inallow = 1
      next
    }
    inallow && /^[[:space:]]*#[[:space:]]*<<<[[:space:]]*ADBLOCK_ALLOW/ { inallow = 0; print; next }
    inallow { next }
    /^rule-providers:[[:space:]]*$/ {
      while ((getline l < blk) > 0) print l
      close(blk)
      skipping = 1
      next
    }
    skipping && /^[A-Za-z][A-Za-z0-9_-]*:/ { skipping = 0 }
    /^[[:space:]]*#[[:space:]]*>>>[[:space:]]*ADBLOCK_RULES/ {
      while ((getline l < rul) > 0) print l
      close(rul)
      inrules = 1
      next
    }
    inrules && /^[[:space:]]*#[[:space:]]*<<<[[:space:]]*ADBLOCK_RULES/ { inrules = 0; print; next }
    inrules { next }
    !skipping { print }
  ' "$CDH/config.yaml" > "$_new" 2>/dev/null && [ -s "$_new" ]; then
    mv -f "$_new" "$CDH/config.yaml"
    log "adblock: rule-providers 与 RULE-SET 已按源列表重新生成"
  else
    rm -f "$_new" 2>/dev/null
    log "WARN: adblock 配置生成失败，保留原配置"
  fi
  rm -f "$_blk" "$_rul" "$_alw" 2>/dev/null
}

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG"; }

# ---- 出站网卡自动检测（v1，2026-12-15）----
# 背景：核心自带 interface-name 与 mihomo 的 auto-detect 在 root TUN 场景会选错
#   接口（事故：选中只有 IPv6 的 rmnet_data4，全部连接卡 SYN-SENT 导致整机断网）。
#   这里改为启动时主动检测，把结果写回配置，切网时重启核心即自动跟随。
# 判定原则：WiFi 优先，其次第一个「有 IPv4 且真能出网」的移动数据口。
#   注意判据里没有 link 的 up 标志 —— rmnet 口可用时那个标志也可能是空的。
# ---- 出站网卡检测 ----
# [历史] v1 只看 `ip -o link | grep 'state UP'`，这个判据在移动数据口上完全失效。
#   实测（WiFi 关闭、移动数据可用时）：
#     wlan0        flags=<NO-CARRIER,...,UP>     无 IPv4（已关）
#     rmnet_data3  flags=<>                      有 10.88.52.30，且 ping 223.5.5.5 通
#     rmnet_data4  flags=<>                      有 10.94.45.82
#   rmnet 是点对点链路，内核报的 state/flags 跟"能不能出网"没有关系，
#   连 UP 位都没有也可能完全可用。于是检测永远失败 → 回退绑死配置里的 wlan0
#   → 核心绑到一块已关闭的网卡 → 每条连接报 "interface wlan0 not found"
#   → 全机 DNS 超时 → 内核态打满 → QCOM 看门狗 bite → 整机 panic 重启。
#   这就是"打游戏时来回切 WiFi/数据必卡死"的根因。
# [FIX 2026-12-16] 判据改为「有 IPv4 + 该网卡真能 ping 通」，不看任何 link 标志位。
#   探测目标用 223.5.5.5（阿里 DNS，国内可达、不用 DNS 解析），
#   每次 -I 指定网卡，确保走的是这块网卡而不是默认路由。
IFACE_PROBE_HOST=223.5.5.5
IFACE_PROBE_TIMEOUT=3

# $1=网卡  → 0=有 IPv4 且能出网
# 性能：ping 失败要等满超时，所以先用毫秒级的 IPv4 筛选挡掉没地址的网卡。
iface_usable() {
  ip -4 addr show "$1" 2>/dev/null | grep -q 'inet ' || return 1
  ping -c 1 -W "$IFACE_PROBE_TIMEOUT" -I "$1" "$IFACE_PROBE_HOST" >/dev/null 2>&1
}

# 开机/重启核心时 WiFi 往往还没拿到 IPv4（实测开机后 ~14s 才有地址）。
#   最多等 IFACE_WAIT 秒（默认 40）让某块物理网卡拿到地址。
#   WiFi 优先；WiFi 不可用才退到第一个能出网的移动数据口（卡1 卡2 都试）。
#
# 性能：分两阶段，避免 ping 超时被轮次放大。
#   阶段1 只看「有没有 IPv4」（毫秒级），空转等待网络就绪 ——
#     开机时没有地址，每轮只花一次 ip 调用，40 轮也就 40 秒。
#   阶段2 才做 ping 验证。若把 ping 放进轮询里，三张卡都有地址却都不通时
#     每轮要 3×3s，40 轮就是 360 秒，会把 start 卡死。
#   ping 最多重试 3 轮，覆盖「刚拿到地址但还没通」的瞬间。
detect_iface() {
  _tries=0
  _max=${IFACE_WAIT:-40}
  while :; do
    _cand=""
    for _i in wlan0 rmnet_data0 rmnet_data1 rmnet_data2 rmnet_data3 rmnet_data4; do
      ip -4 addr show "$_i" 2>/dev/null | grep -q 'inet ' && _cand="$_cand $_i"
    done
    [ -n "$_cand" ] && break
    [ "$_tries" -ge "$_max" ] && return 1
    _tries=$((_tries+1))
    sleep 1
  done
  # 阶段2：按候选顺序（WiFi 在前）验证真能出网，最多 3 轮
  _tries=0
  while [ "$_tries" -lt 3 ]; do
    for _i in $_cand; do
      if iface_usable "$_i"; then echo "$_i"; return 0; fi
    done
    _tries=$((_tries+1))
    [ "$_tries" -lt 3 ] && sleep 1
  done
  return 1
}

# 把检测结果写进配置；检测失败则保持原样（宁可不改，也不要写坏配置）
sync_iface_cfg() {
  _ni=$(detect_iface) || {
    _cur0=$(sed -n 's/^interface-name:[[:space:]]*//p' "$CFG" 2>/dev/null | head -1)
    log "WARN: iface detect failed, keep '${_cur0:-auto}'"
    # 检测失败时核心照样按配置值 bind，如实写下去，服务层才能发现它绑了坏网卡
    printf '%s\n' "${_cur0:-auto}" > "$IFACE_F" 2>/dev/null
    return 0
  }
  _cur=$(sed -n 's/^interface-name:[[:space:]]*//p' "$CFG" 2>/dev/null | head -1)
  printf '%s\n' "$_ni" > "$IFACE_F" 2>/dev/null
  if [ "$_cur" = "$_ni" ]; then
    log "iface: $_ni (unchanged)"
    return 0
  fi
  log "iface auto-switch: ${_cur:-auto} -> $_ni"
  if grep -q '^interface-name:' "$CFG" 2>/dev/null; then
    sed -i "s|^interface-name:.*|interface-name: $_ni|" "$CFG" 2>/dev/null
  else
    sed -i "1i interface-name: $_ni" "$CFG" 2>/dev/null
  fi
  return 0
}

# 核心日志是纯 append，长期运行会无限增长；超过 5MB 只保留最后 1MB。
STATE_F=/data/local/tmp/ts_concord_state
URL_F=/data/local/tmp/ts_concord_url
# 把 state 与登录链接抽出去单独存，避免日志轮转/清空后界面取不到
keep_key_lines() {
  [ -f "$LOG" ] || return 0
  # [FIX 2026-12-25] 限定 [Tailscale](TAILSCALE) 前缀：裸 `state: X` 会把
  #   `link state: interfaces.State{...}` 读成状态值 interfaces，写进
  #   ts_concord_state 后界面会显示成一个不存在的状态。
  _st=$(grep -oE '\[Tailscale\]\(TAILSCALE\) state: [A-Za-z]+' "$LOG" 2>/dev/null | tail -1)
  [ -n "$_st" ] && printf '%s\n' "${_st#state: }" > "$STATE_F" 2>/dev/null
  _u=$(grep -o 'https://login\.tailscale\.com/a/[a-z0-9]*' "$LOG" 2>/dev/null | tail -1)
  [ -n "$_u" ] && printf '%s\n' "$_u" > "$URL_F" 2>/dev/null
}

rotate_log() {
  [ -f "$LOG" ] || return 0
  keep_key_lines
  _sz=$(wc -c < "$LOG" 2>/dev/null | tr -cd '0-9')
  [ -z "$_sz" ] && return 0
  [ "$_sz" -lt 5242880 ] && return 0
  tail -c 1048576 "$LOG" > "$LOG.tmp.$$" 2>/dev/null && mv -f "$LOG.tmp.$$" "$LOG" 2>/dev/null
  log "log rotated (was ${_sz}B, kept last 1MB)"
}

# 进程名是 ld-linux-aarch64.so.1（loader），不能用 pidof FlClashCore 抓，
# 必须按命令行匹配，否则 stop 会空转、残留多实例抢端口。
concord_pids() {
  ps -A -o pid,args 2>/dev/null | grep -F "FlClashCore run" | grep -v grep | awk '{print $1}'
}

start() {
  # [FIX 2026-12-25] 启动互斥：服务层 watchdog 与手动 restart 可能并发，
  #   两个 start 都看到「没有进程」就会各起一个核心（实测出现过 pids=31171,31257，
  #   两个进程抢同一张 concord0 与同一端口）。锁超过 90s 视为残留，清掉重试。
  _slk=/data/local/tmp/.ts_concord_starting
  if [ -d "$_slk" ]; then
    _st=$(stat -c %Y "$_slk" 2>/dev/null | tr -cd '0-9')
    _nw=$(date +%s)
    if [ -n "$_st" ] && [ $((_nw - _st)) -gt 90 ]; then rm -rf "$_slk" 2>/dev/null; fi
  fi
  if ! mkdir "$_slk" 2>/dev/null; then
    log "start skipped: 另一个启动正在进行"
    return 0
  fi
  _start_impl
  _src=$?
  rmdir "$_slk" 2>/dev/null || rm -rf "$_slk" 2>/dev/null
  return $_src
}

_start_impl() {
  if [ -n "$(concord_pids)" ]; then
    log "already running: $(concord_pids | tr '\n' ' ')"
    return 0
  fi
  [ -x "$BIN" ] || { log "ERROR: $BIN missing"; return 1; }
  [ -x "$LOADER" ] || { log "ERROR: loader missing"; return 1; }
  mkdir -p "$CDH"
  # 配置以模块 config/concord.yaml 为准，启动时同步到 home
  # 每次启动先重新检测出站网卡，避免沿用上次网络环境写死的接口
  sync_iface_cfg
  cp -f "$CFG" "$CDH/config.yaml" 2>/dev/null || { log "ERROR: config copy failed"; return 1; }

  # 按 UI 里维护的源列表重新生成 rule-providers 段（覆盖模板里的静态段）
  apply_adblock_cfg

  # 规则集文件必须在核心启动前就位：concord 对缺失的 rule-provider 是静默跳过，
  #   不报错也不进 /rules，排查时很容易误判成「规则写了但没生效」。
  ensure_adblock_rules

  # 把界面里维护的自定义规则(custom.list)注入 concord 配置，插在 MATCH 之前，
  # 否则用户在网页上加的规则对 concord 不生效。
  _uf=$MOD/proxy/rules/custom.list
  if [ -s "$_uf" ]; then
    _tmp=$CDH/.cfg.$$
    if awk -v uf="$_uf" '
      BEGIN { n = 0; while ((getline l < uf) > 0) {
                sub(/[\r\n]+$/, "", l)
                if (l ~ /^[ \t]*$/ || l ~ /^[ \t]*#/) continue
                rules[++n] = l
              }
              close(uf) }
      /^[[:space:]]*-[[:space:]]*MATCH,/ && !done {
        for (i = 1; i <= n; i++) print "  - " rules[i]
        done = 1
      }
      { print }
    ' "$CDH/config.yaml" > "$_tmp" 2>/dev/null && [ -s "$_tmp" ]; then
      mv -f "$_tmp" "$CDH/config.yaml"
      log "injected $(grep -c . "$_uf") user rule(s)"
    else
      rm -f "$_tmp"
      log "WARN: user rules inject failed"
    fi
  fi

  rotate_log
  keep_key_lines
  # 核心重启后组网状态会变，清掉 60s 节流标记让界面尽快拿到新状态
  rm -f /data/local/tmp/ts_tailnet_ts /data/local/tmp/ts_concord_state 2>/dev/null
  log "starting concord (tun=concord0)"
  cd "$CD" || return 1
  # [2026-12-15] 开启内存看门狗，先用 report-only：只记内存压力，不主动断连接。
  #   背景：core 常驻 RSS 会涨到 500MB+，之前没有任何上限约束。
  #   观察一段时间后再决定是否设 --memory-limit 真正干预。
  setsid "$LOADER" --library-path "$CD/lib" "$BIN" run \
    -c "$CDH/config.yaml" -d "$CDH" \
    --memory-watchdog --memory-report-only >> "$LOG" 2>&1 &
  echo $! > "$PIDFILE"

  # 等 TUN 接口出现（最多 20s）
  # [FIX 2026-12-25] tun.enable=false 时不该等网卡。
  #   这是界面上的「虚拟网卡」开关：关掉之后核心只提供 7890 端口代理，
  #   根本不创建 concord0。原来无论开关都等 20 秒，失败就 return 1 ——
  #   表现是：进程明明活着、代理端口也通，但服务日志每轮报
  #   "concord start failed"，状态文件停在 STOPPED，界面上看着像没启动。
  _tun_en=$(awk '
    /^tun:[[:space:]]*$/ { intun = 1; next }
    intun && /^[A-Za-z][A-Za-z0-9_-]*:/ { intun = 0 }
    intun && /^[[:space:]]+enable:/ { print ($2 == "true" ? "1" : "0"); exit }
  ' "$CDH/config.yaml" 2>/dev/null)
  [ -z "$_tun_en" ] && _tun_en=1
  if [ "$_tun_en" = "1" ]; then
    _i=0
    while [ "$_i" -lt 20 ]; do
      if ip -o link show concord0 >/dev/null 2>&1; then
        log "tun up after ${_i}s"
        break
      fi
      sleep 1; _i=$((_i + 1))
    done
    if ! ip -o link show concord0 >/dev/null 2>&1; then
      log "ERROR: tun did not come up in 20s (tun.enable=true)"
      echo "FAILED" > "$STATE"
      return 1
    fi
    sh "$ROUTE" up
    log "routes applied"
  else
    log "tun disabled in config, skip device wait"
  fi
  echo "RUNNING" > "$STATE"
  return 0
}

stop() {
  sh "$ROUTE" down 2>/dev/null
  # 先撤路由再杀进程：否则进程一死，流量进 TUN 无人处理，整机断网
  for p in $(concord_pids); do kill -TERM "$p" 2>/dev/null; done
  _i=0
  while [ $_i -lt 10 ] && [ -n "$(concord_pids)" ]; do sleep 1; _i=$((_i + 1)); done
  for p in $(concord_pids); do kill -KILL "$p" 2>/dev/null; done
  rm -f "$PIDFILE"
  echo "STOPPED" > "$STATE"
  log "stopped"
}

status() {
  _pids=$(concord_pids)
  if [ -z "$_pids" ]; then echo "STOPPED"; return 1; fi
  _tun=no; ip -o link show concord0 >/dev/null 2>&1 && _tun=yes
  _api=no; curl -s -m 3 -o /dev/null http://127.0.0.1:9090/version 2>/dev/null && _api=yes
  echo "RUNNING pids=$(echo $_pids | tr ' ' ',') tun=$_tun api=$_api"
  return 0
}

case "$1" in
  start)  start ;;
  stop)   stop ;;
  restart) stop; sleep 1; start ;;
  status) status ;;
  *) echo "usage: $0 start|stop|restart|status"; exit 1 ;;
esac
