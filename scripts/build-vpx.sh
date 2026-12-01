#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────
# 交叉编译 libvpx（VP9 软解）→ core/third_party/vpx/libvpx.a
#
# ═══════════════════════════════════════════════════════════════
# 为什么需要它（背景）
# ═══════════════════════════════════════════════════════════════
# 188（4581279）只能软编 VP9（官方 1.4.9 无 H264 软编、硬编探测全否），
# 而 Mate X5 只有 H264/H265 海思硬解（VP9 capability=null）——两端编码格式
# 交集为空 → 黑屏。解法：手机侧加 VP9 **软解**（libvpx），格式交集恢复非空。
#
# scrap 里的 VpxDecoder 绑定走 vcpkg（build.rs gen_vcpkg_package），没有
# ohos triplet，所以这里仿 build-libsodium.py：自己编出一份静态库喂给核心。
#
# ═══════════════════════════════════════════════════════════════
# 与 build-libsodium.py 的差异：为什么走 configure + make
# ═══════════════════════════════════════════════════════════════
# libsodium 手工驱动 clang 是因为没有 make；但 E:/dev-tools/msys64 里有
# GNU make 4.4.1 和 perl（rtcd 生成头文件需要）。libvpx 有几百个源文件
# 且带 rtcd 生成步骤，手工列清单不可维护 —— 官方 configure+make 是唯一
# 靠谱路径。代价是引入了两个新风险面，脚本里逐一把关：
#
#   1. make 调 Windows 原生 clang.exe 的路径转换（cygwin runtime 自动处理，
#      但 config.mk 里的 CC 带空格参数，必须验证探测真的成功）；
#   2. 产物架构（当年 E:/dev-tools/libvpx-1.15.0 首次构建的目标是
#      arm64-android，跨 libc 复用是侥幸路径 —— libsodium 的教训：
#      COFF/ELF 混链都炸过一次，这里必须重编 + 全量核验，绝不能直接
#      拷贝源树里已有的 libvpx.a）。
#
# ═══════════════════════════════════════════════════════════════
# 产物怎么接进 cargo
# ═══════════════════════════════════════════════════════════════
# build-core.sh 会 export VPX_LIB_DIR=<本脚本的输出目录>，
# librustdesk_core/build.rs 读它后发 rustc-link-search + rustc-link-lib=static=vpx。
# vpxdec.rs 的 extern "C" 块不带 #[link] 属性 —— 链接指令统一由 build.rs 发。
#
# 用法：
#   bash scripts/build-vpx.sh
#   bash scripts/build-vpx.sh --keep-tree    # 保留中间源码/构建目录（排错用）
#
# 可用环境变量：
#   RDLINK_VPX_SRC   libvpx 源码树（含 configure 的那一层）
#   RDLINK_STUDIO    DevEco Studio 安装目录
#   RDLINK_MSYS_BIN  msys64 的 usr/bin（提供 make / perl）
# ─────────────────────────────────────────────────────────────

set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

SRC="${RDLINK_VPX_SRC:-E:/dev-tools/libvpx-1.15.0}"
STUDIO="${RDLINK_STUDIO:-E:/DevEcoStudio/DevEcoStudio}"
MSYS_BIN="${RDLINK_MSYS_BIN:-E:/dev-tools/msys64/usr/bin}"

OUT_DIR="$PROJECT_ROOT/core/third_party/vpx"
OUT_LIB="$OUT_DIR/libvpx.a"
WORK="$PROJECT_ROOT/build/third_party/vpx-src"

# Windows 形式路径（喂 Windows 原生程序用，见 build-core.sh 的 to_win 教训）
SRC_W="${SRC}"
WORK_W="$(cygpath -m "$WORK" 2>/dev/null || echo "$WORK")"

NDK="$STUDIO/sdk/default/openharmony/native"
CLANG="$NDK/llvm/bin/clang.exe"
LLVM_AR="$NDK/llvm/bin/llvm-ar.exe"
SYSROOT="$NDK/sysroot"
TARGET_TRIPLE="aarch64-linux-ohos"

die() { echo "" >&2; echo "✗ $1" >&2; [ -n "${2:-}" ] && echo "$2" | head -20 >&2; exit 1; }

# ── 前置检查 ────────────────────────────────────────────────
for p in "$SRC/configure" "$CLANG" "$LLVM_AR" "$SYSROOT" "$MSYS_BIN/make.exe" "$MSYS_BIN/perl.exe"; do
    [ -e "$p" ] || die "找不到 $p（用 RDLINK_VPX_SRC / RDLINK_STUDIO / RDLINK_MSYS_BIN 覆盖）"
