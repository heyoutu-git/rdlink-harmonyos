/**
 * Bootstrap —— 全工程**唯一**的装配点（PRD §5.3 SL-3）。
 *
 * 只有本文件允许 import `impl/` 并 `new` 具体实现类。
 * pages/ 与 view/ 只 import `contract/` 与 `ServiceLocator`，
 * 因此换掉任何一层实现（例：测试里换内存存储、换假 HTTP）都不需要动 UI 代码。
 *
 * ─────────────────────────────────────────────────────────────
 * 装配顺序不是随意的，有三条硬性依赖：
 *
 * ① **循环依赖必须靠延迟注入解开**。
 *    Audit 需要令牌（ITokenSource），Account 需要写登录留痕（IAuditService）。
 *    二者直接互构造会死循环。这里的解法：先造 Audit（此时 tokens 为 null），
 *    再造 Account，最后用 setTokenSource/setAccountService 回填。
 *    同理 Config ↔ Session（applyToCore 需要 ICoreBridge）走 setCoreBridge。
 *    这就是为什么这些 impl 上都有一对 setXxx() 而构造函数里没有它们。
 *
 * ② **store.init() 必须最先完成**。cfg.load()、account.load()、audit.init()
 *    全都要读盘；store 未 init 就调用，会得到"存储未装配"的错。
 *
 * ③ **核心初始化失败不能阻断整体启动**。核心缺失（RDLINK_CORE_ABSENT 桩构建）
 *    时仍要能进设置页、看留痕、导出 —— 否则用户连"为什么不能用"都看不到。
 *    故 session.init() 的异常被捕获成 coreError 交给 UI 展示（FR-01-1）。
 */

import { common } from '@kit.AbilityKit';

import { ServiceLocator } from './ServiceLocator';
// 注意：这里**刻意不 import IConfigService** —— 装配期需要 setCoreBridge，
// 而它只存在于 ConfigServiceImpl，故 cfg 以具体类型持有（见下方 ⑥）。
// （实测 ArkTS 对未使用的 import 并不报错；写这句注释是为了避免读者
//   误以为 cfg 是接口类型、进而把 setCoreBridge 又加回 contract。）
import { ICoreBridge } from './contract/ICoreBridge';
import { ICrypto, ILogger } from './contract/IEnv';
import { ISessionService } from './contract/ISessionService';
import { StartupDiagnostics, emptyStartupDiagnostics } from './contract/ServiceTypes';

import { AccountServiceImpl } from './impl/AccountServiceImpl';
import { AuditServiceImpl } from './impl/AuditServiceImpl';
import { ConfigServiceImpl } from './impl/ConfigServiceImpl';
import { ConsoleHttpClient } from './impl/ConsoleHttpClient';
import { CoreBridgeImpl } from './impl/CoreBridgeImpl';
import { CryptoIdGen, HilogLogger, HuksCrypto, SystemClock, UnavailableCrypto, logLevelFromName } from './impl/EnvImpl';
import { PreferencesPrefBackend } from './impl/PreferencesPrefBackend';
import { SessionServiceImpl } from './impl/SessionServiceImpl';
import { StoreServiceImpl } from './impl/StoreServiceImpl';
import { SystemServiceImpl } from './impl/SystemServiceImpl';

import { toAppError } from '../model/Types';

/** 后台维护间隔：清理过期留痕 + 补传。6 小时一次，避免每日 03:30 那种"必须开着机"的假设。 */
const MAINTENANCE_INTERVAL_MS: number = 6 * 60 * 60 * 1000;

/**
 * 装配结果。类型定义在 contract/ServiceTypes.ets，页面不经 Bootstrap 也能读到
 * （避免页面为读一个诊断对象而间接依赖 impl 层）。
 */
export type BootstrapResult = StartupDiagnostics;

export class Bootstrap {
  private static installed: boolean = false;
  private static result: StartupDiagnostics = emptyStartupDiagnostics();
  private static core: ICoreBridge | null = null;
  private static maintTimer: number = -1;

