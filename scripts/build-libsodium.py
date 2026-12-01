#!/usr/bin/env python3
"""交叉编译 libsodium → core/third_party/libsodium/libsodium.a

════════════════════════════════════════════════════════════════════
为什么必须自己编，而不是让 libsodium-sys 去编（根因）
════════════════════════════════════════════════════════════════════
hbb_common 依赖 sodiumoxide → libsodium-sys 0.2.7。后者的 build.rs 写着：

    #[cfg(windows)]
    fn make_libsodium(_: &str, _: &Path, _: &Path) -> PathBuf {
        // We don't build anything on windows, we simply linked to precompiled libs.
        get_lib_dir()      // ← 返回 crate 自带的 mingw/win64/libsodium.a
    }

build script 是在**宿主**上编译的，`#[cfg(windows)]` 描述的是宿主而不是目标。
于是在 Windows 上做**任何**交叉编译（包括 --target aarch64-unknown-linux-ohos），
libsodium-sys 都会把 crate 里那份 **Windows x86-64 预编译库**塞进链接。
后果是 102 个 COFF 目标文件被打进 librustdesk_core.a，HAP 链接期报：

    ld.lld: error: librustdesk_core.a(libsodium_la-aead_chacha20poly1305.o): not an ELF file

⚠️ 这与 libs/patched/machine-uid 的 build.rs 缺陷是**同一类**：
   用宿主判据（`#[cfg(target_os=...)]` / `#[cfg(windows)]`）决定**目标**的构建方式。
   凡是在 build script 里见到这类 cfg，都要先问一句"它描述的是谁"。

════════════════════════════════════════════════════════════════════
为什么是"手工驱动 clang"而不是上游 configure + make
════════════════════════════════════════════════════════════════════
libsodium 发行版只有 autotools（没有 CMakeLists.txt），而本机 Windows 上没有 make
（configure 是 sh 脚本、Git Bash 能跑，但 make 不存在）。所以这里直接按
`src/libsodium/Makefile.am` 的**权威源清单**驱动 clang。

关键判断：为什么"手工编"在这里是安全的 ——
  · libsodium 源码里**一个 #error 都没有**（已 grep 确认），属于"配置不全就降级"的风格；
  · 平台相关的宏要么自推导（`HAVE_ALIGNED_MALLOC`/`HAVE_PAGE_PROTECTION` 由
    sodium/utils.c 依据 HAVE_MMAP/HAVE_POSIX_MEMALIGN/HAVE_MPROTECT 自己算），
    要么靠编译器内置宏自动生效（getrandom 那条路靠 `#ifdef __linux__`）；
  · x86 专用文件在 aarch64 上本来就该跳过：它们在 `implementations.h` 里的注册
    被 `#ifdef HAVE_SSE2` / `HAVE_AVX2` 挡住，不编它们是**一致**的，不是缺失。

════════════════════════════════════════════════════════════════════
产物怎么接进 cargo
════════════════════════════════════════════════════════════════════
libsodium-sys 的 build.rs 支持 `SODIUM_LIB_DIR`（走 find_libsodium_env()，
直接 rustc-link-search + rustc-link-lib=static=sodium），**完全绕开**上面那个
Windows 分支。所以 build-core.sh 只要：

    export SODIUM_LIB_DIR=<本脚本的输出目录>

即可。不需要 [patch]，不需要改任何 Rust 代码或依赖。

用法：
    python scripts/build-libsodium.py
    python scripts/build-libsodium.py --jobs 8
    python scripts/build-libsodium.py --keep-tree    # 保留中间源码/对象目录

可用环境变量：
    RDLINK_LIBSODIUM_SRC  libsodium 源码树（含 configure.ac 的那一层），覆盖自动查找
    RDLINK_STUDIO         DevEco Studio 安装目录
    RDLINK_CARGO_HOME     cargo home（用于找 libsodium-sys 的 vendored 源码）
"""

from __future__ import annotations

import argparse
import concurrent.futures as futures
import os
import re
import shutil
import subprocess
import sys
import tarfile
from pathlib import Path

PROJECT_ROOT = Path(__file__).resolve().parent.parent

TARGET_TRIPLE = "aarch64-linux-ohos"
DEFAULT_STUDIO = "E:/DevEcoStudio/DevEcoStudio"
DEFAULT_CARGO_HOME = "E:/dev-tools/rust/cargo"