done

echo "═══ 交叉编译 libvpx（VP9 解码）═══"
echo "  源树    : $SRC"
echo "  目标    : $TARGET_TRIPLE"
echo "  clang   : $CLANG"
echo "  make    : $MSYS_BIN/make.exe"

# ── ① 复制源树（不在共享源树里就地构建）─────────────────────
# ⚠️ 源树 E:/dev-tools/libvpx-1.15.0 被更早的 arm64-android 构建配置过
#    （config.mk 里 CC=aarch64-linux-android-gcc），里面还留着那个产物 libvpx.a。
#    若不清理直接 configure，残留物与新配置混着，最坏情况是 make 复用了
#    android 版对象文件 —— 所以副本里先 make distclean 清光生成物。
# ⚠️ 幂等设计：工作副本只建一次，重跑不重新复制（rm -rf 整树会被本机
#    safe-delete 拦截：文件数超阈值直接终止脚本）。残留由 distclean 清。
if [ -d "$WORK" ]; then
    echo "  工作副本: $WORK（已存在，distclean 后重配置）"
else
    mkdir -p "$(dirname "$WORK")"
    cp -r "$(cygpath "$SRC_W")" "$WORK"
    echo "  工作副本: $WORK（新建）"
fi
cd "$WORK"

export PATH="$(cygpath "$MSYS_BIN"):/usr/bin:$PATH"
MAKE="$MSYS_BIN/make.exe"

# distclean 需要旧 Makefile；万一它引用的工具链缺失也不影响（只删文件）
"$MAKE" distclean >/dev/null 2>&1 || true
# ⚠️ distclean 自身要能解析旧 config.mk/Makefile —— 实测（2026-09-26）旧 config.mk
#    一旦损坏（混入残缺行，make 报 "missing separator"），distclean 直接起不来，
#    上面 || true 把这件事吞掉，configure 的 `>>` 追加就开始在脏文件上**跨次累积**。
#    生成物集是已知且可重生的，无论 distclean 成败都再硬删一遍（都不存在时静默）：
rm -f Makefile config.mk vpx_config.h vpx_config.c vpx_config.asm \
      vpx_version.h libs-*.mk examples-*.mk docs-*.mk tools-*.mk solution-*.mk \
      libvpx.a 2>/dev/null || true
[ -e config.mk ] && die "config.mk 删不掉（被占用？）—— configure 会往脏文件上追加"

# ── ①.5 print_webm_license 打成 no-op（本机 heredoc 写入损坏绕行）──
# 实测（2026-09-26，四次确定性复现，沙箱内外一致）：本机环境下 configure 的
# print_webm_license heredoc 写入会**丢失首部** —— config.mk 的许可证块只剩
# 末尾碎片（` tree.` 一行，make 报 missing separator）；vpx_config.h 的许可证
# 块被劈开交错进 #define 中间（`e found in the LICENSE ... */` 裸露在 C 代码里，
# 语法错误）。根因未定罪（fwrite/写入者全是平凡重定向，沙箱已排除），但损坏
# 范围确证只在许可证注释块 —— 它与编译产物无关，直接在工作副本里追加一个
# no-op 覆盖定义（bash 后定义胜出），两个文件从此干净且确定。
if ! grep -q "rdlink-license-noop" "$WORK/build/make/configure.sh"; then
    printf '\n# rdlink-license-noop: 本机 heredoc 写入损坏绕行，详见 scripts/build-vpx.sh 头部\nprint_webm_license() { :; }\n' >> "$WORK/build/make/configure.sh"
fi

