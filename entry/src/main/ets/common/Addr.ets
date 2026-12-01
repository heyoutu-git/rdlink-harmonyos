/**
 * 服务器地址解析与规范化（**纯函数**，零平台依赖）。
 *
 * 为什么单独抽成文件：
 *   ① IConfigService.validateIdServer / validateRelayServer 是用户输入的第一道闸门。
 *      地址写错的表现是"点了连接没反应"，排查成本极高 —— 必须在输入当场就拦住，
 *      所以这段逻辑必须能被离线用例覆盖（scripts/logic-test 直接跑它）。
 *   ② 核心层的 setServerConfig 期望的是 `host:port`，不接受 `http://host/`。
 *      规范化放在客户端做，避免把 URL 解析错误带到核心层变成"注册失败 + 无原因"。
 *
 * 校验口径（刻意偏严，宁可让用户改一次输入，也不要让核心收到半成品地址）：
 *   · 拒协议前缀（http:// https:// rdlink://）—— 核心只认 host:port；
 *   · 拒路径、拒空格、拒查询串；
 *   · 裸 IPv6 必须用 [ ] 包裹（`::1` 与 `[::1]` 都合法，但 `::1:21116` 歧义 → 直接报错）；
 *   · 端口 1..65535，不允许省成 0，不允许前导零（`021116` 是笔误，不是意图）。
 */

import { AddrValidation } from '../service/contract/IConfigService';

/** ID（信令）服务器默认端口，与 RustDesk 上游一致 */
export const DEFAULT_ID_PORT: number = 21116;
/** 中继服务器默认端口 */
export const DEFAULT_RELAY_PORT: number = 21117;

/** 地址字符串长度上限（含端口） */
const MAX_ADDR_LEN: number = 255;
/** 主机名最大长度（RFC 1035） */
const MAX_HOST_LEN: number = 253;
/** 单标签最大长度 */
const MAX_LABEL_LEN: number = 63;

function isDigit(c: string): boolean {
  return c >= '0' && c <= '9';
}

function isHostChar(c: string): boolean {
  if (c >= 'a' && c <= 'z') {
    return true;
  }
  if (c >= 'A' && c <= 'Z') {
    return true;
  }
  if (isDigit(c)) {
    return true;
  }
  return c === '.' || c === '-';
}

function isHexChar(c: string): boolean {
  if (isDigit(c)) {
    return true;
  }
  if (c >= 'a' && c <= 'f') {
    return true;
  }
  return c >= 'A' && c <= 'F';
}

/** 是否 IPv6 形态（含冒号，且只由十六进制字符、冒号、点组成） */
function looksLikeIpv6Body(s: string): boolean {
  let colonCount = 0;
  for (let i = 0; i < s.length; i++) {
    const c: string = s.charAt(i);
    if (c === ':') {
      colonCount++;
      continue;
    }
    if (c === '.') {
      continue;
    }
    if (!isHexChar(c)) {
      return false;
    }
  }
  return colonCount > 0;
}

function countChar(s: string, ch: string): number {
  let n = 0;
  for (let i = 0; i < s.length; i++) {
    if (s.charAt(i) === ch) {
      n++;
    }
  }
  return n;
}

function lower(s: string): string {
  let out = '';
  for (let i = 0; i < s.length; i++) {
    const c: string = s.charAt(i);
    if (c >= 'A' && c <= 'Z') {
      out += String.fromCharCode(c.charCodeAt(0) + 32);
    } else {
      out += c;
    }
  }
  return out;
}

/** 校验单个标签（不含点），返回空串表示合法，否则返回原因 */
function checkLabel(label: string): string {
  if (label.length === 0) {
    return '域名中出现连续的点或首尾有点';
  }
  if (label.length > MAX_LABEL_LEN) {
    return `域名单段长度不能超过 ${MAX_LABEL_LEN} 个字符`;
  }
  if (label.charAt(0) === '-' || label.charAt(label.length - 1) === '-') {
    return '域名单段不能以连字符开头或结尾';
  }
  return '';
}

/** 校验域名 / IPv4 形态的主机名；返回空串表示合法 */
function checkHostName(host: string): string {
  if (host.length === 0) {
    return '主机名不能为空';
  }
  if (host.length > MAX_HOST_LEN) {
    return `主机名不能超过 ${MAX_HOST_LEN} 个字符`;
  }
  if (host.charAt(0) === '.' || host.charAt(host.length - 1) === '.') {
    return '主机名不能以点开头或结尾';
  }
  for (let i = 0; i < host.length; i++) {
    if (!isHostChar(host.charAt(i))) {
      return `主机名含非法字符「${host.charAt(i)}」，只允许字母、数字、点、连字符`;
    }
  }
  // 逐段校验（IPv4 也在其覆盖范围内：数字段天然通过）
  let start = 0;
  for (let i = 0; i <= host.length; i++) {
    if (i === host.length || host.charAt(i) === '.') {
      const reason: string = checkLabel(host.substring(start, i));
      if (reason.length > 0) {
        return reason;
      }
      start = i + 1;
    }
  }
  return '';
}

/** 校验端口字符串；返回空串表示合法 */
function checkPortText(portText: string): string {
  if (portText.length === 0) {
    return '冒号后缺少端口号';
  }
  if (portText.length > 5) {
    return '端口号不合法（应在 1-65535 之间）';
  }
  for (let i = 0; i < portText.length; i++) {
    if (!isDigit(portText.charAt(i))) {
      return '端口号必须是纯数字';
    }
  }
  if (portText.length > 1 && portText.charAt(0) === '0') {
    return '端口号不要带前导零';
  }
  const n: number = Number.parseInt(portText, 10);
  if (Number.isNaN(n) || n < 1 || n > 65535) {
    return '端口号应在 1-65535 之间';
  }
  return '';
}

