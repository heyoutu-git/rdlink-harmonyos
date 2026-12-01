#!/usr/bin/env node
/**
 * 校验「手工拼接的 CSV」里表头列数与数据行列数是否一致。
 *
 * 为什么需要这个检查器：
 *   鸿蒙客户端没有 Go 的 encoding/csv 那种会替你转义的 Writer，
 *   AuditServiceImpl 里是 `rows.join(',')` + `lines.join('\r\n')` 的**手工拼接**，
 *   表头也是**手工维护**的字符串数组。
 *   「往数据行加了一列但忘了加表头」（或反过来）不会报任何错，
 *   只会让导出的 Excel 整行错位 —— 属于最难被发现的一类缺陷。
 *
 *   本机没有 ArkTS 编译器，这道检查就是它的静态替代品。
 *
 * 覆盖边界（诚实说明）：
 *   · 只比对**列数**，不比对列名是否语义匹配（那要求理解业务，交给人工 review）。
 *   · 依赖工程约定：CSV 行由 `[...].join(',')` 或 `rows.join(',')` 构造，
 *     表头常量名以 `_CSV_HEADER` 结尾。若有人改用别的写法，脚本会报「无法判定」
 *     而不是静默通过 —— 宁可吵，不可漏。
 *
 * 用法：node scripts/check-csv-arity.js [文件或目录...]（默认扫 entry/src/main/ets）
 * 退出码：0 = 通过；1 = 列数不一致 / 无法判定 / 一个构造点都没找到
 */

const fs = require('fs');
const path = require('path');

// 默认扫整个主工程 ets 目录（而非写死某个文件）：
// 将来新增任何手工拼接 CSV 的模块都应被自动覆盖到。
const DEFAULT_TARGETS = ['entry/src/main/ets'];

/**
 * 按顶层逗号切分源码片段。
 *
 * 必须处理：字符串字面量里的逗号（如 'a,b'）、注释里的引号、
 * 括号/方括号/花括号嵌套（如 csvSafe(maskIp0 ? f(a) : b)）。
 * 处理顺序很关键：注释判定必须早于字符串判定，
 * 否则 `// 打码只能"更严"，不能"更松"` 这行里的引号会把状态机带偏。
 */
function splitTopLevel(src) {
  const items = [];
  let depth = 0;
  let cur = '';
  let quote = null;
  let lineComment = false;
  let blockComment = false;
  let i = 0;

  while (i < src.length) {
    const c = src[i];
    const n = src[i + 1];

    if (lineComment) {
      if (c === '\n') lineComment = false;
      i++;
      continue;
    }
    if (blockComment) {
      if (c === '*' && n === '/') {
        blockComment = false;
        i += 2;
        continue;
      }
      i++;
      continue;
    }
    if (quote !== null) {
      cur += c;
      if (c === '\\') {
        cur += n === undefined ? '' : n;
        i += 2;
        continue;
      }
      if (c === quote) quote = null;
      i++;
      continue;
    }
    if (c === '/' && n === '/') {
      lineComment = true;
      i += 2;
      continue;
    }
    if (c === '/' && n === '*') {
      blockComment = true;
      i += 2;
      continue;
    }
    if (c === '"' || c === "'" || c === '`') {
      quote = c;
      cur += c;
      i++;
      continue;
    }
    if (c === '(' || c === '[' || c === '{') depth++;
    if (c === ')' || c === ']' || c === '}') depth--;
    if (c === ',' && depth === 0) {
      items.push(cur);
      cur = '';
      i++;
      continue;
    }
    cur += c;
    i++;
  }
  items.push(cur);
  // 过滤空片段：末尾的尾随逗号会多出一个空项
  return items.map((s) => s.trim()).filter((s) => s.length > 0);
}

/** 从 openIdx（指向 '[' 或 '('）出发，返回配对的收尾下标。返回 -1 表示不配平。 */
function matchBracket(src, openIdx) {
  const open = src[openIdx];
  const close = open === '[' ? ']' : open === '(' ? ')' : '}';
  let depth = 0;
  let quote = null;
  let i = openIdx;
  while (i < src.length) {
    const c = src[i];
    if (quote !== null) {
      if (c === '\\') {
        i += 2;
        continue;
      }
      if (c === quote) quote = null;
      i++;
      continue;
    }
    if (c === '"' || c === "'" || c === '`') {
      quote = c;
      i++;
      continue;
    }
    if (c === '/' && src[i + 1] === '/') {
      while (i < src.length && src[i] !== '\n') i++;
      continue;
    }
    if (c === '/' && src[i + 1] === '*') {
      const end = src.indexOf('*/', i + 2);
      i = end < 0 ? src.length : end + 2;
      continue;
    }
    if (c === open) depth++;
    else if (c === close) {
      depth--;
      if (depth === 0) return i;
    }
    i++;
  }
  return -1;
}

