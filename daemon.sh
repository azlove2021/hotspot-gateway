#!/system/bin/sh
# 热点网关 root 守护：给 App 提供命令执行通道 + 心跳保活
# 协议：App 写 files/seq（序号）与 files/cmd（命令）；守护执行后写 files/out 并更新 files/done
PATH=/system/bin:/system/xbin:/data/adb/ksu/bin:$PATH
export PATH

D=/data/adb/gateway
APPD=/data/data/com.dsh.gateway/files
LOG=$D/daemon.log
HB=$APPD/heartbeat

log(){ printf '[%s] %s\n' "$(date '+%F %T')" "$*" >> $LOG; }

mkdir -p "$APPD" 2>/dev/null
chmod 777 "$APPD" 2>/dev/null
# 单实例保护
PIDFILE=$D/daemon.pid
if [ -f "$PIDFILE" ]; then
  OLD=$(cat "$PIDFILE" 2>/dev/null)
  if [ -n "$OLD" ] && [ "$OLD" != "$$" ] && kill -0 "$OLD" 2>/dev/null; then
    # 二次确认：该 PID 的 cmdline 必须真的包含 daemon.sh，否则是 PID 复用
    OLDCMD=$(tr '\0' ' ' < "/proc/$OLD/cmdline" 2>/dev/null)
    case "$OLDCMD" in
      *daemon.sh*)
        log "已有实例 pid=$OLD，本实例退出"
        exit 0
        ;;
      *)
        log "pidfile 残留（$OLD 已被其他进程占用：${OLDCMD:0:40}），继续启动"
        ;;
    esac
  fi
fi
echo $$ > "$PIDFILE"
log "daemon 启动 pid=$$"

TICK=1

# 开机/重启恢复：上次是运行状态就自动把网关拉起来（等热点就绪）
if [ "$(cat "$D/last_state" 2>/dev/null)" = "running" ] && ! pgrep -x mihomo >/dev/null 2>&1; then
  log "上次为运行状态，10 秒后自动恢复网关"
  ( sleep 10; sh "$D/gateway.sh" start >/dev/null 2>&1 ) &
fi
LAST_SEQ=$(cat "$APPD/seq" 2>/dev/null)
case "$LAST_SEQ" in ''|*[!0-9]*) LAST_SEQ=0 ;; esac

while true; do
  sleep 1

  # ---------- 命令通道 ----------
  if [ -f "$APPD/cmd" ] && [ -f "$APPD/seq" ]; then
    SEQ=$(cat "$APPD/seq" 2>/dev/null)
    case "$SEQ" in
      ''|*[!0-9]*) SEQ=0 ;;
    esac
    if [ "$SEQ" -gt "$LAST_SEQ" ] 2>/dev/null; then
      : # 正常递增
    elif [ "$SEQ" -lt "$LAST_SEQ" ] 2>/dev/null && [ "$SEQ" -le 3 ]; then
      # App 重装/清数据后 seq 回到 1：视作新序列起点，允许执行
      LAST_SEQ=0
    fi
    if [ "$SEQ" -gt "$LAST_SEQ" ] 2>/dev/null; then
      LAST_SEQ=$SEQ
      CMD=$(cat "$APPD/cmd" 2>/dev/null)
      if [ -n "$CMD" ]; then
        # 加超时：长命令不能冻住整个守护（心跳/自愈/守卫全靠循环）
        OUT=$(timeout 90 sh -c "$CMD" 2>&1)
        printf '%s' "$OUT" > "$APPD/out"
        chmod 666 "$APPD/out" 2>/dev/null
        printf '%s' "$SEQ" > "$APPD/done"
        chmod 666 "$APPD/done" 2>/dev/null
        log "seq=$SEQ cmd=$(printf '%s' "$CMD" | head -c 60)"
      fi
    fi
  fi

  # ---------- 自愈：应运行但内核没了（崩溃/被系统杀）----------
  if [ $((TICK % 30)) -eq 0 ] && [ "$(cat "$D/last_state" 2>/dev/null)" = "running" ] && ! pgrep -x mihomo >/dev/null 2>&1; then
    log "检测到内核未运行（应运行），自动重启网关"
    ( sh "$D/gateway.sh" start >/dev/null 2>&1 ) &
  fi

  # ---------- 热点 IPv6 守卫（每 10 秒；系统重开热点会恢复 IPv6）----------
  if [ $((TICK % 3)) -eq 0 ] && [ -x "$D/hotspot_v6guard.sh" ]; then
    sh $D/hotspot_v6guard.sh 2>/dev/null
  fi

  # ---------- 订阅定时更新（每 60 秒检查一次是否到期）----------
  TICK=$((TICK + 1))
  if [ $((TICK % 60)) -eq 0 ] && [ -x "$D/sub_manager.sh" ]; then
    sh $D/sub_manager.sh check >> $LOG 2>&1
  fi

  # ---------- 存活标记（App 的 daemonAlive 读它，不占命令通道）----------
  if [ $((TICK % 5)) -eq 0 ]; then
    echo "$(date +%s)" > "$APPD/daemon_alive" 2>/dev/null
    chmod 644 "$APPD/daemon_alive" 2>/dev/null
  fi

  # ---------- 日志轮转（超过 1MB 转一份，避免无限增长）----------
  if [ $((TICK % 3600)) -eq 0 ]; then
    for lf in "$LOG" "$D/gateway.log" "$D/watchdog.log" "$D/sentinel.log"; do
      SZ=$(wc -c < "$lf" 2>/dev/null)
      [ "${SZ:-0}" -gt 1048576 ] && { mv "$lf" "$lf.1" 2>/dev/null; : > "$lf" 2>/dev/null; }
    done
  fi

  # ---------- 心跳看护：App 关了就把网络恢复（10 秒一次即可，原来每秒跑）----------
  if [ $((TICK % 10)) -eq 0 ] && pgrep -x mihomo >/dev/null 2>&1 && [ -f "$D/heartbeat_watch" ]; then
    if [ -f "$HB" ]; then
      MT=$(stat -c %Y "$HB" 2>/dev/null)
      case "$MT" in ''|*[!0-9]*) MT=0 ;; esac
      AGE=$(( $(date +%s) - MT ))
      # 30 分钟没心跳才恢复（原来 90 秒太激进：切后台/锁屏就会误杀）
      if [ "$AGE" -gt 1800 ]; then
        log "心跳超时 ${AGE}s → 恢复默认网络"
        sh $D/panic.sh >> $LOG 2>&1
      fi
    fi
  fi
done
