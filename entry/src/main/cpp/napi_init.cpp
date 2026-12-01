/**
 * RDLink NAPI 桥（libentry.so）
 *
 * 职责边界（PRD §5.2）：**只做类型与线程边界转换，不承载任何业务逻辑**。
 * 业务判断一律留在 ArkTS 服务层，否则核心与 UI 会通过 C++ 层隐式耦合。
 *
 * ════════════════════════════════════════════════════════════════
 *  关于"没有核心库也能构建"
 * ────────────────────────────────────────────────────────────
 *  当 core/librustdesk_core.a 缺失时，CMake 会定义 RDLINK_CORE_ABSENT，
 *  本文件用桩实现顶替所有 rdlink_* 符号。这样：
 *    · M1（可编译出 HAP）不被 R-02 协议验证阻塞；
 *    · HAP 装到真机后 App 能启动，走到 FR-01-1 的错误页（明确提示核心不可用），
 *      而不是白屏或启动即崩 —— 这对排查"是环境问题还是代码问题"至关重要。
 *
 * ════════════════════════════════════════════════════════════════
 *  跨线程回调：必须用 ThreadSafeFunction
 * ────────────────────────────────────────────────────────────
 *  Rust 核心的事件（视频帧、连接状态）产生在核心自己的工作线程上。
 *  直接在这些线程上调用 napi_call_function 会破坏 ArkTS 运行时的单线程假设，
 *  典型表现是随机崩溃或状态错乱 —— 且极难复现。因此所有事件一律经
 *  napi_threadsafe_function 投递回 ArkTS 线程。
 */

#include <string>
#include <vector>
#include <map>
#include <mutex>
#include <atomic>
#include <cstring>

#include "napi/native_api.h"
#include "hilog/log.h"

#include "rustdesk_core.h"

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0xD0D1
#define LOG_TAG "RDLinkNAPI"

#define LOGI(...) OH_LOG_INFO(LOG_APP, __VA_ARGS__)
#define LOGE(...) OH_LOG_ERROR(LOG_APP, __VA_ARGS__)

// ─────────────────────────────────────────────────────────────
// 核心符号：有库里就用真实的，没有就落到桩
// ─────────────────────────────────────────────────────────────

#ifdef RDLINK_CORE_ABSENT

// 桩实现统一返回"核心不可用"，由 ArkTS 侧转成 FR-01-1 错误页文案。
// 注意：桩**不伪造成功**，也不返回假 ID —— 伪造会让上层以为核心正常。
namespace {
constexpr const char *kCoreAbsent = "core_unavailable";
int g_stub_ready = 0;
}

int32_t rdlink_core_init(const char *) {
    LOGI("核心静态库缺失，使用桩实现");
    return 1;  // 非 0 = 初始化失败
}
void rdlink_core_deinit(void) {}
char *rdlink_core_version(void) { return strdup("stub"); }
char *rdlink_get_my_id(void) { return strdup(""); }
char *rdlink_get_uuid(void) { return strdup(""); }
char *rdlink_regenerate_id(void) { return strdup(""); }
int32_t rdlink_set_server_config(const char *, const char *, const char *) { return 1; }
int32_t rdlink_start_service(void) { return 1; }
int32_t rdlink_stop_service(void) { return 1; }
int32_t rdlink_svc_state(void) { return 3; }  // FAILED
int64_t rdlink_svc_last_reg_at(void) { return 0; }
char *rdlink_svc_last_error(void) { return strdup(kCoreAbsent); }
char *rdlink_connect(const char *, const char *, int32_t, int32_t, int32_t) { return strdup(""); }
char *rdlink_session_state(const char *) { return strdup(""); }
int32_t rdlink_disconnect(const char *) { return 1; }
void rdlink_send_mouse(const char *, int32_t, int32_t, int32_t, int32_t) {}
void rdlink_send_key(const char *, int32_t, int32_t, int32_t, int32_t, int32_t, const char *) {}
void rdlink_send_clipboard(const char *, const char *) {}
int32_t rdlink_send_text(const char *, const char *) { return 1; }
int32_t rdlink_send_control_key(const char *, const char *, int32_t) { return 1; }
int32_t rdlink_send_combo(const char *, const char *, const char *) { return 1; }
void rdlink_send_wheel(const char *, int32_t) {}
void rdlink_send_wheel_xy(const char *, int32_t, int32_t) {}
int32_t rdlink_send_2fa(const char *, const char *) { return 1; }
int32_t rdlink_send_char(const char *, int32_t) { return 1; }
int32_t rdlink_switch_display(const char *, int32_t) { return 1; }
int32_t rdlink_set_quality(const char *, const char *) { return 1; }
int32_t rdlink_request_keyframe(const char *) { return 1; }
int32_t rdlink_bind_surface(const char *) { return 1; }
int32_t rdlink_unbind_surface(void) { return 1; }
char *rdlink_lan_peers(void) { return strdup("[]"); }
char *rdlink_video_info(void) { return strdup("{}"); }
char *rdlink_video_probe(void) { return strdup("{}"); }
int64_t rdlink_audio_pop(float *out, int32_t cap) { (void)out; (void)cap; return -1; }
char *rdlink_audio_info(void) { return strdup("{}"); }
int32_t rdlink_set_audio_enabled(const char *, int32_t) { return 1; }
int32_t rdlink_mic_push(const float *samples, int32_t count) { (void)samples; (void)count; return 1; }
int32_t rdlink_mic_set_enabled(const char *, int32_t) { return 1; }
char *rdlink_mic_info(void) { return strdup("{}"); }
int64_t rdlink_set_viewport(int32_t, int32_t, int32_t, int32_t) { return 0; }
int64_t rdlink_viewport_applied(void) { return 0; }
void rdlink_string_free(char *p) { if (p) free(p); }

