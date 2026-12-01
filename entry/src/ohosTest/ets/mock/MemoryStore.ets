/**
 * MemoryStore —— IStoreService 的纯内存实现（**仅供 ohosTest 使用**）。
 *
 * 为什么需要它：StoreServiceImpl 依赖 @ohos.data.relationalStore 与 UIAbility 的
 * Context，单测里既拿不到 Context 也起不了库。而留痕的全部业务规则 —— 幂等入队、
 * 未上报保护、保留期清理 —— 都发生在**存储契约之上**，因此用内存实现替换后端即可
 * 完整覆盖。这正是 IStoreService 被单独抽出来的原因（见该接口的注释）。
 *
 * ⚠️ 等价性边界（必须写明，否则测试会给人虚假信心）：
 *   · **会**复刻真实 schema 的约束：
 *       - session_record 以 session_id 为唯一键（冲突 REPLACE，对应 INSERT OR REPLACE）
 *       - audit_outbox 以 idempotency_key 唯一且**冲突忽略**（对应 ON_CONFLICT_IGNORE）
 *       - login_record 以 idem_key 唯一（冲突忽略）
 *       - server_profile 以 name 唯一（同名覆盖）
 *     违反这些约束的业务代码在本实现下同样会失败，因此相关断言是有效的。
 *   · **不**复刻：SQL 事务/并发语义、列长度截断、类型亲和性转换、索引带来的排序细节。
 *     所以"写入超长字符串被截断"这类行为必须在真机上验证，不能靠本实现背书。
 */

import { IStoreService } from '../../../main/ets/service/contract/IStoreService';
import { LoginQuery, PageResult, SessionQuery } from '../../../main/ets/service/contract/ServiceTypes';
import {
  AuditLogEntry,
  LoginRecord,
  OutboxItem,
  Peer,
  PeerGroup,
  ServerProfile,
  SessionRecord,
  TrustedDevice
} from '../../../main/ets/model/Records';
import { Retention } from '../../../main/ets/common/Constants';

/** 一天的毫秒数；与 StoreServiceImpl.cleanup 的口径保持一致 */
const DAY_MS: number = 24 * 60 * 60 * 1000;

/** startWith 辅助（ArkTS 无 String.prototype.startsWith 之外的等价需要） */
function startsWith(s: string, prefix: string): boolean {
  return s.length >= prefix.length && s.substring(0, prefix.length) === prefix;
}

/** 浅比较两个 Uint8Array 是否相等（可信设备以 hwid 为主键） */
function bytesEqual(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) {
      return false;
    }
  }
  return true;
}

/** 深拷贝一个记录（防止测试与被测代码共享引用，导致"改一个动两个"） */
function cloneSession(r: SessionRecord): SessionRecord {
  return {
    session_id: r.session_id,
    direction: r.direction,
    account_id: r.account_id,
    controller_id: r.controller_id,
    controller_platform: r.controller_platform,
    controlled_id: r.controlled_id,
    controlled_platform: r.controlled_platform,
    controlled_hostname: r.controlled_hostname,
    link_type: r.link_type,
    started_at: r.started_at,
    ended_at: r.ended_at,
    duration_ms: r.duration_ms,
    result: r.result,
    fail_reason: r.fail_reason,
    local_ip_masked: r.local_ip_masked,
    remote_ip_masked: r.remote_ip_masked,
    reported: r.reported
  };
}

export class MemoryStore implements IStoreService {
  // ── KV（按类型分表，避免字符串与数字互相污染） ───────────
  private kvStr: Map<string, string> = new Map<string, string>();
  private kvNum: Map<string, number> = new Map<string, number>();
  private kvBool: Map<string, boolean> = new Map<string, boolean>();

  // ── 业务表 ───────────────────────────────────────────────
  private profiles: ServerProfile[] = [];
  private sessions: SessionRecord[] = [];
  private logins: LoginRecord[] = [];
  private audits: AuditLogEntry[] = [];
  private outbox: OutboxItem[] = [];
  private peers: Peer[] = [];
  private groups: PeerGroup[] = [];
  private devices: TrustedDevice[] = [];

  private nextProfileId: number = 1;
  private nextLoginId: number = 1;
  private nextAuditId: number = 1;
  private nextSeq: number = 1;
  private nextGroupId: number = 1;

