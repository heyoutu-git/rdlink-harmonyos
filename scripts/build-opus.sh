#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────
# 交叉编译 libopus → core/third_party/opus/libopus.a
#
# 用途：0.4.35 单向听声 —— 手机端解 AudioFrame（RustDesk 用 opus 编码）。
#       与 libvpx 同模式：自己交叉编译一份静态库喂给核心，
#       因为 magnum-opus（fork 用的绑定）走 vcpkg 预编译库，没有 ohos triplet。
#
# ═══════════════════════════════════════════════════════════════
# 与 build-vpx.sh 的差异：为什么不需要 configure
# ═══════════════════════════════════════════════════════════════
# opus 源树没带预生成的 configure（要 autogen.sh + autoconf/automake/libtool），
# 但自带 **Makefile.unix** —— 纯 make 直编，无 rtcd 生成步骤：
#   · CC/AR/RANLIB 用 `=` 赋值 → **命令行**变量优先级最高，能整体压过
#     （make CC=xxx AR=xxx RANLIB=xxx）；
#   · CFLAGS 用 `:= -DUSE_ALLOCA $(CFLAGS)` 继承环境值，后续 `+=` 还会追加
#     -O2 -g、警告集、-DOPUS_BUILD → CFLAGS 必须走**环境变量**传
#     （走命令行会把 += 也压掉，OPUS_BUILD 就丢了）。
#
# ═══════════════════════════════════════════════════════════════
# 产物怎么接进 cargo
# ═══════════════════════════════════════════════════════════════
# build-core.sh export OPUS_LIB_DIR=<本脚本输出目录>，
# librustdesk_core/build.rs 读它后发 rustc-link-search + rustc-link-lib=static=opus。
# audio.rs 的 extern "C" 块不带 #[link] 属性 —— 链接指令统一由 build.rs 发。
#
# 用法：
#   bash scripts/build-opus.sh
#
# 可用环境变量：
#   RDLINK_OPUS_SRC  libopus 源码树（含 Makefile.unix 的那一层）
#   RDLINK_STUDIO    DevEco Studio 安装目录
#   RDLINK_MSYS_BIN  msys64 的 usr/bin（提供 make）
# ─────────────────────────────────────────────────────────────

set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

SRC="${RDLINK_OPUS_SRC:-E:/dev-tools/opus-1.4}"
STUDIO="${RDLINK_STUDIO:-E:/DevEcoStudio/DevEcoStudio}"
MSYS_BIN="${RDLINK_MSYS_BIN:-E:/dev-tools/msys64/usr/bin}"

OUT_DIR="$PROJECT_ROOT/core/third_party/opus"
OUT_LIB="$OUT_DIR/libopus.a"
WORK="$PROJECT_ROOT/build/third_party/opus-src"

SRC_W="${SRC}"
WORK_W="$(cygpath -m "$WORK" 2>/dev/null || echo "$WORK")"

NDK="$STUDIO/sdk/default/openharmony/native"
CLANG="$NDK/llvm/bin/clang.exe"
LLVM_AR="$NDK/llvm/bin/llvm-ar.exe"
LLVM_RANLIB="$NDK/llvm/bin/llvm-ranlib.exe"
LLVM_NM="$NDK/llvm/bin/llvm-nm.exe"
SYSROOT="$NDK/sysroot"
TARGET_TRIPLE="aarch64-linux-ohos"

die() { echo "" >&2; echo "✗ $1" >&2; [ -n "${2:-}" ] && echo "$2" | head -20 >&2; exit 1; }

# ── 前置检查 ────────────────────────────────────────────────
for p in "$SRC/Makefile.unix" "$CLANG" "$LLVM_AR" "$LLVM_RANLIB" "$SYSROOT" "$MSYS_BIN/make.exe"; do
    [ -e "$p" ] || die "找不到 $p（用 RDLINK_OPUS_SRC / RDLINK_STUDIO / RDLINK_MSYS_BIN 覆盖）"
done

echo "═══ 交叉编译 libopus（远端声音解码）═══"
echo "  源树    : $SRC"
echo "  目标    : $TARGET_TRIPLE"
echo "  clang   : $CLANG"
echo "  make    : $MSYS_BIN/make.exe"

# ── ① 复制源树（不在共享源树里就地构建）─────────────────────
# 与 build-vpx.sh 同款幂等设计：工作副本只建一次，残留由 make clean 清。
if [ -d "$WORK" ]; then
    echo "  工作副本: $WORK（已存在）"
else
    mkdir -p "$(dirname "$WORK")"
    cp -r "$(cygpath "$SRC_W")" "$WORK"
    echo "  工作副本: $WORK（新建）"
fi
cd "$WORK"

export PATH="$(cygpath "$MSYS_BIN"):/usr/bin:$PATH"
MAKE="$MSYS_BIN/make.exe"

# 清残留（幂等重跑）：对象文件 + 归档全清，绝不复用旧架构的产物
"$MAKE" -f Makefile.unix clean >/dev/null 2>&1 || true
rm -f libopus.a package_version 2>/dev/null || true

