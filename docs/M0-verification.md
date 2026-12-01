# M0 可行性验证报告 —— 鸿蒙端复用 RustDesk Rust 核心

- 文档状态：**已完成（结论可执行）**
- 验证环境：本机 Windows + Git Bash，**无 DevEco Studio / 无 HarmonyOS SDK / 无 OHOS NDK / 无 gcc**
- 原始证据：`docs/evidence/01-hbb_common-cross-check-ohos.log`（未删改的完整命令输出，`EXIT=101`）
- 关联风险项：R-02（核心能否复用）、R-03（构建链能否搭起来）

---

## 1. 一句话结论

**R-02 从"高风险不确定"降级为"有明确改造清单的工程任务"。**

理由：鸿蒙目标三元组 `aarch64-unknown-linux-ohos` 的 rust-std **在稳定版 Rust 1.98.1 上已随
`rustup target add` 直接可用**，不需要 nightly、不需要 `-Zbuild-std`（后者是自研交叉编译最主要的
不可控来源）。同时 `cargo check` 在失败前已成功编译 **52 个 crate**，证明这条编译链路本身是通的。

剩下的两个硬失败点（`ring`、`openssl-sys`）成因明确、修法确定，且**都属于"环境与依赖门控"问题，
不属于"鸿蒙不能用"**。R-03 的结论是：交叉编译必须在 Linux + OHOS NDK 环境下完成，本机不具备条件。

> **后续进展（2026-09-21）**：R-02 与 R-03 **均已消除** —— 真实核心已交叉编译成功并链进 HAP，
> 最终 `.hap` 里可验出 24 个 `rdlink_*`（全过程见 `docs/M3-core-bringup.md`）。
> 本报告**保留原始结论与证据、不改写历史判定**；有变化的部分在 §3、§5 就地标注。

---

## 2. 已验证事实

### 2.1 工具链与目标可用性

| 项 | 结果 |
|---|---|
| rustc | `1.98.1`（托管于 `E:\dev-tools\rust\rustup`，需显式设置 `RUSTUP_HOME` / `CARGO_HOME`） |
| 目标三元组 | `aarch64-unknown-linux-ohos` |
| `rustup target add aarch64-unknown-linux-ohos` | **成功**（rust-std 已就位） |
| 是否需要 nightly / `-Zbuild-std` | **不需要** —— 这是本次验证最重要的收益 |

> 为什么这一条最关键：若 OHOS 的 std 只能靠 `-Zbuild-std` 自举，就必须锁定 nightly 版本、
> 自行编译 core/alloc/std 全套，任何上游 crate 的 MSRV 变动都会破坏构建。现在这条风险不存在了。

### 2.2 编译进展

```
cargo check -p hbb_common --target aarch64-unknown-linux-ohos
```

- 成功编译 52 个 crate（`libc` / `serde` / `regex` / `rustix` / `crossbeam-utils` / `typenum` …）
- 在 `ring` 与 `openssl-sys` 两个 `build.rs` 处失败 → `EXIT=101`

### 2.3 失败点一：`ring v0.17.14` —— 缺 C 编译器

```
warning: ring@0.17.14: Compiler family detection failed due to error:
         ToolNotFound: Failed to find tool. Is `cc` installed?
error: failed to run custom build command for `ring v0.17.14`
  process didn't exit successfully: `...\ring-bc5e492c50f9270d\build-script-build` (exit code: 1)
error occurred in cc-rs: Failed to find tool. Is `cc` installed?
```

**性质**：`cc-rs` 在为目标三元组选编译器时，按约定名（`aarch64-unknown-linux-ohos-clang` /
`cc`）查找，本机一个都没有。

**修法**：由 OHOS NDK 提供交叉编译器，并显式告知 cargo / cc-rs：

