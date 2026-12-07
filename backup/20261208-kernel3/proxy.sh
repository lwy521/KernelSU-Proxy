#!/system/bin/sh
# proxy.sh — mihomo 代理管理（Tailscale 直连 + 订阅节点）
# 用法：
#   sh proxy.sh status
#   sh proxy.sh mode tailscale|global
#   sh proxy.sh sub <订阅URL>
#   sh proxy.sh update
#   sh proxy.sh generate
#   sh proxy.sh restart
set -u
M=/data/adb/modules/ts_mcp_gateway
PD=$M/proxy
MH=$M/mihomo
CFG=$MH/config.yaml
MODE_FILE=$PD/mode.conf
URL_FILE=$PD/subscription.url
SUB=$PD/sub.yaml
LOG=/data/local/tmp/ts-mcp-proxy.log
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "$LOG"; echo "$1"; }

get_mode() {
  m=$(sed -n 's/^mode:[[:space:]]*//p' "$MODE_FILE" 2>/dev/null | head -1 | tr -d ' \r')
  case "$m" in rule|global|direct|tailscale) echo "$m" ;; *) echo rule ;; esac
}
get_url() { [ -f "$URL_FILE" ] && head -1 "$URL_FILE" 2>/dev/null | tr -d '\r' || true; }
MIXEDPORT_FILE=$PD/mixed-port.conf
get_mixed_port() {
  _mp=7891
  [ -f "$MIXEDPORT_FILE" ] && _mp=$(cat "$MIXEDPORT_FILE" 2>/dev/null | tr -cd '0-9')
  [ -z "$_mp" ] && _mp=7891
  echo "$_mp"
}
AUTO_CONF=$PD/autoupdate.conf
get_auto() {
  _e=0; _i=21600; _l=0
  if [ -f "$AUTO_CONF" ]; then
    _e=$(sed -n 's/^ENABLED=//p' "$AUTO_CONF" 2>/dev/null | head -1 | tr -cd '0-9'); [ -z "$_e" ] && _e=0
    _i=$(sed -n 's/^INTERVAL=//p' "$AUTO_CONF" 2>/dev/null | head -1 | tr -cd '0-9'); [ -z "$_i" ] && _i=21600
    _l=$(sed -n 's/^LAST=//p' "$AUTO_CONF" 2>/dev/null | head -1 | tr -cd '0-9'); [ -z "$_l" ] && _l=0
  fi
  # 旧版本存的是毫秒，>86400 视为毫秒并迁移为秒
  if [ "$_i" -gt 86400 ]; then _i=$((_i / 1000)); fi
  [ "$_i" -lt 60 ] && _i=60
  echo "$_e $_i $_l"
}

TUNOPTS_FILE=$PD/tunopts.conf
get_tunopt() {
  _k=$1; _d=$2
  _v=""
  [ -f "$TUNOPTS_FILE" ] && _v=$(sed -n "s/^$_k=//p" "$TUNOPTS_FILE" 2>/dev/null | head -1 | tr -d ' \r')
  [ -z "$_v" ] && _v=$_d
  echo "$_v"
}

fetch_sub() {
  u=$(get_url)
  [ -n "$u" ] || { log "no subscription url"; return 1; }
  mkdir -p "$PD"
  curl -sL --max-time 90 -A "clash.meta" "$u" -o "$SUB.tmp" 2>/dev/null || { log "download failed"; rm -f "$SUB.tmp"; return 1; }
  # 兼容 base64 订阅
  if ! grep -qE "^proxies:|^proxy-providers:" "$SUB.tmp" 2>/dev/null; then
    if base64 -d "$SUB.tmp" 2>/dev/null | grep -qE "^proxies:|^proxy-providers:"; then
      base64 -d "$SUB.tmp" > "$SUB.decoded" 2>/dev/null && mv -f "$SUB.decoded" "$SUB.tmp"
    fi
  fi
  if ! grep -qE "^proxies:|^proxy-providers:" "$SUB.tmp" 2>/dev/null; then
    log "sub invalid (not clash yaml)"
    rm -f "$SUB.tmp"
    return 1
  fi
  mv -f "$SUB.tmp" "$SUB"
  date '+%Y-%m-%d %H:%M:%S' > "$PD/last-update"
  log "subscription updated ($(count_nodes) nodes)"
  return 0
}

