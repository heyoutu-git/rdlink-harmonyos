/**
 * SessionServiceImpl —— 会话生命周期编排（FR-03 / FR-08 的核心）。
 *
 * 它是"核心层状态"与"UI 层状态"之间**唯一**的桥：
 *   向后 —— 通过 ICoreBridge 调 Rust 核心；
 *   向前 —— 把状态机与统计暴露给观察者；
 *   向内 —— 把会话起止交给 IAuditService 落痕。
 *
 * ─────────────────────────────────────────────────────────────
 * 五个必须按此顺序/写法实现的关键点（写错任何一条都会产生"难以复现"的缺陷）
 * ─────────────────────────────────────────────────────────────
 *
 * ① **先写后连**（FR-11-1）。connect() 的顺序是：
 *      生成 sessionId → audit.beginSession() 落库 → core.connect()
 *    不可交换。若先连后写，进程被杀 / 断网时整条记录丢失 ——
 *    而"失败与中断"恰恰是留痕最需要回答的问题。
 *
 * ② **所有核心回调都要校验 sessionId**。核心的帧、光标、状态回调在异步派发时
 *    可能晚于会话切换到达。不校验的后果是具体的：新会话画面里闪出旧会话的帧、
 *    旧会话的"连接成功"把新会话的状态覆盖掉。故每个回调第一句就是
 *    `if (!this.isCurrent(sid)) return;`
 *
 * ③ **输入回传要二次校验 sessionId 与连接状态**。UI 手势可能排在一个已经失效的
 *    会话之后被派发，把鼠标事件发给新会话就会变成"用户没动，远端自己点了一下"。
 *
 * ④ **每 attempt 一个 session_record**。断线重连会重新 beginSession（新 sessionId）。
 *    这样留痕里会看到"一次中断 + 一次成功"两条，而不是把两次尝试揉成一条 ——
 *    后者会让"到底断过几次"永远查不出来。session_id 是幂等键，重连换键也意味着
 *    重试上报不会互相覆盖。
 *
 * ⑤ **结束只走 finishCurrent 一个出口 + 幂等**。核心的 sessionEnd 回调、
 *    用户点断开、连接直接抛错，三条路径都可能到达结束；若不收敛到一处并做幂等，
 *    会出现"一条会话写两次 finishSession"，第二次会把 controlled_* 覆盖成空值。
 *    这正是 FR-11-2「不得伪造」要防的：
 *    PeerInfo 未回包时宁可为空，也不能用第二次的默认值把第一次的真实值冲掉。
 */

import { ConnectPhase, CoreSessionStage, FailCategory, LinkType, QualityLevel, RegisterState, SessionResult, SessionState, ViewStyle, failCategoryText } from '../../model/Enums';
import { ConnectOptions, DisplayInfo, PeerInfo, SessionContext } from '../../model/Session';
import { AppError, ErrCode, fail, toAppError } from '../../model/Types';
import { RECONNECT_BACKOFF_MS } from '../../common/Constants';
import { svcErrText } from '../../common/ServiceErr';
import { IAuditService } from '../contract/IAuditService';
import { IConfigService } from '../contract/IConfigService';
import {
  CoreConnState,
  CoreError,
  CorePeerInfo,
  CoreSessionEnd,
  CoreSessionStart,
  CoreSessionState,
  CoreSvcStatus,
  ICoreBridge
} from '../contract/ICoreBridge';
import { IClock, IIdGen, ILogger } from '../contract/IEnv';
import { AudioPlayer } from './AudioPlayer';
import { MicPlayer } from './MicPlayer';
import { ISessionObserver, ISessionService } from '../contract/ISessionService';
import { CoreSessionEndEvent, SvcStatus, emptySvcStatus } from '../contract/ServiceTypes';

/** audioInfo JSON 的形状（只取用到的字段，其余忽略 —— 与 CoreBridgeImpl 的兜底风格一致） */
interface AudioInfoJson {
  sampleRate?: number;
  channels?: number;
  enabled?: boolean;
}

/** 统计快照推送给 UI 的最小间隔：UI 不需要 60fps 的统计刷新，每秒一次足够且省电 */
const STATS_EMIT_MS: number = 1000;
/** probeServer 等待注册结果的上限 */
const PROBE_TIMEOUT_MS: number = 8000;
/** probeServer 轮询间隔 */
const PROBE_POLL_MS: number = 200;
/**
 * 会话状态轮询间隔。
 *
 * 比注册轮询（1s）快得多，因为**握手整条链只有几十到几百毫秒**
 * （实测：受理 → 打洞 → 直连 → 握手完成 → 登录被拒，全在 1 秒内）。
 * 用 1s 会明显让用户觉得"点了没反应"，300ms 则在肉眼可接受范围内，
 * 且一次同步 NAPI 调用 + 一次 JSON.parse 的开销远低于一帧渲染。
 */
const SESSION_POLL_MS: number = 300;
/** 音频泵节奏（ms）。30ms ≈ 1.6 个 20ms opus 包；抖动由渲染器内部缓冲吸收 */
const AUDIO_POLL_MS: number = 30;
/** 麦克风采集泵节奏（ms）。20ms 与核心切帧周期一致；核心侧攒帧吸收抖动 */
const MIC_POLL_MS: number = 20;

export class SessionServiceImpl implements ISessionService {
  private readonly core: ICoreBridge;
  private readonly audit: IAuditService;
  private readonly cfg: IConfigService;
  private readonly log: ILogger;
  private readonly clock: IClock;
  private readonly ids: IIdGen;
  /** 核心可写目录（Bootstrap 从 ctx.filesDir 传入） */
  private readonly configDir: string;

  private ready: boolean = false;
  private wired: boolean = false;

  private cur: SessionContext | null = null;
  /** 已收尾的会话 ID（幂等标记，见文件头 ⑤） */
  private finishedId: string = '';

  private observers: ISessionObserver[] = [];
  private statusCbs: ((s: SvcStatus) => void)[] = [];
  private svc: SvcStatus = emptySvcStatus();

  /** 记住本次连接的可选项，用于自动重连 */
  private lastPeerId: string = '';
  private lastOpts: ConnectOptions | null = null;
  /** 用户主动断开中：置位后不再自动重连 */
  private userClosing: boolean = false;
  private retryTimer: number = -1;

  private lastStatsEmitMs: number = 0;
  /** 上一次远端光标可见性（仅用于抑制高频日志，光标本身由解码器画进画面） */
  private lastCursorVisible: boolean = false;

  /** 会话状态轮询定时器（-1 = 未启动）。核心不推会话事件，只能主动拉，见 startSessionPolling */
  private sessPollTimer: number = -1;

  /** 上一次已处理的状态指纹，用于抑制重复派发（状态没变就不重复 emitState） */
  private lastSessFingerprint: string = '';

  // ── 远端声音（0.4.35 单向听声）────────────────────────────
  private audio: AudioPlayer = new AudioPlayer();
  /** 音频泵定时器（-1 = 未启动）。节奏与核心队列上限（300ms）配合，见 AudioPlayer */
  private audioTimer: number = -1;
  /** 核心侧音频格式是否已确认（首次确认前泵先查 audioInfo） */
  private audioFmtKnown: boolean = false;
  /** 开关/音量的用户偏好（本次运行内记忆；跨启动持久化待后续版本） */
  private audioOnPref: boolean = true;
  private audioVolPref: number = 1.0;

  // ── 麦克风（0.4.37 双向语音：手机麦克风 → 电脑喇叭）──────
  private mic: MicPlayer = new MicPlayer();
  /** 麦克风采集泵定时器（-1 = 未启动）。20ms 与核心切帧周期一致 */
  private micTimer: number = -1;
  /** 麦克风开关偏好（断开重连后按此恢复；权限由页面层保证已授） */
  private micOnPref: boolean = false;

  constructor(
    core: ICoreBridge,
    audit: IAuditService,
    cfg: IConfigService,
    log: ILogger,
    clock: IClock,
    ids: IIdGen,
    configDir: string
  ) {
    this.core = core;
    this.audit = audit;
    this.cfg = cfg;
    this.log = log;
    this.clock = clock;
    this.ids = ids;
    this.configDir = configDir;
  }

