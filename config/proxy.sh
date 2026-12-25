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
# 每个模式独立配置：tunopts-<mode>.conf（不存在时回退 tunopts.conf 兼容旧数据）
tunopts_file() {
  _tm=$(get_mode)
  _tf="$PD/tunopts-$_tm.conf"
  [ -f "$_tf" ] || _tf="$TUNOPTS_FILE"
  echo "$_tf"
}
get_tunopt() {
  _k=$1; _d=$2
  _v=""
  _f=$(tunopts_file)
  [ -f "$_f" ] && _v=$(sed -n "s/^$_k=//p" "$_f" 2>/dev/null | head -1 | tr -d ' \r')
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

# ---- v8.6: 规则指向具体节点 → 自动生成 select 组 ----
# mihomo 的规则策略只能引用组或内置策略，不能直接写节点名，
# 所以 custom.list 里用 @NODE:<节点名> 占位，这里换成自动生成的 RULE-NODE-N 组。
re_escape() { printf '%s' "$1" | sed 's/[][\\.^$*+?(){}|]/\\&/g'; }
build_node_map() {
  rm -f "$RULE_DIR/node-map.conf" 2>/dev/null
  [ -s "$RULE_DIR/custom.list" ] || return 0
  grep -o '@NODE:[^,]*' "$RULE_DIR/custom.list" 2>/dev/null \
    | sed 's/^@NODE://' | awk '!seen[$0]++ && length($0)>0' > "$RULE_DIR/.node-names" 2>/dev/null
  _i=0
  while IFS= read -r _nm; do
    [ -z "$_nm" ] && continue
    _i=$((_i+1))
    printf '%s\tRULE-NODE-%s\n' "$_nm" "$_i" >> "$RULE_DIR/node-map.conf"
  done < "$RULE_DIR/.node-names"
  rm -f "$RULE_DIR/.node-names" 2>/dev/null
}
emit_node_groups() {
  [ -s "$RULE_DIR/node-map.conf" ] || return 0
  while IFS='	' read -r _nm _g; do
    [ -z "$_g" ] && continue
    echo "  - name: $_g"
    echo "    type: select"
    echo "    use:"
    echo "      - sub"
    echo "    filter: \"$(re_escape "$_nm")\""
  done < "$RULE_DIR/node-map.conf"
}

# ---- v8.5: 用户规则（自定义 + 强制名单），插在 rules 最前面，优先级最高 ----
# 条目格式：custom.list 为 "TYPE,payload,policy"；名单文件每行一个域名或 IP/CIDR
rule_line_from_entry() {   # $1=条目 $2=策略
  _e=$1; _p=$2
  [ -z "$_e" ] && return 0
  case "$_e" in \#*) return 0 ;; esac
  case "$_e" in
    */*)
      case "$_e" in
        *:*) echo "  - IP-CIDR6,$_e,$_p,no-resolve" ;;
        *)   echo "  - IP-CIDR,$_e,$_p,no-resolve" ;;
      esac
      ;;
    *:*)
      echo "  - IP-CIDR6,$_e,$_p,no-resolve"
      ;;
    *)
      echo "  - DOMAIN-SUFFIX,${_e#.},$_p"
      ;;
  esac
}
emit_user_rules() {
  [ -d "$RULE_DIR" ] || return 0
  _n=0
  if [ -s "$RULE_DIR/direct.list" ]; then
    while IFS= read -r _e; do rule_line_from_entry "$_e" DIRECT; _n=$((_n+1)); done < "$RULE_DIR/direct.list"
  fi
  if [ -s "$RULE_DIR/proxy.list" ]; then
    while IFS= read -r _e; do rule_line_from_entry "$_e" PROXY; _n=$((_n+1)); done < "$RULE_DIR/proxy.list"
  fi
  if [ -s "$RULE_DIR/reject.list" ]; then
    while IFS= read -r _e; do rule_line_from_entry "$_e" REJECT; _n=$((_n+1)); done < "$RULE_DIR/reject.list"
  fi
  if [ -s "$RULE_DIR/custom.list" ]; then
    # 只去首尾空白：策略可能是指定节点名（含空格/emoji），不能整体删空格；
    # @NODE:xxx 换成自动生成的组名，无订阅时该条直接丢弃（组不存在会让 mihomo 拒绝配置）
    awk -v mapf="$RULE_DIR/node-map.conf" '
      BEGIN{
        while((getline l < mapf) > 0){
          p=index(l,"\t"); if(p>0) m[substr(l,1,p-1)]=substr(l,p+1)
        }
        close(mapf)
      }
      {
        line=$0
        sub(/^[ \t]+/,"",line); sub(/[ \t]+$/,"",line)
        if(line==""||substr(line,1,1)=="#") next
        drop=0
        while(match(line,/@NODE:[^,]*/)){
          node=substr(line,RSTART+6,RLENGTH-6)
          if(node in m) rep=m[node]; else {rep="__DROP__"; drop=1}
          line=substr(line,1,RSTART-1) rep substr(line,RSTART+RLENGTH)
        }
        if(!drop) print "  - " line
      }' "$RULE_DIR/custom.list"
  fi
  # 注意：这里绝不能调用 log（它 echo 到 stdout，会被写进 config.yaml）
  return 0
}
# 禁用列表：整行精确匹配，生成后过滤
apply_rule_disables() {
  [ -s "$RULE_DIR/disabled.list" ] || return 0
  _tmp="$CFG.tmp2"
  if grep -vFxf "$RULE_DIR/disabled.list" "$CFG.tmp" > "$_tmp" 2>/dev/null; then
    mv -f "$_tmp" "$CFG.tmp"
  else
    rm -f "$_tmp" 2>/dev/null
  fi
}

# [FIX 2026-12-19] GEO 数据实际目录。
#   concord 单引擎后核心只读 concord/home（文件名 GeoSite.dat / geoip.metadb），
#   而 gen_config / status / geox 全都还盯着 mihomo/ 目录：
#   结果面板恒显示「GEO 缺失」（其实文件在 concord/home，核心日志里
#   dial DIRECT (match GeoIP/cn) 说明分流一直正常），点「更新资源」也必然失败。
geo_dir() {
  case "$(tr -cd '0-9' < "$M/config/engine.conf" 2>/dev/null | head -c1)" in
    1) echo "$M/concord/home" ;;
    *) echo "$MH" ;;
  esac
}
gen_config() {
  mode=$(get_mode)
  has_sub=0
  [ -s "$SUB" ] && has_sub=1
  has_geo=0
  [ -s "$(geo_dir)/geoip.metadb" ] && has_geo=1
  _stack=$(get_tunopt STACK gvisor)
  _ipv6=$(get_tunopt IPV6 0)
  _hijack=$(get_tunopt DNSHIJACK 1)
  _lan=$(get_tunopt LAN 0)
  _testto=$(get_tunopt TESTTIMEOUT 8000)
  _vpn=$(get_tunopt VPN 1)
  _tun=$(get_tunopt TUN 1)
  mkdir -p "$MH/providers" "$PD" "$RULE_DIR" 2>/dev/null
  build_node_map
  {
    echo "mixed-port: $(get_mixed_port)"
    if [ "$_lan" = "1" ]; then
      echo "allow-lan: true"
      echo "bind-address: '*'"
    else
      echo "allow-lan: false"
    fi
    echo "mode: rule"
    # log-level 用 warning：info 会为「每条连接」写一行日志（本地文件 + 规则匹配串），
    #   Play 商店这类分块多连接下载会把日志写爆，实测吞吐被明显拖累。
    #   需要排查时用 set-interval 之外的方式临时调回 info。
    echo "log-level: warning"
    # 不给每个连接扫 /proc 找进程：Android 上 find-process-mode 默认 strict，
    #   连接建立时遍历进程表，高并发下载时开销显著。
    echo "find-process-mode: off"
    if [ "$_ipv6" = "1" ]; then
      echo "ipv6: true"
    else
      echo "ipv6: false"
    fi
    echo "external-controller: 127.0.0.1:9090"
    echo "secret: \"\""
    # 记住手动选择的分组节点：否则每次重启 mihomo 都会回落到列表第一个，
    #   下载组就会从用户选的快节点退回默认的慢节点。
    echo "profile:"
    echo "  store-selected: true"
    echo "  store-fake-ip: true"
    if [ "$mode" = "tailscale" ]; then
      # 独立 Tailscale 模式：只接管 100.64.0.0/10，系统其它流量不碰
      echo "tun:"
      echo "  enable: true"
      echo "  stack: $_stack"
      echo "  device: mihomo0"
      echo "  auto-route: true"
      echo "  auto-detect-interface: true"
      # mihomo 默认 tun.mtu=9000，Android 内核栈在 9K MTU 下大流量吞吐会明显劣化
      #   （实测同一节点 7890 端口 471KB/s vs TUN 142KB/s，Play 下载近乎不动）。
      #   压到 1500 后与应用侧假设一致。
      echo "  mtu: 1500"
      echo "  route-address:"
      echo "    - 100.64.0.0/10"
      echo "    - fd7a:115c:a1e0::/48"
    else
      _tun_en=0
      [ "$_tun" = "1" ] && _tun_en=1
      [ "$_vpn" = "1" ] && _tun_en=1
      # 直连模式：不接管系统流量（只保留 7890 端口与反代通道），避免 TUN 拖慢游戏
      if [ "$mode" = "direct" ]; then
        _tun_en=0
      fi
      echo "tun:"
      echo "  enable: $([ "$_tun_en" = "1" ] && echo true || echo false)"
      echo "  stack: $_stack"
      echo "  device: mihomo0"
      echo "  auto-route: true"
      echo "  auto-detect-interface: true"
      # mihomo 默认 tun.mtu=9000，Android 内核栈在 9K MTU 下大流量吞吐会明显劣化
      #   （实测同一节点 7890 端口 471KB/s vs TUN 142KB/s，Play 下载近乎不动）。
      #   压到 1500 后与应用侧假设一致。
      echo "  mtu: 1500"
      if [ "$_hijack" = "1" ] && [ "$mode" != "direct" ]; then
        echo "  dns-hijack:"
        echo "    - any:53"
      fi
      echo "  route-exclude-address:"
      echo "    - 192.168.0.0/16"
      echo "    - 10.0.0.0/8"
      echo "    - 172.16.0.0/12"
      echo "    - 127.0.0.0/8"
      # 排除应用：这些 App 的流量不进 mihomo TUN（游戏/加速器与代理共存）
      if [ -s "$PD/exclude-packages.conf" ]; then
        echo "  exclude-package:"
        while IFS= read -r _pk; do
          [ -z "$_pk" ] && continue
          case "$_pk" in \#*) continue ;; esac
          echo "    - $_pk"
        done < "$PD/exclude-packages.conf"
      fi
      # v8.7: 无 TUN 时 mihomo 自己发的 UDP DNS 会被 netd 拒绝
      #   （实测 "write udp ...->223.5.5.5:53: operation not permitted"），
      #   所有域名解析失败；此时系统 DNS 由 netd 正常服务，让 mihomo 用系统解析即可。
      if [ "$_tun_en" = "1" ]; then
        echo "dns:"
        echo "  enable: true"
        echo "  enhanced-mode: fake-ip"
        echo "  fake-ip-range: 198.18.0.1/16"
        # v8.7: 用 DoH（TCP 443）而不是 UDP 53 —— mihomo 发的 UDP DNS 会被 netd 拒绝，
        #   实测 "write udp ...->223.5.5.5:53: operation not permitted"，导致所有域名解析失败。
        echo "  nameserver:"
        echo "    - https://dns.alidns.com/dns-query"
        echo "    - https://doh.pub/dns-query"
        echo "  proxy-server-nameserver:"
        echo "    - https://dns.alidns.com/dns-query"
      else
        echo "dns:"
        echo "  enable: false"
      fi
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
      echo "  - name: AUTO"
      echo "    type: url-test"
      echo "    use:"
      echo "      - sub"
      echo "    exclude-filter: \"剩余流量|套餐|到期|官网|订阅|公告|重置|流量\""
      echo "    url: http://cp.cloudflare.com/generate_204"
      echo "    interval: 300"
      echo "    timeout: $((_testto / 1000))"
      echo "  - name: PROXY"
      echo "    type: select"
      echo "    proxies:"
      echo "      - AUTO"
      echo "    use:"
      echo "      - sub"
      echo "    exclude-filter: \"剩余流量|套餐|到期|官网|订阅|公告|重置|流量\""
      # v8.12: 下载专用组。
      #   AUTO 是 url-test，只按 cp.cloudflare.com 的延迟选节点，会挑到
      #   「延迟低但带宽差」的：实测 洛杉矶1号 229ms/45KB/s，
      #   而凤凰城01 1126ms/740KB/s（同一文件、同一时刻）。
      #   Play 商店下载卡在几十 KB/s 正是这个原因，故把下载流量单独分组。
      _has_dl_group=0
      if grep -ql '凤凰城' "$SUB" "$MH/providers/sub.yaml" 2>/dev/null; then
        _has_dl_group=1
        # 用 select 而非 url-test：延迟低不代表带宽大（实测同组内 45KB/s vs 776KB/s），
        #   自动测速会挑到「延迟最低但下载最慢」的节点，交给用户在面板里手动选更可靠。
        echo "  - name: 下载"
        echo "    type: select"
        echo "    use:"
        echo "      - sub"
        echo "    filter: \"凤凰城\""
      fi
      # 规则里指定具体节点时，为每个节点生成一个 select 组
      emit_node_groups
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
    fi
    echo "rules:"
    # [FIX 2026-12-25] 用户确认的逃逸域名先放行，优先级高于下面的 REJECT。
    #   原来这条写成 `RULE-SET,escaped-confirmed,REJECT`，语义正好反了：
    #   escaped-confirmed 是「确认误拦截、应当放行」的名单，concord 侧用的是
    #   DOMAIN-SUFFIX,...,PROXY，mihomo 侧却把它当拒绝规则，两边行为相反。
    #   而且该文件存的是裸域名，作为 classical rule-provider 也解析不了。
    if [ -s "$MH/adblock/escaped-confirmed.list" ]; then
      while IFS= read -r _ed; do
        [ -n "$_ed" ] || continue
        case "$_ed" in \#*) continue ;; esac
        case "$_ed" in DOMAIN-SUFFIX,*) _ed=${_ed#DOMAIN-SUFFIX,} ;; esac
        echo "  - DOMAIN-SUFFIX,$_ed,PROXY"
      done < "$MH/adblock/escaped-confirmed.list"
    fi
    emit_user_rules
    if [ -f "$MH/adblock/reject.txt" ] && [ -f "$MH/adblock/BanAD.list" ]; then
      echo "  - RULE-SET,adblock-domain,REJECT"
      echo "  - RULE-SET,adblock-classical,REJECT"
      [ -f "$MH/adblock/app-ad.list" ] && echo "  - RULE-SET,app-ad,REJECT"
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
        if [ -f "$(geo_dir)/geosite.dat" ] || [ -f "$(geo_dir)/GeoSite.dat" ]; then
          echo "  - GEOSITE,category-ads-all,REJECT"
          if [ "${_has_dl_group:-0}" = "1" ]; then
            # Google 大文件分发的实际域名。xn--ngstr-lra8j.com 是 ångströ.com 的
            #   punycode 形式（Google CDN），Play 商店下载走的就是它——实测
            #   一次下载 329MB 全在这个域名上，漏配就会整包走默认慢节点。
            echo "  - DOMAIN-SUFFIX,gvt1.com,下载"
            echo "  - DOMAIN-SUFFIX,xn--ngstr-lra8j.com,下载"
            echo "  - DOMAIN-SUFFIX,googlevideo.com,下载"
            echo "  - DOMAIN-SUFFIX,googleusercontent.com,下载"
          fi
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
  apply_rule_disables
  mv -f "$CFG.tmp" "$CFG" || { log "FATAL: cannot write $CFG"; return 1; }
  log "config generated (mode=$mode, sub=$has_sub)"
  return 0
}

mihomo_running() { [ -d /sys/class/net/mihomo0 ]; }

# v8.7: 用 /proc 扫描而不是 ps -o 解析 —— 服务跑在 busybox 环境时 ps 的列格式
#   可能不同，导致停不干净；实测出现两个 mihomo 实例并存（旧的占着端口，
#   新的抢不到端口但仍活着，切换模式时表现为「怎么点都不生效」甚至断网）。
mihomo_pids() {
  # 以 /proc/PID/exe 的链接目标判定，避免误伤命令行里恰好含路径的其它进程。
  # 注意结尾是 .../ts_mcp_gateway/mihomo/mihomo（目录与二进制同名），
  # 少了最后一段会导致一个都匹配不到，stop 变成空操作（实测残留 3 个实例）。
  for _p in /proc/[0-9]*; do
    _e=$(readlink "$_p/exe" 2>/dev/null)
    # 二进制被内核更新替换后，readlink 会带 " (deleted)" 后缀。
    # 不剥掉就匹配不到：stop_mihomo 空转，旧内核继续占 7890，新内核只能空等
    # （2026-12-12 实测：更新到 v1.19.35 后残留 pid 26143 旧实例）。
    _e=${_e% (deleted)}
    [ -n "$_e" ] || continue
    case "$_e" in
      */ts_mcp_gateway/mihomo/mihomo) echo "${_p#/proc/}" ;;
    esac
  done
}
# v8.4: 原实现用「mihomo0 网卡消失」判断已停止，但 direct/无 TUN 模式根本没有该网卡
#   → 循环首次就返回，进程其实还活着；新进程随后绑不上 7890 直接退出，
#   于是「切了模式没生效 / 代理不通，重启一次才行」。改为等进程退出 + 端口释放。
stop_mihomo() {
  _pids=$(mihomo_pids)
  [ -z "$_pids" ] && return 0
  for p in $_pids; do
    [ "$p" = "$$" ] && continue
    kill -TERM "$p" 2>/dev/null
  done
  i=0
  while [ $i -lt 10 ]; do
    _alive=0
    for p in $_pids; do [ -d "/proc/$p" ] && _alive=1; done
    [ "$_alive" -eq 0 ] && break
    i=$((i+1)); sleep 1
  done
  # 超时仍在 → 强杀，避免残留实例占着端口跑旧配置
  for p in $_pids; do
    [ -d "/proc/$p" ] && kill -KILL "$p" 2>/dev/null
  done
  # 端口必须真正释放，否则新进程绑定失败会静默退出
  i=0
  while [ $i -lt 8 ]; do
    ss -ltn 2>/dev/null | grep -q ":$(get_mixed_port) " || break
    i=$((i+1)); sleep 1
  done
  log "mihomo stopped (pid=[$_pids] wait=${i}s)"
  return 0
}