drop_fake() { grep -vE "剩余流量|套餐|到期|官网|订阅|公告|重置|流量"; }
count_nodes() {
  nodes_list | drop_fake | wc -l | tr -d ' '
}

nodes_list() {
  # 只认行首 `- { name: ...`，避免误抓 servername / sni 等字段
  [ -s "$SUB" ] || return 0
  _t=/data/local/tmp/.nodes.$$
  sed -n '/^proxies:/,/^[a-zA-Z]/p' "$SUB" 2>/dev/null > "$_t"
  sed -n "s/^[[:space:]]*-[[:space:]]*{[[:space:]]*name:[[:space:]]*//p" "$_t" \
    | sed "s/,[[:space:]]*[A-Za-z0-9_-]*:.*$//" \
    | sed "s/^'//; s/'[[:space:]]*$//; s/[[:space:]]*$//"
  rm -f "$_t" 2>/dev/null
}

# 提取订阅 rules，把未知策略名（机场自己的组）统一映射到 PROXY
sub_rules() {
  [ -s "$SUB" ] || return 0
  sed -n '/^rules:/,/^[a-zA-Z]/p' "$SUB" 2>/dev/null \
    | grep -E "^[[:space:]]*- " \
    | sed "s/^[[:space:]]*- //; s/'//g" \
    | awk -F',' 'BEGIN{OFS=","} NF>=3 {
        if($1=="GEOIP" || $1=="GEOSITE" || $1=="MATCH") next
        p=$3
        if(p!="DIRECT" && p!="REJECT" && p!="PROXY" && p!="PASS" && p!="REJECT-DROP") $3="PROXY"
        print "  - "$0
      }' \
    | awk 'NR<=600'
}

