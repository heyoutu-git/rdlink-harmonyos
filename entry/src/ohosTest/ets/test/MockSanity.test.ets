/**
 * MockSanity —— **测替身自身的自检**。
 *
 * 为什么需要这个文件：AuditService 的一批关键断言（"重复入队只留一条"、
 * "未上报记录不被清理"）建立在"mock 复刻了真实约束"这个前提上。
 * 如果 MemoryStore 的幂等闸其实没生效，那些断言会全部以**错误的方式通过** ——
 * 测试全绿，真机上照样重复上报 / 丢记录。这是最危险的一类假绿。
 *
 * 因此这里反向验证：替身确实具备它在被测代码面前声称具备的那些性质。
 * 本文件只测 mock，不测业务代码。
 */

import { describe, expect, it } from '@ohos/hypium';
import { CollectingLogger, FakeClock, FakeCrypto, FakeIdGen, ScriptedHttp, httpStatus } from '../mock/EnvFakes';
import { MemoryStore } from '../mock/MemoryStore';
import { StubCoreBridge } from '../mock/StubCoreBridge';
import { LoginAction, LoginResult } from '../../../main/ets/model/Enums';
import { newLoginRecord, newSessionRecord, OutboxItem, SessionRecord } from '../../../main/ets/model/Records';
import { PrefKey } from '../../../main/ets/common/Constants';
import { defaultSessionQuery, LoginQuery, SessionQuery } from '../../../main/ets/service/contract/ServiceTypes';

const DAY_MS = 24 * 60 * 60 * 1000;
const BASE_MS = 1704067200000;
const ANY_SESSION: SessionQuery = {
  limit: 10, offset: 0, accountId: '', controllerId: '', controlledId: '',
  fromMs: 0, toMs: 0, linkType: -1, result: -1, onlyUnreported: false
};
const ANY_LOGIN: LoginQuery = { limit: 10, offset: 0, accountId: '', action: '', fromMs: 0, toMs: 0, result: -1 };

/** 造一条出队项（seq 由存储分配，这里恒传 0） */
function outboxItem(key: string, createdAt: number): OutboxItem {
  return {
    seq: 0, kind: 'session', payload: '{}', idempotency_key: key,
    created_at: createdAt, retry_count: 0, last_error: null
  };
}

