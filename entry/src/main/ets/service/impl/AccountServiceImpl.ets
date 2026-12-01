/**
 * AccountServiceImpl —— 账号登录与令牌（FR-11-5 / FR-11-6 / FR-11-10）。
 *
 * 同时实现 IAccountService 与 ITokenSource：
 *   ITokenSource 是专门抽出来打断「Audit ↔ Account」循环依赖的（见 ServiceTypes.ets）。
 *   让本类同时扮演两个角色，比再包一层适配器更直接，也少一个可装配错的位置。
 *
 * 四条不可违反的约束，逐条对应实现：
 *
 * ① **绝不持久化口令**。因此**没有**静默刷新能力 —— 控制台只提供 login / logout
 *    两个端点，没有 refresh。令牌快过期时只能清空并请用户重新登录。
 *    这是刻意的取舍：为了"免密续期"而把口令存下来（哪怕是加密的），
 *    会将泄漏面从"有时效的令牌"扩大到"长期有效的口令"，代价远大于收益。
 *
 * ② **登录成功与失败都写留痕**（FR-11-6）。失败原因经过脱敏，
 *    且对外错误码不区分"账号不存在"与"口令错误"（服务端已如此，客户端不得擅自细化）。
 *
 * ③ **令牌密文落盘**，AAD 绑定 API 地址。这样即使密文被原样拷到另一个控制台，
 *    也解不开 —— 换来的是"换服务器必须重新登录"，这个代价是合理的。
 *
 * ④ **令牌永不进日志、不进导出、不进上报负载**。本文件里所有日志只打
 *    "动作 + 结果 + 脱敏原因"，不打请求体（请求体含口令）。
 */

import { LoginAction, LoginResult } from '../../model/Enums';
import {
  Console2FASetupResponse,
  ConsoleErrorResponse,
  ConsoleLoginRequest,
  ConsoleLoginResponse,
  ConsoleMeResponse,
  ConsoleRegisterRequest,
  ConsoleVersionResponse
} from '../../model/Dto';
import { ErrCode, fail, toAppError } from '../../model/Types';
import { ConsoleApi, FieldLimit, NetTimeout, PrefKey } from '../../common/Constants';
import { IAccountService, LoginInput, RegisterInput } from '../contract/IAccountService';
import { IAuditService } from '../contract/IAuditService';
import { IConfigService } from '../contract/IConfigService';
import { HttpResponse, IClock, ICrypto, IHttpClient, ILogger } from '../contract/IEnv';
import { IStoreService } from '../contract/IStoreService';
import { AuthState, ITokenSource, emptyAuthState } from '../contract/ServiceTypes';

/**
 * 令牌到期前的提前失效窗口。
 * 60 秒：留足一次上报请求往返，避免"校验时还没过期、到达服务端就过期"的边界失败。
 */
const EXPIRY_SKEW_MS: number = 60 * 1000;

/** 令牌密文的 AAD（绑定服务器地址，防止密文跨服务端复用） */
function tokenAad(apiUrl: string): string {
  return `rdlink.token|${apiUrl}`;
}

/**
 * 规范化控制台地址。
 *
 * 与核心服务器地址（host:port）不同，这里是完整的 URL：必须有协议头。
 * 用户常直接粘贴带尾斜杠的地址，故统一去掉尾斜杠，避免拼出 `//api/v1/...`。
 */
export function normalizeApiUrl(raw: string): string {
  let s: string = raw.trim();
  if (s.length === 0) {
    throw fail(ErrCode.CONFIG_INVALID, '控制台地址不能为空');
  }
  while (s.length > 0 && s.charAt(s.length - 1) === '/') {
    s = s.substring(0, s.length - 1);
  }
  const lower: string = s.toLowerCase();
  if (!lower.startsWith('http://') && !lower.startsWith('https://')) {
    throw fail(ErrCode.CONFIG_INVALID, '控制台地址需要以 http:// 或 https:// 开头');
  }
  // 明文 http 只允许内网/本机；公网明文 HTTP 会把口令暴露在链路上
  if (lower.startsWith('http://') && !isPrivateHost(s)) {
    throw fail(ErrCode.CONFIG_INVALID, '该地址不是内网地址，请使用 https:// 以避免口令在链路上明文传输');
  }
  if (s.length > FieldLimit.API_SERVER) {
    throw fail(ErrCode.CONFIG_INVALID, `控制台地址不能超过 ${FieldLimit.API_SERVER} 个字符`);
  }
  // 去掉路径：控制台 API 路径由 ConsoleApi 决定，用户不应自带路径
  const schemeEnd: number = s.indexOf('://') + 3;
  const slash: number = s.indexOf('/', schemeEnd);
  if (slash >= 0) {
    s = s.substring(0, slash);
  }
  if (s.length <= schemeEnd) {
    throw fail(ErrCode.CONFIG_INVALID, '控制台地址缺少主机名');
  }
  return s;
}