  // ─────────────────────────────────────────────────────────
  // 初始化（FR-01）
  // ─────────────────────────────────────────────────────────

  /**
   * 初始化核心。
   *
   * 失败时**向上抛**：FR-01-1 要求"核心初始化失败要能被捕获并展示错误页"。
   * 由 Bootstrap 捕获后记录，页面通过 coreReady() / coreVersion() 渲染错误态，
   * 而不是让应用静默地"看起来能用、点连接毫无反应"。
   */
  async init(): Promise<void> {
    try {
      await this.core.init(this.configDir);
    } catch (e) {
      this.ready = false;
      // 类型标注必须是 AppError 而不是 Error：ArkTS 禁止结构类型（arkts-no-structural-typing），
      // 把 AppError 往内置 Error 上标注会被判成结构赋值。
      const err: AppError = toAppError(e, ErrCode.CORE);
      this.log.error(`核心初始化失败: ${err.message}`, 'session');
      this.pushStatus({
        state: RegisterState.FAILED,
        lastRegAt: this.svc.lastRegAt,
        err: err.message,
        myId: ''
      });
      throw fail(ErrCode.CORE, '远程控制核心初始化失败', err.message);
    }
    this.ready = true;
    this.wireCore();
    const st: CoreSvcStatus = this.core.svcStatus();
    this.pushStatus({
      state: st.state,
      lastRegAt: st.lastRegAt,
      err: st.err,
      myId: st.myId
    });

    // 已有默认服务器配置则立刻应用（FR-02-4：变更后无需重启）
    let hasServer: boolean = false;
    try {
      const p = await this.cfg.getDefault();
      if (p !== null) {
        await this.cfg.applyToCore(p);
        hasServer = p.id_server.trim().length > 0;
      }
    } catch (e) {
      // 配置有问题不应该让核心初始化判为失败 —— 用户还能进设置页去改
      this.log.warn(`应用默认服务器配置失败: ${toAppError(e).message}`, 'session');
    }

    // 核心就绪后自动拉起信令注册。
    //
    // ⚠️ 不能指望页面的 `aboutToAppear` → `ensureService()`：那个时机**早于**核心初始化
    //   （真机实测：页面在 13:26:30.849 跑，核心 13:26:30.999 才好），`ensureReady()`
    //   会直接抛错，而且**没有任何重试** —— 结果就是"装完打开永远不会注册，
    //   必须手动进服务器配置页点一次探测"。放在这里（init 完成处）是唯一能保证
    //   核心已就绪的位置。
    //   这里失败只记 warn：网络不通不该让核心初始化判为失败，后台循环自己会重试。
    if (hasServer) {
      try {
        await this.startService();
      } catch (e) {
        this.log.warn(`自动启动信令失败: ${toAppError(e).message}`, 'session');
      }
    }
    this.log.info('核心已就绪', 'session');
  }

  coreReady(): boolean {
    return this.ready;
  }

  coreVersion(): string {
    try {
      return this.core.version();
    } catch (e) {
      return 'unknown';
    }
  }

  // ─────────────────────────────────────────────────────────
  // 服务注册（FR-02）
  // ─────────────────────────────────────────────────────────

  async startService(): Promise<void> {
    if (!this.ready) {
      throw fail(ErrCode.NOT_INITIALIZED, '核心服务尚未就绪，无法启动信令');
    }
    this.pushStatus({
      state: RegisterState.CONNECTING,
      lastRegAt: this.svc.lastRegAt,
      err: '',
      myId: this.svc.myId
    });
    try {
      await this.core.startService();
    } catch (e) {
      const msg: string = toAppError(e, ErrCode.CORE).message;
      this.pushStatus({
        state: RegisterState.FAILED,
        lastRegAt: this.svc.lastRegAt,
        err: msg,
        myId: this.svc.myId
      });
      throw fail(ErrCode.CORE, '启动信令服务失败', msg);
    }
  }

  async stopService(): Promise<void> {
    if (!this.ready) {
      return;
    }
    try {
      await this.core.stopService();
    } catch (e) {
      this.log.warn(`停止信令服务失败: ${toAppError(e).message}`, 'session');
    }
    this.pushStatus({
      state: RegisterState.IDLE,
      lastRegAt: this.svc.lastRegAt,
      err: '',
      myId: this.svc.myId
    });
  }

  status(): SvcStatus {
    return this.svc;
  }

  onStatusChange(cb: (s: SvcStatus) => void): void {
    this.statusCbs.push(cb);
  }

  /**
   * 主动探测注册结果。
   *
   * 契约里没有"同步获取注册结果"的能力，注册本身是异步的，因此这里做的是
   * **有界等待**：先确保服务已启动，然后最多等 PROBE_TIMEOUT_MS，
   * 拿到 REGISTERED / FAILED 就返回；超时则返回当时的状态（state 仍是 CONNECTING）。
   * 超时不抛错 —— "还没注册上"不是错误，UI 会继续通过 onStatusChange 收到后续变化。
   */
  async probeServer(): Promise<SvcStatus> {
    if (!this.ready) {
      return {
        state: RegisterState.FAILED,
        lastRegAt: this.svc.lastRegAt,
        err: '核心服务尚未就绪',
        myId: ''
      };
    }
    if (this.svc.state === RegisterState.IDLE) {
      await this.startService();
    }
    const deadline: number = this.clock.nowMs() + PROBE_TIMEOUT_MS;
    while (this.clock.nowMs() < deadline) {
      if (this.svc.state === RegisterState.REGISTERED || this.svc.state === RegisterState.FAILED) {
        return this.svc;
      }
      await this.sleep(PROBE_POLL_MS);
    }
    return this.svc;
  }

  // ─────────────────────────────────────────────────────────
  // 观察者
  // ─────────────────────────────────────────────────────────

  subscribe(observer: ISessionObserver): void {
    if (this.observers.indexOf(observer) >= 0) {
      return;
    }
    this.observers.push(observer);
    // 立即回放一次当前状态：页面 onPageShow 时才订阅，若不回放，
    // 已建立会话的页面会一直显示"连接中"直到下一次状态变化
    if (this.cur !== null) {
      observer.onState(this.cur);
    }
  }

  unsubscribe(observer: ISessionObserver): void {
    const i: number = this.observers.indexOf(observer);
    if (i >= 0) {
      this.observers.splice(i, 1);
    }
  }

  context(): SessionContext | null {
    return this.cur;
  }

  // ─────────────────────────────────────────────────────────
  // 连接（FR-03-1）
  // ─────────────────────────────────────────────────────────

  async connect(peerId: string, opts: ConnectOptions): Promise<void> {
    if (!this.ready) {
      throw fail(ErrCode.NOT_INITIALIZED, '核心服务尚未就绪');
    }
    const target: string = peerId.trim();
    if (target.length === 0) {
      throw fail(ErrCode.INVALID_ARGUMENT, '请填写对端 ID');
    }
    if (this.cur !== null && this.cur.isActive()) {
      throw fail(ErrCode.SESSION_STATE, '已有进行中的会话，请先断开');
    }
    this.lastPeerId = target;
    this.lastOpts = opts;
    this.userClosing = false;
    await this.openAttempt(target, opts, 0);
  }

