#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────
# 交叉编译 RustDesk 核心 → rdlink-harmonyos/core/librustdesk_core.a
#
# 跑完之后**不需要改任何工程代码**：entry/src/main/cpp/CMakeLists.txt 会自动探测
# 到这个文件，撤掉 RDLINK_CORE_ABSENT 并链接真实核心。反之删掉本文件即回到桩构建。
#
# ⚠️ 三个必须按本文写、不能"顺手简化"的点：
#
#   1. CC 必须直指 clang.exe，**不能**指向 NDK 里的 `aarch64-unknown-linux-ohos-clang`。
#      后者是个 `#!/bin/sh` 脚本（`exec $SOURCE/clang -target ...`），Windows 上
#      cc-rs 无法执行它。目标参数改由 CFLAGS 传。
#
#   2. 传路径给 Windows 原生程序（clang.exe / cargo）必须用 `D:/...` 形式。
#      Git Bash 的 `/d/...` 会被原样透传导致 "no such file or directory"。
#
#   3. RUSTUP_HOME / CARGO_HOME 必须显式设置：本机 Rust 装在 E 盘且未写进系统 PATH，
#      不设这两个变量 rustup 会说 "no default toolchain configured"。
#
#   4. 核验符号**要用与 rustc 同版本的 llvm-nm**，不要用 NDK 自带的那个。
#      NDK 是 LLVM 15，产物由 rustc 1.98.1 / LLVM 22.1.8 生成；LLVM 15 的 nm
#      读它不认识的 attribute group，会刷一屏 "Unknown attribute kind (102)"
#      并**以退出码 1 结束** —— 而符号表其实已完整正确读出。
#      在 set -euo pipefail 下这个退出码会让整个脚本**静默死掉**（见下方"符号核验"）。
#      一次性准备：rustup component add llvm-tools-preview
#
# 用法：
#   bash scripts/build-core.sh              # 构建并复制
#   bash scripts/build-core.sh --check      # 只做 cargo check（快，用于改代码后自检）
#
# 可用环境变量覆盖：
#   RDLINK_RUSTDESK_SRC   rustdesk fork 源码目录（默认 E:/dev-tools/src/rustdesk）
#   RDLINK_STUDIO         DevEco Studio 安装目录（默认 E:/DevEcoStudio/DevEcoStudio）
#   RDLINK_RUSTUP_HOME / RDLINK_CARGO_HOME

set -euo pipefail

RUSTDESK_SRC="${RDLINK_RUSTDESK_SRC:-E:/dev-tools/src/rustdesk}"
STUDIO="${RDLINK_STUDIO:-E:/DevEcoStudio/DevEcoStudio}"
export RUSTUP_HOME="${RDLINK_RUSTUP_HOME:-E:/dev-tools/rust/rustup}"
export CARGO_HOME="${RDLINK_CARGO_HOME:-E:/dev-tools/rust/cargo}"

TARGET="aarch64-unknown-linux-ohos"
CRATE="librustdesk_core"

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="$PROJECT_ROOT/core/librustdesk_core.a"

NDK="$STUDIO/sdk/default/openharmony/native"
CLANG="$NDK/llvm/bin/clang.exe"
LLVM_AR="$NDK/llvm/bin/llvm-ar.exe"
SYSROOT="$NDK/sysroot"

# 把 Git Bash 的 /d/foo/bar 转成 Windows 程序认的 D:/foo/bar。
#
# ⚠️ 本脚本自己就踩过这个坑：初版把 `/d/WorkBuddy/.../core/librustdesk_core.a`
#    直接喂给 llvm-nm.exe，nm 什么都没输出（不报错），于是"符号核验"把 24 个符号
#    全判成缺失，得出"工程侧会链接失败"的**错误结论**。
#    教训：静默失败比报错更危险 —— 核验脚本必须能区分"没找到"和"命令没跑成"。
#
# ⚠️ 第二坑（同一个函数的第二版）：只按 `/X/` 盘符正则转换是不够的 ——
#    `mktemp -d` 建在 MSYS 挂载点 `/tmp/...` 下，它不是盘符路径，
#    正则不匹配就原样返回，于是 NDK 的 readelf 报 "No such file or directory"。
#    所以非盘符路径必须交给 cygpath 解析成真实的 Windows 路径。
to_win() {
    local p="$1"
    if [[ "$p" =~ ^/([a-zA-Z])/(.*)$ ]]; then
        printf '%s:/%s' "${BASH_REMATCH[1]^^}" "${BASH_REMATCH[2]}"
    else
        local w
        w="$(cygpath -w "$p" 2>/dev/null || true)"
        printf '%s' "${w:-$p}"
    fi
}

