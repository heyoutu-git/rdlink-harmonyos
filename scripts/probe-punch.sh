#!/usr/bin/env bash
# 会话建立（M4-B）打洞协商的**宿主机**端到端验证 —— 不需要鸿蒙真机，也不需要第二台设备。
#
# # 为什么能在宿主机验、以及为什么必须起两个进程
#
# 打洞的成功路径是**非对称**的：hbbs 收到 A 的 PunchHoleRequest 后不会立刻回包，
# 而是把 PunchHole 用 UDP 转给 B，**等 B 回连并补齐 PunchHoleSent**，才把响应补发给 A。
# 所以"只跑一个 A"永远只能测到失败路径（超时），测不出成功。
#
# 本脚本跑两个进程（各自的配置目录 ⇒ 各自的真实 ID 与密钥对）：
#   · peer   —— 假对端 B：UDP 注册一个真实 ID，收到 PunchHole 就回连 hbbs 发 PunchHoleSent
#   · caller —— 发起方 A：跑三个用例（ID 不存在 / 正常打洞 / 强制中继）
#
# 这正是 PRD §4.6 要求的"关键链路具备可注入的模拟层，支持无真机回归"。
#
# # 双向取证（与 M4-A 的判据同构）
#
# 只信 A 说"我拿到地址了"不够 —— 它可能只是本地状态机自嗨。所以同时要求 B 侧日志里
# 出现"收到 hbbs 转发的请求"：那条消息是 **hbbs 生成的**（B 只是接收方），A 拿到的地址
# 又是 hbbs 自己算出来的。两边都对上，才说明整条 hbbs 链路真的走通了。
#
# ⚠️ 与 M4-A 不同，这里**没有服务端日志可查**：hbbs 打印 "Punch hole ... request from ..."
#    用的是 `log::debug!`，而 188 上的 hbbs 只输出 INFO 及以上。所以判据落在
#    "A 的响应 + B 的收包"这两侧，而不是 hbbs.log。
#
# # ⚠️ 本脚本在单机上跑，必然走"同内网"分支
#
# hbbs 按 `same_intranet = a.ip() == b.ip()` 分流：跨网段发 `PunchHole`（B 回
# `PunchHoleSent`），同内网发 `FetchLocalAddr`（B 回 `LocalAddr`）。A 和 B 跑在同一台
# 机器上、经同一条出口（NAT 回环）到 hbbs，服务端看到的源 IP 相同 ⇒ **必然是同内网分支**。
# 所以 B 侧取证接受两种消息名中的任意一种，并把实际命中的分支打印出来。
# 想覆盖跨网段分支需要两个不同的出口（真机 / 另一台机器），不在本脚本职责内。
#
# 用法：
#   bash scripts/probe-punch.sh                # 完整跑（peer + caller）
#   bash scripts/probe-punch.sh --keep-peer    # 跑完不杀 peer（便于手工复测 caller）
#   bash scripts/probe-punch.sh --wait-ms 90000
#
# 环境变量沿用探针约定：RDLINK_PROBE_KEY / _SERVER / _RELAY；取 Key 的逻辑与
# probe-signaling.sh **共用同一份实现**（scripts/probe-key.sh）。
# 另有 RDLINK_PROBE_SSH_HOST（可选，如 `ge@<188 内网地址>`）：给出后 ④ 节会去确认
# hbbs 服务状态；不给就跳过该节（它**不是**判据，判据只有 ③）。
#
# ⚠️ **不要在调用方的 shell 里 export `RDLINK_PROBE_PEER_ID`**：该变量在探针里是
#    **双语义**的（peer 角色=自己的 ID，caller 角色=打洞目标），export 之后会被 peer
#    角色继承成身份 ⇒ 探针去抢那个 ID 的主权。本脚本已显式钉死 peer 的 ID
#    （`RDLINK_PROBE_FAKE_PEER_ID`，默认 `900000002`），但继承了别的探针变量同样没好处。
#    若确实要换假对端的 ID，用 `RDLINK_PROBE_FAKE_PEER_ID=9000000xx`（必须落在探针号段）。

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
RDLINK_RUSTDESK_SRC="${RDLINK_RUSTDESK_SRC:-E:/dev-tools/src/rustdesk}"

SERVER="${RDLINK_PROBE_SERVER:-39.170.25.165:21116}"
RELAY="${RDLINK_PROBE_RELAY:-39.170.25.165:21117}"
WAIT_MS="${RDLINK_PROBE_PEER_WAIT_MS:-60000}"
KEEP_PEER=0

while [ $# -gt 0 ]; do
    case "$1" in
        --keep-peer) KEEP_PEER=1; shift ;;
        --wait-ms) WAIT_MS="$2"; shift 2 ;;
        -h|--help) sed -n '2,30p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *) echo "未知参数：$1" >&2; exit 2 ;;
    esac
done

LOG_DIR="$PROJECT_ROOT/.cache"
mkdir -p "$LOG_DIR"
PEER_LOG="$LOG_DIR/probe-punch-peer.log"
CALLER_LOG="$LOG_DIR/probe-punch-caller.log"