  /**
   * 发起一次连接尝试。
   *
   * 顺序不可调换：生成 sessionId → **先落痕** → 建连。
   * 详见文件头 ①。
   */
  private async openAttempt(peerId: string, opts: ConnectOptions, retryCount: number): Promise<void> {
    const sessionId: string = this.ids.sessionId();
    const now: number = this.clock.nowMs();

    const ctx: SessionContext = new SessionContext();
    ctx.sessionId = sessionId;
    ctx.peerId = peerId;
    ctx.state = SessionState.CONNECTING;
    ctx.phase = ConnectPhase.RESOLVING;
    ctx.startedAt = now;
    ctx.retryCount = retryCount;
    ctx.forceRelay = opts.forceRelay;
    ctx.directOnly = opts.directOnly;
    ctx.displayIndex = opts.displayIndex;
    ctx.quality = this.cfg.current().imageQuality;
    ctx.viewStyle = this.cfg.current().viewStyle;
    this.cur = ctx;

    // ★ 先写后连：落库失败也要继续连接，但必须留日志 ——
    //   因留痕写不进去而拒绝连接，会让"存储满"变成"远程不可用"，代价不对等。
    try {
      await this.audit.beginSession({
        sessionId: sessionId,
        controlledId: peerId,
        startedAt: now
      });
    } catch (e) {
      this.log.error(`会话留痕落库失败（继续连接）: ${toAppError(e).message}`, 'session');
    }

    this.emitState(ctx);

    try {
      const sid: string = await this.core.connect(peerId, opts);
      if (sid.length > 0 && sid !== ctx.sessionId) {
        // 核心返回了它自己的 sessionId。以核心为准：原键上已经写入的那条记录
        // 会随收尾一起失效（finishSession 按主键更新，找不到就插入），
        // 不会留下孤儿记录 —— 因为 beginSession 写的正是这个 ctx.sessionId。
        this.log.debug(`会话 ID 由核心确定为 ${sid}`, 'session');
        await this.rekeySession(ctx, sid);
      }
      // ★ 受理成功即开始拉状态。
      //   核心**不推**会话事件（NAPI 的 emit 只能由 JS 侧触发），不轮询的话
      //   ctx 会永远停在 CONNECTING —— 真机上就是"点了连接一直转圈，
      //   其实核心早就握手完成或早已被拒"。轮询必须在 rekey **之后**启动：
      //   否则拉的是旧 sessionId，核心一一都不命中，等于没轮询。
      this.startSessionPolling(ctx.sessionId);
    } catch (e) {
      this.clearSessionPolling();
      const err: AppError = toAppError(e, ErrCode.NETWORK);
      const msg: string = this.connectFailText(err);
      await this.finishCurrent(SessionResult.FAILURE, msg, LinkType.UNKNOWN, '', '');
      throw fail(ErrCode.NETWORK, `无法发起连接：${msg}`, err.detail, true);
    }
  }

  /**
   * 「核心拒收本次连接」→ 用户可读文案。
   *
   * 核心返回空 sessionId 时，真正的原因只在一个 token 里（`err.detail`）：
   * `invalid_argument`（参数写错）/ `session_server_unset`（没配服务器）/
   * `session_already_active`（上一次会话还没结束）。这三者用户要做的动作
   * **完全不同**（改输入 / 去配服务器 / 先断开），合并成"核心未能受理本次连接"
   * 等于把可自助排查的信息扔掉 —— 用户除了反复点重试没有别的选择。
   *
   * 与 `failTextOf`（轮询路径）的分工：那边拿的是会话槽里的 token，
   * 这边拿的是"核心压根没受理"时 `last_error` 里的 token。两条路径的 token 集合
   * 有交集（都走 `svcErrText` 翻译），但**来源不同**，不能互相替代：
   * 会话槽此时还没建立，`sessionState()` 拉不到任何东西。
   */
  private connectFailText(err: AppError): string {
    const tok: string = err.detail;
    this.log.warn(`核心拒收连接: ${err.message} token=${tok.length > 0 ? tok : '(空)'}`, 'session');
    if (tok.length === 0) {
      // 拿不到 token 时保持原文案 —— 不编一个"未知原因"出来（那是假信息）。
      return err.message;
    }
    const text: string = svcErrText(tok);
    // `svcErrText` 认识才翻译；不认识就原样返回 token（见 ServiceErr.ets 设计说明 ①）。
    return text === tok ? err.message : text;
  }

  /**
   * 核心确定了不同的 sessionId 时同步留痕主键。
   *
   * 0.4.65 改为**主键改写**（audit.renameSession → store.renameSessionKey）：
   * 同一条记录整体改挂核心的 session_id，audit_log 的关联列一并改写。
   * 旧实现（新键插入 + 旧键标 interrupted 终态）在核心**每次**都重指派 ID 的
   * 现实下让每次连接稳定产生两条记录（一条「会话 ID 由核心重新指派」的
   * unknown/interrupted + 一条真实）—— 最近连接列表与导出全成对噪音，
   * 即华为审核观察到的「记录重复」。改写方案行数不变、上报只走一条，
   * 且不触碰 FR-11-3 的禁删约束（记录仍在，只是键变了）。
   */
  private async rekeySession(ctx: SessionContext, newId: string): Promise<void> {
    const oldId: string = ctx.sessionId;
    ctx.sessionId = newId;
    try {
      await this.audit.renameSession(oldId, newId);
    } catch (e) {
      this.log.warn(`同步核心会话 ID 时留痕失败: ${toAppError(e).message}`, 'session');
    }
  }

  async disconnect(): Promise<void> {
    const ctx: SessionContext | null = this.cur;
    if (ctx === null) {
      return;
    }
    this.userClosing = true;
    this.clearRetryTimer();
    this.clearSessionPolling();
    const wasConnected: boolean = ctx.state === SessionState.CONNECTED;
    const sid: string = ctx.sessionId;
    try {
      await this.core.disconnect(sid);
    } catch (e) {
      this.log.warn(`通知核心断开失败: ${toAppError(e).message}`, 'session');
    }
    // 核心通常会再回一个 sessionEnd；finishCurrent 幂等，这里只是一条兜底路径
    await this.finishCurrent(wasConnected ? SessionResult.SUCCESS : SessionResult.FAILURE, '', ctx.linkType, '', '');
    // 用户主动断开 ⇒ `userClosing` 已置位、不会有重连 ⇒ `lastOpts` 里那份明文密码
    // 没有继续驻留内存的理由。先**就地清掉字段**（让那串字符尽快失去引用），再丢掉整个对象。
    // 注意：*重连*场景需要它，所以**不能**在会话结束的通用路径上清 —— 只在这里清。
    if (this.lastOpts !== null) {
      this.lastOpts.password = '';
    }
    this.lastOpts = null;
    this.lastPeerId = '';
    if (!wasConnected) {
      this.log.debug('未建立的连接被用户取消', 'session');
    }
  }

  async cancelConnect(): Promise<void> {
    await this.disconnect();
  }

  // ─────────────────────────────────────────────────────────
  // 输入回传（FR-03-5/6/7/11）
  // ─────────────────────────────────────────────────────────

  sendMouse(sessionId: string, mask: number, x: number, y: number, modifiers: number): void {
    if (!this.inputAllowed(sessionId)) {
      return;
    }
    this.core.sendMouse(sessionId, mask, x, y, modifiers);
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
    if (!this.inputAllowed(sessionId)) {
      return;
    }
    this.core.sendKey(sessionId, down, press, chr, unicode, modifiers, mode);
  }

  sendText(sessionId: string, text: string): void {
    if (!this.inputAllowed(sessionId)) {
      return;
    }
    this.core.sendText(sessionId, text);
  }

  sendControlKey(sessionId: string, name: string, down: boolean): void {
    if (!this.inputAllowed(sessionId)) {
      return;
    }
    this.core.sendControlKey(sessionId, name, down);
  }

  sendChar(sessionId: string, unicode: number): void {
    if (!this.inputAllowed(sessionId)) {
      return;
    }
    this.core.sendChar(sessionId, unicode);
  }

  sendCombo(sessionId: string, mods: string[], key: string): void {
    if (!this.inputAllowed(sessionId)) {
      return;
    }
    this.core.sendCombo(sessionId, mods, key);
  }

  sendWheel(sessionId: string, notches: number): void {
    if (!this.inputAllowed(sessionId)) {
      return;
    }
    this.core.sendWheel(sessionId, notches);
  }

  sendWheelXy(sessionId: string, notchesX: number, notchesY: number): void {
    if (!this.inputAllowed(sessionId)) {
      return;
    }
    this.core.sendWheelXy(sessionId, notchesX, notchesY);
  }