  /** 统计各写方法被调用的次数，便于断言"先写后连"的顺序 */
  readonly calls: Map<string, number> = new Map<string, number>();
  /**
   * 写方法的调用顺序（append on write）。
   *
   * 允许由构造参数传入**共享数组**：把它与 StubCoreBridge 的 trace 指向同一实例，
   * 就能得到一条把"审计落库"和"核心连接"混在一起的完整时序 ——
   * 这正是验证 FR-11-1「先写后连」唯一可靠的手段（分别计时不可靠，
   * 因为两个操作在同一事件循环内完成，毫秒级时间戳分辨不出来）。
   */
  readonly trace: string[];

  constructor(sharedTrace?: string[]) {
    this.trace = sharedTrace === undefined ? [] : sharedTrace;
  }

  // ── 故障注入 ─────────────────────────────────────────────
  /** 非空时 insertSession 抛此错误（验证"留痕写不进去也要继续连接"） */
  failInsertSession: string = '';
  /** 非空时 appendAudit 抛此错误 */
  failAppendAudit: string = '';
  /** 非空时 enqueueOutbox 抛此错误 */
  failEnqueueOutbox: string = '';

  private note(op: string): void {
    const n = this.calls.get(op);
    this.calls.set(op, n === undefined ? 1 : n + 1);
    this.trace.push(op);
  }

  /** 测试辅助：某方法是否被调用过 */
  called(op: string): boolean {
    return this.calls.get(op) !== undefined;
  }

  /** 测试辅助：某方法调用次数 */
  callCount(op: string): number {
    const n = this.calls.get(op);
    return n === undefined ? 0 : n;
  }

  /** 测试辅助：清空调用记录（在准备阶段之后调用，避免污染断言） */
  resetTrace(): void {
    this.calls.clear();
    this.trace.length = 0;
  }

  /** 测试辅助：直接注入一个会话记录（模拟"上次运行遗留的未上报记录"） */
  seedSession(rec: SessionRecord): void {
    this.sessions.push(cloneSession(rec));
  }

  /** 测试辅助：直接注入一条登录记录 */
  seedLogin(rec: LoginRecord): void {
    this.logins.push(rec);
  }

  /** 测试辅助：直接注入一条审计事件 */
  seedAudit(entry: AuditLogEntry): void {
    this.audits.push(entry);
  }

  /** 测试辅助：直接注入一条出队项（绕过幂等闸，用于构造队列状态） */
  seedOutbox(item: OutboxItem): void {
    this.outbox.push(item);
  }

  // ── 生命周期 ─────────────────────────────────────────────

  async init(): Promise<void> {
    this.note('init');
  }

  async close(): Promise<void> {
    this.note('close');
  }

  // ── KV ───────────────────────────────────────────────────

  async getString(key: string, def: string): Promise<string> {
    const v = this.kvStr.get(key);
    return v === undefined ? def : v;
  }

  async setString(key: string, value: string): Promise<void> {
    this.kvStr.set(key, value);
  }

  async getNumber(key: string, def: number): Promise<number> {
    const v = this.kvNum.get(key);
    return v === undefined ? def : v;
  }

  async setNumber(key: string, value: number): Promise<void> {
    this.kvNum.set(key, value);
  }

  async getBoolean(key: string, def: boolean): Promise<boolean> {
    const v = this.kvBool.get(key);
    return v === undefined ? def : v;
  }

  async setBoolean(key: string, value: boolean): Promise<void> {
    this.kvBool.set(key, value);
  }

  async remove(key: string): Promise<void> {
    this.kvStr.delete(key);
    this.kvNum.delete(key);
    this.kvBool.delete(key);
  }

  // ── 服务器配置 ───────────────────────────────────────────

  async listServerProfiles(): Promise<ServerProfile[]> {
    return this.profiles.slice();
  }

