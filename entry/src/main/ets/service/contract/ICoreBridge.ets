/**
 * ICoreBridge —— Rust 核心层的桥接契约（PRD §7 的 NAPI 接口清单）。
 *
 * 为什么也要接口化：核心层是"最不可能在单测里跑起来"的部分（需要 arm64 真机
 * 与预编译静态库）。把它挡在接口后面，SessionServiceImpl 的会话状态机、
 * 重连退避、留痕联动就能用替身跑通（PRD §4.6「关键链路具备可注入的模拟层」）。
 *
 * 约定（PRD §7 明确要求，极易违反）：
 *   · **所有回调必须携带 sessionId**。核心层的视频帧、光标、连接状态回调
 *     在异步派发时可能晚于会话切换到达，没有 sessionId 就无法判断"这帧属于
 *     哪个会话"，必然出现"新会话花屏成旧会话画面"的竞态。
 *   · 所有原生回调落到 ArkTS 后**必须切回 UI 线程**再更新状态。
 *   · 错误统一为 {code, message, detail}。
 */

import { LinkType, QualityLevel, RegisterState, SessionResult, ViewStyle } from '../../model/Enums';
import { ConnectOptions, DisplayInfo, VideoInfo } from '../../model/Session';

/** 原生错误结构（PRD §7 约定） */
export interface CoreError {
  code: string;
  message: string;
  detail: string;
}

/** 连接状态回调载荷 */
export interface CoreConnState {
  sessionId: string;
  state: string;
  /** 链路类型在建立完成后才确定 */
  linkType: LinkType;
  /** 明文 IP，仅内存 */
  localIp: string;
  remoteIp: string;
}

/** 对端信息回调载荷（FR-11-2 的被控端字段来源） */
export interface CorePeerInfo {
  sessionId: string;
  peerId: string;
  username: string;
  hostname: string;
  platform: string;
  version: string;
  encoding: string;
  displays: DisplayInfo[];
  currentDisplay: number;
}

/** 会话开始回调载荷 */
export interface CoreSessionStart {
  sessionId: string;
  peerId: string;
  startedAt: number;
}

/** 会话结束回调载荷 */
export interface CoreSessionEnd {
  sessionId: string;
  linkType: LinkType;
  result: SessionResult;
  failReason: string;
  localIp: string;
  remoteIp: string;
}

/** 服务注册状态 */
export interface CoreSvcStatus {
  state: RegisterState;
  lastRegAt: number;
  err: string;
  myId: string;
}

/**
 * 会话状态**快照**（M4-C）。
 *
 * 为什么是"快照"而不是"事件回调"：核心**不推事件**。NAPI 的 `emit` 是暴露给 JS 侧
 * 调用的（`{"emit", nullptr, JsEmit, ...}`），核心自身无法主动推 —— 这也是注册状态
 * 只能轮询的原因（见 CoreBridgeImpl.startSvcPolling）。会话进展同理，因此这里
 * 提供的是**同步拉取**，由调用方按需轮询。
 *
 * 字段与 `core/include/rustdesk_core.h` 的 `rdlink_session_state(session_id)`
 * 返回的 JSON 一一对应；那边新增字段时这里必须同步，否则新字段会静默丢失。
 */
export interface CoreSessionState {
  sessionId: string;
  peerId: string;
  /** 0=IDLE 1=CONNECTING 2=HANDSHAKING 3=CONNECTED 4=FAILED 5=CLOSED（与核心 state.rs 对齐） */
  state: number;
  /** 建立完成后才有意义；未确定时为 UNKNOWN */
  linkType: LinkType;
  localIp: string;
  remoteIp: string;
  /** 失败 token（与 svcLastError 同一套 token 表）；进行中/成功时为空串 */
  failToken: string;
  /** 失败的人类可读细节（可能为空） */
  failReason: string;
  /** 仅 state=6（等连接验证码）期间有意义：上次提交的码被判为不正确 */
  twoFaWrong: boolean;
  peerUsername: string;
  peerHostname: string;
  peerPlatform: string;
  peerVersion: string;
  peerEncoding: string;
  /**
   * 对端显示器数量；0 表示尚未拿到对端信息。
   * 几何（当前显示器宽高）见 peerDisplayW/H —— M4-D 起登录 peer_info 已带出。
   */
  peerDisplays: number;
  /** 对端当前显示器序号；-1 表示未知 */
  peerCurrentDisplay: number;
  /**
   * 当前显示器的宽高（像素）；0 = 未拿到。
   * ⚠️ 这是输入坐标换算的**唯一基准**——为 0 时所有鼠标事件都会落在远端 (0,0)。
   */
  peerDisplayW: number;
  peerDisplayH: number;
  startedAtMs: number;
  connectedAtMs: number;
}

