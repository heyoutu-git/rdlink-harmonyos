# M3 · Rust 核心接入（librustdesk_core.a）

目标：把 RDLink 的 Rust 核心交叉编译成 `core/librustdesk_core.a`，
让 `entry/src/main/cpp/CMakeLists.txt` 的自动探测生效（`RDLINK_CORE_ABSENT`
不再定义），HAP 里跑的是**真实核心**而不是桩。

本文只写**实测结论**，不写推测。所有"✅"都有对应的命令行输出可复现。

---

## 1. 三个子任务

| 子任务 | 内容 | 状态 |
|---|---|---|
| M3-1 | 依赖门控：让 `hbb_common` 能在 `aarch64-unknown-linux-ohos` 上编过 | ✅ |
| M3-2 | 写 FFI crate `libs/librustdesk_core`（24 个 `rdlink_*` C ABI） | ✅ |
| M3-3 | 交叉编译出 `.a`、放进 `core/`、HAP 链接通过 | ✅ |

---

## 2. M3-1 依赖门控

### 2.1 关键认识：鸿蒙的 `target_os` 也是 `"linux"`

`aarch64-unknown-linux-ohos` 的 `target_os` **是 `"linux"`**，身份靠
`target_env = "ohos"` 区分。所以源码里所有 `#[cfg(target_os = "linux")]`
都会把鸿蒙一起圈进去 —— 于是桌面图形栈（`wayland-*` / `x11` / `sctk`）
被误纳入编译范围。

**判据一律写成 `all(target_os = "linux", not(target_env = "ohos"))`。**

### 2.2 改动清单（`E:\dev-tools\src\rustdesk`）

| 文件 | 改动 |
|---|---|
| `libs/hbb_common/Cargo.toml` | `tokio-native-tls` / `tokio-tungstenite` / `tungstenite` 拆两份：非 ohos 保 `native-tls` feature，ohos 只留 `rustls-tls-*`。`sctk` / `x11` 收窄为 `cfg(all(target_os="linux", not(target_env="ohos")))` |
| `libs/hbb_common/src/lib.rs` | `pub use x11` 加 ohos 门控 |
| `libs/hbb_common/src/platform/linux.rs` | `use sctk::{...}`、`WaylandDisplayInfo`、`get_wayland_displays()` 加门控 |
| `libs/hbb_common/src/proxy.rs` | `tokio_native_tls` 引用、`ProxyError::NativeTlsError`、`TlsType::NativeTls` 分支加门控；rustls 失败后的兜底抽成 `after_rustls_failure()` 双实现（ohos 下直接 bail，不静默退回） |
| `libs/hbb_common/src/websocket.rs` | 同上（`TlsConnector` 引用、`get_connector` 的 NativeTls 分支、`MaybeTlsStream::NativeTls`） |
| `libs/hbb_common/src/config.rs` | `APP_HOME_DIR` / `get_home()` / `path::<P>()` / `log_path()` / `gen_id()` / `get_auto_id()` 并入移动端分支（鸿蒙沙箱里 `$HOME`、网卡 MAC 都不可依赖） |

**为什么切 rustls 是"有界改动"**：源码里 native-tls 只出现在 **rustls 失败后的回退分支**
（`proxy.rs:587`、`websocket.rs:134`），主路径本来就是 rustls。

### 2.3 结果

```
cargo check -p hbb_common --target aarch64-unknown-linux-ohos   # EXIT=0（3m29s）
```

反向确认非鸿蒙行为未受影响：

```
cargo tree --target x86_64-pc-windows-gnu -i native-tls        # 5 处，仍在
```

---

## 3. M3-2 FFI crate

### 3.1 两个新增 crate

| 路径 | 作用 |
|---|---|
| `libs/librustdesk_core` | `crate-type = ["staticlib"]`，只依赖 `hbb_common` |
| `libs/patched/machine-uid` | 修上游 build.rs 缺陷（见 §3.3） |

**分层约束**：`librustdesk_core` **只依赖 `hbb_common`**，不依赖根 crate。
根 crate 会拖进 `scrap`（采集）/ `enigo`（输入）/ `clipboard` 以及 wayland/x11，
在鸿蒙上全是编不过的桌面依赖。

### 3.2 FFI 契约（24 个符号）

