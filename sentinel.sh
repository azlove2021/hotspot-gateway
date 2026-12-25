#!/system/bin/sh
# 第三道防线：系统级哨兵
# 独立于 daemon 运行（由 service.d 拉起），每 5 分钟体检一次。
# 负责：daemon 掉了拉 daemon；应运行但内核没了拉网关；规则掉了重建。
# 不用 flock —— 那玩意在 mksh 下会假阳性（2026-11-29 实测）。
PATH=/system/bin:/system/xbin:/data/adb/ksu/bin:$PATH
export PATH

D=/data/adb/gateway
LOG=$D/sentinel.log
INTERVAL=${SENTINEL_INTERVAL:-300}
PIDFILE=$D/sentinel.pid

log(){ printf '[%s] %s\n' "$(date '+%F %T')" "$*" >> "$LOG"; }

# 单实例
if [ -f "$PIDFILE" ]; then
  OLD=$(cat "$PIDFILE" 2>/dev/null)
  if [ -n "$OLD" ] && kill -0 "$OLD" 2>/dev/null; then
    OLDCMD=$(tr '\0' ' ' < "/proc/$OLD/cmdline" 2>/dev/null)
    case "$OLDCMD" in
      *sentinel.sh*) exit 0 ;;
    esac
  fi
fi
echo $$ > "$PIDFILE"
log "哨兵启动 pid=$$ 间隔=${INTERVAL}s"

# 开机后先缓一缓，别和 daemon 抢
sleep 60

while true; do
  sleep "$INTERVAL"

  # 1) daemon 是否活着
  # 不能按 $1=="sh" 匹配：实际启动是 /system/bin/sh /data/adb/gateway/daemon.sh
  DAEMON=$(ps -A -o ARGS 2>/dev/null | grep -F "/data/adb/gateway/daemon.sh" | grep -v grep | head -1)
  if [ -z "$DAEMON" ]; then
    log "daemon 不在，重新拉起"
    rm -f "$D/daemon.pid"
    setsid /system/bin/sh "$D/daemon.sh" >/dev/null 2>&1 &
    sleep 5
  fi

  # 2) 应该运行但内核不在
  if [ "$(cat "$D/last_state" 2>/dev/null)" = "running" ] && ! pgrep -x mihomo >/dev/null 2>&1; then
    log "内核不在（last_state=running），重启网关"
    ( setsid /system/bin/sh "$D/gateway.sh" start >/dev/null 2>&1 & )
    sleep 20
  fi

  # 3) 内核在但规则掉了（黑洞状态）
  if pgrep -x mihomo >/dev/null 2>&1; then
    N=$(iptables -t mangle -S 2>/dev/null | grep -c TPROXY)
    if [ "$N" -lt 2 ]; then
      log "TPROXY 规则只有 ${N} 条，重建"
      ( setsid /system/bin/sh "$D/gateway.sh" restart >/dev/null 2>&1 & )
      sleep 20
    fi
  fi

  # 4) 热点 IPv6 兜底（daemon 的守卫也可能一起挂）
  if [ "$(cat "$D/v6guard.conf" 2>/dev/null)" != "OFF" ]; then
    for i in wlan2 ap0 wlan1; do
      if ip -4 addr show dev "$i" 2>/dev/null | grep -q "inet "; then
        if [ "$(cat /proc/sys/net/ipv6/conf/$i/disable_ipv6 2>/dev/null)" = "0" ]; then
          echo 1 > "/proc/sys/net/ipv6/conf/$i/disable_ipv6" 2>/dev/null
          log "$i 的 IPv6 被恢复，哨兵已重新禁用"
        fi
        break
      fi
    done
  fi
done
