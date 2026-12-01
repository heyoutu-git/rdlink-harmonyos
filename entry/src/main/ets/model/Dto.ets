/**
 * 上报 / 响应 DTO（与自托管控制台的线上契约）。
 *
 * ⚠️ 字段名与可空性**逐字段对照** rdlink-console/internal/model/dto.go。
 *    三个最容易踩的坑，已在此固化：
 *      1. IP 字段在线上叫 `local_ip` / `remote_ip`，**不是** `local_ip_masked`。
 *         客户端发送的是**已脱敏**的值（负载不得含明文 IP，PRD §6.8），
 *         服务端 MaskIP 因含 `*` 短路而幂等，等于原样落库。
 *      2. `account_id` 在线上是**数字**（Go 侧 *int64），但本地 session_record
 *         按 PRD §6.2 存 TEXT。转换函数见 accountIdToWire()。
 *      3. `direction` / `link_type` / `result` / `started_at` 是**必填**（无 omitempty），
 *         未知链路必须发 0，**不能省略字段** —— 省略会被服务端
 *         DisallowUnknownFields + Validate 双重拒绝。
 */

import { LinkType, LoginAction, SessionResult } from './Enums';
import { FieldLimit } from '../common/Constants';
import { utf8ByteLen } from '../common/Mask';
import { LoginRecord, SessionRecord } from './Records';

// ─────────────────────────────────────────────────────────────
// 会话上报
// ─────────────────────────────────────────────────────────────

export interface SessionReportItem {
  session_id: string;
  direction: number;
  /** 线上为数字；非数字或 <=0 时省略该字段 */
  account_id?: number;
  controller_id: string;
  controller_platform?: string;
  controlled_id: string;
  controlled_platform?: string;
  controlled_hostname?: string;
  /** 必填：0=未知 1=直连 2=中继 */
  link_type: number;
  started_at: number;
  ended_at?: number;
  duration_ms?: number;
  result: number;
  fail_reason?: string;
  /** 已脱敏后的 IP */
  local_ip?: string;
  remote_ip?: string;
  device_id?: string;
}

export interface SessionBatchRequest {
  items: SessionReportItem[];
}

// ─────────────────────────────────────────────────────────────
// 登录上报
// ─────────────────────────────────────────────────────────────

export interface LoginReportItem {
  ts: number;
  account_id?: number;
  /** 已脱敏后的登录名 */
  account_name?: string;
  action: string;
  method?: string;
  result: number;
  fail_reason?: string;
  api_server?: string;
  device_id: string;
  my_id?: string;
  /**
   * 幂等键。服务端缺省时按 (device_id, my_id, action, ts) 兜底计算，
   * 但客户端显式给出更稳（避免 my_id 尚未就绪时兜底键不稳定）。
   */
  idem_key?: string;
}

export interface LoginBatchRequest {
  items: LoginReportItem[];
}

// ─────────────────────────────────────────────────────────────
// 上报响应
// ─────────────────────────────────────────────────────────────

export enum ItemStatus {
  CREATED = 'created',
  UPDATED = 'updated',
  REJECTED = 'rejected'
}

export interface ItemResult {
  index: number;
  session_id?: string;
  direction?: number;
  idem_key?: string;
  status: string;
  error?: string;
}

export interface ReportSummary {
  created: number;
  updated: number;
  rejected: number;
}

export interface BatchResponse {
  results: ItemResult[];
  summary: ReportSummary;
}

// ─────────────────────────────────────────────────────────────
// 账号
// ─────────────────────────────────────────────────────────────

export interface ConsoleLoginRequest {
  username: string;
  password: string;
  /** 双重验证码（6 位数字）。账号开启 2FA 后必填，缺失时服务端回 2fa_required */
  totp_code?: string;
  device_id?: string;
  my_id?: string;
}

/**
 * 自助注册请求（POST /api/v1/auth/register）。
 *
 * 仅当控制台开启 RDLINK_CONSOLE_ALLOW_SELF_REGISTER 时可用；
 * 注册成功的响应与 ConsoleLoginResponse 完全同构（注册即登录，直接返回令牌）。
 */
export interface ConsoleRegisterRequest {
  username: string;
  display_name?: string;
  password: string;
  device_id?: string;
  my_id?: string;
}

export interface ConsoleAccount {
  id: number;
  username: string;
  display_name?: string;
  role: string;
  /** 账号是否已开启双重验证（FR-11-2FA） */
  totp_enabled?: boolean;
}

export interface ConsoleLoginResponse {
  token: string;
  expires_at: number;
  token_type: string;
  account: ConsoleAccount;
}

export interface ConsoleErrorResponse {
  error: string;
  message?: string;
}