#endif  // RDLINK_CORE_ABSENT

// ─────────────────────────────────────────────────────────────
// 工具
// ─────────────────────────────────────────────────────────────

namespace {

/** 读取 UTF-8 字符串参数；缺失或类型不符返回空串 */
std::string getStringArg(napi_env env, napi_value v) {
    size_t len = 0;
    if (napi_get_value_string_utf8(env, v, nullptr, 0, &len) != napi_ok) {
        return std::string();
    }
    std::string s(len, '\0');
    size_t written = 0;
    napi_get_value_string_utf8(env, v, &s[0], len + 1, &written);
    s.resize(written);
    return s;
}

int32_t getIntArg(napi_env env, napi_value v, int32_t def) {
    int32_t out = def;
    if (napi_get_value_int32(env, v, &out) != napi_ok) {
        return def;
    }
    return out;
}

/** 把核心返回的 char* 转成 JS string 并释放（核心分配的必须由核心释放） */
napi_value takeCoreString(napi_env env, char *p) {
    napi_value out = nullptr;
    if (p == nullptr) {
        napi_get_null(env, &out);
        return out;
    }
    napi_create_string_utf8(env, p, NAPI_AUTO_LENGTH, &out);
    rdlink_string_free(p);
    return out;
}

napi_value makeBool(napi_env env, bool b) {
    napi_value out = nullptr;
    napi_get_boolean(env, b, &out);
    return out;
}

napi_value makeInt(napi_env env, int64_t v) {
    napi_value out = nullptr;
    napi_create_int64(env, v, &out);
    return out;
}

/**
 * 事件派发表。
 *
 * 每个事件名对应一个 ThreadSafeFunction。注册时创建，offAll 时释放。
 * 用 map + mutex 而不是固定成员，是为了让"新增事件"不需要改结构体布局。
 */
struct EventSlot {
    napi_threadsafe_function tsfn = nullptr;
};

std::mutex g_event_mutex;
std::map<std::string, EventSlot> g_events;

/** ThreadSafeFunction 的调用回调：在 ArkTS 线程上执行 */
void callJs(napi_env env, napi_value jsCb, void * /*context*/, void *data) {
    if (env == nullptr || jsCb == nullptr) {
        return;
    }
    // data 为堆上分配的 payload 字符串，由本函数负责释放
    char *payload = static_cast<char *>(data);
    napi_value arg = nullptr;
    if (payload != nullptr) {
        napi_create_string_utf8(env, payload, NAPI_AUTO_LENGTH, &arg);
        free(payload);
    } else {
        napi_get_null(env, &arg);
    }
    napi_value undef = nullptr;
    napi_get_undefined(env, &undef);
    napi_call_function(env, undef, jsCb, 1, &arg, nullptr);
}

}  // namespace

// ─────────────────────────────────────────────────────────────
// 导出：生命周期与身份
// ─────────────────────────────────────────────────────────────

