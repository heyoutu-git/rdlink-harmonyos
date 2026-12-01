/**
 * AuditServiceImpl —— 留痕、上报、导出（FR-11 客户端主体）。
 *
 * ════════════════════════════════════════════════════════════════
 *  实现上最关键的三个决策，先说明再上代码
 * ════════════════════════════════════════════════════════════════
 *
 * ① **先写后连**：beginSession 在真正发起连接之前就把记录落库。
 *    这样即使进程被系统杀掉（鸿蒙后台回收很激进），库里也留着一条
 *    result=中断 的记录 —— 而"连不上/被中断"恰恰是留痕最该回答的问题。
 *    代价是会有少量"其实连上了但没来得及收尾"的记录，这是有意接受的偏保守。
 *
 * ② **outbox 是唯一的待上报队列**：会话与登录都先入队再发送。
 *    不做"直连发送 + 失败再入队"的双路径，因为两条路径必然产生
 *    "这条到底发过没发过"的判断分歧。单队列 + 唯一幂等键 = 可推理。
 *    会话的 `reported` 列只作为"启动时补扫"的线索，不作为发送依据。
 *
 * ③ **终态失败必须出队**：服务端明确拒绝（rejected）或本地校验不过的条目，
 *    若继续留在队列里，会以指数退避永远重试，把队列撑爆且掩盖真实问题。
 *    处置：出队 + 写一条 `report_fail` 审计事件。这样"这条没上报成功"这个
 *    事实本身也被留痕了 —— 而不是静默重试到天荒地老。
 */

import { AuditEvent, AuditRole, ExportFormat, LinkType, LoginAction, LoginResult, OutboxKind, SessionResult } from '../../model/Enums';
import { AuditLogEntry, LoginRecord, OutboxItem, SessionRecord, newAuditEntry, newLoginRecord, newSessionRecord, computeDurationMs } from '../../model/Records';
import { ErrCode, fail, toAppError } from '../../model/Types';
import { ConsoleApi, FieldLimit, NetTimeout, PrefKey, Retention } from '../../common/Constants';
import { csvSafe, maskAccountName, maskIp, maskServerAddr } from '../../common/Mask';
import { msToIso } from '../../common/Time';
import {
  BatchResponse,
  ItemStatus,
  LoginBatchRequest,
  LoginReportItem,
  SessionBatchRequest,
  SessionReportItem,
  toLoginReportItem,
  toSessionReportItem,
  validateLoginReportItem,
  validateSessionReportItem
} from '../../model/Dto';
import { IClock, IHttpClient, IIdGen, ILogger, HttpResponse } from '../contract/IEnv';
import { IAccountService } from '../contract/IAccountService';
import { IAuditService } from '../contract/IAuditService';
import { IConfigService } from '../contract/IConfigService';
import { IStoreService } from '../contract/IStoreService';
import {
  CoreSessionEndEvent,
  CoreSessionStartEvent,
  ExportOptions,
  ExportResult,
  ITokenSource,
  LoginQuery,
  PageResult,
  ReportOutcome,
  SessionQuery,
  emptyReportOutcome
} from '../contract/ServiceTypes';

/** 出队单批上限（对齐服务端 MaxBatchItems） */
const MAX_BATCH = FieldLimit.BATCH_ITEMS;

export class AuditServiceImpl implements IAuditService {
  private readonly store: IStoreService;
  private readonly cfg: IConfigService;
  private readonly http: IHttpClient;
  private readonly log: ILogger;
  private readonly clock: IClock;
  private readonly ids: IIdGen;
  /** 延迟注入，避免构造期循环依赖 */
  private tokens: ITokenSource | null = null;
  private account: IAccountService | null = null;

  constructor(
    store: IStoreService,
    cfg: IConfigService,
    http: IHttpClient,
    log: ILogger,
    clock: IClock,
    ids: IIdGen
  ) {
    this.store = store;
    this.cfg = cfg;
    this.http = http;
    this.log = log;
    this.clock = clock;
    this.ids = ids;
  }

