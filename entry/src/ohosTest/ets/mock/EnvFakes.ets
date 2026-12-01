/**
 * EnvFakes —— IEnv 契约族（时钟 / 随机 / 加密 / 日志 / HTTP / Preferences 后端 / 令牌源）
 * 的**确定性假实现**，供 ohosTest 使用。
 *
 * 存在的理由就是 PRD §5.3 SL-5 的那句话：这些能力不注入就**无法确定性测试**。
 * 具体到本工程：
 *   · 时钟不可控 → "保留期到期清理" 要真等 365 天；
 *   · HTTP 不可控 → "断网入队、恢复补传、4xx 终态不重试" 根本写不出来；
 *   · 随机数不可控 → session_id 与幂等键无法断言。
 *
 * ⚠️ 注意 FakeCrypto **不是加密**，只是可逆编码。它只用于验证"调用方是否把
 *    AAD 绑对了、解密失败是否走了正确的降级分支"，绝不能作为安全性的证据。
 *    真实加密由 HUKS 实现（EnvImpl.HuksCrypto），只能在真机验证。
 */

import {
  HttpResponse,
  HttpRequest,
  IClock,
  ICrypto,
  IIdGen,
  IHttpClient,
  ILogger,
  IPrefBackend,
  LogLevel
} from '../../../main/ets/service/contract/IEnv';
import { ITokenSource } from '../../../main/ets/service/contract/ServiceTypes';

// ─────────────────────────────────────────────────────────────
// 时钟
// ─────────────────────────────────────────────────────────────

/**
 * 可控时钟。
 *
 * 基准值取一个**固定的历史时刻**而不是"当前时间"：这样任何"用真实时间做兜底"
 * 的实现缺陷都会立刻暴露（断言立刻失败），而不是在跑测试的那天侥幸通过。
 */
export class FakeClock implements IClock {
  /** 2024-01-01T00:00:00Z，固定值，便于人工核对断言 */
  static readonly BASE_MS: number = 1704067200000;

  private ms: number;

  constructor(startAt: number = FakeClock.BASE_MS) {
    this.ms = startAt;
  }

  nowMs(): number {
    return this.ms;
  }

  /** 直接设定到某个时刻 */
  set(ms: number): void {
    this.ms = ms;
  }

  /** 前进指定毫秒 */
  advance(deltaMs: number): void {
    this.ms += deltaMs;
  }

  /** 前进指定天数 */
  advanceDays(days: number): void {
    this.ms += days * 24 * 60 * 60 * 1000;
  }
}

// ─────────────────────────────────────────────────────────────
// 随机 ID
// ─────────────────────────────────────────────────────────────

/**
 * 可预期 ID 生成器。
 *
 * 刻意做成"递增 + 可指定固定值"两种用法：
 *   · 递增 → 断言"两次会话拿到不同 sessionId"；
 *   · 固定 → 断言"同一 sessionId 重复入队只产生一条记录"（幂等）。
 */
export class FakeIdGen implements IIdGen {
  private seq: number = 0;
  private fixedSessionId: string = '';

  /** 指定后 sessionId() 恒返回该值（用于构造幂等场景） */
  fixSessionId(v: string): void {
    this.fixedSessionId = v;
  }

  sessionId(): string {
    if (this.fixedSessionId.length > 0) {
      return this.fixedSessionId;
    }
    this.seq += 1;
    return `sess-${this.seq.toString().padStart(4, '0')}`;
  }

  uuid(): string {
    this.seq += 1;
    return `00000000-0000-4000-8000-${this.seq.toString().padStart(12, '0')}`;
  }

  hex(bytes: number): string {
    this.seq += 1;
    const width = bytes * 2;
    return this.seq.toString(16).padStart(width, '0');
  }

  u32(): number {
    this.seq += 1;
    return this.seq;
  }
}

// ─────────────────────────────────────────────────────────────
// 加密（可逆编码，**不是**加密）
// ─────────────────────────────────────────────────────────────

export class FakeCrypto implements ICrypto {
  /** 密文 → 加密时使用的 AAD，用于验证调用方解密时是否绑定了同一个 AAD */
  private aadOf: Map<string, string> = new Map<string, string>();
  /** 置 true 后所有 decryptGcm 抛错（模拟令牌损坏） */
  failDecrypt: boolean = false;
  private n: number = 0;