static napi_value JsCoreInit(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string dir = argc > 0 ? getStringArg(env, args[0]) : std::string();
    int32_t rc = rdlink_core_init(dir.c_str());
    return makeInt(env, rc);
}

static napi_value JsCoreDeinit(napi_env, napi_callback_info) {
    rdlink_core_deinit();
    return nullptr;
}

static napi_value JsCoreVersion(napi_env env, napi_callback_info) {
    return takeCoreString(env, rdlink_core_version());
}

static napi_value JsGetMyId(napi_env env, napi_callback_info) {
    return takeCoreString(env, rdlink_get_my_id());
}

static napi_value JsGetUuid(napi_env env, napi_callback_info) {
    return takeCoreString(env, rdlink_get_uuid());
}

static napi_value JsRegenerateId(napi_env env, napi_callback_info) {
    return takeCoreString(env, rdlink_regenerate_id());
}

// ─────────────────────────────────────────────────────────────
// 导出：服务器配置与注册
// ─────────────────────────────────────────────────────────────

static napi_value JsSetServerConfig(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string idServer = argc > 0 ? getStringArg(env, args[0]) : std::string();
    std::string relay = argc > 1 ? getStringArg(env, args[1]) : std::string();
    std::string key = argc > 2 ? getStringArg(env, args[2]) : std::string();
    return makeInt(env, rdlink_set_server_config(idServer.c_str(), relay.c_str(), key.c_str()));
}

static napi_value JsStartService(napi_env env, napi_callback_info) {
    return makeInt(env, rdlink_start_service());
}

static napi_value JsStopService(napi_env env, napi_callback_info) {
    return makeInt(env, rdlink_stop_service());
}

static napi_value JsSvcState(napi_env env, napi_callback_info) {
    return makeInt(env, rdlink_svc_state());
}

static napi_value JsSvcLastRegAt(napi_env env, napi_callback_info) {
    return makeInt(env, rdlink_svc_last_reg_at());
}

static napi_value JsSvcLastError(napi_env env, napi_callback_info) {
    return takeCoreString(env, rdlink_svc_last_error());
}

// ─────────────────────────────────────────────────────────────
// 导出：会话
// ─────────────────────────────────────────────────────────────

static napi_value JsConnect(napi_env env, napi_callback_info info) {
    size_t argc = 5;
    napi_value args[5] = {nullptr, nullptr, nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string peer = argc > 0 ? getStringArg(env, args[0]) : std::string();
    std::string pwd = argc > 1 ? getStringArg(env, args[1]) : std::string();
    int32_t directOnly = argc > 2 ? getIntArg(env, args[2], 0) : 0;
    int32_t forceRelay = argc > 3 ? getIntArg(env, args[3], 0) : 0;
    int32_t display = argc > 4 ? getIntArg(env, args[4], 0) : 0;
    return takeCoreString(env, rdlink_connect(peer.c_str(), pwd.c_str(), directOnly, forceRelay, display));
}

static napi_value JsSessionState(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string sid = argc > 0 ? getStringArg(env, args[0]) : std::string();
    // 未命中/参数为空时核心返回空串，ArkTS 侧安全解析后忽略。
    return takeCoreString(env, rdlink_session_state(sid.c_str()));
}

static napi_value JsDisconnect(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string sid = argc > 0 ? getStringArg(env, args[0]) : std::string();
    return makeInt(env, rdlink_disconnect(sid.c_str()));
}

// ─────────────────────────────────────────────────────────────
// 导出：输入回传
// ─────────────────────────────────────────────────────────────

static napi_value JsSendMouse(napi_env env, napi_callback_info info) {
    size_t argc = 5;
    napi_value args[5] = {nullptr, nullptr, nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 5) {
        return nullptr;
    }
    std::string sid = getStringArg(env, args[0]);
    rdlink_send_mouse(sid.c_str(), getIntArg(env, args[1], 0),
                      getIntArg(env, args[2], 0), getIntArg(env, args[3], 0),
                      getIntArg(env, args[4], 0));
    return nullptr;
}

static napi_value JsSendKey(napi_env env, napi_callback_info info) {
    size_t argc = 7;
    napi_value args[7] = {nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 7) {
        return nullptr;
    }
    std::string sid = getStringArg(env, args[0]);
    std::string mode = getStringArg(env, args[6]);
    rdlink_send_key(sid.c_str(),
                    getIntArg(env, args[1], 0), getIntArg(env, args[2], 0),
                    getIntArg(env, args[3], 0), getIntArg(env, args[4], 0),
                    getIntArg(env, args[5], 0), mode.c_str());
    return nullptr;
}

static napi_value JsSendClipboard(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 2) {
        return nullptr;
    }
    std::string sid = getStringArg(env, args[0]);
    std::string text = getStringArg(env, args[1]);
    rdlink_send_clipboard(sid.c_str(), text.c_str());
    return nullptr;
}