  /** 由 Bootstrap 在装配完成后调用 */
  setTokenSource(tokens: ITokenSource): void {
    this.tokens = tokens;
  }

  setAccountService(account: IAccountService): void {
    this.account = account;
  }

  async init(): Promise<void> {
    // 启动补扫：把"因进程被杀而没来得及入队"的会话补进队列。
    // 这是一致性兜底，不是主路径 —— 主路径在 finishSession 里就已入队。
    await this.enqueueUnreportedSessions();
  }

  isEnabled(): boolean {
    return this.cfg.current().auditEnabled;
  }

  isReportEnabled(): boolean {
    return this.cfg.current().auditReportEnabled;
  }

  // ─────────────────────────────────────────────────────────
  // 会话留痕
  // ─────────────────────────────────────────────────────────

  async beginSession(ev: CoreSessionStartEvent): Promise<string> {
    if (!this.isEnabled()) {
      return ev.sessionId;
    }
    const sessionId = ev.sessionId.length > 0 ? ev.sessionId : this.ids.sessionId();
    const now = this.clock.nowMs();
    const myId = await this.cfg.myId();
    const platform = await this.myPlatform();

    const rec = newSessionRecord(
      sessionId,
      myId,
      platform,
      ev.controlledId,
      ev.startedAt > 0 ? ev.startedAt : now,
      await this.currentAccountId()
    );
    await this.store.insertSession(rec);
    await this.store.appendAudit(newAuditEntry(
      now, AuditEvent.CONNECT_START, AuditRole.CONTROLLER,
      sessionId, rec.account_id, ev.controlledId, null));
    this.log.info(`会话留痕已落库（先写后连）: ${sessionId}`, 'audit');
    return sessionId;
  }

  /** 核心重指派 sessionId：同一条记录改挂新键（0.4.65，不再产生成对记录） */
  async renameSession(oldId: string, newId: string): Promise<void> {
    if (!this.isEnabled()) {
      return;
    }
    await this.store.renameSessionKey(oldId, newId);
  }

  async finishSession(ev: CoreSessionEndEvent): Promise<void> {
    if (!this.isEnabled()) {
      return;
    }
    const now = this.clock.nowMs();
    const existing = await this.store.getSession(ev.sessionId);
    const maskOn = this.cfg.current().auditMaskIp;

    // 对端信息缺失时保持 null，**不填空串、不伪造**（FR-11-2）。
    const rec: SessionRecord = existing === null
      ? newSessionRecord(
          ev.sessionId,
          await this.cfg.myId(),
          await this.myPlatform(),
          ev.controlledId,
          now,
          await this.currentAccountId())
      : existing;

    if (ev.controlledId.length > 0) {
      rec.controlled_id = ev.controlledId;
    }
    rec.controlled_platform = ev.controlledPlatform.length > 0 ? ev.controlledPlatform : rec.controlled_platform;
    rec.controlled_hostname = ev.controlledHostname.length > 0 ? ev.controlledHostname : rec.controlled_hostname;
    rec.link_type = ev.linkType as number;
    rec.ended_at = now;
    rec.duration_ms = computeDurationMs(rec.started_at, now);
    rec.result = ev.result as number;
    rec.fail_reason = ev.failReason.length > 0 ? truncate(ev.failReason, FieldLimit.REASON) : null;
    rec.local_ip_masked = maskOn ? maskIp(ev.localIp) : truncate(ev.localIp, FieldLimit.IP);
    rec.remote_ip_masked = maskOn ? maskIp(ev.remoteIp) : truncate(ev.remoteIp, FieldLimit.IP);
    rec.reported = 0;

    await this.store.updateSession(rec);
    await this.store.appendAudit(newAuditEntry(
      now,
      ev.result === SessionResult.SUCCESS ? AuditEvent.DISCONNECT : AuditEvent.CONNECT_OK,
      AuditRole.CONTROLLER,
      ev.sessionId,
      rec.account_id,
      rec.controlled_id,
      sessionLinkDetail(rec.link_type, resultext(ev.result as SessionResult), rec.duration_ms)));

    // 入队 + 触发一次上报（未登录/未开启上报时，flush 会安全跳过并保留队列）
    await this.enqueueSession(rec);
    await this.flushOutbox();
  }