| 状态 | 函数 |
|---|---|
| 已实现 | `core_init` / `core_deinit` / `core_version` / `get_my_id` / `get_uuid` / `regenerate_id` / `set_server_config` / `stop_service` / `svc_state` / `svc_last_reg_at` / `svc_last_error` / `string_free` |
| 明确返回 `E_NOT_IMPLEMENTED(5)` | `start_service`（信令注册）、会话/输入/画面/局域网发现相关 |

**两条硬规矩**：

1. **绝不伪造成功**。未实现就返回 `E_NOT_IMPLEMENTED`，不返回假值。
   ArkTS 侧据此把文案翻译成"本版本尚未支持"，而不是"点了没反应"。
2. **`svc_last_error` 返回机器可读 token**（`core_unavailable` / `not_initialized` /
   `idle` / `signaling_not_implemented` …），文案在 ArkTS 侧翻译 —— 便于断言与留痕。

其他实现要点：
- 全部函数套 `catch_unwind`（`ffi_guard`），防 Rust panic 穿越 C 边界导致 UB；
- `rdlink_string_free` 用 `CString::from_raw`（与 `into_raw` 同套分配器），**不能**用 `libc::free`；
- `core_init` 建目录后做**实测写入探针**确认可写，再注入 `APP_DIR` / `APP_HOME_DIR`，
  最后触发一次 `Config::get_id()` 落盘 —— 顺序有约束，因为 `CONFIG` 是 lazy_static，
  **首次访问就决定文件落点**。

### 3.3 ⚠️ 上游 `machine-uid` 的 build.rs 缺陷（已修）

```rust
// 上游 v0.3.0：用 `#[cfg(target_os = "windows")]` 决定是否编译 src/win.cpp
#[cfg(target_os = "windows")]
fn main() { Build::new().file("src/win.cpp").compile(...) }
```

**build script 的 `#[cfg(...)]` 描述的是宿主，不是目标。** 所以在 Windows 宿主上做
**任何**交叉编译都会去编 `src/win.cpp`，报：

```
src/win.cpp:1:10: fatal error: 'windows.h' file not found
```

修法（`libs/patched/machine-uid/build.rs`）：读 `CARGO_CFG_TARGET_OS`（描述目标）。

```rust
let target_os = std::env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
if target_os == "windows" {
    println!("cargo:rustc-link-lib=Kernel32");
    Build::new().file("src/win.cpp").compile("machine-uid");
}
```

通过根 `Cargo.toml` 的 `[patch."https://github.com/rustdesk-org/machine-uid"]` 接入。
**影响面**：所有 Windows 宿主交叉编译场景，不限于鸿蒙。

---

## 4. M3-3 交叉编译链路

### 4.1 三个脚本

| 脚本 | 职责 |
|---|---|
| `scripts/build-libsodium.py` | 交叉编译 libsodium → `core/third_party/libsodium/libsodium.a`；并把被改坏的 `libsodium-sys` 判据恢复成发布原文（§4.4、§4.8） |
| `scripts/build-core.sh` | 设好环境 → `cargo build -p librustdesk_core` → 复制到 `core/` → 三段核验 |
| `scripts/build-hap.sh` | 构建 HAP（直调 hvigorw，绕开 `devecocli` 的 ohpm 前置，§4.9）；`--verify` 再从 `.hap` 里反查 native 符号 |

跑法（从 C 依赖到最终交付物的完整顺序）：

```bash
python scripts/build-libsodium.py      # ① 备好 C 依赖（首次或 libsodium 变更后）
bash   scripts/build-core.sh           # ② 出 core/librustdesk_core.a
bash   scripts/build-hap.sh --verify   # ③ 构建 HAP 并核验符号真进了交付物
```

第 ③ 步的核验不是走过场：它回答的是"**符号到底有没有进最终 `.hap`**"，
而前两步只能证明"产物是对的"。这两件事必须分开证。

### 4.2 Windows 宿主的三个硬约束

1. **`CC_<target>` 必须直指 `clang.exe`**，不能指向 NDK 里的
   `aarch64-unknown-linux-ohos-clang` —— 后者是 `#!/bin/sh` 脚本，cc-rs 在 Windows 上执行不了。
   目标参数改由 `CFLAGS_<target>` 传。