function isPrivateHost(url: string): boolean {
  const schemeEnd: number = url.indexOf('://') + 3;
  let rest: string = url.substring(schemeEnd);
  const slash: number = rest.indexOf('/');
  if (slash >= 0) {
    rest = rest.substring(0, slash);
  }
  const colon: number = rest.lastIndexOf(':');
  let host: string = colon > 0 ? rest.substring(0, colon) : rest;
  if (host.charAt(0) === '[') {
    const close: number = host.indexOf(']');
    host = close > 0 ? host.substring(1, close) : host;
  }
  host = host.toLowerCase();
  if (host === 'localhost' || host === '::1' || host === '0.0.0.0') {
    return true;
  }
  // 10/8、192.168/16、172.16/12、127/8
  if (host.startsWith('10.') || host.startsWith('192.168.') || host.startsWith('127.')) {
    return true;
  }
  if (host.startsWith('172.')) {
    const second: number = Number.parseInt(host.split('.')[1], 10);
    if (!Number.isNaN(second) && second >= 16 && second <= 31) {
      return true;
    }
  }
  // 单标签主机名（如 nas、console）也视为内网
  return host.indexOf('.') < 0;
}

export class AccountServiceImpl implements IAccountService, ITokenSource {
  private readonly store: IStoreService;
  private readonly cfg: IConfigService;
  private readonly http: IHttpClient;
  private readonly log: ILogger;
  private readonly clock: IClock;
  private readonly crypto: ICrypto;
  private readonly audit: IAuditService;

  private authState: AuthState = emptyAuthState();
  /** 仅会话期驻留内存的明文令牌；登出 / 过期 / 解密失败即清空 */
  private tokenPlain: string = '';

  constructor(
    store: IStoreService,
    cfg: IConfigService,
    http: IHttpClient,
    log: ILogger,
    clock: IClock,
    crypto: ICrypto,
    audit: IAuditService
  ) {
    this.store = store;
    this.cfg = cfg;
    this.http = http;
    this.log = log;
    this.clock = clock;
    this.crypto = crypto;
    this.audit = audit;
  }

  // ─────────────────────────────────────────────────────────
  // 状态
  // ─────────────────────────────────────────────────────────

  state(): AuthState {
    return this.authState;
  }

  isLoggedIn(): boolean {
    return this.authState.loggedIn && this.tokenPlain.length > 0;
  }

  /**
   * 启动时加载。
   *
   * 关键：**任何失败都不能让应用起不来**。令牌损坏、密钥库不可用、地址缺失，
   * 都只应表现为"未登录"，因为未登录是受支持的工作模式（FR-11-5 降级路径）。
   */
  async load(): Promise<AuthState> {
    const next: AuthState = emptyAuthState();
    try {
      next.apiUrl = await this.store.getString(PrefKey.ACCOUNT_API_URL, '');
      next.accountId = await this.store.getString(PrefKey.ACCOUNT_USER_ID, '');
      next.accountName = await this.store.getString(PrefKey.ACCOUNT_USER_NAME, '');
      next.expireAt = await this.store.getNumber(PrefKey.ACCOUNT_TOKEN_EXPIRE_AT, 0);
      next.totpEnabled = (await this.store.getNumber(PrefKey.ACCOUNT_TOTP_ENABLED, 0)) === 1;
      const enc: string = await this.store.getString(PrefKey.ACCOUNT_TOKEN_ENC, '');

      if (enc.length === 0 || next.apiUrl.length === 0) {
        this.authState = next;
        return this.authState;
      }

      const now: number = this.clock.nowMs();
      if (next.expireAt > 0 && now >= next.expireAt - EXPIRY_SKEW_MS) {
        // 已过期：不尝试解密，直接清理（解密成功也不能用）
        this.log.info('登录令牌已过期，需要重新登录', 'account');
        await this.clearToken(next.apiUrl);
        this.authState = next;
        this.authState.loggedIn = false;
        return this.authState;
      }

      try {
        const plain: string = await this.crypto.decryptGcm(enc, tokenAad(next.apiUrl));
        if (plain.length === 0) {
          throw fail(ErrCode.UNAUTHORIZED, '令牌为空');
        }
        this.tokenPlain = plain;
        next.loggedIn = true;
      } catch (e) {
        // 解密失败 = 令牌损坏 / 换了设备 / 清了数据 → 清掉重新登录（PRD §6.8）
        this.log.warn(`令牌不可用，已清除: ${toAppError(e).message}`, 'account');
        await this.clearToken(next.apiUrl);
        next.loggedIn = false;
      }
    } catch (e) {
      this.log.error(`账号状态加载失败: ${toAppError(e).message}`, 'account');
      this.authState = emptyAuthState();
      return this.authState;
    }
    this.authState = next;
    return this.authState;
  }