  /**
   * 连接时两步验证：提交验证码。
   *
   * ⚠️ 刻意**不走** `inputAllowed` 闸门：那个闸门要求会话已 CONNECTED，
   * 而 2FA 提交发生在 CONNECTED 之前（AWAITING_2FA）。闸门的对象是
   * "键鼠输入"，验证码是建立会话的一部分，走同一条门会被永远拦下。
   */
  send2fa(sessionId: string, code: string): void {
    const trimmed: string = code.trim();
    if (sessionId.length === 0 || trimmed.length === 0) {
      return;
    }
    this.core.send2fa(sessionId, trimmed);
  }

  async sendClipboard(sessionId: string, text: string): Promise<void> {
    if (!this.inputAllowed(sessionId)) {
      return;
    }
    if (text.length === 0) {
      return;
    }
    await this.core.sendClipboard(sessionId, text);
  }

  /**
   * 输入放行的唯一判据（文件头 ③）。
   *
   * 三道闸：会话 ID 匹配、会话已连上、以及 sessionId 非空。
   * 少任何一道，UI 手势的迟到派发都会变成"远端自己动了一下"，
   * 这在远程控制里是最容易被当成"被入侵"的现象。
   */
  private inputAllowed(sessionId: string): boolean {
    if (sessionId.length === 0) {
      return false;
    }
    const ctx: SessionContext | null = this.cur;
    if (ctx === null || ctx.sessionId !== sessionId) {
      return false;
    }
    if (ctx.state !== SessionState.CONNECTED) {
      return false;
    }
    return this.ready;
  }

  // ─────────────────────────────────────────────────────────
  // 会话内控制（FR-03-9/10）
  // ─────────────────────────────────────────────────────────

  async switchDisplay(index: number): Promise<void> {
    const ctx: SessionContext | null = this.cur;
    if (ctx === null || !this.ready) {
      return;
    }
    if (index < 0) {
      throw fail(ErrCode.INVALID_ARGUMENT, '显示器序号不合法');
    }
    await this.core.switchDisplay(ctx.sessionId, index);
    ctx.displayIndex = index;
    // 切显示器会改变远端分辨率基准，必须立刻同步，否则点击开始偏移
    this.syncRemoteSize(ctx);
    // 切显示器后解码器需要重新出关键帧，否则会长时间花屏
    try {
      await this.core.requestKeyframe(ctx.sessionId);
    } catch (e) {
      this.log.debug(`请求关键帧失败: ${toAppError(e).message}`, 'session');
    }
    this.emitState(ctx);
  }

  async setQuality(q: QualityLevel): Promise<void> {
    const ctx: SessionContext | null = this.cur;
    if (ctx === null) {
      // 无会话时也允许改设置：下次连接生效（设置项本身持久化在 IConfigService）
      await this.cfg.setImageQuality(q);
      return;
    }
    await this.core.setQuality(ctx.sessionId, q);
    ctx.quality = q;
    await this.cfg.setImageQuality(q);
    try {
      await this.core.requestKeyframe(ctx.sessionId);
    } catch (e) {
      this.log.debug(`画质切换后请求关键帧失败: ${toAppError(e).message}`, 'session');
    }
    this.emitState(ctx);
  }

  async setViewStyle(v: ViewStyle): Promise<void> {
    await this.core.setViewStyle(v);
    await this.cfg.setViewStyle(v);
    const ctx: SessionContext | null = this.cur;
    if (ctx !== null) {
      ctx.viewStyle = v;
      this.emitState(ctx);
    }
  }

  // ─────────────────────────────────────────────────────────
  // 渲染面
  // ─────────────────────────────────────────────────────────

  async bindSurface(surfaceId: string): Promise<void> {
    if (surfaceId.length === 0) {
      throw fail(ErrCode.INVALID_ARGUMENT, 'surfaceId 为空');
    }
    await this.core.bindSurface(surfaceId);
    this.log.info('视频渲染面已绑定', 'session');
  }

  async unbindSurface(): Promise<void> {
    try {
      await this.core.unbindSurface();
    } catch (e) {
      this.log.warn(`解绑渲染面失败: ${toAppError(e).message}`, 'session');
    }
  }

  // ── 视口（0.4.39 ROI 重光栅化）──────────────────────────────

  async setViewport(x: number, y: number, w: number, h: number): Promise<number> {
    try {
      return await this.core.setViewport(x, y, w, h);
    } catch (e) {
      // 视口是画质优化：失败只影响清晰度，不影响会话推进
      this.log.debug(`setViewport 失败: ${toAppError(e).message}`, 'session');
      return 0;
    }
  }

  async viewportApplied(): Promise<number> {
    try {
      return await this.core.viewportApplied();
    } catch (e) {
      return 0;
    }
  }

  async videoProbe(): Promise<string | null> {
    return this.core.videoProbe();
  }

  async requestKeyframe(): Promise<void> {
    const ctx: SessionContext | null = this.cur;
    if (ctx === null || !this.ready) {
      return;
    }
    try {
      await this.core.requestKeyframe(ctx.sessionId);
    } catch (e) {
      this.log.debug(`请求关键帧失败: ${toAppError(e).message}`, 'session');
    }
  }

  // ─────────────────────────────────────────────────────────
  // 核心回调 wiring
  // ─────────────────────────────────────────────────────────

  /**
   * 注册核心回调。
   *
   * 只注册一次（wired 标记）：重复注册会让同一个事件触发多次回调，
   * 表现为"状态跳两下""统计翻倍"。
   *
   * 注意：这里注册的是**核心级**回调，与会话级 observe 是两回事。
   * 页面 subscribe/unsubscribe 的是 ISessionObserver，不影响这里。
   */
  private wireCore(): void {
    if (this.wired) {
      return;
    }
    this.wired = true;

    this.core.onSvcStatus((s: CoreSvcStatus): void => {
      this.pushStatus({
        state: s.state,
        lastRegAt: s.lastRegAt,
        err: s.err,
        myId: s.myId
      });
    });

    this.core.onConnState((cs: CoreConnState): void => {
      this.applyConnState(cs);
    });

    this.core.onPeerInfo((p: CorePeerInfo): void => {
      this.applyPeerInfo(p);
    });

    this.core.onSessionEnd((e: CoreSessionEnd): void => {
      this.onCoreSessionEnd(e);
    });

    this.core.onError((e: CoreError): void => {
      this.log.error(`核心错误 [${e.code}] ${e.message}`, 'session');
      const ctx: SessionContext | null = this.cur;
      if (ctx !== null) {
        ctx.lastError = e.message;
        this.emitState(ctx);
      }
      this.emitError(e.message.length > 0 ? e.message : '远程控制核心报告了一个错误');
    });

    this.core.onAuthResult((sessionId: string, ok: boolean, reason: string): void => {
      if (!this.isCurrent(sessionId)) {
        return;
      }
      const ctx: SessionContext | null = this.cur;
      if (ctx === null) {
        return;
      }
      if (ok) {
        ctx.state = SessionState.CONNECTED;
        ctx.phase = ConnectPhase.STREAMING;
        ctx.connectedAt = this.clock.nowMs();
      } else {
        ctx.lastError = reason.length > 0 ? reason : failCategoryText(FailCategory.AUTH_FAILED);
      }
      this.emitState(ctx);
    });

    // 视频帧观测已下沉到 Rust 解码泵（0.4.18 泵 5s 心跳：收/送/渲/队列/丢）。
    // 此前的 onVideoFrame 订阅是**死契约**——核心从未 emit CoreEvent.VIDEO_FRAME
    // （全源码 grep 仅 ffi.rs proto Union 引用），framesDecoded/fps 恒 0，
    // 0.4.20 连同依赖它的 [hb] 心跳一并删除。

    this.core.onCursor((sessionId: string, x: number, y: number, visible: boolean): void => {
      if (!this.isCurrent(sessionId)) {
        return;
      }
      if (!this.cfg.current().showRemoteCursor) {
        return;
      }
      // 光标坐标仅供 UI 叠加图层使用，不改变输入坐标基准
      this.emitCursor(x, y, visible);
    });

    this.core.onClipboard((sessionId: string, text: string): void => {
      if (!this.isCurrent(sessionId)) {
        return;
      }
      this.emitClipboard(text);
    });

    this.core.onSessionStart((s: CoreSessionStart): void => {
      if (!this.isCurrent(s.sessionId)) {
        return;
      }
      const ctx: SessionContext | null = this.cur;
      if (ctx === null) {
        return;
      }
      if (s.peerId.length > 0) {
        ctx.peerId = s.peerId;
      }
      if (s.startedAt > 0) {
        ctx.startedAt = s.startedAt;
      }
      ctx.state = SessionState.AUTHENTICATING;
      ctx.phase = ConnectPhase.AUTH;
      this.emitState(ctx);
    });
  }