  // ─────────────────────────────────────────────────────────
  // 登录留痕
  // ─────────────────────────────────────────────────────────

  async recordLogin(
    action: string,
    result: number,
    accountId: string,
    accountName: string,
    failReason: string,
    apiServer: string
  ): Promise<void> {
    if (!this.isEnabled()) {
      return;
    }
    const now = this.clock.nowMs();
    const deviceId = await this.store.getString(PrefKey.APP_UUID, '');
    const myId = await this.cfg.myId();
    // 幂等键：不含时间毫秒的随机性，同一次动作重放得到同一个键 → 补传不重复
    const idem = `${deviceId}|${myId}|${action}|${now}`;

    const rec = newLoginRecord(
      now,
      action as LoginAction,
      result === 0 ? LoginResult.OK : LoginResult.FAIL,
      deviceId.length > 0 ? deviceId : 'unknown-device',
      accountId.length > 0 ? accountId : null,
      maskAccountName(accountName),
      idem
    );
    rec.my_id = myId.length > 0 ? myId : null;
    rec.fail_reason = failReason.length > 0 ? truncate(failReason, FieldLimit.REASON) : null;
    rec.api_server = apiServer.length > 0 ? maskServerAddr(apiServer) : null;

    await this.store.insertLogin(rec);
    await this.store.appendAudit(newAuditEntry(
      now,
      action === (LoginAction.LOGIN as string) ? AuditEvent.LOGIN
        : (action === (LoginAction.LOGOUT as string) ? AuditEvent.LOGOUT : AuditEvent.LOGIN_FAIL),
      AuditRole.CONTROLLER,
      null,
      rec.account_id,
      null,
      rec.fail_reason));

    // 登录留痕的"待上报"状态只能靠 outbox 表达（login_record 无 reported 列，
    // 这是 PRD §6.2 的既定设计），因此这里必须入队。
    if (this.isReportEnabled()) {
      await this.store.enqueueOutbox({
        seq: 0,
        kind: OutboxKind.LOGIN as string,
        payload: JSON.stringify(toLoginReportItem(rec, idem)),
        idempotency_key: `login:${idem}`,
        created_at: now,
        retry_count: 0,
        last_error: null
      });
    }
  }

  // ─────────────────────────────────────────────────────────
  // 上报
  // ─────────────────────────────────────────────────────────

  async reportNow(): Promise<ReportOutcome> {
    const outcome = emptyReportOutcome();
    if (!this.isReportEnabled()) {
      outcome.skipped = true;
      return outcome;
    }
    await this.enqueueUnreportedSessions();
    return this.flushOutbox();
  }

  async flushOutbox(): Promise<ReportOutcome> {
    const outcome = emptyReportOutcome();
    if (!this.isReportEnabled()) {
      outcome.skipped = true;
      return outcome;
    }
    if (this.tokens === null || !this.tokens.isLoggedIn()) {
      // 降级：未登录时不发、**也不报错**（FR-11-5 要求核心功能不受阻），
      // 队列原样保留，等登录后自然补传。
      outcome.skipped = true;
      return outcome;
    }

    const pending = await this.store.peekOutbox(MAX_BATCH);
    if (pending.length === 0) {
      return outcome;
    }

    const sessions: OutboxItem[] = [];
    const logins: OutboxItem[] = [];
    for (const it of pending) {
      if (it.kind === (OutboxKind.SESSION as string)) {
        sessions.push(it);
      } else if (it.kind === (OutboxKind.LOGIN as string)) {
        logins.push(it);
      }
    }

    outcome.attempted = pending.length;
    if (sessions.length > 0) {
      await this.flushBatch(sessions, OutboxKind.SESSION, outcome);
    }
    if (logins.length > 0) {
      await this.flushBatch(logins, OutboxKind.LOGIN, outcome);
    }
    return outcome;
  }

