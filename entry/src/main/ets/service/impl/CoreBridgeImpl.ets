/**
 * CoreBridgeImpl —— ICoreBridge 的 NAPI 实现。
 *
 * 职责边界（单一职责，别把会话状态机塞进来）：
 *   本类只做三件事 —— **调用与错误码翻译**、**JSON 载荷解析**、**回调注册**。
 *   会话状态机、重连、留痕联动都在 SessionServiceImpl，因为那些是需要
 *   被单测覆盖的逻辑；而这里的一切都必须在真机上才能验证。
 *
 * ⚠️ 与原生侧的两条同步约定（改一侧必须同步另一侧，且编译器不会帮忙）：
 *
 * ① 导出符号表：cpp/napi_init.cpp 的 napi_property_descriptor 数组
 *    必须与 cpp/types/libentry/index.d.ts 一一对应。少一个不会编译报错，
 *    只会在运行期得到 `xxx is not a function`。故本类每个入口都先过 ensureLoaded()。
 *
 * ② 事件载荷：原生侧统一投递**一个 JSON 字符串**。这里用"原始载荷接口 + 逐字段兜底"
 *    的方式解析 —— 不直接断言成严格类型，因为原生侧新增字段时，
 *    严格断言会让缺省字段变成 undefined 再悄悄流入业务（例如 linkType=undefined
 *    被当成 0=未知链路写进留痕）。宁可每个字段都显式兜底。
 *
 * 说明：`setViewStyle` 不与原生交互。原始/适应是**纯客户端**的渲染决策
 *   （远端不知道也不关心），因此它只作用在 ArkUI 层，见 SessionContext.viewStyle。
 */

import core from 'libentry.so';

import { LinkType, QualityLevel, RegisterState, SessionResult, ViewStyle } from '../../model/Enums';
import { ConnectOptions, DisplayInfo, VideoInfo } from '../../model/Session';
import { ErrCode, fail } from '../../model/Types';
import { isRegistrationToken } from '../../common/ServiceErr';
import { ILogger } from '../contract/IEnv';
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
} from '../contract/ICoreBridge';

// ─────────────────────────────────────────────────────────────
// 原始载荷（原生侧可能少字段；全部可选，逐字段兜底）
// ─────────────────────────────────────────────────────────────

interface RawConnState {
  sessionId?: string;
  state?: string;
  linkType?: number;
  localIp?: string;
  remoteIp?: string;
}

interface RawDisplay {
  x?: number;
  y?: number;
  width?: number;
  height?: number;
  name?: string;
  primary?: boolean;
}

interface RawPeerInfo {
  sessionId?: string;
  peerId?: string;
  username?: string;
  hostname?: string;
  platform?: string;
  version?: string;
  encoding?: string;
  displays?: RawDisplay[];
  currentDisplay?: number;
}

interface RawError {
  code?: string;
  message?: string;
  detail?: string;
}

interface RawSessionStart {
  sessionId?: string;
  peerId?: string;
  startedAt?: number;
}

interface RawSessionEnd {
  sessionId?: string;
  linkType?: number;
  result?: number;
  failReason?: string;
  localIp?: string;
  remoteIp?: string;
}

interface RawAuthResult {
  sessionId?: string;
  ok?: boolean;
  reason?: string;
}

interface RawSvcStatus {
  state?: number;
  lastRegAt?: number;
  err?: string;
  myId?: string;
}

/**
 * `rdlink_session_state` 的原始载荷。
 *
 * 与其它 Raw* 一样全部可选：原生侧少给字段时宁可各自兜底，
 * 也不要用严格断言让 undefined 悄悄流进业务（见文件头 ②）。
 */
interface RawSessionState {
  sessionId?: string;
  peerId?: string;
  state?: number;
  linkType?: number;
  localIp?: string;
  remoteIp?: string;
  failToken?: string;
  failReason?: string;
  twoFaWrong?: boolean;
  peerUsername?: string;
  peerHostname?: string;
  peerPlatform?: string;
  peerVersion?: string;
  peerEncoding?: string;
  peerDisplays?: number;
  peerCurrentDisplay?: number;
  peerDisplayW?: number;
  peerDisplayH?: number;
  startedAtMs?: number;
  connectedAtMs?: number;
}

interface RawCursor {
  sessionId?: string;
  x?: number;
  y?: number;
  visible?: boolean;
}

interface RawClipboard {
  sessionId?: string;
  text?: string;
}

