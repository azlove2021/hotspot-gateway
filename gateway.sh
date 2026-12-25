#!/system/bin/sh
# A 手机热点网关：mihomo + TPROXY，只代理热点客户端，不碰本机流量
# 用法:
#   gateway.sh start          # 只代理热点（B 手机连上即可用）
#   gateway.sh start --all    # 热点 + 本机 WiFi/移动数据（测试用，会影响本机）
#   gateway.sh stop           # 停止并恢复网络
#   gateway.sh panic          # 强制恢复（异常保命）
#   gateway.sh status
PATH=/system/bin:/system/xbin:/data/adb/ksu/bin:$PATH
export PATH

DIR=/data/adb/gateway
TP=$DIR/tproxy.sh
TPL=$DIR/tproxy.conf.tmpl
LOG=$DIR/gateway.log
log(){ printf '[%s] %s\n' "$(date '+%F %T')" "$*" >> $LOG; }

# 启动阶段：供 App 轮询显示进度与最终结果
# 启动失败计数：连续多轮失败才放弃自动重试，避免网络抖动一次就永久停摆
record_fail(){
  N=$(cat $DIR/fail_count 2>/dev/null)
  case "$N" in ''|*[!0-9]*) N=0 ;; esac
  N=$((N + 1))
  echo "$N" > $DIR/fail_count 2>/dev/null
  # 不再把 last_state 写成 stopped（那违反"只有用户点停止才 stopped"的设计）
  if [ "$N" -ge 10 ]; then
    log "连续启动失败 ${N} 次（保留运行意图，继续自动重试；App 里可手动停止）"
  else
    log "启动失败第 ${N} 次，保留运行意图，稍后自动重试"
  fi
}

clear_fail(){ rm -f $DIR/fail_count 2>/dev/null; }

set_stage(){
  {
    echo "STAGE=$1"
    echo "MSG=$2"
    echo "TS=$(date +%s)"
    [ -n "$3" ] && echo "EXIT_IP=$3"
  } > $DIR/startup.state 2>/dev/null
}

detect_hotspot(){
  for ifc in wlan2 ap0 ap1 swlan0 softap0 wlan1; do
    if ip -4 addr show dev "$ifc" 2>/dev/null | grep -q 'inet '; then
      ip4=$(ip -4 -o addr show dev "$ifc" | awk '{print $4}' | head -1)
      net=$(echo "$ip4" | cut -d/ -f1 | awk -F. '{print $1"."$2"."$3".0/24"}')
      echo "$ifc@$net"
      return 0
    fi
  done
  return 1
}

