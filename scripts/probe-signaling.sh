#!/usr/bin/env bash
# 信令注册（M4-A）的**宿主机**端到端验证 —— 不需要鸿蒙真机。
#
# 为什么能在宿主机验：鸿蒙独有的只是「DSO + ArkTS 接缝」，注册本身是纯网络行为。
# 于是本脚本做两件事：
#   ① 用真实 rdlink_* C ABI 在宿主机跑一遍注册（examples/register_probe.rs）；
#   ② 去服务端把 hbbs.log 里对应的 update_pk 记录捞出来，**双向取证**。
# 只信 ① 不够（"客户端说成功了"可能只是本地状态机自嗨）；只信 ② 也不够
# （服务端有记录但客户端状态没转过去，界面照样显示未注册）。
#
# 宿主环境（zig cc / llvm-ar / rust-lld / dlltool shim）**全部由 scripts/host-env.sh 提供**，
# 本脚本不再自带一份 —— 那些设置里每一个坑（UBSan 插桩、raw-dylib 缺 dlltool、
# build script 的 ACL）都是踩过一次才知道的，写两份必然会漂移。
#
# 用法：
#   bash scripts/probe-signaling.sh                 # 跑探针 + 服务端核对
#   bash scripts/probe-signaling.sh --no-server     # 跳过服务端核对（离线可用）
#   bash scripts/probe-signaling.sh --timeout 60000 # 加大单周期等待
#   bash scripts/probe-signaling.sh --transport tcp # 对照实验，**预期失败**（见下）
#
# ⚠️ `--transport`：默认 `udp`，这是**唯一能注册成功**的通道。`tcp` 只用来做对照，
#    它稳定失败不是脚本或网络的问题：hbbs 的裸 TCP 端口对 `RegisterPk` 直接回
#    `NOT_SUPPORT`，而且服务端在 TCP 上从不先发 `KeyExchange`
#    （accept 后就 `timeout(30_000, b.next())` 等客户端先说话）。
#    依据见 librustdesk_core/src/signaling.rs 文件头「传输选路」。
#
# 可用环境变量：
#   RDLINK_PROBE_TRANSPORT / RDLINK_PROBE_SERVER / RDLINK_PROBE_RELAY / RDLINK_PROBE_KEY
#   RDLINK_HBBS_SSH（**无默认值**，见下）/ RDLINK_HBBS_LOG
#   RDLINK_RUSTDESK_SRC（默认 E:/dev-tools/src/rustdesk）
#
# ⚠️ `RDLINK_HBBS_SSH` **故意不给默认值**：hbbs 的内网地址属于提交门禁里的敏感项
#    （`scripts/scan-secrets.js` 判 HIGH），只该出现在部署脚本里。不给默认值 ⇒ 本文件
#    不带任何内网 IP 字面量，"没有服务端交叉证据"这件事会**显式打印**而不是静默。
#    用法：RDLINK_HBBS_SSH=<user>@<hbbs 主机> bash scripts/probe-signaling.sh
#
# ⚠️ 副作用（如实说明）：探针会用一个**独立的临时配置目录**（默认 %TEMP%/rdlink-signaling-probe）
#    在服务端注册一个**新的设备 ID**。它不影响桌面/手机既有的 ID，但会在 hbbs 的设备表里
#    多出一行；反复运行复用同一个 ID，不会越跑越多。
#
# ⚠️ 本脚本**不打印 Key 全文**（只打印前 4 位）：输出经常被贴进排查记录里。

set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT_DIR="$PROJECT_ROOT/scripts"

SSH_HOST="${RDLINK_HBBS_SSH:-}"
HBBS_LOG="${RDLINK_HBBS_LOG:-C:\\server\\rustdesk-server\\logs\\hbbs.log}"
SERVER="${RDLINK_PROBE_SERVER:-39.170.25.165:21116}"
RELAY="${RDLINK_PROBE_RELAY:-39.170.25.165:21117}"
TRANSPORT="${RDLINK_PROBE_TRANSPORT:-udp}"
TIMEOUT_MS="${RDLINK_PROBE_TIMEOUT_MS:-30000}"
DO_SERVER_CHECK=1

