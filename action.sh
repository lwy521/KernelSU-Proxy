#!/system/bin/sh
# KernelSU 模块操作按钮：音量键交互菜单
#   KSU 管理器 → 模块 → 本模块卡片 → 「执行」按钮（▶）
#   音量键 + / - 上下选中，同一键连续按两次确认
#
# [2026-12-19] 实测这台机器：音量+ 在 /dev/input/event2，音量- 在 event4，
#   是两个不同的 input 设备。toybox 的 getevent 一次只能监听一个设备，
#   所以两个设备各起一个进程、各配一个 FIFO（用文件重定向会全缓冲，事件落不了盘）。

M=/data/adb/modules/ts_mcp_gateway
LOG=/data/local/tmp/ts-mcp-module.log
PXY=$M/config/proxy.sh
DBG=/data/local/tmp/ts_volkey_dbg.log
log() { echo "[$(date '+%F %T')] [action] $*" >> "$LOG"; }

_ITEM_0="启动服务"
_ITEM_1="模块更新"
_ITEM_2="内核更新"
_ITEM_3="重启服务"
_ITEM_4="关闭服务"
_ITEM_5="退出终端"

_ITEM_N=6
SEL=5                  # 默认停在「退出」，防误触
CONFIRM_WINDOW=2       # 同一键两次按下的最大间隔（秒）
IDLE_TIMEOUT=30        # 无按键自动退出（秒）

_item_name() {
  case "$1" in
    0) echo "$_ITEM_0" ;;
    1) echo "$_ITEM_1" ;;
    2) echo "$_ITEM_2" ;;
    3) echo "$_ITEM_3" ;;
    4) echo "$_ITEM_4" ;;
    5) echo "$_ITEM_5" ;;
  esac
}

_draw() {
  echo "【+】【－】 音量键:  选择"
  echo "【AI键】/【电源键】 确认"
  echo ""
  echo "⚠️注意:【AI键】部分机型无此按键，【电源键】确认后会熄灭屏幕，${IDLE_TIMEOUT}秒无操作自动退出"
  echo ""
  echo "【请选择】:"
  echo "＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿"
  echo ""
  _i=0
  while [ "$_i" -lt "$_ITEM_N" ]; do
    echo "【$(_item_name $_i)】"
    _i=$((_i + 1))
  done
  echo ""
  echo "＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿＿"
  echo ""
  echo "  【当前选项】:"
}

do_start() {
  log "menu: start"
  # 已有实例在跑就别再起（ts-mcp-service.sh 虽然有单例锁，但状态文件是旧实例写的，
  #   这里会误判成「刚启动成功」）
  _p=$(cat /data/adb/tailscale/ts-mcp.lock.d/pid 2>/dev/null)
  if [ -n "$_p" ] && [ -r "/proc/$_p/stat" ]; then
    _st=$(awk '{e=0; for(i=1;i<=NF;i++) if(substr($i,length($i),1)==")") e=i; print $(e+1)}' "/proc/$_p/stat" 2>/dev/null)
    case "$_st" in
      Z*|'') ;;
      *)
        echo "服务已在运行（pid=$_p）"
        echo "  要重启请选「重启服务」；要看日志见下方路径"
        echo "  日志：/data/local/tmp/ts-mcp-service.log"
        return 0 ;;
    esac
  fi
  echo "启动服务…"
  echo "  日志：/data/local/tmp/ts-mcp-module.log（模块）/ ts-mcp-service.log（服务）"
  # 用 setsid 脱离终端会话：KSU 终端一关，普通后台任务会收到 SIGHUP 被打断
  if command -v setsid >/dev/null 2>&1; then
    setsid /system/bin/sh "$M/service.sh" >> "$LOG" 2>&1 < /dev/null &
  else
    /system/bin/sh "$M/service.sh" >> "$LOG" 2>&1 &
  fi
  _i=0
  while [ "$_i" -lt 30 ]; do
    _st=$(head -n1 /data/local/tmp/ts_mcp_service.status 2>/dev/null)
    case "$_st" in RUNNING:*) echo "已启动（$_st）"; return 0 ;; esac
    _i=$((_i + 1)); sleep 1
  done
  echo "已提交启动，状态仍未就绪（可查看日志）"
}

