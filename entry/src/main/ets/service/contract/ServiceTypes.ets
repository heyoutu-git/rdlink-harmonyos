/**
 * 服务层公共类型（contract 层）。
 *
 * 约束（PRD §5.3 SL-2）：本目录下的文件**不得** import 任何 `impl/`，
 * 也不得暴露原生 NAPI 细节 —— 接口必须可被 Mock 整体替换。
 */

import { ExportFormat, LinkType, QualityLevel, RegisterState, SessionResult, ViewStyle } from '../../model/Enums';
import { AuditLogEntry, LoginRecord, OutboxItem, Peer, ServerProfile, SessionRecord } from '../../model/Records';

// ─────────────────────────────────────────────────────────────
// 分页与检索
// ─────────────────────────────────────────────────────────────

export interface PageQuery {
  limit: number;
  offset: number;
}

export function defaultPageQuery(): PageQuery {
  return { limit: 50, offset: 0 };
}

/** 会话留痕检索条件（对应服务端 GET /api/v1/sessions 的查询参数） */
export interface SessionQuery extends PageQuery {
  accountId: string;
  controllerId: string;
  controlledId: string;
  /** 起始时间下界（含） */
  fromMs: number;
  /** 结束时间上界（含） */
  toMs: number;
  /** -1 表示不限 */
  linkType: number;
  /** -1 表示不限 */
  result: number;
  /** 仅看未上报的 */
  onlyUnreported: boolean;
}

export function defaultSessionQuery(): SessionQuery {
  return {
    limit: 50,
    offset: 0,
    accountId: '',
    controllerId: '',
    controlledId: '',
    fromMs: 0,
    toMs: 0,
    linkType: -1,
    result: -1,
    onlyUnreported: false
  };
}

/** 登录留痕检索条件 */
export interface LoginQuery extends PageQuery {
  accountId: string;
  action: string;
  fromMs: number;
  toMs: number;
  /** -1 表示不限 */
  result: number;
}

export function defaultLoginQuery(): LoginQuery {
  return {
    limit: 50,
    offset: 0,
    accountId: '',
    action: '',
    fromMs: 0,
    toMs: 0,
    result: -1
  };
}

export interface PageResult<T> {
  total: number;
  items: T[];
}

// ─────────────────────────────────────────────────────────────
// 导出
// ─────────────────────────────────────────────────────────────

export interface ExportOptions {
  format: ExportFormat;
  /** 是否打码 IP（对应 Preferences: audit.mask_ip） */
  maskIp: boolean;
  fromMs: number;
  toMs: number;
  /** 导出前用户选择的落地 URI（来自系统文件选择器） */
  targetUri: string;
}

export interface ExportResult {
  uri: string;
  rowCount: number;
  bytes: number;
  /**
   * 导出内容全文（CSV/JSON）。
   * service 只生成不落盘；UI 拿到后经 ISystemService.writeToUri 写入 targetUri。
   * 0.4.65 修复：此前 UI 漏调 writeToUri，文件选择器创建了空文件（华为审核问题 2）。
   */
  content: string;
}

// ─────────────────────────────────────────────────────────────
// 上报结果
// ─────────────────────────────────────────────────────────────

export interface ReportOutcome {
  /** 尝试发送的条数 */
  attempted: number;
  created: number;
  updated: number;
  /** 服务端或本地校验拒绝（**终态**，不得重试） */
  rejected: number;
  /** 网络/5xx 等可重试失败，已留队 */
  retryable: number;
  /** 本次是否因为未登录/未开启上报而被跳过 */
  skipped: boolean;
}

export function emptyReportOutcome(): ReportOutcome {
  return { attempted: 0, created: 0, updated: 0, rejected: 0, retryable: 0, skipped: false };
}

// ─────────────────────────────────────────────────────────────
// 账号状态
// ─────────────────────────────────────────────────────────────

export interface AuthState {
  loggedIn: boolean;
  /** 控制台返回的账号 ID（字符串形态存储，上报时转数字） */
  accountId: string;
  accountName: string;
  /** 展示用；导出时可打码 */
  apiUrl: string;
  /** 令牌过期时间（毫秒）；0 表示未知 */
  expireAt: number;
  /** 账号是否已开启双重验证（FR-11-2FA，登录时需要验证码） */
  totpEnabled: boolean;
}

export function emptyAuthState(): AuthState {
  return { loggedIn: false, accountId: '', accountName: '', apiUrl: '', expireAt: 0, totpEnabled: false };
}

// ─────────────────────────────────────────────────────────────
// 核心服务状态
// ─────────────────────────────────────────────────────────────

export interface SvcStatus {
  state: RegisterState;
  /** 最近一次注册成功时间（毫秒），0 表示从未成功 */
  lastRegAt: number;
  /** 失败原因（已脱敏） */
  err: string;
  myId: string;
}