gen_config() {
  mode=$(get_mode)
  has_sub=0
  [ -s "$SUB" ] && has_sub=1
  has_geo=0
  [ -s "$MH/geoip.metadb" ] && has_geo=1
  _stack=$(get_tunopt STACK gvisor)
  _ipv6=$(get_tunopt IPV6 0)
  _hijack=$(get_tunopt DNSHIJACK 1)
  _lan=$(get_tunopt LAN 0)
  _testto=$(get_tunopt TESTTIMEOUT 8000)
  _vpn=$(get_tunopt VPN 1)
  _tun=$(get_tunopt TUN 1)
  mkdir -p "$MH/providers" "$PD"
  {
    echo "mixed-port: $(get_mixed_port)"
    if [ "$_lan" = "1" ]; then
      echo "allow-lan: true"
      echo "bind-address: '*'"
    else
      echo "allow-lan: false"
    fi
    echo "mode: rule"
    echo "log-level: info"
    if [ "$_ipv6" = "1" ]; then
      echo "ipv6: true"
    else
      echo "ipv6: false"
    fi
    echo "external-controller: 127.0.0.1:9090"
    echo "secret: \"\""
    if [ "$mode" = "tailscale" ]; then
      # 独立 Tailscale 模式：只接管 100.64.0.0/10，系统其它流量不碰
      echo "tun:"
      echo "  enable: true"
      echo "  stack: $_stack"
      echo "  device: mihomo0"
      echo "  auto-route: true"
      echo "  auto-detect-interface: true"
      echo "  route-address:"
      echo "    - 100.64.0.0/10"
      echo "    - fd7a:115c:a1e0::/48"
    else
      _tun_en=0
      [ "$_tun" = "1" ] && _tun_en=1
      [ "$_vpn" = "1" ] && _tun_en=1
      echo "tun:"
      echo "  enable: $([ "$_tun_en" = "1" ] && echo true || echo false)"
      echo "  stack: $_stack"
      echo "  device: mihomo0"
      echo "  auto-route: true"
      echo "  auto-detect-interface: true"
      if [ "$_hijack" = "1" ]; then
        echo "  dns-hijack:"
        echo "    - any:53"
      fi
      echo "  route-exclude-address:"
      echo "    - 192.168.0.0/16"
      echo "    - 10.0.0.0/8"
      echo "    - 172.16.0.0/12"
      echo "    - 127.0.0.0/8"
      echo "dns:"
      echo "  enable: true"
      echo "  enhanced-mode: fake-ip"
      echo "  fake-ip-range: 198.18.0.1/16"
      echo "  fallback-filter:"
      echo "    geoip: false"
      echo "  nameserver:"
      echo "    - 223.5.5.5"
      echo "    - 119.29.29.29"
      echo "  fallback:"
      echo "    - https://1.1.1.1/dns-query"
      # 应用自己解析 DNS（Android netd），只能从 TLS SNI / HTTP Host 恢复域名
      echo "sniffer:"
      echo "  enable: true"
      echo "  force-dns-mapping: true"
      echo "  parse-pure-ip: true"
      echo "  override-destination: true"
      echo "  sniff:"
      echo "    HTTP:"
      echo "      ports: [80, 8080]"
      echo "    TLS:"
      echo "      ports: [443, 8443]"
    fi
    echo "proxies:"
    echo "  - name: TS-SOCKS"
    echo "    type: socks5"
    echo "    server: 127.0.0.1"
    echo "    port: 1080"
    echo "    udp: false"
    if [ "$has_sub" = 1 ]; then
      cp -f "$SUB" "$MH/providers/sub.yaml" 2>/dev/null
      echo "proxy-providers:"
      echo "  sub:"
      echo "    type: file"
      echo "    path: ./providers/sub.yaml"
      echo "    health-check:"
      echo "      enable: true"
      echo "      url: http://cp.cloudflare.com/generate_204"
      echo "      interval: 300"
      echo "      timeout: $((_testto / 1000))"
      echo "proxy-groups:"
      echo "  - name: PROXY"
      echo "    type: url-test"
      echo "    use:"
      echo "      - sub"
      echo "    exclude-filter: \"剩余流量|套餐|到期|官网|订阅|公告|重置|流量\""
      echo "    url: http://cp.cloudflare.com/generate_204"
      echo "    interval: 300"
      echo "    timeout: $((_testto / 1000))"
    fi
    if [ -f "$MH/adblock/reject.txt" ] && [ -f "$MH/adblock/BanAD.list" ]; then
      echo "rule-providers:"
      echo "  adblock-domain:"
      echo "    type: file"
      echo "    behavior: domain"
      echo "    path: ./adblock/reject.txt"
      echo "  adblock-classical:"
      echo "    type: file"
      echo "    behavior: classical"
      echo "    path: ./adblock/BanAD.list"
      if [ -f "$MH/adblock/app-ad.list" ]; then
        echo "  app-ad:"
        echo "    type: file"
        echo "    behavior: classical"
        echo "    path: ./adblock/app-ad.list"
      fi
      if [ -s "$MH/adblock/escaped-confirmed.list" ]; then
        echo "  escaped-confirmed:"
        echo "    type: file"
        echo "    behavior: classical"
        echo "    path: ./adblock/escaped-confirmed.list"
      fi
    fi
    echo "rules:"
    if [ -f "$MH/adblock/reject.txt" ] && [ -f "$MH/adblock/BanAD.list" ]; then
      echo "  - RULE-SET,adblock-domain,REJECT"
      echo "  - RULE-SET,adblock-classical,REJECT"
      [ -f "$MH/adblock/app-ad.list" ] && echo "  - RULE-SET,app-ad,REJECT"
      [ -s "$MH/adblock/escaped-confirmed.list" ] && echo "  - RULE-SET,escaped-confirmed,REJECT"
    fi
    echo "  - IP-CIDR,100.64.0.0/10,TS-SOCKS,no-resolve"
    echo "  - IP-CIDR6,fd7a:115c:a1e0::/48,TS-SOCKS,no-resolve"
    echo "  - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve"
    echo "  - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve"
    echo "  - IP-CIDR,172.16.0.0/12,DIRECT,no-resolve"
    echo "  - IP-CIDR,127.0.0.0/8,DIRECT,no-resolve"
    case "$mode" in
      tailscale)
        echo "  - MATCH,DIRECT"
        ;;
      direct)
        echo "  - MATCH,DIRECT"
        ;;
      global)
        # 全局：除本地/100.x 外全部走订阅节点
        echo "  - MATCH,PROXY"
        ;;
      *)
        # 规则：GEOSITE 分类（本地 geosite.dat）+ 订阅规则 + 国内直连
        if [ -f "$MH/geosite.dat" ]; then
          echo "  - GEOSITE,category-ads-all,REJECT"
          echo "  - GEOSITE,google,PROXY"
          echo "  - GEOSITE,youtube,PROXY"
          echo "  - GEOSITE,telegram,PROXY"
          echo "  - GEOSITE,openai,PROXY"
          echo "  - GEOSITE,netflix,PROXY"
          echo "  - GEOSITE,disney,PROXY"
          echo "  - GEOSITE,twitter,PROXY"
          echo "  - GEOSITE,github,PROXY"
          echo "  - GEOSITE,geolocation-!cn,PROXY"
        fi
        if [ "$has_sub" = 1 ]; then
          sub_rules
        fi
        if [ "$has_geo" = 1 ]; then
          echo "  - GEOIP,CN,DIRECT"
        else
          echo "  - DOMAIN-SUFFIX,cn,DIRECT"
          echo "  - DOMAIN-SUFFIX,com.cn,DIRECT"
        fi
        echo "  - DOMAIN-SUFFIX,github.com,PROXY"
        echo "  - MATCH,PROXY"
        ;;
    esac
  } > "$CFG.tmp"
  mv -f "$CFG.tmp" "$CFG" || { log "FATAL: cannot write $CFG"; return 1; }
  log "config generated (mode=$mode, sub=$has_sub)"
  return 0
}