# 产物目录：这个名字同时就是 SODIUM_LIB_DIR 的值。
# libsodium-sys 发的是 `rustc-link-lib=static=sodium`，所以库文件名必须是 libsodium.a。
OUT_DIR = PROJECT_ROOT / "core" / "third_party" / "libsodium"
OUT_LIB = OUT_DIR / "libsodium.a"

# 中间目录。放在 /build/ 下（已被 .gitignore 的 `/build/` 覆盖）。
WORK_DIR = PROJECT_ROOT / "build" / "third_party" / "libsodium-src"

# ══════════════════════════════════════════════════════════════════
# 编译期宏 —— 逐条写明"为什么是这个值"
#
# 取值依据：aarch64-linux-ohos 上的 clang -dM 探测结果
#   __linux__ 1 / __OHOS__ 1 / __MUSL__ 1 / __aarch64__ 1
#   __SIZEOF_INT128__ 16 / __LITTLE_ENDIAN__ 1
# 以及一次 POSIX API 编译探测（mmap/mprotect/mlock/posix_memalign/nanosleep/
# getpid/pthread/sys/random.h 全部可用，探测源码见 docs 记录）。
# ══════════════════════════════════════════════════════════════════
DEFINES: list[tuple[str, str]] = [
    # 小端：aarch64 固定小端（clang 已定义 __LITTLE_ENDIAN__）。
    # 这一条是**语义关键**：它决定 fe25519 / poly1305 等的字节序处理。
    ("NATIVE_LITTLE_ENDIAN", "1"),
    # __int128 可用 → ed25519 走 fe_51（更快）而非 fe_25_5。
    # 必须与 Makefile.am 里 `if HAVE_TI_MODE` 选的**那组头文件**一致（见 collect_sources）。
    ("HAVE_TI_MODE", "1"),
    # aarch64 ELF 支持 weak 符号：libsodium 用它做 randombytes 实现的可替换注册。
    ("HAVE_WEAK_SYMBOLS", "1"),
    # 以下几条会被 sodium/utils.c 用来**自推导** HAVE_ALIGNED_MALLOC /
    # HAVE_PAGE_PROTECTION（sodium_malloc 的守卫页机制），不直接当作开关用。
    ("HAVE_POSIX_MEMALIGN", "1"),
    ("HAVE_MMAP", "1"),
    ("HAVE_MPROTECT", "1"),
    ("HAVE_SYS_MMAN_H", "1"),
    ("HAVE_MLOCK", "1"),
    ("HAVE_GETPID", "1"),
    ("HAVE_NANOSLEEP", "1"),
    # sodium/core.c 的 sodium_init 加锁路径（pthread_mutex_t 静态初始化，无需运行期初始化）。
    ("HAVE_PTHREAD", "1"),
]

# ⚠️ 刻意**不**定义、以及为什么：
#
#  SODIUM_STATIC            定义它会把 SODIUM_EXPORT_WEAK 清空（见 export.h），
#                           从而关掉 libsodium 的弱符号机制。OHOS 是 ELF，
#                           该走 `visibility("default") + weak` 那支，所以不定义。
#  SODIUM_LIBRARY_MINIMAL   不启用 --enable-minimal：rustdesk 的 sodiumoxide 用到
#                           secretbox/sign/box，mini 版会裁掉一部分但不是必须裁。
#  HAVE_GETRANDOM           不定义 → randombytes 走 `<sys/syscall.h>` 的**裸 syscall**
#  HAVE_GETENTROPY          分支（__linux__ + __NR_getrandom 都已实测存在）。
#  HAVE_SYS_RANDOM_H        这条路不依赖任何 libc 符号，对陌生平台最稳。
#  HAVE_ALIGNED_MALLOC      Windows 专用。
#  HAVE_AMD64_ASM / HAVE_AVX_ASM / HAVE_AVX2INTRIN_H / HAVE_RDRAND / HAVE_CPUID_V
#                           全是 x86 专用。不定义 → 对应 .c 不编、
#                           implementations.h 里也不注册，两者一致。
#  HAVE_ARC4RANDOM          musl 没有。
#  HAVE_LD_OUTPUT_DEF       Windows DLL 的 .def 导出文件，无关。