interface RawFramePulse {
  sessionId?: string;
}

// ─────────────────────────────────────────────────────────────
// 核心返回码
// ─────────────────────────────────────────────────────────────

/**
 * 与 `core/include/rustdesk_core.h` 的 `RDLINK_E_NOT_IMPLEMENTED` 对齐。
 *
 * 只把这一个码单独拎出来，因为它是**唯一一个「非 0 但不是失败」**的返回码：
 * checkRc 把其余非 0 一律当失败，而 5 表示"能力边界"——本里程碑没做到，
 * 重试一万次也不会变。把它当失败报给用户，就是在造一个假信号（见 PITFALLS 47 同类）。
 */
const CORE_E_NOT_IMPLEMENTED: number = 5;

// ─────────────────────────────────────────────────────────────
// 解析辅助
// ─────────────────────────────────────────────────────────────

function safeParse<T>(json: string): T | null {
  if (json === undefined || json === null || json.length === 0) {
    return null;
  }
  try {
    return JSON.parse(json) as T;
  } catch (e) {
    return null;
  }
}

function s(v: string | undefined): string {
  return v === undefined || v === null ? '' : v;
}

function n(v: number | undefined, def: number): number {
  return v === undefined || v === null || Number.isNaN(v) ? def : v;
}

function b(v: boolean | undefined, def: boolean): boolean {
  return v === undefined || v === null ? def : v;
}

/** 0/1/2 → LinkType；非法值一律归为 UNKNOWN，绝不猜 */
function linkTypeOf(v: number | undefined): LinkType {
  if (v === 1) {
    return LinkType.DIRECT;
  }
  if (v === 2) {
    return LinkType.RELAY;
  }
  return LinkType.UNKNOWN;
}

/** 0/1/2 → SessionResult；非法值归为 INTERRUPTED（比 FAILURE 更保守，语义是"没结论"） */
function sessionResultOf(v: number | undefined): SessionResult {
  if (v === 0) {
    return SessionResult.SUCCESS;
  }
  if (v === 1) {
    return SessionResult.FAILURE;
  }
  return SessionResult.INTERRUPTED;
}

/** 原生状态码 → RegisterState（0=IDLE 1=CONNECTING 2=REGISTERED 3=FAILED） */
function regStateOf(code: number): RegisterState {
  if (code === 1) {
    return RegisterState.CONNECTING;
  }
  if (code === 2) {
    return RegisterState.REGISTERED;
  }
  if (code === 3) {
    return RegisterState.FAILED;
  }
  return RegisterState.IDLE;
}

function displaysOf(raw: RawDisplay[] | undefined): DisplayInfo[] {
  const out: DisplayInfo[] = [];
  if (raw === undefined || raw === null) {
    return out;
  }
  for (let i = 0; i < raw.length; i++) {
    const d: RawDisplay = raw[i];
    out.push({
      x: n(d.x, 0),
      y: n(d.y, 0),
      width: n(d.width, 0),
      height: n(d.height, 0),
      name: s(d.name),
      primary: b(d.primary, i === 0)
    });
  }
  return out;
}

export class CoreBridgeImpl implements ICoreBridge {
  private readonly log: ILogger;
  private ready: boolean = false;
  private absent: boolean = false;
  /** 注册状态轮询定时器（-1 = 未启动）。核心不推事件，只能主动拉，见 startSvcPolling */
  private svcPollTimer: number = -1;
  /** 上一次已回调的状态指纹，用于抑制重复回调（状态没变就不打扰 UI） */
  private lastSvcFingerprint: string = '';
  /** 轮询周期。1s 足够（注册在百毫秒级完成），也不至于让 NAPI 同步调用成为负担 */
  private readonly svcPollMs: number = 1000;

  constructor(log: ILogger) {
    this.log = log;
  }

  /**
   * 模块形状自检。
   *
   * 存在的价值：把"原生侧少导出一个符号"从运行期一句
   * `coreInit is not a function`（堆栈在业务代码里，极难定位）
   * 变成一条指明了修复位置的错误。
   */
  private ensureLoaded(): void {
    if (core === undefined || core === null) {
      throw fail(ErrCode.NOT_INITIALIZED, 'NAPI 模块 libentry.so 未加载');
    }
    if (core.coreInit === undefined || core.coreInit === null) {
      throw fail(
        ErrCode.NOT_INITIALIZED,
        'libentry.so 缺少 coreInit 导出：请同步 napi_init.cpp 的属性表与 index.d.ts'
      );
    }
  }

