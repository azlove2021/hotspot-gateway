# 热点网关 shell 脚本代码审计

- 审计对象：`gateway.sh`、`daemon.sh`、`watchdog.sh`、`sentinel.sh`、`panic.sh`、`status.sh`、`sub_manager.sh`、`import_sub.sh`、`rebuild_groups.sh`、`hotspot_v6guard.sh`、`service_daemon.sh`、`gwctl.sh`、`doctor.sh`，以及 `tproxy.sh` / `tproxy.conf.tmpl` 的调用接口；App 侧只作为触发路径引用。
- 审计快照：2026-12-25 15:37（工作区文件此前刚被并发修过一轮，行号以该快照为准；`AUDIT-app.md` 已覆盖的 App/命令通道并发问题本报告不重复）。
- 方法：静态逐行审查 + 在手机上用 `/system/bin/sh`(mksh)/toybox 验证语义 + 用 `/data/adb/gateway/mihomo -t` 在 `/data/local/tmp` 临时目录做最小配置验证 + 只读查看现网日志/规则。未修改任何被测文件。
- 结论：P0 × 3，P1 × 6，P2 × 8。

---

## P0

### P0-1 订阅热重载失败时会无条件重启网关，用户已停止也会被重新启动

- **严重度**：P0
- **位置**：`sub_manager.sh:57-64`（兜底 `gateway.sh restart`）、`daemon.sh:90-92`（每 60 秒无条件 `sub_manager.sh check`）
- **证据**：

```sh
# sub_manager.sh:57-64
  case "$CODE" in
    200|204) echo "OK|已更新，节点 $CNT 个（热重载）" ;;
    *)
      echo "热重载失败($CODE)，改为重启"
      sh $D/gateway.sh restart >/dev/null 2>&1
      echo "OK|已更新，节点 $CNT 个（重启）"
      ;;
  esac
```

```sh
# daemon.sh:90-92 —— 不检查 last_state / mihomo 是否在跑
  if [ $((TICK % 60)) -eq 0 ] && [ -x "$D/sub_manager.sh" ]; then
    sh $D/sub_manager.sh check >> $LOG 2>&1
  fi
```

- **触发场景**：用户点「停止恢复」→ `panic.sh` 把 `last_state` 写为 `stopped`、杀掉 mihomo。daemon 仍在运行；到订阅下一次到期（默认 6 小时，App 可设 1 小时），`sub_manager.sh check` 照常执行：下载导入成功 → 写 `save`（`SUB_LAST=now`）→ 调 `127.0.0.1:9095` 热重载，此时 mihomo 不在，`curl` 得到 `000` → 进入 `*)` 分支 → `gateway.sh restart` → `panic keep` + `start` → 检测到热点 → 网关重新启动并把 `last_state` 改回 `running`。用户明确停止的代理在数小时内被自己打开。现网 `daemon.log` 中反复出现 `热重载失败(000)，改为重启`，说明这个分支实际高频命中（mihomo 未运行的时段就会是 000）。
- **修复建议**：只有在网关本来就在运行时才做热重载/重启；停止态只更新配置文件：

```sh
case "$CODE" in
  200|204) echo "OK|已更新，节点 $CNT 个（热重载）" ;;
  *)
    if [ "$(cat "$D/last_state" 2>/dev/null)" = "running" ] && pgrep -x mihomo >/dev/null 2>&1; then
      echo "热重载失败($CODE)，改为重启"
      sh "$D/gateway.sh" restart >/dev/null 2>&1
    else
      echo "OK|配置已更新（网关未运行，仅落盘，下次启动生效）"
    fi
    ;;
esac
```

另外建议 `gateway.sh restart` 前记录/恢复，或提供 `gateway.sh reload` 只热重载不启停。

---

### P0-2 watchdog 国内探测连续失败两次就 `panic.sh` 不带 `keep`，把 `last_state` 写成 stopped，自愈永久失效

- **严重度**：P0
- **位置**：`watchdog.sh:42-45`（对比同文件 22/29 行已用 `panic.sh keep`）
- **证据**：

```sh
# watchdog.sh:40-46
      FAIL=$((FAIL + 1))
      wlog "国内连通性异常（第 $FAIL 次，code=$code）"
      if [ "$FAIL" -ge 2 ]; then
        wlog "连续异常 → 自动恢复"
        sh $D/panic.sh >> $LOG 2>&1
        exit 0
      fi
```

- **触发场景**：watchdog 每 3 轮（约 15 秒）用 `curl http://www.baidu.com` 直连测一次，连续 2 次非 200/301/302（间隔约 30 秒）就调用不带 `keep` 的 `panic.sh`。`panic.sh` 在非 keep 分支执行 `echo "stopped" > last_state`，之后 daemon 的 `last_state=running` 自愈、sentinel 的 `last_state=running` 拉起全部不再生效，网关永久停住直到用户手动启动。常见触发：本机 Wi-Fi/移动数据切换或短时断网 30 秒；手机连到无法直连百度（被墙/企业网/酒店门户）的网络；运营商临时抖动。现网 `watchdog.log` 2026-12-13 19:52:16 就有 `连续异常 → 自动恢复` 后网关被停的记录。这个行为与同一文件 22/29 行刚改成 `keep` 的意图自相矛盾。
- **修复建议**：

