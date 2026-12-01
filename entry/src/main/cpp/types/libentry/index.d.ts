/**
 * libentry.so 的类型声明。
 *
 * ⚠️ 本文件与 cpp/napi_init.cpp 的导出清单**必须一一对应**。
 *    多一个少一个都不会在编译期报错，只会在运行期得到 undefined 并抛
 *    "is not a function" —— 因此改动任一側时请同步另一侧。
 *
 * 函数命名：与 PRD §7 清单一致（不含 rdlink_ 前缀，前缀是 C ABI 侧的事）。
 */

/**
 * 初始化核心。
 * @param configDir 可写目录（应用沙箱 files 目录）
 * @returns 0 成功；非 0 为错误码。核心静态库缺失时恒为非 0，
 *          调用方应据此走 FR-01-1 的错误页而不是继续调用其它接口。
 */
export const coreInit: (configDir: string) => number;

/** 关闭核心 */
export const coreDeinit: () => void;

/** 核心/协议版本 */
export const coreVersion: () => string;

/** 本机 ID（核心不可用时为空串） */
export const getMyId: () => string;

/** 设备 UUID */
export const getUuid: () => string;

/** 重新生成 ID */
export const regenerateId: () => string;

export const setServerConfig: (idServer: string, relayServer: string, serverKey: string) => number;
export const startService: () => number;
export const stopService: () => number;

/** 注册状态：0=IDLE 1=CONNECTING 2=REGISTERED 3=FAILED */
export const svcState: () => number;
/** 最近注册成功时间（毫秒），0 表示从未成功 */
export const svcLastRegAt: () => number;
/** 最近注册失败原因（已脱敏） */
export const svcLastError: () => string;

/**
 * 发起连接。
 * @returns 本次会话的 sessionId；失败返回空串。
 *          **返回的 sessionId 是留痕的幂等键，必须原样使用。**
 *          **本调用立即返回，只表示"已受理"，不代表已连上** ——
 *          进展与结果一律用 sessionState(sessionId) 轮询观察。
 */
export const connect: (
  peerId: string,
  password: string,
  directOnly: number,
  forceRelay: number,
  displayIndex: number
) => string;

/**
 * 轮询会话状态（核心不主动推事件，只能拉）。
 * @returns JSON 字符串；sessionId 不匹配或为空时返回空串（调用方安全解析后忽略）。
 */
export const sessionState: (sessionId: string) => string;

/** 主动断开；返回 0 表示已受理（对不存在的会话同样返回 0，属尽力而为） */
export const disconnect: (sessionId: string) => number;

/** 鼠标事件；x/y 需为远端坐标系 */
export const sendMouse: (sessionId: string, mask: number, x: number, y: number, modifiers: number) => void;

/** 键盘事件 */
export const sendKey: (
  sessionId: string,
  down: number,
  press: number,
  chr: number,
  unicode: number,
  modifiers: number,
  mode: string
) => void;

export const sendClipboard: (sessionId: string, text: string) => void;

/** 文本整串键入（一条 KeyEvent.seq，官方移动端同路径）。返回 0 成功 */
export const sendText: (sessionId: string, text: string) => number;

/** 控制键（Legacy ControlKey 联合体）。down 非 0=按下，成对调用构成一次按键。返回 0 成功 */
export const sendControlKey: (sessionId: string, name: string, down: number) => number;

/** 字面字符（Unicode 码点，只发一条事件）。返回 0 成功 */
export const sendChar: (sessionId: string, unicode: number) => number;

/** 组合键：mods = ControlKey 名逗号串（如 'ctrl,shift'），key = 主键名。返回 0 成功 */
export const sendCombo: (sessionId: string, mods: string, key: string) => number;

/** 滚轮：notches 每格 = Windows WHEEL_DELTA(120)，正 = 上滚、负 = 下滚；作用于远端光标当前位置 */
export const sendWheel: (sessionId: string, notches: number) => void;
export const sendWheelXy: (sessionId: string, notchesX: number, notchesY: number) => void;

/** 连接时两步验证：提交验证码（会话 state=6 时有效）。返回 0 = 已受理 */
export const send2fa: (sessionId: string, code: string) => number;

export const switchDisplay: (sessionId: string, index: number) => number;
export const setQuality: (sessionId: string, level: string) => number;
export const requestKeyframe: (sessionId: string) => number;

/** 绑定 ArkUI XComponent 的 surfaceId */
export const bindSurface: (surfaceId: string) => number;
export const unbindSurface: () => number;

/**
 * 设置可视区（0.4.39 ROI 重光栅化，远端像素坐标）。w/h ≤ 0 = 清除（回整帧）。
 * 返回本次请求 epoch：轮询 viewportApplied() 追平后再切 UI 变换。
 */
export const setViewport: (x: number, y: number, w: number, h: number) => number;
/** 最近一次已上屏帧使用的视口 epoch（见 setViewport） */
export const viewportApplied: () => number;

/** 视频通道状态，返回 JSON 字符串（x/y/width/height/hasGeom/display/queued/total/dropped） */
export const videoInfo: () => string;

/** VP9 解码器能力探针（诊断用），JSON：{ok, step, err, hardware, name} */
export const videoProbe: () => string;
export const audioPop: (out: Float32Array, count: number) => number;
export const audioInfo: () => string;
export const setAudioEnabled: (sessionId: string, enabled: boolean) => number;

/** 喂麦克风 PCM（f32 单声道 48kHz），核心攒 20ms 帧 opus 编码发送。返回 0/负值
 *  count = 元素个数（本引擎 napi length 元数据报字节数，必须显式传，0.4.49 修复） */
export const micPush: (samples: Float32Array, count: number) => number;
/** 麦克风状态观测 JSON：{enabled, formatSent, queued, packets, encErr, bypassed} */
export const micInfo: () => string;
/** 麦克风开关（即时层） */
export const setMicEnabled: (sessionId: string, enabled: boolean) => number;

/** 局域网发现，返回 JSON 数组字符串 */
export const lanPeers: () => string;

/**
 * 注册事件回调。
 *
 * 事件名（与 ICoreBridge.CoreEvent 一致）：
 *   videoFrame | cursor | clipboard | connState | peerInfo | error |
 *   sessionStart | sessionEnd | authResult | svcStatus
 *
 * 回调统一收到**一个 JSON 字符串**参数 —— 用 JSON 而非多参数，
 * 是为了让"新增字段"不需要改 NAPI 签名（也就不会因签名不匹配而静默取到 undefined）。
 */
export const on: (event: string, cb: (payloadJson: string) => void) => void;

/** 注销全部回调（会话页销毁时务必调用，否则回调会跨会话串场） */
export const offAll: () => void;

/**
 * 投递事件（任意线程可调用）。
 *
 * 用途：核心库尚未接入时，可在 ArkTS 侧构造事件来验证会话状态机、
 * 留痕联动与 UI 反应。核心接入后由 native 侧调用同一机制。
 * @returns 是否成功投递（无对应监听者时返回 false）
 */
export const emit: (event: string, payloadJson: string) => boolean;

/** 当前构建是否为"核心缺失的桩构建" */
export const isCoreAbsent: () => boolean;