  /**
   * 发送一批同类条目。
   *
   * 逐条结果的语义（与服务端契约一致）：
   *   · created / updated → 服务端已接收 → 出队 + 会话置 reported=1
   *   · rejected          → **终态**：出队 + 记 report_fail 审计事件
   *   · 传输失败 / 5xx    → 可重试：留队 + retry_count+1
   *   · 4xx（非 401）     → 终态：请求本身有问题，重试无意义
   */
  private async flushBatch(
    items: OutboxItem[],
    kind: OutboxKind,
    outcome: ReportOutcome
  ): Promise<void> {
    const token = await this.tokensOrThrow();
    const apiUrl = this.cfg.current().auditReportEnabled ? await this.apiUrl() : '';
    if (apiUrl.length === 0) {
      outcome.skipped = true;
      return;
    }

    // 本地预校验：把注定被拒的条目直接判终态，省一次无意义的网络往返
    const sendable: OutboxItem[] = [];
    const seqs: number[] = [];
    for (const it of items) {
      const problems = this.prevalidate(it, kind);
      if (problems.length > 0) {
        await this.terminateItem(it, `本地校验未通过: ${problems.join('; ')}`);
        outcome.rejected += 1;
        continue;
      }
      sendable.push(it);
      seqs.push(it.seq);
    }
    if (sendable.length === 0) {
      return;
    }

    /* 单个请求内 index 与 sendable 下标一一对应 */
    const body = this.buildBody(sendable, kind);
    const path = kind === OutboxKind.SESSION ? ConsoleApi.REPORT_SESSIONS : ConsoleApi.REPORT_LOGINS;

    let resp: HttpResponse;
    try {
      resp = await this.http.send({
        method: 'POST',
        url: `${trimEnd(apiUrl)}${path}`,
        headers: {
          'Content-Type': 'application/json',
          'Accept': 'application/json',
          'Authorization': `Bearer ${token}`
        },
        body: body,
        timeoutMs: NetTimeout.HTTP_MS
      });
    } catch (e) {
      // 抛异常（非返回体错误）= 传输层失败 = 可重试
      const msg = toAppError(e).message;
      await this.markRetryable(sendable, msg);
      outcome.retryable += sendable.length;
      return;
    }

    if (resp.transportFailed) {
      await this.markRetryable(sendable, resp.transportError);
      outcome.retryable += sendable.length;
      return;
    }
    if (resp.status === 401) {
      // 令牌失效：不算条目的错，整批留队；登录态由上层失效处理
      await this.markRetryable(sendable, '令牌失效(401)');
      outcome.retryable += sendable.length;
      return;
    }
    if (resp.status >= 500) {
      await this.markRetryable(sendable, `服务端错误(${resp.status})`);
      outcome.retryable += sendable.length;
      return;
    }
    if (resp.status >= 400) {
      // 4xx：请求形态问题，重试无用 → 整批判终态
      for (const it of sendable) {
        await this.terminateItem(it, `服务端拒绝(${resp.status})`);
      }
      outcome.rejected += sendable.length;
      return;
    }

    const okSeqs: number[] = [];
    const okSessionIds: string[] = [];
    const handled = new Set<number>();

    const parsed = parseBatchResponse(resp.body);
    if (parsed === null) {
      // 200 但响应体不合契约：宁可留队重试，也不能当作成功删掉
      await this.markRetryable(sendable, '响应体解析失败');
      outcome.retryable += sendable.length;
      return;
    }

    for (const r of parsed.results) {
      if (r.index < 0 || r.index >= sendable.length) {
        continue;
      }
      const it = sendable[r.index];
      handled.add(r.index);
      if (r.status === (ItemStatus.CREATED as string)) {
        outcome.created += 1;
        okSeqs.push(it.seq);
        if (kind === OutboxKind.SESSION && it.idempotency_key.length > 0) {
          okSessionIds.push(it.idempotency_key);
        }
      } else if (r.status === (ItemStatus.UPDATED as string)) {
        outcome.updated += 1;
        okSeqs.push(it.seq);
        if (kind === OutboxKind.SESSION && it.idempotency_key.length > 0) {
          okSessionIds.push(it.idempotency_key);
        }
      } else {
        outcome.rejected += 1;
        await this.terminateItem(it, r.error === undefined ? '服务端拒绝' : r.error);
      }
    }

    // 服务端未回结果的条目视为可重试（不能默认成功）
    for (let i = 0; i < sendable.length; i++) {
      if (!handled.has(i)) {
        await this.store.bumpOutboxRetry(sendable[i].seq, '响应缺少该条结果');
        outcome.retryable += 1;
      }
    }

    if (okSeqs.length > 0) {
      await this.store.deleteOutbox(okSeqs);
      if (okSessionIds.length > 0) {
        await this.store.markSessionsReported(okSessionIds);
      }
    }
  }

