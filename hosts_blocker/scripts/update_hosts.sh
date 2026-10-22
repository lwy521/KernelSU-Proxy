#!/system/bin/sh
# Hosts Ad Blocker - update script v2.6
# v2.6 变更: 磁盘预检 + 100MB单文件上限 + 更新后自动apply + 移除wget死代码
#
# 安全修复背景: 曾因某广告源返回无限重复流, 且 curl 无大小上限,
# 临时文件被写出 96GB 占满磁盘。现加三道锁: 磁盘预检 / 单文件上限 / trap兜底清理。
MODDIR=/data/adb/modules/hosts_blocker
WORK=/data/adb/hosts_blocker_work
LOG=$WORK/update.log
MERGE=$WORK/hosts.merged
MOD_HOSTS=$MODDIR/system/etc/hosts
CACHE=$WORK/last_hosts
SOURCES=$MODDIR/scripts/hosts_sources.conf
CUSTOM=$MODDIR/scripts/custom_hosts.txt
UA='Mozilla/5.0 (Linux; Android 14; KSU) AppleWebKit/537.36'

trap 'rm -rf $WORK/tmp_$$' EXIT
mkdir -p $WORK $MODDIR/system/etc
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> $LOG; }

restore_cache() {
  [ -f "$CACHE" ] || return 0
  cp "$CACHE" $MOD_HOSTS.tmp
  if [ "$(wc -l < $MOD_HOSTS.tmp)" -ge 15 ]; then
    mv -f $MOD_HOSTS.tmp $MOD_HOSTS
    chmod 644 $MOD_HOSTS 2>/dev/null
  else
    rm -f $MOD_HOSTS.tmp
  fi
}

log "=== update start ==="

# 磁盘空间预检: 低于 300M 直接退出(防止磁盘写满拖垮系统)
# 注意: df -P 保证单行输出; awk 用单引号避免 $4 被外层展开
MIN_FREE_KB=307200
FREE_KB=$(df -P "$WORK" 2>/dev/null | awk 'NR==2{print $4}')
if [ -z "$FREE_KB" ] || [ "$FREE_KB" -lt "$MIN_FREE_KB" ]; then
  log "ERROR: insufficient disk (${FREE_KB}KB free, need ${MIN_FREE_KB}KB), abort"
  restore_cache
  exit 1
fi
log "disk check ok: ${FREE_KB}KB free"

command -v curl >/dev/null 2>&1 || { log "ERROR: curl missing, abort"; restore_cache; exit 1; }
log "downloader=curl"

if [ ! -f "$SOURCES" ]; then
  log "ERROR: sources missing"; restore_cache; exit 1
fi
grep -vE '^[[:space:]]*#|^[[:space:]]*$' "$SOURCES" > $WORK/urls.$$ 2>/dev/null
if [ ! -s $WORK/urls.$$ ]; then
  log "ERROR: no valid URL"; restore_cache; exit 1
fi

TMPD=$WORK/tmp_$$
mkdir -p $TMPD/ok

FETCHED=0; FAILED=0
while IFS= read -r url || [ -n "$url" ]; do
  case "$url" in \#*|"") continue;; esac
  if command -v md5sum >/dev/null 2>&1; then
    fname=$(printf '%s' "$url" | md5sum | cut -d' ' -f1)
  else
    fname=$(printf '%s' "$url" | md5 | cut -d' ' -f1)
  fi
  rm -f "$TMPD/$fname"
  # 三重保险: timeout强杀(15s) + curl --max-time(15s) + --max-filesize(100MB)
  # 任一源异常(无限流/CDN故障)都不会写爆磁盘
  timeout -s KILL 15 curl -fsSL --max-time 15 --max-filesize 104857600 -A "$UA" -o "$TMPD/$fname" "$url" 2>/dev/null; rc=$?
  if [ "$rc" -eq 0 ] && [ -s "$TMPD/$fname" ] && head -c 200 "$TMPD/$fname" | grep -qE '[0-9a-zA-Z]'; then
    mv "$TMPD/$fname" $TMPD/ok/
    FETCHED=$((FETCHED+1))
  else
    rm -f "$TMPD/$fname"
    FAILED=$((FAILED+1))
    log "WARN: fetch fail: $url (rc=$rc)"
  fi
done < $WORK/urls.$$
rm -f $WORK/urls.$$
log "fetched=$FETCHED failed=$FAILED"