echo "════════ 会话建立宿主机验证（M4-B · 打洞协商）════════"

if [ ! -e "$RDLINK_RUSTDESK_SRC/Cargo.toml" ]; then
    echo "  ✗ 找不到 RustDesk 源码树，请设置 RDLINK_RUSTDESK_SRC" >&2
    exit 1
fi

# shellcheck source=host-env.sh
source "$SCRIPT_DIR/host-env.sh" || { echo "  ✗ 宿主环境初始化失败" >&2; exit 1; }
# shellcheck source=probe-key.sh
source "$SCRIPT_DIR/probe-key.sh"

KEY="$(read_key)" || exit 1
echo "  · 服务器: $SERVER（中继 $RELAY）"
echo "  · 通道  : 打洞请求走 TCP（hbbs 在 UDP 上**故意忽略** PunchHoleRequest，见 session.rs 文件头）"
echo "  · Key   : ${KEY:0:4}…（${#KEY} 字符）"

export PATH="$CARGO_HOME/bin:$PATH"
export RDLINK_PROBE_KEY="$KEY"
export RDLINK_PROBE_SERVER="$SERVER"
export RDLINK_PROBE_RELAY="$RELAY"
export RDLINK_PROBE_PEER_WAIT_MS="$WAIT_MS"
export RUST_LOG="${RUST_LOG:-info}"

cd "$RDLINK_RUSTDESK_SRC"

# ── 先编译一次：把"编译失败"与"协议不对"两类问题分开，否则很容易把前者当成后者 ──
echo "──────── ⓪ 编译探针 ────────"
if ! cargo build -p librustdesk_core --example punch_probe 2>&1 | tail -5; then
    echo "  ✗ 探针编译失败" >&2
    exit 1
fi

PEER_PID=""
cleanup() {
    if [ -n "$PEER_PID" ] && kill -0 "$PEER_PID" 2>/dev/null; then
        kill "$PEER_PID" 2>/dev/null || true
        wait "$PEER_PID" 2>/dev/null || true
    fi
}
trap cleanup EXIT

echo "──────── ① 起假对端 B（后台）────────"
# 让假对端活过全部三个用例：否则 B 应答完用例 2 就退出，用例 3 的请求会转给一个已死进程，
# A 只能在 3s+6s+9s 的重试阶梯上白等 18 秒（结果仍算"合规无响应"，纯粹是浪费时间）。
#
# ⚠️ `RDLINK_PROBE_PEER_ID` **必须在这里显式钉死**（2026-09-24 实测踩过）。
#    该变量在探针里是**双语义**的：peer 角色拿它当"自己的 ID"，caller 角色拿它当
#    "打洞目标"。而 ② 段给 caller 传的正是它 —— 于是"调用方 shell 里 export 了目标 ID"
#    会被 peer 角色**静默继承**成自己的身份。实测：`export RDLINK_PROBE_PEER_ID=<真手机 ID>`
#    后跑本脚本，peer 侧日志是 `角色=peer 本机ID=<真手机 ID>`，接着 hbbs 回 `UUID_MISMATCH`。
#    那个失败**没有任何本地提示**，看名字还像"密钥对坏了"。
#    （探针侧现在也有号段闸门兜底，但那属于第二道防线；这里是第一道：不给它继承的机会。）
RDLINK_PROBE_ROLE=peer RDLINK_PROBE_PEER_ANSWER=3 \
    RDLINK_PROBE_PEER_ID="${RDLINK_PROBE_FAKE_PEER_ID:-900000002}" \
    cargo run -q -p librustdesk_core --example punch_probe >"$PEER_LOG" 2>&1 &
PEER_PID=$!

# 等 PEER_READY：**必须等到**，否则 caller 可能在 peer 还没进 hbbs 的 PeerMap 时
# 就发起打洞，拿到 OFFLINE 并把它误判成"实现错了"。
PEER_ID=""
for _ in $(seq 1 60); do
    if ! kill -0 "$PEER_PID" 2>/dev/null; then
        echo "  ✗ 假对端提前退出，日志尾部：" >&2
        tail -20 "$PEER_LOG" >&2
        exit 1
    fi
    if grep -q "PEER_READY" "$PEER_LOG" 2>/dev/null; then
        PEER_ID="$(grep -m1 "PEER_READY" "$PEER_LOG" | sed -E 's/.*PEER_READY id=([^（(]*).*/\1/' | tr -d '[:space:]')"
        break
    fi
    sleep 1
done
if [ -z "$PEER_ID" ]; then
    echo "  ✗ 30 秒内假对端未就绪，日志尾部：" >&2
    tail -20 "$PEER_LOG" >&2
    exit 1
fi
echo "  · 假对端 ID = $PEER_ID（已注册，正在等 PunchHole）"

echo "──────── ② 跑发起方 A（三个用例）────────"
set +e
RDLINK_PROBE_ROLE=caller RDLINK_PROBE_PEER_ID="$PEER_ID" \
    cargo run -q -p librustdesk_core --example punch_probe 2>&1 | tee "$CALLER_LOG"
