/**
 * ISessionService —— 会话生命周期（FR-03 / FR-08 的核心编排）。
 *
 * 它是"核心层状态"与"UI 层状态"之间唯一的桥：
 *   · 向后：通过 core/ 封装的 NAPI 调用 Rust 核心；
 *   · 向前：把状态机与统计暴露给 UI；
 *   · 向内：把会话起止事件交给 IAuditService 落痕（先写后连在这里体现）。
 *
 * SL-3：装配只发生在 ServiceLocator，页面不得 new SessionServiceImpl()。
 */

import { LinkType, QualityLevel, RegisterState, SessionResult, ViewStyle } from '../../model/Enums';
import { ConnectOptions, SessionContext } from '../../model/Session';
import { CoreSessionEndEvent, SvcStatus } from './ServiceTypes';

/** 会话状态变更通知（含逐帧统计节流后的快照） */
export interface ISessionObserver {
  onState(ctx: SessionContext): void;
  /** 会话终结（成功断开 / 失败 / 不可恢复中断），携带完整留痕所需信息 */
  onEnded(ev: CoreSessionEndEvent): void;
  /** 需要 UI 弹提示的错误（已脱敏） */
  onError(message: string): void;
}

export interface ISessionService {
  /** 初始化核心：加载 librustdesk_core、生成/读取本机 ID 与密钥对（FR-01） */
  init(): Promise<void>;
  /** 核心就绪且错误页所需信息 */
  coreReady(): boolean;
  coreVersion(): string;

  /** 启动信令与心跳（FR-02） */
  startService(): Promise<void>;
  /** 停止并注销 */
  stopService(): Promise<void>;
  /** 当前注册状态（FR-02-7 可视化） */
  status(): SvcStatus;
  onStatusChange(cb: (s: SvcStatus) => void): void;

  /** 主动探测连通性并返回结论 */
  probeServer(): Promise<SvcStatus>;

  /** 订阅会话状态（UI 进入会话页时订阅，离开时取消） */
  subscribe(observer: ISessionObserver): void;
  unsubscribe(observer: ISessionObserver): void;

  /**
   * 发起连接（FR-03-1）。
   *
   * 实现顺序（不可调换）：生成 sessionId → **先落痕** → 建连。
   */
  connect(peerId: string, opts: ConnectOptions): Promise<void>;

  /** 主动断开（用户点"断开"）；触发一条 result=SUCCESS 的收尾 */
  disconnect(): Promise<void>;
  cancelConnect(): Promise<void>;

  context(): SessionContext | null;

  // ── 输入回传（FR-03-5/6/7/11） ───────────────────────────
  /** 坐标须已换算到远端坐标系（用 SessionContext.toRemoteX/Y） */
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
  /** 控制键（backspace/enter/esc/tab/delete/方向键/修饰键/F1-F12…）；成对调用构成一次按键 */
  sendControlKey(sessionId: string, name: string, down: boolean): void;
  /** 字面字符（只发一条事件） */
  sendChar(sessionId: string, unicode: number): void;
  /**
   * 组合键（修饰键随事件 modifiers 字段下发，官方同款语义）。
   * mods = ControlKey 名数组（如 ['ctrl','shift']），key = 主键名（单字符字母或 delete/esc/f1…）。
   */
  sendCombo(sessionId: string, mods: string[], key: string): void;
  /**
   * 滚轮（双指滚动）。notches 每格 = Windows WHEEL_DELTA(120)，正 = 上滚、负 = 下滚。
   * ⚠️ 滚轮作用于远端光标当前位置的窗口——调用方须先 sendMouse(MASK_NONE) 就位。
   */
  sendWheel(sessionId: string, notches: number): void;
  /**
   * 双轴滚轮（0.4.66 水平滚动）。notchesY 语义同 sendWheel；notchesX = 水平格数，
   * 正 = 视野左滚、负 = 视野右滚（App 端「内容跟手指」：手指左滑 = 视野右滚 = 负值）。
   * 同样作用于远端光标当前位置的窗口。
   */
  sendWheelXy(sessionId: string, notchesX: number, notchesY: number): void;
  /**
   * 连接时两步验证：提交验证码（仅当 context().awaiting2fa 为 true 时有效）。
   * 错码不断连接：context().twoFaWrong 会置位，UI 提示后可再次调用。
   */
  send2fa(sessionId: string, code: string): void;

  // ── 会话内控制（FR-03-9/10） ─────────────────────────────
  switchDisplay(index: number): Promise<void>;
  setQuality(q: QualityLevel): Promise<void>;
  setViewStyle(v: ViewStyle): Promise<void>;

  /**
   * 绑定视频渲染面（XComponent 的 surfaceId）。
   * 必须在 surface 创建后调用，否则解码输出无处可画（FR-03-3）。
   */
  bindSurface(surfaceId: string): Promise<void>;
  unbindSurface(): Promise<void>;

  /**
   * 设置可视区（0.4.39 ROI 重光栅化，远端像素坐标）。w/h ≤ 0 = 清除（回整帧）。
   * 返回本次请求 epoch：轮询 viewportApplied() 追平后再切 UI 变换。
   */
  setViewport(x: number, y: number, w: number, h: number): Promise<number>;
  /** 最近一次已上屏帧使用的视口 epoch（见 setViewport）。 */
  viewportApplied(): Promise<number>;

  /** 请求关键帧（切显示器 / 画质变更后调用，避免长时间花屏） */
  requestKeyframe(): Promise<void>;

  // ── 远端声音（0.4.35 单向听声） ───────────────────────────
  /** 开/关远端声音（0.4.37 起纯本地停泵，不再发对端 Option{disable_audio}）。 */
  setAudioEnabled(on: boolean): Promise<void>;
  /** 调本地播放音量（0.0~1.0）。 */
  setAudioVolume(v: number): Promise<void>;
  /** 当前开关状态（供 UI 初值）。 */
  audioOn(): boolean;
  /** 当前音量（0.0~1.0，供 UI 初值）。 */
  audioLevel(): number;

  // ── 麦克风（0.4.37 双向语音：手机麦克风 → 电脑喇叭） ──────
  /** 开/关麦克风（授权由页面层完成；开启失败抛错供回滚 UI）。 */
  setMicEnabled(on: boolean): Promise<void>;
  /** 当前麦克风开关状态（供 UI 初值）。 */
  micOn(): boolean;

  /**
   * VP9 解码器能力探针（M4-D 第 2 步，诊断用）。
   * 返回核心 JSON 原文（{ok, step, err, hardware, name}）；核心不可用返回 null。
   * ⚠️ 会短暂占用系统解码器资源，连接建立后只调一次，禁止轮询。
   */
  videoProbe(): Promise<string | null>;
}
