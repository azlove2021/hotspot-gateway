# 热点网关 App 代码审计报告

审计对象（只读，未改任何文件）：

- `app/assets/index.html`（1186 行）
- `app/src/com/dsh/gateway/MainActivity.java`（502 行）
- `app/src/com/dsh/gateway/HeartbeatService.java`（79 行）

辅助取证（只读，用于确认 App 依赖的私有协议/脚本行为，不在本次修改范围）：
`daemon.sh`、`gateway.sh`、`status.sh`、`sub_manager.sh`、`AndroidManifest.xml`、`app/assets/` 目录内容、已构建的 `app/gateway.apk`。

结论统计：**P0 × 2，P1 × 7，P2 × 17**。

> 核心背景（与本报告多处 bug 直接相关）：App → daemon 的命令通道是**单槽文件协议**：App 写 `cmd`+`seq`，daemon 在 `daemon.sh:51-67` 每秒只读一次**当前** `seq`，若大于 `LAST_SEQ` 才执行**当前** `cmd`。它没有队列，也不保存历史请求号。任何并发请求都只有“最后一个”能被执行。

---

## P0

### P0-1 命令通道没有队列：JS 并发 `run()` 时只有最后一条命令会执行，其余请求 120 秒后超时

- **位置**：`app/assets/index.html:539-541`（`run` 定义）、`:556-564`（切到节点页同时发两条）、`:999-1013`（读取设置同时发两条）、`:1143-1182`（启动时同时发三条）；`app/src/com/dsh/gateway/MainActivity.java:176-205`（每条命令各起一个线程，直接用 `System.currentTimeMillis()` 当 seq）；协议侧证据 `daemon.sh:51-67`。
- **证据**：

```js
// index.html:539-541
let seq = 0; const pend = {};
window.__cb = (id, out) => { const f = pend[id]; if (f) { delete pend[id]; f(out); } };
const run = cmd => new Promise(res => { const id = ++seq; pend[id] = res; Native.cmd(cmd, id); });
```

```js
// index.html:560-564  切到节点页时，两个异步函数各发一条命令
$('#p-' + b.dataset.p).classList.add('on');
if (b.dataset.p === 'node') { loadProxies(); loadSubInfo(); }
if (b.dataset.p === 'diag') refreshClients();
if (b.dataset.p === 'set') loadV6Guard();
```

```java
// MainActivity.java:181-190
long my = System.currentTimeMillis();
writeFile(new File(getFilesDir(), "cmd"), c);
writeFile(new File(getFilesDir(), "seq"), String.valueOf(my));
long t0 = System.currentTimeMillis();
while (System.currentTimeMillis() - t0 < 120000) {
    String d = readFile(new File(getFilesDir(), "done"));
    if (d != null && d.trim().equals(String.valueOf(my))) {
        out = readFile(new File(getFilesDir(), "out"));
        break;
    }
```

```sh
# daemon.sh:51-57（协议侧，只认当前 seq）
if [ -f "$APPD/cmd" ] && [ -f "$APPD/seq" ]; then
  SEQ=$(cat "$APPD/seq" 2>/dev/null)
  ...
  if [ "$SEQ" -gt "$LAST_SEQ" ] 2>/dev/null; then
    LAST_SEQ=$SEQ
    CMD=$(cat "$APPD/cmd" 2>/dev/null)
```

- **触发场景**：
  1. **点“节点”页**：`loadProxies()`、`loadSubInfo()` 同步先后调用，两个 Java 线程在几毫秒内先后覆盖 `cmd`/`seq`。daemon 通常只看到后写的那个 seq，另一条永远不会执行；该 Promise 120 秒后收到 `TIMEOUT...`。表现：节点列表或订阅信息有一个长期“—/空”，另一个正常。
  2. **App 启动**：`refreshHome()`、`readSettings()`、`loadV6Guard()` 三条并发（`index.html:1179-1181`），只有一条能跑；设置输入框/版本开关可能一直是初始值。`bReadCfg` 的 `readSettings(); loadV6Guard();`（`:1013`）同样。
  3. **首页点“停止恢复”/“重启网关”**：首页 4 秒定时器（`:1182`）可能在这条 user 命令被 daemon 读走之前再写一条 `status`，用户命令被静默丢弃；120 秒后按钮逻辑还把它当成功（见 P2-4）。
  4. **`bSub` / `bSubUpdate` 完成后**：`loadSubInfo(); loadProxies();`（`:902-903`、`:887-888`）又是一对并发命令。
  5. **`bStart` 启动命令**：见 P0-2，是最容易直接复现的一处。

- **影响**：核心状态读取、启动、停止都可能“点了没反应/卡住 2 分钟”；每个丢失请求还留下一个轮询线程等待 120 秒，多个请求叠加时线程/回调会持续堆积。
- **修复建议**：
  1. **JS 层全局串行化**（最小改动，立刻修复所有并发点）：所有 `run()` 进入同一个 Promise 链；同时不要把命令 fire-and-forget 后再发状态轮询。
  2. **Java 层**：`Bridge` 增加 `AtomicLong` 生成严格单调的请求号（不要用墙钟），用单线程 `ExecutorService` 或 `synchronized` 保证同一时刻只有一个 `cmd/seq` 在途；`daemonAlive()` 也应走同一串行化（或改用独立探针文件）。
  3. 长期方案：daemon 端改成“按 seq 队列逐个处理”，或在 `done` 中带请求号并保留最近 N 个结果；客户端必须保证“一次只发一条”，否则单槽协议无解。
  4. `run()` 加 JS 自己的超时与 `pend` 清理，避免 Java 回调丢失时永远挂起。

```js
// 示例：最小修复（仍需配合 Java 的单调 seq）
let chain = Promise.resolve();
const run = cmd => {
  const p = chain.then(() => new Promise(res => {
    const id = ++seq; pend[id] = res; Native.cmd(cmd, id);
  }));
  chain = p.catch(() => {}); // 不因单条失败卡死后续
  return p;
};
```

---

### P0-2 “启动网关”命令是 fire-and-forget，800ms 后的状态轮询会覆盖它；循环里的 `refreshHome()` 还会重新启用按钮

- **位置**：`app/assets/index.html:688-710`（尤其 693、695-697、703）；`app/assets/index.html:630-631`（`refreshHome` 重置按钮 disabled）。
- **证据**：

```js
// index.html:688-704
$('#bStart').onclick = async () => {
  const scope = $('#segScope .on').dataset.v;
  $('#bStart').disabled = true;
  $('#bStart').innerHTML = '<span class="spin"></span> 启动中';
  toast('正在启动（约 5 秒）');
  run(`(setsid sh ${GW}/gateway.sh start ${scope === 'all' ? '--all' : ''} >/dev/null 2>&1 &); echo bg`);
  let done = false, failed = false, exip = '';
  for (let i = 0; i < 30; i++) {
    await new Promise(r => setTimeout(r, 800));
    const raw = await run(`sh ${GW}/status.sh 2>/dev/null`);
    ...
    refreshHome();
  }
```

```js
// index.html:630-631（refreshHome 内）
$('#bStart').disabled = running || starting;
$('#bStop').disabled = !running && !starting;
```