# Makefile.am 里的平台开关。值必须与上面的 DEFINES 保持一致，
# 否则会出现"选了 fe_51 的头文件却按 fe_25_5 编译"这类不一致。
CONDITIONS: dict[str, bool] = {
    "HAVE_TI_MODE": True,      # 对应 -DHAVE_TI_MODE=1
    "HAVE_AMD64_ASM": False,   # x86 only → 走 ref 实现
    "HAVE_AVX_ASM": False,     # x86 only
    "MINIMAL": False,          # 不裁剪
    "EMSCRIPTEN": False,       # 不是 wasm
    "HAVE_LD_OUTPUT_DEF": False,  # Windows DLL 导出的 .def 文件，无关
}

# 出现未登记开关时**直接报错**、不当 False 放过：
# 条件名变了往往意味着上游换了实现选型，静默按 False 走会编出一个
# "能链上但少了某个实现"的库 —— 这类问题只在运行期才炸，代价高得多。


def die(msg: str) -> None:
    print(f"\n✗ {msg}\n", file=sys.stderr)
    raise SystemExit(1)


def run_ok(cmd: list[str], **kw) -> subprocess.CompletedProcess:
    """跑一条命令，失败即抛错并带上完整命令行 —— 不留"静默失败"的余地。"""
    proc = subprocess.run(cmd, capture_output=True, text=True, **kw)
    if proc.returncode != 0:
        die("命令失败:\n  " + " ".join(cmd) + f"\nrc={proc.returncode}\n"
            + (proc.stderr or "")[:2000] + (proc.stdout or "")[:2000])
    return proc


# ──────────────────────────────────────────────────────────────
# 1. 定位 NDK / 源码
# ──────────────────────────────────────────────────────────────
def ndk_bin(name: str) -> Path:
    studio = Path(os.environ.get("RDLINK_STUDIO", DEFAULT_STUDIO))
    p = studio / "sdk" / "default" / "openharmony" / "native" / "llvm" / "bin" / name
    if not p.exists():
        die(f"找不到 {p}（用 RDLINK_STUDIO 覆盖 DevEco 安装目录）")
    return p


def sysroot() -> Path:
    studio = Path(os.environ.get("RDLINK_STUDIO", DEFAULT_STUDIO))
    p = studio / "sdk" / "default" / "openharmony" / "native" / "sysroot"
    if not p.exists():
        die(f"找不到 sysroot: {p}")
    return p


def find_source_tree() -> Path:
    """定位 libsodium 源码树（含 configure.ac / Makefile.am 的那一层）。"""
    env = os.environ.get("RDLINK_LIBSODIUM_SRC")
    if env:
        p = Path(env)
        if not (p / "src" / "libsodium" / "Makefile.am").exists():
            die(f"RDLINK_LIBSODIUM_SRC={p} 里没有 src/libsodium/Makefile.am，不是 libsodium 源码树")
        return p

    cargo_home = Path(os.environ.get("RDLINK_CARGO_HOME", DEFAULT_CARGO_HOME))
    pattern = "registry/src/*/libsodium-sys-*/libsodium"
    cands = sorted(p for p in cargo_home.glob(pattern) if (p / "configure.ac").exists())
    if not cands:
        die(
            f"在 {cargo_home}/{pattern} 下找不到 libsodium 源码。\n"
            "  先让 cargo 把依赖拉下来（cargo fetch / 跑一次 cargo check），\n"
            "  或者用 RDLINK_LIBSODIUM_SRC 直接指向源码树。"
        )
    return cands[-1]


# ──────────────────────────────────────────────────────────────
# 2. 版本号与 version.h
# ──────────────────────────────────────────────────────────────
def read_autoconf_version(root: Path) -> tuple[str, str, str]:
    ac = (root / "configure.ac").read_text(encoding="utf-8", errors="replace")
    m = re.search(r"AC_INIT\(\[libsodium\],\s*\[([^\]]+)\]", ac)
    major = re.search(r"^SODIUM_LIBRARY_VERSION_MAJOR=(\d+)", ac, re.M)
    minor = re.search(r"^SODIUM_LIBRARY_VERSION_MINOR=(\d+)", ac, re.M)
    if not (m and major and minor):
        die("从 configure.ac 里解析不出 libsodium 版本号（AC_INIT / SODIUM_LIBRARY_VERSION_*）")
    return m.group(1), major.group(1), minor.group(1)


