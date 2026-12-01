#!/usr/bin/env bash
# 宿主机验证环境（x86_64-pc-windows-gnu）——「不用真机也能验」这条通路的底座。
#
# 用法（**必须 source**，不能 `bash host-env.sh`，子 shell 里的 export 会丢）：
#   source scripts/host-env.sh
#   cd "$RDLINK_RUSTDESK_SRC" && cargo test -p librustdesk_core --lib
#
# 本机**没有任何系统 C 编译器 / MinGW / binutils / dlltool**，所以四个角色全靠隔离工具补齐：
#
#   | 角色     | 用什么                                      | 为什么不用系统工具 |
#   |---------|---------------------------------------------|------------------|
#   | C 编译器 | `zig cc -target x86_64-windows-gnu`         | 无 gcc/MinGW     |
#   | 归档器   | NDK 的 `llvm-ar.exe`                        | 无 ar            |
#   | 链接器   | 工具链自带 `rust-lld.exe` + 自包含 MinGW 库   | 无 gcc；rustc 自带 lld 与 crt2.o/libmingw32.a，配 -Clink-self-contained 即可独立链接 |
#   | dlltool  | 自编 shim（tools/host-shim/dlltool_shim.c）  | 无 dlltool；zig 有 `zig dlltool` 但不按 argv[0] 嗅探子命令（实测） |
#
# 三个必须记住的前提（踩过）：
#   1. `cargo check` **不跑 native-link**，过了 check 不代表能链接 —— 必须 test/run 才算数。
#   2. `ziglang` 的 wheel 把 zig.exe 放在 `Lib/site-packages/ziglang/`，**不在 `Scripts/`**。
#   3. 喂 rustc/cc 的路径用 `X:/...` 形式；MSYS 的 `/x/...` 会被解释成 `X:\x\...`。
#
# ⚠️ 变量命名两套并存，别混：
#   · cc-rs（CC/CFLAGS/AR/RANLIB）用小写下划线三元组 → `CC_x86_64_pc_windows_gnu`
#   · cargo 用大写下划线三元组            → `CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER`
#
# 可用环境变量覆盖：RDLINK_RUSTDESK_SRC / RDLINK_RUSTUP_HOME / RDLINK_CARGO_HOME /
#   RDLINK_STUDIO / RDLINK_PYVENV / RDLINK_ZIG_CACHE / RDLINK_SHIM_DIR