  private async tokensOrThrow(): Promise<string> {
    if (this.tokens === null) {
      throw fail(ErrCode.NOT_LOGGED_IN, '令牌源未装配');
    }
    return this.tokens.token();
  }

  private prevalidate(it: OutboxItem, kind: OutboxKind): string[] {
    try {
      if (kind === OutboxKind.SESSION) {
        const item = JSON.parse(it.payload) as SessionReportItem;
        return validateSessionReportItem(item);
      }
      const item = JSON.parse(it.payload) as LoginReportItem;
      return validateLoginReportItem(item);
    } catch (e) {
      return ['payload 不是合法 JSON'];
    }
  }

  private buildBody(items: OutboxItem[], kind: OutboxKind): string {
    if (kind === OutboxKind.SESSION) {
      const arr: SessionReportItem[] = [];
      for (const it of items) {
        arr.push(JSON.parse(it.payload) as SessionReportItem);
      }
      const req: SessionBatchRequest = { items: arr };
      return JSON.stringify(req);
    }
    const arr: LoginReportItem[] = [];
    for (const it of items) {
      arr.push(JSON.parse(it.payload) as LoginReportItem);
    }
    const req: LoginBatchRequest = { items: arr };
    return JSON.stringify(req);
  }

  private async markRetryable(items: OutboxItem[], reason: string): Promise<void> {
    for (const it of items) {
      await this.store.bumpOutboxRetry(it.seq, truncate(reason, 255));
    }
  }

  /**
   * 终态失败：出队 + 留一条 report_fail 审计事件。
   *
   * 为什么不留在队列里继续重试：见文件头 ③。
   * 为什么仍要写审计事件：否则"这条记录上报失败了"这个事实本身没有任何痕迹，
   * 事后审计只会看到"记录缺失"而不知道为什么。
   */
  private async terminateItem(it: OutboxItem, reason: string): Promise<void> {
    await this.store.deleteOutbox([it.seq]);
    await this.store.appendAudit(newAuditEntry(
      this.clock.nowMs(),
      AuditEvent.REPORT_FAIL,
      AuditRole.CONTROLLER,
      it.kind === (OutboxKind.SESSION as string) ? it.idempotency_key : null,
      null,
      null,
      truncate(`${it.kind}: ${reason}`, FieldLimit.REASON)));
    this.log.warn(`上报终态失败，已出队: ${it.idempotency_key} — ${reason}`, 'audit');
  }

  async pendingCount(): Promise<number> {
    return this.store.countOutbox();
  }

  // ─────────────────────────────────────────────────────────
  // 入队
  // ─────────────────────────────────────────────────────────