  private ensureReady(): void {
    if (!this.ready) {
      throw fail(
        ErrCode.NOT_INITIALIZED,
        this.absent ? '本次构建未包含远程控制核心（桩构建）' : '核心尚未初始化'
      );
    }
  }

  /** 统一的返回值检查；rc 非 0 视为失败 */
  private checkRc(rc: number, what: string): void {
    if (rc === 0) {
      return;
    }
    throw fail(ErrCode.CORE, `${what}失败`, `rc=${rc}`);
  }

  // ─────────────────────────────────────────────────────────
  // 生命周期与身份
  // ─────────────────────────────────────────────────────────

  async init(configDir: string): Promise<void> {
    this.ensureLoaded();
    if (configDir.length === 0) {
      throw fail(ErrCode.INVALID_ARGUMENT, '核心配置目录不能为空');
    }
    this.absent = this.isCoreAbsentValue();
    const rc: number = core.coreInit(configDir);
    if (rc !== 0) {
      this.ready = false;
      const why: string = this.absent
        ? '本次构建未包含远程控制核心（桩构建），请在 core/ 下放置 librustdesk_core.a 后重新构建'
        : `核心初始化失败（rc=${rc}）`;
      throw fail(ErrCode.CORE, why, configDir, false);
    }
    this.ready = true;
    this.log.info(`核心初始化完成: ${this.version()}`, 'core');
  }

  private isCoreAbsentValue(): boolean {
    if (core.isCoreAbsent === undefined || core.isCoreAbsent === null) {
      return false;
    }
    try {
      return core.isCoreAbsent();
    } catch (e) {
      return false;
    }
  }

  isReady(): boolean {
    return this.ready;
  }

  version(): string {
    if (core === undefined || core === null || core.coreVersion === undefined) {
      return 'unknown';
    }
    try {
      const v: string = core.coreVersion();
      return v === undefined || v === null || v.length === 0 ? 'unknown' : v;
    } catch (e) {
      return 'unknown';
    }
  }

  async getMyId(): Promise<string> {
    this.ensureLoaded();
    this.ensureReady();
    return s(core.getMyId());
  }

  async regenerateId(): Promise<string> {
    this.ensureLoaded();
    this.ensureReady();
    const id: string = s(core.regenerateId());
    if (id.length === 0) {
      throw fail(ErrCode.CORE, '核心未能重新生成 ID');
    }
    this.log.info('核心已重新生成 ID', 'core');
    return id;
  }

  async getUuid(): Promise<string> {
    this.ensureLoaded();
    this.ensureReady();
    return s(core.getUuid());
  }

  // ─────────────────────────────────────────────────────────
  // 服务配置与注册
  // ─────────────────────────────────────────────────────────

  /** ⚠️ serverKey 是凭据，本方法及其调用链一律不得打印它 */
  async setServerConfig(idServer: string, relayServer: string, serverKey: string): Promise<void> {
    this.ensureLoaded();
    this.ensureReady();
    const rc: number = core.setServerConfig(idServer, relayServer, serverKey);
    this.checkRc(rc, '应用服务器配置');
    // 只记录地址与"Key 是否已配置"，绝不记录 Key 内容
    this.log.info(`服务器配置已应用: ${idServer}（Key ${serverKey.length > 0 ? '已配置' : '未配置'}）`, 'core');
  }

  async startService(): Promise<void> {
    this.ensureLoaded();
    this.ensureReady();
    this.checkRc(core.startService(), '启动信令服务');
  }

  async stopService(): Promise<void> {
    this.ensureLoaded();
    if (!this.ready) {
      return;
    }
    this.checkRc(core.stopService(), '停止信令服务');
  }