host_env_setup() {
    local target="x86_64-pc-windows-gnu"
    local triple_lc="${target//-/_}"     # cc-rs 用
    local triple_uc="${triple_lc^^}"     # cargo 用

    RDLINK_RUSTDESK_SRC="${RDLINK_RUSTDESK_SRC:-E:/dev-tools/src/rustdesk}"
    export RDLINK_RUSTDESK_SRC
    export RUSTUP_HOME="${RDLINK_RUSTUP_HOME:-E:/dev-tools/rust/rustup}"
    export CARGO_HOME="${RDLINK_CARGO_HOME:-E:/dev-tools/rust/cargo}"
    local studio="${RDLINK_STUDIO:-E:/DevEcoStudio/DevEcoStudio}"
    local venv="${RDLINK_PYVENV:-C:/Users/ABC/.workbuddy/binaries/python/envs/default}"

    # ── ① C 编译器：zig cc ────────────────────────────────────────────
    # wheel 位置不固定，两个候选都试 —— 只认一个是"换台机器就静默失败"的写法。
    local zig="" c
    for c in "$venv/Scripts/zig.exe" "$venv/Lib/site-packages/ziglang/zig.exe"; do
        if [ -e "$c" ]; then zig="$c"; break; fi
    done
    if [ -z "$zig" ]; then
        echo "✗ 未找到 zig（已试 Scripts/ 与 Lib/site-packages/ziglang/）" >&2
        echo "  安装：$venv/Scripts/pip.exe install ziglang" >&2
        return 1
    fi
    export RDLINK_ZIG_EXE="$zig"
    # zig 需要可写缓存目录；显式指到 managed 区，避免往用户目录写隐藏缓存。
    export ZIG_GLOBAL_CACHE_DIR="${RDLINK_ZIG_CACHE:-C:/Users/ABC/.workbuddy/binaries/zig/cache}"
    export ZIG_LOCAL_CACHE_DIR="${RDLINK_ZIG_CACHE_LOCAL:-C:/Users/ABC/.workbuddy/binaries/zig/cache-local}"
    mkdir -p "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR" 2>/dev/null || true
    # cc-rs 允许 CC 带参数（"zig cc"）；目标三元组通过 CFLAGS 传。
    #
    # ⚠️ `-O2 -fno-sanitize=undefined` **两个都不能省**（实测）：
    #    zig cc 在没有 -O 参数时**默认走 Debug 模式**，会给 C 代码插 UBSan 桩。
    #    后果不是编译报错，而是**链接期**才炸：
    #        rust-lld: error: undefined symbol: __ubsan_handle_nonnull_arg
    #        >>> referenced by .../zstd-sys-2.0.11+zstd.1.5.6/zstd/lib/dictBuilder/zdict.c:887
    #    而且报的是 zstd/ring 这些**第三方 C 代码**的符号，极易误判成"依赖有问题"。
    #    实测：平凡的 C 文件不加 -O 就有 2 个 `__ubsan` 引用，加 -O2 归零。
    #    -O2 让它走 ReleaseFast（不插桩、跑得也快）；-fno-sanitize=undefined 是显式兜底，
    #    防止将来 zig 改动「-O 级别 ↔ 插桩」的对应关系后又踩一次。
    export "CC_$triple_lc=$zig cc"
    export "CFLAGS_$triple_lc=-target x86_64-windows-gnu -O2 -fno-sanitize=undefined"

    # ── ② 归档器：NDK 的 llvm-ar ──────────────────────────────────────
    # zstd-sys 等编完 C 要打归档；缺了报 "Failed to find tool. Is `ar` installed?"。
    local ar="$studio/sdk/default/openharmony/native/llvm/bin/llvm-ar.exe"
    if [ -e "$ar" ]; then
        export "AR_$triple_lc=$ar"
        export "RANLIB_$triple_lc=$ar"
    else
        echo "⚠️ 未找到 llvm-ar（$ar）；若报 \"Is \`ar\` installed?\" 就是这里" >&2
    fi

    # ── ③ 链接器：工具链自带 rust-lld + 自包含 MinGW ───────────────────
    local lld="$RUSTUP_HOME/toolchains/stable-$target/lib/rustlib/$target/bin/rust-lld.exe"
    if [ -e "$lld" ]; then
        export "CARGO_TARGET_${triple_uc}_LINKER=$lld"
    else
        echo "⚠️ 未找到 rust-lld（$lld）—— 链接会回落到本机不存在的 gcc" >&2
    fi

    # ── ④ dlltool shim（raw-dylib 必需）───────────────────────────────
    # getrandom 0.3 对 bcryptprimitives 用 `kind="raw-dylib"`，rustc 对**非 MSVC** 的
    # windows 目标必调 dlltool 生成导入库 → 本机没有 →
    #   error calling dlltool 'dlltool.exe': program not found
    # zig 自带 `zig dlltool`(=llvm-dlltool)，但不按 argv[0] 嗅探子命令（实测），
    # 故用 zig cc 编一个小 exe 把 "dlltool" 作为首参插进去。
    local shim_dir="${RDLINK_SHIM_DIR:-C:/Users/ABC/.workbuddy/binaries/zig/shim}"
    local shim_exe="$shim_dir/dlltool.exe"
    local shim_src
    shim_src="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tools/host-shim/dlltool_shim.c"
    if [ ! -e "$shim_exe" ]; then
        if [ ! -e "$shim_src" ]; then
            echo "✗ 找不到 shim 源码：$shim_src" >&2
            return 1
        fi
        mkdir -p "$shim_dir" || return 1
        echo "  · 首次构建 dlltool shim → $shim_exe"
        if ! "$zig" cc -target x86_64-windows-gnu -O2 -o "$shim_exe" "$shim_src"; then
            echo "✗ dlltool shim 构建失败" >&2
            return 1
        fi
    fi
    # ⚠️ 用 RUSTFLAGS 而不是 CARGO_TARGET_..._RUSTFLAGS 的差别：
    #    前者**连 build script 一起改**（它们同样要链接、同样可能需要 dlltool），
    #    这正是我们要的。两个 -C 之间用空格分隔。
    export RUSTFLAGS="${RUSTFLAGS:-} -C dlltool=$shim_exe -C link-self-contained=yes"
    # 同时放进 PATH：rustc 在 -C dlltool 缺失时会回落到 PATH 上的 `dlltool`，双保险。
    case ":$PATH:" in
        *":$shim_dir:"*) ;;
        *) export PATH="$shim_dir:$PATH" ;;
    esac

    echo "  · 宿主环境: zig cc + NDK llvm-ar + rust-lld(self-contained) + dlltool shim"
    echo "  · 目标    : $target"

    host_env_repair_build_scripts
    return 0
}