start_mihomo() {
  [ -x "$MH/mihomo" ] || { log "FATAL: mihomo missing"; return 1; }
  # 端口被占 = 还有旧实例在跑（配置可能是上一模式的），先停干净再起
  if ss -ltn 2>/dev/null | grep -q ":$(get_mixed_port) "; then
    log "port $(get_mixed_port) busy before start -> stop old instance"
    stop_mihomo
  fi
  setsid -- "$MH/mihomo" -d "$MH" -f "$CFG" >> "$MH/mihomo.log" 2>&1 < /dev/null &
  i=0
  while [ $i -lt 20 ]; do
    # 端口就绪即视为启动成功（TUN 是否建立取决于模式与开关）
    if ss -ltn 2>/dev/null | grep -q ":$(get_mixed_port) "; then
      if mihomo_running; then
        log "mihomo ready after ${i}s (tun up)"
      else
        log "mihomo ready after ${i}s (no tun)"
      fi
      return 0
    fi
    i=$((i+1)); sleep 1
  done
  log "WARN: mihomo not ready after 20s"
  return 1
}

apply_fixed_node() {
  _fn=$PD/fixed-node.conf
  [ -f "$_fn" ] || return 0
  _fnm=$(head -1 "$_fn" 2>/dev/null)
  [ -n "$_fnm" ] || return 0
  curl -s -m 5 -X PUT --data-binary "{\"name\":\"$_fnm\"}" http://127.0.0.1:9090/proxies/PROXY >/dev/null 2>&1
  log "fixed node applied: $_fnm"
}

CC_CTL=/data/adb/modules/ts_mcp_gateway/scripts/ts-concord-service.sh
CC_CFG=/data/adb/modules/ts_mcp_gateway/config/concord.yaml
# 进程名是 loader(ld-linux-aarch64.so.1)，不能用 pidof FlClashCore
concord_running() {
  [ -n "$(ps -A -o args 2>/dev/null | grep -F 'FlClashCore run' | grep -v grep)" ]
}
# 把模块侧设置（模式/端口）同步进 concord 配置，让界面上的开关对 concord 生效
concord_sync() {
  [ -f "$CC_CFG" ] || return 0
  _m=$(get_mode)
  _p=$(get_mixed_port)
  sed -i "s/^mode: .*/mode: $_m/" "$CC_CFG" 2>/dev/null
  sed -i "s/^mixed-port: .*/mixed-port: $_p/" "$CC_CFG" 2>/dev/null
}

restart_mihomo() {
  if concord_running; then
    concord_sync
    log "restarting concord (mode=$(get_mode), port=$(get_mixed_port))"
    sh "$CC_CTL" restart >> "$LOG" 2>&1
    local _crc=$?
    [ "$_crc" -eq 0 ] && log "concord ready" || log "concord restart failed rc=$_crc"
    return $_crc
  fi
  log "restarting mihomo (mode=$(get_mode))"
  stop_mihomo
  gen_config
  start_mihomo
  local _rc=$?
  # v8.4: 起不来就再清一次重试，避免残留端口/配置导致长时间无代理
  if [ "$_rc" -ne 0 ]; then
    log "mihomo start failed, retry once"
    stop_mihomo
    start_mihomo
    _rc=$?
  fi
  apply_fixed_node
  return $_rc
}

cmd_status() {
  mode=$(get_mode)
  sub=0; [ -s "$SUB" ] && sub=1
  nodes=0; [ "$sub" = 1 ] && nodes=$(count_nodes)
  upd=''; [ -f "$PD/last-update" ] && upd=$(cat "$PD/last-update" 2>/dev/null)
  up=0; mihomo_running && up=1
  dis=0; [ -e "$MH/disabled" ] && dis=1
  geox=0; [ -s "$(geo_dir)/geoip.metadb" ] && geox=1
  # 代理规则数量（排除广告 RULE-SET 引用）
  # [FIX 2026-12-19] concord 单引擎后不再生成 mihomo/config.yaml，
  #   只读 $MH 会让面板上的规则数恒显示 0。优先取核心实际加载的那份配置
  #   （concord 启动时把 config/concord.yaml 同步到 home/ 并注入自定义规则）。
  _rcf=$MH/config.yaml
  [ -f "$M/concord/home/config.yaml" ] && _rcf=$M/concord/home/config.yaml
  _rc=0
  if [ -f "$_rcf" ]; then
    _rc=$(grep "^  - " "$_rcf" 2>/dev/null | grep -cvE "RULE-SET,(adblock-domain|adblock-classical|app-ad|escaped-confirmed)")
    [ -z "$_rc" ] && _rc=0
  fi
  # 网卡状态：0=离线(无 concord0) 1=异常(有网卡但默认路由没指向它) 2=运行中
  _tunup=0
  if ip link show concord0 >/dev/null 2>&1; then
    _tunup=1
    ip route show table main 2>/dev/null | grep -qE '^default .*dev concord0' && _tunup=2
  fi
  # [FIX 2026-12-21] 核心/网卡没正常起来时，把这轮启动的最后一条错误写进状态，
  #   界面状态区可直接显示（0.9.7 起核心启动失败会打印原因）。
  _kerr=''
  if [ "$_tunup" != "2" ] && [ -f /data/local/tmp/ts-concord.log ]; then
    _ks=$(grep -n 'starting concord' /data/local/tmp/ts-concord.log 2>/dev/null | tail -1 | cut -d: -f1)
    if [ -n "$_ks" ]; then
      _kerr=$(tail -n +"$_ks" /data/local/tmp/ts-concord.log 2>/dev/null)
    else
      _kerr=$(tail -n 40 /data/local/tmp/ts-concord.log 2>/dev/null)
    fi
    _kerr=$(printf '%s\n' "$_kerr" | grep -iE 'error|fatal|panic|failed' | tail -1 | tr '\r\n' '  ' | cut -c1-160)
  fi
  printf 'MODE=%s\nSUB=%s\nNODES=%s\nUP=%s\nDISABLED=%s\nURL=%s\nUPDATED=%s\nGEOX=%s\nRULECOUNT=%s\nMIXEDPORT=%s\nTUNSTACK=%s\nTUNIPV6=%s\nTUNDNS=%s\nTUNLAN=%s\nTUNTEST=%s\nTUNTLS=%s\nTUNSYS=%s\nTUNVPN=%s\nTUNTUN=%s\nAUTO=%s\nAUTOINT=%s\nAUTOLAST=%s\nKERNELVER=%s\nTAILSCALEDVER=%s\nFIXED=%s\nTUNUP=%s\nKERNELERR=%s\n' \
    "$mode" "$sub" "$nodes" "$up" "$dis" "$(get_url)" "$upd" "$geox" "$_rc" "$(get_mixed_port)" "$(concord_running 2>/dev/null && echo gvisor || get_tunopt STACK gvisor)" "$(get_tunopt IPV6 0)" "$(get_tunopt DNSHIJACK 1)" "$(get_tunopt LAN 0)" "$(get_tunopt TESTTIMEOUT 8000)" "$(get_tunopt TLSVERIFY 1)" "$(get_tunopt SYSPROXY 0)" "$(get_tunopt VPN 1)" "$(get_tunopt TUN 1)" "$(get_auto | awk '{print $1}')" "$(get_auto | awk '{print $2}')" "$(get_auto | awk '{print $3}')" "$(kernel_cur)" "$(ts_cur)" "$(cat "$PD/fixed-node.conf" 2>/dev/null | head -1)" "$_tunup" "$_kerr"
}