  private async enqueueSession(rec: SessionRecord): Promise<void> {
    if (!this.isReportEnabled()) {
      return;
    }
    const deviceId = await this.store.getString(PrefKey.APP_UUID, '');
    const item = toSessionReportItem(rec, deviceId);
    await this.store.enqueueOutbox({
      seq: 0,
      kind: OutboxKind.SESSION as string,
      payload: JSON.stringify(item),
      // 幂等键 = session_id，与服务端 PK 一致（FR-11-7）
      idempotency_key: rec.session_id,
      created_at: this.clock.nowMs(),
      retry_count: 0,
      last_error: null
    });
  }

  /** 启动补扫：把未上报的会话补进队列（唯一键冲突会自动忽略） */
  private async enqueueUnreportedSessions(): Promise<void> {
    if (!this.isReportEnabled()) {
      return;
    }
    const rows = await this.store.listUnreportedSessions(MAX_BATCH);
    for (const r of rows) {
      await this.enqueueSession(r);
    }
  }

  // ─────────────────────────────────────────────────────────
  // 检索（只读；**不提供单条删除**，FR-11-3）
  // ─────────────────────────────────────────────────────────

  async querySessions(q: SessionQuery): Promise<PageResult<SessionRecord>> {
    return this.store.listSessions(q, true);
  }

  async queryLogins(q: LoginQuery): Promise<PageResult<LoginRecord>> {
    return this.store.listLogins(q);
  }

  async queryAuditEvents(limit: number, offset: number): Promise<PageResult<AuditLogEntry>> {
    return this.store.listAuditEvents(limit, offset);
  }

  // ─────────────────────────────────────────────────────────
  // 导出
  // ─────────────────────────────────────────────────────────

  async exportSessions(opts: ExportOptions): Promise<ExportResult> {
    const content = opts.format === ExportFormat.JSON
      ? await this.buildSessionsJson(opts)
      : await this.buildSessionsCsv(opts.maskIp, opts.fromMs, opts.toMs, Retention.SESSION_ROWS);
    return { uri: opts.targetUri, rowCount: countRows(content), bytes: utf8LenOf(content), content };
  }

  async exportLogins(opts: ExportOptions): Promise<ExportResult> {
    const content = opts.format === ExportFormat.JSON
      ? await this.buildLoginsJson(opts)
      : await this.buildLoginsCsv(opts.maskIp, opts.fromMs, opts.toMs, Retention.LOGIN_ROWS);
    return { uri: opts.targetUri, rowCount: countRows(content), bytes: utf8LenOf(content), content };
  }

  /**
   * 生成会话 CSV 全文。
   *
   * 两个必做的防护，缺一不可：
   *   · **CSV 公式注入**：hostname / alias / fail_reason 都是自由文本，
   *     以 = + - @ 开头会被 Excel 当公式执行 → 每个字段过 csvSafe；
   *   · **UTF-8 BOM**：不加 BOM，Excel 打开中文会乱码，
   *     导出给监管方看的东西乱码等于没导。
   */
  async buildSessionsCsv(maskIp0: boolean, fromMs: number, toMs: number, limit: number): Promise<string> {
    const q: SessionQuery = {
      limit: limit > 0 ? limit : Retention.SESSION_ROWS,
      offset: 0,
      accountId: '',
      controllerId: '',
      controlledId: '',
      fromMs: fromMs,
      toMs: toMs,
      linkType: -1,
      result: -1,
      onlyUnreported: false
    };
    const page = await this.store.listSessions(q, true);

    const lines: string[] = [];
    lines.push(SESSION_CSV_HEADER.join(','));
    for (const r of page.items) {
      const rows: string[] = [
        csvSafe(r.session_id),
        `${r.direction}`,
        csvSafe(r.account_id ?? ''),
        csvSafe(r.controller_id),
        csvSafe(r.controller_platform ?? ''),
        csvSafe(r.controlled_id),
        csvSafe(r.controlled_platform ?? ''),
        csvSafe(r.controlled_hostname ?? ''),
        linkTypeText(r.link_type),
        `${r.started_at}`,
        msToIso(r.started_at),
        r.ended_at === null ? '' : `${r.ended_at}`,
        r.duration_ms === null ? '' : `${r.duration_ms}`,
        r.duration_ms === null ? '' : (r.duration_ms / 1000).toFixed(1),
        resultText(r.result),
        csvSafe(r.fail_reason ?? ''),
        // 打码只能"更严"，不能"更松" —— 明文 IP 从未落盘（§6.8 设计使然），
        // 因此关闭打码选项时输出的是库里已存的值，无法还原真实 IP。
        // 这一点在"关于页 / 留痕告知"里必须对用户讲清楚（FR-11-11）。
        csvSafe(maskIp0 ? maskIp(r.local_ip_masked ?? '') : (r.local_ip_masked ?? '')),
        csvSafe(maskIp0 ? maskIp(r.remote_ip_masked ?? '') : (r.remote_ip_masked ?? '')),
        r.reported === 1 ? '1' : '0'
      ];
      lines.push(rows.join(','));
    }
    return `${CSV_BOM}${lines.join('\r\n')}\r\n`;
  }

