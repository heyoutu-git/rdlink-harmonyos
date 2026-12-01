/**
 * 环境依赖契约（可注入）。
 *
 * PRD §5.3 SL-5 要求：时间、随机数、网络、存储句柄等依赖一律由构造参数注入。
 * 理由很实在 —— 下面这些能力如果不注入，就**无法确定性测试**：
 *
 *   · 时钟不可控 → "保留期到期清理"测试必须真等 365 天，或改系统时间；
 *   · HTTP 不可控 → "断网时入队、恢复后补传且幂等"根本没法写单测；
 *   · 随机数不可控 → session_id / 幂等键无法断言。
 *
 * 因此这四个接口是真实架构的一部分，不是为测试而加的装饰。
 */

/** 时钟 */
export interface IClock {
  nowMs(): number;
}

/** 随机 ID 生成 */
export interface IIdGen {
  /** 生成会话 ID（幂等键基准，须全局唯一且字符集安全） */
  sessionId(): string;
  /** 生成设备 UUID */
  uuid(): string;
  /** 生成通用十六进制随机串 */
  hex(bytes: number): string;
  /** 32 位无符号随机数（用于 NAT 探测端口等） */
  u32(): number;
}

/** 日志级别 */
export enum LogLevel {
  DEBUG = 0,
  INFO = 1,
  WARN = 2,
  ERROR = 3
}

/**
 * 日志。
 *
 * ⚠️ 实现层必须保证：password / token / server_key / cookie 等字段永不落日志。
 *    约定：调用方**不传**敏感值；实现层再兜一层字段名黑名单（双重保险）。
 */
export interface ILogger {
  debug(msg: string, ctx?: string): void;
  info(msg: string, ctx?: string): void;
  warn(msg: string, ctx?: string): void;
  error(msg: string, ctx?: string): void;
  /** 设置级别 */
  setLevel(level: LogLevel): void;
}

/** HTTP 响应 */
export interface HttpResponse {
  status: number;
  body: string;
  /** 是否因超时/不可达而失败（区别于 4xx/5xx） */
  transportFailed: boolean;
  /** 传输层失败原因（已脱敏） */
  transportError: string;
}

/** HTTP 请求 */
export interface HttpRequest {
  method: string;
  url: string;
  headers: Record<string, string>;
  body: string;
  timeoutMs: number;
}

/**
 * HTTP 客户端。
 *
 * `transportFailed = true` 与 `status = 5xx` 都必须被视为**可重试**，
 * 而 4xx 视为**终态失败**（重试没有意义，只会无限占用出队队列）。
 * 这条区分是出队实现正确性的核心，故写在契约注释里。
 */
export interface IHttpClient {
  send(req: HttpRequest): Promise<HttpResponse>;
}

/** 内存 / 持久化键值存储的最小抽象（供 IStoreService 内部使用） */
export interface IKv {
  getString(key: string): Promise<string>;
  setString(key: string, value: string): Promise<void>;
}

/**
 * Preferences 后端（KV 的真实落盘）。
 *
 * 抽成接口的原因：StoreServiceImpl 里如果把 @ohos.data.preferences 写死，
 * 单测就必须跑真机（Preferences 依赖 Context）。注入后端后，
 * 测试用内存实现即可覆盖全部留痕与设置逻辑。
 */
export interface IPrefBackend {
  /** 打开（幂等） */
  open(): Promise<void>;
  getString(key: string, def: string): Promise<string>;
  setString(key: string, value: string): Promise<void>;
  getNumber(key: string, def: number): Promise<number>;
  setNumber(key: string, value: number): Promise<void>;
  getBoolean(key: string, def: boolean): Promise<boolean>;
  setBoolean(key: string, value: boolean): Promise<void>;
  remove(key: string): Promise<void>;
  /** 立即落盘 */
  flush(): Promise<void>;
}

/** 加密能力（令牌密文落盘，键由系统密钥库派生） */
export interface ICrypto {
  /** AES-256-GCM 加密，返回 base64(iv || ciphertext || tag) */
  encryptGcm(plain: string, aad: string): Promise<string>;
  /** 解密；失败抛 UNAUTHORIZED（视为令牌损坏，应清空重新登录） */
  decryptGcm(enc: string, aad: string): Promise<string>;
  /** 不可逆哈希（固定密码存 salt:hash 用） */
  sha256Hex(input: string): Promise<string>;
  /** 生成随机 salt（hex） */
  newSalt(): Promise<string>;
}