2. **喂给 Windows 原生程序的路径必须是 `D:/...` 形式**。Git Bash 的 `/d/...` 会被原样透传，
   表现为**静默无输出**（这条踩过两次，见 §5）。
3. **`RUSTUP_HOME` / `CARGO_HOME` 必须显式设置**（本机 Rust 装在 E 盘、未写系统 PATH）。

### 4.3 核验三段（`build-core.sh` 末尾）

| 段 | 查什么 | 为什么必须 |
|---|---|---|
| ① 架构 | 解一个归档成员，`llvm-readelf -h` 看 `Class`/`Machine` | 架构错的库装到真机是直接加载失败 |
| ② 符号 | 头文件里的 24 个 `rdlink_*` 是否都在（`nm --defined-only`） | 少一个就是链接期 `undefined reference`，而报错位置在 C++ 侧，极易误判 |
| ③ **归档格式** | `probe-archive.py --strict` 全量扫 567 个成员是不是 ELF | ① 只抽查一个成员，**抓不到**"部分成员是 COFF"这类问题（真出过，见 §4.4） |

### 4.4 ⚠️ libsodium 事故：102 个 COFF 成员（本里程碑最隐蔽的坑）

**现象**：CMake 已正确找到 `.a`（走 `--whole-archive` 分支，无 `RDLINK_CORE_ABSENT` 警告），
但 HAP 在链接期报：

```
ld.lld: error: .../core/librustdesk_core.a(libsodium_la-aead_chacha20poly1305.o): not an ELF file
```

`probe-archive.py` 全量扫描给出定性：

```
成员总数  : 567
      465  ELF
      102  COFF/x86-64(PE32+)        ← 全部属于 libsodium（libsodium_la / libavx2_la / libsse2_la …）
```

**根因（两层）**：

1. `libsodium-sys 0.2.7` 的 `build.rs` 里：

   ```rust
   #[cfg(windows)]                       // ← 描述的是宿主，不是目标
   fn make_libsodium(...) -> PathBuf {
       // We don't build anything on windows, we simply linked to precompiled libs.
       get_lib_dir()                     // ← crate 自带的 mingw/win64/libsodium.a
   }
   ```

   只要 `SODIUM_LIB_DIR` **没被识别**，Windows 宿主做**任何**交叉编译都会走这支，
   把 Windows x86-64 的预编译库塞进链接。（与 §3.3 的 machine-uid 是**同一类**缺陷：
   **拿宿主判断目标**。）

2. 上游本来就留了绕开手段，而且**判据与宿主无关**。从 `.crate` 归档里取到的发布原文是：

   ```rust
   let lib_dir_isset = env::var("SODIUM_LIB_DIR").is_ok();   // 任何宿主都认
   ```

   设了 `SODIUM_LIB_DIR` 就走 `find_libsodium_env()`（用外部交叉编译的库），
   没设才落回 `make_libsodium()`。**也就是说上游不需要任何补丁就能支持我们的场景。**

   真正的问题是：**本机那份 `$CARGO_HOME/registry/src/` 源码被之前的会话改过**，
   判据被收窄成只认 android：

   ```rust
   let is_android = env::var("TARGET").map(|t| t.contains("android")).unwrap_or(false);
   let lib_dir_isset = is_android && env::var("SODIUM_LIB_DIR").is_ok();
   ```

   于是 `aarch64-unknown-linux-ohos` 被无视，回落到第 1 条那条路。
   两个独立来源相互印证了原文形态：`.crate` 归档里的 `build.rs`，以及本机那份
   `build.rs.bak`（改坏之前的备份）。

**排查过程为什么绕**：设了 `SODIUM_LIB_DIR` 却不生效时，第一反应是"cargo 没把环境变量传给
build script"。用最小 crate 实测排除了这个可能（build script 里
`env::var("SODIUM_LIB_DIR")` 返回 `Ok(...)`）。真正的线索是
`target/<triple>/release/build/libsodium-sys-*/output` —— **那是 cargo 记录的 build script
原始输出，是权威证据**。它里面出现了只有 `build_libsodium()` 才会发的
`cargo:include=` / `cargo:lib=` 两行，直接证明走错了分支。

### 4.5 为什么"修完还不生效"：cargo 回放了 build script 的缓存决策