  async upsertServerProfile(p: ServerProfile): Promise<number> {
    this.note('upsertServerProfile');
    if (p.id > 0) {
      for (let i = 0; i < this.profiles.length; i++) {
        if (this.profiles[i].id === p.id) {
          this.profiles[i] = p;
          return p.id;
        }
      }
      return p.id;
    }
    // 同名覆盖（对应 UNIQUE(name)）
    for (let i = 0; i < this.profiles.length; i++) {
      if (this.profiles[i].name === p.name) {
        p.id = this.profiles[i].id;
        this.profiles[i] = p;
        return p.id;
      }
    }
    p.id = this.nextProfileId;
    this.nextProfileId += 1;
    this.profiles.push(p);
    return p.id;
  }

  async deleteServerProfile(id: number): Promise<void> {
    this.note('deleteServerProfile');
    const kept: ServerProfile[] = [];
    for (const p of this.profiles) {
      if (p.id !== id) {
        kept.push(p);
      }
    }
    this.profiles = kept;
  }

  async getDefaultServerProfile(): Promise<ServerProfile | null> {
    for (const p of this.profiles) {
      if (p.is_default === 1) {
        return p;
      }
    }
    return null;
  }

  async setDefaultServerProfile(id: number): Promise<void> {
    this.note('setDefaultServerProfile');
    for (const p of this.profiles) {
      p.is_default = p.id === id ? 1 : 0;
    }
  }

  // ── 会话留痕 ─────────────────────────────────────────────

  async insertSession(rec: SessionRecord): Promise<void> {
    this.note('insertSession');
    // ⚠️ 这个注入开关此前只声明、从不读取（空转旋钮），导致
    //    「留痕写入失败也必须继续连接」用例在真机上假失败：注入没生效，
    //    降级分支根本没被走到，日志自然也没有。
    if (this.failInsertSession.length > 0) {
      throw new Error(this.failInsertSession);
    }
    // 主键 session_id，冲突 REPLACE
    for (let i = 0; i < this.sessions.length; i++) {
      if (this.sessions[i].session_id === rec.session_id) {
        this.sessions[i] = cloneSession(rec);
        return;
      }
    }
    this.sessions.push(cloneSession(rec));
  }

  async updateSession(rec: SessionRecord): Promise<void> {
    this.note('updateSession');
    for (let i = 0; i < this.sessions.length; i++) {
      if (this.sessions[i].session_id === rec.session_id) {
        this.sessions[i] = cloneSession(rec);
        return;
      }
    }
    // 行不存在 → 回退插入。
    //
    // ⚠️ 这里必须对齐 StoreServiceImpl.updateSession 的**真实语义**：真实实现在
    //    UPDATE 影响 0 行时会 insert 补写，源码注释写明
    //    「先写后连的落库若失败（如磁盘满），收尾时必须补写，不能静默丢记录」。
    //
    //    本替身曾经只 UPDATE、不插入，理由写的是"避免掩盖收尾更新写错键"。
    //    但那是**比真实实现更严**，属等价性缺陷的另一个方向（假红而非假绿）：
    //    实测后果是「补收尾：没有 begin 的会话也能被 finish 建出完整记录」
    //    在真机上假失败，而生产代码其实是对的。
    //    键写错的检测改由测试断言"行数是否变多"承担（见 MockSanity）。
    this.note('updateSession.fallbackInsert');
    this.sessions.push(cloneSession(rec));
  }

  async getSession(sessionId: string): Promise<SessionRecord | null> {
    for (const r of this.sessions) {
      if (r.session_id === sessionId) {
        return cloneSession(r);
      }
    }
    return null;
  }

  /**
   * 会话主键改写（0.4.65）：对齐 StoreServiceImpl.renameSessionKey 语义 ——
   * 旧键不存在时静默幂等返回；新键已存在时抛错（防静默覆盖）。
   */
  async renameSessionKey(oldId: string, newId: string): Promise<void> {
    this.note('renameSessionKey');
    if (oldId === newId) {
      return;
    }
    for (const r of this.sessions) {
      if (r.session_id === newId) {
        throw new Error(`renameSessionKey: 目标键已存在 ${newId}`);
      }
    }
    for (const r of this.sessions) {
      if (r.session_id === oldId) {
        r.session_id = newId;
      }
    }
    for (const e of this.audits) {
      if (e.session_id === oldId) {
        e.session_id = newId;
      }
    }
  }