def write_version_h(root: Path, version: str, major: str, minor: str) -> Path:
    """version.h.in → version.h。

    这是 libsodium 手工编译**唯一**需要生成的产物（源码不用 config.h，已 grep 确认）。
    ⚠️ 写文件用 newline="\\n"：Windows 上 Python 文本模式默认会把 \\n 转成 \\r\\n，
       往 C 头文件里塞 CRLF 虽然能编，但会让产物与上游发行版不一致，徒增干扰。
    """
    tpl = root / "src" / "libsodium" / "include" / "sodium" / "version.h.in"
    if not tpl.exists():
        die(f"缺 version.h 模板: {tpl}")
    text = tpl.read_text(encoding="utf-8")
    # SODIUM_LIBRARY_MINIMAL_DEF 仅在 --enable-minimal 时非空，我们不启用 → 置空
    for key, val in (
        ("@VERSION@", version),
        ("@SODIUM_LIBRARY_VERSION_MAJOR@", major),
        ("@SODIUM_LIBRARY_VERSION_MINOR@", minor),
        ("@SODIUM_LIBRARY_MINIMAL_DEF@", ""),
    ):
        text = text.replace(key, val)
    leftover = sorted(set(re.findall(r"@[A-Z_]+@", text)))
    if leftover:
        die(f"version.h 里仍有未替换的占位符: {leftover}（模板变了？）")
    out = tpl.with_suffix("")  # version.h
    out.write_text(text, encoding="utf-8", newline="\n")
    return out


# ──────────────────────────────────────────────────────────────
# 3. 从 Makefile.am 解出源清单
# ──────────────────────────────────────────────────────────────
def _eval_cond(name: str, conditions: dict[str, bool]) -> bool:
    neg = name.startswith("!")
    key = name.lstrip("!").strip()
    if key not in conditions:
        die(f"Makefile.am 里出现了脚本不认识的开关 `{name}` —— "
            "上游改了条件名，需要同步 CONDITIONS（不要盲目当 False 放过）")
    val = conditions[key]
    return not val if neg else val


def _logical_lines(text: str) -> list[str]:
    """合并 autotools 的反斜杠续行。

    ⚠️ 必须合并：`libsodium_la_SOURCES = \\` 后面几十行都以 \\ 结尾，
       不合并就只会读到第一行，源清单凭空少掉一大半（而且不报错）。
    """
    out: list[str] = []
    buf = ""
    for raw in text.splitlines():
        line = raw.rstrip()
        if line.endswith("\\"):
            buf += line[:-1] + " "
            continue
        out.append(buf + line)
        buf = ""
    if buf:
        out.append(buf)
    return out


