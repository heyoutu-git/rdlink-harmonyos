#!/usr/bin/env node
/**
 * FR-11 纯逻辑离线测试台。
 *
 * 背景：本机没有 DevEco / HarmonyOS SDK，装不了 HAP，跑不了 ohosTest。
 * 但留痕功能里最容易出错、后果最严重的部分 —— **脱敏、字段校验、DTO 转换、
 * 幂等键生成** —— 全是纯函数，不依赖任何 @kit.* 能力。
 *
 * 做法：把 model/ 与 common/ 下的 .ets 复制成 .ts，用 Node 内置的 TS 转换
 * 直接执行并跑真实断言。这样"脱敏算法是否与控制端一致"这类问题在本机就能证伪，
 * 而不是等上真机才发现两端存的值不一样。
 *
 * 两个必须做的源码改写：
 *   ① import 补 `.ts` 后缀 —— ESM 要求显式扩展名；
 *   ② **把纯类型导入拆成 `import type`** —— Node 的类型转换不做"仅类型引用"分析，
 *      若不拆，`import { LoginRecord } from './Records'` 会在运行期去找一个
 *      并不存在的值绑定并报 SyntaxError。
 *      （ArkTS 有完整类型系统，不受此影响；这一步只为让本测试台能跑。）
 *
 * 诚实说明覆盖边界：涉及 relationalStore / preferences / HTTP 的实现
 * 只能在真机或 ohosTest 中验证，本台**不覆盖**。
 *
 * 用法：node scripts/logic-test/run.js
 */

'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');

const PROJECT_ROOT = path.resolve(__dirname, '..', '..');
const ETS_ROOT = path.join(PROJECT_ROOT, 'entry', 'src', 'main', 'ets');

/**
 * 复制为 .ts 的目录（必须是无 @kit.* 依赖的纯逻辑模块）。
 *
 * `service/contract` 也在列表里：它只有 interface / enum / 纯函数，零平台依赖。
 * 纳入它的收益是实打实的 —— `common/Addr.ets`、`common/Log.ets` 需要引用契约里的
 * 类型（AddrValidation、LogLevel、SettingsSnapshot），若不复制会直接 import 失败。
 * 同时 contract 里那些纯函数（accountIdToWire、defaultSessionQuery…）也随之可测。
 */
const COPY_DIRS = ['model', 'common', 'service/contract'];

/** 去掉注释与字符串字面量，避免误匹配 */
function stripCommentsAndStrings(src) {
  let out = '';
  let i = 0;
  const n = src.length;
  while (i < n) {
    const c = src[i];
    const c2 = src[i + 1];
    if (c === '/' && c2 === '/') {
      while (i < n && src[i] !== '\n') i++;
      continue;
    }
    if (c === '/' && c2 === '*') {
      i += 2;
      while (i < n && !(src[i] === '*' && src[i + 1] === '/')) i++;
      i += 2;
      continue;
    }
    if (c === "'" || c === '"' || c === '`') {
      const q = c;
      i++;
      while (i < n && src[i] !== q) {
        if (src[i] === '\\') i++;
        i++;
      }
      i++;
      out += '""';
      continue;
    }
    out += c;
    i++;
  }
  return out;
}

/** 收集某模块中"仅类型"的导出名（interface / type 别名 / export type {…}） */
function collectTypeOnlyExports(code) {
  const clean = stripCommentsAndStrings(code);
  const set = new Set();
  const pats = [
    /\bexport\s+(?:declare\s+)?interface\s+([A-Za-z_$][\w$]*)/g,
    /\bexport\s+(?:declare\s+)?type\s+([A-Za-z_$][\w$]*)/g,
  ];
  for (const re of pats) {
    let m;
    while ((m = re.exec(clean)) !== null) set.add(m[1]);
  }
  // export type { A, B as C }
  let mb;
  const reBraces = /\bexport\s+type\s*\{([^}]*)\}/g;
  while ((mb = reBraces.exec(clean)) !== null) {
    for (const piece of mb[1].split(',')) {
      const t = piece.trim();
      const asM = /\bas\s+([A-Za-z_$][\w$]*)$/.exec(t);
      if (asM) set.add(asM[1]);
      else if (/^[A-Za-z_$][\w$]*$/.test(t)) set.add(t);
    }
  }
  return set;
}

/**
 * 把跨行的 `import { … } from '…'` 折叠成单行。
 *
 * 拆分类型导入是逐行处理的，多行 import（工程里为可读性普遍这么写）
 * 必须先折叠，否则整条语句会被漏掉，进而在运行期报
 * "does not provide an export named X" —— 一个非常难定位的报错。
 */