- **触发场景**：
  1. 用户点“启动网关”。启动命令在 t0 写入；**800ms 后**循环发出 `status.sh`（seq 更大）。daemon 的循环 `sleep 1`，如果下一次读取发生在这 800ms 之后（大概率），只看到 `status` 的 seq，`gateway.sh start` 从未执行。网关根本没启动，循环空转 30 次后却只提示“启动较慢，稍后自动刷新”。
  2. 即使启动命令恰好被执行，循环每轮 `refreshHome()` 不 await，自己又发一条 `status`；它与下一轮 await 的 `status` 互相覆盖，循环里的 `await` 可能等 120 秒超时。
  3. 循环第一轮 `refreshHome()` 读到的还是旧的 `stage=ready,running=0` 状态时，`:630` 会把 `#bStart.disabled` 重新设成 `false`，而按钮文字仍是“启动中”；用户可再次点击，启动两个并发的轮询循环。
- **影响**：启动是核心操作，却大概率点击无效；页面还能显示“启动中”并允许重复点击。开发者历史记录里“启动测了没问题”可能是点击时机恰好落在 daemon 轮询前的 800ms 窗口里。
- **修复建议**：
  - 先 `await run(gateway.sh start ...)`（该命令本身后台启动并立即 `echo bg`，不会阻塞），不再 fire-and-forget。
  - 循环内**不要**调用 `refreshHome()`；直接用拿到的 `d` 更新 UI（或改成只轮询一个 `status`，`await` 后再 sleep）。
  - 增加 `startBusy` 模块级标志；忙时 `refreshHome` 不改按钮状态；`finally` 里恢复按钮并复位标志。
  - 加 `try/catch/finally`，确保异常时按钮不会永久 disabled。

```js
let startBusy = false;
$('#bStart').onclick = async () => {
  if (startBusy) return;
  startBusy = true;
  try {
    await run(`sh ${GW}/gateway.sh start ${...}`);
    // 只轮询 status，每次 await；不额外发 refreshHome
    for (...) { await sleep(800); const d = JSON.parse(await run(status)); updateHomeFrom(d); ... }
  } finally { startBusy = false; }
};
```

---

## P1

### P1-1 `exportModule()` 引用的 `assets/seed.zip` 在仓库与已构建 APK 中都不存在，“导出模块包”100% 失败

- **位置**：`app/src/com/dsh/gateway/MainActivity.java:384-399`（`getAssets().open("seed.zip")`）；`app/assets/index.html:948-959`（按钮提示“导出失败”）、`:1155-1170`（NEED_DOWNLOAD / NO_ROOT 分支都展示 `#bExport`）。
- **证据**：

```java
// MainActivity.java:388-395
File out = new File(dir, "hotspot-gateway-module.zip");
try (java.io.InputStream in = getAssets().open("seed.zip");
     FileOutputStream o = new FileOutputStream(out)) {
```

实际文件：

- `app/assets/` 只有 `index.html`，没有 `seed.zip`。
- `app/build.sh` 只把 `assets` 原样打包；`unzip -l app/gateway.apk` 的 assets 也只有 `assets/index.html`。
- 因此 `getAssets().open("seed.zip")` 一定抛 `FileNotFoundException`，`exportModule()` 总是返回 `ERR|...`。

- **触发场景**：KernelSU su 隔离（NO_ROOT 分支）或首次需要下载内核（NEED_DOWNLOAD 分支）时，用户按提示点“导出模块包并打开 root 管理器”。按钮只弹“导出失败”，没有任何模块可安装；而 NO_ROOT 页面把“导出模块包”列为“最稳，一次搞定”的方案 1。
- **修复建议**：
  - 把 `seed.zip` 放进 `app/assets/` 并在构建流程中校验存在（例如在 `build.sh` 加 `test -f assets/seed.zip`）。
  - 或者把“导出”改为在没有 seed 时先下载 `module.zip` 到 `files/`，再复制到外部目录，避免依赖内置资源。
  - `exportModule()` 的异常信息目前直接拼进 toast，可读性也差；建议区分“无内置资源/无存储/复制失败”。
  - 在没有 seed.zip 的构建里应直接隐藏 `#bExport`，或禁用并显示原因，别让用户走死路。

---

### P1-2 `provision()` 成功判定是假阳性：`echo PROVISIONED` 无条件执行；已部署只检查 `mihomo` 文件存在

- **位置**：`app/src/com/dsh/gateway/MainActivity.java:301-305`（只查 `mihomo`）、`:318-333`（复制命令链结尾无条件 `echo PROVISIONED`，随后仅以包含 `PROVISIONED` 判断成功）。
- **证据**：

```java
// MainActivity.java:301-305
String chk = exec("test -f /data/adb/gateway/mihomo && echo DEPLOYED || echo MISSING");
if (chk != null && chk.contains("DEPLOYED")) {
    startDaemon();
    return "OK|already";
}
```

```java
// MainActivity.java:319-333
String cmd =
    "mkdir -p /data/adb/gateway; " +
    "cp -f " + seedDir.getAbsolutePath() + "/* /data/adb/gateway/ 2>/dev/null; " +
    "chmod 755 /data/adb/gateway/mihomo /data/adb/gateway/*.sh 2>/dev/null; " +
    ...
    "echo PROVISIONED";
String out = exec(cmd);
startDaemon();
if (out != null && out.contains("PROVISIONED")) return "OK|deployed";
```

- **触发场景**：
  1. `cp`/`chmod`/`mkdir` 任一步失败（磁盘满、SELinux、模块 zip 内容缺失、路径权限），后面仍继续执行，最后 `echo PROVISIONED` 一定成功；`out.contains("PROVISIONED")` 为真，App 显示成功并 `location.reload()`，实际上 `/data/adb/gateway` 是坏的。
  2. 旧版本残留了 `mihomo` 但缺少 `daemon.sh`/`sub_manager.sh`/`hotspot_v6guard.sh` 等（升级或上次拷贝中断），`provision()` 永远走 `OK|already`，不会修复/补齐。JS 侧依赖 `sub_manager.sh`、`hotspot_v6guard.sh` 的功能会一直超时/失败。
  3. `startDaemon()` 的 `su` 结果和 daemon 是否真正起来都没检查。
- **修复建议**：
  - 用 `set -e` 或在命令里逐项判断，最后仅在所有关键文件存在且可执行时才输出 `PROVISIONED`，例如：
    `[ -x /data/adb/gateway/mihomo ] && [ -f /data/adb/gateway/daemon.sh ] && [ -f /data/adb/gateway/config.yaml ] && echo PROVISIONED || echo FAILED`。
  - “已部署”检查不要只看 `mihomo`，至少校验 `daemon.sh`、`status.sh`、模块版本标记（如对比 `module.prop` 版本/校验和），必要时补拷贝缺失文件。
  - `provision()` 应在部署后确认 `daemonAlive()` 或执行一次探针命令，再返回 OK。
  - 返回 `ERR|` 时把真实 stderr 带回来（现在部分命令 `2>/dev/null` 吞掉了原因）。

---

### P1-3 半截/损坏的 `module.zip` 会进入无法重下的死胡同

- **位置**：`app/src/com/dsh/gateway/MainActivity.java:456-467`（逐源写同一个 `module.zip`，全部失败不清理）；`:307-316`（只判断大小 ≥1MB 就尝试解压）；`app/assets/index.html:1171-1177`（`provision` 返回 ERR 时只显示 `#bDeploy`/`#bExport`，**不显示 `#bDownload`**）；`:932-937`（“重试部署”仍会重新走下载）。
- **证据**：