def collect_sources(root: Path) -> tuple[list[str], list[str]]:
    """按 aarch64 平台条件解析 Makefile.am → (源文件相对路径, 被跳过的 x86 库名)。"""
    mf = root / "src" / "libsodium" / "Makefile.am"
    if not mf.exists():
        die(f"缺 {mf}")
    lines = _logical_lines(mf.read_text(encoding="utf-8", errors="replace"))

    frames: list[tuple[bool, bool]] = []   # (外层 active, 本层条件值)
    active = True
    main: list[str] = []
    internal_rb: list[str] = []

    for line in lines:
        s = line.strip()
        if s.startswith("if ") and not s.startswith("ifdef"):
            cond = _eval_cond(s[3:], CONDITIONS)
            frames.append((active, cond))
            active = active and cond
            continue
        if s == "else":
            if not frames:
                die("Makefile.am 出现无配对的 else")
            outer, cond = frames[-1]
            cond = not cond
            frames[-1] = (outer, cond)
            active = outer and cond
            continue
        if s == "endif":
            if not frames:
                die("Makefile.am 出现无配对的 endif")
            outer, _ = frames.pop()
            active = outer
            continue

        m = re.match(r"^(libsodium_la_SOURCES|librdrand_la_SOURCES)\s*\+?=\s*(.*)$", s)
        if not m:
            continue
        target = main if m.group(1) == "libsodium_la_SOURCES" else internal_rb
        # librdrand 的源在条件块之外定义，但它是否进最终库由 `if !EMSCRIPTEN`
        # 里的 `libsodium_la_LIBADD += librdrand.la` 决定 → 这里也按该条件收。
        if target is internal_rb and CONDITIONS["EMSCRIPTEN"]:
            continue
        if target is main and not active:
            continue
        for tok in m.group(2).split():
            if tok.endswith(".c"):
                target.append(tok)

    if frames:
        die("Makefile.am 的条件块没有正常闭合（if/endif 不配对）")

    sources = main + internal_rb
    # 去重保序
    seen = set()
    ordered = []
    for s in sources:
        if s not in seen:
            seen.add(s)
            ordered.append(s)

    # 自证：不能只看"数量像不像"。
    #
    # ⚠️ 这里最初写的是"少于 100 个就报错"，而实际解析出 89 个 —— 阈值是我凭空拍的
    #    数字，手工核对 Makefile.am 后确认 89 才是对的：
    #    基础块 66 + salsa20/ref 1 + !MINIMAL 块 20 + sysrandom 1 + internal randombytes 1。
    #    教训：核验要看**语义**（关键实现是否在场），不要用猜来的数量当门禁 ——
    #    猜错的门禁只会逼着后来人调参数，抓不到真问题。
    #
    # 必备文件 = rustdesk 实际用到的 primitive 的实现文件（sodiumoxide 的用途）：
    #   secretbox（密码/流加密）、sign（设备签名密钥）、box_（tcp 握手）、
    #   scalarmult（curve25519）、randombytes、密码哈希与 blake2b。
    MUST_HAVE = [
        "sodium/core.c",
        "sodium/utils.c",
        "randombytes/sysrandom/randombytes_sysrandom.c",
        "crypto_secretbox/xsalsa20poly1305/secretbox_xsalsa20poly1305.c",
        "crypto_secretbox/crypto_secretbox_easy.c",
        "crypto_sign/ed25519/sign_ed25519.c",
        "crypto_sign/ed25519/ref10/sign.c",
        "crypto_sign/ed25519/ref10/open.c",
        "crypto_sign/ed25519/ref10/keypair.c",
        "crypto_box/curve25519xsalsa20poly1305/box_curve25519xsalsa20poly1305.c",
        "crypto_box/crypto_box_easy.c",
        "crypto_scalarmult/curve25519/ref10/x25519_ref10.c",
        "crypto_scalarmult/curve25519/scalarmult_curve25519.c",
        "crypto_stream/salsa20/ref/salsa20_ref.c",
        "crypto_stream/chacha20/ref/chacha20_ref.c",
        "crypto_generichash/blake2b/ref/blake2b-ref.c",
        "crypto_pwhash/argon2/argon2.c",
        "crypto_verify/sodium/verify.c",
    ]
    got = set(ordered)
    absent = [m for m in MUST_HAVE if m not in got]
    if absent:
        die("源清单里缺了关键实现文件（Makefile.am 解析出错，或上游改了目录结构）：\n  "
            + "\n  ".join(absent)
            + f"\n  当前共解析出 {len(ordered)} 个 .c")
    if len(ordered) < 80:
        die(f"只解析出 {len(ordered)} 个 .c —— 远低于预期（1.0.18 上应为 89），"
            "解析大概率出错，不要带着这个清单继续编")

    missing = [s for s in ordered if not (root / "src" / "libsodium" / s).exists()]
    if missing:
        die(f"清单里有 {len(missing)} 个源文件不存在，前 5 个：{missing[:5]}")

    skipped_x86 = [n for n in CONDITIONS if n in ("HAVE_AMD64_ASM", "HAVE_AVX_ASM")
                   if not CONDITIONS[n]]
    return ordered, skipped_x86