  // ─────────────────────────────────────────────────────────
  // 登录 / 登出
  // ─────────────────────────────────────────────────────────

  async login(input: LoginInput): Promise<AuthState> {
    const apiUrl: string = normalizeApiUrl(input.apiUrl);
    const username: string = input.username.trim();
    if (username.length === 0) {
      throw fail(ErrCode.INVALID_ARGUMENT, '请输入账号');
    }
    if (input.password.length === 0) {
      throw fail(ErrCode.INVALID_ARGUMENT, '请输入口令');
    }
    if (username.length > FieldLimit.ACCOUNT) {
      throw fail(ErrCode.INVALID_ARGUMENT, `账号不能超过 ${FieldLimit.ACCOUNT} 个字符`);
    }

    const deviceId: string = await this.cfg.deviceUuid();
    const myId: string = await this.cfg.myId();

    const req: ConsoleLoginRequest = { username: username, password: input.password };
    // 双重验证码（FR-11-2FA）：只送数字，兼容用户粘贴时带的空格/连字符
    const code: string = normalizeTotpCode(input.verificationCode !== undefined ? input.verificationCode : '');
    if (code.length > 0) {
      req.totp_code = code;
    }
    if (deviceId.length > 0) {
      req.device_id = deviceId;
    }
    if (myId.length > 0) {
      req.my_id = myId;
    }

    const resp: HttpResponse = await this.http.send({
      method: 'POST',
      url: `${apiUrl}${ConsoleApi.LOGIN}`,
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(req),
      timeoutMs: NetTimeout.LOGIN_MS
    });

    if (resp.transportFailed) {
      await this.recordFail(apiUrl, username, deviceId, myId, `网络不可达：${resp.transportError}`);
      throw fail(ErrCode.NETWORK, `无法连接控制台：${resp.transportError}`, apiUrl, true);
    }
    if (resp.status < 200 || resp.status >= 300) {
      const code: string = errorCodeOf(resp.body);
      const reason: string = failureReasonText(code, resp.status);
      await this.recordFail(apiUrl, username, deviceId, myId, reason);
      if (code === 'account_disabled') {
        throw fail(ErrCode.UNAUTHORIZED, reason, code, false);
      }
      if (resp.status === 401 || resp.status === 403) {
        throw fail(ErrCode.UNAUTHORIZED, reason, code, false);
      }
      throw fail(ErrCode.NETWORK, reason, `status=${resp.status}`, resp.status >= 500);
    }

    const parsed: ConsoleLoginResponse = parseLoginResponse(resp.body);
    if (parsed.token.length === 0) {
      await this.recordFail(apiUrl, username, deviceId, myId, '服务端未返回令牌');
      throw fail(ErrCode.UNKNOWN, '登录响应异常：服务端未返回令牌');
    }

    await this.applyAuth(apiUrl, parsed, username, deviceId, myId);
    return this.authState;
  }