# ── ② configure：只留 VP9 解码器 ────────────────────────────
# --disable-vp8          ：Mate X5 场景只需要 VP9（188 兜底编码是 VP9）
# --disable-vp9-encoder  ：手机只做解码端（编码永远在对端）
# 不禁 NEON / NEON asm   ：arm64 的 NEON 汇编是 gas 语法 .S（AS_SFX=.S，config.mk 实锤），
#                          NDK clang 直接吃，没有 armv7 那种 armasm 转换问题；
#                          NEON intrinsics + asm 全开，软解性能才有保障。
# --enable-pic           ：要进 libentry.so
# ⚠️ 工具链必须走**环境变量**：libvpx 的 configure 不认 `CC=xxx ./configure`
#    这种位置参数（实测报 Unknown option "CC=..."），只认环境变量。
# CC 带空格参数         ：libvpx 的 config.mk 原样保留 "$CC" 整串，探测也用它
# -D__MUSL__             ：NDK clang 不自动定义，而 OHOS 是 musl（build-core.sh 同款）
CONF_LOG="$WORK/configure-rdlink.log"
(
  cd "$WORK"
  export CC="$CLANG --target=$TARGET_TRIPLE --sysroot=$(cygpath -m "$SYSROOT") -D__MUSL__"
  export CXX="$CLANG --target=$TARGET_TRIPLE --sysroot=$(cygpath -m "$SYSROOT")"
  export AR="$LLVM_AR"
  export LD="$CLANG --target=$TARGET_TRIPLE --sysroot=$(cygpath -m "$SYSROOT")"
  export AS="$CLANG --target=$TARGET_TRIPLE --sysroot=$(cygpath -m "$SYSROOT")"
  export STRIP="$NDK/llvm/bin/llvm-strip.exe"
  ./configure --target=arm64-linux-gcc \
      --disable-vp8 --disable-vp9-encoder \
      --disable-examples --disable-tools --disable-docs --disable-unit-tests \
      --enable-pic
) >"$CONF_LOG" 2>&1 || die "configure 失败（详见 $CONF_LOG 末尾）" "$(tail -30 "$CONF_LOG")"

# 配置结果自证 —— ⚠️ 判据必须落在**生成物**上，不能落在 configure 输出上：
# 首版在这里 grep 日志找 "HAVE_NEON=yes"/"VPX_ARCH_AARCH64=yes"，结果 configure
# 全对却被误拦（这类字符串只存在于生成的 vpx_config.h，日志里只有 "enabling neon"
# 这种人话）——「宁可中性，不可具体但错误」的又一实例。现在日志只查一句人话，
# 其余全部核 vpx_config.h 的 #define（0/1 一目了然，也是将来编进 .a 的最终事实）。
# ⚠️ forbid 不再查日志：configure 输出行有前导空格，`^enabling` 行首锚永远匹配
#    不上（假阴性）；头文件里的 0/1 才是权威。
grep -q "enabling vp9_decoder" "$CONF_LOG" \
    || die "configure 输出缺「enabling vp9_decoder」—— 配置结果与预期不符，不要继续编"
if grep -qE '^ [a-z]+\.$' "$WORK/config.mk" 2>/dev/null; then
    die "config.mk 仍含残缺碎片行（许可证 no-op 未生效？见脚本头部 ①.5 说明）"
fi
CFG="$WORK/vpx_config.h"
[ -f "$CFG" ] || die "configure 没生成 $CFG"
for want in "#define VPX_ARCH_AARCH64 1" "#define HAVE_NEON 1" "#define CONFIG_VP9_DECODER 1"; do
    grep -qF "$want" "$CFG" || die "vpx_config.h 缺「$want」—— 配置结果与预期不符，不要继续编"
done
for forbid in "#define CONFIG_VP8_ENCODER 1" "#define CONFIG_VP8_DECODER 1" \
              "#define CONFIG_VP9_ENCODER 1"; do
    if grep -qF "$forbid" "$CFG"; then
        die "vpx_config.h 打开了「$forbid」—— 只允许 VP9 解码器进包"
    fi
done
echo "  configure: ✅ VP9 解码 + AArch64 + NEON（vpx_config.h + 日志 $CONF_LOG）"

# ── ②.5 生成物外科修复（写入交错损坏绕行第二弹）────────────
# 实测（2026-09-26 第六次）：no-op 掉 print_webm_license 后，损坏**没有**停：
# config.mk 头部三行（`# This file...`/`TOOLCHAIN :=`/`ALL_TARGETS += libs`，
# 全是平凡 `echo >>` 写的）依然丢失；libs-arm64-linux-gcc.mk 的注释头只剩
# 碎片 `it!` 混在 fmt_deps 行后。模式 = **每个文件最早的几次 append 丢失或
# 交错**，与写入原语无关（cat << 与 echo >> 均中招），根因未定罪（怀疑 msys
# bash 在 D 盘的 append 非原子；同机 E 盘源树历史 configure 无此现象）。
# ALL_TARGETS 缺失的直接后果：make 顶层 `for t in $(ALL_TARGETS)` 空转 →
# exit 0、零输出、无 libvpx.a —— **静默成功**，比报错更危险。
# 对策 = configure 后对已知损坏点做确定性补写（判据落在生成物上）：
if ! grep -qF "ALL_TARGETS += libs" "$WORK/config.mk"; then
    sed -i '/^ tree\.$/d; /^it!$/d' "$WORK/config.mk"
    { printf '# This file automatically generated by configure. Do not edit!\nTOOLCHAIN := arm64-linux-gcc\nALL_TARGETS += libs\n\n'; cat "$WORK/config.mk"; } \
        > "$WORK/config.mk.tmp" && mv "$WORK/config.mk.tmp" "$WORK/config.mk"
    echo "  修复      : config.mk 补写头部三行（写入交错损坏，见 ②.5 注释）"
