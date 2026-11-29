#!/system/bin/sh
# 网关一键诊断：把出问题时需要看的东西一次打印出来
PATH=/system/bin:/system/xbin:/data/adb/ksu/bin:$PATH
export PATH
D=/data/adb/gateway

echo "======== 基础状态 ========"
echo "时间        : $(date '+%F %T')"
echo "内核 mihomo : $(pgrep -x mihomo | head -1 || echo '未运行')"
echo "守护 daemon : $(ps -A -o PID,ARGS 2>/dev/null | awk '$2=="sh" && $3=="/data/adb/gateway/daemon.sh"{print $1; exit}')"
echo "看护 watchdog: $(ps -A -o PID,ARGS 2>/dev/null | awk '$2=="sh" && $3=="/data/adb/gateway/watchdog.sh"{print $1; exit}')"
echo "哨兵 sentinel: $(cat $D/sentinel.pid 2>/dev/null | while read p; do kill -0 "$p" 2>/dev/null && echo $p; done || echo '未运行')"
echo "App 进程    : $(pgrep -f com.dsh.gateway | head -1 || echo '未运行')"

echo "======== 网络 ========"
for i in wlan2 wlan1 wlan0 ap0; do
  A=$(ip -4 -o addr show dev "$i" 2>/dev/null | awk '{print $4}' | head -1)
  [ -n "$A" ] && echo "接口 $i : $A"
done
echo "默认路由    : $(ip route get 8.8.8.8 2>/dev/null | head -1 | awk '{print $3, $5}')"
echo "热点客户端  : $(ip neigh show dev wlan2 2>/dev/null | grep -cE '^[0-9]+\.') 台"

echo "======== 规则 ========"
echo "TPROXY 规则 : $(iptables -t mangle -S 2>/dev/null | grep -c TPROXY) 条（正常 2）"
echo "DNS 劫持    : $(iptables -t nat -S PREROUTING 2>/dev/null | grep -c 5354) 条（正常 2）"
echo "策略路由    : $(ip rule show 2>/dev/null | grep -c 2025) 条（正常 1）"
echo "监听端口    : $(ss -tln 2>/dev/null | grep -cE '7895|7891') 个（正常 2）"
echo "热点 IPv6   : $(cat /proc/sys/net/ipv6/conf/wlan2/disable_ipv6 2>/dev/null)（1=已禁用 0=开启）"
echo "守卫开关    : $(cat $D/v6guard.conf 2>/dev/null || echo '默认 ON')"

echo "======== 状态文件 ========"
echo "startup.state: $(tr '\n' ' ' < $D/startup.state 2>/dev/null)"
echo "last_state   : $(cat $D/last_state 2>/dev/null || echo '未记录')"

echo "======== 连通性 ========"
CN=$(curl -s -m 4 -o /dev/null -w '%{http_code}' http://www.baidu.com 2>/dev/null)
PX=$(curl -s -m 6 -x http://127.0.0.1:7891 -o /dev/null -w '%{http_code}' https://www.gstatic.com/generate_204 2>/dev/null)
IP=$(curl -s -m 8 -x http://127.0.0.1:7891 https://api.ipify.org 2>/dev/null | tr -d '\r\n')
echo "国内直连    : $CN（200/302 正常）"
echo "代理测境外  : $PX（204 正常）"
echo "代理出口 IP : ${IP:-获取失败}"

echo "======== 最近异常 ========"
grep -iE "error|failed|not found|No such file|超时|回滚|失败" $D/gateway.log 2>/dev/null | tail -5
echo "--- daemon ---"
tail -3 $D/daemon.log 2>/dev/null
echo "--- watchdog ---"
tail -3 $D/watchdog.log 2>/dev/null
echo "--- sentinel ---"
tail -3 $D/sentinel.log 2>/dev/null