  /**
   * 自助注册（服务端 ALLOW_SELF_REGISTER 开启时可用）。
   *
   * 复用登录的令牌落盘路径（applyAuth）：服务端"注册即登录"，
   * 返回与登录同构的响应，本端处理完全一致 —— 令牌加密落盘、
   * 状态更新、登录留痕一条链，两入口不出现两套口径。
   *
   * 与登录的差异：
   *   · 本地多一层字段校验（用户名字符集 / 口令强度），与服务端 dto.go 同口径；
   *   · 失败**不写登录失败留痕** —— 注册失败不是一次登录尝试，
   *     服务端也不为失败的注册留痕，两端口径保持一致；
   *   · 服务端 400 invalid_input 的 message 面向用户（含"用户名已被占用"），直接透传。
   */
  async register(input: RegisterInput): Promise<AuthState> {
    const apiUrl: string = normalizeApiUrl(input.apiUrl);
    const username: string = input.username.trim();
    const displayName: string = (input.displayName !== undefined ? input.displayName : '').trim();

    // ── 本地校验：与服务端 dto.go RegisterRequest.Validate 同口径 ──
    if (username.length === 0) {
      throw fail(ErrCode.INVALID_ARGUMENT, '请输入用户名');
    }
    if (username.length < FieldLimit.USERNAME_MIN) {
      throw fail(ErrCode.INVALID_ARGUMENT, `用户名至少需要 ${FieldLimit.USERNAME_MIN} 个字符`);
    }
    if (username.length > FieldLimit.ACCOUNT) {
      throw fail(ErrCode.INVALID_ARGUMENT, `用户名不能超过 ${FieldLimit.ACCOUNT} 个字符`);
    }
    if (!isValidUsername(username)) {
      throw fail(ErrCode.INVALID_ARGUMENT, '用户名仅允许字母、数字与 _ . @ -');
    }
    if (displayName.length > FieldLimit.DISPLAY_NAME) {
      throw fail(ErrCode.INVALID_ARGUMENT, `展示名不能超过 ${FieldLimit.DISPLAY_NAME} 个字符`);
    }
    if (input.password.length < FieldLimit.PASSWORD_MIN) {
      throw fail(ErrCode.INVALID_ARGUMENT, `密码至少需要 ${FieldLimit.PASSWORD_MIN} 个字符`);
    }
    if (input.password.length > FieldLimit.PASSWORD_MAX) {
      throw fail(ErrCode.INVALID_ARGUMENT, `密码过长（最多 ${FieldLimit.PASSWORD_MAX} 个字符）`);
    }

    const deviceId: string = await this.cfg.deviceUuid();
    const myId: string = await this.cfg.myId();

    const req: ConsoleRegisterRequest = { username: username, password: input.password };
    if (displayName.length > 0) {
      req.display_name = displayName;
    }
    if (deviceId.length > 0) {
      req.device_id = deviceId;
    }
    if (myId.length > 0) {
      req.my_id = myId;
    }

    const resp: HttpResponse = await this.http.send({
      method: 'POST',
      url: `${apiUrl}${ConsoleApi.REGISTER}`,
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(req),
      timeoutMs: NetTimeout.LOGIN_MS
    });

    if (resp.transportFailed) {
      throw fail(ErrCode.NETWORK, `无法连接控制台：${resp.transportError}`, apiUrl, true);
    }
    if (resp.status < 200 || resp.status >= 300) {
      const code: string = errorCodeOf(resp.body);
      if (code === 'self_register_disabled') {
        throw fail(ErrCode.UNAUTHORIZED, '该控制台未开放自助注册，请联系管理员创建账号', code, false);
      }
      if (code === 'invalid_input') {
        // 服务端文案面向用户（格式错误 / 用户名已被占用 / 口令强度）
        throw fail(ErrCode.INVALID_ARGUMENT, apiErrorText(resp.body, '注册请求被拒绝，请检查填写内容'), code, false);
      }
      if (resp.status >= 500) {
        throw fail(ErrCode.NETWORK, '控制台内部错误，请稍后重试', `status=${resp.status}`, true);
      }
      throw fail(ErrCode.UNKNOWN, `注册失败（HTTP ${resp.status}）`, `status=${resp.status}`, false);
    }

    const parsed: ConsoleLoginResponse = parseLoginResponse(resp.body);
    if (parsed.token.length === 0) {
      throw fail(ErrCode.UNKNOWN, '注册响应异常：服务端未返回令牌');
    }

    this.log.info(`注册成功: account=${username}`, 'account');
    await this.applyAuth(apiUrl, parsed, username, deviceId, myId);
    return this.authState;
  }

  /**
   * 认证成功后的统一收尾（login / register 共用）：
   * 令牌加密落盘 → 状态持久化 → 内存态更新 → 登录留痕 → 最佳努力上报。
   *
   * 顺序约束：先落盘令牌再更新内存态；反过来的话，若加密/写盘失败，
   * 内存里会残留一个"看起来已登录、实际重启即失效"的假状态。
   */
  private async applyAuth(
    apiUrl: string,
    parsed: ConsoleLoginResponse,
    username: string,
    deviceId: string,
    myId: string
  ): Promise<void> {
    // 先落盘令牌，再更新内存态。反过来的话，若加密/写盘失败，
    // 内存里会残留一个"看起来已登录、实际重启即失效"的假状态。
    let enc: string;
    try {
      enc = await this.crypto.encryptGcm(parsed.token, tokenAad(apiUrl));
    } catch (e) {
      await this.recordFail(apiUrl, username, '', '', '本地令牌保护失败');
      // toast 只显示 message，内层带码的原因（如「令牌加密失败 [code=1200003 …]」）必须并进主文案
      throw fail(ErrCode.STORAGE, `无法安全保存登录令牌（${toAppError(e).message}）`,
        toAppError(e).detail);
    }

    // ConsoleLoginResponse 的真实结构（见 model/Dto.ets:127）：
    //   { token, expires_at, token_type, account: { id, username, display_name?, role } }
    // 服务端用的是 snake_case 且账号信息嵌在 account 对象里，
    // 所以不存在 parsed.accountId / accountName / expiresAt 这三个字段。
    const accountId: string = parsed.account.id > 0 ? `${parsed.account.id}` : '';
    const serverName: string =
      parsed.account.display_name !== undefined && parsed.account.display_name.length > 0
        ? parsed.account.display_name
        : parsed.account.username;
    const accountName: string = serverName.length > 0 ? serverName : username;
    const expireAt: number = parsed.expires_at > 0 ? parsed.expires_at : 0;
    const totpEnabled: boolean = parsed.account.totp_enabled === true;

    try {
      await this.store.setString(PrefKey.ACCOUNT_API_URL, apiUrl);
      await this.store.setString(PrefKey.ACCOUNT_USER_ID, accountId);
      await this.store.setString(PrefKey.ACCOUNT_USER_NAME, accountName);
      await this.store.setNumber(PrefKey.ACCOUNT_TOKEN_EXPIRE_AT, expireAt);
      await this.store.setNumber(PrefKey.ACCOUNT_TOTP_ENABLED, totpEnabled ? 1 : 0);
      await this.store.setString(PrefKey.ACCOUNT_TOKEN_ENC, enc);
    } catch (e) {
      await this.clearToken(apiUrl);
      throw fail(ErrCode.STORAGE, '登录信息保存失败', toAppError(e).message);
    }

    this.tokenPlain = parsed.token;
    this.authState = {
      loggedIn: true,
      accountId: accountId,
      accountName: accountName,
      apiUrl: apiUrl,
      expireAt: expireAt,
      totpEnabled: totpEnabled
    };
    this.log.info(`登录成功: account=${accountName}`, 'account');

    // 登录留痕（明文用户名传入，由 IAuditService 统一打码后落库）
    await this.audit.recordLogin(
      LoginAction.LOGIN, LoginResult.OK, accountId, username, '', apiUrl
    );
    await this.reportBestEffort();
  }