/** 回调事件名（避免拼写漂移） */
export enum CoreEvent {
  VIDEO_FRAME = 'videoFrame',
  CURSOR = 'cursor',
  CLIPBOARD = 'clipboard',
  CONN_STATE = 'connState',
  PEER_INFO = 'peerInfo',
  ERROR = 'error',
  SESSION_START = 'sessionStart',
  SESSION_END = 'sessionEnd',
  AUTH_RESULT = 'authResult',
  SVC_STATUS = 'svcStatus'
}

export interface ICoreBridge {
  /** 初始化核心，指定可写目录（FR-01-1：失败要能被捕获并展示错误页） */
  init(configDir: string): Promise<void>;
  isReady(): boolean;
  version(): string;

  getMyId(): Promise<string>;
  /** 重新生成 ID（须调用方二次确认，FR-01-4） */
  regenerateId(): Promise<string>;
  getUuid(): Promise<string>;

  setServerConfig(idServer: string, relayServer: string, serverKey: string): Promise<void>;
  startService(): Promise<void>;
  stopService(): Promise<void>;
  svcStatus(): CoreSvcStatus;

  /** 发起连接；返回本次会话的 sessionId（**留痕要用它做幂等键**） */
  connect(peerId: string, opts: ConnectOptions): Promise<string>;
  /**
   * 拉取会话状态快照（同步）。
   *
   * @returns sessionId 不匹配或核心未加载时返回 null（**不是**"会话不存在"的错误，
   *          调用方应视为"这次没拿到"并保持现状）。
   *          ⚠️ 核心**不推事件**，返回非 null 也不代表状态有变化 —— 去重由调用方做。
   */
  sessionState(sessionId: string): CoreSessionState | null;
  disconnect(sessionId: string): Promise<void>;

  sendMouse(sessionId: string, mask: number, x: number, y: number, modifiers: number): void;
  sendKey(
    sessionId: string,
    down: boolean,
    press: boolean,
    chr: number,
    unicode: number,
    modifiers: number,
    mode: string
  ): void;
  sendClipboard(sessionId: string, text: string): Promise<void>;
  /** 文本整串键入（一条 KeyEvent.seq，官方移动端同路径） */
  sendText(sessionId: string, text: string): void;
  /** 控制键（Legacy ControlKey）：backspace/enter/esc/tab/delete/方向键/修饰键/F1-F12…；成对调用构成一次按键 */
  sendControlKey(sessionId: string, name: string, down: boolean): void;
  /** 字面字符（Unicode 码点，只发一条事件——成对发会键入两遍） */
  sendChar(sessionId: string, unicode: number): void;
  /** 组合键：mods = ControlKey 名数组（逗号拼接后下发），key = 主键名 */
  sendCombo(sessionId: string, mods: string[], key: string): void;
  /** 滚轮：notches 每格 = Windows WHEEL_DELTA(120)，正 = 上滚、负 = 下滚；作用于远端光标当前位置 */
  sendWheel(sessionId: string, notches: number): void;
  /** 双轴滚轮（0.4.66）：notchesX = 水平格数（正 = 视野左滚），notchesY 同 sendWheel */
  sendWheelXy(sessionId: string, notchesX: number, notchesY: number): void;
  /** 连接时两步验证：提交验证码（会话 state=6 时有效；错码可重调）。返回 0 = 已受理 */
  send2fa(sessionId: string, code: string): number;

