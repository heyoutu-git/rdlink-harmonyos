/**
 * librustdesk_core 的 C ABI 头文件（与 Rust 侧 `#[no_mangle] extern "C"` 导出对应）。
 *
 * ⚠️ 本头文件是**两端共同契约**：
 *    Rust 侧（libs/librustdesk_core/ffi.rs）与 C++ 侧（napi_init.cpp）必须同时改。
 *    任何一侧单独改动都会导致符号找不到或参数错位 —— 且 ABI 错位不会在编译期
 *    报错，只会在运行期崩溃或读到脏数据。
 *
 * 字符串约定：所有 `const char*` 入参为 UTF-8 且以 NUL 结尾；
 *            所有返回 `char*` 由核心分配（rdlink_string_free 释放），
 *            调用方不得 free 也更不得自行释放。
 */

#ifndef RDLINK_CORE_H
#define RDLINK_CORE_H

#include <stdint.h>

/*
 * ── int32_t 返回码（Rust 侧产生，C++/ArkTS 侧消费）──────────────────
 *
 * 约定：0 = 成功；非 0 = 失败。C++ 侧把非 0 值原样上抛，ArkTS 侧格式化为
 * `rc=N` 放进错误 detail（CoreBridgeImpl.checkRc）。
 *
 * ⚠️ 因此**不要**让失败一律返回 1：那样所有失败都长成 `rc=1`，
 *    排查时无法区分"没初始化"和"本里程碑还没实现"。
 *    桩实现（RDLINK_CORE_ABSENT）返回的 1 只表示"核心不可用"，
 *    那是另一回事 —— 桩通过 isCoreAbsent() 单独上报，不靠 rc。
 */
#define RDLINK_OK                   0

/* 未初始化：没调过 rdlink_core_init，或已 rdlink_core_deinit */
#define RDLINK_E_NOT_INITIALIZED    1

/* 参数非法：空指针、空字符串、非 UTF-8 —— 调用方传错了，不是环境问题 */
#define RDLINK_E_INVALID_ARG        2

/* 重复初始化：rdlink_core_init 被调了两次而没有 deinit */
#define RDLINK_E_ALREADY_INITIALIZED 3

/* I/O 失败：配置目录建不出来 / 不可写 / 配置文件读写失败 */
#define RDLINK_E_IO                 4

/* 本里程碑尚未实现的子系统（会话 / 视频 / 局域网发现）。
 * 这是**诚实的能力边界标注**：表示"这段代码还没写"，而不是"写了但失败了"。
 * 上层据此显示"当前版本不支持"，而不是让用户反复重试一个不可能成功的行为。
 * ⚠️ 信令注册自 M4-A 起是**真实实现**，失败走下面的 signaling_* token，不再走这个码。 */
#define RDLINK_E_NOT_IMPLEMENTED    5

/* 内部错误，包含在 FFI 边界捕获到的 panic */
#define RDLINK_E_INTERNAL           6

