# M4-A · 信令注册（ID 服务器上线）

> 里程碑：M4（信令/会话/画面/局域网发现）拆出的第一段，目标只有一个 ——
> **把本机 ID 注册到 ID 服务器，并维持心跳**，从而让"本机在线"这件事为对端可见。
>
> 会话建立（打洞/中继）、画面、局域网发现**均不在本里程碑**，仍返回 `E_NOT_IMPLEMENTED`。
> 这样拆分的原因：它们各自依赖不同的协议路径，而"是否在线"只取决于 `RegisterPk`
> 是否被服务端接受 —— 这两件事在 hbbs 里是完全分开的。

---

## 1. 依赖边界：为什么不复用 `rendezvous_mediator`

桌面端的信令实现在**根 crate** 的 `src/rendezvous_mediator.rs`（1000+ 行），
本模块**不能**直接复用：

* 根 crate 会拖进 `scrap`（屏幕采集）、`enigo`（输入注入）、`clipboard` 等**被控端能力**；
* 这些依赖在鸿蒙上链接不过（`scrap` 的 linux 分支要 wayland/x11）；
* `librustdesk_core` 的依赖边界只到 `hbb_common`（见其 `lib.rs` 顶部说明）。

因此本模块是**按协议重写的最小子集**，逐条对应桌面实现，对照关系写在
`signaling.rs` 文件头的表格里。裁掉的是打洞、中继、会话 —— 依据是它们在服务端的
`PunchHole` / `RequestRelay` 路径上，与注册无关。

---

## 2. ⚠️ 传输选路：**必须走 UDP**（本里程碑最重要的发现）

### 2.1 桌面端默认走的是 UDP，不是 TCP

`src/rendezvous_mediator.rs::start()` 的真实分支：

```rust
if (cfg!(debug_assertions) && option_env!("TEST_TCP").is_some())
    || Config::is_proxy()
    || use_ws()
    || crate::is_udp_disabled()
{
    Self::start_tcp(server, host).await      // 仅在 ws / 代理 / 禁用 UDP 时才走
} else {
    Self::start_udp(server, host).await      // ← 默认
}
```

初版实现照抄了 `start_tcp` 的 `connect_tcp` → `secure_tcp`(KeyExchange) → `RegisterPk`，
**方向就是错的**。

### 2.2 hbbs 的硬约束（源码证据）

依据 `rustdesk-server/src/rendezvous_server.rs`：

| 通道 | `RegisterPk` 的归宿 |
|---|---|
| **UDP 21116** | 真正处理注册：`pm.get_or(id)` → 校验 uuid/pk/ip → `update_pk` → 回 `OK` |
| TCP 21116（裸） | 直接回 `Result::NOT_SUPPORT`，**根本不注册** |

更关键：**TCP 上服务端从不主动说话**。`handle_listener_inner` 的非 ws 分支是

```rust
let (a, mut b) = Framed::new(stream, BytesCodec::new()).split();
while let Ok(Some(Ok(bytes))) = timeout(30_000, b.next()).await { ... }
```

即 accept 之后**等客户端先发字节**。而 `common.rs::secure_tcp_impl`（`secure_channel`
的蓝本）是**先 `conn.next()` 等服务端发 `KeyExchange`**。

于是"裸 TCP + KeyExchange + RegisterPk"在 hbbs 上**双方互等**：

```
════ 裸 TCP 连 192.168.124.188:21116，不发送任何字节 ════
已连接
0000000          ← 11 秒内读到 0 字节
读结束（耗时 11 秒）
```

> 桌面端 `start_tcp` 之所以能跑，靠的**不是裸 TCP**：`use_ws()` 为真时
> `secure_tcp_impl` 第 3 行就 `return Ok(())` —— 它实际是 **WebSocket 通道**
> （hbbs 另有 ws 监听口）。我们把"TCP"当成"裸 TCP"来抄，才踩进这个死结。

### 2.3 选路方式

host 字符串支持可选前缀，**不带前缀 = UDP**：