export function emptySvcStatus(): SvcStatus {
  return { state: RegisterState.IDLE, lastRegAt: 0, err: '', myId: '' };
}

// ─────────────────────────────────────────────────────────────
// 核心事件（供留痕生成 session_record）
// ─────────────────────────────────────────────────────────────

/**
 * 会话结束事件。
 *
 * PRD §7 约定：所有核心回调必须携带 sessionId，
 * 防止旧会话的回调污染新会话状态 —— 这是异步回调最典型的竞态来源。
 */
export interface CoreSessionEndEvent {
  sessionId: string;
  linkType: LinkType;
  result: SessionResult;
  failReason: string;
  /** PeerInfo 回包内容；未回包时为空串（**不得伪造**，FR-11-2） */
  controlledId: string;
  controlledPlatform: string;
  controlledHostname: string;
  /** 明文 IP，仅内存；落库前必须 maskIp */
  localIp: string;
  remoteIp: string;
}

export interface CoreSessionStartEvent {
  sessionId: string;
  controlledId: string;
  startedAt: number;
}

// ─────────────────────────────────────────────────────────────
// 令牌源（打破 IAccountService ↔ IAuditService 的循环依赖）
// ─────────────────────────────────────────────────────────────

/**
 * 令牌来源。
 *
 * 为什么单独抽出来：IAuditService 上报时需要令牌，而 IAccountService
 * 记录登录留痕时需要 IAuditService —— 两者直接互相依赖会形成循环。
 * 让 AccountServiceImpl 实现本接口、AuditServiceImpl 只依赖本接口，
 * 依赖就变成单向：Audit → ITokenSource ← Account。
 *
 * 同时它也是"降级路径"的判定入口：isLoggedIn() 为 false 时，
 * 上报直接跳过（不算失败、不入队重试堆积），核心功能不受影响（FR-11-5）。
 */
export interface ITokenSource {
  /** 取有效令牌；未登录必须抛 NOT_LOGGED_IN */
  token(): Promise<string>;
  isLoggedIn(): boolean;
}

// ─────────────────────────────────────────────────────────────
// 服务层统一的结果型（用于"非异常失败"的返回）
// ─────────────────────────────────────────────────────────────

export interface OpResult {
  ok: boolean;
  /** 失败原因（已脱敏，可直接展示） */
  reason: string;
}

export function opOk(): OpResult {
  return { ok: true, reason: '' };
}

export function opFail(reason: string): OpResult {
  return { ok: false, reason: reason };
}

// ─────────────────────────────────────────────────────────────
// 设置项快照（UI 绑定用，避免逐项读 Preferences）
// ─────────────────────────────────────────────────────────────

export interface SettingsSnapshot {
  punchHoleUdp: boolean;
  disableUdp: boolean;
  forceRelay: boolean;
  connectTimeoutMs: number;
  viewStyle: ViewStyle;
  imageQuality: QualityLevel;
  showRemoteCursor: boolean;
  requireBiometric: boolean;
  logLevel: string;
  auditEnabled: boolean;
  auditReportEnabled: boolean;
  auditRetentionDays: number;
  auditMaskIp: boolean;
  language: string;
}

// ─────────────────────────────────────────────────────────────
// 启动诊断
// ─────────────────────────────────────────────────────────────

/**
 * 启动诊断（由 Bootstrap 写入，UI 只读）。
 *
 * 为什么让它走契约层而不是让页面去问 Bootstrap：
 *   Bootstrap 位于装配层、import 了全部 impl，页面若直接 import 它就等于
 *   间接依赖 impl，SL-1 的约束就名存实亡了。放到 ServiceLocator 的一个只读槽位上，
 *   页面既能拿到"哪里没起来"，又保持对 impl 的零依赖。
 *
 * 三个字段的分工：
 *   · storeReady=false → 留痕与设置全部不可用（致命）；
 *   · coreReady=false  → 不能连接，但设置、留痕、导出仍可用（可降级）；
 *   · fatalError / coreError 已是脱敏文案，可直接展示。
 */
export interface StartupDiagnostics {
  storeReady: boolean;
  coreReady: boolean;
  coreError: string;
  fatalError: string;
}

export function emptyStartupDiagnostics(): StartupDiagnostics {
  return { storeReady: false, coreReady: false, coreError: '', fatalError: '' };
}

// ─────────────────────────────────────────────────────────────
// 类型再导出（供 UI 层只 import contract 即可拿到全部所需类型）
// ─────────────────────────────────────────────────────────────

export type { AuditLogEntry, LoginRecord, OutboxItem, Peer, ServerProfile, SessionRecord };
