/**
 * 运行时态结构（内存，不落库、不出网）。
 *
 * 与 Records.ets 的分工：
 *   · Records.ets —— 持久化实体，snake_case，是三方（两端 + 控制台）契约；
 *   · 本文件       —— 运行时态，camelCase，纯内部，改字段不构成契约破坏。
 * 这条边界必须守住：一旦把运行时结构拿去上报，字段就会开始漂移。
 */

import { ConnectPhase, LinkType, QualityLevel, SessionState, ViewStyle } from './Enums';

/** 远端显示器信息（来自 LoginResponse.PeerInfo.displays） */
export interface DisplayInfo {
  x: number;
  y: number;
  width: number;
  height: number;
  /** 显示器名称，部分平台为空 */
  name: string;
  /** 是否为主显示器 */
  primary: boolean;
}

/**
 * 视频通道快照（`rdlink_video_info` 的 JSON 反序列化结果）。
 *
 * ⚠️ `width/height` 来自**登录时 peer_info 的显示器几何** —— 这是画面尺寸
 * 的唯一权威来源，绝不从视频流里猜（M4-D 第 1 步的设计决策）。
 * `queued/total/dropped` 是核心抽帧队列的计数，用来判断"有画面在流"。
 */
export interface VideoInfo {
  x: number;
  y: number;
  width: number;
  height: number;
  /** 对端是否上报过几何 */
  hasGeom: boolean;
  /** 对端当前显示器序号 */
  display: number;
  /** 编码帧队列当前深度 */
  queued: number;
  /** 累计收到 */
  total: number;
  /** 累计丢弃（溢出清空 + 等关键帧期） */
  dropped: number;
}

/** 对端能力与身份（FR-11-2 的被控端字段来源） */
export interface PeerInfo {
  username: string;
  hostname: string;
  platform: string;
  displays: DisplayInfo[];
  currentDisplay: number;
  version: string;
  encoding: string;
  sasEnabled: boolean;
  /** 服务端是否支持文件传输等能力位（字符串枚举，原样透传） */
  features: string[];
}

/** 会话实时统计（NFR-P2/P3 的观测口径） */
export class SessionStats {
  fps: number = 0;
  bitrateKbps: number = 0;
  rttMs: number = 0;
  lossPercent: number = 0;
  framesDecoded: number = 0;
  framesDropped: number = 0;

  reset(): void {
    this.fps = 0;
    this.bitrateKbps = 0;
    this.rttMs = 0;
    this.lossPercent = 0;
    this.framesDecoded = 0;
    this.framesDropped = 0;
  }

  /** 丢帧率，分母为 0 时返回 0 而不是 NaN（避免 UI 显示 NaN%） */
  dropRate(): number {
    const total = this.framesDecoded + this.framesDropped;
    if (total <= 0) {
      return 0;
    }
    return this.framesDropped / total;
  }
}

/**
 * 会话上下文（单一会话模型；P1 若要扩多会话，把 SessionManager 内的
 * 单例换成 Map<sessionId, SessionContext> 即可，接口不变）。
 *
 * ⚠️ remoteWidth/remoteHeight 是输入坐标换算的**唯一基准**。
 *    显示器切换、远端分辨率变化时必须同步更新，否则必然出现"点击位置偏移"。
 *    这是实践中最常见的缺陷来源，故在此显式标注。
 */
export class SessionContext {
  sessionId: string = '';
  peerId: string = '';
  peerInfo: PeerInfo | null = null;
  displayIndex: number = 0;
  remoteWidth: number = 0;
  remoteHeight: number = 0;
  linkType: LinkType = LinkType.UNKNOWN;
  state: SessionState = SessionState.IDLE;
  phase: ConnectPhase = ConnectPhase.RESOLVING;
  quality: QualityLevel = QualityLevel.BALANCED;
  viewStyle: ViewStyle = ViewStyle.FIT;

  /** 本会话开始时间（= session_record.started_at，先写后连时确定） */
  startedAt: number = 0;
  connectedAt: number = 0;
  retryCount: number = 0;
  lastError: string = '';
  /** 强制中继（FR-03-1） */
  forceRelay: boolean = false;
  /** 仅直连（不回落中继） */
  directOnly: boolean = false;

  /**
   * 连接时两步验证：true = 密码已通过对端验证、正在等验证码。
   * UI 据此弹出验证码输入框（SessionPage）；提交走 ISessionService.send2fa。
   */
  awaiting2fa: boolean = false;
  /** 最近一次提交的验证码被对端判为不正确（UI 提示重输；连上后不再有意义） */
  twoFaWrong: boolean = false;

  readonly stats: SessionStats = new SessionStats();

