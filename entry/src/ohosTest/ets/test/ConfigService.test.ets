/**
 * ConfigServiceImpl 单元测试。
 *
 * 用 mock 替换存储与环境依赖（SL-5），因此可以在**没有真机 RDB / 没有 HUKS** 的
 * 条件下验证配置层的业务规则。重点覆盖三类"写错也看不出错"的逻辑：
 *   ① 保留期硬下限 180 天 —— 必须在服务层拦住，UI 置灰不算保证；
 *   ② 设置读写的**往返一致性** —— 写进去再 load 出来必须一致（含布尔与数字类型）；
 *   ③ 配置串导入导出 —— 解析必须严格，宁可报错也不能把非法地址静默吃进去。
 */

import { beforeEach, describe, expect, it } from '@ohos/hypium';
import { ConfigServiceImpl, defaultSettings } from '../../../main/ets/service/impl/ConfigServiceImpl';
import { CollectingLogger, FakeClock, FakeIdGen } from '../mock/EnvFakes';
import { MemoryStore } from '../mock/MemoryStore';
import { StubCoreBridge } from '../mock/StubCoreBridge';
import { PrefKey, Retention } from '../../../main/ets/common/Constants';
import { newServerProfile, ServerProfile } from '../../../main/ets/model/Records';
import { QualityLevel, ViewStyle } from '../../../main/ets/model/Enums';

interface CfgFix {
  store: MemoryStore;
  log: CollectingLogger;
  clock: FakeClock;
  ids: FakeIdGen;
  cfg: ConfigServiceImpl;
}

/** 组装一套可用的配置服务（依赖全部为内存实现） */
async function makeCfg(): Promise<CfgFix> {
  const store = new MemoryStore();
  const log = new CollectingLogger();
  const clock = new FakeClock();
  const ids = new FakeIdGen();
  await store.init();
  const cfg = new ConfigServiceImpl(store, log, clock, ids);
  await cfg.load();
  return { store: store, log: log, clock: clock, ids: ids, cfg: cfg };
}