OUT=$TMPD/raw.txt; : > $OUT
RESERVED='^(localhost|localhost\.localdomain|local|ip6-localhost|ip6-loopback|ip6-localnet|ip6-mcastprefix|ip6-allnodes|ip6-allrouters|ip6-allhosts|broadcasthost|localdomain)$'
for f in $TMPD/ok/*; do
  [ -f "$f" ] || continue
  awk -v RES="$RESERVED" '{
    if ($0 ~ /^[[:space:]]*#/ || $0 ~ /^[[:space:]]*$/) next;
    line=tolower($0);
    sub(/^[[:space:]]+/, "", line); sub(/[[:space:]]+$/, "", line);
    sub(/[[:space:]]*#.*$/, "", line);
    if (line ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+[a-zA-Z]/) {
      sub(/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/, "", line);
      sub(/[[:space:]].*$/, "", line);
      if (line ~ /^[a-zA-Z0-9._-]+$/ && line !~ RES) print line;
      next;
    }
    if (line ~ /^[^[:space:]]+[[:space:]]+/) {
      n=split(line, a, /[[:space:]]+/);
      ip=a[1];
      if (ip ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ || ip ~ /:/) {
        for (i=2; i<=n; i++) {
          if (a[i] ~ /^[a-zA-Z0-9._-]+$/ && a[i] !~ RES) print a[i];
        }
        next;
      }
    }
    if (line ~ /^[a-zA-Z0-9._-]+$/ && line !~ RES && line !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]/) print line;
  }' "$f" >> $OUT
done
if ! sort -u "$OUT" > "$OUT.tmp" 2>/dev/null; then
  log "ERROR: sort failed"; restore_cache; exit 3
fi
mv -f "$OUT.tmp" "$OUT"
COUNT=$(wc -l < "$OUT")
log "merged unique domains: $COUNT"

TOTAL=$((FETCHED+FAILED))
if [ "$TOTAL" -eq 0 ]; then
  log "ERROR: no source processed"; restore_cache; exit 1
fi
if [ "$FAILED" -gt 0 ] && [ $((FAILED * 100 / TOTAL)) -gt 30 ]; then
  if [ -f "$CACHE" ]; then
    log "WARN: failure rate >30%, use cache"; restore_cache; exit 2
  else
    if [ "$COUNT" -ge 1000 ]; then
      log "WARN: failure rate >30% but no cache, accept partial"
    else
      log "ERROR: failure rate >30%, no cache, too few"; exit 2
    fi
  fi
fi
if [ "$COUNT" -lt 1000 ]; then
  log "ERROR: too few domains ($COUNT)"; restore_cache; exit 3
fi

{
  echo "# Hosts Ad Blocker merged $(date '+%Y-%m-%d %H:%M:%S')"
  echo "# Sources: $(grep -cvE '^[[:space:]]*#|^[[:space:]]*$' $SOURCES) lists | $COUNT blocked domains"
  echo "127.0.0.1 localhost"
  echo "::1 localhost ip6-localhost ip6-loopback"
  echo "fe00::0 ip6-localnet"
  echo "ff00::0 ip6-mcastprefix"
  echo "ff02::1 ip6-allnodes"
  echo "ff02::2 ip6-allrouters"
  echo ""
  echo "# === custom rules ==="
  if [ -f "$CUSTOM" ]; then
    grep -vE '^[[:space:]]*#|^[[:space:]]*$' "$CUSTOM" | \
    awk '{ if ($1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ || $1 ~ /:/) print $0; else print "0.0.0.0 "$1 }' | sort -u
  fi
  echo ""
  echo "# === blocked domains ==="
  awk '{print "0.0.0.0 "$1}' "$OUT"
} > "$MERGE"

if [ ! -s "$MERGE" ]; then
  log "ERROR: merge empty"; restore_cache; exit 4
fi
cp "$MERGE" $MOD_HOSTS.tmp
if [ "$(wc -l < $MOD_HOSTS.tmp)" -ge 15 ]; then
  mv -f $MOD_HOSTS.tmp $MOD_HOSTS
  cp "$MERGE" $CACHE
  chmod 644 $MOD_HOSTS $CACHE 2>/dev/null
  # v2.6: 重新 apply 到 /system/etc/hosts
  # 否则手动跑 update 后, 生效内容会停留在旧版直到下次重启
  umount /system/etc/hosts 2>/dev/null
  mount --bind "$MOD_HOSTS" /system/etc/hosts 2>/dev/null
  if cmp -s "$MOD_HOSTS" /system/etc/hosts 2>/dev/null; then
    log "hosts re-applied to /system/etc/hosts"
  else
    log "WARN: hosts updated but not applied (overlay will pick up on next boot)"
  fi
  log "=== update done: $COUNT domains ==="
  exit 0
else
  log "ERROR: write check failed"; rm -f $MOD_HOSTS.tmp; exit 5
fi