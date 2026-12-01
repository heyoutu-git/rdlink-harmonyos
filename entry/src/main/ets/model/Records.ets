/**
 * 持久化实体（PRD §6.2 的 ArkTS 侧映射）。
 *
 * ════════════════════════════════════════════════════════════════
 *  命名铁律（R-14 防字段漂移）
 *  ────────────────────────────────────────────────────────────
 *  本文件所有属性名 **一律使用 PRD §6.2 的 snake_case**，与 RDB 列名、
 *  上报 JSON key、导出 CSV 表头保持 1:1。理由：
 *    · 若此处用 camelCase，则每落一次库、每上报一次都要做一次映射，
 *      映射是字段漂移的唯一温床，且两端各写一遍必然对不齐；
 *    · 这些字段是"两端 + 控制台"三方共用的契约，不是内部运行时结构。
 *  运行时态结构（SessionContext / SessionStats）不落库、不出网，
 *  仍按 ArkTS 习惯用 camelCase —— 规则边界清晰，不混淆。
 * ════════════════════════════════════════════════════════════════
 *
 *  不使用 interface + 可选字段的写法，是为了让"哪些字段允许为空"显式化：
 *  可空字段类型为 `X | null`，不可空字段无 null，编译期即可拦截
 *  "忘了填 controlled_id"这类错误（FR-11-2 要求两端字段非空或显式标注未知）。
 */

import { AuditEvent, AuditRole, Direction, LinkType, LoginAction, LoginMethod, LoginResult, OutboxKind, SessionResult } from './Enums';

// ─────────────────────────────────────────────────────────────
// schema_version
// ─────────────────────────────────────────────────────────────

export interface SchemaVersion {
  version: number;
  updated_at: number;
}

// ─────────────────────────────────────────────────────────────
// server_profile —— 服务器配置（支持多套，FR-02）
// ─────────────────────────────────────────────────────────────

export interface ServerProfile {
  id: number;
  /** 配置别名，如「内网」「公网」 */
  name: string;
  /** ID 服务器，host 或 host:port */
  id_server: string;
  /** 中继服务器；null / 空串表示由 ID 服务器推导 */
  relay_server: string | null;
  /** 服务器 Key（落盘为密文列，见 §6.8）；不含私钥 */
  server_key: string | null;
  is_default: number;
  created_at: number;
  updated_at: number;
}

export function newServerProfile(name: string, idServer: string, nowMs: number): ServerProfile {
  return {
    id: 0,
    name: name,
    id_server: idServer,
    relay_server: null,
    server_key: null,
    is_default: 0,
    created_at: nowMs,
    updated_at: nowMs
  };
}

// ─────────────────────────────────────────────────────────────
// peer / peer_group —— 地址簿（FR-04）
// ─────────────────────────────────────────────────────────────

export interface Peer {
  peer_id: string;
  alias: string | null;
  hostname: string | null;
  platform: string | null;
  username: string | null;
  /** 对端密码密文（AES-GCM），明文永不落库（FR-05-2） */
  password_enc: Uint8Array | null;
  /** 加密 IV / nonce */
  pwd_iv: Uint8Array | null;
  group_id: number | null;
  is_fav: number;
  last_connected_at: number | null;
  created_at: number;
}

export interface PeerGroup {
  group_id: number;
  name: string;
  sort_order: number;
}

// ─────────────────────────────────────────────────────────────
// session_record —— 会话留痕（双端同构，PRD §6.2 核心表）
// ─────────────────────────────────────────────────────────────

export interface SessionRecord {
  /** 会话唯一键，两端一致，幂等上报的基准 */
  session_id: string;
  /** 0=出站（本机为控制端）1=入站（本机为被控端） */
  direction: number;
  /** 发起方账号 ID；未登录为 null，以设备 ID 兜底 */
  account_id: string | null;
  controller_id: string;
  controller_platform: string | null;
  controlled_id: string;
  controlled_platform: string | null;
  controlled_hostname: string | null;
  /** 0=未知 1=直连 2=中继；建连完成前为 null（不猜） */
  link_type: number | null;
  /** **先写后连**：会话发起即落库（FR-11-1） */
  started_at: number;
  ended_at: number | null;
  duration_ms: number | null;
  /** 0=成功 1=失败 2=中断 */
  result: number;
  fail_reason: string | null;
  local_ip_masked: string | null;
  remote_ip_masked: string | null;
  /** 是否已上报控制台 0/1；=0 的记录不得被清理器删除 */
  reported: number;
}

/**
 * 会话开始时创建记录（**先写后连**，FR-11-1）。
 *
 * 关键：此时 link_type 与 ended_at 都还不知道，一律写 null 而非 0。
 * 写 0 会被下游误读成"已知是未知链路"，而 null 表达"尚未确定"——
 * 这个区分在排查"为什么这条记录链路类型是未知"时是决定性的。
 */