  /**
   * 装配全部服务。
   *
   * 幂等：EntryAbility 的 onCreate 与 onWindowStageCreate 都可能触发，
   * 而 RDB 重复打开、长时任务重复申请都会踩坑。故入口先判 installed。
   */
  static async install(ctx: common.Context): Promise<StartupDiagnostics> {
    if (Bootstrap.installed) {
      return Bootstrap.result;
    }

    const log: ILogger = new HilogLogger(ServiceLocator.defaultLogLevel());
    const clock = new SystemClock();
    const ids = new CryptoIdGen();

    // 先装配"无依赖"的环境件：后面任何一步失败都要有日志可看
    ServiceLocator.setLogger(log);
    ServiceLocator.setClock(clock);
    ServiceLocator.setIdGen(ids);

    const crypto: ICrypto = Bootstrap.buildCrypto(log);
    ServiceLocator.setCrypto(crypto);

    const http = new ConsoleHttpClient(log);
    ServiceLocator.setHttp(http);

    const pref = new PreferencesPrefBackend(ctx);
    const store = new StoreServiceImpl(ctx, log, clock, pref);
    const system = new SystemServiceImpl(ctx, log);
    const core: ICoreBridge = new CoreBridgeImpl(log);
    Bootstrap.core = core;

    // cfg 声明为**具体类型**而不是 IConfigService：setCoreBridge 是装配期专有的
    // 延迟注入方法，刻意不写进 contract（否则每个 IConfigService 实现都被迫实现它）。
    // 这也与下面 audit.setTokenSource/setAccountService 的写法一致 —— 装配方法只属于 impl。
    const cfg: ConfigServiceImpl = new ConfigServiceImpl(store, log, clock, ids);
    const audit = new AuditServiceImpl(store, cfg, http, log, clock, ids);
    const account = new AccountServiceImpl(store, cfg, http, log, clock, crypto, audit);
    const session: ISessionService = new SessionServiceImpl(
      core, audit, cfg, log, clock, ids, ctx.filesDir
    );

    // 延迟注入，解循环依赖（见文件头 ①）
    cfg.setCoreBridge(core);
    audit.setTokenSource(account);
    audit.setAccountService(account);

    ServiceLocator.setStore(store);
    ServiceLocator.setConfig(cfg);
    ServiceLocator.setSystem(system);
    ServiceLocator.setSession(session);
    ServiceLocator.setAccount(account);
    ServiceLocator.setAudit(audit);

    // 标记已装配要放在最前：即使下面某一步抛错，UI 也能拿到服务对象
    // 并展示错误，而不是在 ServiceLocator 上抛 NOT_INITIALIZED 二次伤害。
    ServiceLocator.markInstalled();
    ServiceLocator.setStartup(Bootstrap.result);
    Bootstrap.installed = true;

    // ── ① 存储（唯一可能致命的环节）──
    try {
      await store.init();
      Bootstrap.result.storeReady = true;
    } catch (e) {
      const msg: string = toAppError(e).message;
      Bootstrap.result.storeReady = false;
      Bootstrap.result.fatalError = `本地数据库初始化失败：${msg}`;
      log.error(`存储初始化失败，应用进入只读降级: ${msg}`, 'bootstrap');
      // 存储不可用时后面的 load() 必然也失败，直接返回，避免刷一屏噪音日志
      return Bootstrap.result;
    }

    // ── ② 设置 ──
    try {
      const snap = await cfg.load();
      log.setLevel(logLevelFromName(snap.logLevel));
    } catch (e) {
      log.warn(`设置加载异常，使用默认值: ${toAppError(e).message}`, 'bootstrap');
    }

    // ── ③ 账号（未登录是受支持的状态，不算失败）──
    try {
      await account.load();
    } catch (e) {
      log.warn(`账号状态加载异常: ${toAppError(e).message}`, 'bootstrap');
    }

    // ── ④ 留痕（启动补扫：把进程被杀时没入队的会话补齐）──
    try {
      await audit.init();
    } catch (e) {
      log.warn(`留痕初始化异常: ${toAppError(e).message}`, 'bootstrap');
    }

    // ── ⑤ 核心（失败只降级，不进错误页）──
    try {
      await session.init();
      Bootstrap.result.coreReady = true;
    } catch (e) {
      const msg: string = toAppError(e).message;
      Bootstrap.result.coreReady = false;
      Bootstrap.result.coreError = msg;
      log.error(`核心不可用，远程控制功能已禁用: ${msg}`, 'bootstrap');
    }

    // ── ⑥ 后台维护（不 await：网络补传可能很慢，不能拖住启动）──
    Bootstrap.startMaintenance(log);
    Bootstrap.runMaintenance(log);

    log.info(
      `装配完成: store=${Bootstrap.result.storeReady} core=${Bootstrap.result.coreReady}`,
      'bootstrap'
    );
    return Bootstrap.result;
  }

  /** 上一次装配结果（UI 在 onWindowStageCreate 里直接读，不必等 install 的 Promise） */
  static lastResult(): StartupDiagnostics {
    return Bootstrap.result;
  }