  svcStatus(): CoreSvcStatus {
    if (core === undefined || core === null || core.svcState === undefined) {
      return { state: RegisterState.IDLE, lastRegAt: 0, err: '', myId: '' };
    }
    let state: RegisterState = RegisterState.IDLE;
    let lastRegAt: number = 0;
    let err: string = '';
    try {
      state = regStateOf(core.svcState());
      lastRegAt = core.svcLastRegAt();
      // ⚠️ 核心的 last_error 是**一个全局槽位**：信令 / 会话 / 画面三个子系统共用、
      //    后写者赢。这一行只有当"注册失败的原因"读它 ⇒ 只要调用过 bindSurface
      //    （必然写入 video_not_implemented），首页注册状态旁就会出现
      //    「当前版本尚不支持显示远程画面」，**而注册其实完全正常**。
      //    实测踩过：用户据此以为"连不上是因为画面没实现"，去了完全错误的方向。
      //    处置：已知但不属于注册的 token 一律丢弃；未知 token 仍原样透出。
      const raw: string = s(core.svcLastError());
      err = isRegistrationToken(raw) ? raw : '';
    } catch (e) {
      return { state: RegisterState.IDLE, lastRegAt: 0, err: '', myId: '' };
    }
    let myId = '';
    try {
      myId = s(core.getMyId());
    } catch (e) {
      myId = '';
    }
    return { state: state, lastRegAt: lastRegAt, err: err, myId: myId };
  }

  // ─────────────────────────────────────────────────────────
  // 会话
  // ─────────────────────────────────────────────────────────

  /**
   * 拉取会话状态快照。
   *
   * 三种返回 null 的情形语义相同 —— "这次没拿到"，调用方应保持现状而非判为失败：
   *   · 核心未加载（桩构建 / 初始化失败）；
   *   · 原生侧还没导出 sessionState（旧 .so 与新 ArkTS 混装）；
   *   · sessionId 对不上（会话已收尾，或核心尚未见到该会话）。
   *
   * 最后一条尤其重要：核心对未知 sessionId **返回空串**而不是报错，
   * 这里若把空串当成"会话无效"往上抛，正常收尾过程会被 UI 显示成一次错误。
   */
  sessionState(sessionId: string): CoreSessionState | null {
    if (sessionId.length === 0) {
      return null;
    }
    if (core === undefined || core === null || core.sessionState === undefined) {
      return null;
    }
    let raw: string = '';
    try {
      raw = s(core.sessionState(sessionId));
    } catch (e) {
      return null;
    }
    const r: RawSessionState | null = safeParse<RawSessionState>(raw);
    if (r === null) {
      return null;
    }
    // 再挡一次 sessionId：万一原生侧将来改成"返回最近一次会话"，也不能让上层
    // 拿着 A 的 sessionId 读到 B 的状态（那会让新会话被旧会话的失败原因收尾）。
    const sid: string = s(r.sessionId);
    if (sid !== sessionId) {
      return null;
    }
    return {
      sessionId: sid,
      peerId: s(r.peerId),
      state: n(r.state, 0),
      linkType: linkTypeOf(r.linkType),
      localIp: s(r.localIp),
      remoteIp: s(r.remoteIp),
      failToken: s(r.failToken),
      failReason: s(r.failReason),
      twoFaWrong: r.twoFaWrong === true,
      peerUsername: s(r.peerUsername),
      peerHostname: s(r.peerHostname),
      peerPlatform: s(r.peerPlatform),
      peerVersion: s(r.peerVersion),
      peerEncoding: s(r.peerEncoding),
      peerDisplays: n(r.peerDisplays, 0),
      peerCurrentDisplay: n(r.peerCurrentDisplay, -1),
      peerDisplayW: n(r.peerDisplayW, 0),
      peerDisplayH: n(r.peerDisplayH, 0),
      startedAtMs: n(r.startedAtMs, 0),
      connectedAtMs: n(r.connectedAtMs, 0)
    };
  }

  /**
   * 发起连接。
   *
   * password 明文只在这一次调用里出现，不落库、不进日志、不进错误 detail。
   *
   * ⚠️ **返回不等于连上**：本方法返回"核心已受理"的 sessionId，
   *    真正的连接在核心后台任务里跑。结果必须由调用方轮询 `sessionState()` 观察
   *    （核心不推事件）。
   */
  async connect(peerId: string, opts: ConnectOptions): Promise<string> {
    this.ensureLoaded();
    this.ensureReady();
    if (peerId.length === 0) {
      throw fail(ErrCode.INVALID_ARGUMENT, '对端 ID 不能为空');
    }
    const sid: string = s(core.connect(
      peerId,
      opts.password,
      opts.directOnly ? 1 : 0,
      opts.forceRelay ? 1 : 0,
      opts.displayIndex
    ));
    if (sid.length === 0) {
      // 核心拒收时会把原因 token 写进 last_error（如 invalid_argument /
      // session_server_unset / session_already_active）。带上它，否则上层
      // 只能显示一句无从下手的"无法建立会话"。
      const tok: string = s(core.svcLastError());
      throw fail(ErrCode.NETWORK, '核心未能受理本次连接', tok, true);
    }
    this.log.info(`核心已受理连接请求: ${peerId}`, 'core');
    return sid;
  }

