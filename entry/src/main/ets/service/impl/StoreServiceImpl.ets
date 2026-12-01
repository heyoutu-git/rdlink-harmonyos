/**
 * StoreServiceImpl —— RDB（@ohos.data.relationalStore）实现。
 *
 * ────────────────────────────────────────────────────────────
 *  三条必须遵守的实现纪律
 * ────────────────────────────────────────────────────────────
 *  ① **一律使用绑定参数**（`?` 占位 + bindArgs），禁止字符串拼接 SQL。
 *     留痕字段里有 hostname、alias、fail_reason 等自由文本，
 *     拼接即等于把注入面直接敞开。
 *
 *  ② **清理不得删除未上报记录**。见 cleanup() 内的显式说明。
 *
 *  ③ **安全等级取 S3**。库存的是账号↔设备关联关系与密文凭据，
 *     属个人信息，不能用默认等级。
 */

import { relationalStore } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { AuditLogEntry, LoginRecord, OutboxItem, Peer, PeerGroup, ServerProfile, SessionRecord, TrustedDevice } from '../../model/Records';
import { ErrCode, fail, toAppError } from '../../model/Types';
import { RDB_NAME, Retention, SCHEMA_VERSION } from '../../common/Constants';
import { IStoreService } from '../contract/IStoreService';
import { IClock, ILogger, IPrefBackend } from '../contract/IEnv';
import { LoginQuery, PageResult, SessionQuery } from '../contract/ServiceTypes';
import { MIGRATIONS, SESSION_CLEANUP_CONDITION } from './Schema';

const T_SESSION = 'session_record';
const T_LOGIN = 'login_record';
const T_AUDIT = 'audit_log';
const T_OUTBOX = 'audit_outbox';
const T_PEER = 'peer';
const T_GROUP = 'peer_group';
const T_PROFILE = 'server_profile';
const T_TRUSTED = 'trusted_device';

export class StoreServiceImpl implements IStoreService {
  private store: relationalStore.RdbStore | null = null;
  private readonly ctx: common.Context;
  private readonly log: ILogger;
  private readonly clock: IClock;
  private readonly pref: IPrefBackend;

  constructor(ctx: common.Context, log: ILogger, clock: IClock, pref: IPrefBackend) {
    this.ctx = ctx;
    this.log = log;
    this.clock = clock;
    this.pref = pref;
  }

  async init(): Promise<void> {
    if (this.store !== null) {
      return;
    }
    try {
      await this.pref.open();
      const cfg: relationalStore.StoreConfig = {
        name: RDB_NAME,
        securityLevel: relationalStore.SecurityLevel.S3
      };
      this.store = await relationalStore.getRdbStore(this.ctx, cfg);
      await this.migrate();
      this.log.info(`RDB 就绪: ${RDB_NAME}`, 'store');
    } catch (e) {
      throw toAppError(e, ErrCode.STORAGE);
    }
  }

  async close(): Promise<void> {
    await this.pref.flush();
    if (this.store !== null) {
      await this.store.close();
      this.store = null;
    }
  }

  // ─────────────────────────────────────────────────────────
  // 迁移
  // ─────────────────────────────────────────────────────────

  private db(): relationalStore.RdbStore {
    if (this.store === null) {
      throw fail(ErrCode.NOT_INITIALIZED, '存储未初始化，请先调用 init()');
    }
    return this.store;
  }

  private async migrate(): Promise<void> {
    const st = this.db();
    // 建表语句幂等，可安全重复执行（应用被强杀时迁移可能只跑了一半）
    for (const m of MIGRATIONS) {
      for (const sql of m.statements) {
        await st.executeSql(sql);
      }
    }
    const current = await this.readSchemaVersion();
    if (current < SCHEMA_VERSION) {
      // schema_version 单行表：先清后插，避免多行残留导致读取歧义
      await st.executeSql('DELETE FROM schema_version');
      await st.executeSql(
        'INSERT INTO schema_version (version, updated_at) VALUES (?, ?)',
        [SCHEMA_VERSION, this.clock.nowMs()]
      );
      this.log.info(`迁移完成: v${current} → v${SCHEMA_VERSION}`, 'store');
    }
  }

  private async readSchemaVersion(): Promise<number> {
    const st = this.db();
    const rs = await st.querySql('SELECT version FROM schema_version LIMIT 1', []);
    try {
      if (rs.goToNextRow()) {
        return rs.getLong(rs.getColumnIndex('version'));
      }
      return 0;
    } finally {
      rs.close();
    }
  }