```
39.170.25.165:21116        → UDP（默认）
udp://39.170.25.165:21116  → UDP
tcp://39.170.25.165:21116  → TCP（对照实验 / ws·代理部署）
```

用 URL scheme 而不是另加一个配置项：从 ArkTS 界面到 C ABI 到探针，传的都是同一个
host 字符串；加参数就要在三处扩签名，而 scheme 写在地址里天然不会丢，
日志里出现 `tcp://` 本身就是线索。解析逻辑见 `split_transport`
（`get(..n)` 而非切片索引 —— 用户手填的地址可能含非 ASCII，越界切片会 panic
并直接打死信令任务）。

---

## 3. 实现清单（`libs/rustdesk_core/src/signaling.rs`，约 1030 行）

| 本模块 | 桌面对应 | 说明 |
|---|---|---|
| `Transport` / `split_transport` | `start()` 的分支 | 默认 UDP，见 §2 |
| `resolve_host` | `Config::get_rendezvous_server()` | 含 `custom-rendezvous-server` 优先级，补端口 |
| `bind_udp` | `new_udp_for` | `bind` + `connect`；**connect 不产生流量**，可达性只能靠响应判断 |
| `udp_session` | `start_udp` | **默认路径**：裸 protobuf，客户端先发 |
| `build_register_pk` | `register_pk` | TCP/UDP 共用同一份字段构造，防字段漂移 |
| `udp_send_register_peer` | `register_peer` | UDP 的心跳（TCP 靠服务端空包保活，UDP 没有） |
| `handle_udp_response` | `handle_resp` | 把"需要回包"变成返回值（socket 还要留在调用处发心跳） |
| `tcp_session` | `start_tcp` | 保留给 ws/代理部署，**对裸 hbbs 会失败**（日志已写明） |
| `secure_channel` | `common.rs::secure_tcp_impl` | KeyExchange 验签 + `box_::seal` 出会话密钥 |
| `supervise` | — | 退避重连：失败后 1s/3s/8s/15s/30s 重试，上限 30s |

UDP 报文格式（`FramedSocket::send` 的语义）：
**`msg.write_to_bytes()` 裸发，无长度前缀、无加密**；一次 `recv` = 一条完整报文。
（TCP 侧 `Stream::send` 才会加变长长度头并加密。会话内容的加密在打洞/中继阶段，
属 M4-B。）

---

## 4. 与桌面端的**有意差异**（都很小，但都是刻意的）

1. **握手失败硬失败**。桌面端 `secure_tcp_impl` 对"没收到 KeyExchange"是静默放过
   （`_ => {}`）再照发 `RegisterPk` —— 服务端此时用明文通道解不开密文，
   表现为"发出去没人理"的长超时。这里直接报 `signaling_handshake_failed`。
2. **`UUID_MISMATCH` 不自动换 ID**。桌面端会 `Config::update_id()` 再注册，
   于是设备 ID 悄悄变了（手机那次 `1262893008` → `1759913181` 就是这么来的）。
   本项目里 ID 是留痕记录的主键，静默改 ID 会**打断审计链**，因此只上报
   `signaling_uuid_mismatch`，把决定权留给用户在 UI 上"重新生成 ID"。
3. **失败后无限退避重连**（上限 30s），桌面端是"连不上就结束本次循环"。
   RDLink 是常驻客户端，断线自愈是基本要求；退避有上限是因为手机在移动网络下
   会频繁换出口 IP，等太久会让"改完配置立刻生效"变得不可能。

---

## 5. 验证：先建立"不用真机"的通路

M4-A 的推进约束是**不使用鸿蒙真机**，同时又要拿到服务端侧的证据。
宿主机通路见 `scripts/host-env.sh` 文件头（四角色：zig cc / NDK llvm-ar /
工具链自带 rust-lld / dlltool shim），

```bash
bash scripts/probe-signaling.sh          # ① 客户端侧跑真实 C ABI ② 服务端日志交叉核对
bash scripts/probe-signaling.sh --transport tcp   # 对照实验，**预期失败**（见 §2）
```