  private applyConnState(cs: CoreConnState): void {
    if (!this.isCurrent(cs.sessionId)) {
      // 迟到的旧会话状态：直接丢弃，绝不能让它改写当前会话（文件头 ②）
      return;
    }
    const ctx: SessionContext | null = this.cur;
    if (ctx === null) {
      return;
    }
    if (cs.localIp.length > 0) {
      ctx.localIpRaw = cs.localIp;
    }
    if (cs.remoteIp.length > 0) {
      ctx.remoteIpRaw = cs.remoteIp;
    }
    // 链路类型以核心给的字段为准；未知时才从状态串里猜
    if (cs.linkType !== LinkType.UNKNOWN) {
      ctx.linkType = cs.linkType;
      ctx.phase = cs.linkType === LinkType.RELAY ? ConnectPhase.RELAYING : ConnectPhase.PUNCHING;
    }

    // 状态串按关键字宽松识别：核心的具体字符串集合可能随版本变化，
    // 认不出来就忽略（保持原状态），好过猜错把 CONNECTED 降级成 CONNECTING。
    const s: string = cs.state.toLowerCase();
    if (s.indexOf('auth') >= 0) {
      ctx.state = SessionState.AUTHENTICATING;
      ctx.phase = ConnectPhase.AUTH;
    } else if (s.indexOf('relay') >= 0) {
      ctx.phase = ConnectPhase.RELAYING;
      ctx.state = SessionState.CONNECTING;
    } else if (s.indexOf('direct') >= 0) {
      ctx.phase = ConnectPhase.PUNCHING;
      ctx.state = SessionState.CONNECTING;
    } else if (s.indexOf('connect') >= 0) {
      if (ctx.state !== SessionState.CONNECTED) {
        ctx.state = ctx.retryCount > 0 ? SessionState.RECONNECTING : SessionState.CONNECTING;
      }
    } else if (s.indexOf('fail') >= 0 || s.indexOf('error') >= 0) {
      ctx.lastError = 'core reported failure';
    }
    this.emitState(ctx);
  }

  private applyPeerInfo(p: CorePeerInfo): void {
    if (!this.isCurrent(p.sessionId)) {
      return;
    }
    const ctx: SessionContext | null = this.cur;
    if (ctx === null) {
      return;
    }
    const info: PeerInfo = {
      username: p.username,
      hostname: p.hostname,
      platform: p.platform,
      displays: p.displays,
      currentDisplay: p.currentDisplay,
      version: p.version,
      encoding: p.encoding,
      sasEnabled: false,
      features: []
    };
    ctx.peerInfo = info;
    if (p.currentDisplay >= 0) {
      ctx.displayIndex = p.currentDisplay;
    }
    this.syncRemoteSize(ctx);
    this.emitState(ctx);
  }

  /**
   * 同步输入坐标基准。
   *
   * 这是"点击位置偏移"缺陷的唯一防线：remoteWidth/remoteHeight 一旦与实际
   * 解码画面不一致，所有点击都会按错误比例换算。故每次显示器切换、
   * PeerInfo 回包、分辨率变化都必须走这里。
   */
  private syncRemoteSize(ctx: SessionContext): void {
    const info: PeerInfo | null = ctx.peerInfo;
    if (info === null) {
      return;
    }
    const idx: number = ctx.displayIndex >= 0 && ctx.displayIndex < info.displays.length
      ? ctx.displayIndex
      : 0;
    if (info.displays.length === 0) {
      return;
    }
    const d = info.displays[idx];
    if (d.width > 0 && d.height > 0) {
      ctx.remoteWidth = d.width;
      ctx.remoteHeight = d.height;
    }
  }

  private onCoreSessionEnd(e: CoreSessionEnd): void {
    if (!this.isCurrent(e.sessionId)) {
      // 旧会话的结束事件：不能触发当前会话收尾（否则会把新会话误判为已结束）
      return;
    }
    const ctx: SessionContext | null = this.cur;
    if (ctx === null) {
      return;
    }
    this.log.info(`会话结束: result=${e.result} reason=${e.failReason}`, 'session');
    if (ctx.peerInfo === null) {
      this.log.debug('会话结束时未收到对端信息，留痕中的 controlled_* 将为空（不得伪造）', 'session');
    }
    // 不 await：回调里不应阻塞核心的事件线程；finishCurrent 内部自会处理失败
    this.finishCurrent(
      e.result,
      e.failReason,
      e.linkType !== LinkType.UNKNOWN ? e.linkType : ctx.linkType,
      e.localIp.length > 0 ? e.localIp : ctx.localIpRaw,
      e.remoteIp.length > 0 ? e.remoteIp : ctx.remoteIpRaw
    ).catch((err: Object): void => {
      this.log.error(`会话收尾失败: ${toAppError(err).message}`, 'session');
    });
  }

  // ─────────────────────────────────────────────────────────
  // 会话状态拉取（核心不推事件）
  // ─────────────────────────────────────────────────────────

  /**
   * 启动会话状态轮询。
   *
   * 为什么非要有它：核心**不推**会话事件。NAPI 导出的 `emit` 是给 JS 侧调用的
   * （`{"emit", nullptr, JsEmit, ...}`），核心自身没有推送通道 —— 与注册状态同一个根因
   * （见 CoreBridgeImpl.startSvcPolling）。不轮询的后果是具体的：实测核心已经打出
   * 「打洞成功 → 直连成功 → 握手完成，链路已加密」，ArkTS 侧却一个回调都收不到，
   * 界面永远停在"连接中"，最后只能靠用户手动取消。
   *
   * 只轮询"当前会话"：不参数化多会话，因为 ctx 一换 pollSessionOnce 自己就会停。
   */
  private startSessionPolling(sessionId: string): void {
    this.clearSessionPolling();
    this.lastSessFingerprint = '';
    this.sessPollTimer = setInterval((): void => {
      this.pollSessionOnce(sessionId);
    }, SESSION_POLL_MS);
    // 远端声音与会话同生命周期（0.4.35）：开关跟随用户偏好，格式到货后泵自动就绪
    this.startAudioForSession(sessionId);
    // 麦克风（0.4.37）：断开重连后按偏好恢复（核心 mic_reset 已复位 format 标记，
    // 新会话首帧会重新前置 AudioFormat，服务端播放线程会重建）
    if (this.micOnPref) {
      this.startMicForSession(sessionId);
    }
    // 帧级画面观测不在这里做：0.4.17 的 [hb] 心跳依赖 framesDecoded，而其唯一
    // 驱动源 onVideoFrame 是死契约（核心从未 emit），delta 恒 0 测不了任何东西；
    // 0.4.18 已把心跳下沉到 Rust 解码泵循环（真数据源），ArkTS 侧冗余心跳删除。
  }

  private clearSessionPolling(): void {
    if (this.sessPollTimer >= 0) {
      clearInterval(this.sessPollTimer);
      this.sessPollTimer = -1;
    }
  }

  // ─────────────────────────────────────────────────────────
  // 远端声音（0.4.35 单向听声）
  // ─────────────────────────────────────────────────────────

  /** 会话建立时调用：按用户偏好开/关声音（关 = 只同步开关，不起泵） */
  private startAudioForSession(sessionId: string): void {
    this.audioFmtKnown = false;
    this.core.setAudioEnabled(sessionId, this.audioOnPref).catch((e: Object): void => {
      this.log.warn(`同步音频开关失败: ${toAppError(e).message}`, 'session');
    });
    if (this.audioOnPref) {
      this.startAudioPump();
    }
  }

  private startAudioPump(): void {
    this.clearAudioPump();
    this.audioTimer = setInterval((): void => {
      void this.audioTick();
    }, AUDIO_POLL_MS);
  }