check() {
    local missing=0
    for p in "$RUSTDESK_SRC/Cargo.toml" "$CLANG" "$LLVM_AR" "$SYSROOT"; do
        if [ ! -e "$p" ]; then
            echo "  ✗ 缺失: $p" >&2
            missing=1
        fi
    done
    if [ "$missing" -ne 0 ]; then
        echo "" >&2
        echo "请检查 RDLINK_RUSTDESK_SRC / RDLINK_STUDIO 是否指向正确位置。" >&2
        exit 1
    fi
    case "$RUSTDESK_SRC" in
        [A-Za-z]:/*) ;;
        *) echo "  ✗ RDLINK_RUSTDESK_SRC 必须是 Windows 绝对路径（D:/... 形式），当前: $RUSTDESK_SRC" >&2; exit 1 ;;
    esac
}

# ── 交叉编译环境（见文件头 3 点说明）──────────────────────────
setup_env() {
    export CC_aarch64_unknown_linux_ohos="$CLANG"
    export CFLAGS_aarch64_unknown_linux_ohos="--target=aarch64-linux-ohos --sysroot=$SYSROOT -D__MUSL__"
    export AR_aarch64_unknown_linux_ohos="$LLVM_AR"
    export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER="$CLANG"
    export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_RUSTFLAGS="-C link-arg=--target=aarch64-linux-ohos -C link-arg=--sysroot=$SYSROOT"

    # ── libsodium：必须喂我们**自己交叉编译**的那份 ─────────────
    # 不设这个变量的后果很隐蔽：libsodium-sys 0.2.7 的 build.rs 里有
    #     #[cfg(windows)] fn make_libsodium(...) { get_lib_dir() }
    # build script 编译时用的是**宿主**的 cfg，所以在 Windows 上做任何交叉编译，
    # 它都会把 crate 自带的 mingw/win64/libsodium.a（Windows x86-64 / COFF）塞进来。
    # 症状是 102 个 COFF 目标文件被打进 librustdesk_core.a，直到 HAP 链接期才炸：
    #     ld.lld: error: ...(libsodium_la-aead_chacha20poly1305.o): not an ELF file
    #
    # 设了 SODIUM_LIB_DIR 就走 build.rs 的 find_libsodium_env() 分支：
    # 只发 rustc-link-search + rustc-link-lib=static=sodium，完全绕开上面那条路。
    # 产物由 scripts/build-libsodium.py 生成（它自己会把根因写清楚）。
    SODIUM_DIR="$PROJECT_ROOT/core/third_party/libsodium"
    if [ -f "$SODIUM_DIR/libsodium.a" ]; then
        # ⚠️ 必须转成 Windows 形式（D:/...）。这个值会被 build.rs 原样发成
        #    `cargo:rustc-link-search=native=<值>`，最终成为 rustc 的 `-L native=<值>`。
        #    Git Bash 的 `/d/...` 交给 Windows 原生工具（rustc / clang.exe / lld）
        #    会被解释成「当前盘根目录下的 d\...」，于是找不到 libsodium.a。
        export SODIUM_LIB_DIR="$(to_win "$SODIUM_DIR")"
    else
        echo "  ✗ 找不到 $SODIUM_DIR/libsodium.a" >&2
        echo "    libsodium 会被 libsodium-sys 按 Windows 宿主编译成 COFF，" >&2
        echo "    最终在 HAP 链接期以 'not an ELF file' 失败。先跑：" >&2
        echo "      python scripts/build-libsodium.py" >&2
        exit 1
    fi

    # ── libvpx：VP9 软解（同 libsodium 的逻辑：喂自己交叉编译的那份）────
    # vpxdec.rs 的 FFI 在 cfg(target_env="ohos") 下**无条件编译**，不设
    # VPX_LIB_DIR 时 build.rs 不发任何链接指令 → HAP 链接期报
    # undefined reference（vpx_codec_dec_init_ver 等）。产物由
    # scripts/build-vpx.sh 生成（arm64-linux-ohos 静态库，PIC）。
    VPX_DIR="$PROJECT_ROOT/core/third_party/vpx"
    if [ -f "$VPX_DIR/libvpx.a" ]; then
        # 同 SODIUM_LIB_DIR：必须 Windows 形式（D:/...），build.rs 原样发成
        # `cargo:rustc-link-search=native=<值>`。
        export VPX_LIB_DIR="$(to_win "$VPX_DIR")"
    else
        echo "  ✗ 找不到 $VPX_DIR/libvpx.a" >&2
        echo "    VP9 软解的 vpx_codec_* 符号会在链接期 undefined reference。先跑：" >&2
        echo "      bash scripts/build-vpx.sh" >&2
        exit 1
    fi

    # ── libopus：远端声音解码（0.4.35，audio.rs）──────────────────
    # 同 libvpx：产物由 scripts/build-opus.sh 生成（Makefile.unix 路径），
    # 不设 OPUS_LIB_DIR 时 build.rs 不发链接指令 → 链接期 undefined
    # reference（opus_decoder_create 等）。
    OPUS_DIR="$PROJECT_ROOT/core/third_party/opus"
    if [ -f "$OPUS_DIR/libopus.a" ]; then
        export OPUS_LIB_DIR="$(to_win "$OPUS_DIR")"
    else
        echo "  ✗ 找不到 $OPUS_DIR/libopus.a" >&2
        echo "    远端声音的 opus_decoder_* 符号会在链接期 undefined reference。先跑：" >&2
        echo "      bash scripts/build-opus.sh" >&2
        exit 1
    fi
}

# ── 防「build script 结果回放」───────────────────────────────
# cargo 会把 build script 的**执行结果**缓存成 build/<pkg>-<hash>/output，
# 并在它认为「没变」时直接回放这个文件 —— **不再执行脚本**。
#
# ⚠️ 本机实测（2026-09-20）：SODIUM_LIB_DIR 从「未设置」变成「已设置」，
#    cargo 依然回放了旧结果。于是 libsodium-sys 的决策仍是 Windows 预编译库，
#    而 build-core.sh 里那句 export 看起来完全生效。这个症状极具误导性：
#      ① cargo 输出里出现 "Compiling libsodium-sys"（看起来确实重编了）
#      ② 但塞进 build.rs 的探针一次都没执行过（说明脚本压根没跑）
#    没有这一层校验，就会一路走到 HAP 链接期才炸，报错还指向 C++ 侧。
#
# 做法：构建前看一眼**最近一次**的缓存决策，脏了就清指纹逼 cargo 重跑。
#   · 只看"最近一次"而不是全部：Sep 18 / 20:34 那些历史 build 目录天然写着 mingw，
#     全扫会每次都误报，于是每次都白重编一遍整条依赖链。
#   · 这只是**启发式**：cargo 实际复用哪个缓存取决于单元 hash，最权威的判据
#     始终是构建后的「③ 归档格式核验」（全量扫 .a 成员）—— 那一步不会漏。
#   · 只删 .fingerprint（小而快）：删指纹就足以让 cargo 重新编译并执行 build script。
#     build/ 目录不删（会被覆盖），它含 900+ 个源码拷贝文件，Windows 上删一次要几分钟。
sodium_cache_guard() {
    local newest="" f
    for f in "$RUSTDESK_SRC/target/$TARGET/release/build/libsodium-sys-"*/output \
             "$RUSTDESK_SRC/target/release/build/libsodium-sys-"*/output; do
        [ -f "$f" ] || continue
        if [ -z "$newest" ] || [ "$f" -nt "$newest" ]; then newest="$f"; fi
    done
    if [ -z "$newest" ]; then
        return 0   # 还没构建过，没有缓存可回放
    fi
    if grep -qE 'libsodium-sys-[0-9.]+.(mingw|msvc)' "$newest" 2>/dev/null; then
        echo "  ⚠️ libsodium-sys 最近一次的缓存决策指向 Windows 预编译库："
        echo "     $newest"
        echo "     这会把 102 个 COFF 目标文件打进 .a（HAP 链接期报 'not an ELF file'）。"
        echo "     → 清掉 libsodium-sys 的指纹缓存，逼 cargo 真正重跑它的 build script。"
        rm -rf "$RUSTDESK_SRC"/target/"$TARGET"/release/.fingerprint/libsodium-sys-* \
               "$RUSTDESK_SRC"/target/release/.fingerprint/libsodium-sys-*
    else
        echo "  libsodium 决策缓存: ✅ 最近一次指向外部 libsodium（$(basename "$(dirname "$newest")")）"
    fi
}