```java
// MainActivity.java:447-467
try (java.io.InputStream in = c.getInputStream();
     FileOutputStream o = new FileOutputStream(out)) {
    ...
    while ((n = in.read(buf)) > 0) { o.write(buf, 0, n); dlBytes += n; }
}
if (out.length() < 1024 * 1024) throw new Exception("文件过小 " + out.length());
...
dlState = "failed";
return "ERR|所有下载源都失败";
```

```java
// MainActivity.java:307-316
File zip = new File(getFilesDir(), "module.zip");
if (!zip.exists() || zip.length() < 1024 * 1024) {
    return "NEED_DOWNLOAD|" + zip.length();
}
File seedDir = new File(getFilesDir(), "seed");
try { unzipFile(zip, seedDir); }
catch (Exception e) { return "ERR|解压失败: " + e; }
```

```js
// index.html:1171-1177
} else {
  enterNoRootMode();
  $('#nrTitle').textContent = '⚠️ 自动部署未完成';
  $('#nrBody').textContent = r.replace('ERR|', '');
  $('#bDeploy').style.display = '';
  $('#bExport').style.display = '';
}
```

- **触发场景**：网络在下载 27MB 模块包中途断开，文件已经写到 >1MB 但未完成；本轮下载最终全部源失败。下次打开 App：`daemonAlive()` false → `provision()` 看到文件 >1MB → `unzipFile()` 报错 → 返回 `ERR|解压失败` → 只显示 `bDeploy` 和 `bExport`。
  - 点“一键部署”会再次 `provision()`，仍解压失败（不会重新下载）。
  - 点“导出模块包”又因 P1-1 的 `seed.zip` 不存在必然失败。
  - 用户只能清除 App 数据或重装，才能回到 `NEED_DOWNLOAD` 分支重新出现下载按钮。
- **修复建议**：
  - `downloadModule` 写 `.part` 临时文件，所有源失败时删除；成功后校验 ZIP（例如用 `ZipFile` 能打开 + 必须含 `files/mihomo`），再原子重命名为 `module.zip`。
  - `provision` 解压失败时删除损坏的 `module.zip`，返回 `NEED_DOWNLOAD` 而不是普通 ERR。
  - `window.onload` 的最终 `else` 分支也显示 `#bDownload`（或始终允许重新下载），不要只给 `bDeploy`。
  - “重试部署”按钮应该调用专门的 provision，而不是再次触发整个下载流程（见 P2-10）。

---

### P1-4 daemon 刚启动时会吞掉首批命令；`daemonAlive()` 3 秒窗口也会误判

- **位置**：`app/src/com/dsh/gateway/MainActivity.java:336-338`（`startDaemon()` 不等 daemon 就绪）、`:268-290`（3 秒探针）；`app/assets/index.html:1145-1153`（onload 调 provision）、`:1179-1181`（provision 返回后立即发三条命令）；协议侧 `daemon.sh:44-47`（启动时把当前 `seq` 读成 `LAST_SEQ`）。
- **证据**：

```java
// MainActivity.java:336-338
private void startDaemon() {
    exec("(setsid sh /data/adb/gateway/daemon.sh >/dev/null 2>&1 &); echo started");
}
```

```js
// index.html:1179-1181
if (rootOk) refreshHome();
readSettings();
loadV6Guard();
```

```sh
# daemon.sh:44-47
LAST_SEQ=$(cat "$APPD/seq" 2>/dev/null)
case "$LAST_SEQ" in ''|*[!0-9]*) LAST_SEQ=0 ;; esac
while true; do
  sleep 1
```

- **触发场景**：daemon 不在（刚开机/被杀/首次部署），但 root 可用。`provision()` 调 `startDaemon()` 后立即返回 `OK|already`/`OK|deployed`；JS 在下一毫秒就写 `refreshHome`、`readSettings`、`loadV6Guard` 三条命令。若 daemon 还没执行到 `LAST_SEQ=$(cat seq)`，它会把**已经写入的最新 seq** 当作上次处理位置，三条命令全部被跳过，120 秒后才超时。
  - 同样，`daemonAlive()` 只有 3 秒窗口；若 daemon 此时正在执行 `gateway.sh restart`（10~30 秒）或 `sub_manager.sh update`（数秒~数十秒），探针不会被读到，返回 false；在 KernelSU su 隔离设备上随后 `provision()` 可能返回 `NO_ROOT`，把界面切成 no-root 模式，而 daemon 其实还活着。
- **影响**：每次刚启动 daemon 后的首屏状态可能全部是“未运行/未导入/设置空”，直到用户手动刷新或重新进入页面；容易误判为 App 坏了。
- **修复建议**：
  - `startDaemon()` 后轮询探针直到成功（例如 5~10 秒，带退避），确认 daemon 就绪再返回；JS 侧在 `provision()` 成功后再等 `daemonAlive()` 为 true 才开始发业务命令。
  - `daemonAlive()` 探针不要和业务命令共用 `cmd/seq`；另开 `probe.seq/probe.done`，或先走 P0-1 的全局队列。
  - 协议层让 daemon 在启动时先记下 `LAST_SEQ`，再打印一个“ready”标记；App 等 ready 后再写命令（或者 daemon 启动时用 `>=` 且兼容待处理命令）。
  - 3 秒窗口在 daemon 执行长命令时必然误判，建议至少 8~10 秒，或在 daemon 忙时返回“busy”而不是 false。

---

### P1-5 “代理范围”和设置从未从后端回读：重启/保存会静默改成“只代理热点”，丢失的 readSettings 还会让保存覆盖 mode/log

- **位置**：`app/assets/index.html:300-304`（默认 `.on` 是 hotspot）、`:688-689` 与 `:718-721`（启动/重启读取该状态）、`:999-1012`（`readSettings` 没有读取 scope）、`:1033-1036`（保存后按该状态重启）、`:630-637`（首页却显示后端的真实 scope）、`:561-563`（切到设置页只调 `loadV6Guard`，不调 `readSettings`）。
- **证据**：

```html
<!-- index.html:300-304 -->
<div class="seg" id="segScope">
  <button data-v="hotspot" class="on">只代理热点</button>
  <button data-v="all">本机也走代理</button>
</div>
```

```js
// index.html:999-1012（只读这些，没有读 PROXY_WIFI/PROXY_MOBILE/scope）
const y = await run(`grep -E '^(mixed-port|tproxy-port|allow-lan|mode|log-level)' ${GW}/config.yaml ...`);
...
const cfg = await run(`grep -E '^PROXY_IPV6' ${GW}/tproxy.conf ...`);
$('#sV6').textContent = ...
// 没有 $('#segScope') 的任何赋值
```

```js
// index.html:1033-1036
const r1 = await Native.saveLocal('newcfg.yaml', out);
await run(`cp ... && chmod 600 ...`);
await run(`sh ${GW}/gateway.sh restart ${$('#segScope .on').dataset.v === 'all' ? '--all' : ''} 2>&1`);
toast('已保存并重启');
```

- **触发场景**：
  1. 上次用“本机也走代理”启动（`PROXY_WIFI=1/PROXY_MOBILE=1`，首页显示“本机 + 热点”）。重开 App 后设置页默认仍是“只代理热点”；点“重启网关”或“保存并重启”会以无 `--all` 重启，范围静默变回仅热点，首页随即显示“仅热点”。用户会以为是重启而已。
  2. `onload` 的 `readSettings()` 因 P0-1 丢命令：`#setMode` 默认是 first option `rule`，`#setLog` 默认 `silent`，`#setMixed` 等为空（保存时 `|| 7891` 兜底）。用户只改一个端口并点保存，可能把原配置的 `global`/`info` 覆盖成 `rule`/`silent`。