static napi_value JsSendText(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 2) {
        return nullptr;
    }
    std::string sid = getStringArg(env, args[0]);
    std::string text = getStringArg(env, args[1]);
    return makeInt(env, rdlink_send_text(sid.c_str(), text.c_str()));
}

static napi_value JsSendControlKey(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 3) {
        return nullptr;
    }
    std::string sid = getStringArg(env, args[0]);
    std::string name = getStringArg(env, args[1]);
    return makeInt(env, rdlink_send_control_key(sid.c_str(), name.c_str(), getIntArg(env, args[2], 0)));
}

static napi_value JsSendChar(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 2) {
        return nullptr;
    }
    std::string sid = getStringArg(env, args[0]);
    return makeInt(env, rdlink_send_char(sid.c_str(), getIntArg(env, args[1], 0)));
}

static napi_value JsSendCombo(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 3) {
        return nullptr;
    }
    std::string sid = getStringArg(env, args[0]);
    std::string mods = getStringArg(env, args[1]);
    std::string key = getStringArg(env, args[2]);
    return makeInt(env, rdlink_send_combo(sid.c_str(), mods.c_str(), key.c_str()));
}

// 滚轮：一格 = Windows WHEEL_DELTA(120)；正 = 上滚、负 = 下滚。
// 滚轮作用于远端光标当前位置的窗口，调用方负责先把光标就位。
static napi_value JsSendWheel(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 2) {
        return nullptr;
    }
    std::string sid = getStringArg(env, args[0]);
    rdlink_send_wheel(sid.c_str(), getIntArg(env, args[1], 0));
    return nullptr;
}

// 双轴滚轮（0.4.66 水平滚动）：args[1]=notches_x，args[2]=notches_y。
static napi_value JsSendWheelXy(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 3) {
        return nullptr;
    }
    std::string sid = getStringArg(env, args[0]);
    rdlink_send_wheel_xy(sid.c_str(), getIntArg(env, args[1], 0), getIntArg(env, args[2], 0));
    return nullptr;
}

// 连接时两步验证：提交验证码。返回 0 = 已受理；非 0 = 没有会话在等码。
static napi_value JsSend2fa(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 2) {
        return makeInt(env, 1);
    }
    std::string sid = getStringArg(env, args[0]);
    std::string code = getStringArg(env, args[1]);
    return makeInt(env, rdlink_send_2fa(sid.c_str(), code.c_str()));
}

// ─────────────────────────────────────────────────────────────
// 导出：会话内控制与渲染面
// ─────────────────────────────────────────────────────────────

static napi_value JsSwitchDisplay(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 2) {
        return makeInt(env, 1);
    }
    std::string sid = getStringArg(env, args[0]);
    return makeInt(env, rdlink_switch_display(sid.c_str(), getIntArg(env, args[1], 0)));
}

static napi_value JsSetQuality(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 2) {
        return makeInt(env, 1);
    }
    std::string sid = getStringArg(env, args[0]);
    std::string level = getStringArg(env, args[1]);
    return makeInt(env, rdlink_set_quality(sid.c_str(), level.c_str()));
}

static napi_value JsRequestKeyframe(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string sid = argc > 0 ? getStringArg(env, args[0]) : std::string();
    return makeInt(env, rdlink_request_keyframe(sid.c_str()));
}

static napi_value JsBindSurface(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string sid = argc > 0 ? getStringArg(env, args[0]) : std::string();
    return makeInt(env, rdlink_bind_surface(sid.c_str()));
}

static napi_value JsUnbindSurface(napi_env env, napi_callback_info) {
    return makeInt(env, rdlink_unbind_surface());
}

static napi_value JsLanPeers(napi_env env, napi_callback_info) {
    return takeCoreString(env, rdlink_lan_peers());
}

