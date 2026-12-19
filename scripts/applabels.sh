#!/system/bin/sh
# applabels.sh — 应用名缓存
# node 解析一次约 10s，结果缓存 6 小时；命中缓存直接秒回。
# 输出格式：每行 "包名|应用名"，应用名可能为空（资源被混淆的 App）。
M=/data/adb/modules/ts_mcp_gateway
OUT=/data/local/tmp/ts_app_labels.txt
STAMP=/data/local/tmp/ts_app_labels.ts
TTL=${1:-21600}

_now=$(date +%s)
_old=$(cat "$STAMP" 2>/dev/null | tr -cd '0-9')

if [ -s "$OUT" ] && [ -n "$_old" ] && [ $((_now - _old)) -lt "$TTL" ]; then
  cat "$OUT"
  exit 0
fi

LD_LIBRARY_PATH=$M/native/lib "$M/native/bin/node" "$M/scripts/applabel.js" --all > "$OUT.tmp" 2>/dev/null
if [ -s "$OUT.tmp" ]; then
  mv -f "$OUT.tmp" "$OUT" 2>/dev/null
  date +%s > "$STAMP" 2>/dev/null
fi
cat "$OUT" 2>/dev/null
