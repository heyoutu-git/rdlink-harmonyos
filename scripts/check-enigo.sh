#!/usr/bin/env bash
# quick syntax check of the modified enigo crate (host gnu toolchain)
set -x
export RUSTUP_HOME="E:/dev-tools/rust/rustup"
export CARGO_HOME="E:/dev-tools/rust/cargo"
export RUSTC="E:/dev-tools/rust/rustup/toolchains/stable-x86_64-pc-windows-gnu/bin/rustc.exe"
export PATH="/e/dev-tools/rust/shim-bin:/e/dev-tools/w64devkit/w64devkit/bin:/e/dev-tools/rust/rustup/toolchains/stable-x86_64-pc-windows-gnu/bin:$PATH"
cd /e/dev-tools/src/rustdesk
"E:/dev-tools/rust/rustup/toolchains/stable-x86_64-pc-windows-gnu/bin/cargo.exe" check -p enigo --offline
echo "CHECK_EXIT=$?"