static napi_value JsVideoInfo(napi_env env, napi_callback_info) {
    return takeCoreString(env, rdlink_video_info());
}

static napi_value JsVideoProbe(napi_env env, napi_callback_info) {
    return takeCoreString(env, rdlink_video_probe());
}

// ── 视口（0.4.39 ROI 重光栅化）────────────────────────────────

/** setViewport(x: number, y: number, w: number, h: number): number —— 返回 epoch */
static napi_value JsSetViewport(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value args[4] = {nullptr, nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 4) {
        return makeInt(env, 0);
    }
    return makeInt(env, rdlink_set_viewport(getIntArg(env, args[0], 0),
                                            getIntArg(env, args[1], 0),
                                            getIntArg(env, args[2], 0),
                                            getIntArg(env, args[3], 0)));
}

/** viewportApplied(): number —— 最近已上屏帧的视口 epoch */
static napi_value JsViewportApplied(napi_env env, napi_callback_info) {
    return makeInt(env, rdlink_viewport_applied());
}

// ── 音频（0.4.35）────────────────────────────────────────────

/** audioPop(out: Float32Array, count: number): number —— 取 PCM，返回样本数（负值=参数非法）
 *  0.4.49 修复：本引擎 napi_get_typedarray_info 的 length 返回字节数（非规范的元素数，
 *  probe 实锤 960 元素报 3840），改为 ArkTS 显式传 count，native 校验防越界。 */
static napi_value JsAudioPop(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 1) {
        return makeInt(env, -1);
    }
    napi_typedarray_type type;
    size_t length = 0;  // 元素个数（规范）或字节数（本引擎怪癖，probe2 实锤）
    void *data = nullptr;
    napi_value arraybuffer;
    size_t byte_offset = 0;
    if (napi_get_typedarray_info(env, args[0], &type, &length, &data, &arraybuffer,
                                 &byte_offset) != napi_ok ||
        type != napi_float32_array || data == nullptr) {
        return makeInt(env, -1);
    }
    size_t buf_bytes = 0;
    if (napi_get_arraybuffer_info(env, arraybuffer, nullptr, &buf_bytes) != napi_ok) {
        return makeInt(env, -1);
    }
    size_t avail_elems = (buf_bytes - byte_offset) / 4;
    // 显式 count（ArkTS 传 samples.length）优先；无则退化为缓冲容量（绝不越界）
    int32_t count = -1;
    if (argc >= 2) {
        napi_get_value_int32(env, args[1], &count);
    }
    if (count < 0 || (size_t)count > avail_elems) {
        count = (int32_t)avail_elems;
    }
    return makeInt(env,
                   rdlink_audio_pop(static_cast<float *>(data), count));
}

/** audioInfo(): string —— 观测 JSON */
static napi_value JsAudioInfo(napi_env env, napi_callback_info) {
    return takeCoreString(env, rdlink_audio_info());
}

/** setAudioEnabled(sessionId: string, enabled: boolean): number */
static napi_value JsSetAudioEnabled(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 2) {
        return makeInt(env, 1);
    }
    std::string sid = getStringArg(env, args[0]);
    bool enabled = false;
    napi_get_value_bool(env, args[1], &enabled);
    return makeInt(env, rdlink_set_audio_enabled(sid.c_str(), enabled ? 1 : 0));
}

// ── 麦克风（0.4.37 双向语音）────────────────────────────────

// 0.4.49-diag: forced rebuild marker (verify that the napi layer isn't reused by incremental caching)
/** micPush(samples: Float32Array, count: number): number —— 喂 PCM（f32 单声道 48k），返回 0/负值
 *  0.4.49 修复：probe2 实锤本引擎 napi_get_typedarray_info 的 length 返回**字节数**
 *  （960 元素报 3840），导致核心以 4 倍速率吃进越界垃圾样本（上行「闷/哒哒/bi-bo」
 *  总根因）。改为 ArkTS 显式传 count，native 校验 count ≤ 缓冲容量防越界。 */
