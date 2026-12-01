/**
 * 日志脱敏（**纯函数**，零平台依赖）。
 *
 * 存在的理由（PRD §6.8 / FR-11-10）：口令、令牌、服务器 Key 一旦进日志，
 * 就等于以明文形式长期留在设备与崩溃上报里 —— 这是最常见的凭据泄漏路径，
 * 且事后无法回收。因此脱敏做成**实现层的最后一道兜底**：
 *
 *   ① 调用方约定不传敏感值（第一道防线）；
 *   ② 本模块按字段名黑名单再扫一遍（第二道防线）。
 *
 * 为什么是"兜底"而非"唯一防线"：只能识别「字段名 [引号] 分隔符 值」这种形态，
 * 裸值（例如把 token 直接拼进一句自由文本）识别不了。两道都要有。
 *
 * 为什么手写扫描而不用正则 / String.replace 回调：
 *   ArkTS 对 `replace(re, callback)` 的变参回调签名接受度不确定（不同 SDK 版本
 *   表现不一），且带 `g` 的正则是有状态的（lastIndex），容易写出"第一次生效、
 *   第二次不生效"的隐蔽缺陷。手写扫描没有这两个问题，且逻辑可直接被离线用例断言。
 */

/** 敏感字段名（小写比对）。顺序无关 —— 内部按长度降序匹配，长名优先。 */
export const SENSITIVE_KEYS: string[] = [
  'access_token',
  'refresh_token',
  'server_key',
  'private_key',
  'session_key',
  'secret_key',
  'secret_id',
  'authorization',
  'credential',
  'signature',
  'serverkey',
  'token_enc',
  'password',
  'captcha',
  'passwd',
  'secret',
  'cookie',
  'token',
  'pass',
  'sign',
  'otp',
  'pwd',
  'key'
];

function buildSortedKeys(): string[] {
  const copy: string[] = SENSITIVE_KEYS.slice(0);
  copy.sort((a: string, b: string): number => b.length - a.length);
  return copy;
}

const SORTED_KEYS: string[] = buildSortedKeys();

/** 打码后的占位符（定长，避免通过长度侧信道推断原值） */
const MASK = '***';

function isAlnumUnderscore(c: string): boolean {
  if (c >= 'a' && c <= 'z') {
    return true;
  }
  if (c >= 'A' && c <= 'Z') {
    return true;
  }
  if (c >= '0' && c <= '9') {
    return true;
  }
  return c === '_';
}

function isSpace(c: string): boolean {
  return c === ' ' || c === '\t';
}

/** 值的终止字符：出现这些字符即认为值结束 */
function isValueTerminator(c: string): boolean {
  if (isSpace(c)) {
    return true;
  }
  if (c === ',' || c === ';' || c === '}' || c === ']' || c === ')' || c === '|') {
    return true;
  }
  return c === '"' || c === '\'';
}

function lowerAscii(c: string): string {
  if (c >= 'A' && c <= 'Z') {
    return String.fromCharCode(c.charCodeAt(0) + 32);
  }
  return c;
}

/** 在 pos 处（不区分大小写）匹配某个敏感字段名，返回匹配长度；无匹配返回 0 */
function matchKeyAt(msg: string, pos: number): number {
  for (let k = 0; k < SORTED_KEYS.length; k++) {
    const key: string = SORTED_KEYS[k];
    const end: number = pos + key.length;
    if (end > msg.length) {
      continue;
    }
    let ok = true;
    for (let i = 0; i < key.length; i++) {
      if (lowerAscii(msg.charAt(pos + i)) !== key.charAt(i)) {
        ok = false;
        break;
      }
    }
    if (!ok) {
      continue;
    }
    // 后缀必须是非标识符字符，否则 `keys` 会被 `key` 命中、`tokens` 会被 `token` 命中
    if (end < msg.length && isAlnumUnderscore(msg.charAt(end))) {
      continue;
    }
    return key.length;
  }
  return 0;
}