# concord 组网登录地址：从核心日志里取最近一条 login.tailscale.com 链接。
# 未登录时界面可据此给出一键登录入口，不用再去翻日志。
# [2026-12-18] Tailscale 官方 API 查询（concord standalone 没有 /tailscale 端点，
#   tailscale CLI 也连不上它的 tsnet 实例，只能走控制面 REST API）。
#   token 存在 proxy/ts-api-token，权限 600，不外传。
TS_API_TOKEN_FILE=$PD/ts-api-token
cmd_ts_api() {
  _sub="${2:-devices}"
  _tok=$(head -1 "$TS_API_TOKEN_FILE" 2>/dev/null | tr -d ' \r\n')
  if [ -z "$_tok" ]; then
    echo "__NO_TOKEN__"
    return 1
  fi
  curl -s -m 15 -H "Authorization: Bearer $_tok" \
    "https://api.tailscale.com/api/v2/tailnet/-/$_sub" 2>&1
}
cmd_ts_api_token() {
  # 参数是 base64，避免明文 token 出现在命令行/进程列表里
  _b="${2:-}"
  if [ -z "$_b" ]; then
    rm -f "$TS_API_TOKEN_FILE" 2>/dev/null
    echo "__TOKEN_CLEARED__"
    return 0
  fi
  mkdir -p "$PD" 2>/dev/null
  if printf '%s' "$_b" | base64 -d > "$TS_API_TOKEN_FILE" 2>/dev/null; then
    chmod 600 "$TS_API_TOKEN_FILE" 2>/dev/null
    echo "__TOKEN_SAVED__"
  else
    rm -f "$TS_API_TOKEN_FILE" 2>/dev/null
    echo "__TOKEN_BAD__"
    return 1
  fi
}
cmd_login_url() {
  if ! concord_running 2>/dev/null; then
    echo "__NO_CONCORD__"
    return 1
  fi
  # 优先读独立持久化文件（日志轮转/清空后仍可用），日志作兜底
  _u=$(cat /data/local/tmp/ts_concord_url 2>/dev/null | head -1)
  [ -z "$_u" ] && _u=$(grep -o 'https://login\.tailscale\.com/a/[a-z0-9]*' /data/local/tmp/ts-concord.log 2>/dev/null | tail -1)
  # 状态与 mesh-get 用同一来源（tailnet.json），否则一边 Running 一边 Unknown
  _st=$(sed -n 's/.*"State":"\([A-Za-z]*\)".*/\1/p' /data/local/tmp/ts_tailnet.json 2>/dev/null | head -1)
  [ -z "$_st" ] && _st=$(cat /data/local/tmp/ts_concord_state 2>/dev/null | head -1)
  [ -z "$_st" ] && _st=$(grep -oE '\[Tailscale\]\(TAILSCALE\) state: [A-Za-z]+' /data/local/tmp/ts-concord.log 2>/dev/null | tail -1 | awk '{print $NF}')
  if [ "$_st" = "Running" ]; then
    echo "__LOGGED_IN__"
    return 0
  fi
  if [ -n "$_u" ]; then
    echo "$_u"
    return 0
  fi
  echo "__NO_URL__"
  return 1
}

# 读取 concord 的 mesh(组网) 配置，供组网设置页显示
cmd_mesh_get() {
  [ -f "$CC_CFG" ] || { echo "__NO_CFG__"; return 1; }
  _sec=$(sed -n '/^mesh:/,/^[a-z]/p' "$CC_CFG" 2>/dev/null)
  _get() { printf '%s\n' "$_sec" | sed -n "s/^[[:space:]]*$1:[[:space:]]*//p" | head -1 | tr -d '\r'; }
  echo "ENABLE=$([ -n "$(printf '%s\n' "$_sec" | grep -E 'enable:[[:space:]]*true')" ] && echo 1 || echo 0)"
  echo "HOSTNAME=$(_get hostname)"
  echo "ACCEPT_ROUTES=$([ -n "$(printf '%s\n' "$_sec" | grep -E 'accept-routes:[[:space:]]*true')" ] && echo 1 || echo 0)"
  echo "EXIT_LAN=$([ -n "$(printf '%s\n' "$_sec" | grep -E 'exit-node-allow-lan-access:[[:space:]]*true')" ] && echo 1 || echo 0)"
  echo "CONTROL_URL=$(_get control-url)"
  echo "AUTH_KEY=$(_get auth-key)"
  # [2026-12-18] 状态统一以 tailnet_stats 写的 ts_tailnet.json 为准：
  #   新内核不再打印 "state: Xxx"，只 grep 日志会永远得到 Unknown（界面一直是黄色）。
  _live=$(sed -n 's/.*"State":"\([A-Za-z]*\)".*/\1/p' /data/local/tmp/ts_tailnet.json 2>/dev/null | head -1)
  # [FIX 2026-12-25] 兜底也要带 [Tailscale](TAILSCALE) 前缀：裸 `state: X` 会
  #   匹配到 `link state: interfaces.State{...}`，把组网状态读成 interfaces。
  [ -z "$_live" ] && _live=$(grep -oE '\[Tailscale\]\(TAILSCALE\) state: [A-Za-z]+' /data/local/tmp/ts-concord.log 2>/dev/null | tail -1 | awk '{print $NF}')
  [ -z "$_live" ] && _live=$(cat /data/local/tmp/ts_concord_state 2>/dev/null | head -1)
  [ -z "$_live" ] && _live=Unknown
  printf '%s\n' "$_live" > /data/local/tmp/ts_concord_state 2>/dev/null
  echo "STATE=$_live"
  echo "LOGIN_URL=$(cat /data/local/tmp/ts_concord_url 2>/dev/null | head -1)"
}

# 修改组网配置并重启 concord
# 用法: mesh-set <enable 0|1> <hostname> <accept_routes 0|1> <exit_lan 0|1> <auth_key>
cmd_mesh_set() {
  _en=${2:-}; _hn=${3:-}; _ar=${4:-0}; _el=${5:-0}; _ak=${6:-}
  case "$_en" in 0|1) ;; *) echo "__BAD__"; return 1 ;; esac
  case "$_ar" in 0|1) ;; *) _ar=0 ;; esac
  case "$_el" in 0|1) ;; *) _el=0 ;; esac
  [ -f "$CC_CFG" ] || { echo "__NO_CFG__"; return 1; }
  # 用 awk 重写 mesh 段，其余原样保留
  awk -v en="$_en" -v hn="$_hn" -v ar="$_ar" -v el="$_el" -v ak="$_ak" '
    /^mesh:/ { inmesh=1; print "mesh:"; print "  tailscale:";       print "    enable: " (en=="1"?"true":"false");       if (hn!="") print "    hostname: " hn;       print "    accept-routes: " (ar=="1"?"true":"false");       print "    exit-node-allow-lan-access: " (el=="1"?"true":"false");       if (ak!="") print "    auth-key: " ak;       print "    state-dir: tailscale"; next }
    inmesh && /^[a-zA-Z]/ { inmesh=0 }
    inmesh { next }
    { print }
  ' "$CC_CFG" > "$CC_CFG.tmp.$$" && mv -f "$CC_CFG.tmp.$$" "$CC_CFG"
  log "mesh config updated (enable=$_en host=$_hn routes=$_ar exitlan=$_el)"
  concord_sync
  # [2026-12-18] 后台重启：之前同步等 restart 会让 WebUI 的 ksu.exec 阻塞 60 秒
  #   （表现为「保存中，核心将重启…」卡死）。配置已落盘，重启交给后台即可。
  ( setsid sh "$CC_CTL" restart >> "$LOG" 2>&1 < /dev/null & )
  echo "__MESH_OK__"
  return 0
}

# DNS 配置读写（concord.yaml 的 dns 段）
# v2：覆盖 FlClash DNS 编辑器的常用字段（选项 / Fake-IP / Nameserver）
_dns_sec() { sed -n '/^dns:/,/^[a-z]/p' "$CC_CFG" 2>/dev/null; }
_dns_bool() { printf '%s\n' "$1" | grep -qE "^[[:space:]]*$2:[[:space:]]*true" && echo 1 || echo 0; }
_dns_scalar() { printf '%s\n' "$1" | sed -n "s/^[[:space:]]*$2:[[:space:]]*//p" | head -1 | tr -d '"'; }
_dns_list() {
  printf '%s\n' "$1" | awk -v k="$2" '
    $0 ~ "^[[:space:]]*" k ":[[:space:]]*$" { inl=1; next }
    inl && /^[[:space:]]*-[[:space:]]/ { l=$0; sub(/^[[:space:]]*-[[:space:]]*/, "", l); gsub(/^"|"$/, "", l); a[++n]=l; next }
    inl && /^[[:space:]]*[a-zA-Z_][a-zA-Z0-9_-]*:/ { inl=0 }
    inl && /^[[:space:]]/ { next }
    inl { inl=0 }
    END { s=""; for(i=1;i<=n;i++) s = s (i>1?",":"") a[i]; print s }
  '
}

cmd_dns_get() {
  [ -f "$CC_CFG" ] || { echo "__NO_CFG__"; return 1; }
  _s=$(_dns_sec)
  echo "ENABLE=$(_dns_bool "$_s" enable)"
  echo "LISTEN=$(_dns_scalar "$_s" listen)"
  echo "IPV6=$(_dns_bool "$_s" ipv6)"
  echo "USEHOSTS=$(_dns_bool "$_s" use-hosts)"
  echo "USESYSHOSTS=$(_dns_bool "$_s" use-system-hosts)"
  echo "RULES=$(_dns_bool "$_s" respect-rules)"
  echo "PREFERH3=$(_dns_bool "$_s" prefer-h3)"
  echo "CACHE=$(_dns_scalar "$_s" cache-algorithm)"
  echo "MODE=$(_dns_scalar "$_s" enhanced-mode)"
  echo "FILTERMODE=$(_dns_scalar "$_s" fake-ip-filter-mode)"
  echo "FAKE4=$(_dns_scalar "$_s" fake-ip-range)"
  echo "FAKE6=$(_dns_scalar "$_s" fake-ip-range6)"
  echo "FILTER=$(_dns_list "$_s" fake-ip-filter)"
  echo "NS=$(_dns_list "$_s" nameserver)"
  echo "PNS=$(_dns_list "$_s" proxy-server-nameserver)"
  echo "DNS=$(_dns_list "$_s" default-nameserver)"
}

cmd_dns_set() {
  _en=${2:-1}; _v6=${3:-1}; _ns=${4:-}
  case "$_en" in 0|1) ;; *) _en=1 ;; esac
  case "$_v6" in 0|1) ;; *) _v6=1 ;; esac
  [ -f "$CC_CFG" ] || { echo "__NO_CFG__"; return 1; }
  [ -z "$_ns" ] && { echo "__BAD__"; return 1; }
  _new=$(printf '%s' "$_ns" | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -v '^$' | sed 's/^/    - /')
  awk -v v6="$_v6" -v ns="$_new" '
    /^dns:/ { indns=1; print; next }
    indns && /^[[:space:]]*ipv6:/ { print "  ipv6: " (v6=="1"?"true":"false"); next }
    indns && /^[[:space:]]*nameserver:/ {
      print "  nameserver:"; print ns;
      skip=1; next }
    indns && skip && /^[[:space:]]*-[[:space:]]/ { next }
    indns && skip { skip=0 }
    indns && /^[a-zA-Z]/ { indns=0 }
    { print }
  ' "$CC_CFG" > "$CC_CFG.tmp.$$" && mv -f "$CC_CFG.tmp.$$" "$CC_CFG"
  log "dns config updated (ipv6=$_v6)"
  concord_sync
  sh "$CC_CTL" restart >> "$LOG" 2>&1
  echo "__DNS_OK__"
  return 0
}

