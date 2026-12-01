/**
 * RDLink for HarmonyOS NEXT —— 枚举定义
 *
 * ⚠️ 命名与取值口径以 PRD §6.2 / §3.9 为唯一真源（R-14 防字段漂移）。
 *    这里的数值一律与「两端共用」的协议口径一致：
 *    Windows 被控端、鸿蒙控制端、自托管控制台三方必须能按同一组数值互认，
 *    因此 **不得** 使用 ArkTS 默认的从 0 递增之外的任何隐式取值。
 */

/** 本机视角：本机是主动发起方还是被连方 */
export enum Direction {
  /** 出站：本机为控制端 */
  OUTBOUND = 0,
  /** 入站：本机为被控端（鸿蒙端按 C-01 恒为 OUTBOUND） */
  INBOUND = 1
}

/** 链路类型：由核心在会话建立后回报 */
export enum LinkType {
  UNKNOWN = 0,
  DIRECT = 1,
  RELAY = 2
}

/** 会话终态 */
export enum SessionResult {
  SUCCESS = 0,
  FAILURE = 1,
  INTERRUPTED = 2
}

/** 留痕事件类型（audit_log.event） */
export enum AuditEvent {
  CONNECT_START = 'connect_start',
  CONNECT_OK = 'connect_ok',
  AUTH_FAIL = 'auth_fail',
  DISCONNECT = 'disconnect',
  REPORT_OK = 'report_ok',
  REPORT_FAIL = 'report_fail',
  LOGIN = 'login',
  LOGIN_FAIL = 'login_fail',
  LOGOUT = 'logout'
}

/** 留痕记录中的角色视角（audit_log.role） */
export enum AuditRole {
  CONTROLLER = 0,
  CONTROLLED = 1
}

/** 账号动作（login_record.action） */
export enum LoginAction {
  LOGIN = 'login',
  LOGOUT = 'logout',
  LOGIN_FAIL = 'login_fail',
  TOKEN_REFRESH = 'token_refresh'
}

/** 登录方式（login_record.method） */
export enum LoginMethod {
  PASSWORD = 'password',
  OAUTH = 'oauth',
  LDAP = 'ldap',
  WEB = 'web'
}

/** 登录结果（login_record.result） */
export enum LoginResult {
  OK = 0,
  FAIL = 1
}

/**
 * 会话状态机。
 * 约束（PRD §5.6）：同一会话的所有状态变更必须经 SessionManager 串行化，
 * 避免解码线程回调与 UI 手势并发改状态。
 */
export enum SessionState {
  IDLE = 'idle',
  CONNECTING = 'connecting',
  AUTHENTICATING = 'authenticating',
  CONNECTED = 'connected',
  RECONNECTING = 'reconnecting',
  CLOSED = 'closed'
}

/** 正在进行的连接阶段（用于 UI 展示"连接中/直连/中继"） */
export enum ConnectPhase {
  RESOLVING = 'resolving',
  PUNCHING = 'punching',
  RELAYING = 'relaying',
  AUTH = 'auth',
  STREAMING = 'streaming'
}

/**
 * 核心上报的会话阶段（数值，来自 `librustdesk_core/src/state.rs` 的 `SESS_*`）。
 *
 * 为什么不直接用上面的 `SessionState`：两者**不是一回事**。
 * `SessionState` 是业务的会话状态机（含 RECONNECTING 这类只有本层才知道的状态），
 * 这里的是原生侧的实际进度。混用会让"重连中"这种本地概念被迫塞进核心取值空间里。
 * 两者的映射集中在 SessionServiceImpl 一处，别的文件不应该 import 本枚举。
 *
 * ⚠️ 数值必须与 `core/include/rustdesk_core.h` 的 `rdlink_session_state` 文档一致；
 *    新增阶段时两边都要改（`verify.js` 无法覆盖，属人工同步项）。
 */
export enum CoreSessionStage {
  IDLE = 0,
  CONNECTING = 1,
  HANDSHAKING = 2,
  CONNECTED = 3,
  FAILED = 4,
  CLOSED = 5,
  /** 密码已通过对端验证，等连接验证码（rdlink_send_2fa 提交；0.4.7 起） */
  AWAITING_2FA = 6
}