```sh
if [ "$FAIL" -ge 2 ]; then
  wlog "连续异常 → 自动恢复（保留运行意图）"
  sh $D/panic.sh keep >> $LOG 2>&1
  exit 0
fi
```

更稳的做法：watchdog 只负责清理规则和 `keep`，是否恢复/停止交给 daemon 依据 `last_state` 决定；同时检测点不应只依赖百度（可同时接受 `gstatic generate_204` / 223.5.5.5:53 等，避免探测点本身被墙导致误杀）。

---

### P0-3 `import_sub.sh` 在 `rebuild_groups.sh` 之前做 `mihomo -t`：节点改名后校验必失败并回滚，订阅更新永远失败

- **严重度**：P0
- **位置**：`import_sub.sh:61-73`
- **证据**：

```sh
# import_sub.sh:61-73
chmod 600 "$CFG"
# 配置校验：替换后若 mihomo 加载不了，回退备份（否则之后每次启动都失败）
if [ -x "$D/mihomo" ] && ! "$D/mihomo" -t -d "$D" >/dev/null 2>&1; then
  echo "ERR 配置校验失败，回滚备份"
  cp "$BAK" "$CFG" 2>/dev/null
  exit 4
fi
...
if [ -x "$D/rebuild_groups.sh" ]; then
  sh "$D/rebuild_groups.sh"
```

- **触发场景**：订阅更新后节点名/节点集合发生变化（机场加删节点、改名、换入口，很常见）。第 54-59 行刚把 `config.yaml` 的 `proxies` 换成新节点，但 `proxy-groups` 还是旧的、引用旧节点名；mihomo 对「proxy-group 引用了不存在的 proxy」是**硬错误**（本机实测 `mihomo -t`：`proxy group[0]: 自动选择: 'OldNodeX' not found` / `configuration file ... test failed`）。于是校验失败 → `cp "$BAK" "$CFG"` 回滚 → 退出码 4。随后 `sub_manager.sh:46-50` 因 `RC=4` 不更新 `SUB_LAST`，daemon 的 60 秒定时检查会每次都重新下载（`curl` 最长 40s）、重新失败，形成死循环，且每次阻塞 daemon 数十秒。只要机场节点名变过，订阅自动更新就永远失败。
- **修复建议**：先重建策略组再校验，并把校验/回滚包住整个「替换 proxies + 重建 groups」流程：

```sh
# 替换 proxies 后
if [ -x "$D/rebuild_groups.sh" ]; then sh "$D/rebuild_groups.sh"; fi
if [ -x "$D/mihomo" ] && ! "$D/mihomo" -t -d "$D" >/dev/null 2>&1; then
  echo "ERR 配置校验失败，回滚备份"
  cp "$BAK" "$CFG" 2>/dev/null
  exit 4
fi
```

同时 `sub_manager.sh` 在更新失败后应记录退避时间（例如写入 `.sub_retry_after`），不要每 60 秒重新拉取。

---

## P1

### P1-1 daemon 启动恢复的「10 秒等待热点」被 TICK=0 自愈立即打破；无热点启动仍写 `running`

- **严重度**：P1
- **位置**：`daemon.sh:39-43` 与 `daemon.sh:77-81`；`gateway.sh:66-70`、`gateway.sh:237-249`
- **证据**：

```sh
# daemon.sh:39-43
if [ "$(cat "$D/last_state" 2>/dev/null)" = "running" ] && ! pgrep -x mihomo >/dev/null 2>&1; then
  log "上次为运行状态，10 秒后自动恢复网关"
  ( sleep 10; sh "$D/gateway.sh" start >/dev/null 2>&1 ) &
fi
```

```sh
# daemon.sh:77-81（TICK 初值 0，循环第一轮 sleep 1 后即命中 TICK%30==0）
  if [ $((TICK % 30)) -eq 0 ] && [ "$(cat "$D/last_state" 2>/dev/null)" = "running" ] && ! pgrep -x mihomo >/dev/null 2>&1; then
    log "检测到内核未运行（应运行），自动重启网关"
    ( sh "$D/gateway.sh" start >/dev/null 2>&1 ) &
  fi
```