# ──────────────────────────────────────────────────────────────
# 4. 编译 + 归档 + 核验
# ──────────────────────────────────────────────────────────────
# ──────────────────────────────────────────────────────────────
# 3.5（先于编译）确保 libsodium-sys 的 build.rs 与 .crate 归档原文一致 —— 不打补丁
# ──────────────────────────────────────────────────────────────
#
# 现象：即使正确设置了 SODIUM_LIB_DIR，libsodium-sys 依旧把 crate 自带的
#       mingw/win64/libsodium.a（Windows x86-64 / COFF）链进产物，
#       HAP 链接期报 `ld.lld: error: ... : not an ELF file`。
#
# 根因：cargo 把依赖源码解包到 $CARGO_HOME/registry/src/<index>/<crate>/，
#       这些文件是**可写的**。本机那一份 libsodium-sys-0.2.7/build.rs 被之前
#       某个会话改成了：
#           let is_android = env::var("TARGET")...contains("android");
#           let lib_dir_isset = is_android && env::var("SODIUM_LIB_DIR").is_ok();
#       于是 aarch64-unknown-linux-ohos 被判成"不是 android"→ 无视 SODIUM_LIB_DIR，
#       只好回落到 make_libsodium() 的 `#[cfg(windows)]` 分支（宿主判据）去拿预编译库。
#
#       ⚠️ 而**上游原文本来就是对的**（已从 .crate 归档逐字节核对）：
#           let lib_dir_isset = env::var("SODIUM_LIB_DIR").is_ok();
#       任何宿主、任何目标，只要设了 SODIUM_LIB_DIR 就走 find_libsodium_env()。
#       所以这不是"上游的坑"，而是**一次自伤**：补丁把原本好用的机制关掉了。
#
# 处理：**不打补丁**，只做"校验 + 恢复"——
#       把 registry/src 下的 build.rs 与 .crate 归档里的原文逐字节比对，
#       不一致就备份并恢复成归档原文。
#
# 为什么不再打补丁：$CARGO_HOME 是**全局共享**状态，别的工程也在用；而上游本来
#       就支持这个环境变量。能用上游机制，就别去动别人的缓存。
#       （cargo 只校验 .crate 的 checksum，**不会**校验已解包的源码 ——
#        这类改动能长期潜伏，也会在 cargo clean / 重新解包后静默消失，
#        两个方向都会让人误判。）
REGISTRY_CRATE = "libsodium-sys-0.2.7"


def build_rs_from_crate(cargo_home: Path) -> bytes | None:
    """从 registry/cache 的 .crate 归档里读出 build.rs 原文（= 发布内容）。"""
    for crate in sorted(cargo_home.glob(f"registry/cache/*/{REGISTRY_CRATE}.crate")):
        try:
            with tarfile.open(crate, "r:gz") as tf:
                member = tf.getmember(f"{REGISTRY_CRATE}/build.rs")
                handle = tf.extractfile(member)
                if handle is not None:
                    return handle.read()
        except (tarfile.TarError, KeyError, OSError):
            continue
    return None


def ensure_pristine_build_rs(cargo_home: Path) -> int:
    """让 registry 里的 libsodium-sys/build.rs 与 .crate 归档原文一致。

    返回被恢复的文件数。找不到归档时只告警、不擅自改文件。
    """
    targets = sorted(cargo_home.glob("registry/src/*/libsodium-sys-*/build.rs"))
    if not targets:
        print("  ⚠️ 没找到任何 libsodium-sys/build.rs —— 依赖还没解包？先跑一次 cargo fetch")
        return 0

    pristine = build_rs_from_crate(cargo_home)
    if pristine is None:
        print("  ⚠️ 没找到 libsodium-sys 的 .crate 归档，无法核对解包源码是否等于发布原文。")
        print("     继续构建；但若产物回归 'not an ELF file'，先怀疑这一份源码被改过。")
        return 0

    restored = 0
    for build_rs in targets:
        if build_rs.read_bytes() == pristine:
            print(f"  build.rs  : ✅ 与 .crate 发布原文一致（{build_rs.parent.name}）")
            continue
        backup = build_rs.with_name(build_rs.name + ".replaced")
        shutil.copy2(build_rs, backup)
        build_rs.write_bytes(pristine)
        restored += 1
        print(f"  build.rs  : ⚠️ 与 .crate 发布原文不一致 → 已恢复（备份：{backup.name}）")
        print(f"      {build_rs}")
        print("      非发布源码会让 SODIUM_LIB_DIR 行为不可预测 —— 本机就发生过一次：")
        print("      被改成「只认 android」，于是 ohos 目标被无视、链进了 Windows 预编译库。")
    return restored


def find_nm() -> Path:
    """优先用与 rustc 同版本的 llvm-nm。

    ⚠️ 为什么不用 NDK 自带的那个：产物里将来会混进 LLVM 22 生成的目标文件，
       LLVM 15 的 nm 读到它们会刷告警并**以退出码 1 结束**（符号表其实是好的）。
       单独核验 libsodium.a 时 NDK 的 nm 够用，但统一用同版本的更省心。
       见 scripts/build-core.sh 里的同类说明。
    """
    rustup = Path(os.environ.get("RDLINK_RUSTUP_HOME", "E:/dev-tools/rust/rustup"))
    cands = sorted(rustup.glob("toolchains/*/lib/rustlib/*/bin/llvm-nm.exe"))
    if cands:
        return cands[0]
    return ndk_bin("llvm-nm.exe")