# 完整版：接受 KEY=VALUE 参数，整段重建 dns（保留模块生成的全部字段）
# 用法: proxy.sh dns-set2 ENABLE=1 IPV6=0 NS=addr1,addr2 FILTER=*.lan,*.local ...
cmd_dns_set2() {
  shift
  _enable=1 _listen= _ipv6=0 _usehosts=1 _usesyshosts=1 _rules=0 _h3=0
  _cache=lru _mode=fake-ip _filtermode=blacklist
  _fake4=198.19.0.1/16 _fake6=fdfe:dcba:9876::/64
  _ns= _pns= _dns= _filter=
  for kv in "$@"; do
    _k=${kv%%=*}; _v=${kv#*=}
    case "$_k" in
      ENABLE) _enable=$_v ;;
      LISTEN) _listen=$_v ;;
      IPV6) _ipv6=$_v ;;
      USEHOSTS) _usehosts=$_v ;;
      USESYSHOSTS) _usesyshosts=$_v ;;
      RULES) _rules=$_v ;;
      PREFERH3) _h3=$_v ;;
      CACHE) _cache=$_v ;;
      MODE) _mode=$_v ;;
      FILTERMODE) _filtermode=$_v ;;
      FAKE4) _fake4=$_v ;;
      FAKE6) _fake6=$_v ;;
      NS) _ns=$_v ;;
      PNS) _pns=$_v ;;
      DNS) _dns=$_v ;;
      FILTER) _filter=$_v ;;
    esac
  done
  [ -f "$CC_CFG" ] || { echo "__NO_CFG__"; return 1; }
  [ -z "$_ns" ] && { echo "__BAD__"; return 1; }
  _mb() { [ "$1" = "1" ] && echo true || echo false; }
  _ml() { printf '%s' "$1" | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -v '^$' | sed 's/^/    - /'; }
  # 临时文件放配置同目录（与 $CC_CFG.tmp.$$ 保持一致，避免依赖 /data/local/tmp）
  _gen="${CC_CFG}.dnsgen.$$"
  {
    echo "dns:"
    echo "  enable: $(_mb "$_enable")"
    [ -n "$_listen" ] && echo "  listen: $_listen"
    echo "  ipv6: $(_mb "$_ipv6")"
    echo "  enhanced-mode: $_mode"
    echo "  cache-algorithm: $_cache"
    echo "  use-hosts: $(_mb "$_usehosts")"
    echo "  use-system-hosts: $(_mb "$_usesyshosts")"
    echo "  respect-rules: $(_mb "$_rules")"
    echo "  prefer-h3: $(_mb "$_h3")"
    echo "  fake-ip-range: $_fake4"
    echo "  fake-ip-range6: \"$_fake6\""
    echo "  fake-ip-filter-mode: $_filtermode"
    [ -n "$_filter" ] && { echo "  fake-ip-filter:"; _ml "$_filter"; }
    echo "  nameserver:"
    _ml "$_ns"
    [ -n "$_pns" ] && { echo "  proxy-server-nameserver:"; _ml "$_pns"; }
    [ -n "$_dns" ] && { echo "  default-nameserver:"; _ml "$_dns"; }
  } > "$_gen" 2>/dev/null
  [ -s "$_gen" ] || { rm -f "$_gen"; echo "__BAD__"; return 1; }
  awk -v gen="$_gen" '
    /^dns:/ { while ((getline line < gen) > 0) print line; skip=1; next }
    skip && /^[a-zA-Z]/ { skip=0 }
    skip { next }
    { print }
  ' "$CC_CFG" > "$CC_CFG.tmp.$$" 2>/dev/null && mv -f "$CC_CFG.tmp.$$" "$CC_CFG"
  rm -f "$_gen"
  log "dns config updated (full)"
  concord_sync
  sh "$CC_CTL" restart >> "$LOG" 2>&1
  echo "__DNS_OK__"
  return 0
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
    # [FIX 2026-12-25] 统一存纯域名。
    #   原来这里写 `DOMAIN-SUFFIX,$_d`，而 escaped-action confirm 写的是裸域名，
    #   同一个文件里混着两种格式：concord 侧再拼一次前缀就成了
    #   `DOMAIN-SUFFIX,DOMAIN-SUFFIX,x`（规则永不命中），mihomo 侧当成
    #   classical rule-provider 也解析不了。这里只写裸域名，前缀由消费方加。
    case "$_d" in DOMAIN-SUFFIX,*) _d=${_d#DOMAIN-SUFFIX,} ;; esac
    grep -qxF "DOMAIN-SUFFIX,$_d" "$_c" 2>/dev/null && continue
    grep -qxF "$_d" "$_c" 2>/dev/null && continue
    echo "$_d" >> "$_c"
    _n=$((_n + 1))
  done < "$_l"
  : > "$_l" 2>/dev/null
  log "escaped synced: $_n domain(s)"
  # escaped 规则是 mihomo 广告拦截的一部分，concord 不读它；
  # concord 模式下只落文件，不必重启核心（重启只会造成几秒断网）。
  if concord_running 2>/dev/null; then
    echo "__SYNCED_${_n}__"
    return 0
  fi
  gen_config
  restart_mihomo
  echo "__SYNCED_${_n}__"
  return 0
}

# ---- v7.6: Tailscale 原生状态（CLI + 自定义 socket）----
TS_CLI=/data/adb/tailscale/tailscale
TS_SOCKET=/data/adb/tailscale/tailscaled.sock
ts_cli() { "$TS_CLI" --socket="$TS_SOCKET" "$@" 2>&1; }
cmd_ts_status() {
  ts_cli status 2>/dev/null | sed -n 'p' | head -25
}
cmd_ts_netcheck() {
  if concord_running 2>/dev/null; then
    echo "NETCHECK: concord 模式（组网状态由 tsnet 管理）"
    # [FIX 2026-12-25] 同 mesh-get：限定前缀，避免读到 link state: interfaces
    grep -oE '\[Tailscale\]\(TAILSCALE\) state: [A-Za-z]+' /data/local/tmp/ts-concord.log 2>/dev/null | tail -1
    return 0
  fi
  ts_cli netcheck 2>/dev/null | sed -n 's/^\t\* /  /p; s/^\t\t\- /  /p' | head -20
}
# v8.1: netcheck 要 5~20 秒，页面同步调用会把 WebView 卡死。
#   改为后台跑并落盘（首行时间戳 + 结果），页面只 cat 文件。
NETCHECK_FILE=/data/local/tmp/ts_netcheck.txt
cmd_ts_netcheck_bg() {
  setsid sh "$0" ts-netcheck-save </dev/null >/dev/null 2>&1 &
  echo started
}
cmd_ts_netcheck_save() {
  _t=$(cmd_ts_netcheck)
  { printf '%s\n' "$(date +%s)"; printf '%s\n' "$_t"; } > "$NETCHECK_FILE.tmp.$$" 2>/dev/null \
    && mv -f "$NETCHECK_FILE.tmp.$$" "$NETCHECK_FILE" 2>/dev/null \
    || rm -f "$NETCHECK_FILE.tmp.$$" 2>/dev/null
}
cmd_ts_ping() {
  _peer=${2:-}
  [ -z "$_peer" ] && { echo "__TS_PING_NOPEER__"; return 1; }
  # concord 模式没有 tailscaled CLI，改用 socks 代理做 TCP 可达性探测，
  # 结果语义一致（能否连上该 tailnet 地址），只是不返回 ICMP 延迟。
  if concord_running 2>/dev/null; then
    _port=${3:-}
    _ok=0
    for _p in ${_port:-3100 3000 2222 443 80}; do
      _t=$(date +%s%N 2>/dev/null)
      if curl -s -m 5 --socks5-hostname "127.0.0.1:$(get_mixed_port)" \
           -o /dev/null "telnet://$_peer:$_p" 2>/dev/null \
         || curl -s -m 5 --socks5-hostname "127.0.0.1:$(get_mixed_port)" \
           -o /dev/null --connect-timeout 5 "http://$_peer:$_p" 2>/dev/null; then
        echo "pong from $_peer:$_p via socks (tailnet reachable)"
        _ok=1
        break
      fi
    done
    if [ "$_ok" -eq 0 ]; then
      echo "ping $_peer: no response (tailnet 未登录或对端离线)"
      return 1
    fi
    return 0
  fi
  ts_cli ping --c 4 --timeout 5s "$_peer" 2>/dev/null | head -10
}
# v8.2: ping 也要 5~20 秒，同样后台落盘（首行时间戳 + 目标 + 输出）
PING_FILE=/data/local/tmp/ts_ping.txt
cmd_ts_ping_bg() {
  _peer=${2:-}
  [ -z "$_peer" ] && { echo "__TS_PING_NOPEER__"; return 1; }
  setsid sh "$0" ts-ping-save "$_peer" </dev/null >/dev/null 2>&1 &
  echo started
}
cmd_ts_ping_save() {
  _peer=${2:-}
  _r=$(cmd_ts_ping "$@" | head -10)
  { printf '%s\n' "$(date +%s)"; printf '%s\n' "$_peer"; printf '%s\n' "$_r"; } > "$PING_FILE.tmp.$$" 2>/dev/null \
    && mv -f "$PING_FILE.tmp.$$" "$PING_FILE" 2>/dev/null \
    || rm -f "$PING_FILE.tmp.$$" 2>/dev/null
}

# ---- v7.4: tailscale/tailscaled 版本检查/更新 ----
TS_DIR=/data/adb/tailscale
ts_cur() {
  # concord 的组网是内置 tsnet，版本跟核心一致
  if concord_running 2>/dev/null; then
    echo "tsnet(concord)"
    return 0
  fi
  "$TS_DIR/tailscale" version 2>/dev/null | head -1 | sed -n 's/^\([0-9][0-9.]*\).*/\1/p'
}
ts_latest() {
  _px="http://127.0.0.1:$(get_mixed_port)"
  curl -sI -m 25 -x "$_px" https://github.com/tailscale/tailscale/releases/latest 2>/dev/null \
    | sed -n 's/.*[Ll]ocation: .*\/tag\/v\([^[:space:]]*\).*/\1/p' | head -1
}
cmd_ts_check() {
  _cur=$(ts_cur)
  [ -n "$_cur" ] || { echo "__TS_NOCUR__"; return 1; }
  _tag=$(ts_latest)
  if [ -z "$_tag" ]; then
    echo "__TS_NETFAIL__"
    return 1
  fi
  if [ "$_tag" = "$_cur" ]; then
    echo "LATEST $_cur"
  else
    echo "NEW $_tag $_cur"
  fi
}
cmd_ts_update() {
  _tag=$(ts_latest)
  [ -n "$_tag" ] || { echo "__TS_NETFAIL__"; return 1; }
  _px="http://127.0.0.1:$(get_mixed_port)"
  _work=/data/local/tmp/ts_upd.$$
  _bdir=$TS_DIR/backup_$(date +%s)
  _name="tailscale_${_tag}_arm64.tgz"
  # tailscale 的 GitHub release 不带二进制资产，官方在 pkgs.tailscale.com 分发
  _src="https://pkgs.tailscale.com/stable"
  mkdir -p "$_work" 2>/dev/null
  _ok=0
  for _try in 1 2 3; do
    rm -f "$_work/$_name" 2>/dev/null
    if curl -sL -m 600 -x "$_px" "$_src/$_name" -o "$_work/$_name" 2>/dev/null && [ -s "$_work/$_name" ]; then
      if tar -xzf "$_work/$_name" -C "$_work" 2>/dev/null; then _ok=1; log "tailscale downloaded from $_src (try $_try)"; break; fi
    fi
    sleep 2
  done
  if [ "$_ok" -ne 1 ]; then
    rm -rf "$_work" 2>/dev/null
    echo "__TS_DLFAIL__"
    return 1
  fi
  _bin=$(find "$_work" -name tailscaled -type f 2>/dev/null | head -1)
  _cli=$(find "$_work" -name tailscale -type f 2>/dev/null | head -1)
  if [ -z "$_bin" ] || [ -z "$_cli" ]; then
    rm -rf "$_work" 2>/dev/null
    echo "__TS_BAD__"
    return 1
  fi
  chmod 755 "$_bin" "$_cli" 2>/dev/null
  _v=$("$_bin" --version 2>/dev/null | head -1 | sed -n 's/^\([0-9][0-9.]*\).*/\1/p')
  if [ -z "$_v" ]; then
    rm -rf "$_work" 2>/dev/null
    echo "__TS_BAD__"
    return 1
  fi
  # 备份旧二进制
  mkdir -p "$_bdir" 2>/dev/null
  cp -f "$TS_DIR/tailscale" "$_bdir/tailscale" 2>/dev/null
  cp -f "$TS_DIR/tailscaled" "$_bdir/tailscaled" 2>/dev/null
  cp -f "$_bin" "$TS_DIR/tailscaled" 2>/dev/null
  cp -f "$_cli" "$TS_DIR/tailscale" 2>/dev/null
  chmod 755 "$TS_DIR/tailscaled" "$TS_DIR/tailscale" 2>/dev/null
  rm -rf "$_work" 2>/dev/null
  log "tailscaled updated to $_v, restarting"
  # 重启 tailscaled（杀掉 1080 的进程，服务会自动拉起新二进制）
  _p=$(ss -ltnp 2>/dev/null | grep ":1080 " | sed -n 's/.*pid=\([0-9]*\).*/\1/p' | head -1)
  [ -n "$_p" ] && kill -TERM "$_p" 2>/dev/null
  _up=0
  for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    sleep 1
    if ss -ltn 2>/dev/null | grep -q ":1080 "; then _up=1; break; fi
  done
  if [ "$_up" -ne 1 ]; then
    log "tailscaled $_v failed, rolling back"
    [ -f "$_bdir/tailscaled" ] && cp -f "$_bdir/tailscaled" "$TS_DIR/tailscaled" 2>/dev/null
    [ -f "$_bdir/tailscale" ] && cp -f "$_bdir/tailscale" "$TS_DIR/tailscale" 2>/dev/null
    echo "__TS_ROLLBACK__"
    return 1
  fi
  find "$TS_DIR" -maxdepth 1 -name 'backup_*' -mtime +7 -exec rm -rf {} + 2>/dev/null
  rm -f /data/local/tmp/ts_update_check_ts 2>/dev/null
  echo "__TS_OK__ $_v"
  return 0
}
cmd_ts_update_bg() {
  ( setsid sh "$0" tailscale-update > /data/local/tmp/ts_tailscale_update.log 2>&1 ) &
  echo started
}