while [ $# -gt 0 ]; do
    case "$1" in
        --no-server) DO_SERVER_CHECK=0; shift ;;
        --transport) TRANSPORT="$2"; shift 2 ;;
        --timeout) TIMEOUT_MS="$2"; shift 2 ;;
        *) echo "未知参数: $1" >&2; exit 2 ;;
    esac
done

LOG_DIR="$PROJECT_ROOT/.cache"
LOG="$LOG_DIR/probe-signaling.log"
mkdir -p "$LOG_DIR"

# 本轮运行的起点时刻（本地时区；hbbs 与本机同为 +08:00）。
# ② 用它分辨"服务端那条 update_pk 记录是本轮写的"还是"上一轮留下的" —— 详见 ② 处的长注释。
# ⚠️ `YYYY-MM-DD HH:MM:SS` 这个格式**字典序 == 时间序**，所以下面直接用字符串比较，
#    不需要 date 解析（MSYS 的 `date -d` 对跨端时间串并不可靠）。
PROBE_START_TS="$(date '+%Y-%m-%d %H:%M:%S')"

# ── 取服务器 Key：**从本机 RustDesk 配置里读**，绝不写死进仓库 ──────
# read_key 已抽到 scripts/probe-key.sh —— 两个探针（signaling / punch）共用同一份实现。
# 这里不再本地定义，避免两处对"toml 单引号写法"的防御漂移。
# shellcheck source=probe-key.sh
source "$SCRIPT_DIR/probe-key.sh"

echo "════════ 信令注册宿主机验证（M4-A）════════"

# 环境自检（进"静默失败"最容易的地方，所以逐项显式检查）
if [ ! -e "${RDLINK_RUSTDESK_SRC:-E:/dev-tools/src/rustdesk}/Cargo.toml" ]; then
    echo "  ✗ 找不到 RustDesk 源码树，请设置 RDLINK_RUSTDESK_SRC" >&2
    exit 1
fi

# shellcheck source=host-env.sh
source "$SCRIPT_DIR/host-env.sh" || { echo "  ✗ 宿主环境初始化失败" >&2; exit 1; }

KEY="$(read_key)" || exit 1
echo "  · 服务器: $SERVER（中继 $RELAY）"
# 用 if 而不是 `[ ... ] && echo || echo`：后者在 set -e 下的退出码行为不值得推敲。
if [ "$TRANSPORT" = "udp" ]; then
    echo "  · 传输  : udp（默认路径）"
else
    echo "  · 传输  : $TRANSPORT  ⚠️ 非默认通道，注册预期失败（对照实验用）"
fi
echo "  · Key   : ${KEY:0:4}…（${#KEY} 字符，来自本机 RustDesk 配置）"
echo "  · 源码  : $RDLINK_RUSTDESK_SRC"

export PATH="$CARGO_HOME/bin:$PATH"
export RDLINK_PROBE_KEY="$KEY"
export RDLINK_PROBE_SERVER="$SERVER"
export RDLINK_PROBE_RELAY="$RELAY"
export RDLINK_PROBE_TRANSPORT="$TRANSPORT"
export RDLINK_PROBE_TIMEOUT_MS="$TIMEOUT_MS"
export RUST_LOG="${RUST_LOG:-info}"

echo "──────── ① 客户端侧：跑真实 C ABI ────────"
#
# ⚠️ 为什么是"先 build、再单独执行"，而不是一句 `cargo run`：
#
#    本机的安全软件会**拦住刚生成的 exe**。症状很误导人 ——
#        cargo: could not execute process `...\register_probe.exe` (never executed)
#        Caused by: 拒绝访问。 (os error 5)
#    而取证结果是：`icacls` 显示 ACL 完全正常（与能跑的文件一模一样）、
#    目录本身正常（把别的可执行文件复制进同目录照样跑）、
#    文件内容正常（**同样字节复制到别的路径就能跑**）——
#    即"被拦住的是**这一个文件**"，不是 ACL、不是目录、不是内容。
#    删掉让 cargo 重新链接（得到新文件）即可通过。
#
#    因此这里 build 与 run 分开，并在命中该签名时"删产物 → 重链接 → 再试"。
#    这个自愈是必要的：否则每次改完核心代码，第一次运行都可能假失败一次，
#    而假失败会让人去查协议 —— 方向完全错。
PROBE_EXE="$RDLINK_RUSTDESK_SRC/target/debug/examples/register_probe.exe"
BUILD_LOG="$LOG_DIR/probe-signaling.build.log"
MAX_ATTEMPTS=3
ATTEMPT=0
RC=0

