/**
 * IAccountService —— 账号登录与令牌（FR-11-5 / FR-11-6 / FR-11-10）。
 *
 * 设计要点：
 *   · **可选且可降级**：未配置 API 地址或未登录时，核心功能（连接、控制）
 *     完全不受阻；上报自动降级为纯本地留痕（FR-11-5 验收要求）。
 *   · **令牌密文落盘**：access token 以 AES-GCM 加密存于 Preferences
 *     （密钥由系统密钥库派生），仅会话期解密到内存（PRD §6.8）。
 *   · 令牌**绝不**进入任何日志、导出文件或上报负载（FR-11-10）。
 */

import { AuthState } from './ServiceTypes';

export interface LoginInput {
  /** 自托管控制台地址，如 https://console.example.com:21114 */
  apiUrl: string;
  username: string;
  password: string;
  /**
   * 双重验证码（FR-11-2FA，6 位数字）。
   * 账号已开启双重验证时必填；未开启时服务端忽略此字段。
   * 缺失时的服务端错误码为 2fa_required（口令本身已通过）。
   */
  verificationCode?: string;
}

/** 自助注册输入。注册成功的响应与登录同构（注册即登录，直接进入已登录态）。 */
export interface RegisterInput {
  /** 自托管控制台地址，如 https://console.example.com:21114 */
  apiUrl: string;
  username: string;
  /**
   * 可选展示名（≤64 字符）。仅用于界面展示，不参与认证。
   */
  displayName?: string;
  password: string;
}

/** 登录失败的细分原因，供 UI 给出可操作提示 */
export interface LoginFailure {
  /** 服务端错误码（ErrorResponse.error）或本地错误码 */
  code: string;
  /** 可展示的脱敏文案 */
  message: string;
  /** 是否值得重试（网络类为 true，凭据类为 false） */
  retryable: boolean;
}

export interface IAccountService {
  /** 启动时读取并解密令牌，返回当前态 */
  load(): Promise<AuthState>;
  /** 内存态快照（不读盘，供 UI 同步渲染） */
  state(): AuthState;
  isLoggedIn(): boolean;

  /**
   * 登录。成功与失败**都会写入登录留痕**（FR-11-6），
   * 且全程不记录密码，失败原因经过脱敏。
   */
  login(input: LoginInput): Promise<AuthState>;

  /**
   * 自助注册（服务端 RDLINK_CONSOLE_ALLOW_SELF_REGISTER 开启时可用）。
   *
   * 成功即登录：服务端返回与登录同构的令牌响应，本端按登录口径落盘令牌、
   * 更新状态并写登录留痕。服务端关闭注册时抛 UNAUTHORIZED
   * （错误码 self_register_disabled），字段非法时抛 INVALID_ARGUMENT。
   */
  register(input: RegisterInput): Promise<AuthState>;

  /** 登出：调用服务端使令牌立即失效，并清除本地密文（FR-11-10） */
  logout(): Promise<void>;

  /**
   * 取用当前有效令牌。
   *
   * 行为约定：
   *   · 已登录且未过期 → 直接返回内存中的令牌；
   *   · 已登录但接近过期 → 先尝试刷新/重登；
   *   · 未登录 → 抛 NOT_LOGGED_IN（调用方据此走降级路径，**不是错误**）。
   */
  token(): Promise<string>;

  /** 仅修改 API 地址（不影响已有登录态，除非地址变更导致令牌失效） */
  setApiUrl(url: string): Promise<void>;

  /** 校验 API 地址可达性并读取协议版本（FR-02-7 同类能力） */
  probe(apiUrl: string): Promise<string>;

  // ── 双重验证（FR-11-2FA）──

  /**
   * 第一步：向控制台申请绑定密钥（落库但未启用）。
   * 返回 [secret, otpauthUri]；secret 只此一次返回，须由用户立即录入验证器。
   */
  setup2fa(): Promise<string[]>;

  /** 第二步：用验证器当前验证码确认并启用 */
  enable2fa(code: string): Promise<void>;

  /** 关闭双重验证（需口令确认本人） */
  disable2fa(password: string): Promise<void>;

  /**
   * 从控制台 /me 刷新双重验证状态（更新 AuthState.totpEnabled 并持久化）。
   * 未登录时抛 NOT_LOGGED_IN。
   */
  refresh2faState(): Promise<boolean>;
}