do_restart() {
  log "menu: restart"
  echo "重启服务…"
  # [FIX 2026-12-25] 必须先停 watchdog，和 do_stop 一样。
  #   原来这里只 kill 服务进程：服务的 _cleanup 会写 STOPPED 并放锁，watchdog
  #   看到 STOPPED 立刻走它自己的 do_restart —— 于是「菜单重启」和「watchdog 重启」
  #   同时拉起两个服务实例，抢 9090 与 TUN 路由，表现为刚重启就断网。
  #   service.sh 启动时会重新拉起 watchdog，所以这里停掉是安全的。
  _wp=$(cat /data/local/tmp/ts_mcp_watchdog.lock 2>/dev/null)
  _wp=${_wp%%:*}
  if [ -n "$_wp" ] && [ -r "/proc/$_wp/stat" ]; then
    kill -TERM "$_wp" 2>/dev/null
    echo "  已暂停看门狗（pid=$_wp）"
  fi
  P=$(cat /data/adb/tailscale/ts-mcp.lock.d/pid 2>/dev/null)
  [ -n "$P" ] && kill -TERM "$P" 2>/dev/null
  # [FIX 2026-12-19] 原来固定 sleep 2 就强删锁目录。
  #   主循环可能正卡在 health_check 的 curl（--max-time 最长 12s），
  #   TERM 要等前台子进程返回才生效，2 秒远不够 —— 强删锁后新旧实例会同时跑，
  #   抢 9090/TUN 路由，表现为刚重启就整机断网。
  #   改为轮询等进程真的消失（最多 15s），仍在才强杀；锁只在确认退出后删。
  if [ -n "$P" ]; then
    _w=0
    while [ "$_w" -lt 15 ]; do
      _s=$(awk '{e=0; for(i=1;i<=NF;i++) if(substr($i,length($i),1)==")") e=i; print $(e+1)}' "/proc/$P/stat" 2>/dev/null)
      case "$_s" in ''|Z*) break ;; esac
      _w=$((_w + 1)); sleep 1
    done
    if [ "$_w" -ge 15 ]; then
      echo "  （旧进程 ${_w}s 未退出，强制结束）"
      kill -KILL "$P" 2>/dev/null
      sleep 1
    fi
  fi
  rm -rf /data/adb/tailscale/ts-mcp.lock.d 2>/dev/null
  rm -f /data/local/tmp/ts_mcp_service.status 2>/dev/null
  setsid /system/bin/sh "$M/service.sh" >> "$LOG" 2>&1 < /dev/null &
  _i=0
  while [ "$_i" -lt 40 ]; do
    _st=$(head -n1 /data/local/tmp/ts_mcp_service.status 2>/dev/null)
    case "$_st" in RUNNING:*) echo "已重启（$_st）"; return 0 ;; esac
    _i=$((_i + 1)); sleep 1
  done
  echo "重启已提交，状态仍未就绪"
}

do_stop() {
  log "menu: stop"
  # [FIX 2026-12-19] 必须先停 watchdog 再停服务。
  #   服务的 _cleanup 会把状态写成 STOPPED 并放锁，而 watchdog 把 STOPPED
  #   当成「异常死亡，需要重启」，几秒内就把服务重新拉起来 —— 用户看到的
  #   现象就是"点了关闭服务，过一会儿又自己跑起来了"。
  _wp=$(cat /data/local/tmp/ts_mcp_watchdog.lock 2>/dev/null)
  _wp=${_wp%%:*}
  if [ -n "$_wp" ] && [ -r "/proc/$_wp/stat" ]; then
    kill -TERM "$_wp" 2>/dev/null
    echo "已停止看门狗（pid=$_wp）"
  fi
  P=$(cat /data/adb/tailscale/ts-mcp.lock.d/pid 2>/dev/null)
  if [ -n "$P" ]; then
    kill -TERM "$P" 2>/dev/null
    echo "已发送停止信号（pid=$P）"
  else
    echo "未找到运行中的服务"
  fi
  # [FIX 2026-12-24] 必须显式停核心。
  #   服务的 _cleanup() 注释写明「不主动杀 tailscaled/proxy」，do_stop 也只
  #   kill 服务进程与 watchdog —— 结果 FlClashCore 继续跑、concord0 网卡还在、
  #   代理仍在工作，用户看到的就是「点了关闭服务，怎么感觉没关掉」。
  #   复用 ts-concord-service.sh stop（先撤路由再杀进程，避免整机断网）。
  _cc=$M/scripts/ts-concord-service.sh
  if [ -x "$_cc" ]; then
    sh "$_cc" stop >/dev/null 2>&1
    echo "已停止核心（concord）"
  fi
  rm -f /data/local/tmp/ts_mcp_service.status 2>/dev/null
}

