#!/usr/bin/env bash
# 0.4.36 临时：绕过 host-env.sh（其内部 spawn 在本会话被 SIGTERM），
# 手动注入与 host-env.sh 等价的环境后跑宿主单测。用完即删。
set -e
export RUSTUP_HOME="E:/dev-tools/rust/rustup"
export CARGO_HOME="E:/dev-tools/rust/cargo"
ZIGEXE="C:/Users/ABC/.workbuddy/binaries/python/envs/default/Lib/site-packages/ziglang/zig.exe"
SHIM="C:/Users/ABC/.workbuddy/binaries/zig/shim/dlltool.exe"
AREXE="E:/DevEcoStudio/DevEcoStudio/sdk/default/openharmony/native/llvm/bin/llvm-ar.exe"
LLEXE="E:/dev-tools/rust/rustup/toolchains/stable-x86_64-pc-windows-gnu/lib/rustlib/x86_64-pc-windows-gnu/bin/rust-lld.exe"
export RUSTFLAGS="-C dlltool=$SHIM -C link-self-contained=yes"
export CC_x86_64_pc_windows_gnu="$ZIGEXE cc"
export CFLAGS_x86_64_pc_windows_gnu="-target x86_64-windows-gnu -O2 -fno-sanitize=undefined"
export AR_x86_64_pc_windows_gnu="$AREXE"
export RANLIB_x86_64_pc_windows_gnu="$AREXE"
export CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER="$LLEXE"
export PATH="/c/Users/ABC/.workbuddy/binaries/zig/shim:$PATH"
cd "E:/dev-tools/src/rustdesk"
exec cargo test -p librustdesk_core --lib "$@"