export interface ConsoleVersionResponse {
  version: string;
  protocol: string;
}

/** GET /api/v1/me 的响应（双重验证状态展示用） */
export interface ConsoleMeResponse {
  id: number;
  username: string;
  display_name?: string;
  role: string;
  totp_enabled?: boolean;
}

/** POST /api/v1/accounts/2fa/setup 的响应（secret 仅此一次返回） */
export interface Console2FASetupResponse {
  secret: string;
  otpauth_uri: string;
}

// ─────────────────────────────────────────────────────────────
// 构造与校验
// ─────────────────────────────────────────────────────────────

/**
 * account_id：本地 TEXT → 线上数字。
 *
 * 返回 undefined 的两种情况（服务端 account_id 可空，安全）：
 *   · 本地为 null / 空串（未登录，FR-11-5 的降级路径）
 *   · 本地值不是纯数字（例如未来接入非自建控制台返回 UUID 形式的账号 ID）
 * 第二种情况会被调用方记一条 warn 日志 —— 静默丢失可关联字段是不可接受的。
 */
export function accountIdToWire(local: string | null): number | undefined {
  if (local === null) {
    return undefined;
  }
  const s = local.trim();
  if (s.length === 0) {
    return undefined;
  }
  for (let i = 0; i < s.length; i++) {
    const c = s.charCodeAt(i);
    if (c < 0x30 || c > 0x39) {
      return undefined;
    }
  }
  const n = Number.parseInt(s, 10);
  if (Number.isNaN(n) || n <= 0) {
    return undefined;
  }
  return n;
}

function orUndef(v: string | null): string | undefined {
  if (v === null) {
    return undefined;
  }
  const t = v.trim();
  return t.length === 0 ? undefined : t;
}

/** 本地 SessionRecord → 线上上报条目 */
export function toSessionReportItem(rec: SessionRecord, deviceId: string): SessionReportItem {
  const item: SessionReportItem = {
    session_id: rec.session_id,
    direction: rec.direction,
    controller_id: rec.controller_id,
    controlled_id: rec.controlled_id,
    // 未知链路必须发 0，不能省略（服务端必填且需通过 LinkType.Valid）
    link_type: rec.link_type === null ? (LinkType.UNKNOWN as number) : rec.link_type,
    started_at: rec.started_at,
    result: rec.result
  };
  const acc = accountIdToWire(rec.account_id);
  if (acc !== undefined) {
    item.account_id = acc;
  }
  item.controller_platform = orUndef(rec.controller_platform);
  item.controlled_platform = orUndef(rec.controlled_platform);
  item.controlled_hostname = orUndef(rec.controlled_hostname);
  if (rec.ended_at !== null && rec.ended_at > 0) {
    item.ended_at = rec.ended_at;
  }
  if (rec.duration_ms !== null && rec.duration_ms >= 0) {
    item.duration_ms = rec.duration_ms;
  }
  item.fail_reason = orUndef(rec.fail_reason);
  item.local_ip = orUndef(rec.local_ip_masked);
  item.remote_ip = orUndef(rec.remote_ip_masked);
  item.device_id = orUndef(deviceId);
  return item;
}

/** 本地 LoginRecord → 线上上报条目 */
export function toLoginReportItem(rec: LoginRecord, idemKey: string): LoginReportItem {
  const item: LoginReportItem = {
    ts: rec.ts,
    action: rec.action,
    result: rec.result,
    device_id: rec.device_id
  };
  const acc = accountIdToWire(rec.account_id);
  if (acc !== undefined) {
    item.account_id = acc;
  }
  item.account_name = orUndef(rec.account_name);
  item.method = orUndef(rec.method);
  item.fail_reason = orUndef(rec.fail_reason);
  item.api_server = orUndef(rec.api_server);
  item.my_id = orUndef(rec.my_id);
  item.idem_key = orUndef(idemKey);
  return item;
}

/**
 * 客户端预校验（镜像服务端 Validate 的关键约束）。
 *
 * 目的：把"注定被拒"的条目挡在发送之前，避免它永远卡在出队队列里
 * 以指数退避反复重试。**校验失败的条目必须直接标记为终态失败**，
 * 而不是重试 —— 这是出队实现里最容易写错的地方。
 *
 * @returns 空数组表示通过；否则为可读原因列表
 */