  async encryptGcm(plain: string, aad: string): Promise<string> {
    this.n += 1;
    // base64(iv||ct||tag) 的形态占位：可读、可逆、带序号避免同明文同密文
    const enc = `enc#${this.n}#${plain}`;
    this.aadOf.set(enc, aad);
    return enc;
  }

  async decryptGcm(enc: string, aad: string): Promise<string> {
    if (this.failDecrypt) {
      throw new Error('FakeCrypto: 解密失败（测试设定）');
    }
    const bound = this.aadOf.get(enc);
    if (bound === undefined) {
      throw new Error('FakeCrypto: 密文不存在');
    }
    if (bound !== aad) {
      // 这就是 AAD 绑定 API URL 的意义：换了服务器地址就解不开
      throw new Error('FakeCrypto: AAD 不匹配');
    }
    const parts = enc.split('#');
    return parts.length >= 3 ? parts[2] : '';
  }

  async sha256Hex(input: string): Promise<string> {
    // 固定长度、确定性的伪哈希：只用于"值稳定且不是明文"的断言
    let h = 0;
    for (let i = 0; i < input.length; i++) {
      h = (h * 31 + input.charCodeAt(i)) % 4294967296;
    }
    return h.toString(16).padStart(64, '0');
  }

  async newSalt(): Promise<string> {
    this.n += 1;
    return `salt${this.n.toString().padStart(28, '0')}`;
  }
}

// ─────────────────────────────────────────────────────────────
// 日志
// ─────────────────────────────────────────────────────────────

export interface LogLine {
  level: LogLevel;
  msg: string;
  ctx: string;
}

/** 采集型日志器：把日志留在内存里供断言（例如"密码不得出现在日志"） */
export class CollectingLogger implements ILogger {
  readonly lines: LogLine[] = [];
  private level: LogLevel = LogLevel.DEBUG;

  setLevel(level: LogLevel): void {
    this.level = level;
  }

  private push(level: LogLevel, msg: string, ctx?: string): void {
    if (level < this.level) {
      return;
    }
    this.lines.push({ level: level, msg: msg, ctx: ctx === undefined ? '' : ctx });
  }

  debug(msg: string, ctx?: string): void {
    this.push(LogLevel.DEBUG, msg, ctx);
  }

  info(msg: string, ctx?: string): void {
    this.push(LogLevel.INFO, msg, ctx);
  }

  warn(msg: string, ctx?: string): void {
    this.push(LogLevel.WARN, msg, ctx);
  }

  error(msg: string, ctx?: string): void {
    this.push(LogLevel.ERROR, msg, ctx);
  }

  /** 测试辅助：全部日志文本拼接（用于"不得包含某敏感串"的断言） */
  allText(): string {
    let s = '';
    for (const l of this.lines) {
      s += `${l.msg}\n`;
    }
    return s;
  }

  /** 测试辅助：是否出现过某个子串 */
  has(sub: string): boolean {
    return this.allText().indexOf(sub) >= 0;
  }
}

// ─────────────────────────────────────────────────────────────
// HTTP
// ─────────────────────────────────────────────────────────────

/** 便捷构造响应 */
export function httpOk(body: string): HttpResponse {
  return { status: 200, body: body, transportFailed: false, transportError: '' };
}

export function httpStatus(status: number, body: string): HttpResponse {
  return { status: status, body: body, transportFailed: false, transportError: '' };
}

export function httpTransportFail(reason: string): HttpResponse {
  return { status: 0, body: '', transportFailed: true, transportError: reason };
}

/**
 * 脚本化 HTTP 客户端。
 *
 * 按入队顺序逐次返回预设响应；队列耗尽后用 fallback（默认 200 空体），
 * 避免"忘了准备响应"导致测试以莫名其妙的方式失败。
 * 所有请求都被记录下来，便于断言 URL / 方法 / 请求体。
 */
export class ScriptedHttp implements IHttpClient {
  readonly requests: HttpRequest[] = [];
  private queue: HttpResponse[] = [];
  /**
   * 最近一次"抛出型"失败的消息（由 pushThrow 写入）。
   *
   * 为什么要单独留一个可读字段：`transportFailed`（返回失败对象）与"真的抛异常"
   * 是两条不同的代码路径，调用方对它们的处理不同。用例除了断言 sentCount，
   * 还需要确认抛出来的确实是预设那条消息 —— 否则"抛了但抛错内容"会蒙混过关。
   */
  lastThrownMessage: string = '';
  private fallback: HttpResponse = httpOk('');