  async buildLoginsCsv(maskIp0: boolean, fromMs: number, toMs: number, limit: number): Promise<string> {
    const q: LoginQuery = {
      limit: limit > 0 ? limit : Retention.LOGIN_ROWS,
      offset: 0,
      accountId: '',
      action: '',
      fromMs: fromMs,
      toMs: toMs,
      result: -1
    };
    const page = await this.store.listLogins(q);

    const lines: string[] = [];
    lines.push(LOGIN_CSV_HEADER.join(','));
    for (const r of page.items) {
      lines.push([
        `${r.ts}`,
        msToIso(r.ts),
        csvSafe(r.account_id ?? ''),
        csvSafe(r.account_name ?? ''),
        csvSafe(r.action),
        csvSafe(r.method ?? ''),
        r.result === 0 ? '0' : '1',
        csvSafe(r.fail_reason ?? ''),
        csvSafe(maskIp0 ? maskServerAddr(r.api_server ?? '') : (r.api_server ?? '')),
        csvSafe(r.device_id),
        csvSafe(r.my_id ?? '')
      ].join(','));
    }
    return `${CSV_BOM}${lines.join('\r\n')}\r\n`;
  }

  private async buildSessionsJson(opts: ExportOptions): Promise<string> {
    const q: SessionQuery = {
      limit: Retention.SESSION_ROWS,
      offset: 0,
      accountId: '',
      controllerId: '',
      controlledId: '',
      fromMs: opts.fromMs,
      toMs: opts.toMs,
      linkType: -1,
      result: -1,
      onlyUnreported: false
    };
    const page = await this.store.listSessions(q, true);
    // 直接序列化领域对象：字段名即 PRD §6.2 口径，无需二次映射
    return JSON.stringify({ total: page.total, items: page.items }, null, 2);
  }

  private async buildLoginsJson(opts: ExportOptions): Promise<string> {
    const q: LoginQuery = {
      limit: Retention.LOGIN_ROWS,
      offset: 0,
      accountId: '',
      action: '',
      fromMs: opts.fromMs,
      toMs: opts.toMs,
      result: -1
    };
    const page = await this.store.listLogins(q);
    return JSON.stringify({ total: page.total, items: page.items }, null, 2);
  }

  // ─────────────────────────────────────────────────────────
  // 清理
  // ─────────────────────────────────────────────────────────

  async cleanup(): Promise<number> {
    const snap = this.cfg.current();
    const days = snap.auditRetentionDays < Retention.MIN_DAYS ? Retention.MIN_DAYS : snap.auditRetentionDays;
    return this.store.cleanup(this.clock.nowMs(), days, snap.auditReportEnabled);
  }

  // ─────────────────────────────────────────────────────────
  // 内部小工具
  // ─────────────────────────────────────────────────────────