  /**
   * 登出。
   *
   * 顺序刻意如此：**先留痕 → 再通知服务端 → 最后清本地**。
   * 若先清本地再留痕，账号 ID 与用户名已经没了，留痕会变成一条无名记录，
   * 合规上等于"有人登出过但不知道是谁"。
   */
  async logout(): Promise<void> {
    const apiUrl: string = this.authState.apiUrl;
    const accountId: string = this.authState.accountId;
    const accountName: string = this.authState.accountName;
    const hadToken: boolean = this.tokenPlain.length > 0;
    const token: string = this.tokenPlain;

    let deviceId = '';
    let myId = '';
    try {
      deviceId = await this.cfg.deviceUuid();
      myId = await this.cfg.myId();
    } catch (e) {
      this.log.warn(`读取设备标识失败: ${toAppError(e).message}`, 'account');
    }

    await this.audit.recordLogin(
      LoginAction.LOGOUT, LoginResult.OK, accountId, accountName, '', apiUrl
    );
    await this.reportBestEffort();

    if (hadToken && apiUrl.length > 0) {
      try {
        await this.http.send({
          method: 'POST',
          url: `${apiUrl}${ConsoleApi.LOGOUT}`,
          headers: { 'Authorization': `Bearer ${token}`, 'Content-Type': 'application/json' },
          body: '{}',
          timeoutMs: NetTimeout.HTTP_MS
        });
      } catch (e) {
        // 服务端吊销失败不阻塞本地登出：本地令牌已清，泄露风险可控；
        // 且令牌本身有到期时间，最坏情况下窗口是有限的。
        this.log.warn(`通知服务端登出失败（本地已清理）: ${toAppError(e).message}`, 'account');
      }
    }

    await this.clearToken(apiUrl);
    this.tokenPlain = '';
    this.authState = {
      loggedIn: false,
      accountId: '',
      accountName: '',
      apiUrl: apiUrl,
      expireAt: 0,
      totpEnabled: false
    };
    if (deviceId.length === 0 && myId.length === 0) {
      this.log.debug('登出完成（设备标识不可用）', 'account');
    }
    this.log.info('已登出', 'account');
  }

  // ─────────────────────────────────────────────────────────
  // 令牌（ITokenSource）
  // ─────────────────────────────────────────────────────────

  async token(): Promise<string> {
    if (!this.authState.loggedIn || this.tokenPlain.length === 0) {
      throw fail(ErrCode.NOT_LOGGED_IN, '尚未登录控制台');
    }
    const exp: number = this.authState.expireAt;
    if (exp > 0 && this.clock.nowMs() >= exp - EXPIRY_SKEW_MS) {
      // 没有 refresh 端点，只能要求重新登录（见文件头 ①）
      await this.clearToken(this.authState.apiUrl);
      this.tokenPlain = '';
      this.authState.loggedIn = false;
      this.authState.expireAt = 0;
      throw fail(ErrCode.UNAUTHORIZED, '登录已过期，请重新登录');
    }
    return this.tokenPlain;
  }

  async setApiUrl(url: string): Promise<void> {
    const next: string = normalizeApiUrl(url);
    const prev: string = this.authState.apiUrl;
    await this.store.setString(PrefKey.ACCOUNT_API_URL, next);
    this.authState.apiUrl = next;
    if (prev.length > 0 && next !== prev && this.authState.loggedIn) {
      // 令牌的 AAD 绑定了旧地址，换地址即无法解密 → 必须让用户重新登录
      await this.clearToken(next);
      this.tokenPlain = '';
      this.authState = {
        loggedIn: false,
        accountId: '',
        accountName: '',
        apiUrl: next,
        expireAt: 0,
        totpEnabled: false
      };
      this.log.info('控制台地址已变更，登录态已清除', 'account');
    }
  }

