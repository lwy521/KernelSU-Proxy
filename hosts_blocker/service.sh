#!/system/bin/sh
# Hosts Ad Blocker - KernelSU 开机自启 v2.6
# v2.6 变更: DNS劫持检测+自动修复(替代原强制预防式), local作用域修复
MODDIR=${0%/*}
WORK=/data/adb/hosts_blocker_work
LOG=$WORK/boot.log
MOD_HOSTS=$MODDIR/system/etc/hosts
mkdir -p $WORK $MODDIR/system/etc
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> $LOG; }
log "=== hosts_blocker boot start ==="

# 0. 兜底: 模块 hosts 不存在时生成最小版
if [ ! -f "$MOD_HOSTS" ]; then
  printf '# Hosts Ad Blocker (placeholder, update on boot)\n127.0.0.1 localhost\n::1 localhost ip6-localhost ip6-loopback\n' > "$MOD_HOSTS"
fi

# 1. 等网络+DNS 就绪(最多120s)
#    仅等 ip route 不够——开机瞬间路由有了但 DNS 解析器未起, 拉源会全部 rc=6
#    Android 无 getent, 用 ping -c1 -W2 同时探测网络+DNS
i=0
while [ $i -lt 60 ]; do
  # 有默认路由 且 ping 能解析域名(DNS就绪) 才继续
  if [ -n "$(ip route show default 2>/dev/null)" ] && \
     ping -c1 -W2 raw.githubusercontent.com >/dev/null 2>&1; then
    break
  fi
  i=$((i+1)); sleep 2
done
log "network+dns ready after ${i}x2s"

# 2. 确保 hosts 生效(内容比较, 不依赖签名短路径)
ensure_hosts() {
  # 模块文件无效(无签名) → 重建最小版
  if ! grep -q 'Hosts Ad Blocker' "$MOD_HOSTS" 2>/dev/null; then
    printf '# Hosts Ad Blocker (fallback)\n127.0.0.1 localhost\n::1 localhost ip6-localhost ip6-loopback\n' > "$MOD_HOSTS"
  fi
  # 内容一致即已生效(KernelSU overlay)
  if cmp -s "$MOD_HOSTS" /system/etc/hosts 2>/dev/null; then
    log "hosts already applied and in sync"
    return 0
  fi
  # 不一致 → 先 umount 再 bind(避免 stale 指向旧 inode)
  umount /system/etc/hosts 2>/dev/null
  mount --bind "$MOD_HOSTS" /system/etc/hosts 2>/dev/null
  if cmp -s "$MOD_HOSTS" /system/etc/hosts 2>/dev/null; then
    log "hosts applied via bind-mount"
  else
    log "ERROR: hosts NOT applied (overlay+bind failed)"
  fi
}
ensure_hosts

# 3. 后台更新 hosts + 失败自动重试(最多3次, 间隔30s) + 完成后重新 ensure
run_update() {
  if command -v timeout >/dev/null 2>&1; then
    timeout 150 sh "$MODDIR/scripts/update_hosts.sh" >> $LOG 2>&1
  else
    sh "$MODDIR/scripts/update_hosts.sh" >> $LOG 2>&1
  fi
}
(
  attempt=0
  while [ $attempt -lt 3 ]; do
    attempt=$((attempt+1))
    run_update
    rc=$?
    log "update attempt#$attempt rc=$rc"
    # rc=0 成功 或 已用缓存恢复(域数>0) → 跳出
    if [ $rc -eq 0 ] || [ "$(wc -l < $MOD_HOSTS 2>/dev/null)" -gt 10 ]; then
      break
    fi
    # 失败且 hosts 仍是 placeholder → 等 30s 重试(DNS/网络逐步就绪)
    log "retry in 30s..."
    sleep 30
  done
  ensure_hosts
  log "post-update ensure_hosts done"
) &
# 注意: 不再等 170s, 让后台自动重试, 不阻塞后续

# 4. DNS 劫持检测与修复(只在真被劫持时才动手, 平时零影响)
#    原理: 解析一个随机且肯定不存在的域名, 正常应返回 unknown host;
#    若解析出 IP, 说明运营商/中间设备在劫持 NXDOMAIN → 启用 DoT 修复
#    注意: grep 必须用 -E(ERE)。Android toybox 的 BRE 模式下 \| 不是"或"运算符,
#          写成 'a\|b' 会永远匹配失败, 导致把所有情况误判为"被劫持"。
setup_dns_guard() {
  # 等 settings 服务就绪(最多20s)——开机早期 settings get 会失败/返回空
  local si=0
  local v=""
  while [ $si -lt 10 ]; do
    v=$(settings get global private_dns_mode 2>/dev/null)
    # 只认三个合法值, 空/null 继续等
    case "$v" in
      off|opportunistic|hostname) break ;;
    esac
    si=$((si+1)); sleep 2
  done
  local mode=$(echo "$v" | tr -d '[:space:]"' | sed 's/^null$//')

  # 已经是 DoT 加密 → 无需处理
  [ "$mode" = "hostname" ] && { log "private DNS already DoT, skip"; return 0; }

  # 生成随机探测域名(带时间戳+PID, 确保不被缓存命中)
  local probe="nxguard$(date +%s)$$.invalid-none-xyz123.com"
  local out
  out=$(ping -c1 -W3 "$probe" 2>&1)

  if echo "$out" | grep -qiE 'unknown host|Name or service not known|failure in name resolution'; then
    # NXDOMAIN 正常返回 → 未被劫持, 什么都不做(尊重用户 off/opportunistic)
    log "dns guard: no hijack detected, keep mode=$mode"
    return 0
  fi

  # 解析出了 IP → 被劫持, 先备份当前配置再启用 Cloudflare DoT
  log "dns guard: HIJACK detected ($probe -> $(echo "$out" | grep -oE '\([0-9.]+\)' | head -1)), enabling DoT"
  if [ ! -f "$WORK/dns_backup" ]; then
    local spec=$(settings get global private_dns_specifier 2>/dev/null | tr -d '[:space:]"' | sed 's/^null$//')
    echo "mode=$mode" > $WORK/dns_backup
    echo "spec=$spec" >> $WORK/dns_backup
  fi
  settings put global private_dns_specifier 1dot1dot1dot1.cloudflare-dns.com 2>/dev/null
  settings put global private_dns_mode hostname 2>/dev/null
  # 回读校验 + 复测(确认真的修好了)
  local vmode=$(settings get global private_dns_mode 2>/dev/null | tr -d '[:space:]"')
  local vspec=$(settings get global private_dns_specifier 2>/dev/null | tr -d '[:space:]"')
  if [ "$vmode" = "hostname" ] && [ "$vspec" = "1dot1dot1dot1.cloudflare-dns.com" ]; then
    sleep 2
    local out2=$(ping -c1 -W3 "nxguard$(date +%s)$$.invalid-none-xyz123.com" 2>&1)
    if echo "$out2" | grep -qiE 'unknown host|Name or service not known|failure in name resolution'; then
      log "dns guard: DoT verified, hijack fixed (mode=hostname spec=cloudflare)"
    else
      log "WARN: DoT set but probe still hijacked, check network"
    fi
  else
    log "WARN: private DNS set failed (mode=$vmode spec=$vspec)"
  fi
}
setup_dns_guard

# 5. 后台定时器: 每6小时更新+ensure + DNS劫持检测
(
  while true; do
    sleep 21600
    run_update
    log "scheduled update rc=$?"
    ensure_hosts
    # 每次更新时顺带检测 DNS 劫持(被劫持才修, 平时零影响)
    setup_dns_guard
  done
) &
log "=== hosts_blocker boot done ==="