  async listSessions(q: SessionQuery, localOnly: boolean): Promise<PageResult<SessionRecord>> {
    const matched: SessionRecord[] = [];
    for (const r of this.sessions) {
      if (q.accountId.length > 0 && r.account_id !== q.accountId) {
        continue;
      }
      if (q.controllerId.length > 0 && r.controller_id !== q.controllerId) {
        continue;
      }
      if (q.controlledId.length > 0 && r.controlled_id !== q.controlledId) {
        continue;
      }
      if (q.fromMs > 0 && r.started_at < q.fromMs) {
        continue;
      }
      if (q.toMs > 0 && r.started_at > q.toMs) {
        continue;
      }
      if (q.linkType >= 0 && r.link_type !== q.linkType) {
        continue;
      }
      if (q.result >= 0 && r.result !== q.result) {
        continue;
      }
      if (q.onlyUnreported && r.reported !== 0) {
        continue;
      }
      matched.push(cloneSession(r));
    }
    // 与真实实现一致：按 started_at 倒序
    matched.sort((a: SessionRecord, b: SessionRecord): number => b.started_at - a.started_at);
    const start = q.offset < 0 ? 0 : q.offset;
    const end = start + (q.limit > 0 ? q.limit : matched.length);
    return { total: matched.length, items: matched.slice(start, end) };
  }

  async listUnreportedSessions(limit: number): Promise<SessionRecord[]> {
    const out: SessionRecord[] = [];
    for (const r of this.sessions) {
      if (r.reported === 0) {
        out.push(cloneSession(r));
      }
    }
    out.sort((a: SessionRecord, b: SessionRecord): number => a.started_at - b.started_at);
    return limit > 0 ? out.slice(0, limit) : out;
  }

  async markSessionsReported(sessionIds: string[]): Promise<void> {
    this.note('markSessionsReported');
    for (const id of sessionIds) {
      for (const r of this.sessions) {
        if (r.session_id === id) {
          r.reported = 1;
        }
      }
    }
  }

  // ── 登录留痕 ─────────────────────────────────────────────

  async insertLogin(rec: LoginRecord): Promise<void> {
    this.note('insertLogin');
    // UNIQUE(idem_key)，冲突忽略
    for (const r of this.logins) {
      if (r.idemKey === rec.idemKey && rec.idemKey.length > 0) {
        return;
      }
    }
    const stored: LoginRecord = {
      id: this.nextLoginId,
      ts: rec.ts,
      account_id: rec.account_id,
      account_name: rec.account_name,
      action: rec.action,
      method: rec.method,
      result: rec.result,
      fail_reason: rec.fail_reason,
      api_server: rec.api_server,
      device_id: rec.device_id,
      my_id: rec.my_id,
      idemKey: rec.idemKey
    };
    this.nextLoginId += 1;
    this.logins.push(stored);
  }

  async listLogins(q: LoginQuery): Promise<PageResult<LoginRecord>> {
    const matched: LoginRecord[] = [];
    for (const r of this.logins) {
      if (q.accountId.length > 0 && r.account_id !== q.accountId) {
        continue;
      }
      if (q.action.length > 0 && r.action !== q.action) {
        continue;
      }
      if (q.fromMs > 0 && r.ts < q.fromMs) {
        continue;
      }
      if (q.toMs > 0 && r.ts > q.toMs) {
        continue;
      }
      if (q.result >= 0 && r.result !== q.result) {
        continue;
      }
      matched.push(r);
    }
    matched.sort((a: LoginRecord, b: LoginRecord): number => b.ts - a.ts);
    const start = q.offset < 0 ? 0 : q.offset;
    const end = start + (q.limit > 0 ? q.limit : matched.length);
    return { total: matched.length, items: matched.slice(start, end) };
  }

  async hasLoginByIdem(idemKey: string): Promise<boolean> {
    for (const r of this.logins) {
      if (r.idemKey === idemKey) {
        return true;
      }
    }
    return false;
  }

  // ── 审计事件 ─────────────────────────────────────────────

