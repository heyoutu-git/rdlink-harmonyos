/**
 * ServiceLocator —— 唯一的服务装配点（PRD §5.3 SL-3）。
 *
 * ⚠️ 本文件**刻意不 import 任何 `impl/`**。
 *    装配动作放在 service/Bootstrap.ets，由 EntryAbility 调用一次。
 *    这样切分的好处：
 *      · 定位器本身零依赖，测试里可随意替换任何一个槽位；
 *      · `pages/` 与 `view/` 只 import 本文件 + `contract/`，天然满足 SL-1；
 *      · 不引入任何 IOC 框架或反射（PRD 明确不引），靠显式类型槽位即可。
 *
 * 与 PRD 示例的差异说明：
 *    PRD §5.3 示意了 `register<IAuditService>('IAuditService', impl)` 这种
 *    字符串键 + 泛型的写法。ArkTS 是静态类型语言且不支持反射，字符串键必然
 *    退化成 `Object` 再 `as` 回接口的强转 —— 而 ArkTS 对 `as` 的跨类型转换
 *    有限制，且强转失败只会在运行期炸。因此改为**显式具名槽位**：
 *    类型安全、无需强转、IDE 可跳转。设计意图（单一装配点 + 可整表替换）完全保留。
 */

import { IAccountService } from './contract/IAccountService';
import { IAuditService } from './contract/IAuditService';
import { IConfigService } from './contract/IConfigService';
import {
  IClock,
  ICrypto,
  IHttpClient,
  IIdGen,
  ILogger,
  LogLevel
} from './contract/IEnv';
import { ISessionService } from './contract/ISessionService';
import { IStoreService } from './contract/IStoreService';
import { ISystemService } from './contract/ISystemService';
import { StartupDiagnostics, emptyStartupDiagnostics } from './contract/ServiceTypes';
import { ErrCode, fail } from '../model/Types';

export class ServiceLocator {
  private static _store: IStoreService | null = null;
  private static _config: IConfigService | null = null;
  private static _session: ISessionService | null = null;
  private static _system: ISystemService | null = null;
  private static _account: IAccountService | null = null;
  private static _audit: IAuditService | null = null;

  private static _clock: IClock | null = null;
  private static _ids: IIdGen | null = null;
  private static _log: ILogger | null = null;
  private static _http: IHttpClient | null = null;
  private static _crypto: ICrypto | null = null;

  /**
   * 启动诊断。
   *
   * 与上面那些槽位不同，它**有默认值**而不是 null：页面在任何时候读它
   * 都必须拿得到一个对象 —— 在 Bootstrap 完成之前读到的就是"都还没起来"，
   * 这比抛 NOT_INITIALIZED 更符合页面渲染需求（页面只是要展示状态）。
   */
  private static _startup: StartupDiagnostics = emptyStartupDiagnostics();

  private static _installed: boolean = false;

  // ── 注册 ─────────────────────────────────────────────────

  static setStore(s: IStoreService): void {
    ServiceLocator._store = s;
  }

  static setConfig(s: IConfigService): void {
    ServiceLocator._config = s;
  }

  static setSession(s: ISessionService): void {
    ServiceLocator._session = s;
  }

  static setSystem(s: ISystemService): void {
    ServiceLocator._system = s;
  }

  static setAccount(s: IAccountService): void {
    ServiceLocator._account = s;
  }

  static setAudit(s: IAuditService): void {
    ServiceLocator._audit = s;
  }

  static setClock(c: IClock): void {
    ServiceLocator._clock = c;
  }

  static setIdGen(g: IIdGen): void {
    ServiceLocator._ids = g;
  }

  static setLogger(l: ILogger): void {
    ServiceLocator._log = l;
  }

  static setHttp(h: IHttpClient): void {
    ServiceLocator._http = h;
  }

  static setCrypto(c: ICrypto): void {
    ServiceLocator._crypto = c;
  }

  static markInstalled(): void {
    ServiceLocator._installed = true;
  }

  static setStartup(d: StartupDiagnostics): void {
    ServiceLocator._startup = d;
  }

  static startup(): StartupDiagnostics {
    return ServiceLocator._startup;
  }

  static isInstalled(): boolean {
    return ServiceLocator._installed;
  }

  // ── 解析 ─────────────────────────────────────────────────

  static store(): IStoreService {
    return requireNotNull(ServiceLocator._store, 'IStoreService');
  }

  static config(): IConfigService {
    return requireNotNull(ServiceLocator._config, 'IConfigService');
  }

  static session(): ISessionService {
    return requireNotNull(ServiceLocator._session, 'ISessionService');
  }

  static system(): ISystemService {
    return requireNotNull(ServiceLocator._system, 'ISystemService');
  }

  static account(): IAccountService {
    return requireNotNull(ServiceLocator._account, 'IAccountService');
  }

  static audit(): IAuditService {
    return requireNotNull(ServiceLocator._audit, 'IAuditService');
  }

  static clock(): IClock {
    return requireNotNull(ServiceLocator._clock, 'IClock');
  }

  static ids(): IIdGen {
    return requireNotNull(ServiceLocator._ids, 'IIdGen');
  }

  static log(): ILogger {
    return requireNotNull(ServiceLocator._log, 'ILogger');
  }

  static http(): IHttpClient {
    return requireNotNull(ServiceLocator._http, 'IHttpClient');
  }

  static crypto(): ICrypto {
    return requireNotNull(ServiceLocator._crypto, 'ICrypto');
  }

  // ── 便捷 ─────────────────────────────────────────────────

  /** 统一时间入口：全工程不得直接调用 Date.now()，一律走这里（便于测试） */
  static nowMs(): number {
    return ServiceLocator.clock().nowMs();
  }

  /**
   * 测试期重置。
   * 生产代码**不得**调用 —— 加入 _installed 复位是为了让用例之间互不污染。
   */
  static reset(): void {
    ServiceLocator._store = null;
    ServiceLocator._config = null;
    ServiceLocator._session = null;
    ServiceLocator._system = null;
    ServiceLocator._account = null;
    ServiceLocator._audit = null;
    ServiceLocator._clock = null;
    ServiceLocator._ids = null;
    ServiceLocator._log = null;
    ServiceLocator._http = null;
    ServiceLocator._crypto = null;
    ServiceLocator._startup = emptyStartupDiagnostics();
    ServiceLocator._installed = false;
  }

  /** 生产默认日志级别（可由设置覆盖） */
  static defaultLogLevel(): LogLevel {
    return LogLevel.INFO;
  }
}

/**
 * 槽位未装配时给出明确错误，而不是返回 null 让调用方空指针。
 *
 * 用泛型而不是 `Object` + `as` 强转：ArkTS 对跨类型 `as` 有限制，
 * 且强转失败只在运行期暴露；泛型由参数直接推断 T，编译期即类型安全。
 */
function requireNotNull<T>(v: T | null, name: string): T {
  if (v === null) {
    throw fail(
      ErrCode.NOT_INITIALIZED,
      `服务未装配: ${name}。请确认 EntryAbility 已调用 Bootstrap.install()`,
      name
    );
  }
  return v;
}