# ── ⑤ 预检：修复"ACL 异常 / 缺短名硬链接"的 build script 可执行文件 ──────
#
# 症状（实测，卡了整整一轮）：
#   error: failed to run custom build command for `winapi v0.3.9`
#   Caused by: could not execute process `...\build-script-build` (never executed)
#   Caused by: 拒绝访问。 (os error 5)
#
# 根因不是代码、也不是杀软误杀，而是**文件 ACL**：
#   正常文件继承父目录的 `Authenticated Users:(I)(M)` + `Users:(I)(RX)`（含执行权）；
#   出问题的文件却是**非继承**的显式 ACL：`Everyone:(R)` + `BUILTIN\Administrators:(F)`
#   —— 当前用户只有读权，没有执行权 → CreateProcess 直接 ACCESS_DENIED。
#   判别命令：`icacls <exe>`，看有没有 `(I)`（继承标记）。
#
# 另一个必须一起处理的点：cargo 会在**编译时**把长名产物
# `build_script_build-<hash>.exe` **硬链接**成短名 `build-script-build.exe` 再执行。
#   若短名缺失（或硬链接失败），而编译产物又是"新鲜"的（cargo 不会重编），
#   那么任何重试都不会把它补回来 —— 表现为**稳定复现**、清 target 也没用的同一处失败。
#   判据：正常目录里两个名字**链接数为 2**（`ls -la` 第二列），异常的只有长名、链接数 1。
#
# 本函数只处理"长名在、短名不在"这一种签名，代价是纯 stat（不 spawn 进程），
# 因此每次 source 都跑也不心疼。
host_env_repair_build_scripts() {
    local root="$RDLINK_RUSTDESK_SRC/target/debug/build"
    if [ ! -d "$root" ]; then
        return 0
    fi
    local fixed=0 d long short
    for d in "$root"/*/; do
        long="$(ls "$d"build_script_build-*.exe 2>/dev/null | head -1)"
        [ -n "$long" ] || continue
        short="${d}build-script-build.exe"
        [ -e "$short" ] && continue
        # 命中：补硬链接 + 重置 ACL（/reset 让它重新继承父目录的 ACE）
        if ln "$long" "$short" 2>/dev/null; then
            icacls "$short" /reset >/dev/null 2>&1 || true
            icacls "$long" /reset >/dev/null 2>&1 || true
            fixed=$((fixed + 1))
        fi
    done
    if [ "$fixed" -gt 0 ]; then
        echo "  · 修复了 $fixed 个 build script（补短名硬链接 / 重置 ACL）"
    fi
    return 0
}

host_env_setup
