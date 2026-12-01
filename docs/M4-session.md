# M4-B · 会话建立（信令平面：打洞协商 / 中继申请）

> 配套代码：`libs/rustdesk_core/src/session.rs`（约 790 行，10 个单测）
> 探针：`libs/rustdesk_core/examples/punch_probe.rs` + `scripts/probe-punch.sh`
> 上一篇：`M4-signaling.md`（M4-A 信令注册）

---

## 0. 这一里程碑做了什么、没做什么

**做了**：把"我要连某台设备"这件事在**信令平面**上走通 ——
打洞协商（`PunchHoleRequest`）、中继申请（`RequestRelay`）、中继连接（`connect_relay`），
以及它们全部已知失败的 7 个 token；并在宿主机上用一个"假对端 + 真实 hbbs"做了**双向验证**。

**没做（如实标注）**：拿到对端地址之后的 **P2P 握手** ——
用 `signed_id_pk` 验对端身份、发 `LoginRequest`、协商画面参数。那是 M4-C。
因此 `rdlink_connect()` **仍是占位**，返回空串 + `session_not_implemented`。
"打洞成功"只说明我们知道对端在哪，还不足以建立可用会话。

---

## 1. ⚠️ 通道结论：**打洞走 TCP，注册走 UDP** —— 且不能互相类推

M4-A 的结论是"注册只能走 UDP"。**顺手把打洞也做成 UDP 就错了**。
这两条通道在 hbbs 里是完全独立的处理分支，"哪条能注册"推不出"哪条能打洞"。

### 1.1 源码证据（`rustdesk-server/src/rendezvous_server.rs::handle_udp`）

```rust
Some(rendezvous_message::Union::PunchHoleRequest(ph)) => {
    // UDP PunchHoleRequest is intentionally unsupported.
    // The supported client path sends PunchHoleRequest over TCP/WS.
}
```

`PunchHoleSent` 与 `LocalAddr` 在 UDP 上同样被**故意忽略** —— 注释写明是
**防 UDP 反射放大攻击**。所以打洞协商整条链路只有 TCP 一条路。

### 1.2 实测吻合

同一份 70 字节的 `PunchHoleRequest`：

| 通道 | 结果 |
|---|---|
| TCP 21116 | **34 ms 收到响应** |
| UDP 21116 | 6 秒无响应（含"先注册再发"的正确顺序） |

### 1.3 通道对照表（照这张表写代码）

| 报文 | 通道 | 备注 |
|---|---|---|
| `RegisterPk` | **UDP 21116** | 在 TCP 上会回 `NOT_SUPPORT` |
| `RegisterPeer`（心跳） | **UDP 21116** | 见 §5，这条才是"在线"的凭证 |
| `PunchHoleRequest` | **TCP 21116** | UDP 分支是空的 |
| `PunchHoleSent` / `LocalAddr` | **TCP 21116** | UDP 上被故意忽略 |
| `RequestRelay` | **TCP 21117** | 中继服务器 hbbr |

---

## 2. ⚠️ hbbs 的分帧不是 varint，是 `BytesCodec`

手写报文时最容易在这里静默出错：既不报错，也不回包，看起来像"服务端不理我"。

规则（`hbb_common/src/bytes_codec.rs`）：

- 首字节**低 2 位 = 标头字节数 - 1**；
- 长度 = 拼出的字节序整数 **>> 2**；
- 标头 1 / 2 / 3 / 4 字节，小端。

实例：**70 字节载荷 → 2 字节标头 `19 01`**。

`session.rs` 不自己分帧 —— 走 `hbb_common::tcp::Stream::send`（`tcp.rs:153-175`，
语义 = 可选加密 + `BytesCodec` 分帧）。只有探针里的 Python 前置验证需要手写。

---

## 3. ⚠️ 成功路径是**非对称**的（决定了 API 只能长这样）

```text
A ──PunchHoleRequest(TCP)──▶ hbbs
                              └──PunchHole / FetchLocalAddr(UDP)──▶ B
A ◀──（什么都不回）───         B ──PunchHoleSent / LocalAddr(TCP)──▶ hbbs
                                                                    └──PunchHoleResponse(TCP)──▶ A
```

`handle_tcp_punch_hole_request` 的分流：`to_addr = Some`（对端在线）时，
把请求**转发给 B**，**对 A 一个包都不回**；只有失败
（ID 不存在 / 离线 / Key 不符）才在 A 的 TCP 连接上立刻回 `PunchHoleResponse{failure}`。

**由此产生两条硬约束**：