- **触发场景**：任何一次「`last_state=running` 时重启手机」的正常路径。daemon 启动后第 1 秒，TICK=0 的自愈检查就触发了 `gateway.sh start`，远早于它自己日志里承诺的 10 秒；开机时热点几乎不可能已经打开。`gateway.sh:66-70` 于是走「未检测到热点」分支：`HOTSPOT_INTERFACE="wlan0"`、`PROXY_HOTSPOT=0`，随后 `selfcheck`/出口校验通过，第 239 行仍写 `last_state=running`、`stage=ready`。等用户之后打开热点（wlan2），不会再重新生成配置，也不会给 wlan2 装 DNS 劫持规则/禁用 IPv6；第 249 行的警告只打到 stdout（App 用后台方式启动并丢弃输出），用户看不到。此时 App 因 `running=1` 把「启动网关」按钮置灰，只能点「重启」。另外 10 秒后那个被 sleep 的子进程仍会再跑一次 `gateway.sh start`（若第一次已结束，还会触发一次多余的 panic+重启）。
- **修复建议**：
  - 去掉 `sleep 10` 单独后台块，或让自愈循环从 `TICK=1` 开始 / 条件加 `[ "$TICK" -gt 0 ]`，统一由同一路径等待热点；
  - 无热点时不要当作启动成功写 `running`：可停在 `degraded`/`waiting_hotspot`，或者在 `start` 完成后登记「热点接口出现时自动重配」（例如 daemon 发现 `detect_hotspot` 结果与 tproxy.conf 不一致时触发 `restart`），或者至少不要让 App 把启动按钮置灰；
  - 警告要写入 `startup.state`（`MSG`）供 App 展示。

---

### P1-2 `last_state` 意图状态机不成立：从 stopped 首次启动失败不重试；连续 10 次失败又被改回 stopped

- **严重度**：P1
- **位置**：`gateway.sh:20-31`（`record_fail`）、`gateway.sh:237-239`（只有成功才写 `running`）
- **证据**：

```sh
# gateway.sh:20-31
record_fail(){
  ...
  if [ "$N" -ge 10 ]; then
    echo "stopped" > $DIR/last_state 2>/dev/null
    log "连续启动失败 ${N} 次，已停止自动重试（App 里可手动再启动）"
  else
    log "启动失败第 ${N} 次，保留运行意图，稍后自动重试"
  fi
}
```

- **触发场景**：
  1. 上一次是用户主动停止（`last_state=stopped`）。用户点启动时若恰好节点/网络不可用，`start` 在自检处失败 → `record_fail`（N=1，不改 last_state）→ `last_state` 仍是 `stopped`。daemon/sentinel 的自愈条件都要求 `last_state=running`，于是**一次失败就再也没人重试**，但日志却写「保留运行意图，稍后自动重试」。
  2. 已经在运行态（`last_state=running`）时节点连续不可用，daemon 每 30 秒重试，约 5 分钟累计 10 次失败后，`record_fail` 把 `last_state` 写成 `stopped`。用户意图明明还是「要运行」，恢复后也不会自动拉起，只能手动再点；这与约束「只有用户点停止才写 stopped」直接冲突。
- **修复建议**：
  - 用户发起启动时就把意图落盘：`start()` 拿到锁后立刻 `echo running > $DIR/last_state`（或由 App 在发 start 前写入），后续失败只是「尚未就绪」；
  - `record_fail` 永远不要写 `stopped`；如果确实想降频重试，用独立的 `last_retry_at` / 指数退避（例如 30s→2m→10m→30m），而不是篡改用户意图；
  - `panic.sh` 里非 keep 分支写 `stopped` 只应由显式 `stop`/用户停止/心跳判定（心跳判定本身也是设计上的停止）触发。

---

### P1-3 「本机也走代理」的 `--all` 参数与脚本里比较的 `all` 不一致，整个模式不生效

- **严重度**：P1
- **位置**：`gateway.sh:71`、`gateway.sh:102`、`gateway.sh:196`、`gateway.sh:244`（调用方：`gateway.sh:5`、`gateway.sh:266`；App：`app/assets/index.html:693,721,1035`）
- **证据**：

```sh
# gateway.sh:71-75（gen_conf 里）
  if [ "$MODE" = "all" ]; then
    sed -i -e "s|^PROXY_WIFI=.*|PROXY_WIFI=1|" -e "s|^PROXY_MOBILE=.*|PROXY_MOBILE=1|" $DIR/tproxy.conf
  else
    sed -i -e "s|^PROXY_WIFI=.*|PROXY_WIFI=0|" -e "s|^PROXY_MOBILE=.*|PROXY_MOBILE=0|" $DIR/tproxy.conf
  fi
```

```js
// app/assets/index.html:693（App 实际传的是 --all）
run(`(setsid sh ${GW}/gateway.sh start ${scope === 'all' ? '--all' : ''} >/dev/null 2>&1 &); echo bg`);
```

- **触发场景**：用户在 App 里选「本机也走代理」再启动/重启。传入 `$2="--all"` → `MODE="--all"`，`[ "$MODE" = "all" ]` 为假 → 走 else 分支把 `PROXY_WIFI/PROXY_MOBILE` 置 0，实际仍是仅热点；`MODE_ALL` 也是 `--all`，`selfcheck` 第 102 行的境外检查也永远不执行；`status.sh:68` 依据 `PROXY_WIFI=1` 显示范围，因此首页仍显示「仅热点」。该模式等于完全不可用。
- **修复建议**：

```sh
  case "$MODE" in
    all|--all) MODE=all ;;
    "") MODE="" ;;
    *) log "未知模式: $MODE"; return 1 ;;
  esac
```

在 `main` 入口统一规范化一次，后续只比较 `all`。

---

### P1-4 `tproxy.sh start` 返回值被忽略，自检只看本机直连与 7891 混合口，规则没装上也会报 ready