- **修复建议**：
  - `readSettings` 增加读取 `tproxy.conf` 的 `PROXY_WIFI`/`PROXY_MOBILE`（或直接使用 `status.sh` JSON 里的 `scope`），并同步 `#segScope .on`。
  - 切到“设置”页时也重新 `readSettings()`（现在只调 `loadV6Guard`），或者只在用户点击“读取当前”后允许保存。
  - `bSave` 发送 `--all` 前从后端取当前范围，不要依赖未初始化的 UI 默认值；在 `readSettings` 成功前禁用 `#bSave`。
  - 对 `mode/log-level` 做“字段未读取则跳过替换”的保护，而不是用 select 默认值覆盖。

---

### P1-6 心跳用 `Handler.postDelayed` 且没有 WakeLock：熄屏深度休眠/Doze 下会停跳，daemon 可能在 App 还活着时 panic

- **位置**：`app/src/com/dsh/gateway/HeartbeatService.java:51-60`；`app/src/com/dsh/gateway/MainActivity.java:86-95`；daemon 判定在 `daemon.sh:88-96`（用文件 mtime + 墙面时钟，阈值 1800 秒）。
- **证据**：

```java
// HeartbeatService.java:51-60
private final Runnable beat = new Runnable() {
    @Override public void run() {
        if (!running) return;
        try (FileOutputStream o = new FileOutputStream(hb)) {
            o.write(String.valueOf(System.currentTimeMillis()).getBytes());
        } catch (Exception ignored) { }
        ui.postDelayed(this, 3000);
    }
};
```

```sh
# daemon.sh:88-96（协议侧）
if pgrep -x mihomo >/dev/null 2>&1 && [ -f "$D/heartbeat_watch" ]; then
  if [ -f "$HB" ]; then
    MT=$(stat -c %Y "$HB" 2>/dev/null)
    ...
    AGE=$(( $(date +%s) - MT ))
    if [ "$AGE" -gt 1800 ]; then
      log "心跳超时 ${AGE}s → 恢复默认网络"
      sh $D/panic.sh >> $LOG 2>&1
    fi
```

- **触发场景**：网关运行、屏幕关闭、手机静止一段时间进入 Doze/CPU 深度休眠（尤其夜间），`Handler.postDelayed` 的 3 秒定时不会唤醒 CPU，`HeartbeatService` 不持有 WakeLock；心跳文件 mtime 可能十几分钟不更新。daemon 恢复执行时用墙面时钟算出 `AGE > 1800`，立即 `panic.sh` 拆掉网关。App 进程/服务其实一直在，但用户看到的是“开着网关睡一觉，早上网络被恢复”。
- **说明**：这是条件性故障（是否进入 Doze 取决于设备与场景），但代码没有任何防止 CPU 休眠的手段；前台服务本身不等于持有 WakeLock。
- **修复建议**：
  - 网关运行期间由 `HeartbeatService` 持有 `PARTIAL_WAKE_LOCK`（需 `WAKE_LOCK` 权限），在 `onDestroy`/停止时释放；或改用 `AlarmManager.setExactAndAllowWhileIdle` 周期性唤醒（仍需谨慎省电）。
  - 更稳的方案是 daemon 用“App 进程是否存活”判断（例如 root 下 `pidof com.dsh.gateway` / 检查 `/proc/<pid>`），而不是依赖应用层定时器 mtime；进程退出即可恢复网络，不受 Doze/Hander 调度影响。
  - 若保留 mtime 机制，阈值和心跳实现需考虑 Doze；并与 UI 文案统一（见 P2-3）。

---

### P1-7 请求号使用 `System.currentTimeMillis()`：同毫秒/时钟回拨会造成响应串号或命令永久不执行

- **位置**：`app/src/com/dsh/gateway/MainActivity.java:181-183`（`my`）、`:275-277`（`daemonAlive` 同样用当前毫秒）；协议侧 `daemon.sh:44-57` 用 `SEQ > LAST_SEQ` 判断。
- **证据**：

```java
// MainActivity.java:181-183
long my = System.currentTimeMillis();
writeFile(new File(getFilesDir(), "cmd"), c);
writeFile(new File(getFilesDir(), "seq"), String.valueOf(my));
```

- **触发场景**：
  1. App 启动/切页时多条命令并发（P0-1），两个 Java 线程在同一毫秒取到相同 `my`：daemon 只执行其中一个 `cmd`，写入 `done=my`；两个等待线程都认为成功，**都会读到同一个 `out`**，另一个线程拿到完全不相干的结果（例如 `readSettings` 拿到 `status` 的 JSON）。
  2. 系统/NTP/用户把时间往回调，新的 `my` 小于 daemon 的 `LAST_SEQ`：之后所有命令都被 daemon 忽略，直到时钟追平或 daemon 重启；表面是“守护进程无响应”。
- **修复建议**：
  - Java 侧使用 `AtomicLong`，并在进程启动时从 `seq` 文件读取当前值取 `max(now, last+1)` 后只增不减；`daemonAlive` 也使用同一计数器，或干脆不复用请求号。
  - 配合 P0-1 的串行化，保证同一时刻只有一个事务；daemon 端可接受 `seq != LAST_SEQ` 并回写最近结果，而不是只依赖 `>`。
  - 不要把墙钟当唯一单调性来源。

---

## P2

### P2-1 `setInterval` 无在途保护，`refreshHome` 可重叠；无 root 模式也会不停发 daemon 命令

- **位置**：`app/assets/index.html:1182`（每 4 秒调用，不看上一次是否结束）、`:603-606`（无 in-flight 标志）；`MainActivity.java:185`（每条命令等 120 秒）。
- **证据**：

```js
// index.html:1182
setInterval(() => { if ($('#p-home').classList.contains('on')) refreshHome(); }, 4000);
```

```js
// index.html:603-606
async function refreshHome() {
  const raw = await run(`sh ${GW}/status.sh 2>/dev/null`);
  let d = {};
  try { d = JSON.parse(raw.trim().split('\n').pop()); } catch (e) { return; }
```

- **触发场景**：mihomo API 慢（status.sh 中 curl `-m 3`）或 daemon 忙于重启/更新，导致一次 `refreshHome` 超过 4 秒；`setInterval` 再发一条，叠加 P0-1 丢命令。无 root 模式（NO_ROOT/NEED_DOWNLOAD）时，`onload` 仍然调用 `readSettings()`、`loadV6Guard()` 并启动这个 interval；daemon 不存在，所有 `run` 都要等 120 秒，每秒 4 秒叠一条 → 几十个 Java 线程轮询 `done` 文件，直到超时。
- **修复建议**：
  - 用 `setTimeout` 链或在 `refreshHome` 里加 `refreshing` 标志；上一次结束再排下一次。
  - `document.hidden`/App 不可见时暂停轮询（可在 `onPause` 通知 JS 或监听 `visibilitychange`）。
  - 无 root 模式不要启动任何 daemon 命令/定时器（`readOk` 判定后再启动）；`run` 在已知无 daemon 时直接快速失败而不是等 120 秒。
  - `bStart` 循环中的 `refreshHome()` 也应删除（P0-2）。

---