echo "═══ RDLink 核心交叉编译 ═══"
echo "  源码   : $RUSTDESK_SRC"
echo "  NDK    : $NDK"
echo "  目标   : $TARGET"
echo "  产物   : $DEST"
echo ""

check
setup_env
echo "  libsodium: $SODIUM_LIB_DIR"
echo "  libvpx   : $VPX_LIB_DIR"
echo ""

cd "$RUSTDESK_SRC"

if [ "${1:-}" = "--check" ]; then
    echo "── cargo check（只做类型/依赖检查，不产出 .a）──"
    cargo check -p "$CRATE" --target "$TARGET"
    echo ""
    echo "✅ check 通过。注意：这只证明**能编译**，不证明能链进 HAP ——"
    echo "   后者要跑 scripts/build-core.sh 出 .a 后重新构建 HAP 才知道。"
    exit 0
fi

sodium_cache_guard
echo ""

echo "── cargo build --release ──"
cargo build -p "$CRATE" --release --target "$TARGET"

ARTIFACT="$RUSTDESK_SRC/target/$TARGET/release/librustdesk_core.a"
if [ ! -f "$ARTIFACT" ]; then
    echo "" >&2
    echo "✗ 构建结束但没找到产物: $ARTIFACT" >&2
    echo "  检查 Cargo.toml 里 [lib] name 是否为 rustdesk_core（产物名由它决定）。" >&2
    exit 1