打完补丁、`SODIUM_LIB_DIR` 也设了，产物**依旧**含 102 个 COFF。这一段是本里程碑最反直觉的地方。

**决定性实验**：给 `build.rs` 插一个探针（既发 `cargo:warning=`，也**追加写文件**）。
写文件是刻意的 —— "cargo 会不会显示 build script 的 warning"不可靠，但"有没有执行过"必须零歧义。

结果：

| 观察 | 说明 |
|---|---|
| 探针文件**不存在** | build script **压根没被执行** |
| `output` 内容却更新了 | cargo 把缓存里的**旧输出回放**进了新目录 |
| 回放的 `output` 里还指着一个刚被删掉的 `build/libsodium-sys-0b5712.../out` | 印证是回放而非重跑 |

**机制**：cargo 会把 build script 的**执行结果**缓存成 `build/<pkg>-<hash>/output`，
认为"没变"时直接回放，不再执行脚本。本机实测：`SODIUM_LIB_DIR` 从「未设置」变成「已设置」，
**cargo 依然回放了旧结果**。症状极具误导性 —— cargo 照旧打印
`Compiling libsodium-sys v0.2.7`（看起来确实重编了），而脚本里那句 `export` 看起来也完全生效。

**定位手法**：`output` 里出现 `make_libsodium()` 专有的 `cargo:include=` / `cargo:lib=`，
而**正确**结果只会有两行：

```
cargo:rustc-link-search=native=D:/WorkBuddy/.../core/third_party/libsodium
cargo:rustc-link-lib=static=sodium
```

**处置**：清掉该 crate 的 `.fingerprint`（只删指纹即可逼 cargo 重编并执行 build script；
`build/` 目录不必删 —— 它含 900+ 个源码拷贝文件，Windows 上删一次要几分钟）。
`build-core.sh` 已内置 `sodium_cache_guard()` 在构建前自检：
只看**最近一次**的缓存决策（全扫会命中最老的 mingw 记录而每次误报、白重编整条链），
脏了就自动清指纹，并明确打印它在做什么。

> ⚠️ `sodium_cache_guard()` 是**启发式**，不是判据。权威判据始终是构建后的
> 「③ 归档格式核验」—— 那一步全量扫 `.a`，不漏。

### 4.6 两个"伪故障"（都不是代码问题，但各吃掉一小时）

| 现象 | 真身 | 识别方法 |
|---|---|---|
| `could not execute ... build-script-build (never executed)` / `拒绝访问。 (os error 5)` | 杀软拦截**刚生成**的 build script exe，瞬时 | 重试即过。别去改代码、别去查权限 |
| `EXIT=2`，输出停在"符号 ✅ 24/24"，无任何报错 | 喂给 **Windows python** 的是 MSYS 路径 `/d/...`，被解释成 `D:\d\...` → `can't open file`（python 该错 rc=2） | 凡把路径交给 `python` / `clang.exe` / `llvm-nm.exe` / `cargo`，一律 `to_win()` |

### 4.7 核验段的"静默退出"——同一个坑踩了三次

| 第几次 | 位置 | 为什么静默 |
|---|---|---|
| 1 | `GOT="$(llvm-nm ... \| awk \| sort)"` | `set -euo pipefail` 下管道任一环非零即整体非零，且死在赋值语句上时连错误都不打印 |
| 2 | `PROBE_OUT="$(python probe.py ...)"` | 同上：探针 rc≠0 → 赋值语句即失败 → 当场退出，**诊断一行没打** |
| 3 | `printf ... \| grep -E ... \| sed` | grep 一行没匹配到就 rc=1 → pipefail 带走整条脚本，**连提示都没有** |

**成文规矩**（已写进 `build-core.sh` 注释）：

- 凡是被当作**判据**的命令，退出码必须**显式收集**（`RC=0; cmd || RC=$?`），绝不依赖隐式行为；
- 凡是被当作**诊断输出**的管道，末尾补 `|| true`；
- 探针类工具必须能区分"**工具没跑起来**"与"**跑通了并给出结论**"：
  两者都给 rc≠0，但结论相反。分不清就会把工具故障误报成产物缺陷（假阳性）。

### 4.8 修法：自编 libsodium + 恢复被改坏的判据

两件事都要做 —— 前者提供"正确的库"，后者保证"判据能认出它"。