export function newSessionRecord(
  sessionId: string,
  controllerId: string,
  controllerPlatform: string,
  controlledId: string,
  startedAt: number,
  accountId: string | null
): SessionRecord {
  return {
    session_id: sessionId,
    direction: Direction.OUTBOUND,
    account_id: accountId,
    controller_id: controllerId,
    controller_platform: controllerPlatform,
    controlled_id: controlledId,
    controlled_platform: null,
    controlled_hostname: null,
    link_type: null,
    started_at: startedAt,
    ended_at: null,
    duration_ms: null,
    // 先写后连时结果未定，按"中断"预置：若进程被杀导致没有机会收尾，
    // 这条记录会以"中断"留在库里，而不是伪装成成功。
    result: SessionResult.INTERRUPTED,
    fail_reason: null,
    local_ip_masked: null,
    remote_ip_masked: null,
    reported: 0
  };
}

/** 计算时长；ended_at 缺失时返回 null（不编造 0） */
export function computeDurationMs(startedAt: number, endedAt: number | null): number | null {
  if (endedAt === null) {
    return null;
  }
  const d = endedAt - startedAt;
  return d >= 0 ? d : 0;
}

// ─────────────────────────────────────────────────────────────
// trusted_device —— 可信设备（FR-05-3）
// ─────────────────────────────────────────────────────────────

export interface TrustedDevice {
  hwid: Uint8Array;
  peer_id: string | null;
  name: string | null;
  platform: string | null;
  trusted_at: number;
  last_seen_at: number | null;
}

// ─────────────────────────────────────────────────────────────
// audit_log —— 审计事件（面向留痕，UI 不提供单条删除，FR-11-3）
// ─────────────────────────────────────────────────────────────

export interface AuditLogEntry {
  id: number;
  ts: number;
  event: string;
  session_id: string | null;
  account_id: string | null;
  role: number;
  peer_id: string | null;
  peer_platform: string | null;
  link_type: number | null;
  /** 补充信息，**必须已脱敏**：无密码、无 Key、无令牌 */
  detail: string | null;
}

export function newAuditEntry(
  ts: number,
  event: AuditEvent,
  role: AuditRole,
  sessionId: string | null,
  accountId: string | null,
  peerId: string | null,
  detail: string | null
): AuditLogEntry {
  return {
    id: 0,
    ts: ts,
    event: event as string,
    session_id: sessionId,
    account_id: accountId,
    role: role as number,
    peer_id: peerId,
    peer_platform: null,
    link_type: null,
    detail: detail
  };
}

// ─────────────────────────────────────────────────────────────
// login_record —— 账号登录留痕（FR-11-6）
// ─────────────────────────────────────────────────────────────

export interface LoginRecord {
  id: number;
  ts: number;
  account_id: string | null;
  /** 展示用登录名，**入库前必须打码**（maskAccountName） */
  account_name: string | null;
  action: string;
  method: string | null;
  /** 0=成功 1=失败 */
  result: number;
  fail_reason: string | null;
  api_server: string | null;
  /** 本机 app.uuid */
  device_id: string;
  /** 本机 RustDesk ID */
  my_id: string | null;
  /**
   * 幂等键。
   *
   * 说明：PRD §6.2 的 `login_record` 字段表未列此列，此处**主动扩展**一列，
   * 原因是 FR-11-7 明确要求补传幂等，而登录记录不含 `session_id`，
   * 没有幂等键就无法阻止"断网期间的同一条登录动作被补传两次"。
   * 自托管控制台侧同样有此列（dto.go 的 LoginReportItem.IdemKey），两端一致。
   */
  idemKey: string;
}

export function newLoginRecord(
  ts: number,
  action: LoginAction,
  result: LoginResult,
  deviceId: string,
  accountId: string | null,
  accountNameMasked: string | null,
  idemKey: string
): LoginRecord {
  return {
    id: 0,
    ts: ts,
    account_id: accountId,
    account_name: accountNameMasked,
    action: action as string,
    method: LoginMethod.PASSWORD as string,
    result: result as number,
    fail_reason: null,
    api_server: null,
    device_id: deviceId,
    my_id: null,
    idemKey: idemKey
  };
}

// ─────────────────────────────────────────────────────────────
// audit_outbox —— 待上报队列（离线补传，FR-11-7）
// ─────────────────────────────────────────────────────────────

export interface OutboxItem {
  seq: number;
  kind: string;
  /** JSON 字符串，**已脱敏**：不含密码 / Key / 令牌 / 明文 IP */
  payload: string;
  /** 幂等键：session 用 session_id；login 用 kind+account+ts 的哈希 */
  idempotency_key: string;
  created_at: number;
  retry_count: number;
  last_error: string | null;
}

export function newOutboxItem(
  kind: OutboxKind,
  payload: string,
  idempotencyKey: string,
  createdAt: number
): OutboxItem {
  return {
    seq: 0,
    kind: kind as string,
    payload: payload,
    idempotency_key: idempotencyKey,
    created_at: createdAt,
    retry_count: 0,
    last_error: null
  };
}

// ─────────────────────────────────────────────────────────────
// transfer_task —— 文件传输（P2，仅建表，不实现）
// ─────────────────────────────────────────────────────────────

export interface TransferTask {
  id: string;
  peer_id: string;
  direction: number;
  file_name: string;
  file_size: number;
  transferred: number;
  state: number;
  local_path: string | null;
  updated_at: number;
}
