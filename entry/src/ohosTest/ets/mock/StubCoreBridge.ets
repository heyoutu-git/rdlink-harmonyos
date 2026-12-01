/**
 * StubCoreBridge —— ICoreBridge 的替身，供 ohosTest 使用。
 *
 * 核心层是"最不可能在单测里跑起来"的部分（需 arm64 真机 + 预编译静态库 + NAPI）。
 * 把它挡在接口后面之后，会话状态机与留痕联动就能用替身跑通 —— 这正是
 * ICoreBridge 被抽出来的目的（PRD §4.6「关键链路具备可注入的模拟层」）。
 *
 * 本替身提供三类能力：
 *   ① **调用追踪**：记录 connect / disconnect / sendMouse 等的调用顺序。
 *      与 MemoryStore 共享同一个 trace 数组时，就能断言
 *      "审计落库发生在 connect 之前"（FR-11-1 先写后连）——这是本文件存在的主因。
 *   ② **行为注入**：connectShouldThrow / initShouldThrow 用于覆盖失败与降级分支。
 *   ③ **回调注入**：emitXxx() 手工触发原生回调，验证 sessionId 过滤与状态迁移。
 */

import {
  CoreConnState,
  CoreError,
  CoreEvent,
  CorePeerInfo,
  CoreSessionEnd,
  CoreSessionStart,
  CoreSessionState,
  CoreSvcStatus,
  ICoreBridge
} from '../../../main/ets/service/contract/ICoreBridge';
import { LinkType, QualityLevel, RegisterState, SessionResult, ViewStyle } from '../../../main/ets/model/Enums';
import { ConnectOptions, VideoInfo } from '../../../main/ets/model/Session';

export class StubCoreBridge implements ICoreBridge {
  /** 与 MemoryStore 共享的调用序列；不共享时自建一个 */
  private readonly trace: string[];
  /** 是否已 init */
  private ready: boolean = false;
  /** 服务注册状态（svcStatus 的返回值） */
  private status: CoreSvcStatus = {
    state: RegisterState.IDLE,
    lastRegAt: 0,
    err: '',
    myId: 'stub-my-id'
  };

  // ── 行为注入 ─────────────────────────────────────────────
  /** 非空时 init() 抛此错误（用于验证"核心失败要降级而不是白屏"） */
  initShouldThrow: string = '';
  /** 非空时 connect() 抛此错误 */
  connectShouldThrow: string = '';
  /** connect() 返回的 sessionId；为空则用递增生成 */
  fixedSessionId: string = '';
  /** connect() 是否返回与传入 peerId 无关的"核心自选 id"（测试 rekey 分支） */
  connectReturnsDifferentId: string = '';

  // ── 调用计数 ─────────────────────────────────────────────
  connectCalls: number = 0;
  disconnectCalls: number = 0;
  sessionStateCalls: number = 0;

  /**
   * 当前会话状态快照（`sessionState()` 的返回值）。
   *
   * 刻意是**可变的"当前值"而不是脚本序列**：真实核心的语义就是"给你此刻的快照"，
   * 它不知道调用方轮询了几次。用序列模拟会逼测试去数轮询次数，
   * 那不是被测逻辑该关心的事。
   * 用例里直接赋新值即可（`stub.session = makeSessionState(sid, 3)`）。
   */
  session: CoreSessionState | null = null;

  // ── 回调槽位 ─────────────────────────────────────────────
  private cbVideoFrame: ((sessionId: string, data: Uint8Array) => void) | null = null;
  private cbCursor: ((sessionId: string, x: number, y: number, visible: boolean) => void) | null = null;
  private cbClipboard: ((sessionId: string, text: string) => void) | null = null;
  private cbConnState: ((s: CoreConnState) => void) | null = null;
  private cbPeerInfo: ((p: CorePeerInfo) => void) | null = null;
  private cbError: ((e: CoreError) => void) | null = null;
  private cbSessionStart: ((s: CoreSessionStart) => void) | null = null;
  private cbSessionEnd: ((s: CoreSessionEnd) => void) | null = null;
  private cbAuthResult: ((sessionId: string, ok: boolean, reason: string) => void) | null = null;
  private cbSvcStatus: ((s: CoreSvcStatus) => void) | null = null;