1. **交叉编译一份自己的 libsodium**：`scripts/build-libsodium.py`。
   - 为什么不用上游 configure+make：libsodium 只有 autotools（无 CMakeLists），
     而本机 **没有 make**。改为按 `src/libsodium/Makefile.am` 的**权威源清单**驱动 clang
     （不手抄文件列表，避免漂移）。
   - 为什么可行：libsodium 源码里**一个 `#error` 都没有**（已 grep 确认），
     配置不全就降级；`HAVE_ALIGNED_MALLOC` / `HAVE_PAGE_PROTECTION` 由
     `sodium/utils.c` 依据 `HAVE_MMAP` / `HAVE_POSIX_MEMALIGN` / `HAVE_MPROTECT` 自推导。
   - aarch64 上编 **89 个 `.c`**（基础块 66 + `salsa20/ref` 1 + `!MINIMAL` 块 20 +
     `sysrandom` 1 + internal randombytes 1）；x86 的 SSE/AVX 变体全部跳过 ——
     它们在 `implementations.h` 里的注册被 `#ifdef HAVE_SSE2` 等挡住，**不编是一致的，不是缺失**。
   - 熵源走 `#ifdef __linux__` → `<sys/syscall.h>` 的**裸 syscall** 分支
     （实测 OHOS 有 `__NR_getrandom`），不依赖任何 libc 符号，对陌生平台最稳。
   - `SODIUM_STATIC` **不能定义**：它会把 `SODIUM_EXPORT_WEAK` 清空，从而关掉
     libsodium 的弱符号机制（`randombytes_set_implementation` 依赖它）。
     OHOS 是 ELF，该走 `visibility("default") + weak` 那支。

2. **把 registry 里被改坏的判据恢复成发布原文** —— 不打任何补丁。
   `scripts/build-libsodium.py` 的 `ensure_pristine_build_rs()` 负责这件事，幂等且可验证：

   - 从 `$CARGO_HOME/registry/cache/<源>/libsodium-sys-0.2.7.crate`（**归档原文，权威**）
     里读出 `build.rs`；
   - 与 registry 下已解包的当前内容比对，不一致就**整体覆盖**；
   - 扫全部 registry 副本（本机有两份 `rsproxy.cn-*`，都要处理）。

   > **为什么是"恢复"而不是"打补丁"**：上游原文本来就是对的
   > （`env::var("SODIUM_LIB_DIR").is_ok()`，**不看宿主**），我们的场景不需要任何改动。
   > 原稿按"打补丁"做，方向就错了 —— 那等于用一个"加一层自己的改动"去盖住
   > "源码被改坏"这个事实，还顺带把本机独有的差异固化进共享的 `$CARGO_HOME`。
   > **能恢复就不要打补丁**：恢复后行为与全世界其他用户完全一致，不引入私有语义。

   > ⚠️ 但"就地改依赖源码"这件事本身始终有风险：cargo 只校验 `.crate` 归档的 checksum，
   > **不校验已解包的源码**，所以这类改动会长期潜伏，也会在 `cargo clean` / 重新解包后
   > **静默消失**（改的方向是好是坏都一样）。因此 `build-core.sh` 的第 ③ 段核验必须保留：
   > 它把"判据又不对了"变成一条**明确报错**，而不是一个跑得起来、一链就炸的产物。

**结论（实测，三个阶段）**：

| 阶段 | 产物 |
|---|---|
| 修前 | 567 成员 = 465 ELF + **102 COFF/x86-64** |
| 打补丁后 | 554 成员 = **554 ELF** |
| **恢复上游原文后重跑** | 554 成员 = **554 ELF**，`build-core.sh` **EXIT=0** |

即 **"恢复原文 + 设 `SODIUM_LIB_DIR`" 就够了，补丁不是必需的** ——
这条由"恢复后重跑一次"实测确认，不是推断。

### 4.9 HAP 完整构建：绕开 `devecocli` 的 ohpm 前置

**坑**：`devecocli build --build-mode debug` 会在构建前**无条件**跑
`ohpm install --all`；而 ohpm 同步时会**先把 `oh_modules` 整体删掉再重建**，
一次触发 5000+ 个删除操作，撞上执行环境的批量删除保护：

