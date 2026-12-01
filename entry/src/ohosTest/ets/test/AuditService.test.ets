/**
 * AuditServiceImpl 单元测试 —— 本套测试价值密度最高的一处。
 *
 * 为什么：FR-11 的三条约束（先写后连 / 留痕与展示分离 / 上报幂等且可离线）
 * 全部属于"写错了也不会报错"的类型 —— 断网时记录静默丢失、4xx 无限重试打爆队列、
 * 清理器把未上报记录删掉，这些在开发机上统统看不出来。因此必须有断言守住。
 *
 * 依赖全部注入（SL-5），因此本套用例不依赖真机 RDB / 真实网络 / HUKS。
 *
 * ⚠️ 一个必须知道的实现细节（会影响用例写法）：
 *    `finishSession()` 结尾会**主动触发一次 flushOutbox()**（会话结束即时上报）。
 *    因此开启上报后，仅"结束会话"这一步就已经发过一次请求。
 *    本套用例统一依赖 ScriptedHttp 的默认兜底响应（200 + 空体 → 判为可重试），
 *    于是那一次请求会把条目**留在队列里**，测试再显式 push 目标响应并调用
 *    flushOutbox()。这样每个用例只断言自己准备的那一次交互，不受隐式请求干扰。
 */

import { beforeEach, describe, expect, it } from '@ohos/hypium';
import { AuditServiceImpl } from '../../../main/ets/service/impl/AuditServiceImpl';
import { ConfigServiceImpl } from '../../../main/ets/service/impl/ConfigServiceImpl';
import { CollectingLogger, FakeClock, FakeIdGen, FakeTokenSource, ScriptedHttp } from '../mock/EnvFakes';
import { MemoryStore } from '../mock/MemoryStore';
import { StubCoreBridge } from '../mock/StubCoreBridge';
import { AuditEvent, LinkType, LoginAction, LoginResult, SessionResult } from '../../../main/ets/model/Enums';
import { PrefKey, Retention } from '../../../main/ets/common/Constants';
import { CoreSessionEndEvent, CoreSessionStartEvent } from '../../../main/ets/service/contract/ServiceTypes';
import { newLoginRecord, newSessionRecord, SessionRecord } from '../../../main/ets/model/Records';

const MY_ID = 'stub-my-id';
const API_BASE = 'https://console.example.com';
const DAY_MS = 24 * 60 * 60 * 1000;

/** 会话上报路径（对照 ConsoleApi.REPORT_SESSIONS） */
const PATH_SESSIONS = '/api/v1/audit/sessions';

interface AuditFix {
  trace: string[];
  store: MemoryStore;
  log: CollectingLogger;
  clock: FakeClock;
  ids: FakeIdGen;
  http: ScriptedHttp;
  tokens: FakeTokenSource;
  cfg: ConfigServiceImpl;
  core: StubCoreBridge;
  audit: AuditServiceImpl;
}

async function makeAudit(): Promise<AuditFix> {
  const trace: string[] = [];
  const store = new MemoryStore(trace);
  const log = new CollectingLogger();
  const clock = new FakeClock();
  const ids = new FakeIdGen();
  const http = new ScriptedHttp();
  const tokens = new FakeTokenSource();
  const core = new StubCoreBridge(trace);
  await store.init();
  await core.init('/data/rdlink');
  const cfg = new ConfigServiceImpl(store, log, clock, ids);
  cfg.setCoreBridge(core);
  await cfg.load();
  const audit = new AuditServiceImpl(store, cfg, http, log, clock, ids);
  audit.setTokenSource(tokens);
  await audit.init();
  return {
    trace: trace, store: store, log: log, clock: clock, ids: ids,
    http: http, tokens: tokens, cfg: cfg, core: core, audit: audit
  };
}

/** 打开上报的前置条件（缺任何一项，flushOutbox 都会安全跳过） */
async function enableReport(fx: AuditFix): Promise<void> {
  await fx.cfg.setAuditReportEnabled(true);
  await fx.store.setString(PrefKey.ACCOUNT_API_URL, API_BASE);
  fx.tokens.loggedIn = true;
}

function startEv(sessionId: string, peer: string): CoreSessionStartEvent {
  return { sessionId: sessionId, controlledId: peer, startedAt: 0 };
}