- **严重度**：P1
- **位置**：`gateway.sh:166-168`（未检查 `$?`）、`gateway.sh:78-104`（selfcheck 语义）、`gateway.sh:221-239`（出口校验失败也算成功）
- **证据**：

```sh
# gateway.sh:166-168
  # 3) 应用 TPROXY 规则
  set_stage rules "应用分流规则（约 5 秒）"
  sh $TP -d $DIR start >> $LOG 2>&1
```

```sh
# gateway.sh:78-104（selfcheck 测的是本机直连；仅热点模式下本机流量本就不走代理）
  for i in 1 2 3; do
    c=$(curl -s -m 4 -o /dev/null -w '%{http_code}' http://www.baidu.com 2>/dev/null)
    ...
  [ "$MODE_ALL" = "all" ] && [ $ok_out -eq 0 ] && return 2
  return 0
```

- **触发场景**：`tproxy.sh` 因为内核特性缺失、iptables 规则冲突/失败、`tproxy.conf` 写入异常等原因退出非 0（或只装了一半），`gateway.sh` 继续往下走：DNS 劫持命令全部 `2>/dev/null`（失败无声），`selfcheck` 在仅热点模式测的是本机直连（没有被代理，永远「通」），出口校验走 `curl -x 127.0.0.1:7891`（mihomo 混合口直连，和 TPROXY 规则无关）也通 → `clear_fail` + `last_state=running` + `stage=ready "代理已生效"`。热点客户端实际没有规则或规则残缺。只有 sentinel 每 5 分钟发现 `TPROXY 规则 <2` 才会重建，但重建走同一失败路径。
- **修复建议**：

```sh
  if ! sh "$TP" -d "$DIR" start >> "$LOG" 2>&1; then
    log "tproxy.sh 应用规则失败"
    sh "$DIR/panic.sh" keep >/dev/null 2>&1
    record_fail
    set_stage failed "TPROXY 规则应用失败"
    return 2
  fi
  # 落地校验：期望的 TPROXY 规则与策略路由必须存在
  n=$(iptables -t mangle -S 2>/dev/null | grep -c TPROXY)
  ip rule show 2>/dev/null | grep -q 'fwmark 0x14.*lookup 2025' || n=0
  if [ "${n:-0}" -lt 2 ]; then
    log "规则落地校验失败（TPROXY=$n）"
    sh "$DIR/panic.sh" keep >/dev/null 2>&1
    record_fail
    set_stage failed "规则未生效"
    return 2
  fi
```

另外把 DNS 劫持的 `iptables/ip6tables` 失败也纳入校验（至少 nat PREROUTING 要有 53→5354）。出口校验失败（223-235 行）也建议区分「节点不可用」和「ipify 不可达」，至少不要把 `stage=ready` 当完整成功。

---

### P1-5 daemon 给命令加 `timeout 25`，会截断合法的长命令，且 mksh 的 TERM trap 提前释放启动锁

- **严重度**：P1
- **位置**：`daemon.sh:67`；`gateway.sh:131`（TERM trap）；相关长命令：`import_sub.sh:13`（`curl -m 40`）、`gateway.sh:224-228`（最多 3×(8s+2s)）、`gateway.sh:80-93`（最多 ~30s）
- **证据**：

```sh
# daemon.sh:67
        OUT=$(timeout 25 sh -c "$CMD" 2>&1)
```

```sh
# gateway.sh:131
  trap 'rmdir "$LOCKDIR" 2>/dev/null' EXIT INT TERM
```

- **触发场景**：
  1. App 点「立即更新订阅」→ `run("sh sub_manager.sh update")` 走命令通道。`import_sub.sh` 的订阅下载 `curl -m 40` 最长 40 秒；网络稍慢就超过 25 秒。`timeout` 发 TERM 后 `import_sub.sh` 被直接杀掉；若刚好发生在 `config.yaml` 已被替换（`import_sub.sh:59`）但 `rebuild_groups`/校验之前，`config.yaml` 会停在新 `proxies` + 旧 `proxy-groups` 的非法中间态，下一次启动/重启 mihomo 必然失败。若发生在下载中，curl 可能成孤儿继续写同一个 `sub_raw.yaml`，与下一次更新相互覆盖。
  2. App 点「重启」→ `run("sh gateway.sh restart ...")` 同步执行；慢节点下重启经过 panic+sleep+tproxy 应用+自检+（失败）出口重试，很容易超过 25 秒。toybox `timeout` 只给直接子进程发 TERM 并立刻返回 124（实测 `timeout 2 sh -c 'trap ... TERM; sleep 6; echo after'` 返回后脚本仍继续执行了 `echo after`）；mksh 下 `gateway.sh:131` 的 TERM trap 只 `rmdir` 不退出，导致锁被提前删掉而 `gateway.sh` 仍在跑，另一个 start 可以同时进入，出现两套启停交错。