1. A 必须**保持这条 TCP 连接打开**并继续等待 —— 服务端按 A 的 TCP 源地址把它存进
   `tcp_punch`，换连接会让源地址变、表项对不上。`session.rs` 的整段协商因此
   共用同一条连接（代码里有注释说明）。
2. A 必须允许"没有响应"这一结果 —— 它**不是**错误。

也正因为非对称，"对端在线但没人应答"和"打洞成功"在没有 B 的情况下**表现完全一样**
（都是超时）。**只用发起方单边测，永远测不出成功路径**，只能测出"失败得对不对"。
这就是假对端的立项依据（PRD §4.6：关键链路具备可注入的模拟层，支持无真机回归）。

---

## 4. ⚠️ 两个极易看反的点

### 4.1 `PunchHoleResponse.socket_addr` 是 **B 的地址**，不是 B 报文里那个

B 报文（`PunchHoleSent` / `LocalAddr`）里的 `socket_addr` 只是**"回指 A"的路由信息**
—— hbbs 拿它 `AddrMangle::decode` 出 `addr_a`，再去 `tcp_punch` 表里找回 A 那条等待中的 TCP 连接。

A 最终收到的地址由 hbbs 自己算：

| 分支 | A 收到的地址来自 |
|---|---|
| `PunchHoleSent`（跨网段） | **B 的 TCP 源地址**（hbbs 实测得到） |
| `LocalAddr`（同内网） | **B 上报的 `local_addr`** + `set_is_local(true)` |

把两者混起来会得到一个"能解出地址、但连过去是错的"结果。两者都是 `AddrMangle` 编码
（**带时间混淆，不是裸 IP:port**），一律走 `hbb_common::AddrMangle::decode`，别自己拆字节。

### 4.2 `ID_NOT_EXIST = 0` 是 proto3 默认值 → **序列化时被省略**

于是"目标 ID 不存在"在线上表现为**一个完全空的 `PunchHoleResponse`**（实测 34 ms 收到 2 字节报文）。

判据必须是 **`socket_addr.is_empty()`**（与桌面端 `client.rs` 一致），
不能只看 `failure` 字段 —— 只看 `failure` 会把它误判成"成功"，然后在
`AddrMangle::decode(&[])` 上出错。`session.rs` 有专门的单测钉住这一点
（`empty_response_means_id_not_exist_not_success`）。

---

## 5. ⚠️ 本里程碑最反直觉的发现：`RegisterPk` 回 **OK ≠ 在线**

这条是 M4-B2 调试时踩出来的，值一整节。

### 5.1 现象

假对端打印 `PEER_READY`（它收到了 `RegisterPkResponse{OK}`）之后 **4 秒**，
A 的打洞请求就被拒绝成 `session_peer_offline`。服务端日志里"心跳超时 30 秒"的措辞
很容易让人以为是掉线 —— 但**它从来就没在线过**。

### 5.2 因果链（源码行号，`rustdesk-server`）

hbbs 判定在线只看 `Peer::last_reg_time` 一个时间戳（`src/peer.rs:34`），
而刷新它的路径**只有两条**：

| 触发 | 位置 | 条件 |
|---|---|---|
| `RegisterPk` | `PeerMap::update_pk`，`peer.rs:108` | **仅当 `changed == true` 才调用** |
| `RegisterPeer` | `update_addr`，`rz.rs:610` `old.last_reg_time = Instant::now()` | `pk 非空 && IP 未变` |

其中：

```rust
// rz.rs:445   —— changed 才更新
if changed { self.pm.update_pk(id, peer, addr, rk.uuid, rk.pk, ip).await; }

// rz.rs:398   —— changed 的定义
let ip_changed = peer.info.ip != ip;
( peer.uuid != rk.uuid || peer.pk != rk.pk || ip_changed, ip_changed )
```

`Peer::default()` 给的初始值就是**过期**（`peer.rs:48` `last_reg_time: get_expired_time()`）。

于是：

> **同一台机器 + 同一个配置目录重复注册 ⇒ uuid / pk / IP 三项全不变
> ⇒ `changed = false` ⇒ `update_pk` 根本不执行 ⇒ 时间戳还是上一轮留下的旧值
> ⇒ `elapsed >= REG_TIMEOUT`（`rz.rs:731`）⇒ 打洞请求一律被回 `OFFLINE`。**

**真正把设备"点亮"的是 UDP `RegisterPeer`，不是注册本身。**

### 5.3 对我们的约束

