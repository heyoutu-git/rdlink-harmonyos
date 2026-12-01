/**
 * IStoreService —— 持久化门面（Preferences KV + RDB）。
 *
 * 为什么要有这一层：让 IAuditService / IConfigService 面向"存储契约"而非
 * 直接调 @ohos.data.relationalStore。收益有二：
 *   ① 单测无需真机即可跑全量留痕逻辑（用内存实现替换）；
 *   ② 将来若要换存储引擎（如换成 kv-store 或加密库），只改一个实现类。
 *
 * SL-4：所有方法一律异步，不暴露同步阻塞签名。
 */

import { Peer, PeerGroup, ServerProfile } from '../../model/Records';
import { LoginQuery, PageResult, SessionQuery } from './ServiceTypes';
import { AuditLogEntry, LoginRecord, OutboxItem, SessionRecord, TrustedDevice } from '../../model/Records';

export interface IStoreService {
  /** 初始化：打开库、执行迁移、创建索引。重复调用应幂等。 */
  init(): Promise<void>;

  /** 关闭库；App 退出时调用 */
  close(): Promise<void>;

  // ── KV（Preferences） ─────────────────────────────────────
  getString(key: string, def: string): Promise<string>;
  setString(key: string, value: string): Promise<void>;
  getNumber(key: string, def: number): Promise<number>;
  setNumber(key: string, value: number): Promise<void>;
  getBoolean(key: string, def: boolean): Promise<boolean>;
  setBoolean(key: string, value: boolean): Promise<void>;
  /** 删除单个键（登出时清令牌用） */
  remove(key: string): Promise<void>;

  // ── 服务器配置 ───────────────────────────────────────────
  listServerProfiles(): Promise<ServerProfile[]>;
  upsertServerProfile(p: ServerProfile): Promise<number>;
  deleteServerProfile(id: number): Promise<void>;
  getDefaultServerProfile(): Promise<ServerProfile | null>;
  setDefaultServerProfile(id: number): Promise<void>;

  // ── 会话留痕 ─────────────────────────────────────────────
  insertSession(rec: SessionRecord): Promise<void>;
  updateSession(rec: SessionRecord): Promise<void>;
  /**
   * 会话主键改写（0.4.65）：核心重指派 sessionId 时，把 beginSession 落下的
   * 那条记录整体改挂到核心的 session_id 上 —— **不删行、不新增行**（FR-11-3
   * 禁删，且成对插入会让最近连接全是噪音）。audit_events 的关联列一并改写。
   * 旧键不存在时静默返回（幂等）；新键已存在时抛错（理论不可达，防静默覆盖）。
   */
  renameSessionKey(oldId: string, newId: string): Promise<void>;
  getSession(sessionId: string): Promise<SessionRecord | null>;
  listSessions(q: SessionQuery, localOnly: boolean): Promise<PageResult<SessionRecord>>;
  listUnreportedSessions(limit: number): Promise<SessionRecord[]>;
  markSessionsReported(sessionIds: string[]): Promise<void>;

  // ── 登录留痕 ─────────────────────────────────────────────
  insertLogin(rec: LoginRecord): Promise<void>;
  listLogins(q: LoginQuery): Promise<PageResult<LoginRecord>>;
  /** 是否存在同 idem_key 的登录记录（用于补传幂等） */
  hasLoginByIdem(idemKey: string): Promise<boolean>;

  // ── 审计事件 ─────────────────────────────────────────────
  appendAudit(entry: AuditLogEntry): Promise<void>;
  listAuditEvents(limit: number, offset: number): Promise<PageResult<AuditLogEntry>>;

  // ── 出队队列 ─────────────────────────────────────────────
  enqueueOutbox(item: OutboxItem): Promise<void>;
  /** 取出待上报项（按 seq 升序，即入队顺序） */
  peekOutbox(limit: number): Promise<OutboxItem[]>;
  deleteOutbox(seqs: number[]): Promise<void>;
  /** 记录一次失败（retry_count+1、last_error 更新） */
  bumpOutboxRetry(seq: number, reason: string): Promise<void>;
  countOutbox(): Promise<number>;

  // ── 地址簿 ───────────────────────────────────────────────
  listPeers(): Promise<Peer[]>;
  upsertPeer(p: Peer): Promise<void>;
  deletePeer(peerId: string): Promise<void>;
  listGroups(): Promise<PeerGroup[]>;
  upsertGroup(g: PeerGroup): Promise<number>;
  deleteGroup(groupId: number): Promise<void>;

  // ── 可信设备 ─────────────────────────────────────────────
  listTrustedDevices(): Promise<TrustedDevice[]>;
  upsertTrustedDevice(d: TrustedDevice): Promise<void>;
  revokeTrustedDevice(hwid: Uint8Array): Promise<void>;

  /**
   * 按保留期清理。
   *
   * ⚠️ `reported = 0` 的会话记录是否受保护，取决于**上报功能是否开启**：
   *   · `protectUnreported = true`（上报开启）→ 未上报记录**绝不删除**
   *     （PRD §6.2「未上报的不清理」），否则离线期间的留痕会静默丢失，属合规红线；
   *   · `protectUnreported = false`（上报关闭）→ `reported` 字段无意义，
   *     一律按保留期清理。
   *
   * 这个参数是必需的，不是可选优化：若恒为 true，则"用户从不开启上报"的场景下
   * session_record 会无限增长且永远不清；若恒为 false，则离线留痕会丢。
   * 两种情况都不可接受，因此必须由调用方（IAuditService）按当前开关决定。
   */
  cleanup(nowMs: number, retentionDays: number, protectUnreported: boolean): Promise<number>;
}