# ---- v7.2: mihomo 内核版本检查/更新 ----
kernel_cur() {
  # concord 模式下「内核」就是 concord 本身
  if concord_running 2>/dev/null; then
    curl -s -m 3 http://127.0.0.1:9090/version 2>/dev/null \
      | sed -n 's/.*"version":"\([^"]*\)".*/\1/p' | head -1
    return 0
  fi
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
  # 先停旧内核再换二进制：否则旧进程的 exe 变成 "...(deleted)"，
  #   依赖 readlink 的进程查找会失准，出现「新内核空等、旧内核仍占 7890」。
  #   停止失败不阻断；随后失败路径会把刚停掉的内核拉回来。
  stop_mihomo >/dev/null 2>&1
  mv -f "$_tmp" "$MH/mihomo" 2>/dev/null || {
    rm -f "$_tmp.gz"
    start_mihomo >/dev/null 2>&1
    echo "__KERNEL_BAD__"
    return 1
  }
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
  rm -f /data/local/tmp/ts_update_check_ts 2>/dev/null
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

# ---- v0.9.4-alpha.1: concord 内核更新 ----
# concord 是三件套：FlClashCore(Rust) + libconcord_tsnet.so(Go c-shared) + 私有 glibc。
# 上游只发整包 deb，core 与 tsnet 之间有 cts_abi_version 与共享内存布局校验，
#   必须同一批替换，单独换 core 会崩或直接拒载。
CC_DIR=$M/concord
CC_BIN=$CC_DIR/FlClashCore
CC_TSNET=$CC_DIR/lib/libconcord_tsnet.so
CC_LIBC=$CC_DIR/lib/libc.so.6
CC_META=$CC_DIR/installed.meta
CC_REPO=concord-net/FlClash

cc_installed_tag() {
  [ -f "$CC_META" ] || return 0
  sed -n 's/^TAG=//p' "$CC_META" 2>/dev/null | head -1 | tr -d ' \r'
}
# core 的 sha256：31MB 现算要两三秒，用 installed.meta 缓存，按 core 的 mtime 失效
cc_core_sha() {
  [ -f "$CC_BIN" ] || return 0
  _mt=$(stat -c %Y "$CC_BIN" 2>/dev/null); [ -z "$_mt" ] && _mt=0
  if [ -f "$CC_META" ]; then
    _c=$(sed -n 's/^SHA256=//p' "$CC_META" 2>/dev/null | head -1 | tr -d ' \r')
    _cmt=$(sed -n 's/^COREMTIME=//p' "$CC_META" 2>/dev/null | head -1 | tr -d ' \r')
    if [ -n "$_c" ] && [ "${_cmt:-}" = "$_mt" ]; then echo "$_c"; return 0; fi
  fi
  sha256sum "$CC_BIN" 2>/dev/null | awk '{print $1}'
}
# 取 ELF 里要求的最高 GLIBC 符号版本（2.39 这种）
cc_elf_glibc() {
  _s=$(busybox strings "$1" 2>/dev/null)
  _v=$(echo "$_s" | grep -oE 'GLIBC_2\.[0-9]+' | sed 's/^GLIBC_2\.//' | sort -un | tail -1)
  [ -n "$_v" ] && echo "2.$_v"
}
cc_glibc_num() { echo "$1" | awk -F. '{printf "%d%d", $1, $2}'; }
# releases.atom 不走 GitHub API，不会撞限流；第 1 个 title 是栏目名，第 2 个才是最新 tag
# [FIX 2026-12-21] 单次 20s 超时没拉到时直接判 NETFAIL。改成 30s 超时 + 最多尝试 3 次
#   （重试 2 次），失败时往 stderr 写 __CC_RETRY__ n，界面据此提示"版本获取失败，正在重试 n/2 次"。
#   调用方可用 CC_TAG_TRIES / CC_TAG_TIMEOUT 覆盖（ts-mcp-service 轮询要短超时，传 1 次/20s）。
cc_latest_tag() {
  _cct=0; _ccn=3; _ccto=30
  [ -n "${CC_TAG_TRIES:-}" ] && _ccn=$CC_TAG_TRIES
  [ -n "${CC_TAG_TIMEOUT:-}" ] && _ccto=$CC_TAG_TIMEOUT
  while [ "$_cct" -lt "$_ccn" ]; do
    _cct=$((_cct+1))
    _tag=$(curl -s -m "$_ccto" https://github.com/$CC_REPO/releases.atom 2>/dev/null \
      | tr '<' '\n' | sed -n 's/^title>//p' | sed -n '2p' | tr -d ' \r')
    if [ -n "$_tag" ]; then echo "$_tag"; return 0; fi
    if [ "$_cct" -lt "$_ccn" ]; then
      echo "__CC_RETRY__ $_cct" >&2
      sleep 3
    fi
  done
  return 1
}

cmd_concord_info() {
  echo "CUR=$(kernel_cur)"
  echo "TAG=$(cc_installed_tag)"
  echo "SHA=$(cc_core_sha)"
  echo "SIZE=$(stat -c %s "$CC_BIN" 2>/dev/null || echo 0)"
  echo "TSNETSIZE=$(stat -c %s "$CC_TSNET" 2>/dev/null || echo 0)"
  echo "GLIBCNEED=$(cc_elf_glibc "$CC_BIN")"
  echo "GLIBCHAVE=$(cc_elf_glibc "$CC_LIBC")"
}

cmd_concord_check() {
  concord_running 2>/dev/null || { echo "__CC_NOINST__"; return 1; }
  _tag=$(cc_latest_tag)
  [ -n "$_tag" ] || { echo "__CC_NETFAIL__"; return 1; }
  _cur=$(cc_installed_tag)
  if [ "$_tag" = "$_cur" ]; then
    echo "LATEST $(kernel_cur) $_tag"
  else
    echo "NEW $_tag ${_cur:-unknown} $(kernel_cur)"
  fi
}

# [FIX 2026-12-19] 检查更新改后台。
#   界面原来直接同步 run('proxy.sh concord-check', 30000)：ksu.exec 是阻塞的，
#   而 cc_latest_tag 要联网拉 GitHub release（最长 25 秒），这段时间整个 WebView
#   完全冻死，点一次「检查」界面就卡住几十秒。改为后台执行 + 结果文件轮询，
#   和 setProxyMode 的 mode-bg 是同一套做法。
# [FIX 2026-12-19] 应用列表后台生成。
#   界面原来同步跑 applabels.sh + pm list packages（超时给了 90 秒）：只要打开
#   「排除应用」页，ksu.exec 就把整个 WebUI 冻住，最长能卡一分半。
#   改为后台写文件，界面轮询读取，页面秒开。
cmd_apps_bg() {
  _out=/data/local/tmp/ts_apps_ui.txt
  rm -f "$_out" 2>/dev/null
  nohup setsid sh -c "sh '$M/scripts/applabels.sh' > '$_out' 2>&1; echo '@@SYS@@' >> '$_out'; pm list packages -s 2>/dev/null | sed 's/^package://' | sort >> '$_out'; echo __DONE__ >> '$_out'" >/dev/null 2>&1 < /dev/null &
  echo started
}

cmd_concord_check_bg() {
  rm -f /data/local/tmp/ts_cc_check 2>/dev/null
  nohup setsid sh -c "sh '$M/config/proxy.sh' concord-check > /data/local/tmp/ts_cc_check 2>&1; echo __DONE__ >> /data/local/tmp/ts_cc_check" >/dev/null 2>&1 < /dev/null &
  echo started
}

cmd_concord_update() {
  _tag=$(cc_latest_tag)
  [ -n "$_tag" ] || { echo "__CC_NETFAIL__"; return 1; }
  _tmp=/data/local/tmp/cc_upd.$$
  rm -rf "$_tmp" 2>/dev/null
  mkdir -p "$_tmp" 2>/dev/null || { echo "__CC_IOFAIL__"; return 1; }

  _ver=${_tag#v}
  _name="FlClash-${_ver}-linux-arm64.deb"
  # [FIX 2026-12-18] GitHub 会把 tag 里的 "+" 在 asset 文件名里换成 "."：
  #   tag v0.9.7-pre.1+1 → FlClash-0.9.7-pre.1.1-linux-arm64.deb。
  #   直接拼 URL 会 404（下载到 9 字节的错误页 → 校验失败）。
  #   这里优先问 release API 要真实下载地址，拿不到再按 "+→." 回退拼接。
  _name_alt="FlClash-$(printf '%s' "$_ver" | tr '+' '.')-linux-arm64.deb"
  _tag_enc=$(printf '%s' "$_tag" | sed 's/+/%2B/g')
  _gh=$(curl -s -m 20 "https://api.github.com/repos/$CC_REPO/releases/tags/$_tag_enc" 2>/dev/null \
    | tr ',' '\n' | grep -oE '"browser_download_url":"[^"]*linux-arm64\.deb"' | head -1 \
    | sed -E 's/.*"browser_download_url":"//; s/"$//')
  if [ -z "$_gh" ]; then
    # tag 里的 + 在 URL 里要编码成 %2B，文件名里的 + 要变成 .
    _gh="https://github.com/$CC_REPO/releases/download/$_tag_enc/$_name_alt"
  fi
  log "concord update -> $_tag ($(basename "$_gh" 2>/dev/null || echo "$_name"))"
  _ok=0
  for _base in "$_gh" "https://ghfast.top/$_gh" "https://ghproxy.net/$_gh"; do
    rm -f "$_tmp/deb" "$_tmp/http" 2>/dev/null
    # [FIX 2026-12-21] 下载改成后台 curl + 每秒看文件大小，往 stdout 写
    #   __CC_PROGRESS__ pct，界面就能显示"下载进度 xx%"。总大小先 HEAD 取
    #   Content-Length；拿不到就只报 0%，不影响下载本身。
    _total=$(curl -sIL -m 20 "$_base" 2>/dev/null | tr -d '\r' \
      | awk 'tolower($1)=="content-length:"{l=$2} END{print l+0}')
    curl -sL -m 300 -w '%{http_code}' "$_base" -o "$_tmp/deb" > "$_tmp/http" 2>/dev/null &
    _cpid=$!
    _last=-1
    while kill -0 "$_cpid" 2>/dev/null; do
      _sz=$(stat -c %s "$_tmp/deb" 2>/dev/null | tr -cd '0-9'); [ -z "$_sz" ] && _sz=0
      _pct=0
      [ "$_total" -gt 0 ] && _pct=$((_sz * 100 / _total))
      [ "$_pct" -gt 100 ] && _pct=100
      if [ "$_total" -gt 0 ] && [ "$_pct" -ne "$_last" ]; then
        echo "__CC_PROGRESS__ $_pct"
        _last=$_pct
      fi
      sleep 1
    done
    wait "$_cpid" 2>/dev/null
    _http=$(cat "$_tmp/http" 2>/dev/null | tr -cd '0-9')
    _sz=$(stat -c %s "$_tmp/deb" 2>/dev/null | tr -cd '0-9')
    # deb 至少几 MB；404 页面只有几字节，之前没查状态码会把它当安装包
    if [ "$_http" = "200" ] && [ -n "$_sz" ] && [ "$_sz" -gt 1000000 ]; then
      log "concord: got deb from $_base ($_sz bytes)"
      _ok=1; break
    fi
    log "concord: download failed http=$_http size=${_sz:-0} from $_base"
  done
  if [ "$_ok" -ne 1 ]; then
    rm -rf "$_tmp" 2>/dev/null
    echo "__CC_DLFAIL__"
    return 1
  fi

  # deb 是 ar 归档；Android 没有 ar/xz，用 busybox 的 applet 解
  ( cd "$_tmp" && busybox ar x deb ) 2>/dev/null
  if [ ! -s "$_tmp/data.tar.xz" ]; then
    rm -rf "$_tmp" 2>/dev/null
    echo "__CC_BAD__"
    return 1
  fi
  mkdir -p "$_tmp/root" 2>/dev/null
  busybox unxz -c "$_tmp/data.tar.xz" > "$_tmp/data.tar" 2>/dev/null \
    && busybox tar -xf "$_tmp/data.tar" -C "$_tmp/root" 2>/dev/null
  _newcore=$_tmp/root/opt/FlClash/FlClashCore
  _newts=$_tmp/root/opt/FlClash/libconcord_tsnet.so
  _mani=$_tmp/root/opt/FlClash/manifest.json
  if [ ! -s "$_newcore" ] || [ ! -s "$_newts" ]; then
    rm -rf "$_tmp" 2>/dev/null
    echo "__CC_BAD__"
    return 1
  fi
  # 用包内 manifest.json 的官方 sha256 校验 core，确认下载完整没被替换
  _expect=$(sed -n 's/.*"coreSha256":"\([0-9a-f]\{64\}\)".*/\1/p' "$_mani" 2>/dev/null | head -1)
  _got=$(sha256sum "$_newcore" 2>/dev/null | awk '{print $1}')
  if [ -n "$_expect" ] && [ "$_expect" != "$_got" ]; then
    log "concord: manifest mismatch got=$_got want=$_expect"
    rm -rf "$_tmp" 2>/dev/null
    echo "__CC_BAD__"
    return 1
  fi
  # 只有 FlClash 前端升版、内核没变：只刷新标记，不动二进制
  _old=$(cc_core_sha)
  if [ "$_got" = "$_old" ]; then
    _mt=$(stat -c %Y "$CC_BIN" 2>/dev/null); [ -z "$_mt" ] && _mt=0
    printf 'TAG=%s\nSHA256=%s\nCOREMTIME=%s\nUPDATED=%s\n' \
      "$_tag" "$_got" "$_mt" "$(date +%s)" > "$CC_META" 2>/dev/null
    rm -rf "$_tmp" 2>/dev/null
    log "concord: core unchanged, tag -> $_tag"
    echo "__CC_SAME__ $_tag"
    return 0
  fi
  # glibc 门槛：上游按新发行版编译后可能要求更高符号版本，现带 libc 够不着就别动
  _need=$(cc_elf_glibc "$_newcore")
  _have=$(cc_elf_glibc "$CC_LIBC")
  if [ -n "$_need" ] && [ -n "$_have" ]; then
    if [ "$(cc_glibc_num "$_need")" -gt "$(cc_glibc_num "$_have")" ]; then
      log "concord: needs glibc $_need, bundle has $_have"
      rm -rf "$_tmp" 2>/dev/null
      echo "__CC_GLIBC__ $_need $_have"
      return 1
    fi
  fi

  _bd=$CC_DIR/backup-$(date +%Y%m%d-%H%M%S)
  mkdir -p "$_bd" 2>/dev/null
  cp -f "$CC_BIN" "$_bd/FlClashCore" 2>/dev/null
  cp -f "$CC_TSNET" "$_bd/libconcord_tsnet.so" 2>/dev/null
  sh "$CC_CTL" stop >/dev/null 2>&1
  cp -f "$_newcore" "$CC_BIN" 2>/dev/null && chmod 755 "$CC_BIN" 2>/dev/null
  cp -f "$_newts" "$CC_TSNET" 2>/dev/null && chmod 755 "$CC_TSNET" 2>/dev/null
  rm -rf "$_tmp" 2>/dev/null
  sh "$CC_CTL" start >> "$LOG" 2>&1

  _up=0; _i=0
  while [ "$_i" -lt 25 ]; do
    if curl -s -m 2 http://127.0.0.1:9090/version >/dev/null 2>&1; then _up=1; break; fi
    sleep 1; _i=$((_i+1))
  done
  if [ "$_up" -ne 1 ]; then
    log "concord: new core did not come up, rolling back"
    sh "$CC_CTL" stop >/dev/null 2>&1
    cp -f "$_bd/FlClashCore" "$CC_BIN" 2>/dev/null
    cp -f "$_bd/libconcord_tsnet.so" "$CC_TSNET" 2>/dev/null
    chmod 755 "$CC_BIN" "$CC_TSNET" 2>/dev/null
    sh "$CC_CTL" start >> "$LOG" 2>&1
    echo "__CC_ROLLBACK__"
    return 1
  fi
  _mt=$(stat -c %Y "$CC_BIN" 2>/dev/null); [ -z "$_mt" ] && _mt=0
  printf 'TAG=%s\nSHA256=%s\nCOREMTIME=%s\nUPDATED=%s\n' \
    "$_tag" "$_got" "$_mt" "$(date +%s)" > "$CC_META" 2>/dev/null
  # 内核备份每份约 48MB，只留最近 3 份
  ls -1dt "$CC_DIR"/backup-* 2>/dev/null | tail -n +4 | while read -r _oldb; do
    [ -d "$_oldb" ] && rm -rf "$_oldb" 2>/dev/null
  done
  rm -f /data/local/tmp/ts_update_check_ts 2>/dev/null
  log "concord updated: $_tag $(echo "$_got" | cut -c1-12)"
  echo "__CC_OK__ $(kernel_cur) $_tag"
  return 0
}
cmd_concord_update_bg() {
  ( setsid sh "$0" concord-update > /data/local/tmp/ts_concord_update.log 2>&1 ) &
  echo started
}

# ---- v9.2: 订阅信息（核心 REST /providers/proxies）----
# 机场普遍把「剩余流量」「套餐到期」做成信息节点塞在订阅里。从核心 API 取，
#   拿到的是核心实际加载的结果，比解析 sub.yaml 更准（文件可能还没刷新）。
# 键名踩坑记录：路径必须是 /providers/proxies，只写 /providers 是 404。
cmd_subinfo() {
  _j=$(curl -s -m 4 http://127.0.0.1:9090/providers/proxies 2>/dev/null)
  if [ -z "$_j" ]; then echo "__NO_API__"; return 1; fi
  # 每个节点都带 provider-name，用它统计节点数最稳
  _n=$(echo "$_j" | grep -o '"provider-name":"[^"]*"' | wc -l | tr -d ' ')
  _tr=$(echo "$_j" | grep -oE '"name":"[^"]*(流量|剩余)[^"]*"' | head -1 \
        | sed 's/^"name":"//; s/"$//')
  _ex=$(echo "$_j" | grep -oE '"name":"[^"]*(到期|过期|有效期)[^"]*"' | head -1 \
        | sed 's/^"name":"//; s/"$//')
  printf 'COUNT=%s\nTRAFFIC=%s\nEXPIRE=%s\n' "${_n:-0}" "$_tr" "$_ex"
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

# ---- v8.3: 数据同步间隔（页面「全局 → 数据同步间隔」）----
SYNC_CONF=$PD/sync.conf
RULE_DIR=$PD/rules
# ---- v8.5: 规则读写 + 热重载（不重启进程，不断网）----
cmd_rules_get() {
  mkdir -p "$RULE_DIR" 2>/dev/null
  for _f in custom direct proxy reject disabled; do
    echo "@@FILE:$_f@@"
    [ -f "$RULE_DIR/$_f.list" ] && cat "$RULE_DIR/$_f.list" 2>/dev/null
  done
}
cmd_rules_save() {   # $2=名称 $3=base64 正文
  _n=${2:-}; _b=${3:-}
  case "$_n" in custom|direct|proxy|reject|disabled) ;; *) echo "__RULES_BADNAME__"; return 1 ;; esac
  mkdir -p "$RULE_DIR" 2>/dev/null
  _t="$RULE_DIR/$_n.list.tmp.$$"
  printf '%s' "$_b" | base64 -d > "$_t" 2>/dev/null
  if [ ! -f "$_t" ]; then echo "__RULES_BADB64__"; return 1; fi
  # 单文件最多 200 行，防止规则爆炸拖慢匹配
  if [ "$(wc -l < "$_t" 2>/dev/null || echo 0)" -gt 200 ]; then
    head -n 200 "$_t" > "$_t.cut" 2>/dev/null && mv -f "$_t.cut" "$_t"
  fi
  mv -f "$_t" "$RULE_DIR/$_n.list" 2>/dev/null || { rm -f "$_t"; echo "__RULES_IOFAIL__"; return 1; }
  log "rules saved: $_n ($(grep -c . "$RULE_DIR/$_n.list" 2>/dev/null) lines)"
  echo "__RULES_SAVED__"
}
reload_mihomo() {
  [ -f "$CFG" ] && cp -f "$CFG" "$CFG.bak" 2>/dev/null
  gen_config || { [ -f "$CFG.bak" ] && cp -f "$CFG.bak" "$CFG"; echo "__RELOAD_GENFAIL__"; return 1; }
  _code=$(curl -s -m 12 -o /dev/null -w '%{http_code}' -X PUT "http://127.0.0.1:9090/configs?force=true"     -H "Content-Type: application/json" -d '{"path":""}' 2>/dev/null)
  case "$_code" in
    200|204) log "config reloaded (hot)"; echo "__RELOAD_OK__" ;;
    *)
      log "hot reload failed ($_code), rolling back and restarting"
      [ -f "$CFG.bak" ] && cp -f "$CFG.bak" "$CFG"
      restart_mihomo >/dev/null 2>&1
      echo "__RELOAD_ROLLBACK__"
      ;;
  esac
}
# v8.7: 后台切模式（同步跑要 10~20 秒，页面会被冻住）
cmd_mode_bg() {
  _m=${2:-}
  case "$_m" in rule|global|direct|tailscale) ;; *) echo "__MODE_BAD__"; return 1 ;; esac
  rm -f /data/local/tmp/ts_mode_done 2>/dev/null
  setsid sh -c "sh '$0' mode '$_m' >/dev/null 2>&1; printf '%s\n' '$_m' > /data/local/tmp/ts_mode_done" </dev/null >/dev/null 2>&1 &
  echo started
}
cmd_set_sync() {
  shift
  mkdir -p "$PD" 2>/dev/null
  [ -f "$SYNC_CONF" ] || : > "$SYNC_CONF" 2>/dev/null
  _n=0
  for kv in "$@"; do
    k=${kv%%=*}; v=${kv#*=}
    case "$v" in ''|*[!0-9]*) continue ;; esac
    case "$k" in HEALTH|TAILNET|GROUP_DELAY|ESCAPED|UPDATE_CHECK|NETCHECK) ;; *) continue ;; esac
    [ "$v" -lt 10 ] && v=10
    [ "$v" -gt 86400 ] && v=86400
    if grep -q "^$k=" "$SYNC_CONF" 2>/dev/null; then
      sed -i "s/^$k=.*/$k=$v/" "$SYNC_CONF" 2>/dev/null
    else
      printf '%s=%s\n' "$k" "$v" >> "$SYNC_CONF" 2>/dev/null
    fi
    _n=$((_n+1))
  done
  log "sync intervals updated ($_n)"
  echo "__SYNC_OK__"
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