  async appendAudit(entry: AuditLogEntry): Promise<void> {
    this.note('appendAudit');
    // 与 failInsertSession 同理：注入开关必须真的生效，否则"写日志失败要降级"这类
    // 用例会假绿或假红（详见 failInsertSession 处的说明）。
    if (this.failAppendAudit.length > 0) {
      throw new Error(this.failAppendAudit);
    }
    const stored: AuditLogEntry = {
      id: this.nextAuditId,
      ts: entry.ts,
      event: entry.event,
      session_id: entry.session_id,
      account_id: entry.account_id,
      role: entry.role,
      peer_id: entry.peer_id,
      peer_platform: entry.peer_platform,
      link_type: entry.link_type,
      detail: entry.detail
    };
    this.nextAuditId += 1;
    this.audits.push(stored);
  }

  async listAuditEvents(limit: number, offset: number): Promise<PageResult<AuditLogEntry>> {
    const sorted = this.audits.slice();
    sorted.sort((a: AuditLogEntry, b: AuditLogEntry): number => b.ts - a.ts);
    const start = offset < 0 ? 0 : offset;
    const end = start + (limit > 0 ? limit : sorted.length);
    return { total: sorted.length, items: sorted.slice(start, end) };
  }

  // ── 出队队列 ─────────────────────────────────────────────

  async enqueueOutbox(item: OutboxItem): Promise<void> {
    this.note('enqueueOutbox');
    if (this.failEnqueueOutbox.length > 0) {
      throw new Error(this.failEnqueueOutbox);
    }
    // UNIQUE(idempotency_key) + ON_CONFLICT_IGNORE —— 幂等的第一道闸
    for (const it of this.outbox) {
      if (it.idempotency_key === item.idempotency_key) {
        return;
      }
    }
    const stored: OutboxItem = {
      seq: this.nextSeq,
      kind: item.kind,
      payload: item.payload,
      idempotency_key: item.idempotency_key,
      created_at: item.created_at,
      retry_count: item.retry_count,
      last_error: item.last_error
    };
    this.nextSeq += 1;
    this.outbox.push(stored);
  }

  async peekOutbox(limit: number): Promise<OutboxItem[]> {
    const sorted = this.outbox.slice();
    sorted.sort((a: OutboxItem, b: OutboxItem): number => a.seq - b.seq);
    return limit > 0 ? sorted.slice(0, limit) : sorted;
  }

  async deleteOutbox(seqs: number[]): Promise<void> {
    this.note('deleteOutbox');
    const kept: OutboxItem[] = [];
    for (const it of this.outbox) {
      let hit = false;
      for (const s of seqs) {
        if (s === it.seq) {
          hit = true;
          break;
        }
      }
      if (!hit) {
        kept.push(it);
      }
    }
    this.outbox = kept;
  }

  async bumpOutboxRetry(seq: number, reason: string): Promise<void> {
    this.note('bumpOutboxRetry');
    for (const it of this.outbox) {
      if (it.seq === seq) {
        it.retry_count += 1;
        it.last_error = reason;
      }
    }
  }

  async countOutbox(): Promise<number> {
    return this.outbox.length;
  }

  // ── 地址簿 ───────────────────────────────────────────────

  async listPeers(): Promise<Peer[]> {
    return this.peers.slice();
  }

  async upsertPeer(p: Peer): Promise<void> {
    for (let i = 0; i < this.peers.length; i++) {
      if (this.peers[i].peer_id === p.peer_id) {
        this.peers[i] = p;
        return;
      }
    }
    this.peers.push(p);
  }

  async deletePeer(peerId: string): Promise<void> {
    const kept: Peer[] = [];
    for (const p of this.peers) {
      if (p.peer_id !== peerId) {
        kept.push(p);
      }
    }
    this.peers = kept;
  }

  async listGroups(): Promise<PeerGroup[]> {
    return this.groups.slice();
  }

  async upsertGroup(g: PeerGroup): Promise<number> {
    if (g.group_id > 0) {
      for (let i = 0; i < this.groups.length; i++) {
        if (this.groups[i].group_id === g.group_id) {
          this.groups[i] = g;
          return g.group_id;
        }
      }
      return g.group_id;
    }
    const created: PeerGroup = { group_id: this.nextGroupId, name: g.name, sort_order: g.sort_order };
    this.nextGroupId += 1;
    this.groups.push(created);
    return created.group_id;
  }