- **修复建议**：
  - 不要用统一 25 秒包住所有命令：对 `gateway.sh start/restart` 与 `sub_manager.sh update` 这类长操作，改为在命令里自带进度/状态（App 已经是轮询 status 的），daemon 侧用更长的上限（例如 120s）或直接放行后台执行并立刻回报；
  - 如果保留 timeout，用进程组终止（`timeout -k` 或 `setsid`+kill -- -PGID）确保子进程一起死；`gateway.sh` 的 TERM trap 必须退出：
    ```sh
    trap 'rmdir "$LOCKDIR" 2>/dev/null' EXIT
    trap 'rmdir "$LOCKDIR" 2>/dev/null; exit 143' INT TERM
    ```
  - `import_sub.sh` 应把 `config.yaml` 的替换做成临时文件校验通过后再原子 `mv`，这样任何中途被杀都不会留下半成品。

---

### P1-6 `rebuild_groups.sh` 生成的 YAML 不转义节点名、节点名解析会被逗号截断，且重建后不做配置校验

- **严重度**：P1
- **位置**：`rebuild_groups.sh:10-16`（名称提取）、`rebuild_groups.sh:21-38`（把名称直接拼进 flow 列表）、`import_sub.sh:71-77`（重建后不校验）
- **证据**：

```sh
# rebuild_groups.sh:10-16
NAMES=$(sed -n '/^proxies:/,/^[a-zA-Z_-]*:/p' "$CFG" \
  | grep -oE "name: [^,}]+" \
  | sed "s/^name: //" ...
# rebuild_groups.sh:29-30
  echo "  - {name: 节点选择, type: select, proxies: [自动选择, $LIST]}"
  echo "  - {name: 自动选择, type: url-test, proxies: [$LIST], ...}"
```

- **触发场景**：
  - 节点名里含 `: `（如 `US: Los Angeles`）或 `,`、`#`、`[`/`]` 等 YAML flow 标量特殊字符时，`proxies: [自动选择, ...]` 直接语法错误或值被截断。本机实测：`mihomo -t` 对 `proxies: [自动选择, US: 1]` 报 `ProxyGroup 节点选择: 'proxies[1]' expected type 'string', got unconvertible type 'map[string]interface {}'`，配置加载失败。
  - 节点名在订阅里带引号并带逗号（`name: 'US, LA'`）时，`grep -oE "name: [^,}]+"` 只取到 `'US`，生成的组引用一个不存在的节点名；若名字尾部有空格（`"US" `），也只去不掉引号。
  - 这些错误发生在 `rebuild_groups` 内，而 `import_sub.sh` 的 `mihomo -t` 校验在它之前（见 P0-3），所以更新可以被当成成功写入，但 mihomo 热重载/重启失败——随后 `gateway.sh restart` 失败、`last_state` 仍为 running、daemon 每 30s 重试 10 次后放弃（叠加 P1-2）。
- **修复建议**：
  - 提取改为支持带引号/逗号的写法（例如用 awk 按引号状态扫描 `name:` 后的值，或直接只扫描 `{ ... }` 里 `name:` 的带引号字符串）；
  - 输出 flow 列表时统一加双引号并转义：
    ```sh
    awk -F'\t' 'BEGIN{...} { s=$1; gsub(/\\/,"\\\\",s); gsub(/"/,"\\\"",s); printf "%s\"%s\"", (n++?",":""), s }'
    ```
    （或改成多行 block 序列，每个名字一行 `    - "..."`）
  - `import_sub.sh` 在 `rebuild_groups.sh` 之后再做 `mihomo -t`，失败则整体回滚 `BAK`（同时把 P0-3 的校验顺序一起调整）。

---

## P2

### P2-1 无热点时 `gen_conf` 留下 `HOTSPOT_SUBNET_IPV4="AUTO"`，iptables 实际报 `host/network 'AUTO' not found`

- **严重度**：P2
- **位置**：`gateway.sh:66-70`、`tproxy.conf.tmpl:18-19`；`tproxy.sh:1108-1145` 的 `-s "$subnet"` 规则
- **证据**：

```sh
# gateway.sh:66-70
  else
    sed -e "s|^HOTSPOT_INTERFACE=.*|HOTSPOT_INTERFACE=\"wlan0\"|" \
        -e "s|^PROXY_HOTSPOT=.*|PROXY_HOTSPOT=0|" "$TPL" > $DIR/tproxy.conf
    log "未检测到热点接口（先开热点再 start 才能代理热点）"
  fi
```

```conf
# tproxy.conf.tmpl:18-19（模板默认值，无热点分支没有替换它）
HOTSPOT_INTERFACE="AUTO"     # 运行时由 gateway.sh 自动替换为真实接口名
HOTSPOT_SUBNET_IPV4="AUTO"   # 同上
```