# 符号级核验清单：与 collect_sources() 里的 MUST_HAVE 一一对应（文件在 → 符号在）。
# 只查"编译进来了"不够 —— 符号被 --gc-sections 之类打掉同样会让链接期炸，
# 而那时报错位置在 Rust/C++ 侧，很容易误判。
MUST_HAVE_SYMBOLS = [
    "sodium_init", "sodium_version_string",
    "randombytes_buf", "randombytes_close",
    "crypto_secretbox_easy", "crypto_secretbox_open_easy", "crypto_secretbox_keygen",
    "crypto_sign_detached", "crypto_sign_verify_detached", "crypto_sign_keypair",
    "crypto_sign_ed25519_pk_to_curve25519",
    "crypto_box_easy", "crypto_box_open_easy", "crypto_box_keypair", "crypto_box_beforenm",
    "crypto_scalarmult_base", "crypto_scalarmult_curve25519_base",
    "sodium_memcmp", "sodium_malloc", "sodium_free", "sodium_bin2base64",
]


def verify() -> None:
    print("\n── 产物核验 ──")

    # ① 架构 / 格式：直接复用探针脚本，不重复实现 ar 解析。
    #    --strict 让"存在非 ELF 成员"成为非零退出（这正是当初 HAP 链接失败的病征）。
    probe = PROJECT_ROOT / "scripts" / "probe-archive.py"
    proc = subprocess.run([sys.executable, str(probe), str(OUT_LIB), "--strict"],
                          capture_output=True, text=True)
    body = proc.stdout.strip().splitlines()
    # 只回显格式分布那几行，避免把解读段落全刷出来
    for line in body:
        if re.match(r"^\s+\d+\s+\S", line) or line.startswith("成员总数"):
            print("  " + line.strip())
    if proc.returncode != 0:
        print(proc.stdout)
        die("产物里存在非 ELF 成员 —— 说明有源码没按 aarch64-linux-ohos 编（见上面的前缀族汇总）")
    print("  格式      : ✅ 全部成员均为 ELF64/AArch64")

    # ② 符号：sodiumoxide 会调用的 primitive 一个都不能少
    nm = find_nm()
    proc = subprocess.run([str(nm), "--defined-only", str(OUT_LIB)],
                          capture_output=True, text=True)
    syms = {parts[2] for line in proc.stdout.splitlines()
            if len(parts := line.split()) == 3 and parts[1] == "T"}
    if not syms:
        die(f"nm 读不出任何导出符号（rc={proc.returncode}）\n{proc.stderr[:800]}")
    absent = [s for s in MUST_HAVE_SYMBOLS if s not in syms]
    if absent:
        die("缺关键符号（链接期会 undefined reference）:\n  " + "\n  ".join(absent))
    print(f"  符号      : ✅ 关键 primitive {len(MUST_HAVE_SYMBOLS)}/{len(MUST_HAVE_SYMBOLS)} 齐全"
          f"（导出符号共 {len(syms)} 个）")