mihomo_running() { [ -d /sys/class/net/mihomo0 ]; }

stop_mihomo() {
  for p in $(ps -A -o PID,ARGS 2>/dev/null | grep -E '(^|[ /])mihomo( |$)' | grep -v grep | awk '{print $1}'); do
    [ "$p" = "$$" ] && continue
    kill -TERM "$p" 2>/dev/null
  done
  i=0
  while [ $i -lt 10 ]; do
    mihomo_running || return 0
    i=$((i+1)); sleep 1
  done
  return 0
}

start_mihomo() {
  [ -x "$MH/mihomo" ] || { log "FATAL: mihomo missing"; return 1; }
  mihomo_running && return 0
  setsid -- "$MH/mihomo" -d "$MH" -f "$CFG" >> "$MH/mihomo.log" 2>&1 < /dev/null &
  i=0
  while [ $i -lt 20 ]; do
    if mihomo_running; then
      log "mihomo ready after ${i}s"
      return 0
    fi
    i=$((i+1)); sleep 1
  done
  log "WARN: mihomo0 not present after 20s"
  return 1
}

restart_mihomo() {
  log "restarting mihomo (mode=$(get_mode))"
  stop_mihomo
  gen_config
  start_mihomo
  return $?
}

cmd_status() {
  mode=$(get_mode)
  sub=0; [ -s "$SUB" ] && sub=1
  nodes=0; [ "$sub" = 1 ] && nodes=$(count_nodes)
  upd=''; [ -f "$PD/last-update" ] && upd=$(cat "$PD/last-update" 2>/dev/null)
  up=0; mihomo_running && up=1
  dis=0; [ -e "$MH/disabled" ] && dis=1
  geox=0; [ -s "$MH/geoip.metadb" ] && geox=1
  # 代理规则数量（排除广告 RULE-SET 引用）
  _rc=0
  if [ -f "$MH/config.yaml" ]; then
    _rc=$(grep "^  - " "$MH/config.yaml" 2>/dev/null | grep -cvE "RULE-SET,(adblock-domain|adblock-classical|app-ad|escaped-confirmed)")
    [ -z "$_rc" ] && _rc=0
  fi
  printf 'MODE=%s\nSUB=%s\nNODES=%s\nUP=%s\nDISABLED=%s\nURL=%s\nUPDATED=%s\nGEOX=%s\nRULECOUNT=%s\nMIXEDPORT=%s\nTUNSTACK=%s\nTUNIPV6=%s\nTUNDNS=%s\nTUNLAN=%s\nTUNTEST=%s\nTUNTLS=%s\nTUNSYS=%s\nTUNVPN=%s\nTUNTUN=%s\nAUTO=%s\nAUTOINT=%s\nAUTOLAST=%s\nKERNELVER=%s\n' \
    "$mode" "$sub" "$nodes" "$up" "$dis" "$(get_url)" "$upd" "$geox" "$_rc" "$(get_mixed_port)" "$(get_tunopt STACK gvisor)" "$(get_tunopt IPV6 0)" "$(get_tunopt DNSHIJACK 1)" "$(get_tunopt LAN 0)" "$(get_tunopt TESTTIMEOUT 8000)" "$(get_tunopt TLSVERIFY 1)" "$(get_tunopt SYSPROXY 0)" "$(get_tunopt VPN 1)" "$(get_tunopt TUN 1)" "$(get_auto | awk '{print $1}')" "$(get_auto | awk '{print $2}')" "$(get_auto | awk '{print $3}')" "$(kernel_cur)"
}