- 核心侧 **M4-A 本来就做对了**：`signaling.rs` 的 `udp_send_register_peer()`
  每 `REG_INTERVAL`（15 s）发一次 `RegisterPeer`，并用
  `RegisterPeerResponse.request_pk == false` 作为"在线"的判据。
- 但**纪律要上升为规则**：任何地方都不许把"注册成功"当作"在线"。
  `RegisterPeerResponse{request_pk: false}` 才是唯一凭证；
  `request_pk == true` 意味着服务端**没有**刷新时间戳（它认为手上没有你的 pk，或 IP 变了）。
- 探针原先只等 `RegisterPkResponse` 就宣布就绪，属于**测试替身与真实客户端不等价**
  （替身比真实"更宽松"）。修法是先补发 `RegisterPeer`、等回执，再由 10 秒内
  "两个回执都到"作为闸门。

---

## 6. `same_intranet`：单机跑**必然**走同内网分支

```rust
same_intranet = !ws && (peer_is_lan && is_lan || a.ip() == b.ip())
```

同内网 → 发 `FetchLocalAddr`（B 回 `LocalAddr`）；跨网段 → 发 `PunchHole`（B 回 `PunchHoleSent`）。

在**同一台机器**上跑 A/B 两个角色时，两者经同一条出口（NAT 回环）到 hbbs，
服务端看到的源 IP 相同 ⇒ **必然走同内网分支**。这不是探针的 bug，是定义的必然结果
（实测首跑 B 连收 4 次 `FetchLocalAddr`，而当时 B 只实现了 `PunchHole`，于是表现成"无人应答"）。

**推论**：想覆盖跨网段分支，需要**两个不同的出口**（真机 / 另一台机器），
不在宿主机通路的职责内。因此假对端**两条分支都要实现**，
而 `probe-punch.sh` 的取证判据**同时接受两种消息名**并打印实际命中的分支。

---

## 7. 实现清单（`session.rs`）

| 项 | 值 / 说明 |
|---|---|
| 重试阶梯 | `[3_000, 6_000, 9_000]` ms，逐值对应桌面端 `for i in 1..=3` 的 `i*3000` |
| `PunchOutcome` | `peer_addr` / `signed_id_pk` / `relay_server` / `is_local` / `is_udp` / `nat_type`；`relay_forced()` 只认 `SYMMETRIC` |
| `punch_hole()` | 整段协商共用一条 TCP；三次重试；**失败响应立刻返回、不重试** |
| `request_relay()` | **不填 `licence_key`**（与桌面端一致），重试 3 次 |
| `connect_relay()` | **要填 `licence_key`**（与 `request_relay` 相反）；返回的 `Stream` 还没和对端对接 |
| `licence_key` | 配置 `key` → 内嵌 `RS_PUB_KEY` 兜底；**空串也会被判鉴权失败** |
| `udp_port` | 填 `0`（表示走 TCP 打洞） |

**与桌面端一处有意差异**：桌面端会**并发**跑两遍打洞（带 UDP 的那遍 + 不带的那遍），
本模块只跑不带 UDP 的那遍 —— 实测 UDP 分支在 hbbs 上是空的（§1），跑它是纯噪声。

---

## 8. 契约同步（7 个 token）

失败原因做细是刻意的：**"一直没响应"和"被明确拒绝"是两条不同的路径**
（前者要重试，后者要去改配置）。

| token | 含义 | 用户下一步 |
|---|---|---|
| `session_id_not_exist` | 对端 ID 不存在 | 核对 ID |
| `session_peer_offline` | 对端无心跳，判定离线 | 让对方先上线 |
| `session_key_mismatch` | 本机 Key 与服务端不一致 | 核对两端 Key |
| `session_key_overuse` | 该 Key 授权设备数超限 | 换 Key / 联系运维 |
| `session_punch_failed` | 打洞尝试用尽仍未拿到地址 | 走中继 |
| `session_relay_refused` | 对端或中继拒绝（含拒绝原因文本） | 确认对方允许被控制 |
| `session_relay_failed` | 中继退路本身不可用 | 检查中继地址与端口 |

落点（三处必须同步，前两处有机器检查）：

1. `core/include/rustdesk_core.h` 的「`rdlink_svc_last_error()` 的取值」小节；
2. `entry/src/main/ets/common/ServiceErr.ets` 的 `svcErrText` switch；
3. `scripts/logic-test/cases.ts` 的 `KNOWN_TOKENS` + 指向性断言。

