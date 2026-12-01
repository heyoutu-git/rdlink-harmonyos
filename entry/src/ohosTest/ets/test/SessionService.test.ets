/**
 * SessionServiceImpl 单元测试。
 *
 * 本文件的**核心目的只有一个**：用一条真实的调用时序，把 FR-11-1「先写后连」
 * 钉死。这条约束无法通过"分别看两个函数"来验证 —— 必须在同一个事件循环里
 * 观察 insertSession 与 core.connect 的先后。做法是让 MemoryStore 与
 * StubCoreBridge 共享同一个 trace 数组（见 MemoryStore 的构造参数），
 * 于是"审计落库"与"发起连接"落在同一条时序里，顺序一目了然。
 *
 * 另外覆盖三类"竞态与门禁"，它们同样是开发机上极难复现的问题：
 *   · 迟到的旧会话回调改写当前会话状态（异步回调最典型的竞态）；
 *   · 未连接时把输入事件发到核心（C-01 / 状态机约束）；
 *   · 核心重新指派 sessionId 时留痕出现孤儿记录。
 */

import { beforeEach, describe, expect, it } from '@ohos/hypium';
import { AuditServiceImpl } from '../../../main/ets/service/impl/AuditServiceImpl';
import { ConfigServiceImpl } from '../../../main/ets/service/impl/ConfigServiceImpl';
import { SessionServiceImpl } from '../../../main/ets/service/impl/SessionServiceImpl';
import { CollectingLogger, FakeClock, FakeIdGen, FakeTokenSource, ScriptedHttp } from '../mock/EnvFakes';
import { MemoryStore } from '../mock/MemoryStore';
import { StubCoreBridge } from '../mock/StubCoreBridge';
import { LinkType, SessionResult, SessionState } from '../../../main/ets/model/Enums';
import { SessionContext, defaultConnectOptions } from '../../../main/ets/model/Session';
import { SessionRecord } from '../../../main/ets/model/Records';
import { CoreConnState } from '../../../main/ets/service/contract/ICoreBridge';

const PEER = 'peer-001';
const CONFIG_DIR = '/data/rdlink';

interface SessionFix {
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
  session: SessionServiceImpl;
}

async function makeSession(): Promise<SessionFix> {
  const trace: string[] = [];
  const store = new MemoryStore(trace);
  const log = new CollectingLogger();
  const clock = new FakeClock();
  const ids = new FakeIdGen();
  const http = new ScriptedHttp();
  const tokens = new FakeTokenSource();
  const core = new StubCoreBridge(trace);
  await store.init();
  const cfg = new ConfigServiceImpl(store, log, clock, ids);
  cfg.setCoreBridge(core);
  await cfg.load();
  const audit = new AuditServiceImpl(store, cfg, http, log, clock, ids);
  audit.setTokenSource(tokens);
  await audit.init();
  const session = new SessionServiceImpl(core, audit, cfg, log, clock, ids, CONFIG_DIR);
  return {
    trace: trace, store: store, log: log, clock: clock, ids: ids,
    http: http, tokens: tokens, cfg: cfg, core: core, audit: audit, session: session
  };
}

/** 组装并完成 init（大多数用例都需要就绪状态） */
async function makeReady(): Promise<SessionFix> {
  const fx = await makeSession();
  // 让核心返回与 ids.sessionId() 相同的值，避免触发 rekey 分支
  fx.core.fixedSessionId = 'sess-0001';
  await fx.session.init();
  return fx;
}

/** trace 中某操作的下标；不存在返回 -1 */
function at(trace: string[], op: string): number {
  return trace.indexOf(op);
}

/**
 * 让出微任务队列若干轮。
 *
 * 为什么测试需要手动"等"：
 *   SessionServiceImpl.onCoreSessionEnd **刻意不 await** finishCurrent
 *   （源码注释：回调里不应阻塞核心的事件线程）。这意味着"核心回调 → 收尾落库"
 *   这条链在测试里是**脱离 await 异步跑**的，断言必须自己让出足够的微任务，
 *   否则读到的还是 beginSession 预置的 `result = INTERRUPTED`。
 *   实测症状：`重复收尾不覆盖第一次结果` 报 `expect 2 equals 0` ——
 *   看起来像守卫失效，其实是断言抢跑（本项目实测踩过）。
 */
async function drainMicrotasks(times: number = 400): Promise<void> {
  for (let i = 0; i < times; i++) {
    await Promise.resolve();
  }
}

/**
 * 轮询等待某会话记录出现且 result 达到期望值；超时返回最后一次读到的值，
 * 让断言报出**真实值**而不是一个空洞的超时消息。
 */