while : ; do
    ATTEMPT=$((ATTEMPT + 1))
    if [ "$ATTEMPT" -gt 1 ]; then
        echo "  · 第 $ATTEMPT 次尝试：删除被拦住的产物后重新链接"
        rm -f "$PROBE_EXE" "$(dirname "$PROBE_EXE")"/register_probe-*.exe
    fi

    if ! ( cd "$RDLINK_RUSTDESK_SRC" && cargo.exe build -p librustdesk_core --example register_probe ) >"$BUILD_LOG" 2>&1; then
        echo ""
        echo "❌ FAIL：探针编译失败（见 $BUILD_LOG）"
        tail -30 "$BUILD_LOG"
        exit 1
    fi

    # 直接执行产物：不再经过 cargo，退出码语义因此很干净 ——
    # 0 = 探针全过；1 = 探针自报失败；126/其它 = 被系统/安全软件挡住执行。
    RC=0
    ( cd "$RDLINK_RUSTDESK_SRC" && "$PROBE_EXE" ) >"$LOG" 2>&1 || RC=$?
    cat "$LOG"

    if [ "$RC" -eq 0 ]; then
        break
    fi

    # 只对"被拦住执行"重试。探针自己报的业务失败（RC=1）重试也只是再失败一次，
    # 而且会把真正的诊断信息淹掉。
    if [ "$RC" -eq 1 ]; then
        echo ""
        echo "❌ FAIL：探针未通过（探针退出码 1，业务判定失败）"
        echo "   协议/网络类问题看上面 [probe] 行的状态与 token。"
        exit 1
    fi
    if grep -q "拒绝访问\|Permission denied\|never executed" "$LOG" 2>/dev/null || [ "$RC" -eq 126 ]; then
        if [ "$ATTEMPT" -lt "$MAX_ATTEMPTS" ]; then
            echo ""
            echo "  ⚠️ 执行被系统/安全软件拦住（RC=$RC），按已知手法重试…"
            continue
        fi
        echo ""
        echo "❌ FAIL：连续 $MAX_ATTEMPTS 次都被拦住执行（RC=$RC）"
        echo "   这已不是偶发。请检查安全软件是否在拦截 $(dirname "$PROBE_EXE") 下的可执行文件。"
        exit 1
    fi
    echo ""
    echo "❌ FAIL：探针异常退出（RC=$RC，见 $LOG）"
    exit 1
done

ID="$(sed -n 's/.*PROBE_RESULT=REGISTERED id=\([0-9][0-9]*\).*/\1/p' "$LOG" | head -1)"
if [ -z "$ID" ]; then
    echo ""
    echo "❌ FAIL：探针没有报告 REGISTERED（PROBE_RESULT 行缺失）"
    exit 1
fi
echo ""
echo "  ✓ 客户端侧：两代际均 REGISTERED，本机 ID = $ID"

if [ "$DO_SERVER_CHECK" -eq 0 ]; then
    echo "  · 已跳过服务端核对（--no-server）"
    echo ""
    echo "⚠️ PASS(仅客户端侧)：建议再跑一次不带 --no-server 的验证，拿到服务端交叉证据。"
    exit 0
fi

echo "──────── ② 服务端侧：hbbs.log 交叉核对 ────────"
if [ -z "$SSH_HOST" ]; then
    # ⚠️ 与 `--no-server` 的区别：那个是调用方主动放弃，这个是**没给 ssh 目标**。
    #    两种情况都要说清"现在手上只有半边证据"，不能让人误以为已经双向取证过了。
    echo "  ⚠️ 跳过：未设置 RDLINK_HBBS_SSH。"
    echo "     （内网地址不写进仓库 —— scan-secrets.js 视其为提交门禁，见 PITFALLS 第 31 条）"
    echo ""
    echo "⚠️ PASS(仅客户端侧)：设 RDLINK_HBBS_SSH=<user>@<hbbs 主机> 再跑一次，可拿到服务端交叉证据。"
    exit 0