export function validateSessionReportItem(item: SessionReportItem): string[] {
  const problems: string[] = [];

  if (!isSafeToken(item.session_id)) {
    problems.push('session_id 为空、超长或含非法字符（仅允许字母/数字/-/_/.）');
  } else if (utf8ByteLen(item.session_id) > FieldLimit.ID) {
    problems.push(`session_id 超过 ${FieldLimit.ID} 字节`);
  }
  if (item.direction !== 0 && item.direction !== 1) {
    problems.push(`direction=${item.direction} 非法（0=出站 1=入站）`);
  }
  if (!isSafeToken(item.controller_id) || utf8ByteLen(item.controller_id) > FieldLimit.ID) {
    problems.push('controller_id 非法或超长');
  }
  if (!isSafeToken(item.controlled_id) || utf8ByteLen(item.controlled_id) > FieldLimit.ID) {
    problems.push('controlled_id 非法或超长');
  }
  if (!(item.started_at > 0)) {
    problems.push('started_at 必须为正的毫秒时间戳');
  }
  if (item.ended_at !== undefined) {
    if (!(item.ended_at > 0)) {
      problems.push('ended_at 若存在必须为正');
    } else if (item.started_at > 0 && item.ended_at < item.started_at) {
      problems.push('ended_at 早于 started_at');
    }
  }
  if (item.duration_ms !== undefined && item.duration_ms < 0) {
    problems.push('duration_ms 不能为负');
  }
  if (item.result !== SessionResult.SUCCESS
    && item.result !== SessionResult.FAILURE
    && item.result !== SessionResult.INTERRUPTED) {
    problems.push(`result=${item.result} 非法（0=成功 1=失败 2=中断）`);
  }
  if (item.link_type !== LinkType.UNKNOWN
    && item.link_type !== LinkType.DIRECT
    && item.link_type !== LinkType.RELAY) {
    problems.push(`link_type=${item.link_type} 非法（0=未知 1=直连 2=中继）`);
  }
  if (!fitLen(item.controller_platform, FieldLimit.PLATFORM)) {
    problems.push('controller_platform 超长');
  }
  if (!fitLen(item.controlled_platform, FieldLimit.PLATFORM)) {
    problems.push('controlled_platform 超长');
  }
  if (!fitLen(item.controlled_hostname, FieldLimit.HOSTNAME)) {
    problems.push('controlled_hostname 超长');
  }
  if (!fitLen(item.fail_reason, FieldLimit.REASON)) {
    problems.push('fail_reason 超长');
  }
  if (!fitLen(item.local_ip, FieldLimit.IP) || !fitLen(item.remote_ip, FieldLimit.IP)) {
    problems.push('ip 字段超长');
  }
  if (!fitLen(item.device_id, FieldLimit.DEVICE_ID)) {
    problems.push('device_id 超长');
  }
  return problems;
}

/** 客户端预校验：登录上报条目 */
export function validateLoginReportItem(item: LoginReportItem): string[] {
  const problems: string[] = [];
  if (!(item.ts > 0)) {
    problems.push('ts 必须为正的毫秒时间戳');
  }
  if (item.action !== (LoginAction.LOGIN as string)
    && item.action !== (LoginAction.LOGOUT as string)
    && item.action !== (LoginAction.LOGIN_FAIL as string)
    && item.action !== (LoginAction.TOKEN_REFRESH as string)) {
    problems.push(`action=${item.action} 非法`);
  }
  if (item.result !== 0 && item.result !== 1) {
    problems.push(`result=${item.result} 非法（0=成功 1=失败）`);
  }
  if (!isSafeToken(item.device_id) || utf8ByteLen(item.device_id) > FieldLimit.DEVICE_ID) {
    problems.push('device_id 为空、非法或超长');
  }
  if (!fitLen(item.account_name, FieldLimit.ACCOUNT)) {
    problems.push('account_name 超长');
  }
  if (!fitLen(item.fail_reason, FieldLimit.REASON)) {
    problems.push('fail_reason 超长');
  }
  if (!fitLen(item.api_server, FieldLimit.API_SERVER)) {
    problems.push('api_server 超长');
  }
  if (!fitLen(item.my_id, FieldLimit.ID)) {
    problems.push('my_id 超长');
  }
  if (item.idem_key !== undefined && utf8ByteLen(item.idem_key) > 128) {
    problems.push('idem_key 超长');
  }
  return problems;
}

/** 对齐 Go 的 isSafeToken：仅字母、数字、-、_、. */
export function isSafeToken(s: string): boolean {
  if (s.length === 0) {
    return false;
  }
  for (let i = 0; i < s.length; i++) {
    const c = s.charCodeAt(i);
    const ok = (c >= 0x30 && c <= 0x39)
      || (c >= 0x41 && c <= 0x5A)
      || (c >= 0x61 && c <= 0x7A)
      || c === 0x2D || c === 0x5F || c === 0x2E;
    if (!ok) {
      return false;
    }
  }
  return true;
}

function fitLen(s: string | undefined, max: number): boolean {
  if (s === undefined) {
    return true;
  }
  return utf8ByteLen(s) <= max;
}