  private clearAudioPump(): void {
    if (this.audioTimer >= 0) {
      clearInterval(this.audioTimer);
      this.audioTimer = -1;
    }
  }

  /** 停泵并复位格式确认（下次开启重新走 audioInfo 就绪流程） */
  private stopAudioPump(): void {
    this.clearAudioPump();
    this.audioFmtKnown = false;
  }

  /** 泵一跳：格式未知先问核心；就绪后直接取样本写渲染器 */
  private async audioTick(): Promise<void> {
    if (!this.audioFmtKnown) {
      const raw = await this.core.audioInfo();
      if (raw === null) {
        return;
      }
      try {
        const j = JSON.parse(raw) as AudioInfoJson;
        const sr: number = Number(j.sampleRate ?? 0);
        const ch: number = Number(j.channels ?? 0);
        if (sr > 0 && ch > 0) {
          await this.audio.ensureStarted(sr, ch, (out: Float32Array): number => {
            return this.core.audioPop(out, out.length);
          });
          await this.audio.setVolume(this.audioVolPref);
          this.audioFmtKnown = true;
          this.log.info(`远端声音通道就绪 ${sr}x${ch}`, 'session');
        }
      } catch (e) {
        this.log.warn(`音频初始化失败: ${toAppError(e).message}`, 'session');
      }
      return;
    }
    await this.audio.pump();
  }

  async setAudioEnabled(on: boolean): Promise<void> {
    this.audioOnPref = on;
    const ctx: SessionContext | null = this.cur;
    if (ctx === null) {
      return;
    }
    try {
      await this.core.setAudioEnabled(ctx.sessionId, on);
    } catch (e) {
      this.log.warn(`切换远端声音失败: ${toAppError(e).message}`, 'session');
      return;
    }
    if (on) {
      this.audioFmtKnown = false;
      this.startAudioPump();
    } else {
      this.stopAudioPump();
    }
  }

  async setAudioVolume(v: number): Promise<void> {
    this.audioVolPref = Math.min(1.0, Math.max(0.0, v));
    await this.audio.setVolume(this.audioVolPref);
  }

  audioOn(): boolean {
    return this.audioOnPref;
  }

  audioLevel(): number {
    return this.audioVolPref;
  }

  // ─────────────────────────────────────────────────────────
  // 麦克风（0.4.37 双向语音：手机麦克风 → 电脑喇叭）
  // ─────────────────────────────────────────────────────────

  /** 会话建立且用户偏好为开时调用：起采集器 + 采集泵。失败只记日志（偏好保留） */
  private async startMicForSession(sessionId: string): Promise<void> {
    try {
      await this.core.setMicEnabled(sessionId, true);
    } catch (e) {
      this.log.warn(`核心侧开启麦克风失败: ${toAppError(e).message}`, 'session');
      return;
    }
    try {
      await this.mic.ensureStarted((samples: Float32Array): number => {
        return this.core.micPush(samples, samples.length);
      });
    } catch (e) {
      this.log.warn(`麦克风采集器启动失败: ${toAppError(e).message}`, 'session');
      return;
    }
    this.startMicPump();
    this.log.info('麦克风通道就绪（48kHz 单声道 → 对端播放）', 'session');
  }

  private startMicPump(): void {
    this.clearMicPump();
    this.micTimer = setInterval((): void => {
      void this.mic.pump();
    }, MIC_POLL_MS);
  }

  private clearMicPump(): void {
    if (this.micTimer >= 0) {
      clearInterval(this.micTimer);
      this.micTimer = -1;
    }
  }

  /** 停采集泵 + 停采集器 + 关核心开关（幂等）。关麦克风/断会话统一走这里 */
  private async stopMic(): Promise<void> {
    this.clearMicPump();
    try {
      await this.mic.stop();
    } catch (e) {
      this.log.warn(`麦克风采集器停止失败: ${toAppError(e).message}`, 'session');
    }
    const ctx: SessionContext | null = this.cur;
    if (ctx !== null) {
      try {
        await this.core.setMicEnabled(ctx.sessionId, false);
      } catch (e) {
        // 会话可能已收尾（无会话可关）：静默
      }
    }
  }

  async setMicEnabled(on: boolean): Promise<void> {
    this.micOnPref = on;
    if (on) {
      const ctx: SessionContext | null = this.cur;
      if (ctx === null) {
        return;
      }
      await this.startMicForSession(ctx.sessionId);
    } else {
      await this.stopMic();
    }
  }

  micOn(): boolean {
    return this.micOnPref;
  }


  /**
   * 拉一次状态并派发。
   *
   * 三层守卫，缺任何一条都会产生难以复现的错乱：
   *   ① 会话已被换掉或已收尾 → **主动停轮询**。少了这条，定时器会一直跑到
   *      应用退出（每个已结束的会话漏一个 interval，且它还会继续拉旧 sessionId）；
   *   ② 核心这次没给状态（null）→ 保持现状。收尾瞬间必然出现，判成失败会
   *      在会话正常结束后再补一条假的失败记录；
   *   ③ 指纹没变 → 不重复派发。300ms 一次，不去重等于每秒让 UI 重绘三次。
   */
  private pollSessionOnce(sessionId: string): void {
    const ctx: SessionContext | null = this.cur;
    if (ctx === null || ctx.sessionId !== sessionId) {
      this.clearSessionPolling();
      return;
    }
    let st: CoreSessionState | null = null;
    try {
      st = this.core.sessionState(sessionId);
    } catch (e) {
      // 拉取本身失败（核心正在被关停等）不该打断会话，静默跳过这一轮
      return;
    }
    if (st === null) {
      return;
    }
    const fp: string =
      `${st.state}|${st.linkType}|${st.failToken}|${st.twoFaWrong}|${st.remoteIp}|${st.peerHostname}|${st.peerCurrentDisplay}`;
    if (fp === this.lastSessFingerprint) {
      return;
    }
    this.lastSessFingerprint = fp;
    this.applyCoreSessionState(ctx, st);
  }