cmd_nodes() {
  nodes_list | drop_fake
}

cmd_escaped_sync() {
  _l=$MH/adblock/escaped.list
  _c=$MH/adblock/escaped-confirmed.list
  if [ ! -s "$_l" ]; then
    echo "__NO_PENDING__"
    return 0
  fi
  mkdir -p "$MH/adblock" 2>/dev/null
  touch "$_c" 2>/dev/null
  _n=0
  while IFS= read -r _d; do
    [ -z "$_d" ] && continue
    grep -qxF "DOMAIN-SUFFIX,$_d" "$_c" 2>/dev/null && continue
    echo "DOMAIN-SUFFIX,$_d" >> "$_c"
    _n=$((_n + 1))
  done < "$_l"
  : > "$_l" 2>/dev/null
  log "escaped synced: $_n domain(s)"
  gen_config
  restart_mihomo
  echo "__SYNCED_${_n}__"
  return 0
}

# ---- v7.2: mihomo 内核版本检查/更新 ----
kernel_cur() {
  "$MH/mihomo" -v 2>/dev/null | sed -n 's/^Mihomo Meta \(v[0-9.]*\).*/\1/p' | head -1
}
kernel_latest() {
  _px="http://127.0.0.1:$(get_mixed_port)"
  # GitHub API 被墙，用 releases/latest 的 302 Location 拿 tag
  curl -sI -m 25 -x "$_px" https://github.com/MetaCubeX/mihomo/releases/latest 2>/dev/null \
    | sed -n 's/.*[Ll]ocation: .*\/tag\/\([^[:space:]]*\).*/\1/p' | head -1
}
cmd_kernel_check() {
  _cur=$(kernel_cur)
  [ -n "$_cur" ] || { echo "__KERNEL_NOCUR__"; return 1; }
  _tag=$(kernel_latest)
  if [ -z "$_tag" ]; then
    echo "__KERNEL_NETFAIL__"
    return 1
  fi
  if [ "$_tag" = "$_cur" ]; then
    echo "LATEST $_cur"
  else
    echo "NEW $_tag $_cur"
  fi
}
cmd_kernel_update() {
  _tag=$(kernel_latest)
  [ -n "$_tag" ] || { echo "__KERNEL_NETFAIL__"; return 1; }
  _px="http://127.0.0.1:$(get_mixed_port)"
  _tmp=$MH/.mihomo.new
  _bdir=$MH/backup
  _name="mihomo-android-arm64-v8-$_tag.gz"
  _gh="https://github.com/MetaCubeX/mihomo/releases/download/$_tag"
  log "kernel update: downloading $_tag (multi-source)"
  _ok=0
  for _base in "$_gh" "https://ghfast.top/$_gh" "https://ghproxy.net/$_gh"; do
    rm -f "$_tmp.gz" "$_tmp" 2>/dev/null
    if curl -sL -m 300 -x "$_px" "$_base/$_name" -o "$_tmp.gz" 2>/dev/null && [ -s "$_tmp.gz" ]; then
      if gunzip -c "$_tmp.gz" > "$_tmp" 2>/dev/null && [ -s "$_tmp" ]; then
        _ok=1
        log "kernel downloaded from $_base"
        break
      fi
    fi
  done
  if [ "$_ok" -ne 1 ]; then
    rm -f "$_tmp.gz" "$_tmp" 2>/dev/null
    echo "__KERNEL_DLFAIL__"
    return 1
  fi
  chmod 755 "$_tmp"
  _v=$("$_tmp" -v 2>/dev/null | sed -n 's/^Mihomo Meta \(v[0-9.]*\).*/\1/p' | head -1)
  if [ -z "$_v" ]; then
    rm -f "$_tmp.gz" "$_tmp" 2>/dev/null
    echo "__KERNEL_BAD__"
    return 1
  fi
  # 备份旧内核（保留 7 天）
  mkdir -p "$_bdir" 2>/dev/null
  _oldv=$(kernel_cur)
  [ -n "$_oldv" ] || _oldv=unknown
  cp -f "$MH/mihomo" "$_bdir/mihomo-$_oldv-$(date +%s)" 2>/dev/null
  mv -f "$_tmp" "$MH/mihomo" 2>/dev/null || { rm -f "$_tmp.gz"; echo "__KERNEL_BAD__"; return 1; }
  rm -f "$_tmp.gz" 2>/dev/null
  # 重启并验证（以代理端口监听为准，tun 关闭时也能判断）
  gen_config
  restart_mihomo >/dev/null 2>&1
  _up=0
  for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    if ss -ltn 2>/dev/null | grep -q ":$(get_mixed_port) "; then _up=1; break; fi
    sleep 1
  done
  if [ "$_up" -ne 1 ]; then
    log "kernel $_v failed to start, rolling back"
    _last=$(ls -t "$_bdir"/mihomo-* 2>/dev/null | head -1)
    if [ -n "$_last" ]; then
      cp -f "$_last" "$MH/mihomo" 2>/dev/null
      restart_mihomo >/dev/null 2>&1
    fi
    echo "__KERNEL_ROLLBACK__"
    return 1
  fi
  log "kernel updated to $_v ok"
  # 清理 7 天前的旧内核备份
  find "$_bdir" -maxdepth 1 -name 'mihomo-*' -mtime +7 -delete 2>/dev/null
  echo "__KERNEL_OK__ $_v"
  return 0
}
cmd_kernel_update_bg() {
  ( setsid sh "$0" kernel-update > /data/local/tmp/ts_kernel_update.log 2>&1 ) &
  echo started
}