### P2-2 心跳服务 `START_STICKY` 且没有 `onTaskRemoved`，“划掉 App”与“心跳停止”不是同一个事件

- **位置**：`app/src/com/dsh/gateway/HeartbeatService.java:63-66`（`START_STICKY`，无 `onTaskRemoved`）、`:15-18`（注释称“用户主动划掉 App 时服务一并结束”）；`app/src/com/dsh/gateway/MainActivity.java:66-73`（只在 Activity `onDestroy` 里 `stopService`）。
- **证据**：

```java
// HeartbeatService.java:63-66
@Override
public int onStartCommand(Intent intent, int flags, int startId) {
    return START_STICKY;
}
```

```java
// MainActivity.java:66-72
protected void onDestroy() {
    super.onDestroy();
    stopBeat();
    try { stopService(new Intent(this, HeartbeatService.class)); } catch (Exception ignored) {}
}
```

- **触发场景**：
  1. 用户从最近任务划掉 App：Android 通常不会因为任务划除而停止运行中的前台服务；`HeartbeatService` 没有 `onTaskRemoved`，`START_STICKY` 还可能在被系统杀后重建。若 Activity 的 `onDestroy` 未被可靠调用，心跳会继续写，daemon 永远不会在 30 分钟后恢复网络，服务通知也一直挂着。
  2. 反过来，如果 Activity 因配置变更（manifest 没有 `uiMode`/`fontScale` 等 configChanges）或系统回收被销毁，`onDestroy` 又无条件 `stopService`，心跳提前停止，网络在 App 进程仍在时被恢复。
- **修复建议**：
  - `HeartbeatService` 覆写 `onTaskRemoved()`：`stopSelf()` + 停止心跳，并让 MainActivity 的 Page/Activity 双层心跳共享同一个“是否应运行”状态。
  - 若服务应该随任务结束，至少用 `START_NOT_STICKY`；若要保持后台，就不要在 `MainActivity.onDestroy` 里无条件停，改用 `isFinishing()` 判定。
  - 更彻底：把“App 是否还活着”的判断交给 daemon（检查进程/pid），而不是依赖 Activity/Service 生命周期的某个回调。

---

### P2-3 文案写“关闭 App 后 90 秒自动恢复”，实现是 30 分钟（1800 秒）

- **位置**：`app/assets/index.html:212`、`:512`；`app/src/com/dsh/gateway/HeartbeatService.java:17`、`:41`；协议侧 `daemon.sh:94`。
- **证据**：

```
index.html:212  <b>关闭 App 后 90 秒自动恢复默认网络。</b>
index.html:512  ...网关模式有 90 秒心跳保护...
HeartbeatService.java:41  .setContentText("关闭 App 后 90 秒自动恢复默认网络")
daemon.sh:94  if [ "$AGE" -gt 1800 ]; then
```

- **触发场景**：用户关闭 App 后等待 90 秒，网关并未恢复；实际要 30 分钟。用户会误以为自动恢复失效，或在 30 分钟内网络仍被代理的情况下做敏感操作却不知情。
- **修复建议**：统一为一个来源。把阈值导出给 JS/通知（或在 `config` 里定义常量），改文案为“30 分钟”；如果产品设计确实是 90 秒，则改 daemon 阈值与通知（但历史说明 30 分钟是刻意防止切后台误杀的）。

---

### P2-4 多个按钮把 `TIMEOUT`/`ERR` 当成功；`bSave` 不检查任何写入/重启结果，还可能启动已停止的网关

- **位置**：`app/assets/index.html:712-723`（bStop/bRestart）、`:881-889`（bSubUpdate）、`:985`（bReloadCfg）、`:1033-1037`（bSave）、`:1039-1043`（bPanic）；`MainActivity.java:209-218`（saveLocal 返回 ERR 未检查）、`:212-218`。
- **证据**：

```js
// index.html:712-717
$('#bStop').onclick = async () => {
  toast('正在清理规则');
  await run(`sh ${GW}/panic.sh 2>&1`);
  toast('已恢复默认网络');
  refreshHome();
};
```

```js
// index.html:1033-1036
const r1 = await Native.saveLocal('newcfg.yaml', out);
await run(`cp /data/data/com.dsh.gateway/files/newcfg.yaml ${GW}/config.yaml && chmod 600 ...`);
await run(`sh ${GW}/gateway.sh restart ${...} 2>&1`);
toast('已保存并重启');
```

- **触发场景**：
  1. P0-1 导致 `panic.sh` 命令被覆盖/daemon 不响应 → `run` 120 秒后 resolve `TIMEOUT...`；`bStop` 仍提示“已恢复默认网络”，用户离开后网络实际还被代理。
  2. `saveLocal` 写文件失败（磁盘满）返回 `ERR`，`cp` 失败；`restart` 用旧配置跑，仍提示“已保存并重启”。`#setMixed` 等输入无范围校验，`0`/`99999` 也会写入让 mihomo 启动失败，但 toast 仍成功。
  3. 网关本来是停止状态，点“保存并重启” → `gateway.sh restart` 会 `start`，意外把代理启动，并可能按默认 scope 启动（P1-5）。
  4. `bReloadCfg` 的 curl 失败（内核未运行）仍提示“配置已重载”。
- **修复建议**：
  - 所有操作检查返回值/退出状态；`run` 的返回值需要区分真实输出与 TIMEOUT/ERR，不要无条件 toast 成功。
  - `bSave` 检查 `r1.startsWith('OK')`、`cp` 结果、`restart` 输出；失败时显示后端返回并保留旧配置（写前备份、失败回滚）。
  - 校验端口 1–65535、`mode/log-level` 枚举；网关未运行时，保存只写配置不启动（或明确询问）。
  - 给 `#bSave`/`#bStop`/`#bPanic` 加 disabled/进行中状态和 `try/finally`。

---

### P2-5 `$()` 永远返回真值导致 `#segInterval .on` 的兜底失效；保存间隔可能写入字符串 `undefined`

- **位置**：`app/assets/index.html:537`（`$` 返回 Proxy 兜底）、`:894`（`$('#segInterval .on') ? ... : '3600'`）。
- **证据**：

```js
// index.html:537
const $ = s => document.querySelector(s) || _noop;   // _noop 是 Proxy，永不为 null
// index.html:894
const interval = $('#segInterval .on') ? $('#segInterval .on').dataset.v : '3600';
```

- **触发场景**：当前 `subscription.conf` 的 `SUB_INTERVAL` 不是 UI 四个选项之一（0/3600/21600/86400，例如旧配置 1800 或手工设置），`loadSubInfo()` 的 `$$('#segInterval button').forEach(...)` 会把所有按钮的 `.on` 去掉。此时再导入订阅：`$('#segInterval .on')` 得到 Proxy（truthy），`dataset` 返回 `{}`，`interval` 为 `undefined`；命令变成 `sub_manager.sh save '<url>' '' undefined`。`sub_manager.sh` 的 `save()` 只对空串兜底，于是写入 `SUB_INTERVAL=undefined`；随后 `info` 输出 `"interval":undefined`（非法 JSON），`check` 每 60 秒都会认为到期并更新。
- **修复建议**：
  - 用 `document.querySelector('#segInterval .on')` 并判空；或 `const on = $$('#segInterval button.on')[0]; const interval = on ? on.dataset.v : '3600';`。
  - JS 侧校验 interval 只能为空/0/3600/21600/86400；`sub_manager.sh` 侧也加 `case` 校验，拒绝非数字。
  - `$` 的“兜底”不要用于业务判空；它只适合“补桩防崩”，业务代码需要显式空值检查。