function endEv(sessionId: string, result: SessionResult, reason: string): CoreSessionEndEvent {
  return {
    sessionId: sessionId,
    linkType: LinkType.DIRECT,
    result: result,
    failReason: reason,
    controlledId: 'peer-001',
    controlledPlatform: 'windows',
    controlledHostname: 'office-pc',
    localIp: '192.0.2.10',
    remoteIp: '198.51.100.5'
  };
}

/** 上报批响应里的单条结果（对照 ConsoleApi 的 results[] 结构） */
interface BatchResultItem {
  index: number;
  session_id: string;
  status: string;
}

/** 上报批响应体 */
interface BatchResponse {
  results: BatchResultItem[];
}

/** 构造一条合法的批响应（status 取 created / updated / rejected） */
function batchResp(index: number, status: string): string {
  const item: BatchResultItem = { index: index, session_id: 'irrelevant', status: status };
  const resp: BatchResponse = { results: [item] };
  return JSON.stringify(resp);
}

/**
 * 按 RFC 4180 数一行 CSV 的字段个数（引号内的逗号不计数）。
 * 用途：直接判据"有没有破列"——若某字段含逗号却未加引号，
 * 这一行的字段数就会多于表头，断言立刻失败。
 */
function countCsvFields(line: string): number {
  let n = 1;
  let inQuote = false;
  for (let i = 0; i < line.length; i++) {
    const c = line.charAt(i);
    if (c === '"') {
      inQuote = !inQuote;
    } else if (c === ',' && !inQuote) {
      n += 1;
    }
  }
  return n;
}