```
ohpm WARN: EDELETE delete file ...\oh_modules\.ohpm\lock.json5 failed.
Error: [safe-delete][SAFE_DELETE_BULK_CONFIRM_REQUIRED] {"count":5916,"threshold":50}
ohpm install failed
Command failed with exit code 1: ... pm-cli.js install --all
```

`devecocli build --help` 只有 4 个选项，**没有**跳过依赖同步的开关。
（`targets` 里只有 1 个文件、`count` 却是 5916，说明后者是**回合内累计**计数，
即"已经在删、删到第 5916 个时被拦下"。）

⚠️ 判断"这是环境问题还是工程真坏了"的关键一步：**直接去看 `oh_modules` 有没有被破坏**。
本例实测两个依赖的 symlink 与实体都完好（`@ohos/hypium` / `@ohos/hamock`），
所以那次失败只是一次**多余的重新同步**，工程本身没事。

**解法：不走 `devecocli`，直接调 hvigorw。**
`ohpm install` 是 devecocli 自己加的前置，**hvigor 不跑它**；而构建本来就是 hvigor 干的活：

```bash
cd <工程根>
export NODE_HOME="E:/DevEcoStudio/DevEcoStudio/tools/node"
export DEVECO_SDK_HOME="E:/DevEcoStudio/DevEcoStudio/sdk"
"$NODE_HOME/node.exe" \
  "E:/DevEcoStudio/DevEcoStudio/tools/hvigor/bin/hvigorw.js" \
  assembleHap --mode module -p product=default -p buildMode=debug --no-daemon
```

hvigorw 只要求 `NODE_HOME`（或 PATH 里有 `node`），SDK 走 `DEVECO_SDK_HOME`；
签名配置直接读工程 `build-profile.json5` 的 `signingConfigs`，无需额外参数。

> 上面这条命令已固化为 **`bash scripts/build-hap.sh`**（加 `--verify` 会额外从 `.hap` 里
> 反查 native 符号）。脚本做了两项前置自检 —— DevEco 路径是否存在、`oh_modules` 是否缺依赖 ——
> 目的都是把"**环境没准备好**"和"**代码有错**"分开报，避免两者混成同一个失败。

**实测结果**（`EXIT=0`，全程无 error / fail / warn）：

```
@BuildNativeWithCmake     943 ms       ← CMake 重新 configure
@BuildNativeWithNinja     1 s 129 ms   ← 真实链接（含 --whole-archive）
@ProcessLibs              1 s 985 ms
@DoNativeStrip            389 ms
@PackageHap               2 s 547 ms
@PackingCheck             13 ms
@SignHap                  8 s 285 ms    ← 签名生效
BUILD SUCCESSFUL in 32 s 567 ms
```

> 判据：`SignHap` 有**秒级**耗时才代表真的签了；若它 4 ms 左右就结束，
> 说明签名配置没被读到，产出的是未签名 HAP。

**交付物核验**（从最终 `.hap` 里把 `.so` 解出来验，而不是只看构建日志）：

| 项 | 实测 |
|---|---|
| HAP 体积 | `entry-default-signed.hap` **5.84 MB**（桩版本 2.6 MB） |
| HAP 内 native 库 | `libs/arm64-v8a/libentry.so` 3.28 MB |
| 架构 | ELF64 / AArch64 / DYN |
| `rdlink_*` 导出 | **24 / 24**，逐条与 §3.2 契约一致 |
| `rdlink_*` 未定义 | **0** |

HAP 是 zip，直接 `unzip libs/<abi>/libentry.so` 出来即可验 ——
**"构建日志没报错"不等于"符号真进了交付物"**，这两件事要分开证。

---

## 5. 本里程碑的踩坑清单（按"教训"归类）