export default function mockSanityTest(): void {
  describe('MockSanity', () => {
    it('MemoryStore：audit_outbox 幂等键唯一且冲突忽略', 0, async () => {
      const store = new MemoryStore();
      await store.init();

      await store.enqueueOutbox(outboxItem('k1', 1));
      await store.enqueueOutbox(outboxItem('k1', 2));

      // 同键只留一条（对应真实 UNIQUE(idempotency_key) + ON_CONFLICT_IGNORE）
      expect(await store.countOutbox()).assertEqual(1);
      // 且保留的是**第一条**（IGNORE 语义），created_at 不该被后来的覆盖
      const items: OutboxItem[] = await store.peekOutbox(10);
      expect(items[0].created_at).assertEqual(1);
    });

    it('MemoryStore：session_record 以 session_id 为主键（冲突 REPLACE）', 0, async () => {
      const store = new MemoryStore();
      await store.init();
      await store.insertSession(newSessionRecord('s1', 'me', 'harmony', 'peer', 100, null));
      await store.insertSession(newSessionRecord('s1', 'me', 'harmony', 'peer', 200, null));

      const page = await store.listSessions(ANY_SESSION, true);
      expect(page.total).assertEqual(1);
      const rec: SessionRecord | null = await store.getSession('s1');
      expect(rec === null).assertFalse();
      if (rec !== null) {
        expect(rec.started_at).assertEqual(200);
      }
    });

    it('MemoryStore：updateSession 行不存在时回退插入（对齐真实"补写"语义）', 0, async () => {
      const store = new MemoryStore();
      await store.init();
      await store.updateSession(newSessionRecord('ghost', 'me', 'harmony', 'peer', 100, null));

      // 真实 StoreServiceImpl.updateSession 在 UPDATE 影响 0 行时会 insert 补写
      // （源码注释："先写后连的落库若失败（如磁盘满），收尾时必须补写，不能静默丢记录"）。
      // 替身必须同语义。
      // ⚠️ 本用例原先断言的是"什么都不做"——那是**替身比真实实现更严**，
      //    属等价性缺陷的另一方向，实测让"补收尾"用例在真机上假失败。
      const rec: SessionRecord | null = await store.getSession('ghost');
      expect(rec === null).assertFalse();
    });

    it('MemoryStore：updateSession 命中已有行时原地更新（键写错会多出一行）', 0, async () => {
      const store = new MemoryStore();
      await store.init();
      await store.insertSession(newSessionRecord('s1', 'me', 'harmony', 'peer', 100, null));

      const upd: SessionRecord = newSessionRecord('s1', 'me', 'harmony', 'peer', 100, null);
      upd.result = 7;
      await store.updateSession(upd);

      // 行数不变 = 命中了同一主键。
      // 这是"收尾更新写错键"现在的检测方式：错键不会静默无事发生，而是**多出一行**，
      // 由 page.total 抓住（原先靠"不插入"来抓，现在靠"不新增行"来抓）。
      const page = await store.listSessions(ANY_SESSION, true);
      expect(page.total).assertEqual(1);
      const rec: SessionRecord | null = await store.getSession('s1');
      expect(rec === null).assertFalse();
      if (rec !== null) {
        expect(rec.result).assertEqual(7);
      }
    });

    it('MemoryStore：cleanup 的未上报保护确实生效', 0, async () => {
      const store = new MemoryStore();
      await store.init();

      const old = BASE_MS - 400 * DAY_MS;
      // 三条**互相独立**的记录（务必各自新建，否则是同一个对象引用）
      const u1: SessionRecord = newSessionRecord('u1', 'me', 'harmony', 'peer', old, null);
      u1.reported = 0;
      const u2: SessionRecord = newSessionRecord('u2', 'me', 'harmony', 'peer', old, null);
      u2.reported = 0;
      const u3: SessionRecord = newSessionRecord('u3', 'me', 'harmony', 'peer', old, null);
      u3.reported = 1;
      await store.insertSession(u1);
      await store.insertSession(u2);
      await store.insertSession(u3);

      // protectUnreported = true → 未上报的两条留下，已上报的删掉
      const removed = await store.cleanup(BASE_MS, 180, true);
      expect(removed).assertEqual(1);
      expect(await store.getSession('u1') === null).assertFalse();
      expect(await store.getSession('u2') === null).assertFalse();
      expect(await store.getSession('u3')).assertNull();
    });

    it('MemoryStore：protectUnreported = false 时未上报的也按保留期删', 0, async () => {
      const store = new MemoryStore();
      await store.init();
      const rec = newSessionRecord('np', 'me', 'harmony', 'peer', BASE_MS - 400 * DAY_MS, null);
      rec.reported = 0;
      await store.insertSession(rec);

      expect(await store.cleanup(BASE_MS, 180, false)).assertEqual(1);
      expect(await store.getSession('np')).assertNull();
    });

    it('MemoryStore：cleanup 的保留期硬下限（传 1 天仍按 180 天）', 0, async () => {
      const store = new MemoryStore();
      await store.init();
      // 100 天前：若下限没生效（按 1 天算）会被删；按 180 天算应保留
      const rec = newSessionRecord('floor', 'me', 'harmony', 'peer', BASE_MS - 100 * DAY_MS, null);
      rec.reported = 1;
      await store.insertSession(rec);

      await store.cleanup(BASE_MS, 1, false);
      expect(await store.getSession('floor') === null).assertFalse();
    });

    it('MemoryStore：login_record 的 idem_key 唯一', 0, async () => {
      const store = new MemoryStore();
      await store.init();
      await store.insertLogin(newLoginRecord(
        BASE_MS, LoginAction.LOGIN, LoginResult.OK, 'd1', '1', 'a***', 'same-key'));
      await store.insertLogin(newLoginRecord(
        BASE_MS + 5, LoginAction.LOGIN, LoginResult.OK, 'd1', '1', 'a***', 'same-key'));

      const page = await store.listLogins(ANY_LOGIN);
      expect(page.total).assertEqual(1);
    });

    it('ScriptedHttp：队列耗尽后走兜底，不抛错', 0, async () => {
      const http = new ScriptedHttp();
      http.setFallback(httpStatus(418, 'teapot'));
      const r = await http.send({ method: 'GET', url: 'u', headers: {}, body: '', timeoutMs: 1 });
      expect(r.status).assertEqual(418);
      expect(http.sentCount).assertEqual(1);
    });

    it('ScriptedHttp：pushThrow 走抛异常分支（区别于返回 transportFailed）', 0, async () => {
      const http = new ScriptedHttp();
      http.pushThrow('boom');
      let threw = false;
      try {
        await http.send({ method: 'GET', url: 'u', headers: {}, body: '', timeoutMs: 1 });
      } catch (e) {
        threw = true;
      }
      expect(threw).assertTrue();
      expect(http.lastThrownMessage).assertEqual('boom');
    });

    it('FakeCrypto：AAD 不匹配必须解密失败（AAD 绑定确实起作用）', 0, async () => {
      const c = new FakeCrypto();
      const enc = await c.encryptGcm('secret', 'https://a.example.com');

      let threw = false;
      try {
        await c.decryptGcm(enc, 'https://b.example.com');
      } catch (e) {
        threw = true;
      }
      expect(threw).assertTrue();
      // 用正确的 AAD 能解开
      expect(await c.decryptGcm(enc, 'https://a.example.com')).assertEqual('secret');
    });

    it('FakeIdGen：fixSessionId 后可复现同一 ID（幂等场景的前提）', 0, async () => {
      const ids = new FakeIdGen();
      ids.fixSessionId('fixed-1');
      expect(ids.sessionId()).assertEqual('fixed-1');
      expect(ids.sessionId()).assertEqual('fixed-1');
    });

    it('FakeClock：advance 是确定性的（时间可复现）', 0, async () => {
      const clock = new FakeClock();
      const t0 = clock.nowMs();
      expect(t0).assertEqual(BASE_MS);
      clock.advanceDays(400);
      expect(clock.nowMs()).assertEqual(t0 + 400 * DAY_MS);
    });

    it('MemoryStore 与 StubCoreBridge 共享 trace：顺序可断言', 0, async () => {
      const trace: string[] = [];
      const store = new MemoryStore(trace);
      const core = new StubCoreBridge(trace);
      await store.init();
      await core.init('/x');

      await store.insertSession(newSessionRecord('t1', 'me', 'harmony', 'peer', 1, null));
      await core.connect('peer', { directOnly: false, forceRelay: false, password: '', displayIndex: 0 });

      // 这正是 SessionService 断言"先写后连"所依赖的能力
      expect(trace.indexOf('insertSession') < trace.indexOf('core.connect')).assertTrue();
    });

    it('CollectingLogger：能捕获文本供"不得出现敏感串"断言', 0, async () => {
      const log = new CollectingLogger();
      log.warn('核心未就绪，本机 ID 暂不可用', 'config');
      expect(log.has('核心未就绪')).assertTrue();
      expect(log.lines.length).assertEqual(1);
      expect(log.has('绝不可能出现的串')).assertFalse();
    });

    it('MemoryStore 的 KV 按类型隔离（同名键不互相污染）', 0, async () => {
      const store = new MemoryStore();
      await store.init();
      await store.setString(PrefKey.AUDIT_RETENTION_DAYS, 'not-a-number');
      // 字符串写进去不影响数字读出的默认值
      expect(await store.getNumber(PrefKey.AUDIT_RETENTION_DAYS, 365)).assertEqual(365);
      expect(await store.getString(PrefKey.AUDIT_RETENTION_DAYS, '')).assertEqual('not-a-number');
    });

    it('defaultSessionQuery 与测试内联查询条件一致（防口径漂移）', 0, async () => {
      const q = defaultSessionQuery();
      expect(q.linkType).assertEqual(ANY_SESSION.linkType);
      expect(q.result).assertEqual(ANY_SESSION.result);
    });
  });
}