### 5.1 判定标准（双向，缺一不算过）

| 方向 | 证据 |
|---|---|
| 客户端侧 | `PROBE_RESULT=REGISTERED id=<ID> state=IDLE`，两代际均成功 |
| 服务端侧 | `hbbs.log` 出现 `update_pk <ID> [::ffff:<公网IP>]:<端口>` |

只信客户端 = "状态机自嗨"；只信服务端 = "有记录但客户端状态没转过去，界面照样显示未注册"。

### 5.2 实测结果（2026-09-24，✅ PASS）

```
[probe] 服务器   = udp://39.170.25.165:21116
[probe] 传输     = udp（默认路径，hbbs 唯一真正处理 RegisterPk 的通道）
rdlink: 以 UDP 连接 ID 服务器 39.170.25.165:21116
rdlink: UDP 本地端口 192.168.124.5:50101 → 服务端 39.170.25.165:21116
rdlink: 注册成功（keep_alive=60000ms）
[probe] +   250ms 状态 → REGISTERED
[probe] ✓ 第一周期注册成功，last_reg_at=1790226076947
（停止 → 立刻重启 → 第二代际同样 250ms 注册成功）
PROBE_RESULT=REGISTERED id=900000001 state=IDLE
```

服务端交叉证据：

```
[2026-09-24 13:01:16.584537 +08:00] INFO [src\peer.rs:102] update_pk 900000001
    [::ffff:39.170.25.165]:50101 b"b4536c08-e582-4060-bfa8-9de07d4340bc" ...
  ✓ 来源是公网地址 —— 走的是公网入口，外网客户端同样可达
```

**250 ms 完成注册**（对照：走错 TCP 通道时是 18 s 超时）。

### 5.3 探针的**安全性**（为什么它不会顶掉真机 ID）

* 探针用专属 ID（`RDLINK_PROBE_ID`，默认 `900000001`），并在 init 后经公开 API
  `Config::set_id()` 强制写入，随后**硬断言** `rdlink_get_my_id() == probe_id`。
* 必须这样做：ID 与 uuid 都来自 **machine-uid（机器级）**，与配置目录无关 ——
  不给专属值，探针会拿到本机真机的 ID（实测拿到过 `306503597`）。
* hbbs 侧的 `PeerMap` **以 `id` 为键，没有 uuid→id 映射**（源码已核），
  因此同机 uuid 相同也不构成冲突。
* 实测核对：真机 `306503597` 的 `update_pk` 仍停在 **2026-09-19 14:52:03**，
  探针运行前后**未变**；探针 ID 只产生 **1 条**记录（第二周期 uuid/pk/ip 均未变，
  命中 hbbs 的 `changed` 判定只回 `OK` 不写日志）。

### 5.4 ArkTS 侧一致性

`svcErrText` 把核心上报的 token 翻成人话（`common/ServiceErr.ets`，18 个 case），
两处渲染点（`ServerConfigPage.probe()`、`Index` 状态徽标）均已接入。
`scripts/check-svc-tokens.js` 做 **C 头文件 ↔ ArkTS 三向校验**
（头文件有 ArkTS 没有 / 反之 / ArkTS 内部重复），任一方向提取到 0 个 token 即报错
（防止"检查器自己失效"）。`verify.js` 因此从 6 项变 **7 项**，
逻辑断言 **179 项**全过（新增 30 条服务错误文案断言）。

---

## 6. 两个只有"真构建"才会暴露的坑

### 6.1 ⚠️ 鸿蒙上 stderr **不会**进 hilog

* **现象**：真机首跑，`hdc shell hilog` 里**一条 Rust 日志都没有**，只有 ArkTS 侧
  `RDLink/*` 那几条。也就是说"鸿蒙会把进程 stderr 收进 hilog"这个说法不成立
  （那是 android 的行为；hilog 是独立日志系统，不是 stdout/stderr 重定向）。