  async deleteGroup(groupId: number): Promise<void> {
    const kept: PeerGroup[] = [];
    for (const g of this.groups) {
      if (g.group_id !== groupId) {
        kept.push(g);
      }
    }
    this.groups = kept;
  }

  // ── 可信设备 ─────────────────────────────────────────────

  async listTrustedDevices(): Promise<TrustedDevice[]> {
    return this.devices.slice();
  }

  async upsertTrustedDevice(d: TrustedDevice): Promise<void> {
    for (let i = 0; i < this.devices.length; i++) {
      if (bytesEqual(this.devices[i].hwid, d.hwid)) {
        this.devices[i] = d;
        return;
      }
    }
    this.devices.push(d);
  }

  async revokeTrustedDevice(hwid: Uint8Array): Promise<void> {
    const kept: TrustedDevice[] = [];
    for (const d of this.devices) {
      if (!bytesEqual(d.hwid, hwid)) {
        kept.push(d);
      }
    }
    this.devices = kept;
  }

  // ── 保留期清理 ───────────────────────────────────────────

  /**
   * 与 StoreServiceImpl.cleanup 的规则逐条对齐（保留期硬下限、未上报保护、
   * 逐表保留天数）。这里刻意**照抄**业务规则而不是简化，因为清理逻辑的正确性
   * 正是要测的东西 —— 简化后测试就变成了自证。
   */
  async cleanup(nowMs: number, retentionDays: number, protectUnreported: boolean): Promise<number> {
    this.note('cleanup');
    const days = retentionDays < Retention.MIN_DAYS ? Retention.MIN_DAYS : retentionDays;
    const cutoff = nowMs - days * DAY_MS;
    const auditCutoff = nowMs - Retention.AUDIT_DAYS * DAY_MS;
    const outboxCutoff = nowMs - Retention.OUTBOX_DAYS * DAY_MS;
    let removed = 0;

    // ① 会话超期。protectUnreported=true 时未上报记录绝对保留（合规红线）
    const keptSessions: SessionRecord[] = [];
    for (const r of this.sessions) {
      const expired = r.started_at < cutoff;
      const protectedRec = protectUnreported && r.reported === 0;
      if (expired && !protectedRec) {
        removed += 1;
        continue;
      }
      keptSessions.push(r);
    }
    this.sessions = keptSessions;

    // ② 会话条数超限（保留集合与被删集合同条件，未上报的不占名额）
    const keepCond: (r: SessionRecord) => boolean =
      (r: SessionRecord): boolean => (protectUnreported ? r.reported === 1 : true);
    const eligibleCount = this.sessions.filter(keepCond).length;
    if (eligibleCount > Retention.SESSION_ROWS) {
      const sorted = this.sessions.slice();
      sorted.sort((a: SessionRecord, b: SessionRecord): number => b.started_at - a.started_at);
      const keepSet = new Set<string>();
      let taken = 0;
      for (const r of sorted) {
        if (keepCond(r) && taken < Retention.SESSION_ROWS) {
          keepSet.add(r.session_id);
          taken += 1;
        }
      }
      const next: SessionRecord[] = [];
      for (const r of this.sessions) {
        if (keepCond(r) && !keepSet.has(r.session_id)) {
          removed += 1;
          continue;
        }
        next.push(r);
      }
      this.sessions = next;
    }

    // ③ 登录留痕：超期
    const keptLogins: LoginRecord[] = [];
    for (const r of this.logins) {
      if (r.ts < cutoff) {
        removed += 1;
        continue;
      }
      keptLogins.push(r);
    }
    this.logins = keptLogins;

    // ④ 审计事件：保留期较短（180 天，见 Retention.AUDIT_DAYS）
    const keptAudits: AuditLogEntry[] = [];
    for (const r of this.audits) {
      if (r.ts < auditCutoff) {
        removed += 1;
        continue;
      }
      keptAudits.push(r);
    }
    this.audits = keptAudits;

    // ⑤ 出队队列：失败项最长 7 天
    const keptOutbox: OutboxItem[] = [];
    for (const it of this.outbox) {
      if (it.created_at < outboxCutoff) {
        removed += 1;
        continue;
      }
      keptOutbox.push(it);
    }
    this.outbox = keptOutbox;

    return removed;
  }
}