cmd_autoupdate() {
  _v=${2:-}
  case "$_v" in
    on|1) _e=1 ;;
    off|0) _e=0 ;;
    *) echo "__AUTO_BAD__"; return 1 ;;
  esac
  mkdir -p "$PD" 2>/dev/null
  _cur=$(get_auto); _iv=$(echo "$_cur" | awk '{print $2}')
  [ -z "$_iv" ] && _iv=21600000
  printf 'ENABLED=%s\nINTERVAL=%s\n' "$_e" "$_iv" > "$AUTO_CONF" 2>/dev/null
  log "auto-update -> $_e (interval ${_iv}ms)"
  echo "__AUTO_OK__"
}

cmd_set_interval() {
  _sec=${2:-}
  case "$_sec" in ''|*[!0-9]*) echo "__INTERVAL_BAD__"; return 1 ;; esac
  [ "$_sec" -lt 60 ] && _sec=60
  [ "$_sec" -gt 86400 ] && _sec=86400
  mkdir -p "$PD" 2>/dev/null
  _cur=$(get_auto); _en=$(echo "$_cur" | awk '{print $1}')
  [ -z "$_en" ] && _en=0
  _last=$(echo "$_cur" | awk '{print $3}'); [ -z "$_last" ] && _last=0
  printf 'ENABLED=%s\nINTERVAL=%s\nLAST=%s\n' "$_en" "$_sec" "$_last" > "$AUTO_CONF" 2>/dev/null
  log "auto-update interval -> ${_sec}s"
  echo "__INTERVAL_OK__"
}

cmd_set_tun() {
  _st=${2:-}; _v6=${3:-0}; _hj=${4:-1}
  _lan=${5:-0}; _tt=${6:-8000}; _tls=${7:-1}; _sys=${8:-0}; _vpn=${9:-1}; _tun=${10:-1}
  case "$_st" in gvisor|system|mixed|mips) ;; *) echo "__TUN_BAD__"; return 1 ;; esac
  case "$_v6" in 0|1) ;; *) _v6=0 ;; esac
  case "$_hj" in 0|1) ;; *) _hj=1 ;; esac
  case "$_lan" in 0|1) ;; *) _lan=0 ;; esac
  case "$_tls" in 0|1) ;; *) _tls=1 ;; esac
  case "$_sys" in 0|1) ;; *) _sys=0 ;; esac
  case "$_vpn" in 0|1) ;; *) _vpn=1 ;; esac
  case "$_tun" in 0|1) ;; *) _tun=1 ;; esac
  case "$_tt" in ''|*[!0-9]*) _tt=8000 ;; esac
  [ "$_tt" -lt 1000 ] && _tt=1000
  [ "$_tt" -gt 60000 ] && _tt=60000
  mkdir -p "$PD" 2>/dev/null
  printf 'STACK=%s\nIPV6=%s\nDNSHIJACK=%s\nLAN=%s\nTESTTIMEOUT=%s\nTLSVERIFY=%s\nSYSPROXY=%s\nVPN=%s\nTUN=%s\n' \
    "$_st" "$_v6" "$_hj" "$_lan" "$_tt" "$_tls" "$_sys" "$_vpn" "$_tun" > "$TUNOPTS_FILE" 2>/dev/null
  gen_config
  # 系统代理（root 可写全局 http_proxy；失败不阻断）
  if [ "$_sys" = "1" ]; then
    settings put global http_proxy "127.0.0.1:$(get_mixed_port)" 2>/dev/null
  else
    settings put global http_proxy :0 2>/dev/null
  fi
  # 先用 mihomo -t 校验，避免非法 stack 导致直接断网
  if ! "$MH/mihomo" -d "$MH" -f "$MH/config.yaml" -t > /data/local/tmp/tun_test.log 2>&1; then
    log "tun config invalid: stack=$_st"
    echo "__TUN_FAIL__"
    head -2 /data/local/tmp/tun_test.log
    return 1
  fi
  restart_mihomo
  echo "__TUN_OK__"
  return 0
}

