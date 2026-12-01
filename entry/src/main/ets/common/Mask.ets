/**
 * 脱敏工具（IP / 账号名 / 服务器地址 / CSV 注入防护）。
 *
 * ════════════════════════════════════════════════════════════════
 *  ⚠️ 本文件必须与自托管控制台服务端**逐分支等价**
 *     对照实现：rdlink-console/internal/model/dto.go 的 MaskIP / MaskAccountName
 *
 *  为什么较真到分支级别：
 *    客户端会把**已脱敏**的值上报（负载中不得出现明文 IP，PRD §6.8），
 *    服务端收到后仍会再脱敏一次。若两端算法不一致，就会出现
 *    "客户端库里是 A、服务端库里是 B"的漂移，同一字段两处对不上，
 *    合规审计时无法自证。服务端侧因 * 短路而幂等，所以客户端的输出即最终存储值。
 * ════════════════════════════════════════════════════════════════
 */

/** 判断字符串是否已处于脱敏形态 */
export function isMasked(value: string): boolean {
  return value.indexOf('*') >= 0;
}

/** UTF-8 字节长度（对齐 Go 的 len(string)，Go 按字节而非字符计数） */
export function utf8ByteLen(s: string): number {
  let n = 0;
  for (let i = 0; i < s.length; i++) {
    const c = s.charCodeAt(i);
    if (c < 0x80) {
      n += 1;
    } else if (c < 0x800) {
      n += 2;
    } else if (c >= 0xD800 && c <= 0xDBFF) {
      // 代理对：算 4 字节，并跳过低位代理
      n += 4;
      i++;
    } else {
      n += 3;
    }
  }
  return n;
}

/**
 * 严格校验 IPv4（对齐 Go 1.17+ 的 net.ParseIP：**拒绝前导零**）。
 * 返回规范化后的四段小整数，非法返回 null。
 */
function parseIpv4(s: string): number[] | null {
  const parts = s.split('.');
  if (parts.length !== 4) {
    return null;
  }
  const out: number[] = [];
  for (let i = 0; i < 4; i++) {
    const p = parts[i];
    if (p.length === 0 || p.length > 3) {
      return null;
    }
    if (p.length > 1 && p.charAt(0) === '0') {
      return null; // 前导零：Go 视为非法
    }
    for (let j = 0; j < p.length; j++) {
      const c = p.charCodeAt(j);
      if (c < 0x30 || c > 0x39) {
        return null;
      }
    }
    const v = Number.parseInt(p, 10);
    if (Number.isNaN(v) || v < 0 || v > 255) {
      return null;
    }
    out.push(v);
  }
  return out;
}

/** 判断是否 IPv6 形态（含 ':'，字符集合法，'::' 至多一次，且不含带点段） */
function looksLikeIpv6(s: string): boolean {
  if (s.indexOf(':') < 0) {
    return false;
  }
  let doubleColon = 0;
  const segs = s.split(':');
  for (let i = 0; i < segs.length; i++) {
    const seg = segs[i];
    if (seg.length === 0) {
      continue;
    }
    // 含点段一律不认（IPv4 映射形式由 maskIp 单独处理；host:port 必须落到非 IP 分支）
    if (seg.indexOf('.') >= 0) {
      return false;
    }
    if (seg.length > 4) {
      return false;
    }
    for (let j = 0; j < seg.length; j++) {
      const c = seg.charCodeAt(j);
      const isHex = (c >= 0x30 && c <= 0x39)
        || (c >= 0x61 && c <= 0x66)
        || (c >= 0x41 && c <= 0x46);
      if (!isHex) {
        return false;
      }
    }
  }
  // '::' 出现次数：用空段数量近似判断，超过一次即为非法
  for (let i = 0; i < s.length - 1; i++) {
    if (s.charAt(i) === ':' && s.charAt(i + 1) === ':') {
      doubleColon++;
      if (doubleColon > 1) {
        return false;
      }
      i++;
    }
  }
  return true;
}

/**
 * 检测 IPv4 映射的 IPv6（如 `::ffff:198.51.100.5`），返回其中的 IPv4 段。
 *
 * 为什么要单独处理：Go 的 `net.ParseIP("::ffff:198.51.100.5").To4()` 非 nil，
 * 因此服务端会把它当 IPv4 打码成 `10.0.*.*`。若客户端按 IPv6 打码成
 * `ffff:198.51.100.5::*`，两端对同一条记录的该字段就会不一致。
 */
function ipv4MappedTail(s: string): number[] | null {
  if (s.indexOf(':') < 0 || s.indexOf('.') < 0) {
    return null;
  }
  const idx = s.lastIndexOf(':');
  if (idx < 0) {
    return null;
  }
  const head = s.substring(0, idx);
  if (head.indexOf(':') < 0) {
    // 形如 `198.51.100.5:21115`：这是 host:port，不是 IPv4 映射
    return null;
  }
  return parseIpv4(s.substring(idx + 1));
}

/**
 * IPv4：保留前两段 → `203.0.*.*`
 * IPv6：保留前两组 → `2001:db8::*`
 * 非 IP：只保留最后一个点之前的部分 → `myhost.local` → `myhost.*`；无点 → `*`
 * 已脱敏（含 *）：原样返回（幂等）
 *
 * ⚠️ 已知与 Go 的边界差异（不影响实际留痕，已在 docs 记录）：
 *    形如 `::1` 的压缩回环地址，Go 的 net.IP.String() 归一后按 `:` 切分会出现
 *    连续空段，产出 `::::*`；本实现按"前两个非空段"产出 `1::*`。
 *    会话 IP 不可能是 `::1`，且两端都因 `*` 短路而幂等，故不构成漂移。
 */