static napi_value JsMicPush(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 1) {
        return makeInt(env, -1);
    }
    napi_typedarray_type type;
    size_t length = 0;  // 元素个数（规范）或字节数（本引擎怪癖）
    void *data = nullptr;
    napi_value arraybuffer;
    size_t byte_offset = 0;
    if (napi_get_typedarray_info(env, args[0], &type, &length, &data, &arraybuffer,
                                 &byte_offset) != napi_ok ||
        type != napi_float32_array || data == nullptr) {
        return makeInt(env, -1);
    }
    size_t buf_bytes = 0;
    if (napi_get_arraybuffer_info(env, arraybuffer, nullptr, &buf_bytes) != napi_ok) {
        return makeInt(env, -1);
    }
    size_t avail_elems = (buf_bytes - byte_offset) / 4;
    int32_t count = -1;
    if (argc >= 2) {
        napi_get_value_int32(env, args[1], &count);
    }
    if (count < 0 || (size_t)count > avail_elems) {
        count = (int32_t)avail_elems;  // 兜底：绝不越界读
    }
    // 0.4.49-fix 验证探针：前 3 次调用打印 length 与 count 对比
    {
        static std::atomic<int> s_fixLeft{3};
        int left = s_fixLeft.load(std::memory_order_relaxed);
        if (left > 0) {
            s_fixLeft.store(left - 1, std::memory_order_relaxed);
            LOGI("[mic-fix] napi_len=%{public}d count=%{public}d", (int)length, count);
        }
    }
    return makeInt(env,
                   rdlink_mic_push(static_cast<const float *>(data), count));
}

/** micInfo(): string —— 观测 JSON */
static napi_value JsMicInfo(napi_env env, napi_callback_info) {
    return takeCoreString(env, rdlink_mic_info());
}

/** setMicEnabled(sessionId: string, enabled: boolean): number */
static napi_value JsMicSetEnabled(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 2) {
        return makeInt(env, 1);
    }
    std::string sid = getStringArg(env, args[0]);
    bool enabled = false;
    napi_get_value_bool(env, args[1], &enabled);
    return makeInt(env, rdlink_mic_set_enabled(sid.c_str(), enabled ? 1 : 0));
}

// ─────────────────────────────────────────────────────────────
// 导出：事件注册（ThreadSafeFunction）
// ─────────────────────────────────────────────────────────────

/**
 * on(event, cb)
 *
 * 为每个事件创建一个 napi_threadsafe_function，容量 0（不排队，由调用方
 * 保证不淹没）—— 视频帧这类高频事件若排队会直接把内存打满。
 */
static napi_value JsOn(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 2) {
        return nullptr;
    }
    std::string event = getStringArg(env, args[0]);
    napi_value jsCb = args[1];
    napi_valuetype vt = napi_undefined;
    napi_typeof(env, jsCb, &vt);
    if (vt != napi_function) {
        LOGE("on(%s): 第二个参数必须是函数", event.c_str());
        return nullptr;
    }

    std::lock_guard<std::mutex> lock(g_event_mutex);
    auto it = g_events.find(event);
    if (it != g_events.end() && it->second.tsfn != nullptr) {
        // 重复注册同一事件：先释放旧的，避免泄漏
        napi_release_threadsafe_function(it->second.tsfn, napi_tsfn_release);
        it->second.tsfn = nullptr;
    }

    napi_value resourceName = nullptr;
    napi_create_string_utf8(env, event.c_str(), NAPI_AUTO_LENGTH, &resourceName);
    napi_threadsafe_function tsfn = nullptr;
    napi_status st = napi_create_threadsafe_function(
        env, jsCb, nullptr, resourceName,
        0, 1, nullptr, nullptr, nullptr, callJs, &tsfn);
    if (st != napi_ok) {
        LOGE("创建 ThreadSafeFunction 失败: %s (%d)", event.c_str(), st);
        return nullptr;
    }
    g_events[event] = EventSlot{tsfn};
    LOGI("事件已注册: %s", event.c_str());
    return nullptr;
}

static napi_value JsOffAll(napi_env, napi_callback_info) {
    std::lock_guard<std::mutex> lock(g_event_mutex);
    for (auto &kv : g_events) {
        if (kv.second.tsfn != nullptr) {
            napi_release_threadsafe_function(kv.second.tsfn, napi_tsfn_release);
            kv.second.tsfn = nullptr;
        }
    }
    g_events.clear();
    LOGI("全部事件回调已注销");
    return nullptr;
}