---

### P2-6 IPv6 开关状态在命令完成前不更新，双击会重复发同一方向

- **位置**：`app/assets/index.html:1015-1021`（用 `dataset.on` 决定方向，直到 600ms 后才重读）。
- **证据**：

```js
$('#v6Switch').onclick = async () => {
  const on = $('#v6Switch').dataset.on === '1';
  const next = on ? 'off' : 'on';
  await run(`sh ${GW}/hotspot_v6guard.sh ${next} 2>&1`);
  toast(next === 'on' ? '已开启 IPv6 防绕过' : '已关闭（热点恢复 IPv6）');
  setTimeout(loadV6Guard, 600);
};
```

- **触发场景**：用户快速点两下开关（或首次 `loadV6Guard` 因 P0-1 丢命令，`dataset.on` 仍 undefined）：两次点击都算出 `next='on'`，第二次不会关闭；UI 短暂显示“已开启”但实际只发了两条相同命令。`loadV6Guard` 失败时，`dataset.on` 保持旧值。
- **修复建议**：点击时立即更新 `dataset.on`/视觉状态（乐观更新），请求期间禁用开关；完成后 `await loadV6Guard()`（不是 setTimeout 600）再以真实状态覆盖；失败回滚。

---

### P2-7 测速/测试地址写死代理端口 7891；`bTestUrl` 把用户输入直接拼进 root shell

- **位置**：`app/assets/index.html:1098`（`-x http://127.0.0.1:7891`）、`:1112`（同样写死 + `'${u}'`）；端口配置在 `:307`、`:1028-1032` 可改。
- **证据**：

```js
// index.html:1112
const r = await run(`curl -s -m 12 -x http://127.0.0.1:7891 -o /dev/null -w '%{http_code} %{time_total}s' '${u}' 2>&1`);
```

- **触发场景**：
  1. 用户在设置页把 mixed-port 改为 7892，测速/自定义测试仍连 7891，全部失败；而启动网关用的是 7892。
  2. 测试 URL 里含单引号（合法 URL 可以是 `https://x/?q=it's`）会打断 shell 命令；“测试地址”是 root 执行的 daemon 命令，输入 `https://x'; id; echo '` 可以执行任意 root 命令（虽然是用户自己输入，但仍是注入面，且 JS 注入/XSS 后可直接利用）。
- **修复建议**：
  - 从 `readSettings`/status 中取 mixed-port，拼命令前校验为数字；避免硬编码 7891。
  - 对 `u` 做单引号转义（与 `bSub` 相同的 `'\''`）或用 base64 传参：`echo '<b64>' | base64 -d`；并校验协议仅 http/https。
  - 测速 URL 建议固定为应用程序自己的测试端点，不接收用户输入直接进 shell。

---

### P2-8 节点切换的 JSON/URL 转义不完整，且无论失败都提示“已切到”

- **位置**：`app/assets/index.html:778-786`。
- **证据**：

```js
el.onclick = async () => {
  const gname = el.dataset.g, nname = el.dataset.n;
  el.style.opacity = .5;
  await run(`curl -s -X PUT -m 5 '${API}/proxies/${encodeURIComponent(gname)}' -H 'Content-Type: application/json' -d '{"name":"${nname.replace(/'/g, '')}"}' 2>/dev/null`);
  toast('已切到 ' + nname);
  loadProxies();
};
```

- **触发场景**：
  - 节点名包含双引号或反斜杠（订阅供应商可控制）→ JSON body 被破坏，mihomo 返回 400；仍 toast 成功并刷新回旧节点。
  - 策略组名包含单引号 → `encodeURIComponent` **不会编码 `'`**，URL 外层又是单引号 shell，会破坏引号结构（至少请求失败，具体注入可行性受 URL 编码限制）。
  - mihomo 未运行/超时 → 依然 toast 成功。
- **修复建议**：
  - 用 `JSON.stringify({name: nname})` 生成 body，再做 shell 单引号转义或通过临时文件/stdin 传入（curl `--data-binary @file`）。
  - URL 使用 shell-escape 函数（包括 `'`）；或把 URL 整体放进环境变量/base64。
  - 检查 curl 输出/HTTP 状态，再决定 toast；失败时恢复 `el.style.opacity`。

---

### P2-9 订阅切到“无官网”时旧的 `官网` 按钮不隐藏

- **位置**：`app/assets/index.html:852-856`。
- **证据**：

```js
if (d.web) {
  $('#bSubWeb').style.display = '';
  $('#bSubWeb').onclick = () => Native.openUrl(d.web);
}
// 没有 else：d.web 为空时按钮仍保留上一次的显示和 onclick
```

- **触发场景**：先用有官网的订阅，按钮出现；再导入/切换到官网字段为空的订阅，按钮仍在，点击打开的是上一个订阅的官网。属于 UI 状态与后端不同步。
- **修复建议**：`else { $('#bSubWeb').style.display = 'none'; $('#bSubWeb').onclick = null; }`，或者每次先重置状态。

---

### P2-10 下载状态机有旧状态竞争、5 分钟无超时提示，且“重试部署”按钮实际会重新下载

- **位置**：`app/assets/index.html:912-946`（尤其 916、926-937）、`:1097-1104` 无关；`MainActivity.java:431-468`（`dlState` 初始为 `idle`，成功后保持 `done`，失败不清理文件）。
- **证据**：

```js
// index.html:926-937
if (state === 'done') {
  const r = Native.provision() || '';
  if (r.indexOf('OK') === 0) { ... } else {
    $('#dlTxt').textContent = '部署失败：' + r.replace('ERR|','');
    $('#bDownload').disabled = false;
    $('#bDownload').textContent = '重试部署';
  }
  return;
}
```

- **触发场景**：
  1. 第一次下载完成（`dlState='done'`）但 `provision` 失败；用户点“重试部署”。点击处理函数仍从头开始：`Native.startDownload(MIRRORS.join('|'))`；新线程还没把 `dlState` 从 `done` 改成 `downloading` 时，JS 第一次 500ms 轮询可能读到旧的 `done` → 立刻再次 `provision()`；此时下载线程正在截断/覆盖 `module.zip`，解压半截文件，失败或写入错误文件。
  2. 下载超过 5 分钟（600×500ms）后循环自然结束，按钮永久 disabled、文字“下载中…”，无任何超时提示，只能重启 App。
  3. `startDownload`/`downloadModule` 没有代际/取消机制，上一次线程可能在新一轮下载时继续写同一个 `module.zip`。
- **修复建议**：
  - `startDownload` 在 `new Thread` 前**同步**把 `dlState/idle`、`dlBytes`、`dlTotal` 重置（或带 generation 号，`downloadProgress` 返回）；JS 只在“本轮”完成后 provision。
  - 下载循环加超时后 UI 提示并恢复按钮；支持取消（`volatile cancel`）。
  - 把“重试部署”拆成单独的按钮/函数（只调 `Native.provision()`，不重新下载），或把文案改为“重新下载并部署”。

---

### P2-11 下载的模块包没有完整性校验；`unzipFile` 也没有 Zip Slip 防护