do_kernel_update() {
  log "menu: kernel update"
  echo "【1/4】检查最新版本…"
  _chk=$(sh "$PXY" concord-check 2>&1)
  echo "$_chk" | tail -3
  # concord-check 有两种输出：
  #   LATEST <core版本> <tag>          已是最新
  #   NEW <tag> <当前tag> <core版本>   有新版
  # [FIX 2026-12-21] 原来只解析 LATEST 行，有新版(NEW)时反倒报"未获取到最新版本信息"
  _new=$(printf '%s\n' "$_chk" | awk '/^LATEST /{print $3; exit} /^NEW /{print $2; exit}')
  _cur=$(grep '^TAG=' /data/adb/modules/ts_mcp_gateway/concord/installed.meta 2>/dev/null | cut -d= -f2)
  if [ -z "$_new" ]; then
    echo ""
    echo "⚠️ 未获取到最新版本信息（网络问题？）"
    return 1
  fi
  if [ "$_new" = "$_cur" ]; then
    echo ""
    echo "✔ 已是最新版本（$_cur），无需更新"
    return 0
  fi
  echo ""
  echo "  当前：$_cur"
  echo "  最新：$_new"
  echo ""
  echo "【2/4】开始更新（下载约 32MB，需 1~2 分钟）…"
  echo "      下载地址：GitHub / 国内镜像（自动回退）"
  # 逐行透传 concord-update 的输出，能看到下载/校验/安装各阶段
  # [FIX 2026-12-21] 进度/重试是给界面解析的内部标记，终端里转成可读文字；同时落盘供成功判定
  _updlog=/data/local/tmp/ts_action_kupd.log
  rm -f "$_updlog" 2>/dev/null
  sh "$PXY" concord-update 2>&1 | tee "$_updlog" | while IFS= read -r _l; do
    case "$_l" in
      __CC_PROGRESS__*) echo "      下载进度 ${_l##* }%" ;;
      __CC_RETRY__*) echo "      版本获取失败，正在重试 ${_l##* }/2 次…" ;;
      *) echo "      $_l" ;;
    esac
  done
  # [FIX 2026-12-21] 原来不管成败都报"校验并安装完成"，改成按成功标记判断
  if grep -qE '^__(CC_OK|CC_SAME)__' "$_updlog" 2>/dev/null; then
    echo ""
    echo "【3/4】校验并安装完成"
    echo "【4/4】重启核心…"
    sh "$PXY" restart >/dev/null 2>&1 &
    echo "      （后台重启，几秒后生效）"
  else
    echo ""
    echo "⚠️ 更新未成功，请看上方提示"
    rm -f "$_updlog" 2>/dev/null
    return 1
  fi
  rm -f "$_updlog" 2>/dev/null
}

do_module_update() {
  log "menu: module update"
  echo "模块更新："
  echo "  需要先在 module.prop 配置 updateJson 指向公网 update.json。"
  echo "  当前未配置，跳过。"
}

# ---------- 主流程 ----------
log "menu open (pid=$$)"
echo "=== $(date '+%H:%M:%S') action start pid=$$ ===" >> "$DBG"

# 两个设备各一个 getevent + 一个 FIFO
# 四个按键分属不同 input 设备（实测）：
#   event0 = AI 助手键（BTN_TRIGGER_HAPPY32）
#   event1 = 电源键（KEY_POWER）
#   event2 = 音量+（KEY_VOLUMEUP）
#   event4 = 音量-（KEY_VOLUMEDOWN）
# 每个设备一个 getevent 进程 + 一个 FIFO（toybox getevent 一次只能听一个设备）。
_F_A=/data/local/tmp/.vfa.$$
_F_B=/data/local/tmp/.vfb.$$
_F_C=/data/local/tmp/.vfc.$$
_F_D=/data/local/tmp/.vfd.$$
rm -f "$_F_A" "$_F_B" "$_F_C" "$_F_D" 2>/dev/null
mkfifo "$_F_A" "$_F_B" "$_F_C" "$_F_D" 2>/dev/null
getevent -l /dev/input/event0 2>/dev/null > "$_F_A" & _PA=$!
getevent -l /dev/input/event1 2>/dev/null > "$_F_B" & _PB=$!
getevent -l /dev/input/event2 2>/dev/null > "$_F_C" & _PC=$!
getevent -l /dev/input/event4 2>/dev/null > "$_F_D" & _PD=$!
exec 3< "$_F_A"
exec 4< "$_F_B"
exec 5< "$_F_C"
exec 6< "$_F_D"
echo "dev: e0=AI e1=POWER e2=VOL+ e4=VOL-" >> "$DBG"
trap 'exec 3<&- 2>/dev/null; exec 4<&- 2>/dev/null; exec 5<&- 2>/dev/null; exec 6<&- 2>/dev/null; kill $_PA $_PB $_PC $_PD 2>/dev/null; rm -f "$_F_A" "$_F_B" "$_F_C" "$_F_D"' EXIT INT TERM HUP