  /** 核心桥（仅供 Bootstrap 自身在 shutdown 时注销回调） */
  static coreBridge(): ICoreBridge | null {
    return Bootstrap.core;
  }

  /**
   * 构造加密件。
   *
   * 失败时降级为 UnavailableCrypto 而不是让装配失败 —— 理由见 UnavailableCrypto 注释。
   * 这里必须 catch 的原因是 HuksCrypto 的构造期就创建 Random 实例，可能抛。
   */
  private static buildCrypto(log: ILogger): ICrypto {
    try {
      return new HuksCrypto();
    } catch (e) {
      const msg: string = toAppError(e).message;
      log.error(`加密框架不可用，登录令牌将无法保存: ${msg}`, 'bootstrap');
      return new UnavailableCrypto(msg);
    }
  }

  private static startMaintenance(log: ILogger): void {
    if (Bootstrap.maintTimer >= 0) {
      return;
    }
    Bootstrap.maintTimer = setInterval(() => {
      Bootstrap.runMaintenance(log);
    }, MAINTENANCE_INTERVAL_MS);
  }

  /**
   * 跑一轮维护：先补传，再按保留期清理。
   *
   * **顺序不能反**：先清理会把"还没上报但已过保留期"的记录删掉吗？
   * 不会 —— store.cleanup 的 protectUnreported 参数保证未上报记录不被删
   * （上报开启时）。但先把能传的传出去，能减少保留期内堆积的未上报量，
   * 让"已上报"的判定尽快生效。
   *
   * 全部 best-effort：维护失败不能影响用户正在做的事。
   */
  private static runMaintenance(log: ILogger): void {
    if (!Bootstrap.result.storeReady || !ServiceLocator.isInstalled()) {
      return;
    }
    Bootstrap.maintainOnce(log).catch((e: Object): void => {
      log.warn(`后台维护异常: ${toAppError(e).message}`, 'bootstrap');
    });
  }

  /** 维护的实际内容；自带错误处理，调用方只需 catch 兜底 */
  private static async maintainOnce(log: ILogger): Promise<void> {
    const audit = ServiceLocator.audit();
    try {
      await audit.flushOutbox();
    } catch (e) {
      log.debug(`补传失败（已留队，下次重试）: ${toAppError(e).message}`, 'bootstrap');
    }
    try {
      const removed: number = await audit.cleanup();
      if (removed > 0) {
        log.info(`按保留期清理了 ${removed} 条过期留痕`, 'bootstrap');
      }
    } catch (e) {
      log.warn(`留痕清理失败: ${toAppError(e).message}`, 'bootstrap');
    }
  }

  /**
   * 退出清理（EntryAbility.onDestroy 调用）。
   *
   * 顺序：停长时任务 → 退订网络 → 注销核心回调 → 补传一次 → 关库。
   *
   * 为什么补传放在关库前：出队队列读的是 RDB，库关了就读不到了。
   * 为什么补传不能 await 太久：onDestroy 有时间预算，超时会被系统强杀，
   * 因此这里只发起不等待完成 —— 未传完的记录仍在库里，下次启动会继续
   * （这正是"幂等 + 可离线"设计的意义）。
   */
  static async shutdown(): Promise<void> {
    if (Bootstrap.maintTimer >= 0) {
      clearInterval(Bootstrap.maintTimer);
      Bootstrap.maintTimer = -1;
    }
    if (!ServiceLocator.isInstalled()) {
      return;
    }
    const log = ServiceLocator.log();

    try {
      await ServiceLocator.system().stopBackgroundTask();
    } catch (e) {
      log.debug(`退出时停止长时任务失败: ${toAppError(e).message}`, 'bootstrap');
    }
    if (Bootstrap.core !== null) {
      Bootstrap.core.offAll();
    }
    try {
      await ServiceLocator.audit().flushOutbox();
    } catch (e) {
      log.debug(`退出时补传失败（下次启动继续）: ${toAppError(e).message}`, 'bootstrap');
    }
    try {
      await ServiceLocator.store().close();
    } catch (e) {
      log.warn(`关闭数据库失败: ${toAppError(e).message}`, 'bootstrap');
    }
    // 刻意**不**重置 ServiceLocator：onDestroy 之后可能还有一次 UI 渲染
    // （动画收尾），此时取到 null 槽位会抛 NOT_INITIALIZED 造成闪退。
    Bootstrap.installed = false;
  }

  /** 仅供测试：重置装配状态 */
  static resetForTest(): void {
    Bootstrap.installed = false;
    Bootstrap.result = emptyStartupDiagnostics();
    Bootstrap.core = null;
  }
}