/** 从 start 起跳过分隔符（空白、可选引号）后返回新位置；找不到冒号/等号则返回 -1 */
function skipToValueStart(msg: string, start: number): number {
  let i: number = start;
  while (i < msg.length && isSpace(msg.charAt(i))) {
    i++;
  }
  if (i < msg.length && (msg.charAt(i) === '"' || msg.charAt(i) === '\'')) {
    i++;
    while (i < msg.length && isSpace(msg.charAt(i))) {
      i++;
    }
  }
  if (i >= msg.length) {
    return -1;
  }
  const sep: string = msg.charAt(i);
  if (sep !== ':' && sep !== '=') {
    return -1;
  }
  i++;
  while (i < msg.length && isSpace(msg.charAt(i))) {
    i++;
  }
  if (i < msg.length && (msg.charAt(i) === '"' || msg.charAt(i) === '\'')) {
    i++;
  }
  return i;
}

/**
 * 把 `... password: abc123 ...` 这类片段中的值替换为 `***`。
 *
 * 保守策略：宁可多打码也不漏 —— 例如把非敏感用途的 `key=value` 误打码，
 * 代价只是日志可读性下降；而漏打码的代价是凭据泄漏且不可回收。
 */
export function scrubSecrets(msg: string): string {
  if (msg.length === 0) {
    return msg;
  }
  let out = '';
  let i = 0;
  while (i < msg.length) {
    // 前缀必须是非标识符字符，否则 `mytoken=1` 里的 `token` 会被误命中
    const prev: string = i === 0 ? ' ' : msg.charAt(i - 1);
    if (isAlnumUnderscore(prev)) {
      out += msg.charAt(i);
      i++;
      continue;
    }
    const keyLen: number = matchKeyAt(msg, i);
    if (keyLen === 0) {
      out += msg.charAt(i);
      i++;
      continue;
    }
    const valueStart: number = skipToValueStart(msg, i + keyLen);
    if (valueStart < 0 || valueStart >= msg.length) {
      // 只是普通词组，不含分隔符 → 原样保留
      out += msg.substring(i, i + keyLen);
      i += keyLen;
      continue;
    }
    out += msg.substring(i, valueStart);
    out += MASK;
    let j: number = valueStart;
    while (j < msg.length && !isValueTerminator(msg.charAt(j))) {
      j++;
    }
    // `Authorization: Bearer eyJ...` / `Authorization: token eyJ...` ——
    // 只把 scheme 打码是**最危险的假安全感**：日志里 `*** eyJhbGciOi...`
    // 看起来已经脱敏了，真正的凭据却原封不动躺在后面。
    // 故识别到 scheme 后必须把紧随其后的那一段一起吃掉。
    const consumed: string = msg.substring(valueStart, j).toLowerCase();
    if (consumed === 'bearer' || consumed === 'basic' || consumed === 'token') {
      let k: number = j;
      while (k < msg.length && isSpace(msg.charAt(k))) {
        k++;
      }
      while (k < msg.length && !isValueTerminator(msg.charAt(k))) {
        k++;
      }
      j = k;
    }
    i = j;
  }
  return out;
}

/**
 * 直接对 URL 打码（令牌常出现在 query 里）。
 * 例：`/api/v1/x?token=abc&a=1` → `/api/v1/x?token=***&a=1`
 *
 * 为什么先按 `&` 切分再逐段脱敏，而不是把 `&` 加进全局终止符集：
 *   全局加 `&` 会在**自由文本**里造成漏打码 —— 例如日志里出现
 *   `password=a&b`，`&` 被当分隔符时就只打码 `a`，`b` 会留在日志里。
 *   而 URL 的 query 里，值的 `&` 必然被编码成 `%26`，裸 `&` 一定是参数分隔符。
 *   两种语境下 `&` 的含义不同，所以只能在 URL 这个语境里特殊处理。
 */
export function scrubUrl(url: string): string {
  if (url.length === 0) {
    return url;
  }
  const q: number = url.indexOf('?');
  if (q < 0) {
    return scrubSecrets(url);
  }
  const head: string = url.substring(0, q);
  const parts: string[] = url.substring(q + 1).split('&');
  const out: string[] = [];
  for (let i = 0; i < parts.length; i++) {
    out.push(scrubSecrets(parts[i]));
  }
  return `${head}?${out.join('&')}`;
}