export default function auditServiceTest(): void {
  describe('AuditService', () => {
    let fx: AuditFix;

    beforeEach(async () => {
      fx = await makeAudit();
    });

    // ═══════════════════════════════════════════════════════
    // 一、先写后连与字段语义
    // ═══════════════════════════════════════════════════════

    it('beginSession 立即落库，未知字段一律 null 而非 0', 0, async () => {
      const sid = await fx.audit.beginSession(startEv('sess-a', 'peer-001'));
      expect(sid).assertEqual('sess-a');

      const rec = await fx.store.getSession('sess-a');
      expect(rec === null).assertFalse();
      if (rec !== null) {
        // link_type 未知 → null。写 0 会被下游误读成"已知是未知链路"
        expect(rec.link_type).assertNull();
        expect(rec.ended_at).assertNull();
        expect(rec.duration_ms).assertNull();
        // 先写后连时结果未定，预置"中断"：进程被杀也不会伪装成成功
        expect(rec.result).assertEqual(SessionResult.INTERRUPTED as number);
        expect(rec.reported).assertEqual(0);
        expect(rec.controller_id).assertEqual(MY_ID);
        expect(rec.controlled_id).assertEqual('peer-001');
      }
    });

    it('finishSession 补齐 link_type / ended_at / duration / result', 0, async () => {
      await fx.audit.beginSession(startEv('sess-b', 'peer-001'));
      fx.clock.advance(4500);
      await fx.audit.finishSession(endEv('sess-b', SessionResult.SUCCESS, ''));

      const rec = await fx.store.getSession('sess-b');
      expect(rec === null).assertFalse();
      if (rec !== null) {
        expect(rec.link_type).assertEqual(LinkType.DIRECT as number);
        expect(rec.result).assertEqual(SessionResult.SUCCESS as number);
        expect(rec.duration_ms).assertEqual(4500);
        expect(rec.ended_at === null).assertFalse();
      }
    });

    it('留痕关闭时 begin/finish 都不落库', 0, async () => {
      await fx.cfg.setAuditEnabled(false);
      await fx.audit.beginSession(startEv('sess-c', 'peer-001'));
      await fx.audit.finishSession(endEv('sess-c', SessionResult.SUCCESS, ''));
      expect(await fx.store.getSession('sess-c')).assertNull();
    });

    it('IP 打码：默认开启，落库的已是打码值', 0, async () => {
      await fx.audit.beginSession(startEv('sess-d', 'peer-001'));
      await fx.audit.finishSession(endEv('sess-d', SessionResult.SUCCESS, ''));

      const rec = await fx.store.getSession('sess-d');
      expect(rec === null).assertFalse();
      if (rec !== null) {
        // 明文 IP 永不落盘（§6.8）。
        // 打码口径：IPv4 **保留前两段**，后两段遮蔽（maskIp 的契约，见 common/Mask）。
        // ⚠️ 本断言原先写成 '192.0.2.*'（只遮末段），与实现不符 —— 是断言写错，不是实现有问题。
        expect(rec.local_ip_masked).assertEqual('192.0.*.*');
        expect(rec.remote_ip_masked).assertEqual('198.51.*.*');
      }
    });

    it('对端信息缺失保持 null，不伪造空串（FR-11-2）', 0, async () => {
      await fx.audit.beginSession(startEv('sess-e', 'peer-001'));
      await fx.audit.finishSession({
        sessionId: 'sess-e',
        linkType: LinkType.DIRECT,
        result: SessionResult.FAILURE,
        failReason: '',
        controlledId: '',
        controlledPlatform: '',
        controlledHostname: '',
        localIp: '',
        remoteIp: ''
      });

      const rec = await fx.store.getSession('sess-e');
      expect(rec === null).assertFalse();
      if (rec !== null) {
        expect(rec.controlled_platform).assertNull();
        expect(rec.controlled_hostname).assertNull();
        expect(rec.fail_reason).assertNull();
      }
    });

    it('补收尾：没有 begin 的会话也能被 finish 建出完整记录', 0, async () => {
      await fx.audit.finishSession(endEv('sess-orphan', SessionResult.FAILURE, '对端离线'));

      const rec = await fx.store.getSession('sess-orphan');
      expect(rec === null).assertFalse();
      if (rec !== null) {
        expect(rec.result).assertEqual(SessionResult.FAILURE as number);
        expect(rec.fail_reason).assertEqual('对端离线');
      }
    });

    // ═══════════════════════════════════════════════════════
    // 二、上报的降级与重试语义
    // ═══════════════════════════════════════════════════════

    it('未登录 → 上报跳过、不报错、队列原样保留（FR-11-5）', 0, async () => {
      await fx.cfg.setAuditReportEnabled(true);
      await fx.store.setString(PrefKey.ACCOUNT_API_URL, API_BASE);
      fx.tokens.loggedIn = false;

      await fx.audit.beginSession(startEv('sess-f', 'peer-001'));
      await fx.audit.finishSession(endEv('sess-f', SessionResult.SUCCESS, ''));

      // 未登录时必须静默跳过：核心功能不能被留痕拖垮
      expect(fx.http.sentCount).assertEqual(0);
      expect(await fx.audit.pendingCount()).assertEqual(1);

      const outcome = await fx.audit.flushOutbox();
      expect(outcome.skipped).assertTrue();
      expect(await fx.audit.pendingCount()).assertEqual(1);
    });

    it('上报关闭 → 不入队', 0, async () => {
      await fx.audit.beginSession(startEv('sess-g', 'peer-001'));
      await fx.audit.finishSession(endEv('sess-g', SessionResult.SUCCESS, ''));
      expect(await fx.audit.pendingCount()).assertEqual(0);
    });

    it('登录后补传成功 → 出队 + reported 置 1', 0, async () => {
      // 先离线产生记录
      await fx.cfg.setAuditReportEnabled(true);
      await fx.store.setString(PrefKey.ACCOUNT_API_URL, API_BASE);
      fx.tokens.loggedIn = false;
      await fx.audit.beginSession(startEv('sess-h', 'peer-001'));
      await fx.audit.finishSession(endEv('sess-h', SessionResult.SUCCESS, ''));
      expect(await fx.audit.pendingCount()).assertEqual(1);

      // 登录恢复后补传
      fx.tokens.loggedIn = true;
      fx.http.pushStatus(200, batchResp(0, 'created'));
      const outcome = await fx.audit.flushOutbox();

      expect(outcome.created).assertEqual(1);
      expect(outcome.retryable).assertEqual(0);
      expect(outcome.rejected).assertEqual(0);
      expect(await fx.audit.pendingCount()).assertEqual(0);

      const rec = await fx.store.getSession('sess-h');
      expect(rec === null).assertFalse();
      if (rec !== null) {
        expect(rec.reported).assertEqual(1);
      }
    });

    it('幂等：同一会话重复收尾只产生一条出队项', 0, async () => {
      await fx.cfg.setAuditReportEnabled(true);
      await fx.store.setString(PrefKey.ACCOUNT_API_URL, API_BASE);
      fx.tokens.loggedIn = false;

      await fx.audit.beginSession(startEv('sess-i', 'peer-001'));
      await fx.audit.finishSession(endEv('sess-i', SessionResult.SUCCESS, ''));
      await fx.audit.finishSession(endEv('sess-i', SessionResult.SUCCESS, ''));

      // 幂等键 = session_id，重复入队被唯一索引吃掉
      expect(fx.store.callCount('enqueueOutbox')).assertEqual(2);
      expect(await fx.audit.pendingCount()).assertEqual(1);
    });

    it('4xx → 终态出队，且必须留一条 report_fail 审计事件', 0, async () => {
      await enableReport(fx);
      await fx.audit.beginSession(startEv('sess-j', 'peer-001'));
      await fx.audit.finishSession(endEv('sess-j', SessionResult.SUCCESS, ''));

      fx.http.pushStatus(400, '{"error":"bad request"}');
      const outcome = await fx.audit.flushOutbox();

      expect(outcome.rejected).assertEqual(1);
      expect(await fx.audit.pendingCount()).assertEqual(0);

      // 终态失败的只是"上报"，本地留痕必须还在
      const rec = await fx.store.getSession('sess-j');
      expect(rec === null).assertFalse();

      // 且必须留痕：否则事后审计只看到"记录缺失"，不知道为什么
      const audits = await fx.store.listAuditEvents(50, 0);
      let sawFail = false;
      for (const a of audits.items) {
        if (a.event === (AuditEvent.REPORT_FAIL as string)) {
          sawFail = true;
        }
      }
      expect(sawFail).assertTrue();
    });

    it('5xx → 可重试：留队且 retry_count 递增', 0, async () => {
      await enableReport(fx);
      await fx.audit.beginSession(startEv('sess-k', 'peer-001'));
      await fx.audit.finishSession(endEv('sess-k', SessionResult.SUCCESS, ''));

      fx.http.pushStatus(503, '');
      const outcome = await fx.audit.flushOutbox();

      expect(outcome.retryable).assertEqual(1);
      expect(await fx.audit.pendingCount()).assertEqual(1);
      const items = await fx.store.peekOutbox(10);
      expect(items.length).assertEqual(1);
      // 至少被 bump 过一次（含 finishSession 内那次隐式 flush）
      expect(items[0].retry_count >= 1).assertTrue();
    });

    it('401 → 留队（令牌问题不是记录的错）', 0, async () => {
      await enableReport(fx);
      await fx.audit.beginSession(startEv('sess-l', 'peer-001'));
      await fx.audit.finishSession(endEv('sess-l', SessionResult.SUCCESS, ''));

      fx.http.pushStatus(401, '');
      const outcome = await fx.audit.flushOutbox();
      expect(outcome.retryable).assertEqual(1);
      expect(await fx.audit.pendingCount()).assertEqual(1);
    });

    it('传输层失败（transportFailed）→ 留队', 0, async () => {
      await enableReport(fx);
      await fx.audit.beginSession(startEv('sess-m', 'peer-001'));
      await fx.audit.finishSession(endEv('sess-m', SessionResult.SUCCESS, ''));

      fx.http.push({ status: 0, body: '', transportFailed: true, transportError: '网络不可达' });
      const outcome = await fx.audit.flushOutbox();
      expect(outcome.retryable).assertEqual(1);
      expect(await fx.audit.pendingCount()).assertEqual(1);
    });

    it('传输层抛异常 → 留队（与返回 transportFailed 同等对待）', 0, async () => {
      await enableReport(fx);
      await fx.audit.beginSession(startEv('sess-n', 'peer-001'));
      await fx.audit.finishSession(endEv('sess-n', SessionResult.SUCCESS, ''));

      fx.http.pushThrow('连接超时');
      const outcome = await fx.audit.flushOutbox();
      expect(outcome.retryable).assertEqual(1);
      expect(await fx.audit.pendingCount()).assertEqual(1);
    });

    it('200 但响应体不合契约 → 留队（绝不能当成功删掉）', 0, async () => {
      await enableReport(fx);
      await fx.audit.beginSession(startEv('sess-o', 'peer-001'));
      await fx.audit.finishSession(endEv('sess-o', SessionResult.SUCCESS, ''));

      fx.http.pushStatus(200, '{"unexpected":true}');
      const outcome = await fx.audit.flushOutbox();
      expect(outcome.retryable).assertEqual(1);
      expect(await fx.audit.pendingCount()).assertEqual(1);
    });

    it('服务端漏回某条结果 → 该条留队，不得默认成功', 0, async () => {
      await enableReport(fx);
      await fx.audit.beginSession(startEv('sess-p', 'peer-001'));
      await fx.audit.finishSession(endEv('sess-p', SessionResult.SUCCESS, ''));

      fx.http.pushStatus(200, JSON.stringify({ results: [] }));
      const outcome = await fx.audit.flushOutbox();
      expect(outcome.retryable).assertEqual(1);
      expect(await fx.audit.pendingCount()).assertEqual(1);
    });

    it('上报落到正确路径且带 Bearer 令牌', 0, async () => {
      await enableReport(fx);
      await fx.audit.beginSession(startEv('sess-q', 'peer-001'));
      fx.http.pushStatus(200, batchResp(0, 'updated'));
      await fx.audit.finishSession(endEv('sess-q', SessionResult.SUCCESS, ''));

      expect(fx.http.sentCount).assertEqual(1);
      expect(fx.http.lastUrl()).assertEqual(`${API_BASE}${PATH_SESSIONS}`);
      expect(fx.http.requests[0].headers['Authorization']).assertEqual('Bearer tok-test');
      expect(await fx.audit.pendingCount()).assertEqual(0);
    });

    it('上报载荷用线上字段名 local_ip / remote_ip（不是 _masked）', 0, async () => {
      await enableReport(fx);
      await fx.audit.beginSession(startEv('sess-r', 'peer-001'));
      fx.http.pushStatus(200, batchResp(0, 'created'));
      await fx.audit.finishSession(endEv('sess-r', SessionResult.SUCCESS, ''));

      const body = fx.http.lastBody();
      expect(body.indexOf('"local_ip"') >= 0).assertTrue();
      expect(body.indexOf('"remote_ip"') >= 0).assertTrue();
      // 本地列名不得泄漏到线上
      expect(body.indexOf('local_ip_masked') < 0).assertTrue();
      // 未知链路必须显式发 0，不能省略（服务端必填）
      expect(body.indexOf('"link_type"') >= 0).assertTrue();
      // 账号未登录时不得发空串冒充账号
      expect(body.indexOf('"account_id":""') < 0).assertTrue();
    });

    // ═══════════════════════════════════════════════════════
    // 三、登录留痕
    // ═══════════════════════════════════════════════════════

    it('recordLogin 落库前对账号名打码', 0, async () => {
      await fx.audit.recordLogin(
        LoginAction.LOGIN as string, LoginResult.OK as number, '1001', 'alice@example.com', '', API_BASE);

      const page = await fx.audit.queryLogins({
        limit: 10, offset: 0, accountId: '', action: '', fromMs: 0, toMs: 0, result: -1
      });
      expect(page.total).assertEqual(1);
      expect(page.items[0].account_name).assertEqual('a***@example.com');
    });

    it('同一时刻同一动作重复记录 → 幂等键去重', 0, async () => {
      // 时钟不前进 → idem_key 相同 → 唯一索引忽略第二条
      await fx.audit.recordLogin(LoginAction.LOGIN as string, LoginResult.OK as number, '1001', 'alice', '', API_BASE);
      await fx.audit.recordLogin(LoginAction.LOGIN as string, LoginResult.OK as number, '1001', 'alice', '', API_BASE);

      const page = await fx.audit.queryLogins({
        limit: 10, offset: 0, accountId: '', action: '', fromMs: 0, toMs: 0, result: -1
      });
      expect(page.total).assertEqual(1);
    });

    it('登录失败也要留痕，且原因已脱敏', 0, async () => {
      await fx.audit.recordLogin(
        LoginAction.LOGIN_FAIL as string, LoginResult.FAIL as number, '', 'bob@example.com', '账号或密码错误', API_BASE);

      const page = await fx.audit.queryLogins({
        limit: 10, offset: 0, accountId: '', action: '', fromMs: 0, toMs: 0, result: -1
      });
      expect(page.total).assertEqual(1);
      expect(page.items[0].account_name).assertEqual('b***@example.com');
      expect(page.items[0].fail_reason).assertEqual('账号或密码错误');
    });

    it('令牌不得出现在日志里', 0, async () => {
      await fx.audit.beginSession(startEv('sess-s', 'peer-001'));
      await fx.audit.finishSession(endEv('sess-s', SessionResult.SUCCESS, ''));
      expect(fx.log.has('tok-test')).assertFalse();
      expect(fx.log.has('"password"')).assertFalse();
    });

    // ═══════════════════════════════════════════════════════
    // 四、导出（BOM / 注入防护 / 破列 / 打码）
    // ═══════════════════════════════════════════════════════

    it('CSV 以 UTF-8 BOM 开头（否则 Excel 打开中文乱码）', 0, async () => {
      const csv = await fx.audit.buildSessionsCsv(true, 0, 0, 100);
      expect(csv.charCodeAt(0)).assertEqual(0xFEFF);
    });

    it('CSV 破列防护：fail_reason 含逗号时字段数仍与表头一致', 0, async () => {
      const rec: SessionRecord = newSessionRecord('sess-csv', MY_ID, 'harmony', 'peer-001', fx.clock.nowMs(), null);
      rec.link_type = LinkType.DIRECT as number;
      rec.result = SessionResult.SUCCESS as number;
      rec.fail_reason = '超时, 重试3次';
      fx.store.seedSession(rec);

      const csv = await fx.audit.buildSessionsCsv(true, 0, 0, 100);
      expect(csv.indexOf('"超时, 重试3次"') >= 0).assertTrue();

      // 直接判据：数据行列数必须等于表头列数，否则就是破列
      const lines = csv.split('\r\n');
      expect(lines.length >= 3).assertTrue();
      const headerCols = countCsvFields(lines[0]);
      const rowCols = countCsvFields(lines[1]);
      expect(rowCols).assertEqual(headerCols);
    });

    it('CSV 公式注入：以 = 或 @ 开头的字段被前置单引号', 0, async () => {
      const rec: SessionRecord = newSessionRecord('sess-inj', MY_ID, 'harmony', 'peer-001', fx.clock.nowMs(), null);
      rec.link_type = LinkType.DIRECT as number;
      rec.result = SessionResult.SUCCESS as number;
      rec.fail_reason = "=cmd|'/c calc'!A1";
      rec.controlled_hostname = '@SUM(A1)';
      fx.store.seedSession(rec);

      const csv = await fx.audit.buildSessionsCsv(false, 0, 0, 100);
      expect(csv.indexOf("'=cmd") >= 0).assertTrue();
      expect(csv.indexOf("'@SUM(A1)") >= 0).assertTrue();
    });

    it('关闭打码导出的是库中已存值，无法还原真实 IP（设计使然）', 0, async () => {
      const rec: SessionRecord = newSessionRecord('sess-mask', MY_ID, 'harmony', 'peer-001', fx.clock.nowMs(), null);
      rec.link_type = LinkType.DIRECT as number;
      rec.result = SessionResult.SUCCESS as number;
      rec.local_ip_masked = '192.0.2.*';
      rec.remote_ip_masked = '198.51.100.*';
      fx.store.seedSession(rec);

      const on = await fx.audit.buildSessionsCsv(true, 0, 0, 100);
      const off = await fx.audit.buildSessionsCsv(false, 0, 0, 100);
      // 两种设置下值相同：明文从未落盘，关掉打码也还原不出来
      expect(on.indexOf('192.0.2.*') >= 0).assertTrue();
      expect(off.indexOf('192.0.2.*') >= 0).assertTrue();
    });

    it('登录 CSV 同样带 BOM 且含预期表头', 0, async () => {
      fx.store.seedLogin(newLoginRecord(
        fx.clock.nowMs(), LoginAction.LOGIN, LoginResult.OK, 'device-1', '1001', 'a***@example.com', 'idem-1'));

      const csv = await fx.audit.buildLoginsCsv(true, 0, 0, 100);
      expect(csv.charCodeAt(0)).assertEqual(0xFEFF);
      expect(csv.indexOf('account_name') >= 0).assertTrue();
      expect(csv.indexOf('idem_key') < 0).assertTrue();
    });

    // ═══════════════════════════════════════════════════════
    // 五、保留期清理（合规红线）
    // ═══════════════════════════════════════════════════════

    it('上报开启：未上报的过期记录绝不删除', 0, async () => {
      await fx.cfg.setAuditReportEnabled(true);
      await fx.cfg.setAuditRetentionDays(Retention.MIN_DAYS);

      const old = fx.clock.nowMs() - 200 * DAY_MS;
      const unreported: SessionRecord = newSessionRecord('sess-old-unrep', MY_ID, 'harmony', 'peer-001', old, null);
      unreported.reported = 0;
      const reported: SessionRecord = newSessionRecord('sess-old-rep', MY_ID, 'harmony', 'peer-001', old, null);
      reported.reported = 1;
      fx.store.seedSession(unreported);
      fx.store.seedSession(reported);

      await fx.audit.cleanup();

      // 未上报 → 保留（离线留痕不能静默丢失，属合规红线）
      expect(await fx.store.getSession('sess-old-unrep') === null).assertFalse();
      // 已上报且过期 → 删除
      expect(await fx.store.getSession('sess-old-rep')).assertNull();
    });

    it('上报关闭：过期记录一律按保留期清理（reported 无意义）', 0, async () => {
      await fx.cfg.setAuditReportEnabled(false);
      await fx.cfg.setAuditRetentionDays(Retention.MIN_DAYS);

      const old = fx.clock.nowMs() - 200 * DAY_MS;
      const rec: SessionRecord = newSessionRecord('sess-old-2', MY_ID, 'harmony', 'peer-001', old, null);
      rec.reported = 0;
      fx.store.seedSession(rec);

      await fx.audit.cleanup();
      expect(await fx.store.getSession('sess-old-2')).assertNull();
    });

    it('保留期内的记录不被清理（边界）', 0, async () => {
      await fx.cfg.setAuditReportEnabled(false);
      await fx.cfg.setAuditRetentionDays(Retention.MIN_DAYS);

      const recent = fx.clock.nowMs() - 100 * DAY_MS;
      const rec: SessionRecord = newSessionRecord('sess-recent', MY_ID, 'harmony', 'peer-001', recent, null);
      rec.reported = 1;
      fx.store.seedSession(rec);

      await fx.audit.cleanup();
      expect(await fx.store.getSession('sess-recent') === null).assertFalse();
    });

    it('出队队列按 7 天独立清理，未过期项保留', 0, async () => {
      await fx.cfg.setAuditReportEnabled(false);

      const now = fx.clock.nowMs();
      // 8 天前入队 → 应被清掉
      fx.store.seedOutbox({
        seq: 901,
        kind: 'session',
        payload: '{}',
        idempotency_key: 'old-key',
        created_at: now - 8 * DAY_MS,
        retry_count: 3,
        last_error: '网络不可达'
      });
      // 1 天前入队 → 保留
      fx.store.seedOutbox({
        seq: 902,
        kind: 'session',
        payload: '{}',
        idempotency_key: 'fresh-key',
        created_at: now - 1 * DAY_MS,
        retry_count: 0,
        last_error: null
      });

      await fx.audit.cleanup();
      const left = await fx.store.peekOutbox(10);
      expect(left.length).assertEqual(1);
      expect(left[0].idempotency_key).assertEqual('fresh-key');
    });

    it('审计事件按 180 天清理（比会话保留期短）', 0, async () => {
      await fx.cfg.setAuditReportEnabled(false);
      await fx.cfg.setAuditRetentionDays(365);

      const now = fx.clock.nowMs();
      // 200 天前的审计事件 → 超出 180 天 → 清掉
      fx.store.seedAudit({
        id: 1, ts: now - 200 * DAY_MS, event: AuditEvent.CONNECT_START as string,
        session_id: 'x', account_id: null, role: 0, peer_id: null,
        peer_platform: null, link_type: null, detail: null
      });
      // 100 天前的 → 保留
      fx.store.seedAudit({
        id: 2, ts: now - 100 * DAY_MS, event: AuditEvent.CONNECT_START as string,
        session_id: 'y', account_id: null, role: 0, peer_id: null,
        peer_platform: null, link_type: null, detail: null
      });

      await fx.audit.cleanup();
      const left = await fx.audit.queryAuditEvents(50, 0);
      expect(left.total).assertEqual(1);
      expect(left.items[0].session_id).assertEqual('y');
    });
  });
}