fi
# ⚠️ findstr 的匹配串里带引号要转义；退出码不可信（找不到也返回 0/1 不定），
#    因此判据看**输出内容**，不看退出码。
SERVER_OUT="$(timeout 40 ssh -o BatchMode=yes -o ConnectTimeout=8 "$SSH_HOST" \
    "findstr /C:\"$ID\" \"$HBBS_LOG\"" 2>/dev/null | tr -d '\r' || true)"
LINE="$(printf '%s\n' "$SERVER_OUT" | grep -a "update_pk $ID" | tail -1 || true)"

if [ -z "$LINE" ]; then
    echo ""
    echo "❌ FAIL：客户端报告注册成功，但服务端日志里没有 $ID 的 update_pk 记录。"
    echo "   这种「单边成功」通常意味着：查错了服务器 / 日志被轮转 / 客户端连着另一台 hbbs。"
    exit 1
fi

SRC_IP="$(printf '%s' "$LINE" | sed -n 's/.*\[::ffff:\([0-9.]*\)\].*/\1/p')"
LINE_TS="$(printf '%s' "$LINE" | sed -nE 's/^\[([0-9-]{10} [0-9:]{8}).*/\1/p')"
echo "  · 服务端记录: $(printf '%s' "$LINE" | cut -c1-120)…"
if [ -z "$SRC_IP" ]; then
    SRC_IP="(未能解析，原始行见上)"
fi
echo "  · 来源 IP   : $SRC_IP"

case "$SRC_IP" in
    192.168.*|10.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*)
        echo "  ⚠️ 来源是内网地址 —— 说明本次用的是内网入口；"
        echo "     内网地址只能同 WiFi 用，换个网络就失效（详见 skill: rustdesk-selfhost-diagnosis）。" ;;
    *)
        echo "  ✓ 来源是公网地址 —— 走的是公网入口，外网客户端同样可达" ;;
esac

# ⚠️⚠️ 关键：**"日志里有这个 ID 的记录" ≠ "这条记录是本次写的"**。
#
#    hbbs 写 `update_pk` 的条件是 `changed == true`（uuid 变 || pk 变 || IP 变，见 rz.rs:398/445）。
#    所以用**同一个 ID + 同一个配置目录 + 同一条网络**再跑一次时，服务端这一轮**根本不会写
#    新行** —— 而上一轮的行还在。若只 grep "有没有这条记录"，拿到的是历史行，却会被读成
#    "本次注册成功"。本项目为此栽过一次（PITFALLS 第 28 条），实测过：本轮 15:12 跑，
#    命中 13:01 的行，脚本照样报 PASS。
#
#    因此这里把记录的时刻与**本轮起点**比：晚于起点才算本轮的证据。
#    ⚠️ 早于起点**不代表失败**（不写日志是正常行为），只是"服务端这半边没有本轮证据"，
#       必须如实说出来，不能含糊成双向 PASS。
FRESH=0
if [ -n "$LINE_TS" ] && [[ "$LINE_TS" > "$PROBE_START_TS" ]]; then
    FRESH=1
fi
echo "  · 记录时刻  : ${LINE_TS:-（未能解析）}（本轮起点 $PROBE_START_TS）"

echo ""
if [ "$FRESH" = 1 ]; then
    echo "════════ ✅ PASS ════════"
    echo "客户端侧：REGISTERED（含「停止后立刻重启」的第二代际）"
    echo "服务端侧：update_pk $ID ← $SRC_IP（**本轮**写入，双向对上）"
else
    echo "════════ ⚠️ PASS(仅客户端侧) ════════"
    echo "客户端侧：REGISTERED（含「停止后立刻重启」的第二代际）"
    echo "服务端侧：只有 ${LINE_TS:-?} 的记录，**早于本轮起点** —— 那是历史行，不能当本轮证据。"
    echo "         原因：hbbs 只在 uuid/pk/IP 有变化时才写 update_pk，重复注册不写属正常。"
    echo "         👉 要拿服务端**本轮**证据：让探针用一个没注册过的 ID 再跑（见 PITFALLS 第 28 条）。"
fi
echo "完整日志：$LOG"