检查：`node scripts/check-svc-tokens.js`（头文件 ↔ ArkTS 双向 + 重复检测）；
逻辑断言：`node scripts/verify.js` —— **200 项**（其中新增 7 token × 3 类断言：
已翻译 / 指向具体动作 / **不得暗示"自动重连"**，因为会话建立失败不会自愈）。

---

## 9. 验证：宿主机双向取证（2026-09-24 ✅ PASS）

```bash
bash scripts/probe-punch.sh
```

判据**必须两侧对上**（只信 A 说"我拿到地址了"不够 —— 它可能只是本地状态机自嗨）：

| 判据 | 结果 |
|---|---|
| A 侧 `✓ 用例 2 通过`（拿到 `peer_addr` + 非空 `signed_id_pk` + `relay_server`） | ✓ |
| B 侧确实收到 hbbs 转发的请求 | ✓ `FetchLocalAddr`（同内网分支，单机预期） |
| B 侧已回应答 | ✓ |
| B 侧心跳已被 hbbs 确认（`RegisterPeer` 回执） | ✓ |

实测三个用例：

- 用例 1（ID 不存在）→ `session_id_not_exist`，34 ms 返回；
- 用例 2（正常打洞）→ `peer_addr=192.168.124.5:584xx`、`relay=39.170.25.165:21117`、
  `is_local=true`、`signed_pk=109 B`；
- 用例 3（强制中继）→ 也拿到响应（`nat=UNKNOWN_NAT`）。

核心侧单测：`cargo test -p librustdesk_core --lib` → **17/17**。
离线校验：`node scripts/verify.js` → **200 项断言全过**。
ArkTS：`check arkts` → **No errors found in 46 file(s)**。

### 9.1 探针的安全性闸门（**必须保留**）

`hbb_common` 的本机 ID 来自 **machine-uid（机器级指纹），与配置目录无关**。
在全新临时目录里 `Config::get_id()` 生成出来的就是**本机真实 RustDesk 的 ID**，
`get_uuid()` 同样取自 machine-uid ⇒ **uuid 也相同**。

hbbs 校验"注册者是不是这个 ID 的合法主人"分两层：第一层看 uuid（相同 ⇒ 通过），
第二层看"ip 与 pk 是否**同时**不同"。一旦探针与真机走同一出口 IP，第二层也通过 ——
**探针的 `RegisterPk` 会顶掉真机在该 ID 下的公钥**。

2026-09-24 首跑实测：探针注册被服务端以 `WARN Peer 306503597 ip/pk mismatch` 拒绝，
真机记录完好。**挡住它的是"出口 IP 恰好不同"这个偶然条件，不是设计。**
所以闸门有两个，缺一不可：① `Config::set_id()` 换成 `9000000xx` 探针号段；
② **硬断言核心真的采纳了**（否则"ID 没设进去"会一路静默，以 `uuid_mismatch`
或不明的网络错误收场 —— 而那时已经动过真机的数据了）。

### 9.2 ⚠️ 删掉了一个会骗人的判据

脚本原先在 ④ 节统计 `hbbs.log` 里该 ID 的 `update_pk` 条数，作为"注册到了服务端"的证据。
按 §5 的结论：**重复注册时 `update_pk` 根本不会被调用**，grep 命中的是**上一轮的历史行**。
"看到 1 条"反而会让人以为本次注册成功 —— **用历史残留冒充当前证据，比没有判据更糟**。
现已改为服务端在线性检查（`sc query RustDeskHbbs`），并注明心跳路径在服务端是
`log::trace!`（188 只输出 INFO+），**没有服务端日志可用**，
判据只能落在"两侧对照"上。

### 9.3 假对端的保真度边界

B 只实现到"应答 hbbs 的打洞请求"（`PunchHoleSent` / `LocalAddr` 两种）：
它**会**让 hbbs 给 A 补发响应（正是被测的那段），但**不会**去连 A、也不做传输层握手。

B 上报的 `local_addr` 是"它到 ID 服务器那条 TCP 连接的本机端点"
（照抄真实客户端 `src/rendezvous_mediator.rs:629` 的算法，位对位一致），
实测是个**临时端口、没人监听** —— 不要把它当成"对端一定能连上的地址"。
真实客户端随后会拿这条 socket 去 `accept_connection(...)`，那属于 P2P 建连阶段，
**留到 M4-C 查**。

---

## 10. 验收状态

### 已通过（宿主机，无需真机）