gen_conf(){
  MODE="$1"
  if [ ! -f "$TPL" ]; then
    log "模板缺失: $TPL"
    echo "❌ 配置模板缺失: $TPL"
    return 1
  fi
  HS=$(detect_hotspot)
  if [ -n "$HS" ]; then
    HIF=${HS%%@*}; HNET=${HS#*@}
    sed -e "s|^HOTSPOT_INTERFACE=.*|HOTSPOT_INTERFACE=\"$HIF\"|" \
        -e "s|^HOTSPOT_SUBNET_IPV4=.*|HOTSPOT_SUBNET_IPV4=\"$HNET\"|" \
        -e "s|^PROXY_HOTSPOT=.*|PROXY_HOTSPOT=1|" "$TPL" > $DIR/tproxy.conf
    log "热点接口=$HIF 网段=$HNET"
    echo "热点接口: $HIF ($HNET)"
  else
    sed -e "s|^HOTSPOT_INTERFACE=.*|HOTSPOT_INTERFACE=\"wlan0\"|" \
        -e "s|^HOTSPOT_SUBNET_IPV4=.*|HOTSPOT_SUBNET_IPV4=\"192.168.43.0/24\"|" \
        -e "s|^PROXY_HOTSPOT=.*|PROXY_HOTSPOT=0|" "$TPL" > $DIR/tproxy.conf
    log "未检测到热点接口（先开热点再 start 才能代理热点）"
  fi
  if [ "$MODE" = "all" ]; then
    sed -i -e "s|^PROXY_WIFI=.*|PROXY_WIFI=1|" -e "s|^PROXY_MOBILE=.*|PROXY_MOBILE=1|" $DIR/tproxy.conf
  else
    sed -i -e "s|^PROXY_WIFI=.*|PROXY_WIFI=0|" -e "s|^PROXY_MOBILE=.*|PROXY_MOBILE=0|" $DIR/tproxy.conf
  fi
  # 生成后自检：空文件或仍有 AUTO 残留 → 拒绝启动
  if [ ! -s "$DIR/tproxy.conf" ] || grep -q '="AUTO"' "$DIR/tproxy.conf" 2>/dev/null; then
    log "tproxy.conf 生成异常（空或含 AUTO），拒绝启动"
    echo "❌ tproxy.conf 生成异常"
    return 1
  fi
}

selfcheck(){   # 0=健康 1=整体不通 2=本机被代理但境外不通
  ok_cn=0; ok_out=0
  for i in 1 2 3; do
    # 并行测国内直连 + 境外（原来串行，3 轮最坏 27 秒 → 并行后省一半）
    curl -s -m 4 -o /dev/null -w '%{http_code}' http://www.baidu.com > "$DIR/.sc_cn" 2>/dev/null &
    P1=$!
    curl -s -m 5 -o /dev/null -w '%{http_code}' https://www.gstatic.com/generate_204 > "$DIR/.sc_out" 2>/dev/null &
    P2=$!
    wait $P1 2>/dev/null; wait $P2 2>/dev/null
    c=$(tr -d '\r\n' < "$DIR/.sc_cn" 2>/dev/null)
    c2=$(tr -d '\r\n' < "$DIR/.sc_out" 2>/dev/null)
    case "$c" in 200|301|302) ok_cn=1;; esac
    [ "$c2" = "204" ] && ok_out=1
    [ $ok_cn -eq 1 ] && break
    [ $i -lt 3 ] && sleep 2
  done
  rm -f "$DIR/.sc_cn" "$DIR/.sc_out"
  log "自检: 国内=$ok_cn 境外=$ok_out"

  # 国内不通但境外通 → 链路是好的，只是国内探测点抖动，不当作故障
  if [ $ok_cn -eq 0 ] && [ $ok_out -eq 1 ]; then
    log "国内探测失败但境外可达，判定为抖动，不回滚"
    return 0
  fi
  [ $ok_cn -eq 1 ] || return 1
  [ "$MODE_ALL" = "all" ] && [ $ok_out -eq 0 ] && return 2
  return 0
}