/*
 * ── rdlink_svc_last_error() 的取值 ────────────────────────────────
 *
 * 该函数返回**机器可读 token**（短标识），不是给人看的句子 ——
 * 文案的翻译与本地化在 ArkTS 侧做（`common/ServiceErr.ets` 的 token → 文案表）。
 * 枚举：
 *   core_unavailable            桩构建（静态库缺失）
 *   not_initialized             没初始化就调用了需要初始化的接口
 *   idle                        尚未开始注册 / 已停止
 *   session_not_implemented     会话内控制（输入回传 / 切显示器 / 画质）尚未实现
 *                               —— **不含连接建立**，后者自 M4-C 起是真实实现
 *   video_not_implemented       画面子系统尚未实现
 *   video_bind_failed           绑定渲染面失败（surfaceId 非法 / 解码泵起不来）
 *   init_failed                 初始化阶段失败（目录不可写等）
 *
 * ── 信令注册（M4-A）的失败 token ──
 * 这一组刻意做细：四种原因（配置 / 网络 / 密钥 / 服务端应答）的处置方式完全不同，
 * 归一成一句"注册失败"就把四条排查路径全堵上了。
 *   signaling_server_unset      ID 服务器地址为空
 *   signaling_key_missing       Key 不是合法的 32 字节 base64 公钥
 *   signaling_connect_failed    TCP 连接失败（拒绝 / 无路由 / DNS 失败）
 *   signaling_connect_timeout   连接超时（多半是公网端口没映射或服务未监听）
 *   signaling_handshake_failed  密钥交换失败（Key 与服务端不匹配等）
 *   signaling_timeout           长时间收不到服务端任何消息（含心跳）
 *   signaling_closed            连接被对端关闭 / 本机读写出错
 *   signaling_protocol_error    协议层错误（消息解析失败、结果取值未知）
 *   signaling_uuid_mismatch     服务端记录的 UUID 与本机不一致（**不会自动换 ID**）
 *   signaling_not_deployed      服务端要求先登记设备
 *   signaling_rejected          服务端以其它原因拒绝（ID 已存在 / 过频 / 格式非法）
 *   signaling_internal          后台任务拉起失败（环境问题，不是配置问题）
 *
 * ── 会话建立（M4-B）的失败 token ──
 * 打洞协商是**非对称**的：服务端把请求转给对端、等对端回话之后才回复发起方。
 * 因此"一直没响应"和"被明确拒绝"是两条完全不同的路径 —— 前者要重试，后者要去改配置。
 * 下面每个 token 都能直接指到下一步该做什么。
 *   session_id_not_exist        对端 ID 在 ID 服务器上不存在（ID 填错了）
 *   session_peer_offline        对端已注册但没有心跳（超过 30 秒），判定为离线
 *   session_key_mismatch        本机 Key 与该 ID 服务器不一致（两端必须填同一个 Key）
 *   session_key_overuse         该 Key 的授权设备数已超限
 *   session_punch_failed        打洞尝试用尽仍未拿到对端地址（NAT 不兼容等）
 *   session_relay_refused       对端或中继服务器拒绝（含对方给的拒绝原因文本）
 *   session_relay_failed        中继退路本身不可用（连接 / 登记中转服务器失败）
 *
 * ── 会话握手与登录（M4-C）的失败 token ──
 * 这一组是"已经知道对端在哪、但没能跟它本人说上话"，与上面那组的归因完全不同：
 * 上面是**找不到 / 连不上**，这里是**连上了但没被认作可通信的会话**。
 *   session_connect_failed      已拿到对端地址却连不上（NAT 不兼容、对端已离开）
 *   session_handshake_failed    加密握手失败（对端身份验签不过；**拒绝降级明文**）
 *   session_peer_id_mismatch    ⚠️ ID 服务器签发的对端公钥与目标 ID 不符 ——
 *                                这是**安全事件**，处置是终止本次连接而**不是重试**
 *   session_login_rejected      对端拒绝登录（密码错 / 对端未接受连接）
 *   session_need_2fa            对端要求二次验证（动态码）——
 *                                与"密码错"刻意分开：合并会让用户反复去改密码
 *
 * ── 发起连接的入参 / 前置状态（M4-C 的 FFI 层）──
 * 这一组不是"对端的问题"，而是**本机这次调用本身就不该发生**：
 * 参数写错、没配服务器、或上一个会话还没结束又点了一次。
 * 与前两组分开，是因为它们**不需要排查网络与对端**，改本机状态即可。
 *   invalid_argument            入参不合法（对端 ID 为空；「仅直连」+「强制中继」互斥同时开启）
 *   session_server_unset        尚未配置 ID 服务器（会话路径必须走 TCP，地址缺失即无法发起）
 *   session_already_active      已有活跃会话未结束 —— 一个进程同一时刻只允许一个会话
 *
 * 返回值需 rdlink_string_free；无错误时返回 NULL。
 */