- **位置**：`app/src/com/dsh/gateway/MainActivity.java:340-360`（逐条 `new File(targetDir, name)`，不检查 `..` 路径）、`:431-468`（下载 3 个镜像的 zip 直接写入并信任）；`app/assets/index.html:906-910`（第三方 gh 代理镜像）。
- **证据**：

```java
// MainActivity.java:346-356
while ((e = zis.getNextEntry()) != null) {
    if (e.isDirectory()) continue;
    String name = e.getName();
    if (name.startsWith("files/")) name = name.substring(6);
    ...
    File f = new File(targetDir, name);
    File parent = f.getParentFile();
    if (parent != null) parent.mkdirs();
```

- **触发场景**：
  - 任一镜像（`gh-proxy.com`/`ghfast.top`）或 TLS 被劫持时返回被篡改的 zip；App 用 `unzipFile` 解出并在 `provision()` 里以 root `cp` 到 `/data/adb/gateway`，还把 `service_daemon.sh` 安装到 `/data/adb/service.d`。zip 里的内容天然就是 root 权限，但 App 没有任何哈希/签名校验。
  - zip 条目为 `files/../../shared_prefs/xxx`（或绝对路径）时，`new File(targetDir, name)` 会写到 `seed` 目录之外、App 私有目录内任意位置；`unzipFile` 无大小限制，也可 zip bomb 磁盘耗尽。
- **修复建议**：
  - 发布时生成 `module.zip` 的 SHA-256 并内置到 App，下载完成后校验；至少对官方源和镜像都校验同一哈希，不接受哈希不一致的镜像。
  - 解压前用 `zip.getCanonicalPath().startsWith(targetDir.getCanonicalPath() + File.separator)` 校验每个条目；拒绝绝对路径和 `..`；限制总解压大小。
  - 写入 `.part` 再哈希/校验通过后 rename；校验失败删除，不要交给 `provision`。

---

### P2-12 多处用未转义字符串拼 `innerHTML`，而页面拥有 root `Native` bridge

- **位置**：`app/assets/index.html:648-650`（`ifList` 的网卡名/IP）、`:655-656`（`ipv6addr`）、`:664-670`（客户端 IP/MAC）、`:1077`（访问站点域名 `h`）；`MainActivity.java:48`（`addJavascriptInterface` 暴露 root `cmd`）。
- **证据**：

```js
// index.html:646-650
const ifs = d.ifaces || [];
$('#ifList').innerHTML = ifs.map(x =>
  `<div class="row"><span class="k" ...>${x.n}</span>
   <span class="v" ...>${x.ip}</span></div>`).join('');
```

```js
// index.html:1063-1077（renderClients 内，h 来自 status.sh 的 hosts）
const hs = hosts.filter(h => h.ip === x.ip).map(h => h.h);
...
uniq.map(h => `<div style="...">${h}</div>`).join('')
```

- **触发场景**：这些字段主要来自本机/内核，但 `exitip` 来自外部 `api.ipify.org`，`hosts` 来自 mihomo 连接元数据（fake-ip/DNS/嗅探结果），其中部分内容可被热点侧客户端影响。若任一字段包含 HTML/事件处理器，脚本会在拥有 `Native.cmd`（root）的 WebView 中执行。即使当前多数数据是安全的，这也是 P2 级隐患，且 `esc()` 已经存在却只在节点页使用。
- **修复建议**：所有动态插值统一 `esc()` 或改用 `textContent`/`createElement`；`window.onload` 等不要使用 `innerHTML` 插入外部数据；给页面加 CSP（`default-src 'self'` 但需允许内联脚本，或外置 JS）；`WebViewClient.shouldOverrideUrlLoading` 只允许 `file:///android_asset/`，防止页面跳转到外部站点后仍保留 bridge。

---

### P2-13 minSdk 24 但无条件使用 API 26+ 的 `startForegroundService`/`NotificationChannel`，Android 7.x 会崩溃

- **位置**：`app/src/com/dsh/gateway/MainActivity.java:53-56`；`app/src/com/dsh/gateway/HeartbeatService.java:33-45`；`AndroidManifest.xml` 声明 `minSdkVersion="24"`。
- **证据**：

```java
// MainActivity.java:53-56
try {
    startForegroundService(new android.content.Intent(this, HeartbeatService.class));
} catch (Exception ignored) { }
```

```java
// HeartbeatService.java:35-39
NotificationChannel ch = new NotificationChannel(CH, "网关运行状态", NotificationManager.IMPORTANCE_MIN);
...
Notification n = new Notification.Builder(this, CH)
```

- **触发场景**：在 Android 7.0/7.1（API 24/25）设备上，`Context.startForegroundService` 不存在，抛 `NoSuchMethodError`（属于 `Error`，`catch (Exception)` 捕获不到）→ Activity 启动崩溃；`NotificationChannel`/带 channel 的 `Notification.Builder` 同样在 API 26 才存在。Manifest 却允许安装到 API 24。
- **修复建议**：按 `Build.VERSION.SDK_INT >= Build.VERSION_CODES.O` 分支：API < 26 用 `startService` + 旧版 `Notification.Builder(this)`，API ≥ 26 走当前逻辑；否则把 minSdk 提到 26。`startForegroundService` 的 catch 改为 `catch (Throwable)` 也重要。

---

### P2-14 WebView/命令线程/JS 定时器没有清理；`onDestroy` 只停了 heartbeat

- **位置**：`app/src/com/dsh/gateway/MainActivity.java:66-73`（onDestroy）、`:135-152`、`:176-204`（线程持有 `Bridge`/`web` 最长 120 秒）；`app/assets/index.html:1182`（setInterval 无 pagehide 清理）。
- **证据**：

```java
// MainActivity.java:66-73
protected void onDestroy() {
    super.onDestroy();
    stopBeat();
    try { stopService(new Intent(this, HeartbeatService.class)); } catch (Exception ignored) {}
}
```

```java
// MainActivity.java:176-193
public void cmd(final String c, final int id) {
    new Thread(new Runnable() {
        ...
        while (System.currentTimeMillis() - t0 < 120000) { ... Thread.sleep(150); }
```

- **触发场景**：Activity 被销毁/重建（配置变化、后台回收）时，pending 的 `cmd` 线程仍持有 `Bridge`（内部类自动持有 `MainActivity`），`web` 也没有 `destroy()`；JS 的 `setInterval` 未清理，如果 WebView 仍存活会继续每 4 秒发 root 命令。WebView 与 Activity 之间形成引用环，pending 线程最长保活 2 分钟，造成内存/行为残留。
- **修复建议**：
  - `onDestroy` 调 `web.stopLoading(); web.removeJavascriptInterface("Native"); web.destroy();`。
  - `cmd` 线程用可中断的等待 + `volatile stopped` 标志，Activity 销毁时取消；`Bridge` 改为静态类持有 `WeakReference<MainActivity>`，不要让它强引用 Activity/WebView。
  - JS 侧 `pagehide/beforeunload` 清 interval；或者定时器由 Java 侧在 onPause 控制。

---

### P2-15 `provision()` 在 `window.onload` 同步阻塞 JS；`exec()` 无超时且顺序读 stdout/stderr 有死锁风险

- **位置**：`app/assets/index.html:1145-1152`（`Native.daemonAlive()`、`Native.provision()` 同步调用）；`app/src/com/dsh/gateway/MainActivity.java:110-125`（`readLine()` 读完 stdout 再读 stderr，`waitFor()` 无超时）、`:294-334`。
- **证据**：