fi

mkdir -p "$(dirname "$DEST")"
cp "$ARTIFACT" "$DEST"

# ══ 产物核验 ════════════════════════════════════════════════
#
# 核验要回答三个问题，**任何一个不确定都不能算过**：
#   ① 它真是 aarch64 的目标文件吗？（不是的话装到真机是直接加载失败）
#   ② 契约里的 24 个 rdlink_* 符号一个不少吗？（少一个是链接期 undefined reference，
#      而报错位置在 C++ 侧，极容易误判成"工程写错了"）
#   ③ 核验工具本身真的跑到了吗？
#
# 第 ③ 条是本脚本踩过的最大坑：初版把 Git Bash 的 `/d/...` 路径直接喂给
# llvm-nm.exe，nm **静默无输出、不报错**，于是 24 个符号全被判成"缺失"，
# 得出"工程侧会链接失败"的错误结论。后来换成 to_win() 修好了路径，
# 又露出第二层：nm 的**退出码**在 set -euo pipefail 下能静默杀死脚本。
# 两次都是"不报错但结论错" —— 所以下面每一处都显式收集 rc / stderr，不靠隐式行为。

echo ""
echo "── 产物核验 ──"
SIZE_KB=$(( $(stat -c %s "$DEST") / 1024 ))
echo "  大小      : ${SIZE_KB} KB"

DEST_WIN="$(to_win "$DEST")"

# ── 选核验工具 ──────────────────────────────────────────────
# 优先 rust 工具链自带的 LLVM（与生产者同版本，rc=0、stderr 干净）；
# 找不到再退回 NDK 的（能用，但会刷版本代差告警，见下方分类处理）。
RUST_BIN_DIR=""
for d in "$RUSTUP_HOME"/toolchains/*/lib/rustlib/*/bin; do
    if [ -d "$d" ]; then RUST_BIN_DIR="$d"; break; fi
done

pick_tool() {
    if [ -n "$RUST_BIN_DIR" ] && [ -f "$RUST_BIN_DIR/$1" ]; then
        printf '%s' "$RUST_BIN_DIR/$1"
    else
        printf '%s' "$NDK/llvm/bin/$1"
    fi
}

NM="$(pick_tool llvm-nm.exe)"
READELF="$(pick_tool llvm-readelf.exe)"
LLVM_AR="$(pick_tool llvm-ar.exe)"