# ── ①.5 给 Makefile.unix 补 -fPIC（进 libentry.so 必须 PIC）────────────
# 实测（2026-09-29）：msys make 没吃到 Git Bash export 的 CFLAGS ——
# 编译命令里 env 值整体缺失（Makefile.unix 的 `CFLAGS := -DUSE_ALLOCA
# $(CFLAGS)` 展开成只剩字面量）。--target/--sysroot 在 CC 里所以没事，
# 只有 -fPIC 会丢 -> HAP 链接期报 ADR_PREL_PG_HI21 relocations 错误。
# 对策 = vpx 的 license no-op 同款手法：直接给工作副本的规则行打补丁。
if ! grep -q "rdlink-fpic" "$WORK/Makefile.unix"; then
    sed -i 's/^CFLAGS := -DUSE_ALLOCA/CFLAGS := -fPIC -DUSE_ALLOCA # rdlink-fpic/' "$WORK/Makefile.unix"
fi
grep -q "rdlink-fpic" "$WORK/Makefile.unix" || die "Makefile.unix 打 -fPIC 补丁失败"

# ── ② make ─────────────────────────────────────────────────
# 只造 lib 目标（libopus.a），不编 demo/测试。
# ⚠️ CC/AR/RANLIB 走**命令行**（压过文件内 `= ar` 的默认值）；
#    CFLAGS 走**环境变量**（Makefile.unix 的 `:= $(CFLAGS)` 继承 + `+=` 追加
#    -DOPUS_BUILD/-O2/警告集才不会丢）。
# ⚠️ -D__MUSL__：NDK clang 不自动定义，而 OHOS 是 musl（build-core.sh 同款）。
#    -fPIC：要进 libentry.so。
export CFLAGS="--target=$TARGET_TRIPLE --sysroot=$(cygpath -m "$SYSROOT") -D__MUSL__ -fPIC -O2"

MAKE_LOG="$WORK/make-rdlink.log"
if ! "$MAKE" -j8 -f Makefile.unix lib \
        CC="$CLANG --target=$TARGET_TRIPLE --sysroot=$(cygpath -m "$SYSROOT") -D__MUSL__" \
        AR="$LLVM_AR" RANLIB="$LLVM_RANLIB" >"$MAKE_LOG" 2>&1; then
    die "make 失败（详见 $MAKE_LOG 末尾）" "$(tail -40 "$MAKE_LOG")"
fi
# 静默成功守卫（vpx 的教训：make 空转也 exit 0）
if [ ! -f "$WORK/libopus.a" ]; then
    die "make 报成功但 libopus.a 不存在（make 日志 $(stat -c %s "$MAKE_LOG" 2>/dev/null || echo 0) 字节）"
fi
# -fPIC 必须真的出现在编译行里（补丁生效的生成物级判据）——
# 否则 HAP 链接期才炸 relocations 错误，浪费一轮完整构建。
grep -a -m1 "clang.*-fPIC" "$MAKE_LOG" >/dev/null \
    || die "编译命令里没有 -fPIC（补丁未生效？）先查 $MAKE_LOG 再继续"
echo "  make     : ✅ libopus.a（$(( $(stat -c %s "$WORK/libopus.a") / 1024 )) KB）"

# ── ③ 产物落位 + 全量核验 ──────────────────────────────────
mkdir -p "$OUT_DIR"
cp "$WORK/libopus.a" "$OUT_LIB"

echo ""
echo "── 产物核验 ──"
# ① 格式：全量扫（probe-archive --strict，非 ELF 成员 = 非零退出）
PROBE="$PROJECT_ROOT/scripts/probe-archive.py"
PROBE_RC=0
PROBE_OUT="$(python "$(cygpath -w "$PROBE")" "$(cygpath -w "$OUT_LIB")" --strict 2>&1)" || PROBE_RC=$?
if [ "$PROBE_RC" -ne 0 ]; then
    printf '%s\n' "$PROBE_OUT" | head -15 >&2
    die "产物里存在非 ELF 成员 —— 有源码没按 $TARGET_TRIPLE 编"
fi
MEMBERS="$(printf '%s\n' "$PROBE_OUT" | sed -n 's/^成员总数 *: *//p' | tr -d ' \r')"
echo "  格式      : ✅ 全部成员均为 ELF64/AArch64（共 ${MEMBERS:-?} 个）"

# ② 符号：audio.rs 会调用的 API 一个都不能少（文件在 ≠ 符号在）
# ⚠️ llvm-nm 是 Windows 原生 exe，**不认 MSYS 路径**（/d/... 报 No such file，
#    且部分场景 exit=0 + 空输出 —— 静默假成功）。必须喂 Windows 形式，
#    同 build-core.sh 的 to_win 教训。
NM_RC=0
NM_OUT="$(mktemp)"
NM_TARGET="$(cygpath -m "$OUT_LIB" 2>/dev/null || echo "$OUT_LIB")"
"$LLVM_NM" "$NM_TARGET" >"$NM_OUT" 2>/dev/null || NM_RC=$?
if [ "$NM_RC" -ne 0 ] || [ ! -s "$NM_OUT" ]; then
    die "llvm-nm 扫描 $NM_TARGET 失败（exit=$NM_RC）"
fi
# ⚠️ llvm-nm 的 Windows 输出带 CRLF —— `$` 锚点会被 \r 挡住，grep 前先剥掉
for sym in opus_decoder_create opus_decode_float opus_decoder_destroy opus_decoder_ctl; do
    tr -d '\r' <"$NM_OUT" | grep -qE "T $sym$" \
        || die "libopus.a 缺符号 $sym —— 配置与 audio.rs 的预期不符"
done
echo "  符号      : ✅ opus_decoder_create / opus_decode_float / opus_decoder_destroy / opus_decoder_ctl"
rm -f "$NM_OUT"

echo ""
echo "✅ libopus 就绪：$OUT_LIB"