function collapseImports(code) {
  return code.replace(
    /import\s*\{([\s\S]*?)\}\s*from\s*(['"])([^'"]+)\2\s*;?/g,
    (m, inner, q, spec) => {
      const names = inner.split(',').map((s) => s.trim()).filter((s) => s.length > 0);
      return `import { ${names.join(', ')} } from ${q}${spec}${q};`;
    }
  );
}

/** import 补 .ts 后缀 */
function addTsExtensions(code) {
  return code.replace(/from\s+(['"])(\.\.?\/[^'"]+)\1/g, (m, q, spec) => {
    if (/\.(ts|js|json)$/.test(spec)) return m;
    return `from ${q}${spec}.ts${q}`;
  });
}

/**
 * 把 import 中属于纯类型的具名符号拆到独立的 `import type` 语句。
 *
 * @param code      当前文件源码（已补扩展名）
 * @param filePath  当前文件在临时目录中的绝对路径
 * @param typeOnlyOf  (绝对文件路径) => Set<string>
 */
function splitTypeImports(code, filePath, typeOnlyOf) {
  const lines = code.split('\n');
  const out = [];

  for (const raw of lines) {
    const m = /^(\s*)import\s+(?!type\b)(.+?)\s+from\s+['"]([^'"]+)['"]\s*;?\s*$/.exec(raw);
    if (!m) {
      out.push(raw);
      continue;
    }
    const indent = m[1];
    const clause = m[2].trim();
    const spec = m[3];
    // 只处理具名导入；默认导入与命名空间导入原样保留
    const braceIdx = clause.indexOf('{');
    if (braceIdx < 0 || !spec.startsWith('.')) {
      out.push(raw);
      continue;
    }
    const target = path.resolve(path.dirname(filePath), spec);
    const typeOnly = typeOnlyOf(target);
    if (typeOnly === null || typeOnly.size === 0) {
      out.push(raw);
      continue;
    }

    const inner = clause.substring(braceIdx + 1, clause.lastIndexOf('}'));
    const runtimeNames = [];
    const typeNames = [];
    for (const piece of inner.split(',')) {
      const t = piece.trim();
      if (!t) continue;
      const asM = /^([A-Za-z_$][\w$]*)\s+as\s+([A-Za-z_$][\w$]*)$/.exec(t);
      const base = asM ? asM[1] : t;
      if (typeOnly.has(base)) typeNames.push(t);
      else runtimeNames.push(t);
    }

    if (runtimeNames.length > 0) {
      out.push(`${indent}import { ${runtimeNames.join(', ')} } from '${spec}';`);
    }
    if (typeNames.length > 0) {
      out.push(`${indent}import type { ${typeNames.join(', ')} } from '${spec}';`);
    }
    if (runtimeNames.length === 0 && typeNames.length === 0) {
      out.push(raw);
    }
  }
  return out.join('\n');
}

function main() {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'rdlink-logic-'));

  // ── 收集待复制文件 ────────────────────────────────────────
  const plan = []; // { src, dst }
  function scan(dir, dstDir) {
    for (const ent of fs.readdirSync(dir, { withFileTypes: true })) {
      const s = path.join(dir, ent.name);
      const d = path.join(dstDir, ent.name);
      if (ent.isDirectory()) {
        scan(s, d);
      } else if (ent.name.endsWith('.ets')) {
        plan.push({ src: s, dst: d.replace(/\.ets$/, '.ts') });
      }
    }
  }
  for (const dir of COPY_DIRS) {
    const src = path.join(ETS_ROOT, dir);
    if (!fs.existsSync(src)) {
      console.error(`[错误] 源目录不存在: ${src}`);
      return 1;
    }
    scan(src, path.join(tmp, dir));
  }

  // ── 先建"纯类型导出"索引 ──────────────────────────────────
  const typeOnlyMap = new Map();
  for (const p of plan) {
    const code = fs.readFileSync(p.src, 'utf8');
    if (/from\s+['"](@kit\.|@ohos\.)/.test(code)) {
      console.error(`[错误] ${path.relative(ETS_ROOT, p.src)} 引入了系统模块，无法离线测试。`);
      console.error('       请把纯逻辑抽到不 import @kit/@ohos 的独立文件。');
      return 1;
    }
    typeOnlyMap.set(path.resolve(p.dst), collectTypeOnlyExports(code));
  }
  const typeOnlyOf = (abs) => typeOnlyMap.get(path.resolve(abs)) || null;

  // ── 写出改写后的 .ts ──────────────────────────────────────
  for (const p of plan) {
    fs.mkdirSync(path.dirname(p.dst), { recursive: true });
    const code = collapseImports(addTsExtensions(fs.readFileSync(p.src, 'utf8')));
    fs.writeFileSync(p.dst, splitTypeImports(code, path.resolve(p.dst), typeOnlyOf));
  }

  // ── 用例文件 ──────────────────────────────────────────────
  const casesSrc = path.join(__dirname, 'cases.ts');
  if (!fs.existsSync(casesSrc)) {
    console.error(`[错误] 用例文件不存在: ${casesSrc}`);
    return 1;
  }
  const casesDst = path.join(tmp, 'cases.ts');
  fs.writeFileSync(
    casesDst,
    splitTypeImports(collapseImports(addTsExtensions(fs.readFileSync(casesSrc, 'utf8'))), casesDst, typeOnlyOf)
  );

  const r = spawnSync(process.execPath, ['--experimental-transform-types', 'cases.ts'], {
    cwd: tmp,
    encoding: 'utf8',
    stdio: ['ignore', 'inherit', 'inherit'],
  });
  try {
    fs.rmSync(tmp, { recursive: true, force: true });
  } catch (e) {
    /* ignore */
  }
  if (r.error) {
    console.error('[错误] 执行失败:', r.error.message);
    return 1;
  }
  return r.status === null ? 1 : r.status;
}

process.exit(main());