  async probe(apiUrl: string): Promise<string> {
    const base: string = normalizeApiUrl(apiUrl);
    const resp: HttpResponse = await this.http.send({
      method: 'GET',
      url: `${base}${ConsoleApi.VERSION}`,
      headers: {},
      body: '',
      timeoutMs: NetTimeout.HTTP_MS
    });
    if (resp.transportFailed) {
      throw fail(ErrCode.NETWORK, `无法连接：${resp.transportError}`, base, true);
    }
    if (resp.status < 200 || resp.status >= 300) {
      throw fail(ErrCode.NETWORK, `控制台返回 ${resp.status}`, base);
    }
    let version: ConsoleVersionResponse;
    try {
      version = JSON.parse(resp.body) as ConsoleVersionResponse;
    } catch (e) {
      throw fail(ErrCode.UNKNOWN, '控制台返回的不是合法 JSON，可能不是 RDLink 控制台', base);
    }
    if (version.protocol !== undefined && version.protocol !== '' && version.protocol !== '1') {
      throw fail(
        ErrCode.CONFIG_INVALID,
        `控制台协议版本为 ${version.protocol}，本客户端只支持 1，请升级客户端`,
        base
      );
    }
    return version.version !== undefined && version.version.length > 0 ? version.version : 'unknown';
  }

  // ─────────────────────────────────────────────────────────
  // 双重验证（FR-11-2FA）
  // ─────────────────────────────────────────────────────────

  async setup2fa(): Promise<string[]> {
    const apiUrl: string = this.authState.apiUrl;
    const token: string = this.tokenPlain;
    if (!this.authState.loggedIn || token.length === 0) {
      throw fail(ErrCode.NOT_LOGGED_IN, '尚未登录控制台');
    }
    const resp: HttpResponse = await this.http.send({
      method: 'POST',
      url: `${apiUrl}${ConsoleApi.TOTP_SETUP}`,
      headers: { 'Authorization': `Bearer ${token}`, 'Content-Type': 'application/json' },
      body: '{}',
      timeoutMs: NetTimeout.HTTP_MS
    });
    const parsed: Console2FASetupResponse = parse2FASetup(resp.body);
    if (resp.transportFailed) {
      throw fail(ErrCode.NETWORK, `无法连接控制台：${resp.transportError}`, '', true);
    }
    if (resp.status < 200 || resp.status >= 300 || parsed.secret.length === 0) {
      throw fail(ErrCode.UNKNOWN, `获取双重验证密钥失败（HTTP ${resp.status}）`, apiErrorText(resp.body), false);
    }
    return [parsed.secret, parsed.otpauth_uri];
  }