  /** 已注册的回调事件名（用于断言"会话页销毁时确实解绑了"） */
  readonly registered: string[] = [];

  private seq: number = 0;

  constructor(trace: string[]) {
    this.trace = trace;
  }

  private note(op: string): void {
    this.trace.push(op);
  }

  // ── 生命周期 ─────────────────────────────────────────────

  async init(configDir: string): Promise<void> {
    this.note('core.init');
    if (this.initShouldThrow.length > 0) {
      throw new Error(this.initShouldThrow);
    }
    this.ready = true;
    this.status = { state: RegisterState.REGISTERED, lastRegAt: 1704067200000, err: '', myId: 'stub-my-id' };
  }

  isReady(): boolean {
    return this.ready;
  }

  version(): string {
    return 'stub-core-0.0.0';
  }

  // ── 身份 ─────────────────────────────────────────────────

  async getMyId(): Promise<string> {
    return 'stub-my-id';
  }

  async regenerateId(): Promise<string> {
    this.note('core.regenerateId');
    return 'stub-my-id-2';
  }

  async getUuid(): Promise<string> {
    return 'stub-uuid';
  }

  // ── 服务 ─────────────────────────────────────────────────

  async setServerConfig(idServer: string, relayServer: string, serverKey: string): Promise<void> {
    this.note('core.setServerConfig');
  }

  async startService(): Promise<void> {
    this.note('core.startService');
  }

  async stopService(): Promise<void> {
    this.note('core.stopService');
  }

  svcStatus(): CoreSvcStatus {
    return this.status;
  }

  // ── 连接 ─────────────────────────────────────────────────

  async connect(peerId: string, opts: ConnectOptions): Promise<string> {
    this.note('core.connect');
    this.connectCalls += 1;
    if (this.connectShouldThrow.length > 0) {
      throw new Error(this.connectShouldThrow);
    }
    if (this.connectReturnsDifferentId.length > 0) {
      return this.connectReturnsDifferentId;
    }
    if (this.fixedSessionId.length > 0) {
      return this.fixedSessionId;
    }
    this.seq += 1;
    return `core-sess-${this.seq}`;
  }

  async disconnect(sessionId: string): Promise<void> {
    this.note('core.disconnect');
    this.disconnectCalls += 1;
  }

  /**
   * 拉取会话状态快照。
   *
   * 与真实核心的两点对齐（否则用例会绿得没有意义）：
   *   · sessionId 不匹配 → 返回 null（真实核心对未知会话返回空串 → 解析为 null）；
   *   · 没有会话 → 返回 null（**不是**抛错，也不是"IDLE 快照"）。
   */
  sessionState(sessionId: string): CoreSessionState | null {
    this.note('core.sessionState');
    this.sessionStateCalls += 1;
    const st: CoreSessionState | null = this.session;
    if (st === null || st.sessionId !== sessionId) {
      return null;
    }
    return st;
  }

  // ── 输入（C-01：鸿蒙端仅作为控制端，这些调用必须被拦截在 CONNECTED 之后） ──

  sendMouse(sessionId: string, mask: number, x: number, y: number, modifiers: number): void {
    this.note('core.sendMouse');
  }

  sendKey(
    sessionId: string,
    down: boolean,
    press: boolean,
    chr: number,
    unicode: number,
    modifiers: number,
    mode: string
  ): void {
    this.note('core.sendKey');
  }

  async sendClipboard(sessionId: string, text: string): Promise<void> {
    this.note('core.sendClipboard');
  }

  sendText(sessionId: string, text: string): void {
    this.note('core.sendText');
  }

  sendControlKey(sessionId: string, name: string, down: boolean): void {
    this.note('core.sendControlKey');
  }

  sendChar(sessionId: string, unicode: number): void {
    this.note('core.sendChar');
  }