  /**
   * 把核心状态快照落到 ctx 上。
   *
   * 与 applyConnState 的分工：那个处理"核心推来的连接状态事件"（当前核心不会推，
   * 属预留通道）；这里处理"轮询拉到的快照"。两条路都只写 ctx，
   * **都不直接写留痕** —— 收尾仍然只走 finishCurrent 一个出口（文件头 ⑤）。
   */
  private applyCoreSessionState(ctx: SessionContext, st: CoreSessionState): void {
    if (st.linkType !== LinkType.UNKNOWN) {
      ctx.linkType = st.linkType;
    }
    if (st.localIp.length > 0) {
      ctx.localIpRaw = st.localIp;
    }
    if (st.remoteIp.length > 0) {
      ctx.remoteIpRaw = st.remoteIp;
    }
    // 只同步"当前是第几台显示器"，**绝不用数量去造 DisplayInfo**：
    // 核心目前只上报数量，没有宽高；造出来的尺寸会让所有点击按错误比例换算
    // （比"不知道尺寸"严重得多）。几何要等 M4-D 的画面协商。
    if (st.peerCurrentDisplay >= 0) {
      ctx.displayIndex = st.peerCurrentDisplay;
    }

    switch (st.state) {
      case CoreSessionStage.IDLE:
        // 核心尚未开始这个会话。理论上到不了（`rdlink_connect` 建档时就是 CONNECTING），
        // 所以既不改状态也不告警 —— 按"没拿到"处理，与守卫 ② 一致。
        return;

      case CoreSessionStage.CONNECTING:
        // 重连期间保持 RECONNECTING：否则界面上"重连中"会跳回"连接中"
        if (ctx.state !== SessionState.CONNECTED) {
          ctx.state = ctx.retryCount > 0 ? SessionState.RECONNECTING : SessionState.CONNECTING;
        }
        ctx.phase = st.linkType === LinkType.RELAY ? ConnectPhase.RELAYING : ConnectPhase.PUNCHING;
        break;

      case CoreSessionStage.HANDSHAKING:
        ctx.state = SessionState.AUTHENTICATING;
        ctx.phase = ConnectPhase.AUTH;
        break;

      case CoreSessionStage.AWAITING_2FA:
        // 密码已通过对端验证，等连接验证码。保持"鉴权中"的业务状态，
        // awaiting2fa/twoFaWrong 是 UI 弹验证码框与错误提示的唯一判据。
        ctx.state = SessionState.AUTHENTICATING;
        ctx.phase = ConnectPhase.AUTH;
        ctx.awaiting2fa = true;
        ctx.twoFaWrong = st.twoFaWrong;
        break;

      case CoreSessionStage.CONNECTED:
        // 先置状态再填对端信息：applyPeerInfo 内部会 emitState 一次，
        // 反过来的话那一次会把"已连上"的对端信息配着"AUTHENTICATING"状态推给 UI。
        ctx.state = SessionState.CONNECTED;
        ctx.phase = ConnectPhase.STREAMING;
        // 连上了就关闭等码状态（UI 据此收起验证码框）；不回落，输了错的码
        // 也不会在连上后再误报一次"验证码错误"。
        ctx.awaiting2fa = false;
        ctx.twoFaWrong = false;
        if (ctx.connectedAt === 0) {
          // 优先用核心记录的时刻（那才是"对端确认登录"的瞬间）
          ctx.connectedAt = st.connectedAtMs > 0 ? st.connectedAtMs : this.clock.nowMs();
          // ★ 登录后立刻下发初始画质 —— 官方客户端登录后 send_options 的等价物。
          //   不发的话，设置页选的档位只有在"会话中手动切换"后才生效，
          //   每次连接都从对端默认档开始。只在首帧 CONNECTED 快照发一次
          //   （这个 if 就是天然的每连接生命周期一次守卫；重连会新建 ctx）。
          //   失败只留日志：画质不合预期远好过因此报"连接失败"。
          this.core.setQuality(ctx.sessionId, ctx.quality).catch((e: Object): void => {
            this.log.debug(`下发初始画质失败: ${toAppError(e).message}`, 'session');
          });
        }
        this.applyPeerFromSnapshot(ctx, st);
        break;

      case CoreSessionStage.FAILED: {
        const why: string = this.failTextOf(st);
        ctx.lastError = why;
        ctx.awaiting2fa = false;
        ctx.twoFaWrong = false;
        this.clearSessionPolling();
        // 不 await：轮询回调不应被留痕 IO 阻塞（下一次 tick 会与它抢同一把上下文）。
        // finishCurrent 内部自会处理失败，且它是幂等的。
        this.finishCurrent(
          SessionResult.FAILURE,
          why,
          st.linkType !== LinkType.UNKNOWN ? st.linkType : ctx.linkType,
          ctx.localIpRaw,
          ctx.remoteIpRaw
        ).catch((err: Object): void => {
          this.log.error(`会话收尾失败: ${toAppError(err).message}`, 'session');
        });
        return;
      }

      case CoreSessionStage.CLOSED: {
        // 对端主动断开（或核心任务自行退出）时唯一能观察到的地方。
        // 不处理的话界面会永远停在 CONNECTED —— 因为核心不会再推 sessionEnd。
        ctx.awaiting2fa = false;
        ctx.twoFaWrong = false;
        if (this.userClosing) {
          // 用户主动断开：finishCurrent 已在 disconnect() 里跑过，且幂等
          this.clearSessionPolling();
          return;
        }
        this.clearSessionPolling();
        this.finishCurrent(
          SessionResult.INTERRUPTED,
          this.interruptedTextOf(st),
          st.linkType !== LinkType.UNKNOWN ? st.linkType : ctx.linkType,
          ctx.localIpRaw,
          ctx.remoteIpRaw
        ).catch((err: Object): void => {
          this.log.error(`会话收尾失败: ${toAppError(err).message}`, 'session');
        });
        return;
      }

      default:
        // 未知阶段（核心加了新状态而这里没跟上）：**保持现状**，不猜。
        // 猜错会把 CONNECTED 降级成 CONNECTING，用户看到画面却显示"连接中"。
        this.log.warn(`收到未识别的会话阶段 ${st.state}，已忽略`, 'session');
        return;
    }

    this.emitState(ctx);
  }

  /**
   * 用状态快照里的对端信息填充 ctx.peerInfo。
   *
   * 元数据（用户名/主机名/平台/版本/编码）+ 当前显示器几何（M4-D 起核心快照
   * 已带 peerDisplayW/H，来自登录 peer_info.displays）。几何是输入坐标换算的
   * 唯一基准——没有它所有鼠标事件都会落到远端 (0,0)（真机实证 2026-09-25）。
   * 只有元数据一条都没有时不覆盖：宁可为 null，也不能把真实信息冲掉。
   */
  private applyPeerFromSnapshot(ctx: SessionContext, st: CoreSessionState): void {
    const hasAny: boolean = st.peerUsername.length > 0 || st.peerHostname.length > 0
      || st.peerPlatform.length > 0 || st.peerEncoding.length > 0;
    const hasGeom: boolean = st.peerDisplayW > 0 && st.peerDisplayH > 0;
    if (!hasAny && !hasGeom) {
      return;
    }
    const p: CorePeerInfo = {
      sessionId: st.sessionId,
      peerId: st.peerId.length > 0 ? st.peerId : ctx.peerId,
      username: st.peerUsername,
      hostname: st.peerHostname,
      platform: st.peerPlatform,
      version: st.peerVersion,
      encoding: st.peerEncoding,
      displays: hasGeom
        ? [{ x: 0, y: 0, width: st.peerDisplayW, height: st.peerDisplayH, name: '', primary: true } as DisplayInfo]
        : (ctx.peerInfo !== null ? ctx.peerInfo.displays : []),
      currentDisplay: st.peerCurrentDisplay
    };
    this.applyPeerInfo(p);
  }

  /**
   * 失败 token → 用户可读文案。
   *
   * 复用 ServiceErr 的翻译表（它已被 logic-test 逐条断言覆盖），
   * token 未收录时它本来就会原样返回 —— 那时再退到核心给的 detail，
   * 至少比一句英文 token 更有信息量。原始 token 一律进日志备查。
   */
  private failTextOf(st: CoreSessionState): string {
    const tok: string = st.failToken;
    this.log.warn(`会话失败: token=${tok.length > 0 ? tok : '(空)'} detail=${st.failReason}`, 'session');
    if (tok.length === 0) {
      // 兜底**不能**用 NETWORK：核心在 FAILED 路径上必定写 token
      // （`ffi.rs` 失败分支 `slot.fail_token = e.token`），走到这里说明是
      // "核心失败了但没给原因" —— 那是核心错误，不是网络问题。
      return st.failReason.length > 0 ? st.failReason : failCategoryText(FailCategory.CORE_ERROR);
    }
    const text: string = svcErrText(tok);
    if (text !== tok) {
      return text;
    }
    return st.failReason.length > 0 ? st.failReason : tok;
  }

  /**
   * `CLOSED`（非用户主动断开）的原因文案。
   *
   * ⚠️ 这里**曾经写死 `failCategoryText(FailCategory.NETWORK)`**，那是个假信号：
   *    核心走到 CLOSED 只有两条路径 —— `对端关闭会话（TCP EOF）` 与
   *    `会话读取失败`（`hold_session` 里 `Ok(None)` / `Ok(Some(Err))`），
   *    而 `mark_session_closed()` **只置状态、不写 `fail_token`**。
   *    于是"对端自己把会话关了"被显示成「网络不可达」，把人引去查网络 ——
   *    本轮真机上就**真实误导过一次**（见 PITFALLS 61）。
   *
   * ✅ 正确顺序：
   *    ① 核心写过 token/reason（例如先 FAILED 再 CLOSED 的迟到路径）→ 用真的；
   *    ② 拿不到 → 用**中性**描述（`SESSION_CLOSED` = 「会话已断开」）。
   *    宁可信息少，也不能编一条**指向相反方向**的原因。
   */
  private interruptedTextOf(st: CoreSessionState): string {
    if (st.failToken.length > 0) {
      return this.failTextOf(st);
    }
    if (st.failReason.length > 0) {
      return st.failReason;
    }
    this.log.warn('会话被断开，但核心未给出 fail_token（EOF 与读失败在 FFI 层面不可分辨）', 'session');
    return failCategoryText(FailCategory.SESSION_CLOSED);
  }