  // ─────────────────────────────────────────────────────────
  // KV —— 委托给注入的 Preferences 后端（IPrefBackend）
  //
  // 这里刻意不缓存到内存 Map：Preferences 自身有内存缓存与异步落盘，
  // 再叠一层缓存会引入"两处状态、以谁为准"的问题，且登出清令牌时
  // 容易出现"内存已清、盘上还在"的隐患（FR-11-10 要求登出即失效）。
  // ─────────────────────────────────────────────────────────

  async getString(key: string, def: string): Promise<string> {
    return this.pref.getString(key, def);
  }

  async setString(key: string, value: string): Promise<void> {
    await this.pref.setString(key, value);
  }

  async getNumber(key: string, def: number): Promise<number> {
    return this.pref.getNumber(key, def);
  }

  async setNumber(key: string, value: number): Promise<void> {
    await this.pref.setNumber(key, value);
  }

  async getBoolean(key: string, def: boolean): Promise<boolean> {
    return this.pref.getBoolean(key, def);
  }

  async setBoolean(key: string, value: boolean): Promise<void> {
    await this.pref.setBoolean(key, value);
  }

  async remove(key: string): Promise<void> {
    await this.pref.remove(key);
  }

  // ─────────────────────────────────────────────────────────
  // 服务器配置
  // ─────────────────────────────────────────────────────────

  async listServerProfiles(): Promise<ServerProfile[]> {
    const rs = await this.db().querySql(
      'SELECT * FROM server_profile ORDER BY is_default DESC, id ASC', []);
    const out: ServerProfile[] = [];
    try {
      while (rs.goToNextRow()) {
        out.push(readServerProfile(rs));
      }
    } finally {
      rs.close();
    }
    return out;
  }

  async upsertServerProfile(p: ServerProfile): Promise<number> {
    const bucket: relationalStore.ValuesBucket = {
      'name': p.name,
      'id_server': p.id_server,
      'relay_server': p.relay_server,
      'server_key': p.server_key,
      'is_default': p.is_default,
      'created_at': p.created_at,
      'updated_at': this.clock.nowMs()
    };
    const st = this.db();
    if (p.id > 0) {
      const pred = new relationalStore.RdbPredicates(T_PROFILE);
      pred.equalTo('id', p.id);
      await st.update(bucket, pred);
      return p.id;
    }
    // 同名则覆盖（UNIQUE(name)），避免重复配置堆积
    const exist = await this.findProfileIdByName(p.name);
    if (exist > 0) {
      const pred = new relationalStore.RdbPredicates(T_PROFILE);
      pred.equalTo('id', exist);
      await st.update(bucket, pred);
      return exist;
    }
    const rowId = await st.insert(T_PROFILE, bucket);
    return rowId;
  }

  private async findProfileIdByName(name: string): Promise<number> {
    const rs = await this.db().querySql('SELECT id FROM server_profile WHERE name = ? LIMIT 1', [name]);
    try {
      return rs.goToNextRow() ? rs.getLong(rs.getColumnIndex('id')) : 0;
    } finally {
      rs.close();
    }
  }

  async deleteServerProfile(id: number): Promise<void> {
    const pred = new relationalStore.RdbPredicates(T_PROFILE);
    pred.equalTo('id', id);
    await this.db().delete(pred);
  }

  async getDefaultServerProfile(): Promise<ServerProfile | null> {
    const rs = await this.db().querySql(
      'SELECT * FROM server_profile ORDER BY is_default DESC, id ASC LIMIT 1', []);
    try {
      return rs.goToNextRow() ? readServerProfile(rs) : null;
    } finally {
      rs.close();
    }
  }

  async setDefaultServerProfile(id: number): Promise<void> {
    // 先把所有置 0 再置 1：单条 UPDATE 无法表达"唯一默认"
    const st = this.db();
    await st.executeSql('UPDATE server_profile SET is_default = 0');
    await st.executeSql('UPDATE server_profile SET is_default = 1, updated_at = ? WHERE id = ?',
      [this.clock.nowMs(), id]);
  }

  // ─────────────────────────────────────────────────────────
  // 会话留痕
  // ─────────────────────────────────────────────────────────