cmd_set_port() {
  _np=${2:-}
  case "$_np" in ''|*[!0-9]*) log "bad port: $_np"; echo "__PORT_BAD__"; return 1 ;; esac
  [ "$_np" -ge 1 ] && [ "$_np" -le 65535 ] || { log "port out of range: $_np"; echo "__PORT_BAD__"; return 1; }
  mkdir -p "$PD" 2>/dev/null
  printf '%s\n' "$_np" > "$MIXEDPORT_FILE" 2>/dev/null
  log "mixed-port -> $_np"
  gen_config
  restart_mihomo
  echo "__PORT_OK__"
  return 0
}

# ---- v7.0: 日志统计与清理 ----
_log_specs() {
  echo "service:/data/local/tmp/ts-mcp-service.log"
  echo "module:/data/local/tmp/ts-mcp-module.log"
  echo "sync:/data/local/tmp/ts-mcp-sync.log"
  echo "proxy:/data/local/tmp/ts-mcp-proxy.log"
  echo "tailscaled:/data/adb/tailscale/tailscaled.log"
  echo "mihomo:$MH/mihomo.log"
}
cmd_logstat() {
  _log_specs | while IFS=':' read -r _n _f; do
    _s=0
    [ -f "$_f" ] && _s=$(wc -c < "$_f" 2>/dev/null | tr -cd '0-9')
    [ -z "$_s" ] && _s=0
    echo "$_n|$_s|$_f"
  done
}
cmd_logclear() {
  _t="${2:-all}"
  if [ "$_t" = "all" ]; then
    _log_specs | while IFS=':' read -r _n _f; do
      [ -f "$_f" ] && : > "$_f" 2>/dev/null
    done
  else
    for _n in $(echo "$_t" | tr ',' ' '); do
      _f=$( _log_specs | grep "^$_n:" | head -1 | cut -d: -f2- )
      [ -n "$_f" ] && [ -f "$_f" ] && : > "$_f" 2>/dev/null
    done
  fi
  log "logs cleared: $_t"
  echo "__CLEARED__"
}

cmd_geox_bg() {
  # 后台执行 geox（下载 + 重启 mihomo），立即返回
  ( setsid sh "$0" geox > /data/local/tmp/ts_geox.log 2>&1 ) &
  echo started
}

# ---- v6.6: 节点延迟（mihomo API 并发测速）----
cmd_provider() {
  mihomo_running || { echo "{}"; return 0; }
  curl -s -m 10 "http://127.0.0.1:9090/providers/proxies/sub" 2>/dev/null || echo "{}"
}

cmd_healthcheck() {
  mihomo_running || { echo "no"; return 0; }
  setsid curl -s -m 30 -o /dev/null "http://127.0.0.1:9090/providers/proxies/sub/healthcheck" </dev/null >/dev/null 2>&1 &
  echo started
}

cmd_delay_one() {
  # $2 = 已由页面 encodeURIComponent 的节点名
  mihomo_running || { echo "__DELAY_NO_MIHOMO__"; return 1; }
  _n="$2"
  [ -n "$_n" ] || { echo "__DELAY_BAD__"; return 1; }
  curl -s -m 20 "http://127.0.0.1:9090/proxies/$_n/delay?url=http%3A%2F%2Fcp.cloudflare.com%2Fgenerate_204&timeout=5000" 2>/dev/null
}

