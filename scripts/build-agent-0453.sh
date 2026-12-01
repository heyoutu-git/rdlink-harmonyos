#!/usr/bin/env bash
# 0.4.53: build librustdesk.dll (x86_64-pc-windows-gnu) with legacy-injection enigo
# Reuses the proven ohos-core host env (zig cc + rust-lld) + msys2 prebuilt vpx/aom/yuv.
set -x
export RUSTUP_HOME="E:/dev-tools/rust/rustup"
export CARGO_HOME="E:/dev-tools/rust/cargo"
export VCPKG_ROOT="E:/dev-tools/vcpkg"
export LIBCLANG_PATH="E:/dev-tools/llvm16/bin"
export BINDGEN_EXTRA_CLANG_ARGS="-IE:/dev-tools/llvm16/lib/clang/16/include -IE:/dev-tools/rust/clang-shim/include"
SHIM="C:/Users/ABC/.workbuddy/binaries/zig/shim/dlltool.exe"
export RDLINK_ZIG_EXE="C:/Users/ABC/.workbuddy/binaries/python/envs/default/Lib/site-packages/ziglang/zig.exe"
AREXE="E:/DevEcoStudio/DevEcoStudio/sdk/default/openharmony/native/llvm/bin/llvm-ar.exe"
LLEXE="E:/dev-tools/rust/rustup/toolchains/stable-x86_64-pc-windows-gnu/lib/rustlib/x86_64-pc-windows-gnu/bin/rust-lld.exe"
export AR_x86_64_pc_windows_gnu="E:/dev-tools/w64devkit/w64devkit/bin/ar.exe"
export RANLIB_x86_64_pc_windows_gnu="E:/dev-tools/w64devkit/w64devkit/bin/ranlib.exe"
export CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER="$LLEXE"
# cc crate: w64devkit gcc/g++ compile C/C++ sources (zig c++ lacks C++ std headers for gnu target)
export CC_x86_64_pc_windows_gnu="E:/dev-tools/w64devkit/w64devkit/bin/gcc.exe"
export CXX_x86_64_pc_windows_gnu="E:/dev-tools/w64devkit/w64devkit/bin/g++.exe"
export CFLAGS_x86_64_pc_windows_gnu="-O2 -Wno-incompatible-pointer-types -Wno-int-conversion -Wno-builtin-declaration-mismatch -fpermissive"
export CXXFLAGS_x86_64_pc_windows_gnu="-O2 -fpermissive"
# msys2 static C++/jpeg runtime for libyuv.a/libaom.a refs
export RUSTFLAGS="-C dlltool=$SHIM -C link-self-contained=yes -C link-arg=-LE:/dev-tools/vcpkg/installed/x64-windows-static/lib -C link-arg=-LE:/dev-tools/msys64/mingw64/lib -C link-arg=-lstdc++ -C link-arg=-ljpeg -C link-arg=-luuid -C link-arg=-lwicguid"

CARGO="E:/dev-tools/rust/rustup/toolchains/stable-x86_64-pc-windows-gnu/bin/cargo.exe"
# bypass rustup proxies entirely: a PATH-resolved 'rustc' triggers channel sync
# mid-build, which DELETES the toolchain while rustc is running (heap corruption)
export PATH="/e/dev-tools/rust/shim-bin:/e/dev-tools/w64devkit/w64devkit/bin:/e/dev-tools/rust/rustup/toolchains/stable-x86_64-pc-windows-gnu/bin:$PATH"
export RUSTC="E:/dev-tools/rust/rustup/toolchains/stable-x86_64-pc-windows-gnu/bin/rustc.exe"
cd E:/dev-tools/src/rustdesk
"$CARGO" build --release --lib --target x86_64-pc-windows-gnu --features flutter --offline
echo "BUILD_EXIT=$?"
ls -la target/x86_64-pc-windows-gnu/release/*.dll 2>/dev/null