function invalid(reason: string): AddrValidation {
  return { valid: false, normalized: '', reason: reason };
}

function valid(normalized: string): AddrValidation {
  return { valid: true, normalized: normalized, reason: '' };
}

/**
 * 解析 `host` / `host:port` / `[ipv6]` / `[ipv6]:port`，补默认端口。
 *
 * @param raw 用户原始输入
 * @param defaultPort 未写端口时使用的端口
 */
export function validateAddr(raw: string, defaultPort: number): AddrValidation {
  const input: string = raw.trim();
  if (input.length === 0) {
    return invalid('地址不能为空');
  }
  if (input.length > MAX_ADDR_LEN) {
    return invalid(`地址不能超过 ${MAX_ADDR_LEN} 个字符`);
  }
  if (input.indexOf('://') >= 0) {
    return invalid('只需要填写 host:port，不要带 http:// 之类的协议前缀');
  }
  if (input.indexOf('/') >= 0) {
    return invalid('地址中不能带路径');
  }
  if (input.indexOf('?') >= 0 || input.indexOf('#') >= 0) {
    return invalid('地址中不能带查询参数或锚点');
  }
  if (input.indexOf(' ') >= 0 || input.indexOf('\t') >= 0) {
    return invalid('地址中不能包含空格');
  }

  let host: string = '';
  let portText: string = '';
  let isV6: boolean = false;
  /** `a.com:` 这种"写了冒号却没写端口"必须被拒，不能当成"没写端口"补默认值 */
  let hadColon: boolean = false;

  if (input.charAt(0) === '[') {
    const close: number = input.indexOf(']');
    if (close < 0) {
      return invalid('IPv6 地址缺少右方括号 ]');
    }
    host = input.substring(1, close);
    const rest: string = input.substring(close + 1);
    if (rest.length === 0) {
      portText = '';
    } else {
      if (rest.charAt(0) !== ':') {
        return invalid('右方括号后只能是 :端口');
      }
      hadColon = true;
      portText = rest.substring(1);
    }
    isV6 = true;
    if (host.length === 0) {
      return invalid('方括号内缺少 IPv6 地址');
    }
    if (!looksLikeIpv6Body(host)) {
      return invalid('方括号内不是合法的 IPv6 地址');
    }
    if (host.indexOf('%') >= 0) {
      return invalid('暂不支持带网卡标识（%eth0）的 IPv6 地址');
    }
  } else {
    const colons: number = countChar(input, ':');
    if (colons > 1) {
      // 「::1:21116」到底是 IPv6 还是 IPv6+端口？无法判定，直接要求显式括号
      return invalid('IPv6 地址请用方括号包裹并显式写端口，例如 [::1]:21116');
    }
    if (colons === 1) {
      const idx: number = input.indexOf(':');
      host = input.substring(0, idx);
      portText = input.substring(idx + 1);
      hadColon = true;
    } else {
      host = input;
    }
  }

  if (!isV6) {
    const hostReason: string = checkHostName(host);
    if (hostReason.length > 0) {
      return invalid(hostReason);
    }
  }

  if (hadColon) {
    const portReason: string = checkPortText(portText);
    if (portReason.length > 0) {
      return invalid(portReason);
    }
    return valid(normalizeHostPort(host, `${Number.parseInt(portText, 10)}`, isV6));
  }
  const p: number = defaultPort > 0 ? defaultPort : DEFAULT_ID_PORT;
  return valid(normalizeHostPort(host, `${p}`, isV6));
}

/**
 * 拼规范化结果。
 *
 * IPv6 必须**保留方括号** —— 裸写会变成 `::1:21116`，那个串既可读成
 * "IPv6 地址 ::1:21116" 也可读成 "[::1] 的 21116 端口"，核心层的解析器
 * 无法消歧（我们的 checkPortText 也刚好拒绝过这种输入，前后口径才一致）。
 */
function normalizeHostPort(host: string, portText: string, isV6: boolean): string {
  const h: string = lower(host);
  return isV6 ? `[${h}]:${portText}` : `${h}:${portText}`;
}

/**
 * 从规范化地址中取出主机部分（不含端口）。
 * 仅用于展示与脱敏，不做二次校验 —— 入参须已过 validateAddr。
 */
export function hostOf(addr: string): string {
  const s: string = addr.trim();
  if (s.charAt(0) === '[') {
    const close: number = s.indexOf(']');
    return close > 0 ? s.substring(1, close) : s;
  }
  const idx: number = s.indexOf(':');
  return idx < 0 ? s : s.substring(0, idx);
}

/**
 * 从规范化地址中取出端口部分；无端口时返回 0。
 * 仅用于展示，不做二次校验。
 */
export function portOf(addr: string): number {
  const s: string = addr.trim();
  let idx: number = -1;
  if (s.charAt(0) === '[') {
    const close: number = s.indexOf(']');
    if (close < 0) {
      return 0;
    }
    idx = s.indexOf(':', close);
  } else {
    idx = s.indexOf(':');
  }
  if (idx < 0) {
    return 0;
  }
  const t: string = s.substring(idx + 1);
  if (t.length === 0) {
    return 0;
  }
  const n: number = Number.parseInt(t, 10);
  return Number.isNaN(n) ? 0 : n;
}