  sendCombo(sessionId: string, mods: string[], key: string): void {
    this.note('core.sendCombo ' + mods.join('+') + '+' + key);
  }

  sendWheel(sessionId: string, notches: number): void {
    this.note('core.sendWheel ' + notches);
  }

  sendWheelXy(sessionId: string, notchesX: number, notchesY: number): void {
    this.note('core.sendWheelXy ' + notchesX + ',' + notchesY);
  }

  send2fa(sessionId: string, code: string): number {
    this.note('core.send2fa ' + code.length + '位');
    return 0;
  }

  // ── 显示与画质 ───────────────────────────────────────────

  async switchDisplay(sessionId: string, index: number): Promise<void> {
    this.note('core.switchDisplay');
  }

  async setQuality(sessionId: string, level: QualityLevel): Promise<void> {
    this.note('core.setQuality');
  }

  async setViewStyle(style: ViewStyle): Promise<void> {
    this.note('core.setViewStyle');
  }

  async requestKeyframe(sessionId: string): Promise<void> {
    this.note('core.requestKeyframe');
  }

  async bindSurface(surfaceId: string): Promise<void> {
    this.note('core.bindSurface');
  }

  async unbindSurface(): Promise<void> {
    this.note('core.unbindSurface');
  }

  async lanPeers(): Promise<string[]> {
    return [];
  }

  async videoInfo(): Promise<VideoInfo | null> {
    return null;
  }

  async videoProbe(): Promise<string | null> {
    return null;
  }

  // ── 音频（0.4.35 单向听声） ────────────────────────────────

  audioPop(out: Float32Array): number {
    return -1;
  }

  async audioInfo(): Promise<string | null> {
    return null;
  }

  async setAudioEnabled(sessionId: string, enabled: boolean): Promise<void> {
  }

  // ── 麦克风（0.4.37 双向语音） ──────────────────────────────

  micPush(samples: Float32Array): number {
    return -1;
  }

  async micInfo(): Promise<string | null> {
    return null;
  }

  async setMicEnabled(sessionId: string, enabled: boolean): Promise<void> {
  }

  // ── 视口（0.4.46 xform 回归用 epoch 契约） ────────────────

  async setViewport(x: number, y: number, w: number, h: number): Promise<number> {
    return 0;
  }

  async viewportApplied(): Promise<number> {
    return 0;
  }

  // ── 事件注册 ─────────────────────────────────────────────

  onVideoFrame(cb: (sessionId: string, data: Uint8Array) => void): void {
    this.cbVideoFrame = cb;
    this.registered.push(CoreEvent.VIDEO_FRAME as string);
  }

  onCursor(cb: (sessionId: string, x: number, y: number, visible: boolean) => void): void {
    this.cbCursor = cb;
    this.registered.push(CoreEvent.CURSOR as string);
  }

  onClipboard(cb: (sessionId: string, text: string) => void): void {
    this.cbClipboard = cb;
    this.registered.push(CoreEvent.CLIPBOARD as string);
  }

  onConnState(cb: (s: CoreConnState) => void): void {
    this.cbConnState = cb;
    this.registered.push(CoreEvent.CONN_STATE as string);
  }

  onPeerInfo(cb: (p: CorePeerInfo) => void): void {
    this.cbPeerInfo = cb;
    this.registered.push(CoreEvent.PEER_INFO as string);
  }

  onError(cb: (e: CoreError) => void): void {
    this.cbError = cb;
    this.registered.push(CoreEvent.ERROR as string);
  }

  onSessionStart(cb: (s: CoreSessionStart) => void): void {
    this.cbSessionStart = cb;
    this.registered.push(CoreEvent.SESSION_START as string);
  }

  onSessionEnd(cb: (s: CoreSessionEnd) => void): void {
    this.cbSessionEnd = cb;
    this.registered.push(CoreEvent.SESSION_END as string);
  }

  onAuthResult(cb: (sessionId: string, ok: boolean, reason: string) => void): void {
    this.cbAuthResult = cb;
    this.registered.push(CoreEvent.AUTH_RESULT as string);
  }