start(){
  MODE="$1"
  [ "$MODE" = "--all" ] && MODE="all"

  # 防并发：App 点击 + daemon 自愈可能同时触发。
  # 用 mkdir 的原子性做锁——flock 在 mksh 下不会把 fd 传给子进程，
  # 会恒定报 Bad file descriptor 导致假阳性（实测自愈 100% 失效，2026-11-29）
  LOCKDIR=$DIR/.startlock
  if ! mkdir "$LOCKDIR" 2>/dev/null; then
    AGE=0
    if [ -d "$LOCKDIR" ]; then
      MT=$(stat -c %Y "$LOCKDIR" 2>/dev/null)
      case "$MT" in ''|*[!0-9]*) MT=0 ;; esac
      NOWTS=$(date +%s)
      AGE=$(( NOWTS - MT ))
    fi
    if [ "$AGE" -gt 120 ]; then
      log "清理陈旧启动锁（${AGE}s）"
      rmdir "$LOCKDIR" 2>/dev/null
      mkdir "$LOCKDIR" 2>/dev/null || { echo "启动进行中，请稍候"; return 0; }
    else
      log "已有启动进程在跑（${AGE}s），忽略本次重复请求"
      echo "启动进行中，请稍候"
      return 0
    fi
  fi
  trap 'rmdir "$LOCKDIR" 2>/dev/null' EXIT
  log "=== start ($MODE) ==="
  # 冻结旧守护；只有存在残留规则时才做全量清理（省 4 秒）
  touch $DIR/stopping
  pkill -f "$DIR/watchdog.sh" 2>/dev/null
  pkill -x mihomo 2>/dev/null
  if iptables -t mangle -L PROXY_PREROUTING -n >/dev/null 2>&1 || ip rule show 2>/dev/null | grep -q 2025; then
    # 只清规则，不改 last_state（keep），避免把"用户想运行"的意图抹掉
    sh $DIR/panic.sh keep >/dev/null 2>&1
  fi
  rm -f $DIR/stopping

  # 1) 生成配置
  set_stage starting "准备配置"
  if ! gen_conf "$MODE"; then
    set_stage failed "配置生成失败（模板缺失或异常）"
    return 1
  fi

  # 2) 启动核心并等端口
  set_stage starting "启动代理内核"
  cd $DIR
  (setsid ./mihomo -d $DIR >> $DIR/run.log 2>&1 </dev/null &)
  i=0
  while [ $i -lt 60 ]; do
    ss -tln 2>/dev/null | grep -q ':7895' && break
    i=$((i + 1))
    usleep 150000 2>/dev/null || sleep 1
  done
  if ! ss -tln 2>/dev/null | grep -q ':7895'; then
    log "核心未就绪，放弃（未改任何规则）"
    pkill -x mihomo 2>/dev/null
    set_stage failed "代理内核启动失败（端口未就绪）"
    echo "❌ mihomo 启动失败，网络未做任何改动"
    return 1
  fi
  log "mihomo 就绪 pid=$(pgrep -x mihomo)"

  # 3) 应用 TPROXY 规则
  set_stage rules "应用分流规则（约 5 秒）"
  if ! sh $TP -d $DIR start >> $LOG 2>&1; then
    log "tproxy 规则安装失败 → 回滚"
    sh $DIR/panic.sh keep >/dev/null 2>&1
    record_fail
    set_stage failed "分流规则安装失败"
    echo "❌ 规则安装失败，已回滚"
    return 3
  fi

  # 3.5) 热点客户端 DNS 劫持：mangle 主链放行 53，nat 转给 mihomo DNS
  HSIF=$(detect_hotspot)
  if [ -n "$HSIF" ]; then
    HSIF=${HSIF%%@*}
    for proto in udp tcp; do
      # IPv4
      iptables -t mangle -D PREROUTING -i "$HSIF" -p $proto --dport 53 -j RETURN 2>/dev/null
      iptables -t mangle -I PREROUTING 1 -i "$HSIF" -p $proto --dport 53 -j RETURN
      iptables -t nat -D PREROUTING -i "$HSIF" -p $proto --dport 53 -j REDIRECT --to-ports 5354 2>/dev/null
      iptables -t nat -I PREROUTING 1 -i "$HSIF" -p $proto --dport 53 -j REDIRECT --to-ports 5354
      # IPv6（iPhone 走 v6 时必须一起劫持）
      ip6tables -t mangle -D PREROUTING -i "$HSIF" -p $proto --dport 53 -j RETURN 2>/dev/null
      ip6tables -t mangle -I PREROUTING 1 -i "$HSIF" -p $proto --dport 53 -j RETURN 2>/dev/null
      ip6tables -t nat -D PREROUTING -i "$HSIF" -p $proto --dport 53 -j REDIRECT --to-ports 5354 2>/dev/null
      ip6tables -t nat -I PREROUTING 1 -i "$HSIF" -p $proto --dport 53 -j REDIRECT --to-ports 5354 2>/dev/null
    done
    log "DNS 劫持：$HSIF 的 53 → 5354"

    # 关键：禁用热点接口 IPv6。内核没有 ip6tables nat 表，v6 DNS 无法劫持，
    # 而 iPhone/iPad 会优先走 IPv6 从而完全绕过代理（现象：国内能上、国外不通）
    # 但如果用户在 App 里把 IPv6 守卫关了（v6guard=OFF），尊重用户选择不再禁用
    if grep -qx "OFF" "$DIR/v6guard.conf" 2>/dev/null; then
      log "IPv6 守卫已关闭（OFF），不禁用 $HSIF 的 IPv6"
    else
      echo 1 > /proc/sys/net/ipv6/conf/$HSIF/disable_ipv6 2>/dev/null
      log "已禁用 $HSIF 的 IPv6（强制客户端走 IPv4，否则 v6 绕过代理）"
    fi
  fi

  # 4) 自检 + 失败自动回滚
  set_stage checking "验证国内连通性"
  MODE_ALL="$MODE"
  selfcheck
  rc=$?
  if [ $rc -eq 1 ]; then
    log "国内网络不通 → 回滚（保留运行意图，稍后重试）"
    sh $DIR/panic.sh keep >/dev/null 2>&1
    record_fail
    set_stage failed "自检失败：国内网络不通（会自动重试）"
    echo "❌ 自检失败（国内不通），已自动回滚，网络已恢复"
    return 2
  fi
  if [ $rc -eq 2 ]; then
    log "境外不通 → 回滚（保留运行意图，稍后重试）"
    sh $DIR/panic.sh keep >/dev/null 2>&1
    record_fail
    set_stage failed "自检失败：节点不通（会自动重试）"
    echo "❌ 自检失败（节点不通），已自动回滚，网络已恢复"
    return 2
  fi

  touch $DIR/heartbeat_watch
  # 关键：重置心跳时间。否则 daemon 看到 11 天前的旧心跳会立刻判定"App 已死"→ panic
  # （2026-12-25 实测：启动 4 秒后被自己拆掉，AGE=1013429s）
  touch /data/data/com.dsh.gateway/files/heartbeat 2>/dev/null || true

  # 4.5) 出口验证放后台：ready 立即写，不等外网测速（启动速度优化）
  EXIP=""
  set_stage ready "代理已生效"
  clear_fail
  echo "running" > $DIR/last_state
  (
    for i in 1 2 3; do
      EXIP=$(curl -s -m 8 -x "http://127.0.0.1:7891" https://api.ipify.org 2>/dev/null | tr -d '\r\n')
      [ -n "$EXIP" ] && break
      sleep 3
    done
    if [ -n "$EXIP" ]; then
      log "代理出口: $EXIP"
      if grep -q '^EXIT_IP=' "$DIR/startup.state" 2>/dev/null; then
        sed -i "s/^EXIT_IP=.*/EXIT_IP=$EXIP/" "$DIR/startup.state" 2>/dev/null
      else
        echo "EXIT_IP=$EXIP" >> "$DIR/startup.state" 2>/dev/null
      fi
    else
      log "代理出口验证失败（规则已应用，但出口未通）"
    fi
  ) &

  # 5) 守护
  (setsid sh $DIR/watchdog.sh >> $LOG 2>&1 </dev/null &)
  HS=$(detect_hotspot)
  if [ "$MODE" = "all" ]; then
    echo "✅ 网关已启动（本机 + 热点都走代理）"
  else
    echo "✅ 网关已启动，只代理热点客户端，本机不受影响"
  fi
  [ -n "$HS" ] && echo "   热点接口: ${HS%%@*}  网段: ${HS#*@}" || echo "   ⚠️ 当前没检测到热点，B 手机连上后需再执行一次 restart"
  return 0
}

case "$1" in
  start) start "$2";;
  stop)  touch $DIR/stopping; sh $DIR/panic.sh; echo "已停止";;
  panic) sh $DIR/panic.sh;;
  restart) touch $DIR/stopping; sh $DIR/panic.sh keep >/dev/null 2>&1; sleep 1; start "$2";;
  status)
    echo "mihomo: $(pgrep -x mihomo || echo 未运行)"
    echo "watchdog: $(pgrep -f watchdog.sh | head -1 || echo 未运行)"
    ss -tln 2>/dev/null | grep -E '7891|7895|9095'
    echo "--- 热点 ---"; detect_hotspot || echo "未检测到热点"
    echo "--- 规则 ---"; iptables -t mangle -S 2>/dev/null | grep -cE 'TPROXY|PROXY_'
    ip rule show | grep 2025 || echo "无策略路由"
    ;;
  *) echo "用法: $0 start [--all] | stop | restart | panic | status";;
esac