- **触发场景**：热点未开时启动（开机自愈正是这个路径）。`HOTSPOT_INTERFACE="wlan0" == WIFI_INTERFACE`，`tproxy.sh` 走同接口分支，执行 `iptables ... -A PROXY_INTERFACE -i wlan0 -s "AUTO" -j ACCEPT` 与 `-i wlan0 ! -s "AUTO" -j ACCEPT`，两条都失败（现网 2026-12-25 14:45:10 `gateway.log` 有两条 `iptables v1.8.11 (legacy): host/network 'AUTO' not found`）。本机内核 `NETFILTER_XT_MATCH_ADDRTYPE` 又不可用，于是 wlan0 的「非热点网段直通」规则缺失，只靠 `BYPASS_INTERFACE -o wlan0` 兜出站；入站来自公网地址（手机连公共 Wi-Fi）的新连接会被继续当成待代理流量。
- **修复建议**：else 分支同时写入一个合法的占位网段（如 `HOTSPOT_SUBNET_IPV4="192.0.2.0/24"`，或把 `HOTSPOT_INTERFACE` 设成不可能存在的名字如 `hotspot_off` 让 `HOTSPOT_INTERFACE != WIFI_INTERFACE` 走另一分支）；生成后 `grep -q 'AUTO' tproxy.conf && return 1` 做防御。

---

### P2-2 设置里关闭 IPv6 守卫（`v6guard.conf=OFF`）后，每次 `gateway.sh start` 仍强制禁用热点 IPv6

- **严重度**：P2
- **位置**：`gateway.sh:188-191`；`hotspot_v6guard.sh:29-36`（`off`）、`sentinel.sh:63`（尊重 OFF）
- **证据**：

```sh
# gateway.sh:188-191
    # 关键：禁用热点接口 IPv6。...
    echo 1 > /proc/sys/net/ipv6/conf/$HSIF/disable_ipv6 2>/dev/null
    log "已禁用 $HSIF 的 IPv6（强制客户端走 IPv4，否则 v6 绕过代理）"
```

- **触发场景**：用户在 App 设置里关闭守卫 → `hotspot_v6guard.sh off` 写 `OFF` 并把 `disable_ipv6` 恢复为 0。之后只要 `gateway.sh start/restart` 一次，就无条件把热点接口 `disable_ipv6` 再写回 1；daemon 的 10 秒守卫因看到 OFF 不再动它，于是 App 显示「已关闭」，实际却是禁用状态，直到重启前都无法恢复 IPv6。语义与 App 提示「当前：已关闭，热点可能下发 IPv6」不一致。
- **修复建议**：`gateway.sh` 这一处改成尊重开关，或直接复用 guard 脚本：

```sh
  if [ "$(cat "$DIR/v6guard.conf" 2>/dev/null)" != "OFF" ]; then
    echo 1 > "/proc/sys/net/ipv6/conf/$HSIF/disable_ipv6" 2>/dev/null
  fi
```

并把 `disable_ipv6` 的设置统一收口到 `hotspot_v6guard.sh on/off` 里，避免两处各写各的。

---

### P2-3 `status.sh` 的连接数用 `grep -oc`，统计的是行数不是出现次数，`conns` 恒为 0/1

- **严重度**：P2
- **位置**：`status.sh:77`
- **证据**：

```sh
# status.sh:77
    CONNS=$(printf '%s' "$J" | grep -oc '"id":')
```

- **触发场景**：mihomo `/connections` 返回的是单行紧凑 JSON，含 N 个 `"id":` 字段时像 `{"...","connections":[{"id":"...","id":"..."}]}` 都在一行。toybox grep（本机实测）`grep -oc '"id":'` 只输出 1（`-c` 覆盖 `-o`，统计匹配行数）；无连接时为 0。App 仪表盘 `#hConn` 显示 0 或 1，永远不是真实连接数。
- **修复建议**：`CONNS=$(printf '%s' "$J" | grep -o '"id":' | wc -l)`（或直接在 awk 里数）。

---

### P2-4 订阅 URL 直接写进 `SUB_URL='...'` 并被 root 脚本 `.` source：含单引号即可注入任意 root 命令

- **严重度**：P2（需用户粘贴含 `'` 的订阅链接；本地提权/恶意机场链接场景）
- **位置**：`sub_manager.sh:16-20`（`load` 用 `. "$CONF"`）、`sub_manager.sh:22-35`（`save` 直接拼单引号）；调用方 `app/assets/index.html:895-897`
- **证据**：

```sh
# sub_manager.sh:16-20
load() {
  [ -f "$CONF" ] || return 1
  . "$CONF"
  return 0
}
# sub_manager.sh:28-34
  {
    echo "SUB_URL='$URL'"
    echo "SUB_NAME='$NAME'"
    ...
  } > "$CONF"
```

```js
// app/assets/index.html:896-897（只做了 shell 单引号转义，参数仍是字面量单引号）
const safe = url.replace(/'/g, "'\\''");
await run(`sh ${GW}/sub_manager.sh save '${safe}' '' ${interval} 2>&1`);
```

- **触发场景**：App 传给 `sh -c` 的 URL 用 `'\''` 转义，`sub_manager.sh` 收到的是含字面 `'` 的参数。若 URL 为 `http://x'; touch /data/local/tmp/pwn; #`，`save` 写出：

  ```sh
  SUB_URL='http://x'; touch /data/local/tmp/pwn; #'
  ```

  之后任何 `sub_manager.sh` 调用（`load` 被 `info/check/url/update/setint` 使用，且 daemon 每 60 秒跑一次 `check`）都会 `.` 这个文件，以 root 执行被注入的命令。本机用 mksh 实测 `. 该文件` 后 `/tmp/.../pwn` 被创建。无需 root 权限，只要用户在「导入订阅」里粘贴一条带单引号的链接。