  switchDisplay(sessionId: string, index: number): Promise<void>;
  setQuality(sessionId: string, level: QualityLevel): Promise<void>;
  setViewStyle(style: ViewStyle): Promise<void>;
  requestKeyframe(sessionId: string): Promise<void>;

  /** 绑定 XComponent 的 surfaceId；解码输出画到这里 */
  bindSurface(surfaceId: string): Promise<void>;
  unbindSurface(): Promise<void>;

  /**
   * 设置可视区（0.4.39 ROI 重光栅化，远端像素坐标）。w/h ≤ 0 = 清除（回整帧）。
   * 返回本次请求 epoch：轮询 viewportApplied() 追平后再切 UI 变换（不闪旧画面）。
   */
  setViewport(x: number, y: number, w: number, h: number): Promise<number>;
  /** 最近一次已上屏帧使用的视口 epoch（见 setViewport）。 */
  viewportApplied(): Promise<number>;

  /**
   * 查询视频通道快照（M4-D 第 1 步）。
   * 返回 null = 核心不可用或 JSON 解析失败；有会话在流时 queued/total 会增长。
   */
  videoInfo(): Promise<VideoInfo | null>;

  /**
   * VP9 解码器能力探针（M4-D 第 2 步，诊断用）。
   * 返回 JSON 字符串原文（{ok, step, err, hardware, name}）；核心不可用时返回 null。
   * ⚠️ 探针会短暂占用系统解码器资源，只应在连接建立后调用一次，不要轮询。
   */
  videoProbe(): Promise<string | null>;

  // ── 音频（0.4.35 单向听声） ────────────────────────────────
  /** 从核心 PCM 队列取交错 f32 样本（f32le）。返回样本数；负值 = 参数非法/核心不可用。
   *  count = out 的元素个数（引擎 napi length 元数据报字节数，必须显式传，0.4.49 修复）。 */
  audioPop(out: Float32Array, count: number): number;
  /** 音频状态观测 JSON 原文（sampleRate/channels/queued/frames/dropped/decErr）；核心不可用返回 null。 */
  audioInfo(): Promise<string | null>;
  /**
   * 本地声音开关（即时层）。
   * ⚠️ 0.4.37 方向解耦：不再向对端发 Option{disable_audio}（会连麦克风反向一起杀）。
   */
  setAudioEnabled(sessionId: string, enabled: boolean): Promise<void>;

  // ── 麦克风（0.4.37 双向语音：手机麦克风 → 电脑喇叭） ──────
  /** 喂麦克风 PCM（f32 单声道 48kHz）。核心攒 20ms 帧 opus 编码发送。返回 0/负值。
   *  count = samples 的元素个数（引擎 napi length 元数据报字节数，必须显式传，0.4.49 修复）。 */
  micPush(samples: Float32Array, count: number): number;
  /** 麦克风状态观测 JSON 原文（enabled/formatSent/queued/packets/encErr/bypassed）。 */
  micInfo(): Promise<string | null>;
  /** 麦克风开关（即时层；对端不需要停发指令）。 */
  setMicEnabled(sessionId: string, enabled: boolean): Promise<void>;

  /** 局域网发现（FR-04 的辅助能力） */
  lanPeers(): Promise<string[]>;

  // ── 事件 ─────────────────────────────────────────────────

  onVideoFrame(cb: (sessionId: string, data: Uint8Array) => void): void;
  onCursor(cb: (sessionId: string, x: number, y: number, visible: boolean) => void): void;
  onClipboard(cb: (sessionId: string, text: string) => void): void;
  onConnState(cb: (s: CoreConnState) => void): void;
  onPeerInfo(cb: (p: CorePeerInfo) => void): void;
  onError(cb: (e: CoreError) => void): void;
  onSessionStart(cb: (s: CoreSessionStart) => void): void;
  onSessionEnd(cb: (s: CoreSessionEnd) => void): void;
  onAuthResult(cb: (sessionId: string, ok: boolean, reason: string) => void): void;
  onSvcStatus(cb: (s: CoreSvcStatus) => void): void;
  /** 注销全部回调（会话页销毁时调用，防泄漏与串场） */
  offAll(): void;
}
