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
         | grep -v -e jsdelivr -e your-provider | head -1)
  # [FIX 2026-12-25] 上面原来写 `grep -v 'jsdelivr\|your-provider'`。
  #   Android 的 toybox grep 不认 BRE 的 \| 交替（实测两个词都被当普通字符，
  #   过滤完全失效），会把规则集自带的 jsdelivr 地址当成用户订阅迁移过去。
  #   改成多个 -e，toybox 与 GNU 都认。
  if [ -n "$_url" ]; then
    # 新配置里那行占位符长这样： url: "https://your-provider.example/..."
    if grep -q 'your-provider' "$MODPATH/config/concord.yaml" 2>/dev/null; then
      sed -i "s|^[[:space:]]*url:.*your-provider.*|    url: \"$_url\"|" \
        "$MODPATH/config/concord.yaml" 2>/dev/null \
        && log "订阅地址已迁移"
    else
      # 占位符被改过（比如用户自己填过），就在 proxy-providers 段里找 url 行替换
      # [FIX 2026-12-25] 原来用 GNU sed 的 `0,/re/` 地址范围（只替换第一处），
      #   toybox sed 不支持，实测直接报 `bad pattern` 并退出 1 —— 用户改过
      #   订阅地址后再更新，迁移会静默失败（日志里只有一行 sed 报错）。
      #   改用 awk：同样只替换第一处，且不依赖 GNU 扩展。
      _cf=$MODPATH/config/concord.yaml
      if awk -v u="$_url" '
        !done && /^[[:space:]]*url:[[:space:]]*"?https:\/\// {
          print "    url: \"" u "\""
          done = 1
          next
        }
        { print }
      ' "$_cf" > "$_cf.mig.$$" 2>/dev/null && [ -s "$_cf.mig.$$" ]; then
        mv -f "$_cf.mig.$$" "$_cf" 2>/dev/null && log "订阅地址已迁移（无占位符分支）"
      else
        rm -f "$_cf.mig.$$" 2>/dev/null
        log "WARN: 订阅地址迁移失败（无占位符分支）"
      fi
    fi
  else
    log "旧配置里没找到订阅地址，跳过"
  fi
fi

# ---- 2. 其他用户配置：整文件迁移 ----
#   这些文件是纯用户数据，不带模板内容，直接覆盖安全。
for _f in \
  proxy/sub.yaml \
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

# ---- 3. Tailscale 登录状态 ----
#   concord/home/tailscale/tailscaled.state 存着节点私钥与登录凭证。
#   不迁移的话每次更新都要重新扫码登录（实测 alpha.4 更新后状态文件只剩 119 字节，
#   界面显示「组网未登录 · NeedsLogin」）。
if [ -d "$OLD/concord/home/tailscale" ]; then
  mkdir -p "$MODPATH/concord/home/tailscale" 2>/dev/null
  # state 是核心，profile-data / netmap-cache 是缓存，一起迁走省事
  cp -rf "$OLD/concord/home/tailscale/." "$MODPATH/concord/home/tailscale/" 2>/dev/null
  if [ -s "$MODPATH/concord/home/tailscale/tailscaled.state" ]; then
    log "Tailscale 登录状态已迁移（$(wc -c < "$MODPATH/concord/home/tailscale/tailscaled.state") 字节）"
  else
    log "WARN: 旧 tailscaled.state 为空，仍需重新登录"
  fi
fi

# ---- 4. 逃逸审核数据 ----
if [ -d "$OLD/proxy/adblock" ]; then
  mkdir -p "$MODPATH/proxy/adblock" 2>/dev/null
  cp -rf "$OLD/proxy/adblock/." "$MODPATH/proxy/adblock/" 2>/dev/null
  log "逃逸审核数据已迁移"
fi

# ---- 5. 执行权限 ----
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
