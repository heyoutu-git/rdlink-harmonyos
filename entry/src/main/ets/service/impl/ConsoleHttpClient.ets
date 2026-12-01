/**
 * ConsoleHttpClient —— IHttpClient 的生产实现（@ohos.net.http）。
 *
 * 只做一件事：把 HttpRequest 发出去，把结果归一化成 HttpResponse。
 *
 * 关键约定（与 IHttpClient 契约注释一致，出队逻辑依赖它）：
 *   · **传输层失败**（超时、DNS 失败、连接被拒）→ `transportFailed = true`，
 *     而不是抛异常。抛异常会让调用方必须写两套错误分支；
 *   · **HTTP 状态码错误**（4xx/5xx）→ `transportFailed = false`，正常带 status 返回。
 *     因为 4xx 与 5xx 在出队策略上是完全不同的处理（终态 vs 可重试）。
 *
 * ⚠️ 日志纪律：请求头里的 Authorization（令牌）绝不写入日志（FR-11-10）。
 */

import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { HttpRequest, HttpResponse, IHttpClient, ILogger } from '../contract/IEnv';
import { sysCodeText, toAppError } from '../../model/Types';

export class ConsoleHttpClient implements IHttpClient {
  private readonly log: ILogger;

  constructor(log: ILogger) {
    this.log = log;
  }

  async send(req: HttpRequest): Promise<HttpResponse> {
    const client = http.createHttp();
    try {
      const options: http.HttpRequestOptions = {
        method: methodOf(req.method),
        header: req.headers,
        extraData: req.body.length > 0 ? req.body : undefined,
        connectTimeout: req.timeoutMs,
        readTimeout: req.timeoutMs,
        expectDataType: http.HttpDataType.STRING
      };

      const resp = await client.request(req.url, options);
      const body = typeof resp.result === 'string' ? resp.result : JSON.stringify(resp.result);

      // 只记录方法、状态与耗时相关信息，**不含令牌、不含请求体**
      this.log.debug(`HTTP ${req.method} ${safePath(req.url)} → ${resp.responseCode}`, 'http');

      return {
        status: resp.responseCode,
        body: body,
        transportFailed: false,
        transportError: ''
      };
    } catch (e) {
      // 传输层失败：超时 / DNS / 连接拒绝 —— 归为可重试。
      // 文案带码与释义（如「连接/操作超时 (code=2300028)」），杜绝空洞的 unknown error：
      // 取码必须在本层做（BusinessError 是 @kit 类型，model 层保持纯逻辑）。
      const msg: string = transportErrorText(e);
      this.log.warn(`HTTP ${req.method} ${safePath(req.url)} 传输失败: ${msg}`, 'http');
      return {
        status: 0,
        body: '',
        transportFailed: true,
        transportError: msg
      };
    } finally {
      client.destroy();
    }
  }
}

/**
 * 传输层失败的展示文案。
 *
 * BusinessError.code 存在 → 「中文释义 (code=N)」（释义查 model/Types 的 sysCodeText 表）；
 * 表外码显裸码；连 code 都没有（非系统异常）→ 退回 toAppError 的 message。
 */
function transportErrorText(e: Object): string {
  const be = e as BusinessError;
  if (typeof be.code === 'number' && Number.isFinite(be.code)) {
    const meaning: string | undefined = sysCodeText(be.code);
    return meaning !== undefined ? `${meaning} (code=${be.code})` : `网络错误 (code=${be.code})`;
  }
  return toAppError(e).message;
}

function methodOf(m: string): http.RequestMethod {
  const u = m.toUpperCase();
  if (u === 'GET') {
    return http.RequestMethod.GET;
  }
  if (u === 'PUT') {
    return http.RequestMethod.PUT;
  }
  if (u === 'DELETE') {
    return http.RequestMethod.DELETE;
  }
  return http.RequestMethod.POST;
}

/**
 * 只保留 scheme+host+path，丢掉查询串。
 *
 * 理由：控制台的部分接口未来可能带查询参数，而日志里的完整 URL
 * 有可能把检索条件（如账号名）带出去。日志只需要"打到哪个端点"。
 */
function safePath(url: string): string {
  const q = url.indexOf('?');
  return q < 0 ? url : `${url.substring(0, q)}?…`;
}