```bash
export OHOS_NDK=/path/to/ohos-sdk/native
export CC_aarch64_unknown_linux_ohos="$OHOS_NDK/llvm/bin/aarch64-unknown-linux-ohos-clang"
export AR_aarch64_unknown_linux_ohos="$OHOS_NDK/llvm/bin/llvm-ar"
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER="$OHOS_NDK/llvm/bin/aarch64-unknown-linux-ohos-clang"
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_RUSTFLAGS="-L$OHOS_NDK/sysroot/usr/lib/aarch64-linux-ohos"
```

**风险等级**：低。这是标准交叉编译配置，无代码改动。

### 2.4 失败点二：`openssl-sys v0.9.104` —— 找不到 OpenSSL 与 sysroot

```
Could not find directory of OpenSSL installation, and this `-sys` crate cannot proceed
without this knowledge. ... you can set the `OPENSSL_DIR` environment variable
$HOST = x86_64-pc-windows-gnu
$TARGET = aarch64-unknown-linux-ohos
```

**性质**：`openssl-sys` 需要目标平台的 OpenSSL 头文件与库，本机没有（也不该有）。

**两条修法（按推荐度排序）**：

1. **切到 `rustls`**（推荐）。RustDesk 的部分依赖把 TLS 实现写死为 `native-tls`/`openssl`。
   在鸿蒙上没有"系统 OpenSSL"这回事，用纯 Rust 的 `rustls` 可以彻底摆脱
   `-sys` 类依赖与 pkg-config 交叉配置的全部门槛 —— 这是移动端/嵌入式平台的通行做法。
   代价：需要改 `hbb_common` 的 feature 组合，属可控的依赖调整。
2. **为 OHOS 预编译 OpenSSL**。设置 `OPENSSL_DIR` + `PKG_CONFIG_ALLOW_CROSS=1` +
   `PKG_CONFIG_SYSROOT_DIR`。可行，但要为 OHOS 单独编译并长期维护 OpenSSL 产物。

**风险等级**：中。方案 1 是依赖替换（可能牵出更多 `native-tls` 引用），需要在一个能编译的环境里迭代。

### 2.5 附带的架构问题：`wayland-*` 被错误纳入

编译日志中出现 `wayland-backend v0.3.11`、`wayland-client v0.31.11`、`wayland-scanner v0.31.7`、
`wayland-sys v0.31.7`。

**成因**：这些 crate 的依赖门控写的是 `cfg(target_os = "linux")`，而**鸿蒙的 `target_os` 也是 `linux`**
（OHOS 的身份由 `target_env = "ohos"` 区分）。于是 Wayland 这套"桌面 Linux 图形栈"被当成
鸿蒙的依赖关系拉进来了。

**后果**：即便当前它只是"多编译几个 crate"，后续在高版本 Rust 中若出现
`cfg` 语义变化或这些 crate 要求更高的 `cc` 特性，就会变成新的构建阻塞；更糟的是，它可能
在链接期引入对 `libwayland-*` 的 `-l` 依赖，而鸿蒙上并不存在这些库。

**修法**：把 Linux 桌面相关的依赖门控从

```toml
[target.'cfg(target_os = "linux")'.dependencies]
```

收窄为

```toml
[target.'cfg(all(target_os = "linux", not(target_env = "ohos")))'.dependencies]
```

**风险等级**：低，但**必须在 M0 收尾前做完** —— 分类（clean）比事后排查链接错误便宜得多。

### 2.6 复测（2026-09-20）：失败点一已解除，失败点二不变

M0 首测时本机**无 OHOS NDK**（§2.3 的成因就是"一个 C 编译器都没有"）。DevEco Studio
装好后 NDK 随之就位，故重跑同一命令复测，结论有实质变化：

```bash
# NDK 位于 <Studio>/sdk/default/openharmony/native
export CC_aarch64_unknown_linux_ohos="$NDK/llvm/bin/clang.exe"
export CFLAGS_aarch64_unknown_linux_ohos="--target=aarch64-linux-ohos --sysroot=$NDK/sysroot -D__MUSL__"
export AR_aarch64_unknown_linux_ohos="$NDK/llvm/bin/llvm-ar.exe"
cargo check -p hbb_common --target aarch64-unknown-linux-ohos
```