CALLER_RC="${PIPESTATUS[0]}"
set -e

echo "──────── ③ 双向取证 ────────"
A_OK=0
B_OK=0
B_ANS=0
BRANCH="（B 侧没收到任何请求）"
grep -q "✓ 用例 2 通过" "$CALLER_LOG" && A_OK=1
if grep -q "FetchLocalAddr（同内网分支）" "$PEER_LOG"; then
    B_OK=1
    BRANCH="FetchLocalAddr（同内网分支，单机场景的预期结果）"
elif grep -q "PunchHole（跨网段分支）" "$PEER_LOG"; then
    B_OK=1
    BRANCH="PunchHole（跨网段分支）"
fi
grep -q "peer 已应答" "$PEER_LOG" && B_ANS=1

HB_OK=0
grep -q "心跳已被 hbbs 确认" "$PEER_LOG" && HB_OK=1

echo "  · A 侧拿到对端地址          : $([ "$A_OK" = 1 ] && echo '✓' || echo '✗')"
echo "  · B 侧收到 hbbs 转发的请求  : $([ "$B_OK" = 1 ] && echo "✓ $BRANCH" || echo "✗ $BRANCH")"
echo "  · B 侧已回应答              : $([ "$B_ANS" = 1 ] && echo '✓' || echo '✗')"
# 这一条**不是**可选的：没有它，B 在 hbbs 眼里从来就没在线过，
# 用例 2 会以 `session_peer_offline` 失败（实测踩过，见探针里注册段的注释）。
echo "  · B 侧心跳已被 hbbs 确认   : $([ "$HB_OK" = 1 ] && echo '✓' || echo '✗（在线性未建立）')"
echo "  · 假对端日志: $PEER_LOG"
echo "  · 发起方日志: $CALLER_LOG"

echo "──────── ④ 服务端（可选，需要能 ssh 到 188）────────"
# ⚠️ 这里**特意不查 hbbs.log 里的 update_pk** —— 实测发现那个判据会骗人：
#    `RegisterPk` 只在 `changed == true`（uuid/pk/IP 三者有变化）时才调用 `update_pk`
#    （rz.rs:445），而同一台机器重复跑探针时三项全不变 ⇒ **本轮根本不会写这条日志**。
#    此时 grep 命中的是**上一轮留下的历史行**，"看到 1 条"反而会让人以为"本次注册成功"。
#    用历史残留冒充当前证据的判据，比没有判据更糟，必须去掉。
#
# 心跳路径在服务端同样没有日志可用：`RegisterPeer` 只走 `log::trace!`，188 上输出 INFO+。
# 所以本脚本的判据只有 ③ 的"两侧对照"，这一节退化为服务端在线性检查。
#
# ⚠️ ssh 目标**故意走环境变量、不给默认值**：`scan-secrets.js` 把内网 IP 字面量定为
#    HIGH（提交门禁），而 188 的内网地址本来就该只出现在部署脚本里。不给默认值 ⇒
#    本文件不带任何内网 IP 字面量，检查要么由调用方显式给出、要么明确跳过（不静默）。
#    用法：RDLINK_PROBE_SSH_HOST=ge@<188 内网地址> bash scripts/probe-punch.sh
SSH_HOST="${RDLINK_PROBE_SSH_HOST:-}"
if [ -n "$SSH_HOST" ] && command -v ssh >/dev/null 2>&1 && [ "${RDLINK_PROBE_SKIP_SERVER:-0}" != "1" ]; then
    set +e
    SVC="$(ssh -o ConnectTimeout=8 -o BatchMode=yes "$SSH_HOST" \
        "sc query RustDeskHbbs" 2>/dev/null | tr -d '\r' | grep -c "RUNNING" || true)"
    set -e
    if [ "${SVC:-0}" -ge 1 ]; then
        echo "  · 188 上 RustDeskHbbs 服务：RUNNING"
    else
        echo "  · 188 上 RustDeskHbbs 服务：未知 / 非 RUNNING（判据不受影响，仅提示）"
    fi
else
    echo "  · （跳过：未设 RDLINK_PROBE_SSH_HOST，或已设 RDLINK_PROBE_SKIP_SERVER=1）"
fi

if [ "$KEEP_PEER" = 1 ]; then
    echo "  · --keep-peer：假对端仍在运行（pid=$PEER_PID），手工复测完请自行 kill"
    PEER_PID=""
fi

echo "════════ 结论 ════════"
if [ "$CALLER_RC" = 0 ] && [ "$A_OK" = 1 ] && [ "$B_OK" = 1 ] && [ "$HB_OK" = 1 ]; then
    echo "  PASS ✅  A 拿到对端地址，且 B 确实收到了 hbbs 转发的请求（$BRANCH，双向对上）"
    exit 0
fi
echo "  FAIL ✗  caller_rc=$CALLER_RC A侧=$A_OK B侧=$B_OK 心跳=$HB_OK" >&2
exit 1