- **修复建议**：不要 source 配置文件；按行解析键值，或者写入时转义单引号并拒绝换行/非 URL 字符：

```sh
case "$URL" in *"'"*|*$'\n'*) echo "ERR|URL 含非法字符"; return 1;; esac
# 或写 conf 时转义： esc=$(printf '%s' "$URL" | sed "s/'/'\\\\''/g"); echo "SUB_URL='$esc'"
```

更彻底：`subscription.conf` 改为 `KEY=VALUE`（不带引号）+ `sed`/`grep` 读取，避免执行任意 shell 代码。

---

### P2-5 每次订阅更新都留一份 `config.yaml.bak.<时间戳>`，无清理；现网已累积 159 份 / 32MB

- **严重度**：P2
- **位置**：`import_sub.sh:50-51`；`daemon.sh:102` 日志轮转列表也没包含 `run.log`
- **证据**：

```sh
# import_sub.sh:50-51
BAK="$CFG.bak.$(date +%s)"
cp "$CFG" "$BAK"
```

- **触发场景**：订阅按间隔自动更新，每次成功都新增约 210KB 的备份；长期运行无限增长。现网 `/data/adb/gateway/config.yaml.bak.*` 实测 159 个、合计 32MB（手机存储/`/data` 空间被慢慢吃掉）。另外 `gateway.sh:150` 的 `run.log` 不在 `daemon.sh:102` 的轮转列表里（mihomo 调成 info/debug 后会无限长）。
- **修复建议**：只保留最近 1~3 份：

```sh
cp "$CFG" "$CFG.bak"
# 或保留最近3个时间戳备份
ls -1t "$CFG".bak.* 2>/dev/null | tail -n +4 | xargs -r rm -f
```

并把 `$D/run.log` 加入轮转列表。

---

### P2-6 热点接口探测顺序在不同脚本里不一致，多候选接口时会各挑各的

- **严重度**：P2
- **位置**：`gateway.sh:45`（`ap0 ap1 wlan1 wlan2 swlan0 softap0`，wlan1 先于 wlan2）；`hotspot_v6guard.sh:10`（`wlan2 ap0 ap1 swlan0 softap0 wlan1`）；`sentinel.sh:64`（`wlan2 ap0 wlan1`，漏 ap1/swlan0/softap0）；`status.sh:11`（`ap0 ap1 wlan2 wlan1 swlan0 softap0`）；`gateway.sh:171` 与 `gateway.sh:58` 又各自重算
- **触发场景**：设备同时有两个带 IPv4 地址的 wlan/ap 接口（如 Wi-Fi Direct/双 Wi-Fi、旧机型热点共用 wlan0、某些厂商 ap0+ap1）时，`gateway.sh` 的 `detect_hotspot` 先命中 wlan1（若其有地址）而把 TPROXY 目标指向 wlan1；`hotspot_v6guard.sh`/`sentinel.sh` 先命中 wlan2 去禁 IPv6；`status.sh` 显示 ap0/ap1/wlan2。三个组件各操作不同接口，可能把非热点接口代理、而真正热点未代理/未禁用 IPv6。
- **修复建议**：抽一个公共的 `detect_hotspot` 顺序（放在单独文件被 source，或所有脚本用同一列表同一顺序，建议从最可能的热点接口开始：`wlan2 ap0 ap1 swlan0 softap0 wlan1`），并让 `gateway.sh:171` 复用第 58 行的结果而不是重新探测。

---

### P2-7 `gen_conf` 不检查模板存在/sed 结果，模板缺失时会生成空 `tproxy.conf`，tproxy.sh 退回默认值（代理整机 + 错误端口）

- **严重度**：P2
- **位置**：`gateway.sh:56-76`；`tproxy.sh:187-231`（默认 `PROXY_MOBILE=1`、`PROXY_WIFI=1`、`PROXY_TCP_PORT=1536`、`DNS_PORT=1053`）
- **证据**：

```sh
# gateway.sh:56-70
gen_conf(){
  MODE="$1"
  HS=$(detect_hotspot)
  if [ -n "$HS" ]; then
    ...
    sed ... "$TPL" > $DIR/tproxy.conf
```

- **触发场景**：`/data/adb/gateway/tproxy.conf.tmpl` 缺失/不可读（部署不完整、被误删）或 `$DIR/tproxy.conf` 写失败时，重定向会创建 0 字节 `tproxy.conf`，`gen_conf` 不报错继续走。`tproxy.sh` source 空文件后所有变量落到默认值：`PROXY_MOBILE=1`、`PROXY_WIFI=1`、`HOTSPOT=0`、端口 1536/1053——即把本机移动数据/WiFi 都拉进 TPROXY 却指向没人监听的 1536，手机短暂断网（直到约 30 秒后的自检失败回滚，失败计数还会 +1）。这与「只代理热点、不影响本机」的约束相反。
- **修复建议**：