| 失败点 | M0 首测 | 2026-09-20 复测 |
|---|---|---|
| **`ring v0.17.14`** | ❌ `ToolNotFound: Is cc installed?` | ✅ **编过**（日志中已 `Compiling ring v0.17.14`，无 cc 相关报错） |
| **`openssl-sys v0.9.104`** | ❌ 找不到 OpenSSL | ❌ **仍失败**（原样），`EXIT=101` |
| `wayland-*` 误入 | 存在 | ❌ **仍存在**（`wayland-client` / `wayland-backend` / `wayland-sys` 仍在编译列表里） |

**⚠️ 复测发现的新细节（M0 §2.3 的推荐配置在 Windows 上跑不通）**：
NDK 里的 `aarch64-unknown-linux-ohos-clang` **不是可执行文件，而是 `#!/bin/sh` 脚本**：

```sh
#!/bin/sh
SOURCE=$(dirname -- "$( readlink -f -- "$0"; )")
exec $SOURCE/clang -target aarch64-linux-ohos --sysroot=$SOURCE/../../sysroot -D__MUSL__
```

Windows 上 cc-rs 无法执行它（无扩展名 + 需要 sh）。**必须直指 `clang.exe`，把目标参数
改由 `CFLAGS_*` 传入** —— 即上表命令里的写法。实测可产出正确目标文件：

```
$NDK/llvm/bin/llvm-readelf.exe -h probe.o
  Class:   ELF64
  Machine: AArch64
```

因此 §2.3 的"修法"一节在 **Windows 宿主**下应按上表调整；Linux 宿主可直接用脚本包装器。

**`openssl-sys` 的引入路径已查清**（`cargo tree -i openssl-sys`）：

```
openssl-sys ← native-tls ← tokio-native-tls ← hbb_common（直接依赖）
                          ← tokio-tungstenite / tungstenite（native-tls feature）
```

而**源码里 native-tls 只出现在回退分支**：

- `src/proxy.rs:587` — `"Falling back to native-tls for HTTPS proxy server."`（rustls 先试）
- `src/websocket.rs:134` — `"WebSocket connection with rustls-tls failed, try native-tls"`（同上）

即 **rustls 是主路径，native-tls 是兜底**。这让 §2.4 的方案 1（切 rustls）从"可能牵出更多引用"
降级为**有界改动**：只需在 `target_env = "ohos"` 下把这两个回退分支 cfg 掉，并收窄
`Cargo.toml` 里 `native-tls` 相关 feature。

---

## 3. 风险项结论

| 风险 | 原等级 | 现等级 | 结论 |
|---|---|---|---|
| **R-02** 核心无法复用，导致必须重写协议栈 | 高 | **已消除**（2026-09-21） | `librustdesk_core.a` 已产出并成功链进 HAP，最终 `.hap` 里可验出 24 个 `rdlink_*`（证据见 `docs/M3-core-bringup.md` §6.1）。`ring` 通过、`openssl-sys` 由依赖门控收窄 feature 绕开 |
| **R-03** 构建链无法在开发机上搭起来 | 中 | **已消除** | NDK 随 DevEco 就位，交叉编译器可用（§2.6 实测 ELF64/AArch64）。**Windows 宿主需按 §2.6 调整 `CC_*` 写法**（NDK 包装器是 sh 脚本） |
| 新增：`wayland-*` 误入 | — | **已消除**（2026-09-21） | 门控已补成 `all(target_os = "linux", not(target_env = "ohos"))`，见 §2.5 与 `docs/M3-core-bringup.md` §2.2 |

---

## 4. 对 M1 的直接影响（已落地）

