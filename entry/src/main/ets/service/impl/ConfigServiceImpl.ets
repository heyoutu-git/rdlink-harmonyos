/**
 * ConfigServiceImpl —— 配置与设置的唯一读写入口（FR-02 / FR-06）。
 *
 * 三条设计决定，写在这里以免后人误改：
 *
 * ① **内存缓存 + 落盘双写**。UI 会高频读 `current()`（每次 build 都可能调），
 *    若每次都 await Preferences，设置页滚动会明显卡顿。因此 load() 一次性预热，
 *    之后 current() 是纯内存读。代价是"外部改了 Preferences 本进程看不到" ——
 *    本应用不存在这种写入方（Preferences 只有本进程写），因此安全。
 *
 * ② **地址规范化后立刻回写**。用户输入 `rdlink.example.com`，规范化成
 *    `rdlink.example.com:21116` 后写回配置。若只在内存里规范化、库里仍存原始值，
 *    下次启动读到的又是原始值，"同一个配置在不同进程里表现不一致"。
 *
 * ③ **核心未就绪时只落盘、不报错**。冷启动时 UI 可能先于核心初始化完成，
 *    此时 applyToCore 应视为"排队等核心起来"，而不是抛错让用户看到红字。
 *    真正的应用时机在 Bootstrap 里由核心的 init 完成后重放。
 */

import { QualityLevel, ViewStyle } from '../../model/Enums';
import { ServerProfile, newServerProfile } from '../../model/Records';
import { ErrCode, fail, toAppError } from '../../model/Types';
import { DEFAULT_ID_PORT, DEFAULT_RELAY_PORT, validateAddr } from '../../common/Addr';
import { NetTimeout, PrefKey, Retention } from '../../common/Constants';
import { AddrValidation, IConfigService } from '../contract/IConfigService';
import { ICoreBridge } from '../contract/ICoreBridge';
import { IClock, IIdGen, ILogger } from '../contract/IEnv';
import { logLevelFromName } from './EnvImpl';
import { IStoreService } from '../contract/IStoreService';
import { SettingsSnapshot } from '../contract/ServiceTypes';

/** 服务器 Key 长度上限（外部配置文本导入时的防线） */
const MAX_SERVER_KEY_LEN: number = 512;
/** 配置文本总长上限，避免把整个文件当配置解析 */
const MAX_PROFILE_TEXT_LEN: number = 4096;
/** 配置文本格式头（带版本号，未来改格式时能识别并给明确提示） */
const PROFILE_MAGIC: string = 'RDLink-Server/1';

export function defaultSettings(): SettingsSnapshot {
  return {
    punchHoleUdp: true,
    disableUdp: false,
    forceRelay: false,
    connectTimeoutMs: NetTimeout.CONNECT_MS,
    viewStyle: ViewStyle.FIT,
    imageQuality: QualityLevel.BALANCED,
    showRemoteCursor: true,
    requireBiometric: false,
    logLevel: 'info',
    // 本地留痕默认开（合规能力默认可用）
    auditEnabled: true,
    // 上报默认关：把记录上传到服务器属于"向外部披露"，必须由用户显式开启（FR-11-5）
    auditReportEnabled: false,
    auditRetentionDays: Retention.SESSION_DAYS,
    // 默认打码：导出文件常在组织内传阅，默认最小化披露（FR-11-4）
    auditMaskIp: true,
    language: 'zh-Hans'
  };
}

function viewStyleOf(v: string): ViewStyle {
  if (v === ViewStyle.ORIGINAL) {
    return ViewStyle.ORIGINAL;
  }
  if (v === ViewStyle.FIT) {
    return ViewStyle.FIT;
  }
  throw fail(ErrCode.INVALID_ARGUMENT, `未知的显示模式: ${v}`);
}