export default function configServiceTest(): void {
  describe('ConfigService', () => {
    let fx: CfgFix;

    beforeEach(async () => {
      fx = await makeCfg();
    });

    // ── 默认值 ─────────────────────────────────────────────

    it('默认值：留痕开、上报关、默认打码', 0, async () => {
      const s = fx.cfg.current();
      expect(s.auditEnabled).assertTrue();
      // 上报默认关：向外部披露必须由用户显式开启（FR-11-5）
      expect(s.auditReportEnabled).assertFalse();
      // 导出文件常在组织内传阅 → 默认最小化披露（FR-11-4）
      expect(s.auditMaskIp).assertTrue();
      expect(s.auditRetentionDays).assertEqual(Retention.SESSION_DAYS);
    });

    it('未 load 时返回默认值且不崩', 0, async () => {
      const store = new MemoryStore();
      await store.init();
      const raw = new ConfigServiceImpl(store, new CollectingLogger(), new FakeClock(), new FakeIdGen());
      // current() 在 load 之前应可用（页面可能先渲染再等 load）
      expect(raw.current().auditEnabled).assertEqual(defaultSettings().auditEnabled);
    });

    // ── 保留期硬下限（合规红线） ───────────────────────────

    it('保留期低于 180 天必须被拒绝', 0, async () => {
      let threw = false;
      try {
        await fx.cfg.setAuditRetentionDays(179);
      } catch (e) {
        threw = true;
      }
      expect(threw).assertTrue();
      // 且不得污染内存缓存
      expect(fx.cfg.current().auditRetentionDays).assertEqual(Retention.SESSION_DAYS);
    });

    it('保留期恰好 180 天应被接受（边界含）', 0, async () => {
      await fx.cfg.setAuditRetentionDays(180);
      expect(fx.cfg.current().auditRetentionDays).assertEqual(180);
    });

    it('保留期必须是整数', 0, async () => {
      let threw = false;
      try {
        await fx.cfg.setAuditRetentionDays(180.5);
      } catch (e) {
        threw = true;
      }
      expect(threw).assertTrue();
    });

    it('保留期超过 3650 天必须被拒绝', 0, async () => {
      let threw = false;
      try {
        await fx.cfg.setAuditRetentionDays(3651);
      } catch (e) {
        threw = true;
      }
      expect(threw).assertTrue();
    });

    it('库里存在低于下限的历史值 → 读到即拉回下限', 0, async () => {
      // 直接往底层写一个非法值（模拟旧版本写入 / 手工改库）
      await fx.store.setNumber(PrefKey.AUDIT_RETENTION_DAYS, 30);
      const s = await fx.cfg.load();
      expect(s.auditRetentionDays).assertEqual(Retention.MIN_DAYS);
    });

    // ── 设置往返 ───────────────────────────────────────────

    it('设置写入后重新 load 应保持（含类型）', 0, async () => {
      await fx.cfg.setAuditEnabled(false);
      await fx.cfg.setAuditReportEnabled(true);
      await fx.cfg.setAuditMaskIp(false);
      await fx.cfg.setAuditRetentionDays(400);
      await fx.cfg.setViewStyle(ViewStyle.ORIGINAL);
      await fx.cfg.setImageQuality(QualityLevel.HD);
      await fx.cfg.setShowRemoteCursor(false);

      // 换一个实例重新 load，验证真的落到了存储而不是只改了内存缓存
      const again = new ConfigServiceImpl(fx.store, fx.log, fx.clock, fx.ids);
      const s = await again.load();
      expect(s.auditEnabled).assertFalse();
      expect(s.auditReportEnabled).assertTrue();
      expect(s.auditMaskIp).assertFalse();
      expect(s.auditRetentionDays).assertEqual(400);
      expect(s.viewStyle).assertEqual(ViewStyle.ORIGINAL);
      expect(s.imageQuality).assertEqual(QualityLevel.HD);
      expect(s.showRemoteCursor).assertFalse();
    });

    it('非法显示模式应被拒绝（不静默吃进去）', 0, async () => {
      let threw = false;
      try {
        await fx.cfg.setViewStyle('stretch');
      } catch (e) {
        threw = true;
      }
      expect(threw).assertTrue();
    });

    it('连接超时越界应被拒绝', 0, async () => {
      let threw = false;
      try {
        await fx.cfg.setConnectTimeoutMs(300);
      } catch (e) {
        threw = true;
      }
      expect(threw).assertTrue();
    });

    it('库里连接超时越界 → 读回时拉回默认', 0, async () => {
      await fx.store.setNumber(PrefKey.NET_CONNECT_TIMEOUT_MS, 999999);
      const s = await fx.cfg.load();
      expect(s.connectTimeoutMs).assertEqual(defaultSettings().connectTimeoutMs);
    });

    // ── 服务器地址校验（薄封装，粗粒度验一遍通路） ──────────

    it('地址校验：带端口合法 / 带 scheme 非法', 0, async () => {
      expect(fx.cfg.validateIdServer('id.example.com:21116').valid).assertTrue();
      expect(fx.cfg.validateIdServer('https://id.example.com').valid).assertFalse();
    });

    // ── 配置档案 ───────────────────────────────────────────

    it('保存档案 / 设为默认 / 删除', 0, async () => {
      const p: ServerProfile = newServerProfile('内网', 'id.example.com', fx.clock.nowMs());
      const id = await fx.cfg.saveProfile(p);
      expect(id > 0).assertTrue();

      const list = await fx.cfg.listServerProfiles();
      expect(list.length).assertEqual(1);

      await fx.cfg.setDefault(id);
      const def = await fx.cfg.getDefault();
      expect(def === null).assertFalse();
      if (def !== null) {
        expect(def.name).assertEqual('内网');
        expect(def.is_default).assertEqual(1);
      }

      await fx.cfg.removeProfile(id);
      const after = await fx.cfg.listServerProfiles();
      expect(after.length).assertEqual(0);
    });

    it('applyToCore：核心未就绪时不得抛异常（降级）', 0, async () => {
      // 未调用 setCoreBridge → core 为 null。此处必须安静返回，
      // 否则"打开设置页"就会因为核心没起来而崩。
      const p: ServerProfile = newServerProfile('公网', 'id2.example.com', fx.clock.nowMs());
      let threw = false;
      try {
        await fx.cfg.applyToCore(p);
      } catch (e) {
        threw = true;
      }
      expect(threw).assertFalse();
    });

    it('配置串导出后能原样解析回来', 0, async () => {
      const p: ServerProfile = newServerProfile('公网', 'id.example.com:21116', fx.clock.nowMs());
      p.relay_server = 'relay.example.com:21117';
      const text = fx.cfg.exportProfileText(p);
      // 导出格式必须自带版本标识，便于将来兼容旧串
      expect(text.indexOf('RDLink-Server/1') >= 0).assertTrue();

      const back: ServerProfile = await fx.cfg.parseProfileText(text);
      expect(back.name).assertEqual('公网');
      expect(back.id_server).assertEqual('id.example.com:21116');
      expect(back.relay_server).assertEqual('relay.example.com:21117');
    });

    it('解析非法配置串必须报错，不能返回半成品', 0, async () => {
      let threw = false;
      try {
        await fx.cfg.parseProfileText('RDLink-Server/1\nname=x\nid_server=https://bad.example.com\n');
      } catch (e) {
        threw = true;
      }
      expect(threw).assertTrue();
    });

    // ── 身份 ───────────────────────────────────────────────

    it('myId / deviceUuid 应稳定且不随调用变化', 0, async () => {
      // 身份来自核心层，测试用 StubCoreBridge 提供。
      // ⚠️ makeCfg() 刻意不接核心（好让"核心未就绪"的降级用例能测），
      //    所以这里必须显式接上 —— 原先漏了这一步，导致在真机上假失败。
      const core = new StubCoreBridge([]);
      await core.init('/tmp/rdlink-cfg');
      fx.cfg.setCoreBridge(core);

      const a = await fx.cfg.myId();
      const b = await fx.cfg.myId();
      expect(a).assertEqual(b);
      // 首次取值来自核心，之后再读走 Preferences 缓存 ——
      // 这正是"先写后连"能在核心未就绪时也拿到 ID 的前提（见 myId 的注释）
      expect(a.length > 0).assertTrue();

      const u = await fx.cfg.deviceUuid();
      const u2 = await fx.cfg.deviceUuid();
      expect(u).assertEqual(u2);
      expect(u.length > 0).assertTrue();
    });

    it('未接核心时 myId 返回空串、不抛错（留痕不得因取不到 ID 而失败）', 0, async () => {
      // fx 未调用 setCoreBridge → core 为 null，此处应安静降级
      const id = await fx.cfg.myId();
      expect(id.length).assertEqual(0);
    });

    it('regenerateId 必须与旧值不同', 0, async () => {
      const core = new StubCoreBridge([]);
      await core.init('/tmp/rdlink-cfg');
      fx.cfg.setCoreBridge(core);

      const before = await fx.cfg.myId();
      const after = await fx.cfg.regenerateId();
      expect(after === before).assertFalse();
      expect(after.length > 0).assertTrue();
    });

    it('未接核心时 regenerateId 必须报错（不得静默返回旧值）', 0, async () => {
      // 与 myId 的降级策略刻意不同：重新生成 ID 是**用户主动操作**，
      // 静默成功会让人以为 ID 换了、实际没换，所以要显式报错。
      let threw = false;
      try {
        await fx.cfg.regenerateId();
      } catch (e) {
        threw = true;
      }
      expect(threw).assertTrue();
    });
  });
}