  async enable2fa(code: string): Promise<void> {
    const clean: string = normalizeTotpCode(code);
    if (clean.length !== 6) {
      throw fail(ErrCode.INVALID_ARGUMENT, '请输入 6 位数字验证码');
    }
    const apiUrl: string = this.authState.apiUrl;
    const token: string = this.tokenPlain;
    if (!this.authState.loggedIn || token.length === 0) {
      throw fail(ErrCode.NOT_LOGGED_IN, '尚未登录控制台');
    }
    const resp: HttpResponse = await this.http.send({
      method: 'POST',
      url: `${apiUrl}${ConsoleApi.TOTP_ENABLE}`,
      headers: { 'Authorization': `Bearer ${token}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ code: clean }),
      timeoutMs: NetTimeout.HTTP_MS
    });
    if (resp.transportFailed) {
      throw fail(ErrCode.NETWORK, `无法连接控制台：${resp.transportError}`, '', true);
    }
    if (resp.status < 200 || resp.status >= 300) {
      // 服务端 400 invalid_input 的 message 已面向用户（如"验证码不正确"）
      throw fail(ErrCode.INVALID_ARGUMENT, apiErrorText(resp.body, '开启失败，请确认验证码后重试'), '', false);
    }
    this.authState.totpEnabled = true;
    await this.store.setNumber(PrefKey.ACCOUNT_TOTP_ENABLED, 1);
    this.log.info('双重验证已开启', 'account');
  }

  async disable2fa(password: string): Promise<void> {
    if (password.length === 0) {
      throw fail(ErrCode.INVALID_ARGUMENT, '请输入口令以确认关闭双重验证');
    }
    const apiUrl: string = this.authState.apiUrl;
    const token: string = this.tokenPlain;
    if (!this.authState.loggedIn || token.length === 0) {
      throw fail(ErrCode.NOT_LOGGED_IN, '尚未登录控制台');
    }
    const resp: HttpResponse = await this.http.send({
      method: 'POST',
      url: `${apiUrl}${ConsoleApi.TOTP_DISABLE}`,
      headers: { 'Authorization': `Bearer ${token}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ password: password }),
      timeoutMs: NetTimeout.HTTP_MS
    });
    if (resp.transportFailed) {
      throw fail(ErrCode.NETWORK, `无法连接控制台：${resp.transportError}`, '', true);
    }
    if (resp.status < 200 || resp.status >= 300) {
      throw fail(ErrCode.UNAUTHORIZED, apiErrorText(resp.body, '关闭失败，请确认口令后重试'), '', false);
    }
    this.authState.totpEnabled = false;
    await this.store.setNumber(PrefKey.ACCOUNT_TOTP_ENABLED, 0);
    this.log.info('双重验证已关闭', 'account');
  }

  async refresh2faState(): Promise<boolean> {
    const apiUrl: string = this.authState.apiUrl;
    const token: string = this.tokenPlain;
    if (!this.authState.loggedIn || token.length === 0) {
      throw fail(ErrCode.NOT_LOGGED_IN, '尚未登录控制台');
    }
    const resp: HttpResponse = await this.http.send({
      method: 'GET',
      url: `${apiUrl}${ConsoleApi.ME}`,
      headers: { 'Authorization': `Bearer ${token}` },
      body: '',
      timeoutMs: NetTimeout.HTTP_MS
    });
    if (resp.transportFailed) {
      throw fail(ErrCode.NETWORK, `无法连接控制台：${resp.transportError}`, '', true);
    }
    if (resp.status < 200 || resp.status >= 300) {
      throw fail(ErrCode.NETWORK, `读取账号状态失败（HTTP ${resp.status}）`, '', resp.status >= 500);
    }
    let me: ConsoleMeResponse;
    try {
      me = JSON.parse(resp.body) as ConsoleMeResponse;
    } catch (e) {
      throw fail(ErrCode.UNKNOWN, '控制台返回的不是合法 JSON');
    }
    const enabled: boolean = me.totp_enabled === true;
    if (enabled !== this.authState.totpEnabled) {
      this.authState.totpEnabled = enabled;
      await this.store.setNumber(PrefKey.ACCOUNT_TOTP_ENABLED, enabled ? 1 : 0);
    }
    return enabled;
  }

  // ─────────────────────────────────────────────────────────
  // 内部
  // ─────────────────────────────────────────────────────────

  /** 清空本地令牌密文与关联键；保留 apiUrl（用户下次登录不用重填地址） */
  private async clearToken(apiUrl: string): Promise<void> {
    try {
      await this.store.remove(PrefKey.ACCOUNT_TOKEN_ENC);
      await this.store.setNumber(PrefKey.ACCOUNT_TOKEN_EXPIRE_AT, 0);
    } catch (e) {
      this.log.warn(`清理本地令牌失败: ${toAppError(e).message}`, 'account');
    }
    if (apiUrl.length === 0) {
      this.log.debug('清理令牌时地址为空', 'account');
    }
  }

  /** 记录一条登录失败留痕（不含口令，原因已脱敏） */
  private async recordFail(
    apiUrl: string,
    username: string,
    deviceId: string,
    myId: string,
    reason: string
  ): Promise<void> {
    this.log.warn(`登录失败: ${reason}`, 'account');
    if (deviceId.length === 0 && myId.length === 0) {
      // 仅用于触发"设备标识缺失"这一诊断分支，无副作用
      this.log.debug('登录失败留痕缺少设备标识', 'account');
    }
    try {
      await this.audit.recordLogin(
        LoginAction.LOGIN_FAIL, LoginResult.FAIL, this.authState.accountId, username, reason, apiUrl
      );
      await this.reportBestEffort();
    } catch (e) {
      // 留痕失败绝不能改变登录失败本身的语义（用户看到的原因不能被覆盖）
      this.log.error(`写入登录失败留痕时出错: ${toAppError(e).message}`, 'account');
    }
  }

  /** 最佳努力上报：失败只记日志（记录已入队，下次补传） */
  private async reportBestEffort(): Promise<void> {
    try {
      if (!this.audit.isReportEnabled()) {
        return;
      }
      await this.audit.reportNow();
    } catch (e) {
      this.log.debug(`立即上报未成功，已入队待补传: ${toAppError(e).message}`, 'account');
    }
  }
}

// ─────────────────────────────────────────────────────────────
// 模块级纯函数（可离线断言）
// ─────────────────────────────────────────────────────────────

/** 从错误响应体里取出错误码；解析失败返回空串 */
export function errorCodeOf(body: string): string {
  if (body.length === 0) {
    return '';
  }
  try {
    const err: ConsoleErrorResponse = JSON.parse(body) as ConsoleErrorResponse;
    return err.error !== undefined ? err.error : '';
  } catch (e) {
    return '';
  }
}

/**
 * 把服务端错误码翻译成可展示的脱敏文案。
 *
 * 刻意不细化 401：服务端已经做了"不区分账号不存在与口令错误"的防枚举处理，
 * 客户端若自行细化（例如"账号不存在"）就等于把这个防护又打开了。
 */