#ifdef __cplusplus
extern "C" {
#endif

/* ── 生命周期 ─────────────────────────────────────────────── */

/** 初始化核心；config_dir 为可写目录（UTF-8）。返回 0 成功，非 0 为错误码。 */
int32_t rdlink_core_init(const char *config_dir);

/** 关闭核心并释放资源。 */
void rdlink_core_deinit(void);

/** 核心/协议版本，形如 "1.4.9"。返回值需 rdlink_string_free。 */
char *rdlink_core_version(void);

/* ── 身份 ─────────────────────────────────────────────────── */

/** 本机 ID（9~10 位数字）。返回值需 rdlink_string_free。 */
char *rdlink_get_my_id(void);

/** 设备 UUID（服务端识别用）。 */
char *rdlink_get_uuid(void);

/** 重新生成 ID；返回新的 ID。 */
char *rdlink_regenerate_id(void);

/* ── 服务器配置与注册 ─────────────────────────────────────── */

/** 写入服务器配置。relay_server / server_key 可为 NULL。 */
int32_t rdlink_set_server_config(const char *id_server,
                                const char *relay_server,
                                const char *server_key);

/**
 * 启动信令注册与心跳（M4-A，**异步**）。
 *
 * ⚠️ 返回 0 只表示"后台任务已拉起"，**不表示已注册成功**。注册结果必须通过
 *    rdlink_svc_state / rdlink_svc_last_reg_at / rdlink_svc_last_error 观察
 *    （ArkTS 侧 SessionServiceImpl.probeServer 就是有界轮询这三个）。
 *
 * 返回非 0 只可能是**拉起失败**（未初始化 → 1；Runtime 建不出来 → 6）。
 * 网络类失败一律走状态机（FAILED + signaling_* token）而不是返回值 ——
 * 否则"服务器暂时不通"会让上层的 startService() 直接抛错终止，
 * 而正确行为是继续在后台退避重试（常驻客户端没有"放弃"这个状态）。
 *
 * 幂等：重复调用不会叠加出第二条连接。
 */
int32_t rdlink_start_service(void);

/** 停止并注销。不等待后台连接真正关闭（调用后状态立即变 IDLE，连接最迟 1 秒内关闭）。 */
int32_t rdlink_stop_service(void);

/** 注册状态：0=IDLE 1=CONNECTING 2=REGISTERED 3=FAILED */
int32_t rdlink_svc_state(void);

/** 最近一次注册成功时间（毫秒），0 表示从未成功。 */
int64_t rdlink_svc_last_reg_at(void);

/** 最近一次注册失败原因（已脱敏）；无则返回 NULL。 */
char *rdlink_svc_last_error(void);

/* ── 会话 ─────────────────────────────────────────────────── */

/**
 * 发起连接，返回本次会话的 sessionId（需 rdlink_string_free）。
 *
 * 参数：
 *   peer_id       对端 ID
 *   password      固定密码，可为 NULL（对端设了固定密码时必填）
 *   direct_only   1=仅直连不回落中继
 *   force_relay   1=强制中继
 *   display_index 目标显示器序号
 *
 * ⚠️ sessionId 由核心生成并回流，客户端必须用它作为
 *    session_record 的主键与上报幂等键（PRD §6.2 / FR-11-7）。
 *
 * ⚠️ **本函数立即返回**（M4-C 起为真实实现）：连接在后台跑，快则一两秒、
 *    慢则十几秒（打洞重试 3s/6s/9s）。返回值**只表示「已受理」**，不表示连上了。
 *    与 rdlink_start_service 是同一条设计：ArkTS 侧拿到 sessionId 就要先落痕
 *    （FR-11-1「先写后连」），不能等连接结果。
 *
 * 连接进展与结果用 rdlink_session_state(session_id) 轮询观察。
 *
 * 返回**空串**表示未能受理（不是「连不上」），此时 rdlink_svc_last_error() 给出 token：
 *   not_initialized / invalid_argument / session_server_unset / session_already_active
 * 连接失败不体现在返回值里，而是体现为 session_state 的 state=4 + failToken。
 *
 * 参数矛盾（direct_only 与 force_relay 同时为 1）会被拒绝 —— 两者语义互斥，
 * 随便挑一个执行会让用户的显式选择失效。
 */
char *rdlink_connect(const char *peer_id,
                     const char *password,
                     int32_t direct_only,
                     int32_t force_relay,
                     int32_t display_index);

/**
 * 查询某个会话的当前状态（JSON，需 rdlink_string_free）。
 *
 * ⚠️ 这是**轮询**接口，不是事件：核心不能主动推事件（Rust→ArkTS 的事件通道尚未建立），
 *    调用方应每秒拉一次、状态指纹变化时才更新 UI（ArkTS 侧 CoreBridgeImpl 就是这么做的，
 *    与 svc_status 同一套范式）。
 *
 * 返回**空串**表示「没有这个会话」（session_id 为空、或与当前会话不符）。
 * 调用方**必须**把空串当作「忽略本次」，而不是「状态未知」 —— 这正是
 * 「所有核心回调必须校验 sessionId」那条要求在 FFI 层的对应实现。
 *
 * JSON 字段（字段名与 ArkTS 侧 RawConnState / RawPeerInfo 一一对应）：
 *   sessionId, peerId,
 *   state            0=IDLE 1=CONNECTING 2=HANDSHAKING 3=CONNECTED 4=FAILED 5=CLOSED
 *   linkType         0=未知 1=直连 2=中继（连接建立前恒为 0，**不猜**）
 *   localIp, remoteIp
 *   failToken        失败时的机器可读 token（见 rdlink_svc_last_error 的取值表）
 *   failReason       失败详情（给人看）
 *   peerUsername, peerHostname, peerPlatform, peerVersion, peerEncoding
 *   peerDisplays, peerCurrentDisplay
 *   startedAtMs, connectedAtMs
 *
 * ⚠️ 对端没上报的字段一律为空串 / 0 / -1，**不得用 ID 冒充**（FR-11-2「不得伪造」）。
 *    只有 state=3(CONNECTED) 时 peer* 字段才有意义。
 */
char *rdlink_session_state(const char *session_id);

/**
 * 断开指定会话。
 *
 * **不等待后台任务真正退出**：只置为 CLOSED 并让后台任务自行退出（最迟 500ms）。
 * 对不存在 / 不匹配的 session_id 返回 **0**（不是错误）—— 断开是「尽力而为」，
 * 为一个从未建立的会话报错只会产生噪声告警。
 */
int32_t rdlink_disconnect(const char *session_id);

/* ── 输入回传 ─────────────────────────────────────────────── */

/** 鼠标事件；x/y 必须是**远端坐标系**。 */
void rdlink_send_mouse(const char *session_id, int32_t mask,
                       int32_t x, int32_t y, int32_t modifiers);

/** 键盘事件。mode 可为 NULL。 */
void rdlink_send_key(const char *session_id, int32_t down, int32_t press,
                     int32_t chr, int32_t unicode, int32_t modifiers,
                     const char *mode);

/** 剪贴板文本。 */
void rdlink_send_clipboard(const char *session_id, const char *text);

/** 文本整串键入（官方移动端同路径：一条 KeyEvent.seq）。返回 0 成功。 */
int32_t rdlink_send_text(const char *session_id, const char *text);

/**
 * 控制键（Legacy 模式的 ControlKey 联合体）。
 * name: backspace/enter/esc/tab/delete/home/end/pageup/pagedown/
 *       up/down/left/right/ctrl/alt/shift/win/capslock/f1..f12
 * down 非 0 = 按下；成对调用构成一次完整按键。返回 0 成功。
 */
int32_t rdlink_send_control_key(const char *session_id, const char *name, int32_t down);

/** 字面字符（Unicode 码点，组合键里的字母等）。只发一条事件。返回 0 成功。 */
int32_t rdlink_send_char(const char *session_id, int32_t unicode);

/**
 * 组合键（官方同款语义）：修饰键随事件 modifiers 字段下发，
 * 桌面端对带 modifiers 的主键走真实 VK 按键路径。
 * mods: 逗号分隔的 ControlKey 名（如 "ctrl,shift"，可为空串）
 * key:  主键名——单字符字母或 control_key 同款名字。
 * 返回 0 成功；mods/key 含未知名字返回非 0。
 */
int32_t rdlink_send_combo(const char *session_id, const char *mods, const char *key);

/**
 * 滚轮：notches 每格 = Windows WHEEL_DELTA(120)；正 = 上滚、负 = 下滚。
 * ⚠️ 滚轮作用于远端**光标当前位置**的窗口——先 send_mouse(MASK_NONE) 把光标
 * 送到目标位置再发滚轮。
 */
void rdlink_send_wheel(const char *session_id, int32_t notches);

/**
 * 双轴滚轮（0.4.66）：notches_x = 水平格数（App 端「内容跟手指」，服务端
 * x=-evt.x 直通 MOUSEEVENTF_HWHEEL）；notches_y 语义同 rdlink_send_wheel。
 */
void rdlink_send_wheel_xy(const char *session_id, int32_t notches_x, int32_t notches_y);

/**
 * 连接时两步验证：提交验证码（会话停在 AWAITING_2FA=6 状态时有效）。
 * 错码时连接不断，可在提示后再次调用。返回 0 = 已提交（对没验对要看会话状态）。
 */
int32_t rdlink_send_2fa(const char *session_id, const char *code);

/* ── 会话内控制 ───────────────────────────────────────────── */

int32_t rdlink_switch_display(const char *session_id, int32_t index);
int32_t rdlink_set_quality(const char *session_id, const char *level);
/** 请求关键帧（切显示器/改画质后调用，避免长时间花屏）。 */
int32_t rdlink_request_keyframe(const char *session_id);

/* ── 渲染面 ───────────────────────────────────────────────── */

/**
 * 绑定渲染面。
 * surface_id 为 ArkUI XComponent 的 surfaceId（OHNativeWindow 由核心侧
 * 通过 OH_NativeWindow_CreateNativeWindowFromSurfaceId 获取）。
 */
int32_t rdlink_bind_surface(const char *surface_id);
int32_t rdlink_unbind_surface(void);

/* ── 视口（0.4.39 ROI 重光栅化）────────────────────────────── */

/**
 * 设置可视区（远端像素坐标，软件解码路径专用）。w/h ≤ 0 = 清除（回整帧）。
 * 生效后每帧只把该区域最近邻铺满整块缓冲 —— zoom 烘进像素，放大不再糊。
 * 返回本次请求的 epoch：ArkTS 轮询 rdlink_viewport_applied() 追平它之后
 * 再切换 UI 变换（切换瞬间缓冲内容与新变换严格一致，不闪旧画面）。
 */
int64_t rdlink_set_viewport(int32_t x, int32_t y, int32_t w, int32_t h);

/** 最近一次**已上屏**帧使用的视口 epoch（见 rdlink_set_viewport）。 */
int64_t rdlink_viewport_applied(void);

/* ── 局域网发现 ───────────────────────────────────────────── */

/** 返回 JSON 数组字符串（每个元素为 peer 描述）。需 rdlink_string_free。 */
char *rdlink_lan_peers(void);

/* ── 视频通道（M4-D） ─────────────────────────────────────── */

/**
 * 查询视频通道状态（JSON；需 rdlink_string_free）。
 *
 * 字段：x/y/width/height（对端当前显示器几何，来自登录时的 peer_info，
 * 不是从视频流里猜的）、hasGeom、display（当前显示器序号）、
 * queued/total/dropped（编码帧队列计数）。
 */
char *rdlink_video_info(void);

/**
 * VP9 解码器能力探针（诊断用，会短暂占用解码器资源）。
 * 返回 JSON：{"ok":bool,"step":"capability|create|configure|prepare|done",
 * "err":0,"hardware":bool,"name":"..."}。需 rdlink_string_free。
 */
char *rdlink_video_probe(void);

/* ── 音频（0.4.35 单向听声） ─────────────────────────────── */

/**
 * 从 PCM 队列取交错 f32 样本（f32le，48kHz）。ArkTS 音频泵 ~30ms 一调，
 * 传 Float32Array 底层指针；返回实际取得的样本数（≤ cap），负值 = 参数非法。
 * out 必须指向至少 cap_samples 个可写 float，泵期间不得释放。
 */
int64_t rdlink_audio_pop(float *out, int32_t cap_samples);

/**
 * 音频状态观测（JSON；需 rdlink_string_free）。
 * {"enabled":bool,"sampleRate":u32,"channels":u32,"queued":int,
 *  "frames":u64,"dropped":u64,"decErr":u64}
 */
char *rdlink_audio_info(void);

/**
 * 本地声音开关（即时层：0 = 丢帧+清队列）。
 * ⚠️ 0.4.37 方向解耦：不再向对端发 Option{disable_audio}（该标志会连
 * 麦克风反向播放一起杀掉，见 control.rs「方向解耦」）。
 */
int32_t rdlink_set_audio_enabled(const char *session_id, int32_t enabled);

/* ── 麦克风（0.4.37 双向语音：手机麦克风 → 电脑喇叭） ─────── */

/**
 * 喂入麦克风 PCM（f32 单声道 48kHz）。核心攒满 20ms（960 样本）切帧、
 * opus 编码后经会话通道发送；首帧自动前置 Misc{AudioFormat{48000,1}}
 * 触发对端起播放线程。未启用时样本丢弃并计数。返回 0 成功，负值参数非法。
 * samples 必须指向至少 count 个可读 float，调用期间不得释放。
 */
int32_t rdlink_mic_push(const float *samples, int32_t count);

/**
 * 麦克风开关（即时层：0 = 丢样本+清缓冲）。
 */
int32_t rdlink_mic_set_enabled(const char *session_id, int32_t enabled);

/**
 * 麦克风状态观测（JSON；需 rdlink_string_free）。
 * {"enabled":bool,"formatSent":bool,"queued":int,"packets":u64,
 *  "encErr":u64,"bypassed":u64}
 */
char *rdlink_mic_info(void);

/* ── 内存 ─────────────────────────────────────────────────── */

/** 释放核心返回的字符串。**只能释放 rdlink_* 返回的指针**。 */
void rdlink_string_free(char *p);

#ifdef __cplusplus
}
#endif

#endif /* RDLINK_CORE_H */