```js
// index.html:1145-1152
try { rootOk = Native.daemonAlive(); } catch (e) { rootOk = false; }
if (!rootOk) {
  let r = '';
  try { r = Native.provision() || ''; } catch (e) { r = 'ERR|' + e; }
```

```java
// MainActivity.java:114-121
Process p = Runtime.getRuntime().exec(new String[]{su, "-c", cmd});
BufferedReader r = new BufferedReader(new InputStreamReader(p.getInputStream()));
while ((line = r.readLine()) != null) sb.append(line).append('\n');
BufferedReader e = new BufferedReader(new InputStreamReader(p.getErrorStream()));
while ((line = e.readLine()) != null) sb.append(line).append('\n');
p.waitFor();
```

- **触发场景**：
  1. 首次打开 App、root 授权弹窗没人点/用户犹豫：`@JavascriptInterface` 调用会阻塞 WebView 的 JS 线程，整个页面交互停住，没有进度、不能取消；`su` 若卡住就是无限期。
  2. 子进程往 stderr 写超过管道缓冲（通常 64KB）而 stdout 还没结束时，Java 线程在等 stdout EOF，子进程在等 stderr 被读 → 互相等待；`waitFor()` 也无超时。
- **修复建议**：
  - 把 `provision()` 改成异步回调（像 `cmd` 一样启动线程后 `evaluateJavascript` 回调 JS），onload 显示“正在请求 root/检查部署”状态，不阻塞页面。
  - `exec` 使用 `ProcessBuilder.redirectErrorStream(true)`，或在独立线程并发读两个流；用 `waitFor(timeout, TimeUnit)`，超时 `destroyForcibly()`；加上取消标志。
  - 不要 `catch (Exception)` 静默吞错误，至少返回明确错误给 JS。

---

### P2-16 心跳文件在所属权限异常时静默失败（root 先创建 0644 文件，App 写不进去）

- **位置**：`app/src/com/dsh/gateway/MainActivity.java:90-94`、`app/src/com/dsh/gateway/HeartbeatService.java:55-58`（都 `catch (Exception ignored)`）；辅助证据 `gateway.sh:216-220`（root 执行 `touch /data/data/com.dsh.gateway/files/heartbeat`）。
- **证据**：

```java
// MainActivity.java:90-94
try (FileOutputStream out = new FileOutputStream(hbFile)) {
    out.write(String.valueOf(System.currentTimeMillis()).getBytes());
} catch (Exception ignored) {
}
```

```sh
# gateway.sh:216-220（root 身份）
touch $DIR/heartbeat_watch
# 关键：重置心跳时间...
touch /data/data/com.dsh.gateway/files/heartbeat 2>/dev/null || true
```

- **触发场景**：模块已安装且 `last_state=running`，用户清理了 App 数据/重装（`files/` 目录被删），重启后 daemon 自动启动网关，root 的 `gateway.sh` 用 `touch` 创建 `heartbeat`（root:root 0644）。之后 App 打开，两个心跳线程试图写这个文件 → `EACCES` 被静默吞掉；daemon 看到 mtime 不再更新，30 分钟后 `panic.sh`，即使 App 正在前台运行。
- **修复建议**：
  - daemon/`gateway.sh` 在 `touch` 后 `chown` 回 App UID 或 `chmod 666`（私有目录 0777 的前提下），或由 App 在写入失败时删除文件重建（需目录可写）。
  - App 写入失败时记录/提示，而不是 `catch (Exception ignored)`；`FileOutputStream` 失败可尝试 `hbFile.delete()` 后再建。
  - 更根本：daemon 判断 App 存活不要只依赖单个文件 mtime。

---

### P2-17 声明了 `POST_NOTIFICATIONS` 但从不运行时申请，Android 13+ 前台服务通知默认不显示

- **位置**：`app/src/com/dsh/gateway/MainActivity.java:28-57`（没有任何 `requestPermissions`）；`app/src/com/dsh/gateway/HeartbeatService.java:39-45`（依赖通知）。
- **证据**：`AndroidManifest.xml` 声明了 `android.permission.POST_NOTIFICATIONS`，targetSdk=34；`MainActivity` 没有 `requestPermissions(..., Manifest.permission.POST_NOTIFICATIONS, ...)`，也没有检测通知是否被允许。
- **触发场景**：Android 13+ 新安装后通知权限默认关闭，`startForeground` 不会显示通知（系统只在任务管理器里显示）；用户看不到“热点网关运行中 / 关闭 App 后自动恢复”的常驻提示，容易误以为没在后台运行。FGS 本身仍会跑。
- **修复建议**：首次启动时按 `Build.VERSION.SDK_INT >= 33` 请求 `POST_NOTIFICATIONS`；拒绝后仍允许服务运行，但在 UI 提示“通知被关闭，建议开启以便查看运行状态”。

---

## 总体评价

### 最脆弱的三处

1. **命令通道（P0-1 / P0-2 / P1-4 / P1-7）**：单槽 `cmd/seq/done` 协议 + 无队列、无锁、墙钟 seq、`startDaemon` 就绪竞态，是整个 App 的地基。它同时破坏启动、停止、重载、节点页、订阅页、设置读取和首屏初始化；表面症状五花八门（按钮没反应、页面空、卡 2 分钟、提示成功但实际没做），根因都在这里。**应第一天修**：JS 全局串行 + Java 单线程/单调 seq + 就绪探针，三件套缺一不可。
2. **心跳/保活（P1-6 / P2-2 / P2-3 / P2-16）**：文档说“30 分钟没心跳自动恢复”，但心跳依赖应用层 Handler（Doze 会停）、依赖 Activity/Service 生命周期（划卡语义不清）、依赖文件权限（root 创建文件后 App 写不了），而且 UI 写的是 90 秒。这条链路任何一个环节失效，结果要么是 App 已关但网络长期不恢复（安全/计费风险），要么是 App 还开着但网关被拆（可用性问题）。建议把“App 是否存活”的判断挪到 root daemon（检查进程/pid）或至少加 WakeLock + 权限统一。
3. **部署/降级链路（P1-1 / P1-2 / P1-3 / P2-11 / P2-15）**：export 依赖不存在的 `seed.zip`（100% 失败）；provision 的成功只看 `echo PROVISIONED` 和 `mihomo` 存在，可能把半截/旧版本安装当成功；损坏的 `module.zip` 又导致“下载按钮都不出现”的死胡同；下载内容无校验直接 root 安装。对没有 root 或 KernelSU su 隔离的用户，这条路是唯一出路，目前基本是断的。

### 建议修复顺序

1. P0-1、P0-2（命令通道 + 启动流程）——先让所有按钮/页面可靠。
2. P1-4、P1-7（daemon 启动就绪 + 单调 seq）——消除“重启 App 后偶发全超时”。
3. P1-1、P1-2、P1-3（seed.zip、provision 校验、损坏包恢复）——恢复部署/导出链路。
4. P1-6、P2-2、P2-16（心跳可靠性）——对齐设计、避免误杀/误保活。
5. P1-5、P2-4（状态回读与结果校验）——消除“提示成功但状态没变”。
6. 其余 P2 按文件/功能单独收尾。

---

*审计方式：静态读取三个目标文件，核对 JS/Java 接口与 `daemon.sh`/`gateway.sh`/`status.sh` 协议，`node --check` 确认内联 JS 语法，`unzip -l` 核对已构建 APK 与 assets 内容；未修改任何文件。*