# ---- 广告源管理（concord rule-providers）----
# [2026-12-25] concord 的 rule-providers 只认 domain/ipcidr 两种 behavior，
#   format 支持 yaml/text/mrs。源列表用行格式存（id|名称|URL|behavior|format|
#   interval|启用|备注），前端做增删改，ts-concord-service.sh 启动时读它
#   生成 rule-providers 段 —— 这样 UI 里加的源不用改模板。
# ---- 逃逸审核（concord 的 REJECT 记录）----
# [2026-12-25] concord 在 log-level: info 下会打
#   [INFO] [TCP] <src> --> <域名>:<port> match RuleSet(x) using REJECT
#   从这里增量提取域名，去重计数，供 UI 人工审核（转正 / 忽略 / 删除）。
#   三个列表：
#     escaped.list            待审核（域名|次数|首次时间）
#     escaped-confirmed.list  已转正（会生成 DOMAIN-SUFFIX,...,PROXY 放行规则）
#     escaped-ignored.list    已忽略（不再提示）
ADBLOCK_DIR=$PD/adblock
ESC_PENDING=$ADBLOCK_DIR/escaped.list
ESC_CONFIRMED=$ADBLOCK_DIR/escaped-confirmed.list
ESC_IGNORED=$ADBLOCK_DIR/escaped-ignored.list
ESC_OFF=/data/local/tmp/ts_escaped_off

cmd_escaped_collect() {
  _log=/data/local/tmp/ts-concord.log
  mkdir -p "$ADBLOCK_DIR" 2>/dev/null
  [ -f "$_log" ] || { echo "__ESC_OK__"; return 0; }
  _sz=$(wc -c < "$_log" 2>/dev/null | tr -cd '0-9'); [ -z "$_sz" ] && _sz=0
  _off=$(cat "$ESC_OFF" 2>/dev/null | tr -cd '0-9'); [ -z "$_off" ] && _off=0
  [ "$_sz" -lt "$_off" ] && _off=0
  if [ "$_sz" -gt "$_off" ]; then
    tail -c +$((_off+1)) "$_log" 2>/dev/null \
      | grep 'using REJECT' \
      | sed -n 's/.*--> \([^:]*\):[0-9]*.*/\1/p' \
      | sort -u > /data/local/tmp/.esc.$$ 2>/dev/null
    if [ -s /data/local/tmp/.esc.$$ ]; then
      _now=$(date +%s)
      while IFS= read -r _d; do
        [ -n "$_d" ] || continue
        # 已确认 / 已忽略的不再进待审
        grep -qxF "$_d" "$ESC_CONFIRMED" 2>/dev/null && continue
        grep -qxF "$_d" "$ESC_IGNORED" 2>/dev/null && continue
        # [FIX 2026-12-25] 原来用 sed 正则 `^${_d}|...`，而 $_d 是日志里抽出来的
        #   域名，`.` 在正则里是通配符：待审列表里同时有 a.example.com 和
        #   axexamplexcom 时，查前者会命中后者，计数被写错。改用 awk 按字段
        #   精确比对（$1==d 是字符串相等，不走正则）。
        _old=$(awk -F'|' -v d="$_d" '$1==d{print $2; exit}' "$ESC_PENDING" 2>/dev/null)
        if [ -n "$_old" ]; then
          _n=$((_old+1))
          awk -F'|' -v OFS='|' -v d="$_d" -v n="$_n" '$1==d{$2=n} {print}' \
            "$ESC_PENDING" > /data/local/tmp/.esc2.$$ 2>/dev/null \
            && mv -f /data/local/tmp/.esc2.$$ "$ESC_PENDING" 2>/dev/null
        else
          printf '%s|1|%s\n' "$_d" "$_now" >> "$ESC_PENDING" 2>/dev/null
        fi
      done < /data/local/tmp/.esc.$$
    fi
    rm -f /data/local/tmp/.esc.$$ /data/local/tmp/.esc2.$$ 2>/dev/null
  fi
  printf '%s\n' "$_sz" > "$ESC_OFF" 2>/dev/null
  echo "__ESC_OK__"
}

