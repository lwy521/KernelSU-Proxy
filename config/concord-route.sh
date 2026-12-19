#!/system/bin/sh
# concord 路由管理
# Android 的 TUN 接口是 linkdown 状态，路由必须带 onlink，否则报
# "Network is unreachable" / "No route to host"。concord 自身不加 onlink，
# 所以 TUN 用 auto-route: false + 全量 route-exclude-address，路由由此脚本管理。

TUN_DEV=concord0
TUN_GW4=198.18.0.2
TUN_GW6=fdfe:dcba:9876::2
RULE_PREF=10000

# 从 TUN 接口实际地址推算网关（concord 会按 fake-ip 段自动避让，
#   地址可能是 198.18.x 也可能是 198.19.x，写死网关会直接断网）
tun_gw4() {
  _a=$(ip -o -4 addr show "$TUN_DEV" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)
  [ -z "$_a" ] && { echo "$TUN_GW4"; return; }
  _p1=$(echo "$_a" | cut -d. -f1); _p2=$(echo "$_a" | cut -d. -f2)
  _p3=$(echo "$_a" | cut -d. -f3); _p4=$(echo "$_a" | cut -d. -f4)
  echo "$_p1.$_p2.$_p3.$((_p4 + 1))"
}
tun_gw6() {
  _a=$(ip -o -6 addr show "$TUN_DEV" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)
  case "$_a" in
    *::1) echo "${_a%1}2" ;;
    *) echo "$TUN_GW6" ;;
  esac
}

route_up() {
  # 高优先级规则：让出站流量先查 main 表（Android 默认 pref 11000 会先走 wlan0）
  ip rule add from all lookup main pref $RULE_PREF 2>/dev/null
  ip -6 rule add from all lookup main pref $RULE_PREF 2>/dev/null
  # 先清掉可能已存在的旧默认路由，避免两条网关打架
  ip route del default dev "$TUN_DEV" 2>/dev/null
  ip route del default via "$TUN_GW4" dev "$TUN_DEV" 2>/dev/null
  # 局域网直连：更具体的 /16 路由优先于 TUN 默认路由，
  #   否则 adb/投屏这类局域网流量也会被灌进 TUN，容易掉线。
  # [FIX 2026-12-19] 原来这一段是死代码，而且写法有隐患：
  #   1) 网关取 main 表 $3、出口写死 wlan0 —— main 表的物理默认路由通常不存在
  #      （netd 放在接口表里），所以从来没执行过；真执行到时移动数据下必错。
  #   2) 一旦补上 `replace 10.0.0.0/8` 这类大网段，会盖掉 tailnet 的子网路由
  #      （--accept-routes 下发的是 main 表里的具体路由），比原来的问题更严重。
  #   结论：这段不再自己造路由。给物理网卡配 IPv4 时内核会自动往 main 表写
  #   `<网段> dev <网卡> proto kernel scope link src <本机IP>`（实测
  #   192.168.100.0/24 dev wlan0 一直在），局域网直连本来就成立；
  #   再补大网段只会和 tailnet 下发的具体路由打架。真要直连内网，
  #   应在核心规则里写 IP-CIDR,DIRECT，而不是在路由表里抢前缀。
  _g4=$(tun_gw4); _g6=$(tun_gw6)
  # onlink：Android 的 TUN 是 linkdown，跳过网关可达性检查
  ip route add default via "$_g4" dev "$TUN_DEV" onlink 2>/dev/null \
    || ip route add default dev "$TUN_DEV" 2>/dev/null
  ip -6 route add default via "$_g6" dev "$TUN_DEV" onlink 2>/dev/null \
    || ip -6 route add default dev "$TUN_DEV" 2>/dev/null
}

route_down() {
  ip route del default dev "$TUN_DEV" 2>/dev/null
  ip route del default via "$(tun_gw4)" dev "$TUN_DEV" 2>/dev/null
  ip route del default via "$TUN_GW4" dev "$TUN_DEV" 2>/dev/null
  ip -6 route del default dev "$TUN_DEV" 2>/dev/null
  ip -6 route del default via "$(tun_gw6)" dev "$TUN_DEV" 2>/dev/null
  ip -6 route del default via "$TUN_GW6" dev "$TUN_DEV" 2>/dev/null
  ip rule del from all lookup main pref $RULE_PREF 2>/dev/null
  ip -6 rule del from all lookup main pref $RULE_PREF 2>/dev/null
}

case "$1" in
  up)   route_up ;;
  down) route_down ;;
  *) echo "usage: $0 up|down"; exit 1 ;;
esac
