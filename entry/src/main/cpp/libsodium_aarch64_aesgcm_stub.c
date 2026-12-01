/**
 * aarch64 上 libsodium 的 AES-256-GCM 缺口 —— 显式补成"明确不支持"
 *
 * ════════════════════════════════════════════════════════════════
 *  为什么需要这个文件
 * ────────────────────────────────────────────────────────────
 *  上游 libsodium 的 AES-256-GCM **只有硬件加速实现**：
 *    · `crypto_aead/aes256gcm/aesni/aead_aes256gcm_aesni.c`（x86-64 AES-NI 专用）
 *    · 且它在 `src/libsodium/Makefile.am` 里属于 `libaesni_la_SOURCES`
 *      —— 那是**另一个只在 x86-64 上构建的方便库**，不在 `libsodium_la_SOURCES` 里。
 *
 *  也就是说"该平台没有这个算法"是**官方既定语义**：无硬件实现时
 *  `crypto_aead_aes256gcm_is_available()` 返回 0，调用方据此放弃该算法
 *  （libsodium 头文件里也明确建议改用 `crypto_aead_xchacha20poly1305_ietf_*`
 *   或 `crypto_secretbox`，见 include/sodium/crypto_aead_aes256gcm.h 顶部注释）。
 *
 *  但 sodiumoxide 的 `aead` 模块把 AES-GCM 与 `box_`/`secretbox` 放进了
 *  **同一个 CGU**。而 librustdesk_core 自 M4-A 起引用了
 *  `sodiumoxide::crypto::{box_, secretbox, sign}`（见 signaling.rs 的
 *  `secure_channel` / `create_symmetric_key_msg`），这个 CGU 于是被打进
 *  `librustdesk_core.a`；CMake 用 `--whole-archive` 链接，会把该 CGU **整体**拉入，
 *  于是链接期要求下面这 5 个符号存在 —— 在 aarch64 上它们本就不存在，构建失败：
 *
 *      ld.lld: error: undefined symbol: crypto_aead_aes256gcm_is_available
 *      >>> referenced by sodiumoxide.42f83c899c5c75de-cgu.0
 *      >>>   sodiumoxide-...-cgu.0.rcgu.o:(<Aes256Gcm>::new)
 *
 *  ⚠️ 试过 `-Wl,--gc-sections`，**无效**：lld 把 `--whole-archive` 引入的段
 *     当作 GC root，段级回收不会作用到它们（已实测：build.ninja 里确认选项带上了，
 *     仍报同样这 5 个符号）。
 *
 *  ⚠️ M3 时之所以没撞上：那时 librustdesk_core 还没有任何密码学代码，
 *     sodiumoxide 的对象**根本没进 .a**（554 成员 = 465 rust + 89 libsodium）。
 *     M4-A 加了信令后变成 727 成员（637 rust + 90 libsodium），才第一次带上这个 CGU。
 *     所以这是"里程碑推进暴露的既有缺口"，不是回归。
 *
 * ════════════════════════════════════════════════════════════════
 *  为什么这是"补语义"而不是"造假"
 * ────────────────────────────────────────────────────────────
 *  · `is_available()` 返回 0 —— 这正是官方在无实现平台上的返回值，语义完全一致；
 *  · 其余 4 个返回 -1（libsodium 的失败约定），并**打一条 error 日志**。
 *    本项目的信令只用 `box_` / `secretbox` / `sign`，**从不调用 AES-GCM**；
 *    因此一旦这些函数真被执行，就说明有人引入了非预期代码路径 ——
 *    日志让它可见，而不是静默算出错数据。
 *  · 没有伪造成功、没有返回假密钥、没有降级成弱算法。
 *
 * ⚠️ 若将来真需要 AES-256-GCM（例如对接只支持它的对端），**不要**在这里补实现：
 *    应改用 `xchacha20poly1305`（libsodium 官方推荐，且我们的构建里有完整实现）。
 */

#include <stddef.h>

#include "hilog/log.h"

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0xD0D1
#define LOG_TAG "RDLinkAesGcm"

/** 统一出口：记录"被调用了"并返回 -1。 */
static int rdlink_aesgcm_unavailable(const char *fn)
{
    OH_LOG_ERROR(LOG_APP,
                 "libsodium AES-256-GCM 在 aarch64 上无实现，%{public}s 不应被调用",
                 fn);
    return -1;
}

int crypto_aead_aes256gcm_is_available(void)
{
    /* 与官方在无硬件实现平台上的返回值一致；调用方看到 0 就该放弃该算法 */
    return 0;
}

int crypto_aead_aes256gcm_encrypt(unsigned char *c, unsigned long long *clen_p,
                                  const unsigned char *m, unsigned long long mlen,
                                  const unsigned char *ad, unsigned long long adlen,
                                  const unsigned char *nsec,
                                  const unsigned char *npub, const unsigned char *k)
{
    (void)c; (void)clen_p; (void)m; (void)mlen; (void)ad; (void)adlen;
    (void)nsec; (void)npub; (void)k;
    return rdlink_aesgcm_unavailable("crypto_aead_aes256gcm_encrypt");
}

int crypto_aead_aes256gcm_decrypt(unsigned char *m, unsigned long long *mlen_p,
                                  unsigned char *nsec,
                                  const unsigned char *c, unsigned long long clen,
                                  const unsigned char *ad, unsigned long long adlen,
                                  const unsigned char *npub, const unsigned char *k)
{
    (void)m; (void)mlen_p; (void)nsec; (void)c; (void)clen;
    (void)ad; (void)adlen; (void)npub; (void)k;
    return rdlink_aesgcm_unavailable("crypto_aead_aes256gcm_decrypt");
}

int crypto_aead_aes256gcm_encrypt_detached(unsigned char *c, unsigned char *mac,
                                           unsigned long long *maclen_p,
                                           const unsigned char *m, unsigned long long mlen,
                                           const unsigned char *ad, unsigned long long adlen,
                                           const unsigned char *nsec,
                                           const unsigned char *npub, const unsigned char *k)
{
    (void)c; (void)mac; (void)maclen_p; (void)m; (void)mlen; (void)ad; (void)adlen;
    (void)nsec; (void)npub; (void)k;
    return rdlink_aesgcm_unavailable("crypto_aead_aes256gcm_encrypt_detached");
}

int crypto_aead_aes256gcm_decrypt_detached(unsigned char *m, unsigned char *nsec,
                                           const unsigned char *c, unsigned long long clen,
                                           const unsigned char *mac,
                                           const unsigned char *ad, unsigned long long adlen,
                                           const unsigned char *npub, const unsigned char *k)
{
    (void)m; (void)nsec; (void)c; (void)clen; (void)mac; (void)ad; (void)adlen;
    (void)npub; (void)k;
    return rdlink_aesgcm_unavailable("crypto_aead_aes256gcm_decrypt_detached");
}