export function maskIp(raw: string): string {
  const s = raw.trim();
  if (s.length === 0) {
    return '';
  }
  const v4 = parseIpv4(s);
  if (v4 !== null) {
    return `${v4[0]}.${v4[1]}.*.*`;
  }
  // IPv4 映射的 IPv6（::ffff:a.b.c.d）：服务端按 IPv4 处理，此处对齐
  const mapped = ipv4MappedTail(s);
  if (mapped !== null) {
    return `${mapped[0]}.${mapped[1]}.*.*`;
  }
  if (looksLikeIpv6(s)) {
    const groups: string[] = [];
    const segs = s.split(':');
    for (let i = 0; i < segs.length; i++) {
      if (segs[i].length > 0) {
        groups.push(segs[i]);
      }
    }
    if (groups.length >= 2) {
      return `${groups[0]}:${groups[1]}::*`;
    }
    if (groups.length === 1) {
      return `${groups[0]}::*`;
    }
    return '*';
  }
  // 已脱敏则不动
  if (isMasked(s)) {
    return s;
  }
  // 非 IP（可能是主机名或 host:port 的 host 部分）：保守到只留最后一段之前
  const i = s.lastIndexOf('.');
  if (i > 0) {
    return `${s.substring(0, i)}.*`;
  }
  return '*';
}

/**
 * 账号名打码，逐分支对齐 Go 版本：
 *   · 无 '@' 或 '@' 在首位：长度 ≤1 → `*`；否则 `首字符***`
 *   · local ≤1 字符 → `*` + 域名
 *   · local ==2 字符 → `首字符*` + 域名
 *   · local ≥3 字符 → `首字符***` + 域名
 *
 * 该函数天然幂等（对已打码结果再打码结果不变），无需额外的 isMasked 短路 ——
 * 加短路反而会在 local 部分为 `a*` 这类形态时与 Go 产生分歧。
 */
export function maskAccountName(name: string): string {
  const s = name.trim();
  if (s.length === 0) {
    return '';
  }
  const at = s.indexOf('@');
  if (at <= 0) {
    if (utf8ByteLen(s) <= 1) {
      return '*';
    }
    return `${s.substring(0, 1)}***`;
  }
  const local = s.substring(0, at);
  const domain = s.substring(at);
  const n = utf8ByteLen(local);
  if (n <= 1) {
    return `*${domain}`;
  }
  if (n === 2) {
    return `${local.substring(0, 1)}*${domain}`;
  }
  return `${local.substring(0, 1)}***${domain}`;
}

/**
 * 服务器地址打码：保留 scheme + host + port，遮蔽路径与查询串。
 * 用于导出 / 日志（FR-11-4）。
 */
export function maskServerAddr(addr: string): string {
  const s = addr.trim();
  if (s.length === 0) {
    return '';
  }
  const schemeIdx = s.indexOf('://');
  const searchStart = schemeIdx >= 0 ? schemeIdx + 3 : 0;
  const slashIdx = s.indexOf('/', searchStart);
  if (slashIdx < 0) {
    return s;
  }
  return `${s.substring(0, slashIdx)}/...`;
}

/**
 * CSV 字段转义（OWASP CSV Injection + RFC 4180）。
 *
 * ⚠️ 为什么客户端必须自己把两件事都做完：
 *    `AuditServiceImpl.buildSessionsCsv` 是 `rows.join(',')` + `lines.join('\r\n')`
 *    的**手工拼接**，ArkTS 侧没有 Go 的 encoding/csv 那种会替你转义的 Writer。
 *
 * ⚠️ 服务端**不存在**这个问题，不要照着这里去"修"服务端：
 *    rdlink-console/internal/service/query.go 用的是 `csv.NewWriter`（第 97 / 175 行），
 *    RFC 4180 转义由 Go 标准库完成，它的 csvSafe 只做 ① 是正确的职责划分。
 *    （2026-09-20 曾误判服务端也存在逗号破列并准备修，核查后撤回；
 *      两端转义责任不同，服务端行为已由 csv_export_test.go 钉住。）
 *
 * 两件事必须同时做，缺一不可：
 *
 *  ① **公式注入防护**：Excel / WPS 会把以 = + - @ 开头的单元格当公式执行，
 *     恶意主机名如 `=cmd|'/c calc'!A1` 可让打开导出文件的人中招 → 前置单引号。
 *
 *  ② **RFC 4180 转义**：字段内含逗号、双引号时必须用双引号包裹并翻倍内部引号。
 *     少了这一步，`fail_reason` 里出现一个英文逗号就会让该行**整列错位** ——
 *     而且不会报错，导出的表格看起来"就是有点歪"，很难被发现。
 *     换行同样会破坏"一行一记录"的结构，折叠为空格。
 *
 * 不含逗号/引号的字段输出与加 ② 之前**逐字节相同**，因此补 ② 无兼容性风险。
 */
export function csvSafe(value: string): string {
  let s = value;
  if (s.length === 0) {
    return '';
  }
  const first = s.charAt(0);
  if (first === '=' || first === '+' || first === '-' || first === '@' || first === '\t' || first === '\r') {
    s = `'${s}`;
  }
  // 换行折叠：\r\n 必须先于单独的 \n / \r 处理
  s = s.replace(/\r\n/g, ' ').replace(/\n/g, ' ').replace(/\r/g, ' ');
  // RFC 4180：含分隔符或引号时整体加引号，内部引号翻倍
  if (s.indexOf(',') >= 0 || s.indexOf('"') >= 0) {
    s = `"${s.split('"').join('""')}"`;
  }
  return s;
}