M0 结论直接改变了 M1 的构建设计：

**`entry/src/main/cpp/CMakeLists.txt` 刻意设计成"缺少 `core/librustdesk_core.a` 也能构建成功"**，
此时定义 `RDLINK_CORE_ABSENT`，`napi_init.cpp` 里所有核心调用返回明确的失败值
（`rc != 0` / 空串），**绝不伪造成功**。

这样做的收益：

- M1 的全部 UI、服务层、留痕逻辑、离线校验都能在核心尚未就绪时继续推进与验证，
  不会被 R-02 的改造进度阻塞；
- 桩构建的行为是可解释的（`coreInit` 返回非 0 → 页面走 FR-01-1 错误页，
  文案为"本次构建未包含远程控制核心"），而不是"点连接毫无反应"这种无从排查的状态；
- 核心接入后只需放入静态库、重跑构建，不需要改任何 ArkTS 代码。

---

## 5. 尚未验证的部分（如实标注）

本报告**没有**声称验证以下内容，它们必须在具备 OHOS NDK 的环境中完成：

1. ~~`ring`~~ ✅ **已验证通过**（§2.6）；~~`openssl-sys`~~ ✅ **已解除** ——
   M3-1 的依赖门控把 `native-tls` 相关 feature 收窄、两条回退分支 cfg 掉，主路径走 rustls，
   随后 `cargo check` / `cargo build --target aarch64-unknown-linux-ohos` 均 **EXIT=0**
   （详见 `docs/M3-core-bringup.md` §2）；
2. ~~`librustdesk_core.a` 与 HAP 能否成功链接、是否出现未定义符号~~ ✅ **已验证**
   （2026-09-21）：链接命令行带 `-Wl,--no-undefined -Wl,--fatal-warnings` 仍 **EXIT=0**；
   HAP 完整构建 `BUILD SUCCESSFUL`；从最终 `.hap` 里解出的 `libentry.so` 中
   **24/24** 个 `rdlink_*` 已导出、**0** 个未定义；
3. ~~静态库的 OHOS 编译产物能否被 `aarch64-unknown-linux-ohos-clang` 与
   HAP 的链接器同时接受（ABI / `soname` / `-llog` 之类隐含依赖）~~ ✅ **已验证**
   （2026-09-21）：`.a` 的 554 个成员**全部**为 ELF64/AArch64（期间修掉过一次
   102 个 COFF 成员的混入，根因是 build script 拿宿主判断目标 ——
   见 `docs/M3-core-bringup.md` §4.4）；HAP 侧由 NDK 的 lld（LLVM 15）链接成功；
4. `napi_threadsafe_function` 在真机上的跨线程派发行为（M2 的验证项）—— **仍待真机验证**。

第 3 条是最可能在 M0/M1 交界处冒出来的问题：**静态库编译通过 ≠ 能链进 HAP**。
因此 M0 的验收标准定为"`librustdesk_core.a` 能在真机上被 `coreInit` 成功打开
并返回本机 ID"，而不是"cargo build 成功"。

> 截至 2026-09-21：这条标准的**前半段已完成** —— `.a` 确实能链进 HAP
> （上面第 2/3 条，最终 `.hap` 里可验出 24 个 `rdlink_*`）；
> **后半段仍未完成** —— 尚未在真机上验证 `coreInit` 的返回值与 `get_my_id` 的实际取值。

---

## 6. 复现方式

```bash
export RUSTUP_HOME=E:/dev-tools/rust/rustup
export CARGO_HOME=E:/dev-tools/rust/cargo
cd E:/dev-tools/src/rustdesk
rustc --version                                  # 1.98.1
rustup target list --installed | grep ohos        # aarch64-unknown-linux-ohos
cargo check -p hbb_common --target aarch64-unknown-linux-ohos   # EXIT=101（预期）
```

完整输出见 `docs/evidence/01-hbb_common-cross-check-ohos.log`。