| 坑 | 表象 | 教训 |
|---|---|---|
| build script 里 `#[cfg(target_os=...)]` / `#[cfg(windows)]` | 交叉编译时编了宿主的 C 源 | **它描述宿主，不是目标。** 判目标读 `CARGO_CFG_TARGET_OS`。本里程碑栽了两次（machine-uid、libsodium-sys） |
| Windows 原生程序收到 `/d/...` 路径 | **不报错、静默无输出** | 静默失败比报错危险。凡是喂路径给 `clang.exe` / `llvm-nm.exe` / `cargo`，一律转成 `D:/...`；`mktemp -d` 建在 MSYS 挂载点（如 `/tmp/...`）时要用 `cygpath` |
| `GOT="$(nm ... \| awk \| sort \| tr)"` 静默终止脚本 | 符号全对，却 `EXIT=1` 且无任何输出 | `set -euo pipefail` 下**管道任一环非零即整体非零**；且死在赋值语句上时连错误都不打印。核验段必须显式收集 `rc` 与 `stderr` |
| 只抽查一个归档成员判架构 | 那一个恰好是 ELF，于是全库被判通过 | **全量**扫；核验要能证明"我确实跑到了"，也要能证明"我扫完了" |
| 凭空拍的门禁阈值 | `if len(sources) < 100: die()`，而实际正确值是 89 | 门禁要看**语义**（关键实现文件在不在），不要用猜来的数量 —— 猜错只会逼后来人调参数，抓不到真问题 |
| registry 源码可被就地改写 | 环境变量设了却"不生效" | cargo 不校验解包源码。遇到"行为与读到的源码不符"，先 **diff 多个 registry 副本**，再看 `build/*/output` |
| 用"打补丁"去盖住"依赖源码被改坏" | 补丁能跑通，但把**本机独有**的语义固化进了共享的 `$CARGO_HOME` | **能恢复就不要打补丁。** 先取权威原文（`.crate` 归档）确认"上游本来对不对"，再决定要不要改 —— 本例上游是对的 |
| 交叉编译卡在**工具链前置** | 报的是环境错误，读起来却像"工程坏了" | 先分辨"前置失败"还是"工程真坏"（本例 `oh_modules` 完好无损）。`devecocli` 的 ohpm 前置可整体换成 hvigorw（§4.9） |
| 只凭构建日志判"链接成功" | 日志不报错，但符号可能并没进交付物 | 交付物要**从产物里反查**：解出 `libentry.so` 数 `rdlink_*`。日志与产物是两件事 |

---

## 6. 验收状态与后续

### 6.1 本里程碑（M3）已完成 —— 逐条证据

| # | 判据 | 实测 |
|---|---|---|
| 1 | 依赖门控 | `cargo check -p hbb_common --target aarch64-unknown-linux-ohos` **EXIT=0**；另反向确认非鸿蒙目标 5 处不受影响（§2.3） |
| 2 | FFI 契约 | 24 个 `rdlink_*` 与 `core/include/rustdesk_core.h` **逐条一致**（§3.2） |
| 3 | 静态库产物 | `core/librustdesk_core.a` 13732 KB / ELF64-AArch64 / **24 符号** / **554 成员全 ELF**（§4.3、§4.8） |
| 4 | CMake 接入 | `CMakeCache.txt` 的 `entry_LIB_DEPENDS` 含 `-Wl,--whole-archive .../core/librustdesk_core.a`，**无 `RDLINK_CORE_ABSENT`** |
| 5 | 链接期 | `ninja` 独立链接 **EXIT=0**（命令行带 `-Wl,--no-undefined` + `-Wl,--fatal-warnings`）；HAP 完整构建 `BUILD SUCCESSFUL in 32s`（§4.9） |
| 6 | 交付物反查 | 从 `.hap` 解出的 `libentry.so`：ELF64/AArch64，**24/24** `rdlink_*` 导出、**0** 未定义（§4.9） |
| 7 | 离线校验回归 | `verify.js` **149 项断言全过**；`scan-secrets.js` **0 命中** |

### 6.2 尚未验证（如实标注）

> 真机验收标准（M0 定的）：`coreInit` 能在真机上成功打开并返回本机 ID，
> 而不是"cargo build 成功"。当前 24 个符号齐全、HAP 完整构建通过，
> 但**尚未**在真机上验证 `rdlink_core_init` 的返回值与 `get_my_id` 的实际取值。

### 6.3 后续里程碑（当前均返回 `E_NOT_IMPLEMENTED`）

| 项 | 关键点 |
|---|---|
| 信令注册 | `rendezvous_mediator`；`start_service` 的真实实现，`svc_state` 状态机驱动 UI |
| 会话 | `src/client.rs` 的握手与协商 |
| 画面 | `OH_NativeWindow` + 解码输出；`bind_surface` / `unbind_surface` |
| 局域网发现 | `rdlink_lan_peers` 现在返回如实空数组 `[]`，不是假数据 |
