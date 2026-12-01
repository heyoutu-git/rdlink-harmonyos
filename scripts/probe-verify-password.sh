#!/usr/bin/env bash
# 离线判定「某个候选密码是不是本机桌面端设的永久密码」—— **不联网、不需要对端在线**。
#
# 为什么要有它：`probe-connect.sh` 报 `session_login_rejected / Wrong Password` 时，
# 只有两种成因，且**现象完全一样**（PITFALLS 42/47）：
#   ① 候选密码不是对端设的那个；
#   ② 我们算的哈希与服务端期望的不一致（少一层 / salt 取错）。
# 反复重跑联网探针去分辨这两种 = 瞎试：每试一次就是一次完整打洞 + 握手 + 十几秒，
# 还要求对端在线。而 ② 已经在本轮被**读死排除**：
#   · 服务端判据只有 `lr.password == sha256(h1 ++ challenge)`（`verify_h1`）；
#   · **salt 两侧必然同源**：下发走 `get_effective_permanent_password_salt()`，
#     本地存储可用时它就是 `get_salt()`，而 `get_salt()` 在 `config.salt` 非空时原样返回；
#     设密码那侧 `ensure_permanent_password_salt` **只在盐为空时生成**；
#   · 我们的 `hash_password` 与官方 `client.rs:3509-3513` + `3573-3576` **逐字节一致**。
# ⇒ 只剩密码本身。本脚本把这一支单独摘出来，用**纯本地**计算给出确定结论。
#
# ── 用法 ──
#   export RDLINK_VERIFY_PASSWORD='候选密码'
#   bash scripts/probe-verify-password.sh
#
#   可选：
#     RDLINK_VERIFY_TOML   默认 %APPDATA%/RustDesk/config/RustDesk.toml
#
# ── 读得懂的三条结论 ──
#   ✅ MATCH     密码是对的 ⇒ 联网仍被拒就回查第二层 challenge（secure.rs 的 hash_password）
#   ❌ MISMATCH  密码不对   ⇒ 与算法无关，到桌面端 UI 重设永久密码
#   （只报告存储状态）没给 RDLINK_VERIFY_PASSWORD，或解不出 h1 ⇒ 结论是**未知**，不是"密码错"
#
# ⚠️ 一个容易漏掉的反向判据：若配置里**没有 `salt`**，`get_salt()` 会现场造一个新 salt
#    写回配置，而存储的 h1 是用**旧 salt** 算的 ⇒ **任何密码都登不上**，
#    修法只能是到桌面端 UI 重设一次永久密码。本脚本会把这种情况显式打出来。

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUSTDESK_SRC="${RDLINK_RUSTDESK_SRC:-E:/dev-tools/src/rustdesk}"

if [ -z "${RDLINK_VERIFY_PASSWORD:-}" ]; then
    echo "⚠️ 未设置 RDLINK_VERIFY_PASSWORD：只报告存储状态，不判密码。" >&2
    echo "   用法：export RDLINK_VERIFY_PASSWORD='候选密码' && bash scripts/probe-verify-password.sh" >&2
fi

echo "════════ 离线判定：候选密码 vs 本机桌面端存储的 h1 ════════"
echo "  · 不联网、不发一个包；只读配置、只做等值比较、不写任何文件"
echo "  · 明文密码只在进程环境里传递，不落盘、不进日志"

# shellcheck source=host-env.sh
source "$SCRIPT_DIR/host-env.sh" || { echo "  ✗ 宿主环境初始化失败" >&2; exit 1; }

cd "$RUSTDESK_SRC" || exit 2

RDLINK_VERIFY_PASSWORD="${RDLINK_VERIFY_PASSWORD:-}" \
RDLINK_VERIFY_TOML="${RDLINK_VERIFY_TOML:-}" \
    cargo run -q -p librustdesk_core --example verify_local_password 2>&1
RC=$?

echo "──────── 结论 ────────"
case "$RC" in
    0) echo "  见上面的 MATCH / MISMATCH。" ;;
    2) echo "  配置读不到或缺 password 字段 —— 见上面的具体原因。" ;;
    3) echo "  存储解不开（machine-uid 与加密时不一致）⇒ 结论是**未知**，不是\"密码错\"。" ;;
    *) echo "  工具异常退出 rc=$RC，请看上面的输出。" ;;
esac
exit "$RC"