/** 画质档位（Preferences: display.image_quality） */
export enum QualityLevel {
  SMOOTH = 'smooth',
  BALANCED = 'balanced',
  HD = 'hd',
  CUSTOM = 'custom'
}

/** 画布显示模式（Preferences: display.view_style） */
export enum ViewStyle {
  ORIGINAL = 'original',
  FIT = 'fit'
}

/** 待上报队列的载荷种类（audit_outbox.kind） */
export enum OutboxKind {
  SESSION = 'session',
  LOGIN = 'login'
}

/** 待上报项的处理状态（内存态，不落库） */
export enum OutboxFlushState {
  DONE = 'done',
  RETRYABLE_FAIL = 'retryable_fail',
  FATAL_FAIL = 'fatal_fail'
}

/** 服务注册状态（FR-02-7 的可视化状态） */
export enum RegisterState {
  IDLE = 'idle',
  CONNECTING = 'connecting',
  REGISTERED = 'registered',
  FAILED = 'failed'
}

/** 导出格式（FR-11-4） */
export enum ExportFormat {
  CSV = 'csv',
  JSON = 'json'
}

/** 当前网络类型（FR-07-5：网络切换需触发重连） */
export enum NetworkKind {
  NONE = 'none',
  WIFI = 'wifi',
  CELLULAR = 'cellular',
  ETHERNET = 'ethernet',
  UNKNOWN = 'unknown'
}

/** 会话中止/失败的原因分类（落库前需转为脱敏文本，禁止带原始异常栈） */
export enum FailCategory {
  NONE = 'none',
  PEER_OFFLINE = 'peer_offline',
  ID_NOT_EXIST = 'id_not_exist',
  LICENSE_MISMATCH = 'license_mismatch',
  LICENSE_OVERUSE = 'license_overuse',
  AUTH_FAILED = 'auth_failed',
  TIMEOUT = 'timeout',
  NETWORK = 'network',
  RELAY_FAILED = 'relay_failed',
  USER_CANCELED = 'user_canceled',
  CORE_ERROR = 'core_error',
  /**
   * 会话被断开（对端关闭 / 链路读失败），但**拿不到具体原因**。
   *
   * ⚠️ 存在的理由：核心在 `对端关闭会话（TCP EOF）` 与 `会话读取失败` 两条路径上都只
   * 把状态置成 CLOSED、**不写 `fail_token`**（`mark_session_closed()`），所以这两条
   * 原因在 FFI 层面是**分不开**的。既然分不开，就不能替它们挑一个 —— 挑哪个都是编。
   * 中性描述语义 = "会话结束了"，用户看了不会跑去排查相反的方向。
   */
  SESSION_CLOSED = 'session_closed'
}

/** 把失败分类转为可读的脱敏原因（用于 session_record.fail_reason） */
export function failCategoryText(c: FailCategory): string {
  switch (c) {
    case FailCategory.PEER_OFFLINE: return '对端离线';
    case FailCategory.ID_NOT_EXIST: return '对端 ID 不存在';
    case FailCategory.LICENSE_MISMATCH: return '服务器 Key 不匹配';
    case FailCategory.LICENSE_OVERUSE: return '服务器 Key 用量超限';
    case FailCategory.AUTH_FAILED: return '鉴权失败';
    case FailCategory.TIMEOUT: return '连接超时';
    case FailCategory.NETWORK: return '网络不可达';
    case FailCategory.RELAY_FAILED: return '中继建立失败';
    case FailCategory.USER_CANCELED: return '用户取消';
    case FailCategory.CORE_ERROR: return '核心错误';
    case FailCategory.SESSION_CLOSED: return '会话已断开';
    default: return '';
  }
}

/** 枚举 → 展示文案的可读化（仅用于日志，不用于协议） */
export function linkTypeName(v: LinkType): string {
  if (v === LinkType.DIRECT) {
    return 'direct';
  }
  if (v === LinkType.RELAY) {
    return 'relay';
  }
  return 'unknown';
}

export function sessionResultName(v: SessionResult): string {
  if (v === SessionResult.SUCCESS) {
    return 'success';
  }
  if (v === SessionResult.FAILURE) {
    return 'failure';
  }
  return 'interrupted';
}

export function directionName(v: Direction): string {
  return v === Direction.OUTBOUND ? 'outbound' : 'inbound';
}