_KEEP=1
while [ "$_KEEP" -eq 1 ]; do
  _draw
  _last=""
  _lastkey=""
  _lastkey_ts=0
  read -r _start_ts _ < /proc/uptime; _start_ts=${_start_ts%.*}
  _confirmed=0

  while [ "$_confirmed" -eq 0 ]; do
    _ev=""
    if IFS= read -r -t 0.03 _ev <&3; then :
    elif IFS= read -r -t 0.03 _ev <&4; then :
    elif IFS= read -r -t 0.03 _ev <&5; then :
    elif IFS= read -r -t 0.03 _ev <&6; then :
    else
      # [FIX 2026-12-25] 这里必须休眠一下。
      #   正常情况四个 read 各等 0.03s，一轮约 0.12s；但只要某个 getevent 进程
      #   退出（设备不存在 / 权限不足 / 被 kill），对应 FIFO 的写端就关闭了，
      #   read 会立刻返回 EOF 而不再等待 —— 四个 fd 全 EOF 时这个 while 会变成
      #   无延迟空转，把一个大核吃满。实测换机型时 event0/event4 可能不存在。
      sleep 0.03
      read -r _now_u _ < /proc/uptime; _now_u=${_now_u%.*}
      _el=$(( _now_u - _start_ts ))
      if [ "$_el" -ge "$IDLE_TIMEOUT" ]; then
        echo ""
        echo "⏱ ${IDLE_TIMEOUT} 秒无操作，自动退出。"
        _KEEP=0
        _confirmed=2
        break
      fi
      continue
    fi
    [ -z "$_ev" ] && continue
    [ "$_ev" = "$_last" ] && continue
    _last="$_ev"

    _key=""
    case "$_ev" in
      *KEY_VOLUMEUP*DOWN*)      _key="up" ;;
      *KEY_VOLUMEDOWN*DOWN*)    _key="down" ;;
      *BTN_TRIGGER_HAPPY*DOWN*) _key="confirm" ;;
      *KEY_POWER*DOWN*)         _key="confirm" ;;
    esac
    [ -z "$_key" ] && continue

    if [ "$_key" = "confirm" ]; then
      _confirmed=1
      break
    fi
    read -r _start_ts _ < /proc/uptime; _start_ts=${_start_ts%.*}
    if [ "$_key" = "up" ]; then
      SEL=$((SEL - 1)); [ "$SEL" -lt 0 ] && SEL=$((_ITEM_N - 1))
    else
      SEL=$((SEL + 1)); [ "$SEL" -ge "$_ITEM_N" ] && SEL=0
    fi
    echo " 　→【$(_item_name $SEL)】"
  done

  [ "$_confirmed" -eq 2 ] && break

  echo ""
  case "$SEL" in
    0) do_start ;;
    1) do_module_update ;;
    2) do_kernel_update ;;
    3) do_restart ;;
    4) do_stop ;;
    5) echo "已退出终端"; _KEEP=0 ;;
  esac
  [ "$_KEEP" -eq 0 ] && break
  # 动作执行期间按的键会堆在 FIFO 里，回到菜单前清掉，避免误触发
  while IFS= read -r -t 0.01 _junk <&3; do :; done
  while IFS= read -r -t 0.01 _junk <&4; do :; done
  while IFS= read -r -t 0.01 _junk <&5; do :; done
  while IFS= read -r -t 0.01 _junk <&6; do :; done
  echo ""
  echo "（回到菜单，继续选择）"
done
