#!/usr/bin/env bash
# M4-C 一键验证：核心 → **真实受控端** 的完整会话建立。
#
# 与 probe-punch.sh 的分工（两者都要跑，不能互相替代）：
#   · probe-punch.sh   验**信令平面**（M4-B）：拿到对端地址即止，对端可以是假对端；
#   · probe-connect.sh 验**会话平面**（M4-C）：打洞 → 直连/中继 → 加密握手 → 登录，
#                      对端必须是**真实受控端**（如你本机的 RustDesk 桌面版）。
#
# 为什么会话平面不能用假对端：那一段全是加密（Ed25519 验签 + X25519 密封 + 对称加密），
# 自己跟自己往返是**假绿**（两边都把 nonce 写反照样能过，见 PITFALLS 第 37 条）。
# 唯一可信的判据是"**官方的另一端**能把我们发的解开、我们也能把官方发的解开"。
#
# ── 用法 ──
#   export RDLINK_PROBE_PEER_ID=306503597          # 要连的对端 ID（必填）
#   export RDLINK_PROBE_PASSWORD='对方的连接密码'   # 对端设了密码就必须给
#   bash scripts/probe-connect.sh
#
#   可选：
#     RDLINK_PROBE_FORCE_RELAY=1   强制走中继（验证中继那条路也通）
#     RDLINK_PROBE_WATCH_MS=8000   登录成功后观察入站报文的时长
#     RDLINK_PROBE_SERVER / _RELAY  默认走公网 39.170.25.165
#     RDLINK_PROBE_KEY             不设则从本机 RustDesk 配置读（scripts/probe-key.sh）
#
# ── 读得懂的三条结论 ──
#   ✓ PASS                 登录成功（拿到对端 PeerInfo）
#   session_login_rejected 密码不对 / 对端不接受连接 —— **链路是通的**，改密码即可
#   session_peer_offline   对端在 hbbs 眼里不在线
#
# ⚠️ `session_login_rejected` 有一种特别容易误判的成因：本仓库 fork 的协议要求
#    **两层**密码哈希（sha256(sha256(密码 ++ salt) ++ challenge)）。少算一层时，
#    对端回的就是 `Wrong Password`，与"密码真的错了"**文案完全一样**。
#    核心已实现两层；若这里报密码错，先确认密码本身，再回查 secure.rs 的 hash_password。

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=./probe-key.sh
source "$SCRIPT_DIR/probe-key.sh"

RUSTDESK_SRC="${RDLINK_RUSTDESK_SRC:-E:/dev-tools/src/rustdesk}"
SERVER="${RDLINK_PROBE_SERVER:-39.170.25.165:21116}"
RELAY="${RDLINK_PROBE_RELAY:-39.170.25.165:21117}"

PEER_ID="${RDLINK_PROBE_PEER_ID:-}"
if [ -z "$PEER_ID" ]; then
    echo "✗ 缺少 RDLINK_PROBE_PEER_ID（要连的对端 ID）。" >&2
    echo "  例：export RDLINK_PROBE_PEER_ID=306503597" >&2
    exit 2
fi
if [ -z "${RDLINK_PROBE_PASSWORD:-}" ]; then
    echo "⚠️ 未设置 RDLINK_PROBE_PASSWORD：对端若设了固定密码，本次会以"
    echo "   session_login_rejected 收场（那是**如实失败**，不是链路问题）。"
fi

echo "──────── 读取服务器 Key ────────"
KEY="$(read_key)" || exit 1
echo "  · Key 前 12 位：${KEY:0:12}…（长度 ${#KEY}）"

echo "──────── 建 tokio runtime 并建立会话（对端 ${PEER_ID}）────────"
echo "  · 这一步会：打洞 → 直连 → 加密握手 → 密码挑战 → 登录"
echo "  · 若对端弹「是否接受连接」，请在**对端设备**上点接受"

cd "$RUSTDESK_SRC" || exit 2
OUT="$(RDLINK_PROBE_PEER_ID="$PEER_ID" \
    RDLINK_PROBE_PASSWORD="${RDLINK_PROBE_PASSWORD:-}" \
    RDLINK_PROBE_KEY="$KEY" \
    RDLINK_PROBE_SERVER="$SERVER" \
    RDLINK_PROBE_RELAY="$RELAY" \
    RDLINK_PROBE_FORCE_RELAY="${RDLINK_PROBE_FORCE_RELAY:-0}" \
    RDLINK_PROBE_WATCH_MS="${RDLINK_PROBE_WATCH_MS:-5000}" \
    RUST_LOG=info,rustdesk_core=debug \
    cargo run -q -p librustdesk_core --example connect_probe 2>&1)"
RC=$?

echo "──────── ① 链路阶段（逐段可见，失败在哪一段）────────"
for k in "打洞成功" "直连 " "开始握手" "握手完成" "密码挑战"; do
    LINE="$(printf '%s\n' "$OUT" | grep -F "$k" | head -1)"
    if [ -n "$LINE" ]; then
        echo "  ✓ ${LINE#*rustdesk_core::} "
    else
        echo "  · （未见「$k」）"
    fi
done

echo "──────── ② 结果 ────────"
printf '%s\n' "$OUT" | grep -E "^\[connect\]" | sed 's/^/  /'

echo "──────── ③ 结论 ────────"
if printf '%s\n' "$OUT" | grep -q "✅ PASS"; then
    echo "  PASS ✅  打洞 → 直连/中继 → 加密握手 → 登录 全链路对**真实受控端**成立"
    exit 0
fi
TOKEN="$(printf '%s\n' "$OUT" | sed -n 's/.*token=\([a-z_]*\).*/\1/p' | head -1)"
case "$TOKEN" in
    session_login_rejected)
        echo "  链路是通的，卡在登录：密码不对或对端不接受连接。"
        echo "  → 若你确定密码没错，回查 secure.rs 的 hash_password（须为**两层**哈希）。"
        ;;
    session_peer_offline)
        echo "  对端在 hbbs 眼里不在线（或从来没在线过）——先确认对端 App 显示的 ID"
        echo "  与你给的是否一致（重装/清数据会换 ID，查旧 ID 永远返回离线）。"
        ;;
    "")
        echo "  未能从输出里解析出失败 token，请看上面 ② 的完整输出。"
        ;;
    *)
        echo "  失败 token：$TOKEN（排查方向见上面 ② 的分类提示）"
        ;;
esac
[ "$RC" = 0 ] && RC=1
exit "$RC"