function qualityOf(v: string): QualityLevel {
  if (v === QualityLevel.SMOOTH) {
    return QualityLevel.SMOOTH;
  }
  if (v === QualityLevel.BALANCED) {
    return QualityLevel.BALANCED;
  }
  if (v === QualityLevel.HD) {
    return QualityLevel.HD;
  }
  if (v === QualityLevel.CUSTOM) {
    return QualityLevel.CUSTOM;
  }
  throw fail(ErrCode.INVALID_ARGUMENT, `未知的画质档位: ${v}`);
}

/** 服务器 Key 字符集校验（RustDesk 的 key 是 base64 形态） */
function checkServerKey(key: string): string {
  if (key.length === 0) {
    return '';
  }
  if (key.length > MAX_SERVER_KEY_LEN) {
    return `服务器 Key 不能超过 ${MAX_SERVER_KEY_LEN} 个字符`;
  }
  for (let i = 0; i < key.length; i++) {
    const c: string = key.charAt(i);
    const ok: boolean =
      (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
      || c === '+' || c === '/' || c === '=' || c === '-' || c === '_';
    if (!ok) {
      return `服务器 Key 含非法字符「${c}」`;
    }
  }
  return '';
}

export class ConfigServiceImpl implements IConfigService {
  private readonly store: IStoreService;
  private readonly log: ILogger;
  private readonly clock: IClock;
  private readonly ids: IIdGen;
  /** 延迟注入，避免 Config ↔ Session 构造期循环依赖 */
  private core: ICoreBridge | null = null;
  private cache: SettingsSnapshot = defaultSettings();
  private loaded: boolean = false;

  constructor(store: IStoreService, log: ILogger, clock: IClock, ids: IIdGen) {
    this.store = store;
    this.log = log;
    this.clock = clock;
    this.ids = ids;
  }

  /** 由 Bootstrap 装配后调用 */
  setCoreBridge(core: ICoreBridge): void {
    this.core = core;
  }

  async load(): Promise<SettingsSnapshot> {
    const s: SettingsSnapshot = defaultSettings();
    try {
      s.punchHoleUdp = await this.store.getBoolean(PrefKey.NET_PUNCH_HOLE_UDP, s.punchHoleUdp);
      s.disableUdp = await this.store.getBoolean(PrefKey.NET_DISABLE_UDP, s.disableUdp);
      s.forceRelay = await this.store.getBoolean(PrefKey.NET_FORCE_RELAY, s.forceRelay);
      s.connectTimeoutMs = await this.store.getNumber(PrefKey.NET_CONNECT_TIMEOUT_MS, s.connectTimeoutMs);
      s.showRemoteCursor = await this.store.getBoolean(PrefKey.DISPLAY_SHOW_REMOTE_CURSOR, s.showRemoteCursor);
      s.requireBiometric = await this.store.getBoolean(PrefKey.SECURITY_REQUIRE_BIOMETRIC, s.requireBiometric);
      s.auditEnabled = await this.store.getBoolean(PrefKey.AUDIT_ENABLED, s.auditEnabled);
      s.auditReportEnabled = await this.store.getBoolean(PrefKey.AUDIT_REPORT_ENABLED, s.auditReportEnabled);
      s.auditMaskIp = await this.store.getBoolean(PrefKey.AUDIT_MASK_IP, s.auditMaskIp);

      const retention: number = await this.store.getNumber(PrefKey.AUDIT_RETENTION_DAYS, s.auditRetentionDays);
      // 兜底：库里若存在低于合规下限的历史值（改过库、旧版本写入），读到即拉回下限
      s.auditRetentionDays = retention < Retention.MIN_DAYS ? Retention.MIN_DAYS : retention;

      const vs: string = await this.store.getString(PrefKey.DISPLAY_VIEW_STYLE, s.viewStyle);
      s.viewStyle = viewStyleOf(vs);
      const q: string = await this.store.getString(PrefKey.DISPLAY_IMAGE_QUALITY, s.imageQuality);
      s.imageQuality = qualityOf(q);
      s.logLevel = await this.store.getString(PrefKey.LOG_LEVEL, s.logLevel);

      const timeout: number = s.connectTimeoutMs;
      if (timeout < 1000 || timeout > 120000) {
        // 越界值会让核心行为诡异（<1s 必然超时，>120s 用户以为卡死），拉回默认
        s.connectTimeoutMs = NetTimeout.CONNECT_MS;
      }
    } catch (e) {
      // 设置读失败不应让应用起不来：用默认值继续，但必须留下日志
      this.log.error(`设置读取失败，使用默认值: ${toAppError(e).message}`, 'config');
    }
    this.cache = s;
    this.loaded = true;
    return s;
  }

  current(): SettingsSnapshot {
    if (!this.loaded) {
      this.log.warn('设置尚未 load()，返回默认值', 'config');
    }
    return this.cache;
  }

  // ─────────────────────────────────────────────────────────
  // 设置项
  // ─────────────────────────────────────────────────────────

  private async putBool(key: string, v: boolean): Promise<void> {
    await this.store.setBoolean(key, v);
  }

  async setPunchHoleUdp(v: boolean): Promise<void> {
    this.cache.punchHoleUdp = v;
    await this.putBool(PrefKey.NET_PUNCH_HOLE_UDP, v);
  }

  async setDisableUdp(v: boolean): Promise<void> {
    this.cache.disableUdp = v;
    await this.putBool(PrefKey.NET_DISABLE_UDP, v);
  }

  async setForceRelay(v: boolean): Promise<void> {
    this.cache.forceRelay = v;
    await this.putBool(PrefKey.NET_FORCE_RELAY, v);
  }

  async setConnectTimeoutMs(v: number): Promise<void> {
    if (!Number.isFinite(v) || v < 1000 || v > 120000) {
      throw fail(ErrCode.INVALID_ARGUMENT, '连接超时需在 1000-120000 毫秒之间');
    }
    this.cache.connectTimeoutMs = v;
    await this.store.setNumber(PrefKey.NET_CONNECT_TIMEOUT_MS, v);
  }

  async setViewStyle(v: string): Promise<void> {
    const style: ViewStyle = viewStyleOf(v);
    this.cache.viewStyle = style;
    await this.store.setString(PrefKey.DISPLAY_VIEW_STYLE, style);
  }

  async setImageQuality(v: string): Promise<void> {
    const q: QualityLevel = qualityOf(v);
    this.cache.imageQuality = q;
    await this.store.setString(PrefKey.DISPLAY_IMAGE_QUALITY, q);
  }

  async setShowRemoteCursor(v: boolean): Promise<void> {
    this.cache.showRemoteCursor = v;
    await this.putBool(PrefKey.DISPLAY_SHOW_REMOTE_CURSOR, v);
  }

  async setRequireBiometric(v: boolean): Promise<void> {
    this.cache.requireBiometric = v;
    await this.putBool(PrefKey.SECURITY_REQUIRE_BIOMETRIC, v);
  }

  async setLogLevel(v: string): Promise<void> {
    const n: string = v.trim().toLowerCase();
    if (n !== 'debug' && n !== 'info' && n !== 'warn' && n !== 'error') {
      throw fail(ErrCode.INVALID_ARGUMENT, '日志级别只支持 debug / info / warn / error');
    }
    // ⚠️ 必须**即时生效**：Bootstrap 只在启动时读一次 log.level 并 setLevel，
    //    这里不补一刀的话，用户在设置里改日志级别对运行中的进程毫无作用，
    //    只能杀掉 App 重开 —— 2026-09-28 排查「[layout] 日志 0 条」时实锤。
    this.log.setLevel(logLevelFromName(n));
    this.cache.logLevel = n;
    await this.store.setString(PrefKey.LOG_LEVEL, n);
  }

  async setAuditEnabled(v: boolean): Promise<void> {
    this.cache.auditEnabled = v;
    await this.putBool(PrefKey.AUDIT_ENABLED, v);
  }

  async setAuditReportEnabled(v: boolean): Promise<void> {
    this.cache.auditReportEnabled = v;
    await this.putBool(PrefKey.AUDIT_REPORT_ENABLED, v);
  }

  /**
   * 保留天数有**硬下限** 180 天（PRD §3.9 合规要求）。
   *
   * 为什么在服务层而不是 UI 层拦：UI 只是其中一条调用路径，配置导入、
   * 未来可能的自动化脚本都会走这里。合规下限必须落在服务层，UI 的灰色不可点
   * 只是体验优化，不是保证。
   */
  async setAuditRetentionDays(days: number): Promise<void> {
    if (!Number.isFinite(days) || Math.floor(days) !== days) {
      throw fail(ErrCode.INVALID_ARGUMENT, '保留天数必须是整数');
    }
    if (days < Retention.MIN_DAYS) {
      throw fail(
        ErrCode.INVALID_ARGUMENT,
        `留痕保留天数不得低于 ${Retention.MIN_DAYS} 天（合规要求）`,
        `requested=${days}`
      );
    }
    if (days > 3650) {
      throw fail(ErrCode.INVALID_ARGUMENT, '保留天数不得超过 3650 天');
    }
    this.cache.auditRetentionDays = days;
    await this.store.setNumber(PrefKey.AUDIT_RETENTION_DAYS, days);
  }

  async setAuditMaskIp(v: boolean): Promise<void> {
    this.cache.auditMaskIp = v;
    await this.putBool(PrefKey.AUDIT_MASK_IP, v);
  }

  // ─────────────────────────────────────────────────────────
  // 服务器配置
  // ─────────────────────────────────────────────────────────

  validateIdServer(input: string): AddrValidation {
    return validateAddr(input, DEFAULT_ID_PORT);
  }

  validateRelayServer(input: string): AddrValidation {
    return validateAddr(input, DEFAULT_RELAY_PORT);
  }

  async listServerProfiles(): Promise<ServerProfile[]> {
    return this.store.listServerProfiles();
  }

  async getDefault(): Promise<ServerProfile | null> {
    return this.store.getDefaultServerProfile();
  }

  async saveProfile(p: ServerProfile): Promise<number> {
    const idV: AddrValidation = this.validateIdServer(p.id_server);
    if (!idV.valid) {
      throw fail(ErrCode.CONFIG_INVALID, `ID 服务器地址不合法：${idV.reason}`);
    }
    const normalized: ServerProfile = this.normalizeProfile(p);
    const id: number = await this.store.upsertServerProfile(normalized);
    this.log.info(`服务器配置已保存: ${normalized.name}`, 'config');
    return id;
  }

  async removeProfile(id: number): Promise<void> {
    if (id <= 0) {
      throw fail(ErrCode.INVALID_ARGUMENT, '配置 ID 不合法');
    }
    await this.store.deleteServerProfile(id);
  }

  async setDefault(id: number): Promise<void> {
    if (id <= 0) {
      throw fail(ErrCode.INVALID_ARGUMENT, '配置 ID 不合法');
    }
    await this.store.setDefaultServerProfile(id);
  }

  /**
   * 应用服务器配置到核心（FR-02-4：变更后无需重启应用）。
   *
   * 核心未就绪时不抛错 —— 冷启动竞态下 UI 可能先于核心完成初始化，
   * 此时把配置落盘即可，由 Bootstrap 在核心就绪后重放。
   */
  async applyToCore(p: ServerProfile): Promise<void> {
    const idV: AddrValidation = this.validateIdServer(p.id_server);
    if (!idV.valid) {
      throw fail(ErrCode.CONFIG_INVALID, `ID 服务器地址不合法：${idV.reason}`);
    }
    let relay: string = '';
    const rawRelay: string = p.relay_server === null ? '' : p.relay_server;
    if (rawRelay.length > 0) {
      const rV: AddrValidation = this.validateRelayServer(rawRelay);
      if (!rV.valid) {
        throw fail(ErrCode.CONFIG_INVALID, `中继服务器地址不合法：${rV.reason}`);
      }
      relay = rV.normalized;
    }
    const rawKey: string = p.server_key === null ? '' : p.server_key;
    const keyReason: string = checkServerKey(rawKey);
    if (keyReason.length > 0) {
      throw fail(ErrCode.CONFIG_INVALID, keyReason);
    }

    if (this.core !== null && this.core.isReady()) {
      try {
        await this.core.setServerConfig(idV.normalized, relay, rawKey);
      } catch (e) {
        throw fail(ErrCode.CORE, '服务器配置应用失败', toAppError(e).message);
      }
      this.log.info(`服务器配置已应用到核心: ${idV.normalized}`, 'config');
    } else {
      this.log.warn('核心未就绪，服务器配置已落盘，待核心启动后应用', 'config');
    }

    // 只回写已存在的配置，避免把"试填未保存"的输入意外插入库
    if (p.id > 0) {
      p.id_server = idV.normalized;
      p.relay_server = relay.length > 0 ? relay : null;
      p.server_key = rawKey.length > 0 ? rawKey : null;
      p.updated_at = this.clock.nowMs();
      await this.store.upsertServerProfile(p);
    }
  }

  /** 校验并规范化各字段；不合法时抛 CONFIG_INVALID */
  private normalizeProfile(p: ServerProfile): ServerProfile {
    const idV: AddrValidation = this.validateIdServer(p.id_server);
    if (!idV.valid) {
      throw fail(ErrCode.CONFIG_INVALID, `ID 服务器地址不合法：${idV.reason}`);
    }
    const name: string = p.name.trim();
    if (name.length === 0) {
      throw fail(ErrCode.INVALID_ARGUMENT, '配置名称不能为空');
    }
    const out: ServerProfile = {
      id: p.id,
      name: name,
      id_server: idV.normalized,
      relay_server: null,
      server_key: null,
      is_default: p.is_default,
      created_at: p.created_at > 0 ? p.created_at : this.clock.nowMs(),
      updated_at: this.clock.nowMs()
    };
    const rawRelay: string = p.relay_server === null ? '' : p.relay_server.trim();
    if (rawRelay.length > 0) {
      const rV: AddrValidation = this.validateRelayServer(rawRelay);
      if (!rV.valid) {
        throw fail(ErrCode.CONFIG_INVALID, `中继服务器地址不合法：${rV.reason}`);
      }
      out.relay_server = rV.normalized;
    }
    const rawKey: string = p.server_key === null ? '' : p.server_key.trim();
    const keyReason: string = checkServerKey(rawKey);
    if (keyReason.length > 0) {
      throw fail(ErrCode.CONFIG_INVALID, keyReason);
    }
    out.server_key = rawKey.length > 0 ? rawKey : null;
    return out;
  }

  // ─────────────────────────────────────────────────────────
  // 配置文本导入 / 导出（FR-02-6）
  // ─────────────────────────────────────────────────────────

  /**
   * 导出行式配置文本（用于二维码 / 剪贴板传递）。
   *
   * 为什么自定义格式而不是 JSON：JSON 需要一层"键名 → 字段"的映射才能校验，
   * 而这层映射在 ArkTS 里只能靠遍历 Object（动态索引受限，容易在运行期才发现问题）。
   * 行式格式解析是纯字符串处理，可被离线用例完全覆盖，且坏输入能给出精确行号级提示。
   */
  exportProfileText(p: ServerProfile): string {
    const lines: string[] = [PROFILE_MAGIC];
    lines.push(`name=${p.name}`);
    lines.push(`id_server=${p.id_server}`);
    if (p.relay_server !== null && p.relay_server.length > 0) {
      lines.push(`relay_server=${p.relay_server}`);
    }
    if (p.server_key !== null && p.server_key.length > 0) {
      lines.push(`server_key=${p.server_key}`);
    }
    return lines.join('\n');
  }

  async parseProfileText(text: string): Promise<ServerProfile> {
    if (text.length > MAX_PROFILE_TEXT_LEN) {
      throw fail(ErrCode.CONFIG_INVALID, '配置文本过长，可能不是有效的服务器配置');
    }
    const raw: string = text.replace(/\r\n/g, '\n').replace(/\r/g, '\n');
    const lines: string[] = raw.split('\n');
    let name = '';
    let idServer = '';
    let relay = '';
    let key = '';
    let magicSeen = false;

    for (let i = 0; i < lines.length; i++) {
      let line: string = lines[i].trim();
      if (line.length === 0) {
        continue;
      }
      if (line.startsWith(PROFILE_MAGIC)) {
        magicSeen = true;
        continue;
      }
      if (line.charAt(0) === '#') {
        continue;
      }
      const eq: number = line.indexOf('=');
      if (eq <= 0) {
        throw fail(ErrCode.CONFIG_INVALID, `配置第 ${i + 1} 行缺少「=」`);
      }
      const k: string = line.substring(0, eq).trim().toLowerCase();
      const v: string = line.substring(eq + 1).trim();
      if (k === 'name') {
        name = v;
      } else if (k === 'id_server' || k === 'host' || k === 'server') {
        idServer = v;
      } else if (k === 'relay_server' || k === 'relay') {
        relay = v;
      } else if (k === 'server_key' || k === 'key') {
        key = v;
      }
      // 未知键忽略：为了向前兼容（新版本导出的文本里多出的字段，旧版本能读）
    }

    if (!magicSeen && idServer.length === 0) {
      throw fail(ErrCode.CONFIG_INVALID, `配置缺少 id_server 字段（期望首行是 ${PROFILE_MAGIC}）`);
    }
    if (idServer.length === 0) {
      throw fail(ErrCode.CONFIG_INVALID, '配置缺少 id_server 字段');
    }

    const p: ServerProfile = newServerProfile(name.length > 0 ? name : '导入配置', idServer, this.clock.nowMs());
    p.relay_server = relay.length > 0 ? relay : null;
    p.server_key = key.length > 0 ? key : null;
    // 复用同一条规范化路径，保证"导入"与"手填"得到完全一致的落库值
    return this.normalizeProfile(p);
  }

  // ─────────────────────────────────────────────────────────
  // 本机标识
  // ─────────────────────────────────────────────────────────

  /**
   * 本机 ID。
   *
   * 缓存到 Preferences 的原因：会话留痕的 controller_id 要在**连接发起前**就写入
   * （先写后连），那时核心可能还没就绪 —— 走核心取 ID 会失败并留下空 controller_id。
   * 缓存后即使核心没起来也能拿到 ID；确实拿不到时返回空串而不是抛错，
   * 因为"拿不到 ID"绝不能让留痕写入失败。
   */
  async myId(): Promise<string> {
    const cached: string = await this.store.getString(PrefKey.APP_ID, '');
    if (cached.length > 0) {
      return cached;
    }
    if (this.core === null || !this.core.isReady()) {
      this.log.warn('核心未就绪，本机 ID 暂不可用', 'config');
      return '';
    }
    try {
      const id: string = await this.core.getMyId();
      if (id.length > 0) {
        await this.store.setString(PrefKey.APP_ID, id);
      }
      return id;
    } catch (e) {
      this.log.warn(`读取本机 ID 失败: ${toAppError(e).message}`, 'config');
      return '';
    }
  }

  /** 设备 UUID：与"本机 ID"不同，它标识**安装实例**，重装即变（登录留痕用它） */
  async deviceUuid(): Promise<string> {
    const cached: string = await this.store.getString(PrefKey.APP_UUID, '');
    if (cached.length > 0) {
      return cached;
    }
    const fresh: string = this.ids.uuid();
    await this.store.setString(PrefKey.APP_UUID, fresh);
    return fresh;
  }

  async regenerateId(): Promise<string> {
    if (this.core === null || !this.core.isReady()) {
      throw fail(ErrCode.NOT_INITIALIZED, '核心服务尚未就绪，无法重新生成 ID');
    }
    try {
      const id: string = await this.core.regenerateId();
      await this.store.setString(PrefKey.APP_ID, id);
      this.log.info('本机 ID 已重新生成', 'config');
      return id;
    } catch (e) {
      throw fail(ErrCode.CORE, '重新生成 ID 失败', toAppError(e).message);
    }
  }
}
