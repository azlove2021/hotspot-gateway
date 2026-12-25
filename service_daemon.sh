#!/system/bin/sh
# 开机拉起网关守护（只启动命令通道，不启用任何代理规则）
PATH=/system/bin:/system/xbin:/data/adb/ksu/bin:$PATH
export PATH

# 1) 等系统启动完成
i=0
while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ] && [ $i -lt 60 ]; do
  sleep 2
  i=$((i + 1))
done
sleep 12

# 2) 等 /system/bin 真正可用（KernelSU 模块挂载有延迟，早跑会报 sh not found）
i=0
while [ $i -lt 20 ]; do
  if [ -x /system/bin/sh ] && [ -x /system/bin/date ] && [ -x /system/bin/toybox ]; then
    break
  fi
  sleep 3
  i=$((i + 1))
done
[ -x /system/bin/sh ] || exit 0

# 3) 启动守护（pidfile 由 daemon 自己校验，残留不会挡路）
if ! ps -A -o ARGS 2>/dev/null | grep -F "/data/adb/gateway/daemon.sh" | grep -qv grep; then
  setsid /system/bin/sh /data/adb/gateway/daemon.sh >/dev/null 2>&1 &
fi

# 4) 启动系统级哨兵（第三道防线，独立进程，5 分钟体检一次）
if ! ps -A -o ARGS 2>/dev/null | grep -F "/data/adb/gateway/sentinel.sh" | grep -qv grep; then
  setsid /system/bin/sh /data/adb/gateway/sentinel.sh >/dev/null 2>&1 &
fi