```sh
  [ -f "$TPL" ] || { log "缺少模板 $TPL"; return 1; }
  tmp=$DIR/tproxy.conf.$$
  sed -e ... "$TPL" > "$tmp" || { rm -f "$tmp"; return 1; }
  grep -q '^PROXY_MODE=' "$tmp" || { rm -f "$tmp"; return 1; }
  mv "$tmp" "$DIR/tproxy.conf"
```

并在 `start()` 里检查 `gen_conf` 返回值，失败直接 `set_stage failed` 返回，不要继续起 mihomo。

---

### P2-8 锁的 TERM trap 只删目录不退出；陈旧锁清理非原子；`restart` 先 panic 后抢锁，会拆掉正在进行的 start

- **严重度**：P2
- **位置**：`gateway.sh:112-131`（mkdir 锁 + trap）、`gateway.sh:257`（restart 先 panic）、`sentinel.sh:53-59`（发现 TPROXY<2 时后台 restart）
- **证据**：

```sh
# gateway.sh:112-131
  LOCKDIR=$DIR/.startlock
  if ! mkdir "$LOCKDIR" 2>/dev/null; then
    ...
    if [ "$AGE" -gt 120 ]; then
      rmdir "$LOCKDIR" 2>/dev/null
      mkdir "$LOCKDIR" 2>/dev/null || { echo "启动进行中，请稍候"; return 0; }
    fi
  fi
  trap 'rmdir "$LOCKDIR" 2>/dev/null' EXIT INT TERM
```

```sh
# gateway.sh:257
  restart) touch $DIR/stopping; sh $DIR/panic.sh keep >/dev/null 2>&1; sleep 1; start "$2";;
```

- **触发场景**：
  1. 收到 TERM（例如 daemon 的 `timeout 25`）时 trace 只执行 `rmdir`，mksh 在 handler 返回后继续执行脚本（已实测），锁被释放而启动流程仍在跑；另一个 start 就能并发进入。
  2. 陈旧锁清理是「检查-删除-创建」非原子：两个等待进程都可能看到 AGE>120，A `rmdir` 后 `mkdir` 成功，B 随后 `rmdir` 把 A 的新锁删掉再 `mkdir`——两边都拿到锁各自启动。
  3. `restart` 在拿锁之前就 `panic keep` 清掉正在运行/正在启动的规则与 mihomo。若此时另一个 `start` 正在进行（或 sentinel 在第 53-59 行因「mihomo 在但 TPROXY 规则暂时还没装完」触发 restart），restart 会先把对方刚起的 mihomo/rules 杀掉，随后自己的 `start` 撞上对方持有的锁，打印「启动进行中」直接 return 0——网关被清空却没人重启。
- **修复建议**：
  - 锁目录里写 PID/时间戳，用 `mkdir` 后的文件做 owner 校验；陈旧锁清理用 `mv` 到唯一名再删（或仅在 `kill -0` 失败时清）；`trap ... TERM` 必须 `exit 143`，只留 `EXIT` 做清理；
  - `restart` 在 panic 之前先获取同一把锁（或实现一个 `with_lock` 包装整个 restart），避免与正在进行的 start 互相拆台；
  - sentinel 重建规则前先检查 `$D/stopping` 和锁目录/网关启动阶段（`startup.state`），启动中不要触发 restart。

---

## 总体评价

### 最脆弱的三处

1. **`last_state` 意图状态机（最危险）**：守护链三层全部以 `last_state=running` 作为「该运行」的唯一依据，但写 `stopped` 的地方有三处（用户 stop/心跳 panic 是有意的，`watchdog.sh:44` 和 `gateway.sh:26` 是无意的），而写 `running` 只在启动成功之后（`gateway.sh:239`）。结果：普通断网、机场节点短时不可用、探测点被墙，都可能让系统永久停在一个「用户并没有要求停止」的 stopped 状态；`sub_manager.sh:61` 甚至会在用户停止后把网关重新拉起。这是整套防护的根。

2. **订阅更新链**：`import_sub.sh` 把 `mihomo -t` 放在 `rebuild_groups.sh` 之前（P0-3，节点改名后更新必失败并 60 秒循环重试阻塞 daemon）、`rebuild_groups.sh` 不转义节点名/硬编码策略组且重建后不校验（P1-6）、热重载失败就 `gateway.sh restart`（P0-1、还会丢 `--all` 范围）。任何一条都会让「最常自动跑的后台任务」变成破坏配置或破坏状态的东西。

3. **启动闭环缺失**：`gateway.sh` 的「成功」判定没法证明热点真的被代理——`tproxy.sh` 返回码不看（P1-4）、仅热点模式自检测的是本机直连、出口校验走的是 7891 混合口、`--all` 参数根本对不上（P1-3）、无热点也能写 `running/ready`（P1-1）、`AUTO` 网段传给 iptables（P2-1）。启动界面显示「代理已生效」时，实际规则可能只装了一半或目标接口选错。

> 与 `AUDIT-app.md` 重叠的项（命令通道并发覆盖、daemon 启动吞首条命令、心跳文件 root 属主 0644、App 心跳 Doze 等）未在本报告重复；本次新增的脚本侧问题里，建议优先修 P0-1/P0-2/P0-3，以及 P1-1~P1-6。