def base_cflags() -> list[str]:
    return [
        f"--target={TARGET_TRIPLE}",
        f"--sysroot={sysroot()}",
        "-D__MUSL__",          # NDK 的 clang 不会自动定义它，而 OHOS 是 musl
        "-O2",
        "-fPIC",               # 最终要进 libentry.so
        "-fvisibility=default",
        "-fno-strict-aliasing",
        "-Wno-unused-command-line-argument",
    ]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--jobs", type=int, default=min(8, (os.cpu_count() or 4)))
    ap.add_argument("--keep-tree", action="store_true",
                    help="保留中间源码/对象目录（排错用）")
    args = ap.parse_args()

    cc = ndk_bin("clang.exe")
    ar = ndk_bin("llvm-ar.exe")

    print("═══ 交叉编译 libsodium ═══")
    src_root = find_source_tree()
    print(f"  源树    : {src_root}")
    print(f"  目标    : {TARGET_TRIPLE}")
    print(f"  clang   : {cc}")

    version, major, minor = read_autoconf_version(src_root)
    print(f"  版本    : {version}（ABI {major}.{minor}）")

    # 核对 libsodium-sys 的 build.rs 是否等于 .crate 发布原文 —— 见该函数头部说明。
    # 放在 cargo build **之前**：万一解包源码被改过，现在改回来才来得及。
    cargo_home = Path(os.environ.get("RDLINK_CARGO_HOME", DEFAULT_CARGO_HOME))
    ensure_pristine_build_rs(cargo_home)

    # ⚠️ 复制出来再编，**不**在 cargo registry 里就地编：
    #    registry/src 下的内容受 cargo 的 .cargo-ok 校验保护，
    #    往里写 version.h / 生成对象文件有可能导致 cargo 认为源码被篡改而重解包，
    #    也会让别的工程共用时互相干扰。
    if WORK_DIR.exists():
        shutil.rmtree(WORK_DIR)
    WORK_DIR.parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(src_root, WORK_DIR, ignore=shutil.ignore_patterns(".git", "builds"))
    tree = WORK_DIR
    print(f"  工作副本: {tree}")

    vh = write_version_h(tree, version, major, minor)
    print(f"  已生成  : {vh.relative_to(tree)}")

    sources, _ = collect_sources(tree)
    print(f"  源文件  : {len(sources)} 个 .c")

    inc = [f"-I{tree / 'src' / 'libsodium' / 'include' / 'sodium'}",
           f"-I{tree / 'src' / 'libsodium' / 'include'}"]
    defines = [f"-D{k}={v}" for k, v in DEFINES]
    cflags = base_cflags() + inc + defines

    obj_dir = tree / ".obj"
    obj_dir.mkdir(parents=True, exist_ok=True)

    # 对象名沿用上游 automake 的 `libsodium_la-<basename>.o` 形式（与官方产物一致，
    # 便于日后 diff）。**必须**先查 basename 冲突：撞名会静默覆盖，最后少几个文件
    # 却看不出问题。
    plan: list[tuple[Path, Path]] = []
    seen_names: dict[str, str] = {}
    for rel in sources:
        base = Path(rel).name
        if base in seen_names:
            die(f"对象名冲突: {base} 同时来自 {seen_names[base]} 和 {rel} —— "
                "需要改成按子目录展开命名")
        seen_names[base] = rel
        plan.append((tree / "src" / "libsodium" / rel,
                     obj_dir / f"libsodium_la-{Path(base).with_suffix('.o').name}"))

    print(f"  开始编译（{args.jobs} 并发）…")
    failures: list[str] = []

    def build_one(item: tuple[Path, Path]) -> str | None:
        src, obj = item
        proc = subprocess.run([str(cc), *cflags, "-c", str(src), "-o", str(obj)],
                              capture_output=True, text=True)
        if proc.returncode != 0:
            return f"{src}\n{proc.stderr[:1500]}"
        return None

    with futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
        for res in pool.map(build_one, plan):
            if res:
                failures.append(res)

    if failures:
        die(f"{len(failures)} 个文件编译失败，前 2 个：\n\n" + "\n\n".join(failures[:2]))

    objs = [str(o) for _, o in plan]
    missing_obj = [o for o in objs if not Path(o).exists()]
    if missing_obj:
        die(f"编译「成功」但有 {len(missing_obj)} 个对象文件不存在：{missing_obj[:3]}")

    OUT_DIR.mkdir(parents=True, exist_ok=True)
    if OUT_LIB.exists():
        OUT_LIB.unlink()
    run_ok([str(ar), "rcs", str(OUT_LIB), *objs])
    print(f"\n── 产物 ──")
    print(f"  路径    : {OUT_LIB}")
    print(f"  大小    : {OUT_LIB.stat().st_size // 1024} KB")
    print(f"  成员数  : {len(objs)}")

    verify()

    print(f"\n✅ 完成。"
          f"\n   下一步：build-core.sh 会自动设置 SODIUM_LIB_DIR"
          f"\n          （= {OUT_DIR.relative_to(PROJECT_ROOT).as_posix()}）后重跑 cargo build。")

    if not args.keep_tree:
        shutil.rmtree(tree, ignore_errors=True)
    else:
        print(f"   中间目录保留在: {tree}")

    return 0


if __name__ == "__main__":
    sys.exit(main())