* **后果**：真机排障完全瞎 —— 注册失败时既看不到 token 也看不到 detail 文案。
* **修法**：`ffi.rs` 新增 `hilog` 模块，用 `log::Log` 把门面接到 NDK 的
  **`OH_LOG_PrintMsg`**（不是 `OH_LOG_Print`）。

  选 `OH_LOG_PrintMsg` 是刻意的：它的第 5 个参数是**消息本身**而非 printf 格式串。
  我们的日志里有 `{}`、`%`、Windows 路径、base64 片段，走 varargs 格式串会被当成
  格式说明符 —— 轻则乱码重则整条丢失，而这恰恰是最需要日志的时候。

  细节：`LOG_LEVEL` 枚举**不是从 0 开始的连续值**（`LOG_DEBUG=3 / INFO=4 / WARN=5 /
  ERROR=6`），填错不报错、只会让日志凭空消失；domain 用 `0xD0D1` 与 ArkTS/C++ 侧
  保持一致，`hilog -D 0xD0D1` 一条命令能同时捞三层日志。

### 6.2 ⚠️ HAP 链接期：aarch64 上 libsodium 没有 AES-256-GCM

* **现象**：`build` 报 5 个未定义符号
  `crypto_aead_aes256gcm_{encrypt,decrypt,encrypt_detached,decrypt_detached,is_available}`，
  引用方是 `sodiumoxide-...-cgu.0.rcgu.o`（`<Aes256Gcm>::new`）。
* **根因链**：
  1. 上游 libsodium 的 AES-256-GCM **只有硬件加速实现**，且
     `crypto_aead/aes256gcm/aesni/aead_aes256gcm_aesni.c` 在 `Makefile.am` 里属于
     `libaesni_la_SOURCES`（**另一个只在 x86-64 构建的库**），不在 `libsodium_la_SOURCES`
     —— 所以 `build-libsodium.py` 解析不到它，**也不该**解析到（那是 x86 汇编）。
     官方语义就是：无硬件实现时 `is_available()` 返回 0。
  2. sodiumoxide 把 AES-GCM 与 `box_`/`secretbox` 放进了**同一个 CGU**；
  3. M4-A 让 `librustdesk_core` 第一次引用 `sodiumoxide::crypto::{box_, secretbox, sign}`，
     这个 CGU 于是进 `.a`，而 CMake 用 `--whole-archive` 会**整体**拉入。
* **为什么 M3 没撞上**：那时核心还没有任何密码学代码，sodiumoxide 的对象**根本没进 `.a`**
  （554 成员 = 465 rust + 89 libsodium）。M4-A 后是 727 成员（637 rust + 90 libsodium）。
  **这是里程碑推进暴露的既有缺口，不是回归。**
* **试过的错解**：`-Wl,--gc-sections` **无效** —— lld 把 `--whole-archive` 引入的段
  当作 GC root，段级回收不作用到它们（已取证：`build.ninja` 里确认选项带上了，
  仍报同样 5 个符号）。**去掉 `--whole-archive` 更不行**：符号变成按需取用，
  一旦某个符号只被 ArkTS 经 NAPI 间接调用就会静默丢失。
* **修法**：`entry/src/main/cpp/libsodium_aarch64_aesgcm_stub.c` —— 给出这 5 个符号的
  **语义正确**定义：`is_available()` → 0（正是官方在无实现平台上的返回值），
  其余返回 -1 并**打 error 日志**。我们从不调用 AES-GCM，所以一旦真被执行，
  日志会让它可见，而不是静默算出错数据。
  **没有伪造成功、没有假密钥、没有降级成弱算法。**

---

## 7. 踩坑清单（按"教训"归类）

1. **不要用"抄一段参考实现"代替"读懂它的入口分支"**。抄 `start_tcp` 时漏掉了
   `start()` 里那个 `if`，于是走了一条 hbbs 根本不支持的通道，表现为"连上了却永远
   不注册"，且双方互等 —— 这种症状极容易被误判成"网络/防火墙问题"（本次确实先
   排查了公网映射、出网能力）。