cmd_escaped_list() {
  echo "==PENDING=="
  [ -f "$ESC_PENDING" ] && cat "$ESC_PENDING"
  echo "==CONFIRMED=="
  [ -f "$ESC_CONFIRMED" ] && cat "$ESC_CONFIRMED"
  echo "==IGNORED=="
  [ -f "$ESC_IGNORED" ] && cat "$ESC_IGNORED"
}

# 审核动作：confirm（转正，加放行规则）/ ignore（忽略）/ drop（删除）
cmd_escaped_action() {
  _d=${2:-}; _act=${3:-}
  [ -n "$_d" ] || { echo "__ESC_BAD__"; return 1; }
  mkdir -p "$ADBLOCK_DIR" 2>/dev/null
  # 用 grep -v 重写列表：sed 的 \|^pat|d 里 $d 会被 shell 当变量展开，踩过
  _t1=/data/local/tmp/.esc_a.$$; _t2=/data/local/tmp/.esc_b.$$
  case "$_act" in
    confirm)
      grep -qxF "$_d" "$ESC_CONFIRMED" 2>/dev/null || printf '%s\n' "$_d" >> "$ESC_CONFIRMED"
      grep -v "^${_d}|" "$ESC_PENDING" > "$_t1" 2>/dev/null && mv -f "$_t1" "$ESC_PENDING"
      grep -v "^${_d}$" "$ESC_IGNORED" > "$_t2" 2>/dev/null && mv -f "$_t2" "$ESC_IGNORED"
      ;;
    ignore)
      grep -qxF "$_d" "$ESC_IGNORED" 2>/dev/null || printf '%s\n' "$_d" >> "$ESC_IGNORED"
      grep -v "^${_d}|" "$ESC_PENDING" > "$_t1" 2>/dev/null && mv -f "$_t1" "$ESC_PENDING"
      ;;
    drop)
      grep -v "^${_d}|" "$ESC_PENDING" > "$_t1" 2>/dev/null && mv -f "$_t1" "$ESC_PENDING"
      ;;
    *)
      echo "__ESC_BAD__"; return 1 ;;
  esac
  rm -f "$_t1" "$_t2" 2>/dev/null
  log "escaped: $_d -> $_act"
  echo "__ESC_OK__"
}

# ---- 局域网（allow-lan）与虚拟网卡（tun.enable）----
# [2026-12-25] concord 模式下这两项直接写在 config/concord.yaml 里：
#   allow-lan: true        允许局域网设备把本机当代理（配合 bind-address: "*"）
#   tun: { enable: true }  虚拟网卡开关（关掉只剩 SOCKS5 端口代理，不改路由）
#   mihomo 时代的 cmd_set_tun 在 concord 下第一行就 return，改不了任何东西。
_concord_cfg() { printf "%s\n" "$M/config/concord.yaml"; }

cmd_lan_get() {
  _f=$(_concord_cfg)
  if grep -q '^[[:space:]]*allow-lan:[[:space:]]*true' "$_f" 2>/dev/null; then echo 1; else echo 0; fi
}

cmd_lan_set() {
  _en=${2:-1}
  case "$_en" in 0|1) ;; *) _en=1 ;; esac
  _f=$(_concord_cfg)
  [ -f "$_f" ] || { echo "__LAN_BAD__"; return 1; }
  _v=false; [ "$_en" = 1 ] && _v=true
  if grep -q '^allow-lan:' "$_f" 2>/dev/null; then
    sed -i "s|^allow-lan:.*|allow-lan: $_v|" "$_f"
  else
    sed -i "1i allow-lan: $_v" "$_f"
  fi
  log "allow-lan -> $_v"
  echo "__LAN_OK__"
}

cmd_tun_enable_get() {
  _f=$(_concord_cfg)
  _v=$(awk '/^tun:/{f=1;next} f&&/^[A-Za-z][A-Za-z0-9_-]*:/{f=0} f&&/^[[:space:]]+enable:/{print ($2=="true"?1:0); exit}' "$_f" 2>/dev/null)
  [ -z "$_v" ] && _v=1
  printf '%s\n' "$_v"
}

cmd_tun_enable_set() {
  _en=${2:-1}
  case "$_en" in 0|1) ;; *) _en=1 ;; esac
  _f=$(_concord_cfg)
  [ -f "$_f" ] || { echo "__TUNEN_BAD__"; return 1; }
  _v=false; [ "$_en" = 1 ] && _v=true
  _tmp=$_f.tmp.$$
  # 只改 tun: 段里的那个 enable，别把 dns.enable / sniffer.enable 一起改了
  if awk -v v="$_v" '
    /^tun:[[:space:]]*$/ { intun=1; print; next }
    intun && /^[A-Za-z][A-Za-z0-9_-]*:/ { intun=0 }
    intun && /^[[:space:]]+enable:/ { print "  enable: " v; next }
    { print }
  ' "$_f" > "$_tmp" 2>/dev/null && [ -s "$_tmp" ]; then
    mv -f "$_tmp" "$_f"
    log "tun.enable -> $_v"
    echo "__TUNEN_OK__"
  else
    rm -f "$_tmp" 2>/dev/null
    echo "__TUNEN_BAD__"
    return 1
  fi
}

ADBLOCK_FILE=$PD/adblock-sources.conf

cmd_adblock_sources() {
  [ -f "$ADBLOCK_FILE" ] || { echo "__ADBLOCK_EMPTY__"; return 0; }
  grep -v '^[[:space:]]*#' "$ADBLOCK_FILE" 2>/dev/null | grep -v '^[[:space:]]*$'
}

# 名称转 id：小写 + 非字母数字转横线 + 去首尾横线
# 名称转 id：小写 → 非 [a-z0-9] 转横线 → 合并连续横线 → 去首尾横线。
#   中文等多字节字符每个字节都会变成一个横线，不合并会得到 anti-ad------- 这种 id。
_adblock_id() {
  printf '%s' "$1" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9' '-' | tr -s '-' | sed 's/^-\+//; s/-\+$//'
}

cmd_adblock_source_add() {
  _n=${2:-}; _u=${3:-}
  _b=${4:-domain}; _f=${5:-yaml}; _i=${6:-86400}; _note=${7:-}
  [ -n "$_n" ] && [ -n "$_u" ] || { echo "__ADBLOCK_BAD__"; return 1; }
  case "$_b" in ipcidr) ;; *) _b=domain ;; esac
  case "$_f" in text|mrs) ;; *) _f=yaml ;; esac
  case "$_i" in ''|*[!0-9]*) _i=86400 ;; esac
  [ "$_i" -lt 300 ] && _i=300
  _id=$(_adblock_id "$_n")
  [ -n "$_id" ] || _id="src$(date +%s)"
  grep -q "^${_id}|" "$ADBLOCK_FILE" 2>/dev/null && _id="${_id}-$(date +%s)"
  mkdir -p "$PD" 2>/dev/null
  printf '%s|%s|%s|%s|%s|%s|1|%s\n' "$_id" "$_n" "$_u" "$_b" "$_f" "$_i" "$_note" >> "$ADBLOCK_FILE" 2>/dev/null \
    || { echo "__ADBLOCK_BAD__"; return 1; }
  log "adblock source added: $_id"
  echo "__ADBLOCK_OK__"
}

cmd_adblock_source_update() {
  _id=${2:-}
  # [FIX 2026-12-25] id 会拼进 grep 正则和 awk 字段比对，必须先限定字符集。
  #   原来只判非空：传个 `a.b` 进来，`^a.b|` 会匹配到 `axb|`，
  #   检查通过但 awk 的 $1==id 一行都改不到，接口却返回成功。
  case "$_id" in ''|*[!a-z0-9-]*) echo "__ADBLOCK_BAD__"; return 1 ;; esac
  _n=${3:-}; _u=${4:-}
  _b=${5:-domain}; _f=${6:-yaml}; _i=${7:-86400}; _en=${8:-1}; _note=${9:-}
  [ -f "$ADBLOCK_FILE" ] && grep -q "^${_id}|" "$ADBLOCK_FILE" 2>/dev/null \
    || { echo "__ADBLOCK_NOTFOUND__"; return 1; }
  case "$_b" in ipcidr) ;; *) _b=domain ;; esac
  case "$_f" in text|mrs) ;; *) _f=yaml ;; esac
  case "$_en" in 0|1) ;; *) _en=1 ;; esac
  case "$_i" in ''|*[!0-9]*) _i=86400 ;; esac
  _tmp=$ADBLOCK_FILE.tmp.$$
  awk -F'|' -v OFS='|' -v id="$_id" -v n="$_n" -v u="$_u" -v b="$_b" \
      -v f="$_f" -v i="$_i" -v en="$_en" -v nt="$_note" '
    $1==id { $2=n; $3=u; $4=b; $5=f; $6=i; $7=en; $8=nt }
    { print }
  ' "$ADBLOCK_FILE" > "$_tmp" 2>/dev/null \
    && mv -f "$_tmp" "$ADBLOCK_FILE" 2>/dev/null \
    || { rm -f "$_tmp"; echo "__ADBLOCK_BAD__"; return 1; }
  log "adblock source updated: $_id"
  echo "__ADBLOCK_OK__"
}

cmd_adblock_source_delete() {
  _id=${2:-}
  # [FIX 2026-12-25] 同 update：id 直接进 `grep -v "^${_id}|"`，
  #   含正则元字符时会误删别的源（数据丢失）。
  case "$_id" in ''|*[!a-z0-9-]*) echo "__ADBLOCK_BAD__"; return 1 ;; esac
  [ -f "$ADBLOCK_FILE" ] && grep -q "^${_id}|" "$ADBLOCK_FILE" 2>/dev/null \
    || { echo "__ADBLOCK_NOTFOUND__"; return 1; }
  _tmp=$ADBLOCK_FILE.tmp.$$
  if grep -v "^${_id}|" "$ADBLOCK_FILE" > "$_tmp" 2>/dev/null; then
    mv -f "$_tmp" "$ADBLOCK_FILE"
    log "adblock source deleted: $_id"
    echo "__ADBLOCK_OK__"
  else
    rm -f "$_tmp"
    echo "__ADBLOCK_BAD__"
    return 1
  fi
}

cmd_adblock_source_toggle() {
  _id=${2:-}; _en=${3:-}
  case "$_en" in 0|1) ;; *) _en=1 ;; esac
  # [FIX 2026-12-25] 同 update：id 限定字符集后再拼正则。
  case "$_id" in ''|*[!a-z0-9-]*) echo "__ADBLOCK_BAD__"; return 1 ;; esac
  [ -f "$ADBLOCK_FILE" ] && grep -q "^${_id}|" "$ADBLOCK_FILE" 2>/dev/null \
    || { echo "__ADBLOCK_NOTFOUND__"; return 1; }
  _tmp=$ADBLOCK_FILE.tmp.$$
  awk -F'|' -v OFS='|' -v id="$_id" -v en="$_en" '$1==id{$7=en} {print}' \
    "$ADBLOCK_FILE" > "$_tmp" 2>/dev/null \
    && mv -f "$_tmp" "$ADBLOCK_FILE" \
    || { rm -f "$_tmp"; echo "__ADBLOCK_BAD__"; return 1; }
  log "adblock source toggled: $_id -> $_en"
  echo "__ADBLOCK_OK__"
}