  async insertSession(rec: SessionRecord): Promise<void> {
    const bucket = sessionToBucket(rec);
    await this.db().insert(T_SESSION, bucket, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
  }

  async updateSession(rec: SessionRecord): Promise<void> {
    const pred = new relationalStore.RdbPredicates(T_SESSION);
    pred.equalTo('session_id', rec.session_id);
    const st = this.db();
    const rows = await st.update(sessionToBucket(rec), pred);
    if (rows === 0) {
      // 先写后连的落库若失败（如磁盘满），收尾时必须补写，不能静默丢记录
      this.log.warn(`会话收尾时未找到记录，改为插入: ${rec.session_id}`, 'store');
      await st.insert(T_SESSION, sessionToBucket(rec), relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
    }
  }

  /**
   * 会话主键改写（0.4.65，根治「最近连接成对重复」）。
   *
   * 背景：核心 connect() 恒返回自己的 sessionId，rekey 路径此前是
   * 「新键插入 + 旧键标 interrupted 终态」→ 每次连接稳定产生两条记录
   * （一条「未知/会话 ID 由核心重新指派」+ 一条真实），列表与导出全成对噪音。
   * 改为主键 UPDATE：同一条记录改挂新键，行数不变；audit_events 关联列同步，
   * 避免 CONNECT_START 事件指向已消失的旧键。
   *
   * 防御：新键已存在时抛错而非覆盖（理论不可达 —— rekey 前核心刚分配新键）；
   * 旧键不存在时静默幂等返回（重复 rekey / 收尾补写过的场景）。
   */
  async renameSessionKey(oldId: string, newId: string): Promise<void> {
    if (oldId === newId) {
      return;
    }
    const st = this.db();
    const dup = await this.getSession(newId);
    if (dup !== null) {
      throw new Error(`renameSessionKey: 目标键已存在 ${newId}`);
    }
    await st.executeSql(
      'UPDATE session_record SET session_id = ? WHERE session_id = ?', [newId, oldId]);
    await st.executeSql(
      'UPDATE audit_log SET session_id = ? WHERE session_id = ?', [newId, oldId]);
    this.log.info(`会话主键已改写 ${oldId} -> ${newId}`, 'store');
  }

  async getSession(sessionId: string): Promise<SessionRecord | null> {
    const rs = await this.db().querySql(
      'SELECT * FROM session_record WHERE session_id = ? LIMIT 1', [sessionId]);
    try {
      return rs.goToNextRow() ? readSession(rs) : null;
    } finally {
      rs.close();
    }
  }

  private buildSessionWhere(q: SessionQuery, localOnly: boolean): SqlFilter {
    const where: string[] = [];
    const args: relationalStore.ValueType[] = [];
    if (q.accountId.length > 0) {
      where.push('account_id = ?');
      args.push(q.accountId);
    }
    if (q.controllerId.length > 0) {
      where.push('controller_id = ?');
      args.push(q.controllerId);
    }
    if (q.controlledId.length > 0) {
      where.push('controlled_id = ?');
      args.push(q.controlledId);
    }
    if (q.fromMs > 0) {
      where.push('started_at >= ?');
      args.push(q.fromMs);
    }
    if (q.toMs > 0) {
      where.push('started_at <= ?');
      args.push(q.toMs);
    }
    if (q.linkType >= 0) {
      where.push('link_type = ?');
      args.push(q.linkType);
    }
    if (q.result >= 0) {
      where.push('result = ?');
      args.push(q.result);
    }
    if (q.onlyUnreported) {
      where.push('reported = 0');
    }
    // localOnly 语义保留位：未来接入服务端检索时用于区分数据来源
    void localOnly;
    const clause = where.length > 0 ? ` WHERE ${where.join(' AND ')}` : '';
    return { clause: clause, args: args };
  }

  async listSessions(q: SessionQuery, localOnly: boolean): Promise<PageResult<SessionRecord>> {
    const f = this.buildSessionWhere(q, localOnly);
    const st = this.db();
    const total = await countQuery(st, `SELECT COUNT(*) AS c FROM session_record${f.clause}`, f.args);

    const limit = q.limit > 0 ? q.limit : 50;
    const offset = q.offset > 0 ? q.offset : 0;
    const args = f.args.slice();
    args.push(limit);
    args.push(offset);

    const rs = await st.querySql(
      `SELECT * FROM session_record${f.clause} ORDER BY started_at DESC LIMIT ? OFFSET ?`, args);
    const items: SessionRecord[] = [];
    try {
      while (rs.goToNextRow()) {
        items.push(readSession(rs));
      }
    } finally {
      rs.close();
    }
    return { total: total, items: items };
  }

  async listUnreportedSessions(limit: number): Promise<SessionRecord[]> {
    const rs = await this.db().querySql(
      'SELECT * FROM session_record WHERE reported = 0 ORDER BY started_at ASC LIMIT ?',
      [limit > 0 ? limit : 100]);
    const out: SessionRecord[] = [];
    try {
      while (rs.goToNextRow()) {
        out.push(readSession(rs));
      }
    } finally {
      rs.close();
    }
    return out;
  }

  async markSessionsReported(sessionIds: string[]): Promise<void> {
    if (sessionIds.length === 0) {
      return;
    }
    const st = this.db();
    await st.beginTransaction();
    try {
      for (const id of sessionIds) {
        await st.executeSql('UPDATE session_record SET reported = 1 WHERE session_id = ?', [id]);
      }
      st.commit();
    } catch (e) {
      st.rollBack();
      throw toAppError(e, ErrCode.STORAGE);
    }
  }

  // ─────────────────────────────────────────────────────────
  // 登录留痕
  // ─────────────────────────────────────────────────────────

  async insertLogin(rec: LoginRecord): Promise<void> {
    const bucket: relationalStore.ValuesBucket = {
      'ts': rec.ts,
      'account_id': nullable(rec.account_id),
      'account_name': nullable(rec.account_name),
      'action': rec.action,
      'method': nullable(rec.method),
      'result': rec.result,
      'fail_reason': nullable(rec.fail_reason),
      'api_server': nullable(rec.api_server),
      'device_id': rec.device_id,
      'my_id': nullable(rec.my_id),
      'idem_key': rec.idemKey
    };
    // idem_key 唯一索引：重复补传直接忽略，实现幂等（FR-11-7）
    await this.db().insert(T_LOGIN, bucket, relationalStore.ConflictResolution.ON_CONFLICT_IGNORE);
  }

  async listLogins(q: LoginQuery): Promise<PageResult<LoginRecord>> {
    const where: string[] = [];
    const args: relationalStore.ValueType[] = [];
    if (q.accountId.length > 0) {
      where.push('account_id = ?');
      args.push(q.accountId);
    }
    if (q.action.length > 0) {
      where.push('action = ?');
      args.push(q.action);
    }
    if (q.fromMs > 0) {
      where.push('ts >= ?');
      args.push(q.fromMs);
    }
    if (q.toMs > 0) {
      where.push('ts <= ?');
      args.push(q.toMs);
    }
    if (q.result >= 0) {
      where.push('result = ?');
      args.push(q.result);
    }
    const clause = where.length > 0 ? ` WHERE ${where.join(' AND ')}` : '';
    const st = this.db();
    const total = await countQuery(st, `SELECT COUNT(*) AS c FROM login_record${clause}`, args);

    const limit = q.limit > 0 ? q.limit : 50;
    const offset = q.offset > 0 ? q.offset : 0;
    const pageArgs = args.slice();
    pageArgs.push(limit);
    pageArgs.push(offset);

    const rs = await st.querySql(
      `SELECT * FROM login_record${clause} ORDER BY ts DESC LIMIT ? OFFSET ?`, pageArgs);
    const items: LoginRecord[] = [];
    try {
      while (rs.goToNextRow()) {
        items.push(readLogin(rs));
      }
    } finally {
      rs.close();
    }
    return { total: total, items: items };
  }

  async hasLoginByIdem(idemKey: string): Promise<boolean> {
    const rs = await this.db().querySql(
      'SELECT id FROM login_record WHERE idem_key = ? LIMIT 1', [idemKey]);
    try {
      return rs.goToNextRow();
    } finally {
      rs.close();
    }
  }

  // ─────────────────────────────────────────────────────────
  // 审计事件
  // ─────────────────────────────────────────────────────────

  async appendAudit(entry: AuditLogEntry): Promise<void> {
    const bucket: relationalStore.ValuesBucket = {
      'ts': entry.ts,
      'event': entry.event,
      'session_id': nullable(entry.session_id),
      'account_id': nullable(entry.account_id),
      'role': entry.role,
      'peer_id': nullable(entry.peer_id),
      'peer_platform': nullable(entry.peer_platform),
      'link_type': entry.link_type === null ? null : entry.link_type,
      'detail': nullable(entry.detail)
    };
    await this.db().insert(T_AUDIT, bucket);
  }

  async listAuditEvents(limit: number, offset: number): Promise<PageResult<AuditLogEntry>> {
    const st = this.db();
    const total = await countQuery(st, 'SELECT COUNT(*) AS c FROM audit_log', []);
    const rs = await st.querySql(
      'SELECT * FROM audit_log ORDER BY ts DESC LIMIT ? OFFSET ?',
      [limit > 0 ? limit : 50, offset > 0 ? offset : 0]);
    const items: AuditLogEntry[] = [];
    try {
      while (rs.goToNextRow()) {
        items.push(readAudit(rs));
      }
    } finally {
      rs.close();
    }
    return { total: total, items: items };
  }

  // ─────────────────────────────────────────────────────────
  // 出队队列
  // ─────────────────────────────────────────────────────────

  async enqueueOutbox(item: OutboxItem): Promise<void> {
    const bucket: relationalStore.ValuesBucket = {
      'kind': item.kind,
      'payload': item.payload,
      'idempotency_key': item.idempotency_key,
      'created_at': item.created_at,
      'retry_count': item.retry_count,
      'last_error': nullable(item.last_error)
    };
    // 同一幂等键重复入队直接忽略 —— 幂等的第一道闸
    await this.db().insert(T_OUTBOX, bucket, relationalStore.ConflictResolution.ON_CONFLICT_IGNORE);
  }

  async peekOutbox(limit: number): Promise<OutboxItem[]> {
    const rs = await this.db().querySql(
      'SELECT * FROM audit_outbox ORDER BY seq ASC LIMIT ?', [limit > 0 ? limit : 100]);
    const out: OutboxItem[] = [];
    try {
      while (rs.goToNextRow()) {
        out.push({
          seq: rs.getLong(rs.getColumnIndex('seq')),
          kind: rs.getString(rs.getColumnIndex('kind')),
          payload: rs.getString(rs.getColumnIndex('payload')),
          idempotency_key: rs.getString(rs.getColumnIndex('idempotency_key')),
          created_at: rs.getLong(rs.getColumnIndex('created_at')),
          retry_count: rs.getLong(rs.getColumnIndex('retry_count')),
          last_error: readNullableString(rs, 'last_error')
        });
      }
    } finally {
      rs.close();
    }
    return out;
  }

  async deleteOutbox(seqs: number[]): Promise<void> {
    if (seqs.length === 0) {
      return;
    }
    const st = this.db();
    await st.beginTransaction();
    try {
      for (const s of seqs) {
        await st.executeSql('DELETE FROM audit_outbox WHERE seq = ?', [s]);
      }
      st.commit();
    } catch (e) {
      st.rollBack();
      throw toAppError(e, ErrCode.STORAGE);
    }
  }

  async bumpOutboxRetry(seq: number, reason: string): Promise<void> {
    await this.db().executeSql(
      'UPDATE audit_outbox SET retry_count = retry_count + 1, last_error = ? WHERE seq = ?',
      [truncate(reason, 255), seq]);
  }

  async countOutbox(): Promise<number> {
    return countQuery(this.db(), 'SELECT COUNT(*) AS c FROM audit_outbox', []);
  }

  // ─────────────────────────────────────────────────────────
  // 地址簿
  // ─────────────────────────────────────────────────────────

  async listPeers(): Promise<Peer[]> {
    const rs = await this.db().querySql(
      'SELECT * FROM peer ORDER BY is_fav DESC, last_connected_at DESC', []);
    const out: Peer[] = [];
    try {
      while (rs.goToNextRow()) {
        out.push({
          peer_id: rs.getString(rs.getColumnIndex('peer_id')),
          alias: readNullableString(rs, 'alias'),
          hostname: readNullableString(rs, 'hostname'),
          platform: readNullableString(rs, 'platform'),
          username: readNullableString(rs, 'username'),
          password_enc: readNullableBlob(rs, 'password_enc'),
          pwd_iv: readNullableBlob(rs, 'pwd_iv'),
          group_id: readNullableLong(rs, 'group_id'),
          is_fav: rs.getLong(rs.getColumnIndex('is_fav')),
          last_connected_at: readNullableLong(rs, 'last_connected_at'),
          created_at: rs.getLong(rs.getColumnIndex('created_at'))
        });
      }
    } finally {
      rs.close();
    }
    return out;
  }

  async upsertPeer(p: Peer): Promise<void> {
    const bucket: relationalStore.ValuesBucket = {
      'peer_id': p.peer_id,
      'alias': nullable(p.alias),
      'hostname': nullable(p.hostname),
      'platform': nullable(p.platform),
      'username': nullable(p.username),
      'password_enc': p.password_enc,
      'pwd_iv': p.pwd_iv,
      'group_id': p.group_id,
      'is_fav': p.is_fav,
      'last_connected_at': p.last_connected_at,
      'created_at': p.created_at
    };
    await this.db().insert(T_PEER, bucket, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
  }

  async deletePeer(peerId: string): Promise<void> {
    const pred = new relationalStore.RdbPredicates(T_PEER);
    pred.equalTo('peer_id', peerId);
    await this.db().delete(pred);
  }

  async listGroups(): Promise<PeerGroup[]> {
    const rs = await this.db().querySql('SELECT * FROM peer_group ORDER BY sort_order ASC, group_id ASC', []);
    const out: PeerGroup[] = [];
    try {
      while (rs.goToNextRow()) {
        out.push({
          group_id: rs.getLong(rs.getColumnIndex('group_id')),
          name: rs.getString(rs.getColumnIndex('name')),
          sort_order: rs.getLong(rs.getColumnIndex('sort_order'))
        });
      }
    } finally {
      rs.close();
    }
    return out;
  }

  async upsertGroup(g: PeerGroup): Promise<number> {
    const bucket: relationalStore.ValuesBucket = {
      'name': g.name,
      'sort_order': g.sort_order
    };
    const st = this.db();
    if (g.group_id > 0) {
      const pred = new relationalStore.RdbPredicates(T_GROUP);
      pred.equalTo('group_id', g.group_id);
      await st.update(bucket, pred);
      return g.group_id;
    }
    return st.insert(T_GROUP, bucket);
  }

  async deleteGroup(groupId: number): Promise<void> {
    const st = this.db();
    await st.beginTransaction();
    try {
      // 先解绑成员再删组，避免留下悬空 group_id
      await st.executeSql('UPDATE peer SET group_id = NULL WHERE group_id = ?', [groupId]);
      await st.executeSql('DELETE FROM peer_group WHERE group_id = ?', [groupId]);
      st.commit();
    } catch (e) {
      st.rollBack();
      throw toAppError(e, ErrCode.STORAGE);
    }
  }

  // ─────────────────────────────────────────────────────────
  // 可信设备
  // ─────────────────────────────────────────────────────────

  async listTrustedDevices(): Promise<TrustedDevice[]> {
    const rs = await this.db().querySql('SELECT * FROM trusted_device ORDER BY trusted_at DESC', []);
    const out: TrustedDevice[] = [];
    try {
      while (rs.goToNextRow()) {
        const hwid = rs.getBlob(rs.getColumnIndex('hwid'));
        out.push({
          hwid: hwid,
          peer_id: readNullableString(rs, 'peer_id'),
          name: readNullableString(rs, 'name'),
          platform: readNullableString(rs, 'platform'),
          trusted_at: rs.getLong(rs.getColumnIndex('trusted_at')),
          last_seen_at: readNullableLong(rs, 'last_seen_at')
        });
      }
    } finally {
      rs.close();
    }
    return out;
  }

  async upsertTrustedDevice(d: TrustedDevice): Promise<void> {
    const bucket: relationalStore.ValuesBucket = {
      'hwid': d.hwid,
      'peer_id': nullable(d.peer_id),
      'name': nullable(d.name),
      'platform': nullable(d.platform),
      'trusted_at': d.trusted_at,
      'last_seen_at': d.last_seen_at
    };
    await this.db().insert(T_TRUSTED, bucket, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
  }

  async revokeTrustedDevice(hwid: Uint8Array): Promise<void> {
    const pred = new relationalStore.RdbPredicates(T_TRUSTED);
    pred.equalTo('hwid', hwid);
    await this.db().delete(pred);
  }

  // ─────────────────────────────────────────────────────────
  // 保留期清理
  // ─────────────────────────────────────────────────────────

  /**
   * 按保留期清理过期数据。
   *
   * ⚠️⚠️ 合规红线：`session_record` 的清理条件**必须**包含 `reported = 1`。
   *      未上报的记录一旦被清理，离线期间的留痕就静默消失了 ——
   *      没有任何报错、没有日志，只有"审计时发现记录缺失"。
   *      条件常量集中在 Schema.ets 的 SESSION_CLEANUP_CONDITION，改这里就够。
   *
   * 行数上限同样只对已上报记录生效：不能因为"条数超了"就丢掉未上报的留痕。
   */
  async cleanup(nowMs: number, retentionDays: number, protectUnreported: boolean): Promise<number> {
    const days = retentionDays < Retention.MIN_DAYS ? Retention.MIN_DAYS : retentionDays;
    const cutoff = nowMs - days * 24 * 60 * 60 * 1000;
    const auditCutoff = nowMs - Retention.AUDIT_DAYS * 24 * 60 * 60 * 1000;
    const outboxCutoff = nowMs - Retention.OUTBOX_DAYS * 24 * 60 * 60 * 1000;
    const st = this.db();
    let removed = 0;

    // 会话的过期条件随上报开关而变（见 IStoreService.cleanup 的说明）
    const sessionCond = protectUnreported
      ? SESSION_CLEANUP_CONDITION
      : 'started_at < ?';
    const sessionKeepCond = protectUnreported
      ? 'reported = 1'
      : '1 = 1';

    await st.beginTransaction();
    try {
      // ① 会话：超期
      removed += await deleteRule(st,
        `SELECT COUNT(*) AS c FROM session_record WHERE ${sessionCond}`, [cutoff],
        `DELETE FROM session_record WHERE ${sessionCond}`, [cutoff]);

      // ② 会话：条数超限。保留集合与被删集合使用**同一个条件**，
      //    保证未上报记录既不会被删、也不会占用"保留名额"把它们挤掉。
      removed += await deleteRule(st,
        `SELECT COUNT(*) AS c FROM session_record
           WHERE ${sessionKeepCond} AND session_id NOT IN (
             SELECT session_id FROM session_record WHERE ${sessionKeepCond}
             ORDER BY started_at DESC LIMIT ?)`, [Retention.SESSION_ROWS],
        `DELETE FROM session_record
           WHERE ${sessionKeepCond} AND session_id NOT IN (
             SELECT session_id FROM session_record WHERE ${sessionKeepCond}
             ORDER BY started_at DESC LIMIT ?)`, [Retention.SESSION_ROWS]);

      // ③ 登录留痕：超期 + 超量
      removed += await deleteRule(st,
        'SELECT COUNT(*) AS c FROM login_record WHERE ts < ?', [cutoff],
        'DELETE FROM login_record WHERE ts < ?', [cutoff]);
      removed += await deleteRule(st,
        `SELECT COUNT(*) AS c FROM login_record WHERE id NOT IN (
           SELECT id FROM login_record ORDER BY ts DESC LIMIT ?)`, [Retention.LOGIN_ROWS],
        `DELETE FROM login_record WHERE id NOT IN (
           SELECT id FROM login_record ORDER BY ts DESC LIMIT ?)`, [Retention.LOGIN_ROWS]);

      // ④ 审计事件：保留期较短（180 天）
      removed += await deleteRule(st,
        'SELECT COUNT(*) AS c FROM audit_log WHERE ts < ?', [auditCutoff],
        'DELETE FROM audit_log WHERE ts < ?', [auditCutoff]);
      removed += await deleteRule(st,
        `SELECT COUNT(*) AS c FROM audit_log WHERE id NOT IN (
           SELECT id FROM audit_log ORDER BY ts DESC LIMIT ?)`, [Retention.AUDIT_ROWS],
        `DELETE FROM audit_log WHERE id NOT IN (
           SELECT id FROM audit_log ORDER BY ts DESC LIMIT ?)`, [Retention.AUDIT_ROWS]);

      // ⑤ 出队队列：失败项最长 7 天（成功项在 flush 成功时即删）
      removed += await deleteRule(st,
        'SELECT COUNT(*) AS c FROM audit_outbox WHERE created_at < ?', [outboxCutoff],
        'DELETE FROM audit_outbox WHERE created_at < ?', [outboxCutoff]);

      st.commit();
    } catch (e) {
      st.rollBack();
      throw toAppError(e, ErrCode.STORAGE);
    }
    if (removed > 0) {
      this.log.info(`保留期清理完成，删除 ${removed} 行（保留 ${days} 天）`, 'store');
    }
    return removed;
  }
}

// ─────────────────────────────────────────────────────────────
// 行读取与转换（集中在此，避免各处重复且口径不一）
// ─────────────────────────────────────────────────────────────

interface SqlFilter {
  clause: string;
  args: relationalStore.ValueType[];
}

function nullable(v: string | null): string | null {
  if (v === null) {
    return null;
  }
  const t = v.trim();
  return t.length === 0 ? null : t;
}

function truncate(s: string, max: number): string {
  return s.length <= max ? s : s.substring(0, max);
}

/**
 * 先数后删，返回真实删除行数。
 *
 * 为什么不能直接用 executeSql 的返回值：HarmonyOS RDB 的 `executeSql` 返回
 * `Promise<void>`，**拿不到 affected rows**。若像某些实现那样"执行成功即计 1"，
 * 清理日志会永远显示"删除 1 行"，把"其实什么都没删"伪装成正常 ——
 * 这在排查"留痕为何还在堆积"时是致命的误导。
 */
async function deleteRule(
  st: relationalStore.RdbStore,
  countSql: string,
  countArgs: relationalStore.ValueType[],
  delSql: string,
  delArgs: relationalStore.ValueType[]
): Promise<number> {
  const n = await countQuery(st, countSql, countArgs);
  if (n > 0) {
    await st.executeSql(delSql, delArgs);
  }
  return n;
}

async function countQuery(
  st: relationalStore.RdbStore,
  sql: string,
  args: relationalStore.ValueType[]
): Promise<number> {
  const rs = await st.querySql(sql, args);
  try {
    if (rs.goToNextRow()) {
      return rs.getLong(rs.getColumnIndex('c'));
    }
    return 0;
  } finally {
    rs.close();
  }
}

function readNullableString(rs: relationalStore.ResultSet, col: string): string | null {
  const i = rs.getColumnIndex(col);
  if (i < 0 || rs.isColumnNull(i)) {
    return null;
  }
  return rs.getString(i);
}

function readNullableLong(rs: relationalStore.ResultSet, col: string): number | null {
  const i = rs.getColumnIndex(col);
  if (i < 0 || rs.isColumnNull(i)) {
    return null;
  }
  return rs.getLong(i);
}

function readNullableBlob(rs: relationalStore.ResultSet, col: string): Uint8Array | null {
  const i = rs.getColumnIndex(col);
  if (i < 0 || rs.isColumnNull(i)) {
    return null;
  }
  return rs.getBlob(i);
}

function sessionToBucket(rec: SessionRecord): relationalStore.ValuesBucket {
  return {
    'session_id': rec.session_id,
    'direction': rec.direction,
    'account_id': nullable(rec.account_id),
    'controller_id': rec.controller_id,
    'controller_platform': nullable(rec.controller_platform),
    'controlled_id': rec.controlled_id,
    'controlled_platform': nullable(rec.controlled_platform),
    'controlled_hostname': nullable(rec.controlled_hostname),
    'link_type': rec.link_type,
    'started_at': rec.started_at,
    'ended_at': rec.ended_at,
    'duration_ms': rec.duration_ms,
    'result': rec.result,
    'fail_reason': nullable(rec.fail_reason),
    'local_ip_masked': nullable(rec.local_ip_masked),
    'remote_ip_masked': nullable(rec.remote_ip_masked),
    'reported': rec.reported
  };
}

function readSession(rs: relationalStore.ResultSet): SessionRecord {
  return {
    session_id: rs.getString(rs.getColumnIndex('session_id')),
    direction: rs.getLong(rs.getColumnIndex('direction')),
    account_id: readNullableString(rs, 'account_id'),
    controller_id: rs.getString(rs.getColumnIndex('controller_id')),
    controller_platform: readNullableString(rs, 'controller_platform'),
    controlled_id: rs.getString(rs.getColumnIndex('controlled_id')),
    controlled_platform: readNullableString(rs, 'controlled_platform'),
    controlled_hostname: readNullableString(rs, 'controlled_hostname'),
    link_type: readNullableLong(rs, 'link_type'),
    started_at: rs.getLong(rs.getColumnIndex('started_at')),
    ended_at: readNullableLong(rs, 'ended_at'),
    duration_ms: readNullableLong(rs, 'duration_ms'),
    result: rs.getLong(rs.getColumnIndex('result')),
    fail_reason: readNullableString(rs, 'fail_reason'),
    local_ip_masked: readNullableString(rs, 'local_ip_masked'),
    remote_ip_masked: readNullableString(rs, 'remote_ip_masked'),
    reported: rs.getLong(rs.getColumnIndex('reported'))
  };
}

function readLogin(rs: relationalStore.ResultSet): LoginRecord {
  return {
    id: rs.getLong(rs.getColumnIndex('id')),
    ts: rs.getLong(rs.getColumnIndex('ts')),
    account_id: readNullableString(rs, 'account_id'),
    account_name: readNullableString(rs, 'account_name'),
    action: rs.getString(rs.getColumnIndex('action')),
    method: readNullableString(rs, 'method'),
    result: rs.getLong(rs.getColumnIndex('result')),
    fail_reason: readNullableString(rs, 'fail_reason'),
    api_server: readNullableString(rs, 'api_server'),
    device_id: rs.getString(rs.getColumnIndex('device_id')),
    my_id: readNullableString(rs, 'my_id'),
    idemKey: readNullableString(rs, 'idem_key') ?? ''
  };
}

function readAudit(rs: relationalStore.ResultSet): AuditLogEntry {
  return {
    id: rs.getLong(rs.getColumnIndex('id')),
    ts: rs.getLong(rs.getColumnIndex('ts')),
    event: rs.getString(rs.getColumnIndex('event')),
    session_id: readNullableString(rs, 'session_id'),
    account_id: readNullableString(rs, 'account_id'),
    role: rs.getLong(rs.getColumnIndex('role')),
    peer_id: readNullableString(rs, 'peer_id'),
    peer_platform: readNullableString(rs, 'peer_platform'),
    link_type: readNullableLong(rs, 'link_type'),
    detail: readNullableString(rs, 'detail')
  };
}

function readServerProfile(rs: relationalStore.ResultSet): ServerProfile {
  return {
    id: rs.getLong(rs.getColumnIndex('id')),
    name: rs.getString(rs.getColumnIndex('name')),
    id_server: rs.getString(rs.getColumnIndex('id_server')),
    relay_server: readNullableString(rs, 'relay_server'),
    server_key: readNullableString(rs, 'server_key'),
    is_default: rs.getLong(rs.getColumnIndex('is_default')),
    created_at: rs.getLong(rs.getColumnIndex('created_at')),
    updated_at: rs.getLong(rs.getColumnIndex('updated_at'))
  };
}