fi
sed -i '/^it!$/d' "$WORK"/libs-*.mk 2>/dev/null || true
# vpx_config.h 若头两行不是预期的注释+ifndef，说明交错又啃了它 —— 拦下人工看：
[ "$(head -n 1 "$WORK/vpx_config.h")" = "/* This file automatically generated by configure. Do not edit! */" ] \
    || die "vpx_config.h 头部异常（写入交错？）—— 不要带病编译，人工检查 $WORK/vpx_config.h"

# ── ③ make ─────────────────────────────────────────────────
# 只造 libvpx.a 这个目标；-j 并行。make 输出量大，只留错误。
if ! "$MAKE" -j8 libvpx.a >"$WORK/make-rdlink.log" 2>&1; then
    die "make 失败（详见 $WORK/make-rdlink.log 末尾）" "$(tail -40 "$WORK/make-rdlink.log")"
fi
# ⚠️ 静默成功守卫：ALL_TARGETS 为空时 make 空转 exit 0（见 ②.5），log 0 字节是
#    它的指纹 —— 报错文案里带上 log 大小，一眼定位是「编了但坏」还是「没编」：
if [ ! -f "$WORK/libvpx.a" ]; then
    die "make 报成功但 libvpx.a 不存在（make 日志 $(stat -c %s "$WORK/make-rdlink.log" 2>/dev/null || echo 0) 字节；0 字节 = ALL_TARGETS 空转，查 config.mk 头部）"
fi
echo "  make     : ✅ libvpx.a（$(( $(stat -c %s "$WORK/libvpx.a") / 1024 )) KB）"

# ── ④ 产物落位 + 全量核验 ──────────────────────────────────
mkdir -p "$OUT_DIR"
cp "$WORK/libvpx.a" "$OUT_LIB"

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

# ② 符号：vpxdec.rs 会调用的 API 一个都不能少
#    （沿用 build-libsodium.py 的符号级核验思路：文件在 ≠ 符号在）
NM="$LLVM_AR"   # 占位，下面换成 llvm-nm
NM="$NDK/llvm/bin/llvm-nm.exe"
NM_RC=0
NM_OUT="$(mktemp)"
"$NM" --defined-only "$(cygpath -w "$OUT_LIB")" >"$NM_OUT" 2>/dev/null || NM_RC=$?
SYMS="$(awk '$2 == "T" { print $3 }' "$NM_OUT" | sort -u)"
rm -f "$NM_OUT"
[ -n "$SYMS" ] || die "llvm-nm 读不出导出符号（rc=$NM_RC）"
MUST_HAVE_SYMBOLS=(
    vpx_codec_dec_init_ver
    vpx_codec_decode
    vpx_codec_destroy
    vpx_codec_get_frame
    vpx_codec_err_to_string
    vpx_codec_control
    vpx_codec_version
)
MISSING=""
for s in "${MUST_HAVE_SYMBOLS[@]}"; do
    grep -qx "$s" <<<"$SYMS" || MISSING="$MISSING $s"
done
if [ -n "$MISSING" ]; then
    die "缺关键符号（链接期会 undefined reference）:$MISSING"
fi
TOTAL="$(printf '%s\n' "$SYMS" | grep -c . || true)"
echo "  符号      : ✅ 解码 API ${#MUST_HAVE_SYMBOLS[@]}/${#MUST_HAVE_SYMBOLS[@]} 齐全（导出符号共 $TOTAL 个）"

echo ""
echo "✅ 完成。下一步：build-core.sh 会 export VPX_LIB_DIR=$OUT_DIR，"
echo "   librustdesk_core/build.rs 据此发 rustc-link-lib=static=vpx。"

if [ "${1:-}" = "--keep-tree" ]; then
    echo "   中间目录保留在: $WORK"
else
    echo "   （工作副本保留在 $WORK，下次构建 distclean 后复用）"
fi