/** 抽取 `async name(...) { ... }` 的函数体（不含函数自身的花括号）。 */
function extractFunctions(src) {
  const out = [];
  const re = /\basync\s+([A-Za-z_$][\w$]*)\s*\(/g;
  let m;
  while ((m = re.exec(src)) !== null) {
    const parenIdx = src.indexOf('(', m.index);
    const parenEnd = matchBracket(src, parenIdx);
    if (parenEnd < 0) continue;
    let braceIdx = src.indexOf('{', parenEnd);
    if (braceIdx < 0) continue;
    const braceEnd = matchBracket(src, braceIdx);
    if (braceEnd < 0) continue;
    out.push({
      name: m[1],
      body: src.slice(braceIdx + 1, braceEnd),
      start: m.index,
    });
  }
  return out;
}

/** 收集 `const NAME_CSV_HEADER: string[] = [ ... ];` 的列数。 */
function collectHeaders(src) {
  const headers = new Map();
  const re = /const\s+([A-Za-z_$][\w$]*_CSV_HEADER)\s*:\s*string\[\]\s*=\s*\[/g;
  let m;
  while ((m = re.exec(src)) !== null) {
    const openIdx = src.indexOf('[', m.index + m[0].length - 1);
    const closeIdx = matchBracket(src, openIdx);
    if (closeIdx < 0) continue;
    const inner = src.slice(openIdx + 1, closeIdx);
    headers.set(m[1], { count: splitTopLevel(inner).length, openIdx, closeIdx });
  }
  return headers;
}

/** 判定一个接收者表达式是否为表头常量 / 数组字面量 / 已声明的标识符。 */
function resolveRowArray(body, receiverStartIdx, receiverEndIdx) {
  const src = body;
  const last = src[receiverEndIdx - 1];
  // 形态 a：字面量 [ ... ].join(',')
  if (last === ']') {
    let depth = 0;
    for (let i = receiverEndIdx - 1; i >= receiverStartIdx; i--) {
      const c = src[i];
      if (c === ']') depth++;
      else if (c === '[') {
        depth--;
        if (depth === 0) {
          return { kind: 'literal', inner: src.slice(i + 1, receiverEndIdx - 1) };
        }
      }
    }
    return { kind: 'unknown' };
  }
  const recv = src.slice(receiverStartIdx, receiverEndIdx).trim();
  if (/_CSV_HEADER$/.test(recv)) return { kind: 'header', name: recv };
  // 形态 b：标识符，回到同函数内找 `const rows ... = [ ... ];`
  const declRe = new RegExp(`const\\s+${recv.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}\\s*[^=]*=\\s*\\[`);
  const dm = declRe.exec(src);
  if (dm) {
    const openIdx = src.indexOf('[', dm.index + dm[0].length - 1);
    const closeIdx = matchBracket(src, openIdx);
    if (closeIdx > 0) {
      return { kind: 'literal', inner: src.slice(openIdx + 1, closeIdx) };
    }
  }
  return { kind: 'unknown', name: recv };
}

function checkFile(file) {
  const src = fs.readFileSync(file, 'utf8');
  const headers = collectHeaders(src);
  const errors = [];
  const notes = [];

  for (const fn of extractFunctions(src)) {
    const body = fn.body;
    // 只在「看起来在做 CSV」的函数里检查：出现过 .join('\r\n') 或 _CSV_HEADER
    const isCsvBuilder = /join\(\s*'\\r\\n'\s*\)/.test(body) || /_CSV_HEADER/.test(body);
    if (!isCsvBuilder) continue;

    // 收集该函数内所有 `.join(',')`，并解析其接收者
    const receivers = [];
    const jre = /\.join\(\s*','\s*\)/g;
    let jm;
    while ((jm = jre.exec(body)) !== null) {
      let end = jm.index;
      while (end > 0 && /\s/.test(body[end - 1])) end--;
      if (/_CSV_HEADER$/.test(body.slice(0, end))) {
        // 往前取完整标识符
        let s = end;
        while (s > 0 && /[A-Za-z0-9_$]/.test(body[s - 1])) s--;
        receivers.push({ start: s, end, site: jm.index, resolved: { kind: 'header', name: body.slice(s, end) } });
        continue;
      }
      if (body[end - 1] === ']') {
        const r = resolveRowArray(body, 0, end);
        receivers.push({ start: 0, end, site: jm.index, resolved: r });
        continue;
      }
      let s = end;
      while (s > 0 && /[A-Za-z0-9_$]/.test(body[s - 1])) s--;
      const recv = body.slice(s, end);
      if (recv.length === 0) continue;
      receivers.push({ start: s, end, site: jm.index, resolved: resolveRowArray(body, s, end) });
    }

    const headerRefs = receivers.filter((r) => r.resolved.kind === 'header');
    const rowRefs = receivers.filter((r) => r.resolved.kind === 'literal');

    if (headerRefs.length === 0) {
      if (rowRefs.length > 0) {
        errors.push(`${fn.name}(): 有数据行却没有引用任何 *_CSV_HEADER，无法判定列数`);
      }
      continue;
    }
    if (headerRefs.length > 1) {
      errors.push(`${fn.name}(): 引用了多个 CSV 表头（${headerRefs.map((r) => r.resolved.name).join(', ')}），无法判定`);
      continue;
    }
    const headerName = headerRefs[0].resolved.name;
    if (rowRefs.length === 0) {
      errors.push(`${fn.name}(): 找不到数据行的数组字面量，无法判定列数（写法变了？）`);
      continue;
    }
    if (rowRefs.length > 1) {
      errors.push(`${fn.name}(): 发现 ${rowRefs.length} 个数据行数组，无法判定哪个对应表头`);
      continue;
    }

    const hdr = headers.get(headerName);
    if (hdr === undefined) {
      errors.push(`${fn.name}(): 找不到表头常量 ${headerName} 的定义`);
      continue;
    }
    const rowCount = splitTopLevel(rowRefs[0].resolved.inner).length;

    if (rowCount !== hdr.count) {
      errors.push(
        `${fn.name}(): 数据行 ${rowCount} 列 != 表头 ${headerName} 的 ${hdr.count} 列 —— 导出会整行错位`
      );
    } else {
      notes.push(`${fn.name}(): ${headerName} ${hdr.count} 列 == 数据行 ${rowCount} 列`);
    }
  }

  return { errors, notes, headerCount: headers.size };
}

/** 展开目标：目录会递归收集 .ets / .ts 文件。 */
function expandTargets(targets) {
  const files = [];
  const walk = (p) => {
    if (fs.statSync(p).isDirectory()) {
      for (const ent of fs.readdirSync(p, { withFileTypes: true })) {
        if (ent.name === 'oh_modules' || ent.name === 'build' || ent.name === '.preview') continue;
        walk(path.join(p, ent.name));
      }
      return;
    }
    if (p.endsWith('.ets') || p.endsWith('.ts')) files.push(p);
  };
  for (const t of targets) {
    const p = path.resolve(t);
    if (!fs.existsSync(p)) {
      console.error(`[错误] 路径不存在: ${p}`);
      continue;
    }
    walk(p);
  }
  return files;
}

function main() {
  const raw = process.argv.slice(2).length > 0 ? process.argv.slice(2) : DEFAULT_TARGETS;
  const files = expandTargets(raw);

  let bad = 0;
  let totalChecked = 0;

  for (const file of files) {
    const rel = path.relative(process.cwd(), file).replace(/\\/g, '/');
    let res;
    try {
      res = checkFile(file);
    } catch (e) {
      console.error(`  ✗ ${rel} → 解析异常: ${e.message}`);
      bad++;
      continue;
    }
    for (const n of res.notes) console.log(`  ✓ ${rel} → ${n}`);
    for (const e of res.errors) console.error(`  ✗ ${rel} → ${e}`);
    totalChecked += res.notes.length + res.errors.length;
    bad += res.errors.length;
  }

  // 一个构造点都没找到 == 检查器很可能已经跟不上代码写法了。
  // 这种情况必须吵出来，绝不能静默通过（那就成了假绿）。
  if (totalChecked === 0) {
    console.error('\n[错误] 未在任何目标文件中找到可判定的 CSV 构造，检查器可能已失效');
    return 1;
  }
  if (bad > 0) {
    console.error(`\nCSV 列数校验未通过：${bad} 处问题`);
    return 1;
  }
  console.log(`\nCSV 列数校验通过：${totalChecked} 个构造点全部对齐`);
  return 0;
}

process.exit(main());