2. **`cargo check` 过 ≠ 能链接**。本里程碑再次验证：`check --all-targets` 0 error，
   而 HAP 链接报 5 个未定义符号。
3. **`UdpSocket::connect` 不产生流量**（只是记下默认对端），因此 UDP 的可达性只能靠
   "有没有收到响应"来判断 —— 这也是 UDP 路径必须靠超时判死、而 TCP 能靠连接重置
   立刻知道的原因。恢复也必须**重建 socket**（手机换网后旧 socket 的 NAT 映射已失效）。
4. **探针的 ID 必须显式隔离**：ID/uuid 都来自 machine-uid（机器级），
   与配置目录无关；不给专属值就会拿到真机 ID 并可能顶掉真机注册。
5. **Key 的读取要防"静默返回整行"**：本机 `RustDesk2.toml` 里 key 是**单引号**写法，
   而一般写法按双引号处理。修法是先切键名再去引号，并加 base64 形状闸门
   （`^[A-Za-z0-9+/]{43}=$`）—— 否则解析失败时会拿整行当 Key 发出去。
6. **`set -euo pipefail` 下 `VAR="$(cmd)"` 会让赋值继承 `cmd` 的退出码**：
   凡被当作判据的命令必须显式收集（`RC=0; cmd || RC=$?`）。

---

## 8. 验收状态

### 已通过（宿主机通路，无需真机）

| 项 | 结果 |
|---|---|
| `cargo check -p librustdesk_core --all-targets` | 0 error（仅 machine-uid 的说明性提示） |
| `cargo test -p librustdesk_core --lib` | **7/7 通过**（含新增 `transport_scheme_defaults_to_udp`） |
| `node scripts/verify.js` | **7 项全绿 / 179 项断言** |
| `bash scripts/probe-signaling.sh` | **PASS**：客户端 REGISTERED + 服务端 `update_pk` 双向取证 |
| `bash scripts/build-core.sh` | 24/24 符号、727 成员全 ELF |
| `bash scripts/build-hap.sh --verify` | **BUILD SUCCESSFUL**；`libentry.so` 导出 **24/24**、未定义 **0**；真签 9.3 s |

### 真机验证（2026-09-24，✅ PASS）

真机 Mate X5（serial `22M0224108014006`，API 24 / 鸿蒙 App `com.rdlink.remote`）。

| 判据 | 实测 |
|---|---|
| 核心在真机走 UDP 并注册 | `以 UDP 连接 ID 服务器 39.170.25.165:21116` → `UDP 本地端口 192.168.10.4:50354` → **`注册成功（keep_alive=60000ms）`**（26 ms 完成） |
| 本机 ID 稳定 | `1966561215`；重启后不变（已落盘 —— 见第 10 节"机器 UID 缺失"） |
| 服务端侧取证 | `update_pk 1966561215 [::ffff:39.181.24.121]:14954` @ 13:30:36.447，与客户端 13:30:36.299 严丝合缝；来源为手机公网出口 IP |
| App 状态徽标 | **「已注册」** + 「最近注册成功：刚刚」 |
| 无需手动操作 | force-stop 后重启，自动完成"读默认配置 → 启动信令 → 注册"全链路 |

⚠️ **`hbbs.log` 不会为"重复注册"写第二条 `update_pk`**：13:38 那次重启注册完全成功
（客户端收到了 `RegisterPkResponse::OK`，这是最硬的证据），但服务端因为 id / uuid / pk
与上一次**完全相同**，`update_pk` 判定"无变化"直接返回、不写日志。
**所以"服务端日志没新增"≠"没注册上"** —— 判据要落在客户端是否收到 OK 上。
（这条同时修正了本文档早前"末行时间 = 最后新注册时刻"的读法：它其实是
"最后一次**注册信息发生变化**的时刻"。）

### 仍未实现（如实标注）

* 会话建立（`PunchHole` / `RequestRelay`）、画面传输、局域网发现 ——
  核心侧对这几类请求会打 `log_not_implemented` 并返回 `E_NOT_IMPLEMENTED(5)`。
  **不沉默**是刻意的：这条日志能把"连不上"与"有人正在尝试连我"立刻区分开。