  async disconnect(sessionId: string): Promise<void> {
    this.ensureLoaded();
    if (!this.ready || sessionId.length === 0) {
      return;
    }
    const rc: number = core.disconnect(sessionId);
    if (rc !== 0) {
      // 断开本身是"尽力而为"：核心可能已经自行关闭了会话，
      // 此时 rc 非 0 属正常，不该让上层把"用户已断开"变成一次失败。
      this.log.warn(`核心断开返回非 0（会话可能已自行结束）: rc=${rc}`, 'core');
    }
  }

  // ─────────────────────────────────────────────────────────
  // 输入（同步，高频 —— 不做任何日志）
  // ─────────────────────────────────────────────────────────

  sendMouse(sessionId: string, mask: number, x: number, y: number, modifiers: number): void {
    if (core === undefined || core === null || core.sendMouse === undefined) {
      return;
    }
    core.sendMouse(sessionId, mask, x, y, modifiers);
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
    if (core === undefined || core === null || core.sendKey === undefined) {
      return;
    }
    core.sendKey(sessionId, down ? 1 : 0, press ? 1 : 0, chr, unicode, modifiers, mode);
  }

  async sendClipboard(sessionId: string, text: string): Promise<void> {
    this.ensureLoaded();
    if (!this.ready) {
      return;
    }
    core.sendClipboard(sessionId, text);
  }

  sendText(sessionId: string, text: string): void {
    this.ensureLoaded();
    if (!this.ready) {
      return;
    }
    this.checkRc(core.sendText(sessionId, text), '发送文本');
  }

  sendControlKey(sessionId: string, name: string, down: boolean): void {
    this.ensureLoaded();
    if (!this.ready) {
      return;
    }
    this.checkRc(core.sendControlKey(sessionId, name, down ? 1 : 0), '发送控制键');
  }

  sendChar(sessionId: string, unicode: number): void {
    this.ensureLoaded();
    if (!this.ready) {
      return;
    }
    this.checkRc(core.sendChar(sessionId, unicode), '发送字符');
  }

  sendCombo(sessionId: string, mods: string[], key: string): void {
    this.ensureLoaded();
    if (!this.ready) {
      return;
    }
    this.checkRc(core.sendCombo(sessionId, mods.join(','), key), '发送组合键');
  }

  sendWheel(sessionId: string, notches: number): void {
    this.ensureLoaded();
    if (!this.ready) {
      return;
    }
    core.sendWheel(sessionId, Math.round(notches));
  }

  sendWheelXy(sessionId: string, notchesX: number, notchesY: number): void {
    this.ensureLoaded();
    if (!this.ready) {
      return;
    }
    // 旧核心包没有双轴通道：静默跳过水平分量（功能边界，不是错误）
    if (core.sendWheelXy === undefined) {
      return;
    }
    core.sendWheelXy(sessionId, Math.round(notchesX), Math.round(notchesY));
  }

  send2fa(sessionId: string, code: string): number {
    this.ensureLoaded();
    if (!this.ready) {
      return 1;
    }
    const rc: number = core.send2fa(sessionId, code.trim());
    this.checkRc(rc, '提交双重验证码');
    return rc;
  }

  // ─────────────────────────────────────────────────────────
  // 会话内控制
  // ─────────────────────────────────────────────────────────

  async switchDisplay(sessionId: string, index: number): Promise<void> {
    this.ensureLoaded();
    this.ensureReady();
    this.checkRc(core.switchDisplay(sessionId, index), '切换显示器');
  }

  async setQuality(sessionId: string, level: QualityLevel): Promise<void> {
    this.ensureLoaded();
    this.ensureReady();
    this.checkRc(core.setQuality(sessionId, level), '设置画质');
  }

  /**
   * 显示模式（原始 / 适应）不涉及原生调用。
   * 见文件头说明：这是纯客户端渲染决策，核心不需要知道。
   */
  async setViewStyle(style: ViewStyle): Promise<void> {
    this.log.debug(`显示模式已切换为 ${style}（仅客户端渲染）`, 'core');
  }