/**
 * emit(event, payloadJson)
 *
 * 供核心侧（或测试）把事件投递到 ArkTS 线程。**任意线程可调用**。
 *
 * 之所以把 emit 暴露到 JS 层：在核心库尚未接入时，测试与联调可以用它在
 * ArkTS 侧构造事件，直接验证会话状态机、留痕联动与 UI 反应 —— 而不必
 * 等到真机与核心就绪。核心接入后由 C/C++ 侧直接调用同一机制。
 */
static napi_value JsEmit(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 1) {
        return nullptr;
    }
    std::string event = getStringArg(env, args[0]);
    std::string payload = argc > 1 ? getStringArg(env, args[1]) : std::string();

    napi_threadsafe_function tsfn = nullptr;
    {
        std::lock_guard<std::mutex> lock(g_event_mutex);
        auto it = g_events.find(event);
        if (it == g_events.end() || it->second.tsfn == nullptr) {
            return makeBool(env, false);
        }
        tsfn = it->second.tsfn;
    }
    char *copy = static_cast<char *>(malloc(payload.size() + 1));
    if (copy == nullptr) {
        return makeBool(env, false);
    }
    memcpy(copy, payload.c_str(), payload.size() + 1);
    napi_status st = napi_call_threadsafe_function(tsfn, copy, napi_tsfn_nonblocking);
    if (st != napi_ok) {
        free(copy);
        return makeBool(env, false);
    }
    return makeBool(env, true);
}

static napi_value JsIsCoreAbsent(napi_env env, napi_callback_info) {
#ifdef RDLINK_CORE_ABSENT
    return makeBool(env, true);
#else
    return makeBool(env, false);
#endif
}

// ─────────────────────────────────────────────────────────────
// 模块注册
// ─────────────────────────────────────────────────────────────

EXTERN_C_START
static napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"coreInit", nullptr, JsCoreInit, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"coreDeinit", nullptr, JsCoreDeinit, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"coreVersion", nullptr, JsCoreVersion, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getMyId", nullptr, JsGetMyId, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getUuid", nullptr, JsGetUuid, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"regenerateId", nullptr, JsRegenerateId, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setServerConfig", nullptr, JsSetServerConfig, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startService", nullptr, JsStartService, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stopService", nullptr, JsStopService, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"svcState", nullptr, JsSvcState, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"svcLastRegAt", nullptr, JsSvcLastRegAt, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"svcLastError", nullptr, JsSvcLastError, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"connect", nullptr, JsConnect, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"sessionState", nullptr, JsSessionState, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"disconnect", nullptr, JsDisconnect, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"sendMouse", nullptr, JsSendMouse, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"sendKey", nullptr, JsSendKey, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"sendClipboard", nullptr, JsSendClipboard, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"sendText", nullptr, JsSendText, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"sendControlKey", nullptr, JsSendControlKey, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"sendCombo", nullptr, JsSendCombo, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"sendWheel", nullptr, JsSendWheel, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"sendWheelXy", nullptr, JsSendWheelXy, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"send2fa", nullptr, JsSend2fa, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"sendChar", nullptr, JsSendChar, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"switchDisplay", nullptr, JsSwitchDisplay, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setQuality", nullptr, JsSetQuality, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"requestKeyframe", nullptr, JsRequestKeyframe, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"bindSurface", nullptr, JsBindSurface, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"unbindSurface", nullptr, JsUnbindSurface, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setViewport", nullptr, JsSetViewport, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"viewportApplied", nullptr, JsViewportApplied, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"lanPeers", nullptr, JsLanPeers, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"videoInfo", nullptr, JsVideoInfo, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"videoProbe", nullptr, JsVideoProbe, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"audioPop", nullptr, JsAudioPop, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"audioInfo", nullptr, JsAudioInfo, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setAudioEnabled", nullptr, JsSetAudioEnabled, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"micPush", nullptr, JsMicPush, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"micInfo", nullptr, JsMicInfo, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setMicEnabled", nullptr, JsMicSetEnabled, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"on", nullptr, JsOn, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"offAll", nullptr, JsOffAll, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"emit", nullptr, JsEmit, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"isCoreAbsent", nullptr, JsIsCoreAbsent, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    LOGI("libentry.so 已加载");
    return exports;
}
EXTERN_C_END

static napi_module entryModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "entry",
    .nm_priv = nullptr,
    .reserved = {0},
};

extern "C" __attribute__((constructor)) void RegisterEntryModule(void) {
    napi_module_register(&entryModule);
}