cmd_proxies() {
  mihomo_running || { echo "{}"; return 0; }
  curl -s -m 10 "http://127.0.0.1:9090/proxies" 2>/dev/null || echo "{}"
}

cmd_delay() {
  if ! mihomo_running; then
    echo "__DELAY_NO_MIHOMO__"
    return 1
  fi
  _u="http%3A%2F%2Fcp.cloudflare.com%2Fgenerate_204"
  _r=$(curl -s -m 90 "http://127.0.0.1:9090/group/PROXY/delay?url=$_u&timeout=5000" 2>/dev/null)
  [ -n "$_r" ] || { echo "__DELAY_FAIL__"; return 1; }
  echo "$_r"
  return 0
}

# ---- v6.5: Geo 资源更新（经 mihomo 自己的 7891 端口下载，不依赖其它 App）----
cmd_geox() {
  if ! mihomo_running; then
    log "geox: mihomo not running (need proxy to reach github)"
    echo "__GEOX_NO_MIHOMO__"
    return 1
  fi
  _p="http://127.0.0.1:$(get_mixed_port)"
  _base="https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest"
  _ok=0; _fail=0
  for _spec in "geoip.metadb:$_base/geoip.metadb" "geoip.dat:$_base/geoip.dat" "geosite.dat:$_base/geosite.dat" "GeoLite2-ASN.mmdb:$_base/GeoLite2-ASN.mmdb"; do
    _n=${_spec%%:*}; _u=${_spec#*:}
    _tmp="$MH/.geox.$_n.$$"
    if curl -sL -x "$_p" --max-time 180 -o "$_tmp" "$_u" 2>/dev/null && [ -s "$_tmp" ]; then
      mv -f "$_tmp" "$MH/$_n" 2>/dev/null && _ok=$((_ok+1)) && log "geox updated: $_n"
    else
      rm -f "$_tmp" 2>/dev/null; _fail=$((_fail+1)); log "geox failed: $_n"
    fi
  done
  log "geox done (ok=$_ok fail=$_fail)"
  gen_config
  restart_mihomo
  [ "$_ok" -gt 0 ] && echo "__GEOX_OK__" || echo "__GEOX_FAIL__"
  return 0
}

ARGS="$*"
CMD=${1:-status}
case "$CMD" in
  status) cmd_status ;;
  nodes) cmd_nodes ;;
  geox) cmd_geox ;;
  geox-bg) cmd_geox_bg ;;
  escaped-sync) cmd_escaped_sync ;;
  logstat) cmd_logstat ;;
  autoupdate) cmd_autoupdate "$@" ;;
  kernel-check) cmd_kernel_check ;;
  kernel-update) cmd_kernel_update ;;
  kernel-update-bg) cmd_kernel_update_bg ;;
  set-interval) cmd_set_interval "$@" ;;
  set-port) cmd_set_port "$@" ;;
  set-tun) cmd_set_tun "$@" ;;
  logclear) cmd_logclear "$@" ;;
  delay) cmd_delay ;;
  proxies) cmd_proxies ;;
  delay-one) cmd_delay_one "$@" ;;
  provider) cmd_provider ;;
  healthcheck) cmd_healthcheck ;;
  generate) gen_config ;;
  restart) restart_mihomo ;;
  mode)
    m=${2:-tailscale}
    case "$m" in rule|global|direct|tailscale) ;; *) log "bad mode"; exit 1 ;; esac
    mkdir -p "$PD"
    printf 'mode: %s\n' "$m" > "$MODE_FILE"
    rm -f "$MH/disabled" 2>/dev/null
    log "proxy mode -> $m"
    restart_mihomo
    ;;
  sub)
    u=${2:-}
    [ -n "$u" ] || { log "missing url"; exit 1; }
    mkdir -p "$PD"
    printf '%s\n' "$u" > "$URL_FILE"
    log "subscription url saved"
    fetch_sub || { log "sub fetch failed"; exit 1; }
    restart_mihomo
    ;;
  update)
    fetch_sub || exit 1
    restart_mihomo
    ;;
  *) log "unknown command: $CMD"; exit 1 ;;
esac