  async requestKeyframe(sessionId: string): Promise<void> {
    this.ensureLoaded();
    if (!this.ready || sessionId.length === 0) {
      return;
    }
    const rc: number = core.requestKeyframe(sessionId);
    if (rc !== 0) {
      // 关键帧请求失败只会导致短暂花屏，不值得打断用户
      this.log.warn(`请求关键帧失败: rc=${rc}`, 'core');
    }
  }

  // ─────────────────────────────────────────────────────────
  // 渲染面
  // ─────────────────────────────────────────────────────────

  async bindSurface(surfaceId: string): Promise<void> {
    this.ensureLoaded();
    this.ensureReady();
    const rc: number = core.bindSurface(surfaceId);
    if (rc === CORE_E_NOT_IMPLEMENTED) {
      // 画面子系统（M4-D）尚未实现。**这不是故障**：会话本身可能已经建好，
      // 只是没有地方画。核心已在 last_error 里写下 video_not_implemented，
      // 带上它抛出去 —— 由 UI 决定显示成"版本限制"还是"失败"，这一层不替它决定。
      const tok: string = s(core.svcLastError());
      throw fail(
        ErrCode.CORE,
        '画面子系统尚未实现',
        tok.length > 0 ? tok : 'video_not_implemented',
        false
      );
    }
    this.checkRc(rc, '绑定视频渲染面');
  }

  async unbindSurface(): Promise<void> {
    this.ensureLoaded();
    if (!this.ready) {
      return;
    }
    const rc: number = core.unbindSurface();
    if (rc !== 0) {
      this.log.warn(`解绑视频渲染面返回非 0: rc=${rc}`, 'core');
    }
  }

  // ── 视口（0.4.39 ROI 重光栅化）──────────────────────────────

  async setViewport(x: number, y: number, w: number, h: number): Promise<number> {
    this.ensureLoaded();
    if (!this.ready) {
      return 0;
    }
    return core.setViewport(Math.round(x), Math.round(y), Math.round(w), Math.round(h));
  }

  async viewportApplied(): Promise<number> {
    this.ensureLoaded();
    if (!this.ready) {
      return 0;
    }
    return core.viewportApplied();
  }

  // ─────────────────────────────────────────────────────────
  // 局域网发现
  // ─────────────────────────────────────────────────────────

  async lanPeers(): Promise<string[]> {
    this.ensureLoaded();
    if (!this.ready) {
      return [];
    }
    const raw: string = s(core.lanPeers());
    const parsed: string[] | null = safeParse<string[]>(raw);
    return parsed === null ? [] : parsed;
  }

  // ─────────────────────────────────────────────────────────
  // 视频通道（M4-D 第 1 步：查询快照）
  // ─────────────────────────────────────────────────────────

  async videoInfo(): Promise<VideoInfo | null> {
    this.ensureLoaded();
    if (!this.ready) {
      return null;
    }
    const raw: string = s(core.videoInfo());
    const parsed: VideoInfo | null = safeParse<VideoInfo>(raw);
    // `{}`（核心不可用桩）解析出来是空对象，hasGeom 缺位 ⇒ 视为无信息。
    if (parsed === null || typeof parsed.hasGeom !== 'boolean') {
      return null;
    }
    return parsed;
  }

  // ── 音频（0.4.35 单向听声） ────────────────────────────────

  audioPop(out: Float32Array, count: number): number {
    this.ensureLoaded();
    if (!this.ready) {
      return -1;
    }
    return core.audioPop(out, count);
  }

  async audioInfo(): Promise<string | null> {
    this.ensureLoaded();
    if (!this.ready) {
      return null;
    }
    const raw: string = s(core.audioInfo());
    // `{}`（核心不可用桩）对调用方无意义 ⇒ 原样返回，由上层判空字段
    return raw;
  }

  async setAudioEnabled(sessionId: string, enabled: boolean): Promise<void> {
    this.ensureLoaded();
    this.ensureReady();
    this.checkRc(core.setAudioEnabled(sessionId, enabled), '切换远端声音');
  }

  // ── 麦克风（0.4.37 双向语音） ──────────────────────────────

  micPush(samples: Float32Array, count: number): number {
    this.ensureLoaded();
    if (!this.ready) {
      return -1;
    }
    return core.micPush(samples, count);
  }

  async micInfo(): Promise<string | null> {
    this.ensureLoaded();
    if (!this.ready) {
      return null;
    }
    const raw: string = s(core.micInfo());
    return raw;
  }