async function waitSessionResult(
  store: MemoryStore,
  id: string,
  want: number
): Promise<SessionRecord | null> {
  let rec: SessionRecord | null = null;
  for (let i = 0; i < 400; i++) {
    rec = await store.getSession(id);
    if (rec !== null && rec.result === want) {
      return rec;
    }
    await Promise.resolve();
  }
  return rec;
}

export default function sessionServiceTest(): void {
  describe('SessionService', () => {
    let fx: SessionFix;

    beforeEach(async () => {
      fx = await makeReady();
    });

    // ═══════════════════════════════════════════════════════
    // 一、先写后连（FR-11-1）—— 本文件存在的理由
    // ═══════════════════════════════════════════════════════

    it('先写后连：留痕落库必须发生在发起连接之前', 0, async () => {
      await fx.session.connect(PEER, defaultConnectOptions());

      const iInsert = at(fx.trace, 'insertSession');
      const iConnect = at(fx.trace, 'core.connect');

      // 两个操作都必须真的发生过，否则下面的比较毫无意义
      expect(iInsert >= 0).assertTrue();
      expect(iConnect >= 0).assertTrue();
      // ★ 这一条就是 FR-11-1 的全部意义
      expect(iInsert < iConnect).assertTrue();
    });

    it('先写后连：连接发起时记录已可被读出（不是"仅内存里排了队"）', 0, async () => {
      // 在 connect 之前先手工探一次：此处应为空
      expect(await fx.store.getSession('sess-0001')).assertNull();

      await fx.session.connect(PEER, defaultConnectOptions());

      const rec = await fx.store.getSession('sess-0001');
      expect(rec === null).assertFalse();
      if (rec !== null) {
        // 仍处于连接中：ended_at 必须还是 null
        expect(rec.ended_at).assertNull();
        expect(rec.controlled_id).assertEqual(PEER);
      }
    });

    it('留痕写入失败也必须继续连接（存储满 ≠ 远程不可用）', 0, async () => {
      fx.store.failInsertSession = '磁盘已满';
      fx.store.resetTrace();

      let threw = false;
      try {
        await fx.session.connect(PEER, defaultConnectOptions());
      } catch (e) {
        threw = true;
      }

      // 不抛错，且连接真的发起了
      expect(threw).assertFalse();
      expect(fx.core.connectCalls).assertEqual(1);
      expect(at(fx.trace, 'core.connect') >= 0).assertTrue();
      // 但必须留下日志，否则"留痕静默失效"没人知道
      expect(fx.log.has('会话留痕落库失败')).assertTrue();
    });

    // ═══════════════════════════════════════════════════════
    // 二、失败路径：不留半截记录
    // ═══════════════════════════════════════════════════════

    it('核心发起连接失败 → 记录被收尾为 FAILURE，而不是停在无 ended_at', 0, async () => {
      fx.core.connectShouldThrow = '对端离线';

      let threw = false;
      try {
        await fx.session.connect(PEER, defaultConnectOptions());
      } catch (e) {
        threw = true;
      }
      expect(threw).assertTrue();

      const rec = await fx.store.getSession('sess-0001');
      expect(rec === null).assertFalse();
      if (rec !== null) {
        expect(rec.ended_at === null).assertFalse();
        expect(rec.result).assertEqual(SessionResult.FAILURE as number);
        expect(rec.duration_ms === null).assertFalse();
      }
    });

    it('核心初始化失败 → init 抛错且 coreReady() 为 false（错误页的依据）', 0, async () => {
      const fx2 = await makeSession();
      fx2.core.initShouldThrow = '核心静态库缺失';

      let threw = false;
      try {
        await fx2.session.init();
      } catch (e) {
        threw = true;
      }
      expect(threw).assertTrue();
      expect(fx2.session.coreReady()).assertFalse();
    });

    it('未 init 就 connect → 抛错并明确提示核心未就绪', 0, async () => {
      const fx2 = await makeSession();
      let threw = false;
      try {
        await fx2.session.connect(PEER, defaultConnectOptions());
      } catch (e) {
        threw = true;
      }
      expect(threw).assertTrue();
      expect(fx2.core.connectCalls).assertEqual(0);
    });

    it('对端 ID 为空 → 抛错且不发起连接', 0, async () => {
      let threw = false;
      try {
        await fx.session.connect('   ', defaultConnectOptions());
      } catch (e) {
        threw = true;
      }
      expect(threw).assertTrue();
      expect(fx.core.connectCalls).assertEqual(0);
    });

    // ═══════════════════════════════════════════════════════
    // 三、迟到回调隔离（异步竞态）
    // ═══════════════════════════════════════════════════════

    it('旧会话的 authResult 必须被丢弃，不得改写当前会话', 0, async () => {
      await fx.session.connect(PEER, defaultConnectOptions());
      fx.core.emitAuthResult('sess-0001', true, '');

      const ctx1: SessionContext | null = fx.session.context();
      expect(ctx1 === null).assertFalse();
      if (ctx1 !== null) {
        expect(ctx1.state).assertEqual(SessionState.CONNECTED);
      }

      // 一个上轮会话的迟到回调
      fx.core.emitAuthResult('sess-OLD-999', true, '');

      const ctx2: SessionContext | null = fx.session.context();
      expect(ctx2 === null).assertFalse();
      if (ctx2 !== null) {
        // 会话归属未变
        expect(ctx2.sessionId).assertEqual('sess-0001');
        expect(ctx2.state).assertEqual(SessionState.CONNECTED);
      }
    });

    it('旧会话的 connState 必须被丢弃（否则出现"新会话花屏成旧会话"）', 0, async () => {
      await fx.session.connect(PEER, defaultConnectOptions());
      fx.core.emitAuthResult('sess-0001', true, '');

      const stale: CoreConnState = {
        sessionId: 'sess-OLD-999',
        state: 'error',
        linkType: LinkType.RELAY,
        localIp: '203.0.113.9',
        remoteIp: '203.0.113.10'
      };
      fx.core.emitConnState(stale);

      const ctx: SessionContext | null = fx.session.context();
      expect(ctx === null).assertFalse();
      if (ctx !== null) {
        // 迟到的 IP / 链路类型 / 错误都不得渗进来
        expect(ctx.localIpRaw).assertEqual('');
        expect(ctx.linkType).assertEqual(LinkType.UNKNOWN);
        expect(ctx.lastError).assertEqual('');
        expect(ctx.state).assertEqual(SessionState.CONNECTED);
      }
    });

    // ═══════════════════════════════════════════════════════
    // 四、输入门禁（状态机 + 会话归属）
    // ═══════════════════════════════════════════════════════

    it('连接中（未 CONNECTED）不得下发输入', 0, async () => {
      await fx.session.connect(PEER, defaultConnectOptions());
      fx.store.resetTrace();

      fx.session.sendMouse('sess-0001', 1, 10, 20, 0);
      fx.session.sendKey('sess-0001', true, false, 65, 65, 0, '');

      expect(at(fx.trace, 'core.sendMouse')).assertEqual(-1);
      expect(at(fx.trace, 'core.sendKey')).assertEqual(-1);
    });

    it('CONNECTED 之后才放行输入', 0, async () => {
      await fx.session.connect(PEER, defaultConnectOptions());
      fx.core.emitAuthResult('sess-0001', true, '');
      fx.store.resetTrace();

      fx.session.sendMouse('sess-0001', 1, 10, 20, 0);
      expect(at(fx.trace, 'core.sendMouse') >= 0).assertTrue();
    });

    it('输入携带旧 sessionId → 被丢弃（防串场）', 0, async () => {
      await fx.session.connect(PEER, defaultConnectOptions());
      fx.core.emitAuthResult('sess-0001', true, '');
      fx.store.resetTrace();

      fx.session.sendMouse('sess-OLD-999', 1, 10, 20, 0);
      expect(at(fx.trace, 'core.sendMouse')).assertEqual(-1);
    });

    it('输入 sessionId 为空 → 被丢弃', 0, async () => {
      await fx.session.connect(PEER, defaultConnectOptions());
      fx.core.emitAuthResult('sess-0001', true, '');
      fx.store.resetTrace();

      fx.session.sendMouse('', 1, 10, 20, 0);
      expect(at(fx.trace, 'core.sendMouse')).assertEqual(-1);
    });

    it('空文本剪贴板不下发（省一次无意义的 IPC）', 0, async () => {
      await fx.session.connect(PEER, defaultConnectOptions());
      fx.core.emitAuthResult('sess-0001', true, '');
      fx.store.resetTrace();

      await fx.session.sendClipboard('sess-0001', '');
      expect(at(fx.trace, 'core.sendClipboard')).assertEqual(-1);

      await fx.session.sendClipboard('sess-0001', 'hello');
      expect(at(fx.trace, 'core.sendClipboard') >= 0).assertTrue();
    });

    // ═══════════════════════════════════════════════════════
    // 五、核心重新指派 sessionId
    // ═══════════════════════════════════════════════════════

    it('核心改派 ID → 旧键收尾、新键建档，不留孤儿记录', 0, async () => {
      const fx2 = await makeSession();
      fx2.core.connectReturnsDifferentId = 'core-assigned-9';
      await fx2.session.init();

      await fx2.session.connect(PEER, defaultConnectOptions());

      // 旧键（本地生成的 sess-0001）必须被收尾，不能停在无 ended_at 的半截状态
      const oldRec = await fx2.store.getSession('sess-0001');
      expect(oldRec === null).assertFalse();
      if (oldRec !== null) {
        expect(oldRec.ended_at === null).assertFalse();
        expect(oldRec.result).assertEqual(SessionResult.INTERRUPTED as number);
      }

      // 新键必须有记录，且处于"进行中"
      const newRec = await fx2.store.getSession('core-assigned-9');
      expect(newRec === null).assertFalse();
      if (newRec !== null) {
        expect(newRec.ended_at).assertNull();
      }

      // 当前会话上下文用的是核心给的 ID
      const ctx: SessionContext | null = fx2.session.context();
      expect(ctx === null).assertFalse();
      if (ctx !== null) {
        expect(ctx.sessionId).assertEqual('core-assigned-9');
      }
    });

    // ═══════════════════════════════════════════════════════
    // 六、收尾幂等与状态机
    // ═══════════════════════════════════════════════════════

    it('重复收尾不覆盖第一次结果（finishedId guard）', 0, async () => {
      await fx.session.connect(PEER, defaultConnectOptions());
      fx.core.emitAuthResult('sess-0001', true, '');
      fx.clock.advance(1000);

      // 正常结束。回调路径不 await，所以要显式等落库完成再断言
      fx.core.emitEnded('sess-0001', SessionResult.SUCCESS, '');
      const first = await waitSessionResult(fx.store, 'sess-0001', SessionResult.SUCCESS as number);
      expect(first === null).assertFalse();

      // 再补一个迟到的结束回调（核心可能会重发）
      fx.core.emitEnded('sess-0001', SessionResult.FAILURE, '迟到原因');
      await drainMicrotasks();

      const rec = await fx.store.getSession('sess-0001');
      expect(rec === null).assertFalse();
      if (rec !== null) {
        // 第二次不得把 SUCCESS 改写成 FAILURE
        expect(rec.result).assertEqual(SessionResult.SUCCESS as number);
      }
    });

    it('已有进行中的会话时不接受新连接', 0, async () => {
      await fx.session.connect(PEER, defaultConnectOptions());

      let threw = false;
      try {
        await fx.session.connect('peer-002', defaultConnectOptions());
      } catch (e) {
        threw = true;
      }
      expect(threw).assertTrue();
      // 只有第一次真的发起了连接
      expect(fx.core.connectCalls).assertEqual(1);
    });

    it('disconnect 后会话上下文被清空', 0, async () => {
      await fx.session.connect(PEER, defaultConnectOptions());
      fx.core.emitAuthResult('sess-0001', true, '');
      await fx.session.disconnect();

      expect(fx.session.context()).assertNull();
      expect(fx.core.disconnectCalls >= 1).assertTrue();
    });

    it('init 后核心回调已注册齐全（含 svcStatus / sessionEnd）', 0, async () => {
      // 少注册一个回调，症状往往是"某个功能偶发不工作"，极难定位 → 在此钉死。
      // 清单必须与 SessionServiceImpl.initCoreCallbacks() 里实际注册的**全部**回调一致：
      // 原先漏了 videoFrame / cursor / clipboard 三个（画面、光标、剪贴板），
      // 列表短了 3 个，于是"个数相等"这条断言被误判为"有重复注册"。
      const want: string[] = [
        'svcStatus', 'connState', 'peerInfo', 'sessionEnd', 'error', 'authResult',
        'videoFrame', 'cursor', 'clipboard', 'sessionStart'
      ];
      for (const name of want) {
        let found = false;
        for (const got of fx.core.registered) {
          if (got === name) {
            found = true;
          }
        }
        expect(found).assertTrue();
      }
      // 且不存在重复注册（重复注册会导致同一个回调被调用多次）
      expect(fx.core.registered.length).assertEqual(want.length);
    });

    it('offAll 后回调槽位清空（防泄漏与串场）', 0, async () => {
      fx.core.offAll();
      expect(fx.core.registered.length).assertEqual(0);
      // 清空后注入事件不应再触发任何状态变更
      fx.core.emitAuthResult('sess-0001', true, '');
      expect(fx.session.context()).assertNull();
    });
  });
}