  private async apiUrl(): Promise<string> {
    if (this.account !== null) {
      return this.account.state().apiUrl;
    }
    return this.store.getString(PrefKey.ACCOUNT_API_URL, '');
  }

  private async currentAccountId(): Promise<string | null> {
    if (this.account !== null) {
      const id = this.account.state().accountId;
      return id.length > 0 ? id : null;
    }
    const id = await this.store.getString(PrefKey.ACCOUNT_USER_ID, '');
    return id.length > 0 ? id : null;
  }

  private async myPlatform(): Promise<string> {
    // 平台标识统一为 harmony（与两端口径约定一致，不写具体机型）
    return 'harmony';
  }
}

// ─────────────────────────────────────────────────────────────
// 模块级工具
// ─────────────────────────────────────────────────────────────

const CSV_BOM = '\uFEFF';

const SESSION_CSV_HEADER: string[] = [
  'session_id', 'direction', 'account_id', 'controller_id', 'controller_platform',
  'controlled_id', 'controlled_platform', 'controlled_hostname', 'link_type',
  'started_at', 'started_iso', 'ended_at', 'duration_ms', 'duration_s',
  'result', 'fail_reason', 'local_ip_masked', 'remote_ip_masked', 'reported'
];

const LOGIN_CSV_HEADER: string[] = [
  'ts', 'ts_iso', 'account_id', 'account_name', 'action', 'method',
  'result', 'fail_reason', 'api_server', 'device_id', 'my_id'
];

function trimEnd(s: string): string {
  let e = s.length;
  while (e > 0 && s.charAt(e - 1) === '/') {
    e--;
  }
  return s.substring(0, e);
}

function truncate(s: string, max: number): string {
  return s.length <= max ? s : s.substring(0, max);
}

function resultext(r: SessionResult): string {
  if (r === SessionResult.SUCCESS) {
    return '成功';
  }
  return r === SessionResult.FAILURE ? '失败' : '中断';
}

function resultText(code: number): string {
  if (code === (SessionResult.SUCCESS as number)) {
    return 'success';
  }
  return code === (SessionResult.FAILURE as number) ? 'failure' : 'interrupted';
}

function linkTypeText(v: number | null): string {
  if (v === null) {
    return '';
  }
  if (v === (LinkType.DIRECT as number)) {
    return 'direct';
  }
  return v === (LinkType.RELAY as number) ? 'relay' : 'unknown';
}

function sessionLinkDetail(link: number | null, result: string, durationMs: number | null): string {
  const lt = linkTypeText(link);
  const d = durationMs === null ? '' : `, ${(durationMs / 1000).toFixed(1)}s`;
  return `link=${lt.length > 0 ? lt : 'n/a'}, result=${result}${d}`;
}

/** 毫秒 → ISO 8601（实现见 common/Time.ets；此处保留转发以便本文件内直用） */

/** 解析 BatchResponse；结构不合契约返回 null（调用方据此判为可重试） */
export function parseBatchResponse(body: string): BatchResponse | null {
  try {
    const obj = JSON.parse(body) as BatchResponse;
    if (obj === null || obj === undefined) {
      return null;
    }
    if (!Array.isArray(obj.results)) {
      return null;
    }
    return obj;
  } catch (e) {
    return null;
  }
}

function countRows(csv: string): number {
  let n = 0;
  for (let i = 0; i < csv.length; i++) {
    if (csv.charAt(i) === '\n') {
      n++;
    }
  }
  // 末尾换行不算数据行
  return n > 0 ? n - 1 : 0;
}

function utf8LenOf(s: string): number {
  let n = 0;
  for (let i = 0; i < s.length; i++) {
    const c = s.charCodeAt(i);
    if (c < 0x80) {
      n += 1;
    } else if (c < 0x800) {
      n += 2;
    } else if (c >= 0xD800 && c <= 0xDBFF) {
      n += 4;
      i++;
    } else {
      n += 3;
    }
  }
  return n;
}