  /** 追加一个响应 */
  push(r: HttpResponse): ScriptedHttp {
    this.queue.push(r);
    return this;
  }

  /** 追加一个指定状态码的响应 */
  pushStatus(status: number, body: string): ScriptedHttp {
    this.queue.push(httpStatus(status, body));
    return this;
  }

  /** 追加一次"传输层异常抛出"（区别于返回 transportFailed） */
  pushThrow(message: string): ScriptedHttp {
    this.queue.push(httpTransportFail(`__THROW__${message}`));
    return this;
  }

  /** 设定队列耗尽后的默认响应 */
  setFallback(r: HttpResponse): void {
    this.fallback = r;
  }

  /** 已发出的请求数 */
  get sentCount(): number {
    return this.requests.length;
  }

  /** 最后一次请求的 body */
  lastBody(): string {
    return this.requests.length === 0 ? '' : this.requests[this.requests.length - 1].body;
  }

  /** 最后一次请求的 url */
  lastUrl(): string {
    return this.requests.length === 0 ? '' : this.requests[this.requests.length - 1].url;
  }

  async send(req: HttpRequest): Promise<HttpResponse> {
    this.requests.push(req);
    if (this.queue.length === 0) {
      return this.fallback;
    }
    const r = this.queue.shift();
    if (r === undefined) {
      return this.fallback;
    }
    // __THROW__ 是"抛异常"而非"返回传输失败"的标记，用于覆盖两条不同的分支
    if (r.transportFailed && r.transportError.indexOf('__THROW__') === 0) {
      this.lastThrownMessage = r.transportError.substring('__THROW__'.length);
      throw new Error(this.lastThrownMessage);
    }
    return r;
  }
}

// ─────────────────────────────────────────────────────────────
// Preferences 后端（内存）
// ─────────────────────────────────────────────────────────────

/**
 * 内存版 Preferences。
 *
 * 与 MemoryStore 的分工：本类只负责 KV 落盘这一层，StoreServiceImpl 的
 * **建表与迁移逻辑**不在这里覆盖（它依赖真实 RDB），那部分由真机验收覆盖。
 */
export class MemoryPrefBackend implements IPrefBackend {
  private str: Map<string, string> = new Map<string, string>();
  private num: Map<string, number> = new Map<string, number>();
  private bool: Map<string, boolean> = new Map<string, boolean>();
  /** open() 被调用次数，用于断言"重复 init 只打开一次" */
  openCount: number = 0;
  flushCount: number = 0;

  async open(): Promise<void> {
    this.openCount += 1;
  }

  async getString(key: string, def: string): Promise<string> {
    const v = this.str.get(key);
    return v === undefined ? def : v;
  }

  async setString(key: string, value: string): Promise<void> {
    this.str.set(key, value);
  }

  async getNumber(key: string, def: number): Promise<number> {
    const v = this.num.get(key);
    return v === undefined ? def : v;
  }

  async setNumber(key: string, value: number): Promise<void> {
    this.num.set(key, value);
  }

  async getBoolean(key: string, def: boolean): Promise<boolean> {
    const v = this.bool.get(key);
    return v === undefined ? def : v;
  }

  async setBoolean(key: string, value: boolean): Promise<void> {
    this.bool.set(key, value);
  }

  async remove(key: string): Promise<void> {
    this.str.delete(key);
    this.num.delete(key);
    this.bool.delete(key);
  }

  async flush(): Promise<void> {
    this.flushCount += 1;
  }
}

// ─────────────────────────────────────────────────────────────
// 令牌源
// ─────────────────────────────────────────────────────────────

/**
 * 可控令牌源。
 *
 * `loggedIn` 是**降级路径的开关**：置 false 时 IAuditService 的上报必须
 * "跳过且不报错、队列原样保留"（FR-11-5），这是核心功能不被留痕拖垮的关键。
 */
export class FakeTokenSource implements ITokenSource {
  loggedIn: boolean = true;
  tok: string = 'tok-test';
  throwOnToken: boolean = false;

  async token(): Promise<string> {
    if (this.throwOnToken || !this.loggedIn) {
      throw new Error('NOT_LOGGED_IN');
    }
    return this.tok;
  }

  isLoggedIn(): boolean {
    return this.loggedIn;
  }
}