  onSvcStatus(cb: (s: CoreSvcStatus) => void): void {
    this.cbSvcStatus = cb;
    this.registered.push(CoreEvent.SVC_STATUS as string);
  }

  offAll(): void {
    this.note('core.offAll');
    this.cbVideoFrame = null;
    this.cbCursor = null;
    this.cbClipboard = null;
    this.cbConnState = null;
    this.cbPeerInfo = null;
    this.cbError = null;
    this.cbSessionStart = null;
    this.cbSessionEnd = null;
    this.cbAuthResult = null;
    this.cbSvcStatus = null;
    this.registered.length = 0;
  }

  // ── 回调注入（测试驱动） ─────────────────────────────────

  emitConnState(s: CoreConnState): void {
    const cb = this.cbConnState;
    if (cb !== null) {
      cb(s);
    }
  }

  emitPeerInfo(p: CorePeerInfo): void {
    const cb = this.cbPeerInfo;
    if (cb !== null) {
      cb(p);
    }
  }

  emitSessionStart(s: CoreSessionStart): void {
    const cb = this.cbSessionStart;
    if (cb !== null) {
      cb(s);
    }
  }

  emitSessionEnd(s: CoreSessionEnd): void {
    const cb = this.cbSessionEnd;
    if (cb !== null) {
      cb(s);
    }
  }

  emitAuthResult(sessionId: string, ok: boolean, reason: string): void {
    const cb = this.cbAuthResult;
    if (cb !== null) {
      cb(sessionId, ok, reason);
    }
  }

  emitError(e: CoreError): void {
    const cb = this.cbError;
    if (cb !== null) {
      cb(e);
    }
  }

  emitSvcStatus(s: CoreSvcStatus): void {
    const cb = this.cbSvcStatus;
    if (cb !== null) {
      cb(s);
    }
  }

  /** 便捷：造一个"已连接"回调 */
  emitConnected(sessionId: string, linkType: LinkType): void {
    this.emitConnState({
      sessionId: sessionId,
      state: 'connected',
      linkType: linkType,
      localIp: '192.0.2.10',
      remoteIp: '198.51.100.5'
    });
  }

  /** 便捷：造一个"结束"回调 */
  emitEnded(sessionId: string, result: SessionResult, reason: string): void {
    this.emitSessionEnd({
      sessionId: sessionId,
      linkType: LinkType.DIRECT,
      result: result,
      failReason: reason,
      localIp: '192.0.2.10',
      remoteIp: '198.51.100.5'
    });
  }
}

// ─────────────────────────────────────────────────────────────
// 会话状态快照工厂
// ─────────────────────────────────────────────────────────────

/**
 * 造一个会话状态快照，只给关心的字段赋值。
 *
 * 存在的理由：`CoreSessionState` 有 17 个字段，用例里逐个写全会把断言淹没在噪声里，
 * 而且**每加一个字段都要改所有用例**。这里把"默认值"集中定义一次：
 * 默认值刻意选成"什么都还不知道"（空串 / -1 / 0），与核心刚受理连接时的状态一致。
 *
 * @param sessionId 会话 ID（必须与 SessionServiceImpl 当前 ctx.sessionId 相同，
 *                  否则 sessionState 不命中，用例会表现为"什么都没发生"）
 * @param state 会话阶段，取值见 `model/Enums` 的 `CoreSessionStage`
 */
export function makeSessionState(sessionId: string, state: number): CoreSessionState {
  return {
    sessionId: sessionId,
    peerId: '',
    state: state,
    linkType: LinkType.UNKNOWN,
    localIp: '',
    remoteIp: '',
    failToken: '',
    failReason: '',
    twoFaWrong: false,
    peerUsername: '',
    peerHostname: '',
    peerPlatform: '',
    peerVersion: '',
    peerEncoding: '',
    peerDisplays: 0,
    peerCurrentDisplay: -1,
    startedAtMs: 0,
    connectedAtMs: 0
  };
}