- [x] `cargo check -p librustdesk_core --all-targets` 0 error / 0 warning
- [x] `cargo test -p librustdesk_core --lib` 17/17（M4-C 追加后为 31/31）
- [x] `bash scripts/probe-punch.sh` 双向取证 PASS（连跑 3 次稳定）
- [x] `node scripts/verify.js` 200 项断言全过
- [x] `node scripts/check-svc-tokens.js` 两端一致（25 个 token）
- [x] `check arkts` No errors found in 46 file(s)

### 真机 / 真实对端验证（2026-09-24 补做）

原编号「未做」的三条，两条已补齐 —— 但**补的方式与原计划不同，值得写清楚**：

- [x] **跨网段分支（`PunchHole`）** —— 见下方「为什么不用手机也能验跨网段」。
- [x] **真实 B 实现应答** —— 用本机 RustDesk 桌面端（ID `306503597`）当 B，探针 A 在
      **1 秒内**拿到响应：`peer_addr=192.168.124.5:52220`、`is_local=false`、
      `nat=ASYMMETRIC`、`signed_pk=109B`。这比假对端强一档：假对端是"我以为 B 会这么做"，
      真桌面端是"B 真的这么做"（与 M4-C 的 `sealed_key_opens_with_official_decoder` 同一思路）。
- [x] **手机侧收到 hbbs 转发的 `PunchHole`**（真机 hilog，domain `0xD0D1`）：6 条日志的时间戳
      与探针三轮重试（3s/6s/9s × 2 个用例）**逐条吻合**。这一条同时证明 hbbs 经 **UDP** 向
      **移动网络**对端投递打洞请求的通路成立。
- [ ] `is_udp` / `nat_type` 的真实取值仍欠 —— 探针 `udp_port=0`（本端不发 UDP），
      所以 `is_udp` 恒 `false`；要覆盖它得先实现 UDP 打洞。

#### 为什么不用手机也能验跨网段

`same_intranet` 判的是**服务端看到的两个源地址**，不是两端的物理位置：

```rust
let same_intranet = !ws && (peer_is_lan && is_lan || a.ip() == b.ip());
```

于是同一台机器上的两个角色，结果取决于**各自用什么入口连 hbbs**：

| 角色 | 连 hbbs 用的地址 | hbbs 看到的源 IP | 结果 |
|---|---|---|---|
| 我们的探针 A | 公网 `39.170.25.165:21116` | `39.170.25.165`（NAT 改写） | — |
| 假对端 B | 公网 | `39.170.25.165` | `a.ip()==b.ip()` ⇒ **同内网** ⇒ `FetchLocalAddr` |
| 真桌面端 B | 内网 `192.168.124.188:21116` | `192.168.124.5` | IP 不同 ⇒ **跨网段** ⇒ `PunchHole` |

hbbs.log 里有直接证据：

```
[2026-09-19 14:52:03] update_pk 306503597 [::ffff:192.168.124.5]:51794 ...   ← 桌面端走内网入口
[2026-09-24 14:22:03] WARN Peer 306503597 ip/pk mismatch: ::ffff:39.170.25.165 vs ::ffff:192.168.124.5
                                                                              ↑ 探针首跑被拒那次
```

`is_local` 的语义也由此钉死：`set_is_local(true)` 在整份 hbbs 源码里**只出现一次**
（`handle_local_addr`，即同内网分支）⇒ `is_local=false` 确凿等于"走的是 `PunchHole` 分支"。

#### ⚠️ 一个被我搞错的方向（如实记下）

我一度把「探针 A → 手机」当作 M4-B 的真机验证 —— **方向错了**。RDLink 手机端**只做控制端、
不做受控端**（M3 的能力裁剪正基于这一点：被控端要 `scrap`/`enigo`/`clipboard` 一整套，
本项目刻意不引入），所以手机收到 `PunchHole` 时走的是"不应答"分支。**这不是缺口，是角色边界。**

正确的真机形态是 **手机 A → PC B**，而 PC 的 B 是**真正的 RustDesk 桌面端**，不是我们的 App。
这条路径的前提是手机能发起连接（`rdlink_connect` 落地 + 填 Key），属 M4-C 之后。

真机那 6 条 `PunchHole` 日志还暴露了一处**会骗人的日志**：原文案写"会话子系统属 M4-B，
本次忽略"，而 M4-B 早已收官 —— 它会让排障的人误判成"M4-B 还没做"。已改为
"本端不做受控端、不应答，这是角色边界而非故障"（`PITFALLS.md` 第 38 条）。

### 仍被阻塞的下游

`rdlink_connect()` 仍是占位：**信令面已就绪，缺的是 P2P 握手（M4-C）**。
在此之前调用返回空串 + `session_not_implemented` —— 这是**如实失败**，不是静默。