export function failureReasonText(code: string, status: number): string {
  if (code === 'invalid_credentials') {
    return '用户名或口令不正确';
  }
  if (code === '2fa_required') {
    return '该账号已开启双重验证，请输入验证码';
  }
  if (code === '2fa_invalid_code') {
    return '验证码不正确或已过期';
  }
  if (code === 'account_disabled') {
    return '账号已停用，请联系管理员';
  }
  if (code === 'invalid_body' || code === 'invalid_input') {
    return '请求被服务端拒绝，请检查账号格式';
  }
  if (code === 'missing_token' || code === 'invalid_token') {
    return '登录状态无效，请重新登录';
  }
  if (code === 'forbidden') {
    return '该账号没有此操作权限';
  }
  if (code === 'internal_error' || status >= 500) {
    return '控制台内部错误，请稍后重试';
  }
  if (status === 429) {
    return '请求过于频繁，请稍后重试';
  }
  return `登录失败（HTTP ${status}）`;
}

/** 解析登录响应；字段缺失时返回零值对象，由调用方判断 token 是否为空 */
export function parseLoginResponse(body: string): ConsoleLoginResponse {
  const empty: ConsoleLoginResponse = {
    token: '',
    expires_at: 0,
    token_type: '',
    account: { id: 0, username: '', role: '' }
  };
  if (body.length === 0) {
    return empty;
  }
  try {
    const raw: ConsoleLoginResponse = JSON.parse(body) as ConsoleLoginResponse;
    const out: ConsoleLoginResponse = empty;
    out.token = raw.token !== undefined && raw.token !== null ? raw.token : '';
    out.expires_at = raw.expires_at !== undefined && raw.expires_at !== null ? raw.expires_at : 0;
    out.token_type = raw.token_type !== undefined && raw.token_type !== null ? raw.token_type : '';
    if (raw.account !== undefined && raw.account !== null) {
      out.account = {
        id: raw.account.id !== undefined && raw.account.id !== null ? raw.account.id : 0,
        username: raw.account.username !== undefined && raw.account.username !== null ? raw.account.username : '',
        display_name: raw.account.display_name,
        role: raw.account.role !== undefined && raw.account.role !== null ? raw.account.role : '',
        totp_enabled: raw.account.totp_enabled === true
      };
    }
    return out;
  } catch (e) {
    return empty;
  }
}

/**
 * 用户名字符集校验（注册用，与 rdlink-console dto.go isValidUsername 同口径）：
 * 仅允许字母、数字与 _ . @ -（@ 支持邮箱形态用户名）。
 * 显式排除空白与控制字符，与服务端保持一致，避免"客户端放行、服务端拒绝"。
 */
export function isValidUsername(s: string): boolean {
  if (s.length === 0) {
    return false;
  }
  for (let i = 0; i < s.length; i++) {
    const c: string = s.charAt(i);
    const isAlpha: boolean = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
    const isDigit: boolean = c >= '0' && c <= '9';
    const isExtra: boolean = c === '_' || c === '.' || c === '@' || c === '-';
    if (!isAlpha && !isDigit && !isExtra) {
      return false;
    }
  }
  return true;
}

/**
 * 规范化双重验证码：只保留数字。
 * 兼容用户从验证器粘贴时带的空格 / 连字符；空串原样返回（= 未填）。
 */
export function normalizeTotpCode(raw: string): string {
  let out: string = '';
  for (let i = 0; i < raw.length; i++) {
    const c: string = raw.charAt(i);
    if (c >= '0' && c <= '9') {
      out += c;
    }
  }
  return out;
}

/** 从错误响应体取 message（无则用兜底文案）；不含敏感信息，可直接展示 */
export function apiErrorText(body: string, fallback: string = ''): string {
  if (body.length === 0) {
    return fallback;
  }
  try {
    const err: ConsoleErrorResponse = JSON.parse(body) as ConsoleErrorResponse;
    if (err.message !== undefined && err.message.length > 0) {
      return err.message;
    }
  } catch (e) {
    // 非 JSON 响应体，走兜底
  }
  return fallback;
}

/** 解析 2FA 绑定响应；字段缺失返回零值，由调用方判断 secret 是否为空 */
export function parse2FASetup(body: string): Console2FASetupResponse {
  const empty: Console2FASetupResponse = { secret: '', otpauth_uri: '' };
  if (body.length === 0) {
    return empty;
  }
  try {
    const raw: Console2FASetupResponse = JSON.parse(body) as Console2FASetupResponse;
    return {
      secret: raw.secret !== undefined && raw.secret !== null ? raw.secret : '',
      otpauth_uri: raw.otpauth_uri !== undefined && raw.otpauth_uri !== null ? raw.otpauth_uri : ''
    };
  } catch (e) {
    return empty;
  }
}