  async setMicEnabled(sessionId: string, enabled: boolean): Promise<void> {
    this.ensureLoaded();
    this.ensureReady();
    this.checkRc(core.setMicEnabled(sessionId, enabled), '切换麦克风');
  }

  async videoProbe(): Promise<string | null> {
    this.ensureLoaded();
    if (!this.ready) {
      return null;
    }
    const raw: string = s(core.videoProbe());
    return raw === '{}' ? null : raw;
  }

  // ─────────────────────────────────────────────────────────
  // 事件注册
  // ─────────────────────────────────────────────────────────

  private onRaw(event: CoreEvent, cb: (json: string) => void): void {
    if (core === undefined || core === null || core.on === undefined) {
      this.log.error(`NAPI 未就绪，无法注册事件 ${event}`, 'core');
      return;
    }
    core.on(event, cb);
  }

  onVideoFrame(cb: (sessionId: string, data: Uint8Array) => void): void {
    this.onRaw(CoreEvent.VIDEO_FRAME, (json: string): void => {
      const r: RawFramePulse | null = safeParse<RawFramePulse>(json);
      const sid: string = r === null ? '' : s(r.sessionId);
      // 帧数据不进 ArkTS：解码输出由原生直接写进 XComponent 的 surface。
      // 这里传空数组是有意的 —— 若把整帧拷到 ArkTS，每帧一次跨语言拷贝，
      // 1080p60 下会直接打满 CPU 并掉帧。
      cb(sid, new Uint8Array(0));
    });
  }

  onCursor(cb: (sessionId: string, x: number, y: number, visible: boolean) => void): void {
    this.onRaw(CoreEvent.CURSOR, (json: string): void => {
      const r: RawCursor | null = safeParse<RawCursor>(json);
      if (r === null) {
        return;
      }
      cb(s(r.sessionId), n(r.x, 0), n(r.y, 0), b(r.visible, true));
    });
  }

  onClipboard(cb: (sessionId: string, text: string) => void): void {
    this.onRaw(CoreEvent.CLIPBOARD, (json: string): void => {
      const r: RawClipboard | null = safeParse<RawClipboard>(json);
      if (r === null) {
        return;
      }
      cb(s(r.sessionId), s(r.text));
    });
  }

  onConnState(cb: (s0: CoreConnState) => void): void {
    this.onRaw(CoreEvent.CONN_STATE, (json: string): void => {
      const r: RawConnState | null = safeParse<RawConnState>(json);
      if (r === null) {
        return;
      }
      const payload: CoreConnState = {
        sessionId: s(r.sessionId),
        state: s(r.state),
        linkType: linkTypeOf(r.linkType),
        localIp: s(r.localIp),
        remoteIp: s(r.remoteIp)
      };
      if (payload.sessionId.length === 0) {
        // 没有 sessionId 的状态回调是无效的（PRD §7 硬性要求），
        // 接受它会让"旧会话覆盖新会话"的竞态重新出现
        this.log.warn('收到不含 sessionId 的连接状态回调，已忽略', 'core');
        return;
      }
      cb(payload);
    });
  }

  onPeerInfo(cb: (p: CorePeerInfo) => void): void {
    this.onRaw(CoreEvent.PEER_INFO, (json: string): void => {
      const r: RawPeerInfo | null = safeParse<RawPeerInfo>(json);
      if (r === null) {
        return;
      }
      const payload: CorePeerInfo = {
        sessionId: s(r.sessionId),
        peerId: s(r.peerId),
        username: s(r.username),
        hostname: s(r.hostname),
        platform: s(r.platform),
        version: s(r.version),
        encoding: s(r.encoding),
        displays: displaysOf(r.displays),
        currentDisplay: n(r.currentDisplay, 0)
      };
      if (payload.sessionId.length === 0) {
        this.log.warn('收到不含 sessionId 的对端信息回调，已忽略', 'core');
        return;
      }
      cb(payload);
    });
  }

  onError(cb: (e: CoreError) => void): void {
    this.onRaw(CoreEvent.ERROR, (json: string): void => {
      const r: RawError | null = safeParse<RawError>(json);
      const payload: CoreError = {
        code: r === null ? '' : s(r.code),
        message: r === null ? '' : s(r.message),
        detail: r === null ? '' : s(r.detail)
      };
      if (payload.message.length === 0 && payload.code.length === 0) {
        return;
      }
      cb(payload);
    });
  }

