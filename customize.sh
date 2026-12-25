#!/system/bin/sh
# customize.sh — KernelSU 安装 / 更新时执行
#
# [2026-12-25] 为什么需要这个文件：
#   KernelSU 更新模块是「删旧目录 + 解压新包」，模块目录里的用户配置会全部丢失。
#   实测 alpha.4 更新后订阅地址被清空、要重新填一遍。这里在安装阶段把旧配置
#   迁到新包，用户无感。
#
#   注意：本脚本执行时旧模块目录还在（安装完成后 KernelSU 才删），
#   所以能读到 $OLD 下的文件。

OLD=/data/adb/modules/ts_mcp_gateway

log() { echo "[customize] $*"; }

# ---- 1. 订阅地址：从旧 config/concord.yaml 提取，写进新配置 ----
#   只迁这一行，不整文件覆盖：新版本的 concord.yaml 有模板改动（rule-providers、
#   sniffer、ADBLOCK 标记区间），整文件覆盖会把这些一起丢掉。
if [ -f "$OLD/config/concord.yaml" ] && [ -f "$MODPATH/config/concord.yaml" ]; then
  _url=$(sed -n 's|^[[:space:]]*url:[[:space:]]*"\(http[^"]*\)"|\1|p' \
            "$OLD/config/concord.yaml" 2>/dev/null \
         | grep -v 'jsdelivr\|your-provider' | head -1)
  if [ -n "$_url" ]; then
    # 新配置里那行占位符长这样： url: "https://your-provider.example/..."
    if grep -q 'your-provider' "$MODPATH/config/concord.yaml" 2>/dev/null; then
      sed -i "s|^[[:space:]]*url:.*your-provider.*|    url: \"$_url\"|" \
        "$MODPATH/config/concord.yaml" 2>/dev/null \
        && log "订阅地址已迁移"
    else
      # 占位符被改过（比如用户自己填过），就在 proxy-providers 段里找 url 行替换
      sed -i "0,|^[[:space:]]*url:.*https://|s||    url: \"$_url\"|" \
        "$MODPATH/config/concord.yaml" 2>/dev/null \
        && log "订阅地址已迁移（无占位符分支）"
    fi
  else
    log "旧配置里没找到订阅地址，跳过"
  fi
fi

# ---- 2. 其他用户配置：整文件迁移 ----
#   这些文件是纯用户数据，不带模板内容，直接覆盖安全。
for _f in \
  proxy/subscription.url \
  proxy/mode.conf \
  proxy/autoupdate.conf \
  proxy/exclude-packages.conf \
  proxy/fixed-node.conf \
  proxy/mixed-port.conf \
  proxy/sync.conf \
  proxy/tunopts.conf \
  proxy/tunopts-direct.conf \
  proxy/tunopts-global.conf \
  proxy/tunopts-rule.conf \
  proxy/rules/custom.list \
  proxy/rules/disabled.list \
  config/engine.conf \
  config/adb_wifi.conf \
  config/tun.conf \
  proxy/adblock-sources.conf
do
  if [ -f "$OLD/$_f" ]; then
    mkdir -p "${MODPATH}/${_f%/*}" 2>/dev/null
    cp -f "$OLD/$_f" "$MODPATH/$_f" 2>/dev/null && log "已迁移 $_f"
  fi
done
unset _f

# ---- 3. 执行权限 ----
#   zip 解压不保留 +x，FlClashCore / node / ld.so 少一个核心都起不来。
chmod 755 "$MODPATH/concord/FlClashCore" \
          "$MODPATH/concord/lib/ld-linux-aarch64.so.1" \
          "$MODPATH/native/bin/node" 2>/dev/null
chmod 755 "$MODPATH/service.sh" "$MODPATH/action.sh" 2>/dev/null
for _xf in "$MODPATH"/scripts/*.sh "$MODPATH"/config/*.sh; do
  [ -f "$_xf" ] && chmod 755 "$_xf" 2>/dev/null
done
unset _xf

log "done"