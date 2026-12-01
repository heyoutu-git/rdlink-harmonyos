# RDLink HarmonyOS —— NAPI 桥构建脚本
#
# 设计要点：**核心静态库缺失时仍可成功构建**。
#   · 若 core/librustdesk_core.a 存在 → 链接之，NAPI 桥调用真实核心；
#   · 若不存在 → 定义 RDLINK_CORE_ABSENT，napi_init.cpp 中的弱符号回落到桩实现，
#     HAP 仍能产出并安装，App 启动后走 FR-01-1 的错误页（明确提示核心不可用），
#     而不是白屏或静默失败。
#
# 这样做的意义：M1（环境与骨架，目标是"可编译出 HAP"）不被 R-02（协议互通
# 未验证）阻塞；M2 只需把交叉编译好的 .a 放进 core/ 即可，无需改任何代码。
#
# 手动构建：
#   hvigorw assembleHap --mode module -p product=default
# 只编 native（排错用）：
#   cmake -B build -DOHOS_ARCH=arm64-v8a && cmake --build build

cmake_minimum_required(VERSION 3.5.0)
project(rdlink_napi)

set(NATIVERENDER_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR})

if(DEFINED PACKAGE_FIND_FILE)
    include(${PACKAGE_FIND_FILE})
endif()

# ⚠️ 路径深度（曾在此踩坑）：本文件位于 entry/src/main/cpp/，
#    到工程根要上**四级**：cpp → main → src → entry → 工程根。
#
#    历史 bug：这里原写成 ../../../（三级），实际指向 entry/core/ 而不是
#    工程根的 core/。它带来两层后果，且都不报"路径写错"，只表现为别的问题：
#      ① rustdesk_core.h 找不到 → native 构建 fatal error（首次 build 卡在这）；
#      ② librustdesk_core.a 永远探测不到 → RDLINK_CORE_ABSENT 恒为真，
#         于是上面那套"放入 .a 即自动启用真实核心"的设计路径实际从未生效。
#    教训：CMake 相对路径不会因为写错而报错，只会静默指向别处 ——
#         凡是靠相对路径定位的东西，都要在日志里确认它到底解析到了哪。
set(RDLINK_CORE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../../../../core")

include_directories(${NATIVERENDER_ROOT_PATH}
                    ${NATIVERENDER_ROOT_PATH}/include
                    ${RDLINK_CORE_DIR}/include)

# 核心静态库探测
set(RDLINK_CORE_LIB "${RDLINK_CORE_DIR}/librustdesk_core.a")
if(EXISTS "${RDLINK_CORE_LIB}")
    set(RDLINK_HAS_CORE TRUE)
    message(STATUS "RDLink: 找到核心静态库，将链接真实 Rust 核心")
else()
    set(RDLINK_HAS_CORE FALSE)
    message(WARNING "RDLink: 未找到 core/librustdesk_core.a，"
                    "本次构建将使用桩实现（App 可运行但核心功能不可用）。"
                    "放置交叉编译产物后重新构建即可启用真实核心。")
endif()

add_library(entry SHARED
    napi_init.cpp
    # libsodium 在 aarch64 上缺 AES-256-GCM 实现，而 sodiumoxide 把 AES-GCM 与
    # box_/secretbox 放进了同一个 CGU，`--whole-archive` 会整体拉入 → 缺符号。
    # 这个桩把缺口补成"明确不支持"（is_available() → 0，正是官方语义），
    # 原因/证据/"为什么不补真实实现"都写在文件头。
    # **无条件加入**：写成条件源文件，会让"换机器后少编一个文件"极难发现。
    libsodium_aarch64_aesgcm_stub.c
)

if(RDLINK_HAS_CORE)
    target_compile_definitions(entry PRIVATE RDLINK_HAS_CORE=1)
    # --whole-archive 保证 C ABI 符号不被按需丢弃
    target_link_libraries(entry PRIVATE
        "-Wl,--whole-archive" "${RDLINK_CORE_LIB}" "-Wl,--no-whole-archive"
        dl m z
        # M4-D 视频解码：核心 video.rs 探针/解码器引用 OH_AVCodec C API
        # （libnative_media_core.so 还提供 OH_MD_KEY_* 常量符号）。
        libnative_media_core.so
        libnative_media_codecbase.so
        libnative_media_vdec.so
        # decoder.rs：XComponent surfaceId → OHNativeWindow（surface 模式零拷贝输出）
        libnative_window.so
        # decoder.rs VP9 软解 CPU 写 surface：OH_NativeBuffer_FromNativeWindowBuffer/
        # Map/Unmap（0.4.16 黑屏根因修复——RequestBuffer 的 vir_addr 不会自动映射）
        libnative_buffer.so
    )

    # ⚠️ 不要试图用 `-Wl,--gc-sections` 绕开上面那个 AES-GCM 缺口 —— 实测（2026-09-24）
    #    **无效**：lld 会把 `--whole-archive` 引入的段当作 GC root，段级回收不作用到它们。
    #    （取证：build.ninja 里确认选项已带上，链接仍报同样那 5 个符号。）
    #    正解是 libsodium_aarch64_aesgcm_stub.c 里的显式定义，见该文件头。
    #
    # ⚠️ 也不要用"去掉 --whole-archive"来绕：那样符号变成按需取用，一旦某个符号
    #    只被 ArkTS 侧经 NAPI 间接调用、而 C++ 里没有直接引用，就会静默丢失。
    #    `scripts/build-hap.sh --verify` 会核对"24/24 导出、0 未定义"，改这里后必看那两项。
else()
    target_compile_definitions(entry PRIVATE RDLINK_CORE_ABSENT=1)
endif()

target_link_libraries(entry PRIVATE
    libace_napi.z.so
    libhilog_ndk.z.so
)