  onSessionStart(cb: (s0: CoreSessionStart) => void): void {
    this.onRaw(CoreEvent.SESSION_START, (json: string): void => {
      const r: RawSessionStart | null = safeParse<RawSessionStart>(json);
      if (r === null) {
        return;
      }
      const payload: CoreSessionStart = {
        sessionId: s(r.sessionId),
        peerId: s(r.peerId),
        startedAt: n(r.startedAt, 0)
      };
      if (payload.sessionId.length === 0) {
        this.log.warn('收到不含 sessionId 的会话开始回调，已忽略', 'core');
        return;
      }
      cb(payload);
    });
  }

  onSessionEnd(cb: (s0: CoreSessionEnd) => void): void {
    this.onRaw(CoreEvent.SESSION_END, (json: string): void => {
      const r: RawSessionEnd | null = safeParse<RawSessionEnd>(json);
      if (r === null) {
        return;
      }
      const payload: CoreSessionEnd = {
        sessionId: s(r.sessionId),
        linkType: linkTypeOf(r.linkType),
        result: sessionResultOf(r.result),
        failReason: s(r.failReason),
        localIp: s(r.localIp),
        remoteIp: s(r.remoteIp)
      };
      if (payload.sessionId.length === 0) {
        this.log.warn('收到不含 sessionId 的会话结束回调，已忽略', 'core');
        return;
      }
      cb(payload);
    });
  }

  onAuthResult(cb: (sessionId: string, ok: boolean, reason: string) => void): void {
    this.onRaw(CoreEvent.AUTH_RESULT, (json: string): void => {
      const r: RawAuthResult | null = safeParse<RawAuthResult>(json);
      if (r === null) {
        return;
      }
      const sid: string = s(r.sessionId);
      if (sid.length === 0) {
        this.log.warn('收到不含 sessionId 的鉴权结果回调，已忽略', 'core');
        return;
      }
      cb(sid, b(r.ok, false), s(r.reason));
    });
  }

  onSvcStatus(cb: (s0: CoreSvcStatus) => void): void {
    this.onRaw(CoreEvent.SVC_STATUS, (json: string): void => {
      const r: RawSvcStatus | null = safeParse<RawSvcStatus>(json);
      if (r === null) {
        // 无载荷时用轮询接口兜底，保证 UI 至少能拿到一次真实状态
        cb(this.svcStatus());
        return;
      }
      cb({
        state: regStateOf(n(r.state, 0)),
        lastRegAt: n(r.lastRegAt, 0),
        err: s(r.err),
        myId: s(r.myId)
      });
    });
    this.startSvcPolling(cb);
  }

  /**
   * 把核心的注册状态「拉」到 ArkTS 侧。
   *
   * 为什么必须轮询：核心的 `publish()` 只写自己的 `svc_state`，**不推 emit**
   * （Rust → ArkTS 的事件通道属 M4-B 范围）。因此上面订阅的 `SVC_STATUS`
   * 事件当前永远不会被触发 —— 只订阅它的话，界面会永远停在最后一次
   * `startService()` 推的 CONNECTING。真机实测：核心已打出「注册成功」，
   * 首页徽标仍显示「注册中」。
   *
   * 这也是 M4-A 文档里既定的观察方式（"注册结果只能通过 `rdlink_svc_state`
   * 观察"），只是此前没有常驻实现。状态无变化时不回调，避免每秒刷 UI。
   */
  private startSvcPolling(cb: (s0: CoreSvcStatus) => void): void {
    if (this.svcPollTimer >= 0) {
      return;
    }
    this.svcPollTimer = setInterval((): void => {
      const st: CoreSvcStatus = this.svcStatus();
      const fp: string = `${st.state}|${st.lastRegAt}|${st.err}|${st.myId}`;
      if (fp === this.lastSvcFingerprint) {
        return;
      }
      this.lastSvcFingerprint = fp;
      cb(st);
    }, this.svcPollMs);
  }

  offAll(): void {
    // 清理必须放在最前面：下面的 `core` 检查会提前 return，
    // 定时器漏在那里就再也没人能停掉了。
    if (this.svcPollTimer >= 0) {
      clearInterval(this.svcPollTimer);
      this.svcPollTimer = -1;
    }
    if (core === undefined || core === null || core.offAll === undefined) {
      return;
    }
    try {
      core.offAll();
    } catch (e) {
      this.log.warn('注销核心回调失败', 'core');
    }
  }
}