---

## 9. 真机才暴露的两个集成缺口（已修，宿主机探针测不到）

宿主机探针只验证"**核心**能不能注册"，它是**主动调用**注册的。
而真机跑的是完整 App —— **谁在什么时候调用核心**，只有真机能验。
这两个缺口都出在这个缝里，各自都会让"功能明明是好的"但用户看不到结果。

### 9.1 核心不推事件，状态只能"拉"

NAPI 早就提供了 `on(event, cb)`（ThreadSafeFunction）与 `emit(event, payload)`，
`CoreBridgeImpl.onSvcStatus` 也规规矩矩订阅了 `CoreEvent.SVC_STATUS` ——
**但核心的 `publish()` 只写内部 `svc_state`，从不 emit**（Rust → ArkTS 的事件通道
属 M4-B 范围）。于是那个事件**永远不会被触发**。

后果（真机实测）：核心已经打出 `注册成功`，首页徽标却停在
`startService()` 推的 **「注册中」**，永不刷新 —— 用户会以为没连上。

**修法**：`CoreBridgeImpl.onSvcStatus` 里补一个 1 s 轮询 `core.svcStatus()`，
状态指纹（state|lastRegAt|err|myId）不变就不回调，避免每秒刷 UI。
这本来就是本文档第 3 节既定的观察方式（"注册进度与结果只能通过 `rdlink_svc_state`
观察"），只是此前**没有常驻实现**。

### 9.2 启动时机：`aboutToAppear` 早于核心初始化，且没有重试

`Index.aboutToAppear()` → `ensureService()` → `session().startService()`，
而 `startService` 开头就是 `ensureReady()`，核心没就绪就**直接抛错**。

真机时间线（同一毫秒级）：

```
13:26:30.849  页面 aboutToAppear 跑起来（refreshMyId 打了"核心未就绪"）
13:26:30.999  核心才初始化完
```

`ensureService` 的 catch 只把状态置为 FAILED，**没有任何重试**。
结果：**装完打开永远不会注册**，必须手动进「服务器配置」页点一次「探测连通性」
（`probeServer()` 里才有 `if (state === IDLE) startService()`）—— 这不是用户能猜到的。

**修法**：`SessionServiceImpl.init()` 在"应用默认配置"之后自动 `startService()`。
那里是**唯一能保证核心已就绪**的位置（`this.ready = true` 之后）。
失败只记 warn：网络不通不该让核心初始化判失败，后台循环自己会退避重试。

修复后复测（force-stop → 重启，全程无手动操作）：

```
13:38:18.787  服务器配置已写入（ID 服务器=39.170.25.165:21116）
13:38:18.800  信令注册后台任务已启动
13:38:18.826  注册成功（keep_alive=60000ms）
```

---

## 10. 机器 UID 缺失导致 uuid == pk（上游行为，记录备查）

真机日志里一直有这条：

```
E [hbb_common] Failed to get machine uid: No such file or directory (os error 2)
```

**不是我们的问题，也不必修**。`hbb_common/src/lib.rs:377` 的 `get_uuid()` 在
`machine_uid::get()` 失败后**直接 `Config::get_key_pair().1`（公钥）兜底** ——
鸿蒙没有 `/etc/machine-id` 这类文件，所以走了这条路。

证据：`hbbs.log` 里鸿蒙设备的 `uuid` 与 `pk` 两列**完全相同**（都是 32 字节二进制），
而 PC 桌面端是正常的 UUID 字符串 `b4536c08-e582-4060-bfa8-9de07d4340bc`。

影响评估：
* pk 存在配置文件里、是稳定的 ⇒ uuid 也随之稳定 ⇒ **不会触发 `UUID_MISMATCH`**。
* 唯一的隐患：若同一台设备换了配置目录（换了 keypair），uuid 会一起变；
  但那时 ID 也是新的，仍然自洽。
* 结论：**可接受**，记录在此是为了下次再看到这条 error 不浪费时间排查。

