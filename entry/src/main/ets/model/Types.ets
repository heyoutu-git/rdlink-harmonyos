/**
 * 统一错误模型。
 *
 * 设计取舍：
 *   · 服务层一律 `throw new AppError(code, msg, detail)`，UI 层 catch 后按 code 决定展示，
 *     不解析 message 文案（文案会随语言变，code 不会）。
 *   · AppError 继承 Error，以符合 ArkTS 对 throw 的类型要求。
 *   · detail 仅用于诊断，**绝不可承载密码 / 令牌 / 服务器 Key**（PRD §6.8）。
 *
 * ⚠️ 本文件会被 logic-test 整目录复制进 node 跑（COPY_DIRS 含 model/），
 *    **必须保持零 @kit/@ohos import**。提取系统错误码（BusinessError.code）的动作
 *    属于平台依赖，放在各 kit 调用层（ConsoleHttpClient / EnvImpl），本文件只提供码表。
 */

export enum ErrCode {
  UNKNOWN = 'UNKNOWN',
  /** 入参不合法（越界、超长、字符集非法） */
  INVALID_ARGUMENT = 'INVALID_ARGUMENT',
  /** 依赖未装配 / 核心未初始化 */
  NOT_INITIALIZED = 'NOT_INITIALIZED',
  /** 本地存储读写失败 */
  STORAGE = 'STORAGE',
  /** 网络不可达或超时 */
  NETWORK = 'NETWORK',
  /** 认证失败（口令错、令牌过期） */
  UNAUTHORIZED = 'UNAUTHORIZED',
  /** 未登录（降级路径的判定依据，不是错误） */
  NOT_LOGGED_IN = 'NOT_LOGGED_IN',
  /** 账号被锁定 */
  ACCOUNT_LOCKED = 'ACCOUNT_LOCKED',
  /** 配置缺失或非法（如未填写服务器地址） */
  CONFIG_INVALID = 'CONFIG_INVALID',
  /** 核心层返回错误 */
  CORE = 'CORE',
  /** 会话不存在或状态非法 */
  SESSION_STATE = 'SESSION_STATE',
  /** 批量上报部分失败（细项见 detail） */
  PARTIAL_FAILURE = 'PARTIAL_FAILURE',
  /** 导出失败 */
  EXPORT = 'EXPORT'
}

export class AppError extends Error {
  readonly code: ErrCode;
  readonly detail: string;
  readonly retryable: boolean;

  constructor(code: ErrCode, message: string, detail: string = '', retryable: boolean = false) {
    super(message);
    this.name = 'AppError';
    this.code = code;
    this.detail = detail;
    this.retryable = retryable;
  }
}

export function fail(code: ErrCode, message: string, detail: string = '', retryable: boolean = false): AppError {
  return new AppError(code, message, detail, retryable);
}

/**
 * 系统错误码 → 中文短语（只收录把握足的高频码，表外返回 undefined 由调用方显裸码）。
 *
 * 2300xxx = @ohos.net.http 传输层错误（2300000 + curl 错误码），
 * 1200xxx = HUKS 错误码（仅挑常见几个）。凭印象乱编释义比没有释义更糟，
 * 宁可留裸码，用户贴日志时按码查官方文档即可定位。
 */
const SYS_CODE_TEXT: Map<number, string> = new Map();
SYS_CODE_TEXT.set(2300001, '不支持的协议');
SYS_CODE_TEXT.set(2300002, '网络模块初始化失败');
SYS_CODE_TEXT.set(2300003, 'URL 格式非法');
SYS_CODE_TEXT.set(2300005, '代理解析失败');
SYS_CODE_TEXT.set(2300006, '域名解析失败');
SYS_CODE_TEXT.set(2300007, '无法建立连接（服务未监听或被防火墙拦截）');
SYS_CODE_TEXT.set(2300025, '发送数据失败');
SYS_CODE_TEXT.set(2300026, '接收数据失败');
SYS_CODE_TEXT.set(2300027, '内存不足');
SYS_CODE_TEXT.set(2300028, '连接/操作超时');
SYS_CODE_TEXT.set(2300047, '重定向次数过多');
SYS_CODE_TEXT.set(2300052, '服务器无响应');
SYS_CODE_TEXT.set(2300060, 'SSL 证书校验失败');
SYS_CODE_TEXT.set(2300999, '未知网络错误');
// HUKS 官方 8 位错误码（developer.huawei.com errorcode-huks，实测真机为 8 位而非 7 位）
SYS_CODE_TEXT.set(12000003, 'HUKS 密钥参数非法');
SYS_CODE_TEXT.set(12000004, 'HUKS 文件操作失败');
SYS_CODE_TEXT.set(12000005, 'HUKS IPC 通信失败');
SYS_CODE_TEXT.set(12000011, 'HUKS 目标对象不存在（密钥未生成或级别不匹配）');
SYS_CODE_TEXT.set(12000012, 'HUKS 内部错误（设备环境或输入参数异常）');
SYS_CODE_TEXT.set(12000014, 'HUKS 内存不足');
SYS_CODE_TEXT.set(12000017, 'HUKS 同名密钥已存在');
SYS_CODE_TEXT.set(12000018, 'HUKS 输入参数无效');

/** 查系统错误码的中文释义；表外码返回 undefined（调用方显裸码即可）。 */
export function sysCodeText(code: number): string | undefined {
  return SYS_CODE_TEXT.get(code);
}

/** 把任意 catch 到的东西归一化为 AppError，避免 `catch (e: any)`（ArkTS 禁止 any）。 */
export function toAppError(e: Object | null | undefined, fallback: ErrCode = ErrCode.UNKNOWN): AppError {
  if (e instanceof AppError) {
    return e as AppError;
  }
  if (e instanceof Error) {
    const err = e as Error;
    return new AppError(fallback, err.message, '', false);
  }
  if (e === null || e === undefined) {
    return new AppError(fallback, 'unknown error', '', false);
  }
  return new AppError(fallback, 'unknown error', '', false);
}

/** 校验辅助：抛出 INVALID_ARGUMENT */
export function requireCondition(cond: boolean, message: string, detail: string = ''): void {
  if (!cond) {
    throw fail(ErrCode.INVALID_ARGUMENT, message, detail);
  }
}