EXCLUDE_FILE=$PD/exclude-packages.conf
# [2026-12-18] 排除应用的实现方式：
#   concord standalone 核心不支持 tun.exclude-package / exclude-uid-range
#   （核心日志 "key is not supported by this core and is ignored"），
#   所以改走系统层：ip rule 按 uid 把指定应用的流量引到物理网卡表，
#   绕开 concord0（TUN）。这是 root 下唯一能按应用分流的手段。
EXCLUDE_STATE=/data/local/tmp/ts_exclude_rules
# 必须小于 netd 的 main 表规则（pref 10000），否则被 "from all lookup main" 先接走，
# 实测 14900 时流量仍进 concord0；9999 才能命中。
EXCLUDE_PREF=9999
# 找当前有默认路由的物理网卡表（WiFi / 移动数据表名不同）
exclude_phys_table() {
  # [FIX 2026-12-19] 原来只遍历硬编码的 wlan0/rmnet_data1..5，
  #   换机型或移动数据落在 rmnet_data0/ccmni0 时会整批排除规则失效（静默）。
  #   改为优先用 main 表默认路由的 dev，再用 /sys/class/net 兜底，最后才试旧名单。
  _dv=$(ip route show table main 2>/dev/null \
    | awk '$1=="default"{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  if [ -n "$_dv" ]; then
    case "$_dv" in
      concord*|tun*|dummy*|lo) : ;;   # TUN 不是物理出口，跳过
      *) ip route show table "$_dv" 2>/dev/null | grep -q '^default' && { echo "$_dv"; return 0; } ;;
    esac
  fi
  _cands=$(ls /sys/class/net 2>/dev/null)
  for _t in $_cands wlan0 rmnet_data0 rmnet_data1 rmnet_data2 rmnet_data3 rmnet_data4 rmnet_data5; do
    case "$_t" in concord*|tun*|dummy*|lo) continue ;; esac
    if ip route show table "$_t" 2>/dev/null | grep -q '^default'; then
      echo "$_t"
      return 0
    fi
  done
  return 1
}
# 清掉之前加的规则（按记录文件逐个删，避免误删 netd 的规则）
exclude_cleanup() {
  [ -f "$EXCLUDE_STATE" ] || return 0
  while IFS='|' read -r _u _tb; do
    [ -z "$_u" ] && continue
    ip rule del uidrange "$_u-$_u" lookup "$_tb" pref $EXCLUDE_PREF 2>/dev/null
  done < "$EXCLUDE_STATE"
  rm -f "$EXCLUDE_STATE" 2>/dev/null
}
# 按包名列表配置 ip rule；成功返回 0
apply_exclude_rules() {
  exclude_cleanup
  [ -s "$EXCLUDE_FILE" ] || return 0
  _tb=$(exclude_phys_table)
  if [ -z "$_tb" ]; then
    log "exclude: no physical route table (WiFi/data off?)"
    return 1
  fi
  # [FIX 2026-12-19] 原来对每个包名跑一次 `pm list packages -U <pkg>`。
  #   那是**子串**匹配：同时装了 com.foo.bar 和 com.foo.bar.lite 时会取到错的 uid，
  #   把排除规则挂到别的应用上（而且没有任何报错）。
  #   改成一次性全量导出 + 精确行比对，顺带把 N 次 pm 调用降为 1 次。
  _pm_all=$(pm list packages -U 2>/dev/null)
  : > "$EXCLUDE_STATE"
  _n=0
  while IFS= read -r _pkg; do
    _pkg=$(printf '%s' "$_pkg" | tr -d ' \r')
    [ -z "$_pkg" ] && continue
    # 包名里的 . 是正则元字符，先转义再做精确前缀匹配
    _pkg_re=$(printf '%s' "$_pkg" | sed 's/[.]/\\./g')
    _uid=$(printf '%s\n' "$_pm_all" \
      | sed -n "s/^package:${_pkg_re} uid:\([0-9][0-9]*\)\$/\1/p" | head -1)
    if [ -z "$_uid" ]; then
      log "exclude: $_pkg not installed, skip"
      continue
    fi
    if ip rule add uidrange "$_uid-$_uid" lookup "$_tb" pref $EXCLUDE_PREF 2>/dev/null; then
      printf '%s|%s\n' "$_uid" "$_tb" >> "$EXCLUDE_STATE"
      _n=$((_n + 1))
    fi
  done < "$EXCLUDE_FILE"
  log "exclude: applied $_n rule(s) -> table $_tb"
  return 0
}
cmd_exclude() {
  [ -f "$EXCLUDE_FILE" ] && cat "$EXCLUDE_FILE" 2>/dev/null | grep -v '^[[:space:]]*$' | tr '\n' ','
}
cmd_set_exclude() {
  _list="${2:-}"
  mkdir -p "$PD" 2>/dev/null
  printf '%s\n' "$_list" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -v '^$' > "$EXCLUDE_FILE" 2>/dev/null
  gen_config
  apply_exclude_rules
  # [FIX 2026-12-19] 不再重启核心。
  #   排除应用走的是 ip rule（pref 9999 直接查物理网卡表），规则一加就生效；
  #   重启 concord 只会把全机连接打断几秒，还白跑一次网卡检测。
  #   concord standalone 也不支持 tun.exclude-package，gen_config 对它无副作用，
  #   保留只是为了 mihomo 模式下的兼容。
  echo "__EXCLUDE_OK__"
}

FIXED_FILE=$PD/fixed-node.conf
cmd_fixed_node() {
  _n=${2:-auto}
  mkdir -p "$PD" 2>/dev/null
  if [ "$_n" = "auto" ] || [ -z "$_n" ]; then
    rm -f "$FIXED_FILE" 2>/dev/null
    curl -s -m 5 -X PUT --data-binary '{"name":"AUTO"}' http://127.0.0.1:9090/proxies/PROXY >/dev/null 2>&1
    echo "__FIXED_AUTO__"
    return 0
  fi
  printf '%s\n' "$_n" > "$FIXED_FILE" 2>/dev/null
  _r=$(curl -s -m 8 -X PUT --data-binary "{\"name\":\"$_n\"}" http://127.0.0.1:9090/proxies/PROXY 2>&1)
  case "$_r" in
    *error*|*"not found"*|*Invalid*) rm -f "$FIXED_FILE" 2>/dev/null; echo "__FIXED_BAD__"; return 1 ;;
  esac
  echo "__FIXED_OK__"
  return 0
}

cmd_set_tun() {
  _st=${2:-}; _v6=${3:-0}; _hj=${4:-1}
  _lan=${5:-0}; _tt=${6:-8000}; _tls=${7:-1}; _sys=${8:-0}; _vpn=${9:-1}; _tun=${10:-1}
  # [2026-12-18] mihomo 网卡已从模块移除：concord 自带 concord0，组网与代理共用一张卡，
  #   不再需要独立的 mihomo0。这里兜底直接返回成功，避免遗留调用把操作误报为失败。
  if [ ! -x "$MH/mihomo" ]; then
    log "set-tun skipped: mihomo removed (concord engine uses concord0)"
    echo "__TUN_OK__"
    return 0
  fi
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
  _tmf="$PD/tunopts-$(get_mode).conf"
  printf 'STACK=%s\nIPV6=%s\nDNSHIJACK=%s\nLAN=%s\nTESTTIMEOUT=%s\nTLSVERIFY=%s\nSYSPROXY=%s\nVPN=%s\nTUN=%s\n' \
    "$_st" "$_v6" "$_hj" "$_lan" "$_tt" "$_tls" "$_sys" "$_vpn" "$_tun" > "$_tmf" 2>/dev/null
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
  echo "concord:/data/local/tmp/ts-concord.log"
  echo "tailscaled:/data/adb/tailscale/tailscaled.log"
  echo "mihomo:$MH/mihomo.log"
}
cmd_logquery() {
  _s=${2:-}; _e=${3:-}; _lv=${4:-err,warn,info}
  [ -z "$_s" ] && _s="1970-01-01 00:00:00"
  [ -z "$_e" ] && _e="2099-12-31 23:59:59"
  for _f in /data/local/tmp/ts-mcp-service.log /data/local/tmp/ts-mcp-module.log /data/local/tmp/ts-mcp-sync.log /data/local/tmp/ts-mcp-proxy.log; do
    [ -f "$_f" ] || continue
    awk -v s="$_s" -v e="$_e" -v lv="$_lv" '
    {
      t=""
      if (substr($0,1,1)=="[") t=substr($0,2,19)
      if (t=="" || t < s || t > e) next
      low=tolower($0)
      is_err=(low ~ /error|fail|denied|timeout|fatal/)
      is_warn=(low ~ /warn/)
      if (is_err) { if (index(lv,"err")==0) next }
      else if (is_warn) { if (index(lv,"warn")==0) next }
      else { if (index(lv,"info")==0) next }
      print
    }' "$_f" 2>/dev/null
  done
  # [FIX 2026-12-21] 「查看日志」原来漏了内核日志。内核日志行首没有日期
  #   （[WARNING] [TCP] ...），没法按时间筛，只按级别过滤，最近 300 行返回；
  #   0.9.7 起核心启动失败的原因也写在这里。
  _f=/data/local/tmp/ts-concord.log
  if [ -f "$_f" ]; then
    awk -v lv="$_lv" '
    {
      low=tolower($0)
      is_err=(low ~ /error|fail|denied|timeout|fatal/)
      is_warn=(low ~ /warn/)
      if (is_err) { if (index(lv,"err")==0) next }
      else if (is_warn) { if (index(lv,"warn")==0) next }
      else { if (index(lv,"info")==0) next }
      print
    }' "$_f" 2>/dev/null | tail -n 300
  fi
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

cmd_geox() {
  # [FIX 2026-12-19] 这段在 concord 单引擎后完全不能用：
  #   1) 判据是 mihomo_running（/sys/class/net/mihomo0），concord 模式该网卡永不存在
  #      → 每次都直接 __GEOX_NO_MIHOMO__，等于「更新资源」按钮永远是坏的；
  #   2) 文件一律下到 $MH（mihomo/），而核心实际读 concord/home，下了也不生效；
  #   3) concord 的文件名是 GeoSite.dat（大小写不同），照原名写进去同样读不到。
  #   改为：核心 API 能应答即视为可用，落盘目录用 geo_dir，concord 模式改名前缀。
  _gd=$(geo_dir)
  if ! curl -s -m 4 -o /dev/null "http://127.0.0.1:9090/version" 2>/dev/null; then
    log "geox: core api not answering (need proxy to reach github)"
    echo "__GEOX_NO_MIHOMO__"
    return 1
  fi
  _p="http://127.0.0.1:$(get_mixed_port)"
  _base="https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest"
  mkdir -p "$_gd" 2>/dev/null
  _ok=0; _fail=0
  for _spec in "geoip.metadb:$_base/geoip.metadb" "geoip.dat:$_base/geoip.dat" "geosite.dat:$_base/geosite.dat" "GeoLite2-ASN.mmdb:$_base/GeoLite2-ASN.mmdb"; do
    _n=${_spec%%:*}; _u=${_spec#*:}
    case "$_gd" in
      */concord/home) case "$_n" in geosite.dat) _n=GeoSite.dat ;; esac ;;
    esac
    _tmp="$_gd/.geox.$_n.$$"
    if curl -sL -x "$_p" --max-time 180 -o "$_tmp" "$_u" 2>/dev/null && [ -s "$_tmp" ]; then
      mv -f "$_tmp" "$_gd/$_n" 2>/dev/null && _ok=$((_ok+1)) && log "geox updated: $_gd/$_n"
    else
      rm -f "$_tmp" 2>/dev/null; _fail=$((_fail+1)); log "geox failed: $_n"
    fi
  done
  log "geox done (ok=$_ok fail=$_fail -> $_gd)"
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
  adblock-sources) cmd_adblock_sources ;;
  adblock-source-add) cmd_adblock_source_add "$@" ;;
  adblock-source-update) cmd_adblock_source_update "$@" ;;
  adblock-source-delete) cmd_adblock_source_delete "$@" ;;
  adblock-source-toggle) cmd_adblock_source_toggle "$@" ;;
  escaped-collect) cmd_escaped_collect ;;
  escaped-list) cmd_escaped_list ;;
  escaped-action) cmd_escaped_action "$@" ;;
  lan-get) cmd_lan_get ;;
  lan-set) cmd_lan_set "$@" ;;
  tun-enable-get) cmd_tun_enable_get ;;
  tun-enable-set) cmd_tun_enable_set "$@" ;;
  logstat) cmd_logstat ;;
  logquery) cmd_logquery "$@" ;;
  autoupdate) cmd_autoupdate "$@" ;;
  kernel-check) cmd_kernel_check ;;
  tailscale-check) cmd_ts_check ;;
  ts-status) cmd_ts_status ;;
  ts-netcheck) cmd_ts_netcheck ;;
  ts-netcheck-bg) cmd_ts_netcheck_bg ;;
  ts-netcheck-save) cmd_ts_netcheck_save ;;
  ts-ping) cmd_ts_ping "$@" ;;
  ts-ping-bg) cmd_ts_ping_bg "$@" ;;
  ts-ping-save) cmd_ts_ping_save "$@" ;;
  tailscale-update) cmd_ts_update ;;
  tailscale-update-bg) cmd_ts_update_bg ;;
  kernel-update) cmd_kernel_update ;;
  kernel-update-bg) cmd_kernel_update_bg ;;
  concord-check) cmd_concord_check ;;
  concord-check-bg) cmd_concord_check_bg ;;
  apps-bg) cmd_apps_bg ;;
  concord-info) cmd_concord_info ;;
  concord-update) cmd_concord_update ;;
  concord-update-bg) cmd_concord_update_bg ;;
  subinfo) cmd_subinfo ;;
  set-interval) cmd_set_interval "$@" ;;
  set-sync) cmd_set_sync "$@" ;;
  mode-bg) cmd_mode_bg "$@" ;;
  rules-get) cmd_rules_get ;;
  login-url) cmd_login_url ;;
  ts-api) cmd_ts_api "$@" ;;
  ts-api-token) cmd_ts_api_token "$@" ;;
  mesh-get) cmd_mesh_get ;;
  dns-get) cmd_dns_get ;;
  dns-set) cmd_dns_set "$@" ;;
  dns-set2) cmd_dns_set2 "$@" ;;
  mesh-set) cmd_mesh_set "$@" ;;
  rules-save) cmd_rules_save "$@" ;;
  rules-apply) reload_mihomo ;;
  set-port) cmd_set_port "$@" ;;
  set-tun) cmd_set_tun "$@" ;;
  fixed-node) cmd_fixed_node "$@" ;;
  exclude) cmd_exclude ;;
  set-exclude) cmd_set_exclude "$@" ;;
  apply-exclude) apply_exclude_rules ;;
  logclear) cmd_logclear "$@" ;;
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
