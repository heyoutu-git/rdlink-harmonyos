/*
 * dlltool.exe shim —— 把 rustc 的 dlltool 调用转发给 `zig dlltool`（即 llvm-dlltool）。
 * 【仅宿主机验证用】ohos 目标的构建路径完全不经过这个文件。
 *
 * 为什么需要它
 * ------------
 * getrandom 0.3 在 windows 下用 `#[link(name = "bcryptprimitives", kind = "raw-dylib")]`
 * （src/backends/windows.rs:42）。rustc 对**非 MSVC** 的 windows 目标，会调用 dlltool
 * 从合成的 .def 生成导入库；本机没有任何 MinGW/binutils，于是：
 *     error calling dlltool 'dlltool.exe': program not found
 *
 * 可用的替代品本来就有：zig 0.16 自带 `zig dlltool`，实测其 `--help` 输出
 * "OVERVIEW: llvm-dlltool"。但 **`zig` 不按 argv[0] 嗅探子命令**（实测：把 zig.exe
 * 复制成 dlltool.exe 后运行，只打印通用的 "Usage: zig [command] [options]"），
 * 所以必须有一个真正的 exe，把 "dlltool" 作为**第一个参数**插进去。
 *
 * 设计取舍
 * --------
 * - 用 `_spawnvp` 而不是 `system()`：spawnv 直接吃 argv 数组，绕开 Windows 命令行
 *   拼串的引号/转义问题（rustc 传过来的路径将来未必不含空格）。
 * - zig 路径从环境变量 `RDLINK_ZIG_EXE` 读，**不写死**：换机器/换 venv 只改环境变量，
 *   不用重新编译。
 * - 运行期消息一律用 ASCII：这个 exe 会在 Windows 控制台里跑，中文在 GBK 终端下
 *   反而更难读；中文说明留在注释里。
 * - 退出码原样透传：rustc 会根据 dlltool 的退出码判断成败，吞掉它会变成
 *   "看失败了但不知道为什么"。
 *
 * 构建（由 scripts/probe-signaling.sh 自动完成，一般不用手敲）：
 *     <zig> cc -target x86_64-windows-gnu -O2 -o dlltool.exe dlltool_shim.c
 */

#define WIN32_LEAN_AND_MEAN
#include <process.h>
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
    const char *zig = getenv("RDLINK_ZIG_EXE");
    if (zig == NULL || zig[0] == '\0') {
        fputs("dlltool shim: env RDLINK_ZIG_EXE is not set "
              "(should point to zig.exe)\n", stderr);
        return 127;
    }

    /* 目标 argv: [zig][dlltool][rustc 传来的参数...][NULL] */
    char **nv = (char **)malloc(sizeof(char *) * (size_t)(argc + 2));
    if (nv == NULL) {
        fputs("dlltool shim: out of memory\n", stderr);
        return 127;
    }
    nv[0] = (char *)"zig";
    nv[1] = (char *)"dlltool";
    for (int i = 1; i < argc; ++i) {
        nv[i + 1] = argv[i];
    }
    nv[argc + 1] = NULL;

    intptr_t rc = _spawnvp(_P_WAIT, zig, (const char *const *)nv);
    free(nv);

    if (rc == -1) {
        fputs("dlltool shim: failed to spawn zig "
              "(check RDLINK_ZIG_EXE)\n", stderr);
        return 127;
    }
    return (int)rc;
}