NM_VER="$("$NM" --version 2>/dev/null | grep -oE 'LLVM version [^ ]+' | head -1 || true)"
case "$NM" in
    "$RUST_BIN_DIR"/*) NM_SRC="rust 工具链（与 rustc 同版本）" ;;
    *)                 NM_SRC="NDK 自带（LLVM 15，与产物不同版本）" ;;
esac
echo "  核验工具  : $NM_SRC · ${NM_VER:-版本未知}"

SCRATCH="$(mktemp)"
NM_OUT="$(mktemp)"
NM_ERR="$(mktemp)"
TMPDIR_ARCH="$(mktemp -d)"
# ⚠️ 清理失败**不能**改写构建结论：本机的沙箱会拦 rm（safe-delete），trap 里
#    rm 失败会把脚本退出码污染成 1，让"构建成功"看起来像"构建失败"。
#    临时目录留着的代价远小于假失败——退出码以脚本主体的真实结果为准。
trap 'rm -rf "$TMPDIR_ARCH" "$SCRATCH" "$NM_OUT" "$NM_ERR" 2>/dev/null || true' EXIT

# ── ① 架构核验 ─────────────────────────────────────────────
# .a 是 ar 归档，**不能**直接 readelf（对归档静默取不到任何东西），
# 必须先解出一个成员对象再读它的 ELF 头。
# ⚠️ llvm-ar 没有 --output 选项，只能先 cd 进临时目录再解 ——
#    否则会把这 567 个 .o 全解到当前目录（也就是 rustdesk 源码树里）。
AR_RC=0
( cd "$TMPDIR_ARCH" && "$LLVM_AR" x "$DEST_WIN" ) >"$SCRATCH" 2>&1 || AR_RC=$?
FIRST_OBJ="$(find "$TMPDIR_ARCH" -name '*.o' 2>/dev/null | head -1 || true)"
if [ -z "$FIRST_OBJ" ]; then
    echo "  ✗ llvm-ar 没能从 $(basename "$DEST") 里解出任何成员对象（rc=$AR_RC）。" >&2
    echo "    llvm-ar: $LLVM_AR" >&2
    sed 's/^/    /' "$SCRATCH" | head -5 >&2
    exit 1
fi

RE_RC=0
HDR="$("$READELF" -h "$(to_win "$FIRST_OBJ")" 2>"$SCRATCH")" || RE_RC=$?
if [ "$RE_RC" -ne 0 ] || [ -z "$HDR" ]; then
    echo "  ✗ llvm-readelf 读不出成员对象的 ELF 头（rc=$RE_RC）。" >&2
    sed 's/^/    /' "$SCRATCH" | head -5 >&2
    exit 1
fi

CLASS_V="$(printf '%s\n' "$HDR" | grep -i 'Class:'   | head -1 | awk '{print $2}' || true)"
MACH_V="$( printf '%s\n' "$HDR" | grep -i 'Machine:' | head -1 | awk '{print $2}' || true)"
echo "  架构      : ${CLASS_V:-未取到} / ${MACH_V:-未取到}"
if [ "$CLASS_V" != "ELF64" ] || [ "$MACH_V" != "AArch64" ]; then
    echo "  ✗ 产物不是 ELF64/AArch64 —— 装到鸿蒙真机上会直接加载失败。" >&2
    echo "    检查 --target 是否写成 aarch64-unknown-linux-ohos（不是 host），" >&2
    echo "    以及 CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_* 是否真的生效。" >&2
    exit 1
fi

# ── ② 符号核验 ─────────────────────────────────────────────
HEADER="$PROJECT_ROOT/core/include/rustdesk_core.h"
if [ ! -f "$HEADER" ]; then
    echo "  ⚠️ 找不到契约头文件 $HEADER，跳过符号核验（无法确认契约完整性）。"
else
    WANT="$(grep -oE 'rdlink_[a-z0-9_]+[[:space:]]*\(' "$HEADER" \
            | sed 's/[[:space:]]*($//' | sort -u | tr -d '\r')"
    WANT_N="$(printf '%s\n' "$WANT" | grep -c . || true)"
    if [ "${WANT_N:-0}" -eq 0 ]; then
        echo "  ✗ 从头文件里解析不出任何 rdlink_* 符号。" >&2
        echo "    要么头文件被改坏了，要么上面那条解析正则与头文件写法不再匹配。" >&2
        echo "    这是一处**假阴性**风险点：解析不出来会让核验「看起来很干净」，所以必须硬失败。" >&2
        exit 1
    fi

    # ⚠️ 这里刻意把 nm 拆成独立一步（不接管道），并显式收集 rc ——
    #    让 nm 的退出码只影响 NM_RC，不再顺着管道把整个脚本带走。
    NM_RC=0
    "$NM" --defined-only "$DEST_WIN" >"$NM_OUT" 2>"$NM_ERR" || NM_RC=$?
    GOT="$(awk '$2 == "T" && $3 ~ /^rdlink_/ { print $3 }' "$NM_OUT" | sort -u | tr -d '\r')"
    GOT_N="$(printf '%s\n' "$GOT" | grep -c . || true)"

    if [ "${GOT_N:-0}" -eq 0 ]; then
        echo "  ✗ 在 $(basename "$DEST") 里读不到任何 rdlink_* 导出符号（nm rc=$NM_RC）。" >&2
        echo "    nm: $NM" >&2
        echo "    排查顺序：" >&2
        echo "      ① 路径是否 Windows 风格：$DEST_WIN" >&2
        echo "      ② nm 的 stderr（前 5 行）：" >&2
        sed 's/^/         /' "$NM_ERR" | head -5 >&2
        echo "      ③ src/ffi.rs 里的函数是否都带 #[no_mangle] 且为 pub extern \"C\"" >&2
        exit 1
    fi

    if [ "$NM_RC" -ne 0 ]; then
        echo "  ⚠️ llvm-nm 退出码 $NM_RC（符号表已读出 ${GOT_N} 个，结果不受影响）。"
        if grep -qE 'Unknown attribute kind|Not an int attribute|Invalid attribute group entry' "$NM_ERR" 2>/dev/null; then
            echo "     原因：nm 是 LLVM 15（NDK 自带），产物由 rustc 1.98.1 / LLVM 22 生成，"
            echo "     版本代差让它读不懂 attribute group。装 rust 侧工具可彻底消除："
            echo "       rustup component add llvm-tools-preview"
        else
            echo "     这不是已知的版本代差告警，请看一眼 stderr（前 5 行）："
            sed 's/^/       /' "$NM_ERR" | head -5
        fi
    fi

    MISSING="$(comm -23 <(printf '%s\n' "$WANT") <(printf '%s\n' "$GOT") | tr '\n' ' ' | sed 's/ *$//')"
    if [ -n "$MISSING" ]; then
        echo "  ✗ 契约要求 $WANT_N 个符号，实测只有 $GOT_N 个；缺少：$MISSING" >&2
        echo "" >&2
        echo "  契约（头文件）里的符号：" >&2
        printf '%s\n' "$WANT" | head -5 | sed 's/^/    /' >&2
        echo "  库里实际导出的符号：" >&2
        printf '%s\n' "$GOT" | head -5 | sed 's/^/    /' >&2
        echo "" >&2
        echo "  工程侧会在链接期报 undefined reference。检查 src/ffi.rs 是否漏了 #[no_mangle]。" >&2
        exit 1
    fi

    EXTRA="$(comm -13 <(printf '%s\n' "$WANT") <(printf '%s\n' "$GOT") | tr '\n' ' ' | sed 's/ *$//')"
    echo "  符号      : ✅ $WANT_N/$WANT_N 个 rdlink_* 导出齐全"
    # 反向也要看：库里多导出而契约没写的，通常是改了函数名却没同步头文件。
    if [ -n "$EXTRA" ]; then
        echo "  ⚠️ 库里有契约外的 rdlink_ 符号：$EXTRA（头文件是否需要同步？）"
    fi
fi

# ── ③ 归档格式核验 ─────────────────────────────────────────
# 这一关是专门为一次真实事故加的：libsodium-sys 在 Windows 宿主上做交叉编译时，
# 会把 crate 自带的 Windows x86-64 预编译库塞进链接，于是 102 个 COFF 成员被
# 打进本 .a。前面 ① 架构核验**发现不了** —— 它只抽查了一个成员，而那个恰好是 ELF。
# 症状要到 HAP 链接期才炸，报错还指向 C++ 侧（ld.lld: not an ELF file），极难定位。
# 所以这里必须**全量**扫一遍所有成员。
PROBE="$PROJECT_ROOT/scripts/probe-archive.py"
if [ -f "$PROBE" ]; then
    PY="${RDLINK_PYTHON:-python}"
    if command -v "$PY" >/dev/null 2>&1; then
        # ⚠️ 这一段踩过**两次**，都是"判据命令被静默带走"：
        #
        #   第 1 次：`VAR="$(cmd)"` 在 set -e 下会让**赋值语句本身**继承 cmd 的退出码。
        #     探针判定不通过时 rc=1，脚本当场退出，下面最有价值的诊断一行都打不出来，
        #     现场只剩一个光秃秃的 EXIT=1。
        #   第 2 次：紧接着那行 `printf | grep | sed`，grep 一行都没匹配到就 rc=1，
        #     pipefail 让整条管道非零 —— 脚本连一句提示都没有就退了。
        #     （上一版正是这么死的：EXIT=1，输出停在"符号 ✅ 24/24"。）
        #
        #   铁律：凡是被当作**判据**的命令，退出码必须显式收集；
        #         凡是被当作**诊断输出**的管道，末尾补 `|| true`。
        #
        # ⚠️ 这里的路径也必须 to_win：本机 python 是 Windows 原生程序，
        #    喂它 `/d/WorkBuddy/...` 会被解释成 `D:\d\WorkBuddy\...`，
        #    直接 "can't open file ..."（rc=2 —— 之前那次没头没脑的 EXIT=2 就是它）。
        PROBE_RC=0
        PROBE_OUT="$("$PY" "$(to_win "$PROBE")" "$DEST_WIN" --strict 2>&1)" || PROBE_RC=$?

        # 先分清"探针没跑起来"和"探针跑通了并报告非 ELF"——两者都给 rc≠0，
        # 但结论完全相反。分不清就会把工具故障误报成产物缺陷（假阳性）。
        if [ "$PROBE_RC" -ne 0 ] && ! printf '%s' "$PROBE_OUT" | grep -q '^成员总数'; then
            echo "  ✗ 归档探针没能运行（rc=$PROBE_RC），本次**无法判定**产物格式。" >&2
            echo "    $PY $(to_win "$PROBE")" >&2
            printf '%s\n' "$PROBE_OUT" | head -5 | sed 's/^/    /' >&2
            exit 1
        fi

        printf '%s\n' "$PROBE_OUT" | grep -E "^成员总数|^ +[0-9]+ " | sed 's/^/  /' || true

        if [ "$PROBE_RC" -ne 0 ]; then
            echo "  ✗ 归档里存在非 ELF 成员（上面按前缀族列出）——HAP 链接期会报 'not an ELF file'。" >&2
            echo "    两种已实测过的成因：" >&2
            echo "      a) 某个 C 依赖的 build.rs 用**宿主**判据决定目标构建方式" >&2
            echo "         （libsodium-sys / machine-uid 都犯过），于是编出了宿主的 COFF 目标文件；" >&2
            echo "      b) cargo 回放了 build script 的旧决策（环境变量变了它也没重跑），" >&2
            echo "         libsodium 的修复看起来生效、实际没进这次构建。" >&2
            echo "    排查：看 Cargo 输出里有没有 'Compiling libsodium-sys'，以及" >&2
            echo "      target/$TARGET/release/build/libsodium-sys-*/output 是否指向 mingw/msvc。" >&2
            echo "    处置：cargo clean -p libsodium-sys 后重跑本脚本（本脚本也自带缓存守卫）。" >&2
            exit 1
        fi
        MEMBERS="$(printf '%s\n' "$PROBE_OUT" | sed -n 's/^成员总数 *: *//p' | tr -d ' \r')"
        echo "  归档格式  : ✅ 全部成员均为 ELF（共 ${MEMBERS:-?} 个成员）"
    else
        echo "  ⚠️ 找不到 python，跳过归档格式核验（用 RDLINK_PYTHON 指定解释器）"
    fi
else
    echo "  ⚠️ 缺 $PROBE，跳过归档格式核验"
fi

echo ""
echo "✅ 完成。下一步：重新构建 HAP ——"
echo "   ① CMake 的『未找到 core/librustdesk_core.a』WARNING 必须消失（=真实核心已启用）；"
echo "   ② 链接期不能出现 undefined reference。"
echo ""
echo "   ⚠️ ② 不是走过场：本产物由 rustc 1.98.1 / LLVM 22 生成，而 HAP 侧链接器是"
echo "      NDK 的 lld（LLVM 15）。NM 已经证明 LLVM 15 读得懂这些 .o 的符号表，"
echo "      但**链接**不等于读符号表 —— 必须真跑一次 HAP 构建才算验过。"