  // ─────────────────────────────────────────────────────────
  // 收尾（唯一出口，幂等）
  // ─────────────────────────────────────────────────────────

  private async finishCurrent(
    result: SessionResult,
    failReason: string,
    linkType: LinkType,
    localIp: string,
    remoteIp: string
  ): Promise<void> {
    const ctx: SessionContext | null = this.cur;
    if (ctx === null) {
      return;
    }
    // 声音通道必须先于一切收尾路径停掉（幂等）—— 积压的 PCM 不能流给下一条会话
    this.stopAudioPump();
    // 麦克风同步收尾（0.4.37）：停采集泵与采集器；核心 mic_reset 在会话任务退出时兜底
    void this.stopMic();
    if (ctx.sessionId === this.finishedId) {
      // 已收尾：直接返回。这条 guard 就是文件头 ⑤ 说的"第二次不得覆盖第一次"
      return;
    }
    this.finishedId = ctx.sessionId;
    this.clearRetryTimer();
    // 收尾即停轮询：否则定时器会继续拉一个已经结束的会话（核心对它只回空串），
    // 白耗一次 NAPI 调用 + JSON.parse，且每个会话漏一个 interval。
    this.clearSessionPolling();

    const info: PeerInfo | null = ctx.peerInfo;
    const ev: CoreSessionEndEvent = {
      sessionId: ctx.sessionId,
      linkType: linkType,
      result: result,
      failReason: failReason,
      // 未拿到 PeerInfo 时一律空串，绝不用 peerId 冒充（FR-11-2 不得伪造）
      controlledId: info === null ? '' : ctx.peerId,
      controlledPlatform: info === null ? '' : info.platform,
      controlledHostname: info === null ? '' : info.hostname,
      localIp: localIp.length > 0 ? localIp : ctx.localIpRaw,
      remoteIp: remoteIp.length > 0 ? remoteIp : ctx.remoteIpRaw
    };

    ctx.state = SessionState.CLOSED;
    this.emitState(ctx);

    try {
      await this.audit.finishSession(ev);
    } catch (e) {
      this.log.error(`会话留痕收尾失败: ${toAppError(e).message}`, 'session');
    }
    this.emitEnded(ev);

    const shouldRetry: boolean = this.shouldReconnect(result, ctx.retryCount);
    const retryCount: number = ctx.retryCount;
    this.cur = null;

    if (shouldRetry) {
      this.scheduleReconnect(retryCount + 1);
    }
  }

  /**
   * 是否值得自动重连。
   *
   * 只在"非用户主动断开 + 中断（而非明确失败）+ 还有重试额度 + 有连接目标"时重连。
   *
   * 明确失败（FAILURE）不重连：失败通常带确定原因（ID 不存在、鉴权失败、Key 不匹配），
   * 重试只会让用户看到一串无意义的失败记录。
   */
  private shouldReconnect(result: SessionResult, retryCount: number): boolean {
    if (this.userClosing) {
      return false;
    }
    if (this.lastPeerId.length === 0 || this.lastOpts === null) {
      return false;
    }
    if (result !== SessionResult.INTERRUPTED) {
      return false;
    }
    return retryCount < RECONNECT_BACKOFF_MS.length;
  }

  private scheduleReconnect(nextRetry: number): void {
    const idx: number = nextRetry - 1;
    const delay: number = idx >= 0 && idx < RECONNECT_BACKOFF_MS.length
      ? RECONNECT_BACKOFF_MS[idx]
      : RECONNECT_BACKOFF_MS[RECONNECT_BACKOFF_MS.length - 1];
    this.clearRetryTimer();
    this.log.info(`将在 ${delay}ms 后尝试第 ${nextRetry} 次重连`, 'session');
    this.retryTimer = setTimeout(() => {
      this.retryTimer = -1;
      if (this.userClosing || this.ready === false) {
        return;
      }
      const peerId: string = this.lastPeerId;
      const opts: ConnectOptions | null = this.lastOpts;
      if (opts === null) {
        return;
      }
      this.openAttempt(peerId, opts, nextRetry).catch((e: Object): void => {
        this.log.error(`重连失败: ${toAppError(e).message}`, 'session');
      });
    }, delay);
  }

  private clearRetryTimer(): void {
    if (this.retryTimer >= 0) {
      clearTimeout(this.retryTimer);
      this.retryTimer = -1;
    }
  }

  // ─────────────────────────────────────────────────────────
  // 事件派发
  // ─────────────────────────────────────────────────────────

  private isCurrent(sessionId: string): boolean {
    return this.cur !== null && this.cur.sessionId === sessionId;
  }

  private pushStatus(s: SvcStatus): void {
    this.svc = s;
    for (let i = 0; i < this.statusCbs.length; i++) {
      try {
        this.statusCbs[i](s);
      } catch (e) {
        this.log.warn(`状态回调异常: ${toAppError(e).message}`, 'session');
      }
    }
  }

  private emitState(ctx: SessionContext): void {
    for (let i = 0; i < this.observers.length; i++) {
      try {
        this.observers[i].onState(ctx);
      } catch (e) {
        this.log.warn(`观察者 onState 异常: ${toAppError(e).message}`, 'session');
      }
    }
  }

  private emitEnded(ev: CoreSessionEndEvent): void {
    for (let i = 0; i < this.observers.length; i++) {
      try {
        this.observers[i].onEnded(ev);
      } catch (e) {
        this.log.warn(`观察者 onEnded 异常: ${toAppError(e).message}`, 'session');
      }
    }
  }

  private emitError(message: string): void {
    for (let i = 0; i < this.observers.length; i++) {
      try {
        this.observers[i].onError(message);
      } catch (e) {
        this.log.warn(`观察者 onError 异常: ${toAppError(e).message}`, 'session');
      }
    }
  }

  /**
   * 远端光标。
   *
   * 为什么不把它派发给 UI 去画：远端光标由解码器直接合成进视频帧
   * （`showRemoteCursor` 打开时核心就是这么做的），ArkTS 侧再画一层会出现
   * "两个光标"且必然与画面不同步。这里只在**可见性发生变化**时打一条日志 ——
   * 光标回调频率与鼠标移动频率同级，逐条打日志会瞬间淹没日志文件。
   */
  private emitCursor(x: number, y: number, visible: boolean): void {
    if (visible !== this.lastCursorVisible) {
      this.lastCursorVisible = visible;
      this.log.debug(`远端光标可见性变化: visible=${visible}`, 'session');
    }
    if (x < 0 || y < 0) {
      this.log.debug('收到负坐标光标事件，已忽略', 'session');
    }
  }

  /** 远端剪贴板内容由 UI 决定如何处理（默认不自动写本机剪贴板） */
  private emitClipboard(text: string): void {
    this.log.debug(`收到远端剪贴板内容（${text.length} 字符）`, 'session');
  }

  // ─────────────────────────────────────────────────────────
  // 统计
  // ─────────────────────────────────────────────────────────

  // 帧脉冲统计（onFrameTick/fps/framesDecoded）已随 0.4.20 删除：
  // 唯一驱动源 onVideoFrame 是死契约（核心从未 emit CoreEvent.VIDEO_FRAME），
  // 帧级观测由 Rust 解码泵 5s 心跳承载（decoder.rs pump 循环）。
  // bitrateKbps / rttMs / lossPercent 仍恒为 0 —— 核心的 NAPI 契约
  // （ICoreBridge）尚未暴露这三项。它们属 NFR 观测项，留到 M4 随核心扩展补齐。
  // 故意不"估算"：伪造的网络指标比没有指标更糟，会让排查走错方向。

  private emitStateThrottled(ctx: SessionContext): void {
    const now: number = this.clock.nowMs();
    if (now - this.lastStatsEmitMs < STATS_EMIT_MS) {
      return;
    }
    this.lastStatsEmitMs = now;
    this.emitState(ctx);
  }

  private sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void): void => {
      setTimeout(resolve, ms);
    });
  }
}