  /** 本机 IP（明文，仅内存；落库前必须 maskIp） */
  localIpRaw: string = '';
  /** 对端 IP（明文，仅内存；落库前必须 maskIp） */
  remoteIpRaw: string = '';

  isActive(): boolean {
    return this.state === SessionState.CONNECTING
      || this.state === SessionState.AUTHENTICATING
      || this.state === SessionState.CONNECTED
      || this.state === SessionState.RECONNECTING;
  }

  /** 坐标换算：UI 画布坐标 → 远端分辨率坐标 */
  toRemoteX(canvasX: number, canvasWidth: number): number {
    if (canvasWidth <= 0 || this.remoteWidth <= 0) {
      return 0;
    }
    const v = Math.round(canvasX * this.remoteWidth / canvasWidth);
    return clampInt(v, 0, this.remoteWidth - 1);
  }

  toRemoteY(canvasY: number, canvasHeight: number): number {
    if (canvasHeight <= 0 || this.remoteHeight <= 0) {
      return 0;
    }
    const v = Math.round(canvasY * this.remoteHeight / canvasHeight);
    return clampInt(v, 0, this.remoteHeight - 1);
  }
}

export function clampInt(v: number, lo: number, hi: number): number {
  if (v < lo) {
    return lo;
  }
  if (v > hi) {
    return hi;
  }
  return v;
}

/** 输入事件种类（对齐核心 message.proto 的 MouseEvent / KeyEvent） */
export enum InputKind {
  MOUSE = 0,
  KEY = 1
}

/**
 * 输入事件（入队后批量回传，降低抖动 —— PRD §6.4）。
 * x / y 必须已是**远端坐标系**，换算在入队前完成。
 */
export interface InputEvent {
  kind: InputKind;
  /** 鼠标按键掩码 */
  mask: number;
  x: number;
  y: number;
  /** 键盘按下 */
  down: boolean;
  /** 键盘 press（字符键） */
  press: boolean;
  /** scancode / keycode */
  chr: number;
  unicode: number;
  modifiers: number;
  /** 键盘模式（核心 KeyEvent.mode） */
  mode: string;
  /** 归属会话，防止旧会话事件污染新会话 */
  sessionId: string;
}

export function newMouseEvent(sessionId: string, mask: number, x: number, y: number, modifiers: number): InputEvent {
  return {
    kind: InputKind.MOUSE,
    mask: mask,
    x: x,
    y: y,
    down: mask !== 0,
    press: false,
    chr: 0,
    unicode: 0,
    modifiers: modifiers,
    mode: '',
    sessionId: sessionId
  };
}

export function newKeyEvent(
  sessionId: string,
  down: boolean,
  press: boolean,
  chr: number,
  unicode: number,
  modifiers: number,
  mode: string
): InputEvent {
  return {
    kind: InputKind.KEY,
    mask: 0,
    x: 0,
    y: 0,
    down: down,
    press: press,
    chr: chr,
    unicode: unicode,
    modifiers: modifiers,
    mode: mode,
    sessionId: sessionId
  };
}

/** 发起连接的可选项（FR-03-1 的两种模式） */
export interface ConnectOptions {
  /** 仅走直连，打洞失败即报错，不回落中继 */
  directOnly: boolean;
  /** 强制中继 */
  forceRelay: boolean;
  /** 固定密码（无人值守）为空串时表示用临时密码 */
  password: string;
  /** 指定显示器 */
  displayIndex: number;
}

export function defaultConnectOptions(): ConnectOptions {
  return {
    directOnly: false,
    forceRelay: false,
    password: '',
    displayIndex: 0
  };
}

/**
 * 上一次的失败文案**是否还该留在界面上**。
 *
 * ⚠️ 存在的理由（真机实证）：会话页把 `ev.failReason` 写进红字 `errMsg` 后**从不清除**，
 *    于是自动重连成功之后，标题栏还挂着红字「会话已断开」——
 *    **界面说"已断开"、实际已经连上**。这与 PITFALLS 51/55/61 同族：
 *    显示与事实相反，用户会拿它当当前状态读。
 *
 * 判据：**只有真正的终态（CLOSED）**才配显示失败原因。
 * 回到 `CONNECTING` / `RECONNECTING` / `AUTHENTICATING` / `CONNECTED` 都说明
 * "那一次已经过去了"，此时留着旧文案只会误导。
 *
 * ⚠️ 注意与"失败后停在失败页"的取舍：`CLOSED` 保留文案是**有意**的 ——
 *    连接彻底没连上时，用户需要一个能读的原因。
 */
export function shouldKeepFailText(state: SessionState): boolean {
  return state === SessionState.CLOSED;
}
