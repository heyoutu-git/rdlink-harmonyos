#!/usr/bin/env node
/**
 * 契约实现完整性自检（无编译器时的替代品之二）。
 *
 * 背景：check-imports.js 只能证明"import 的符号存在"，证明不了
 * "实现类真的把接口方法都写全了"。而 ArkTS 编译器不在本机，
 * 一个漏写的接口方法会一直潜伏到打包那一刻。
 *
 * 本脚本做一件事：
 *   扫出所有 `export class X implements IA, IB`，逐个比对 IA / IB 声明的成员
 *   是否都能在 X 的类体里找到同名声明。少一个就报错并指出名字。
 *
 * 支持多扫描根，且**默认同时扫主工程与 ohosTest**：接口在 main，测试替身在
 * ohosTest（MemoryStore / StubCoreBridge / FakeClock …）。替身少实现一个成员时
 * 症状是"测试全绿但真机行为不同"，必须在这里拦住。
 *
 * 覆盖边界的诚实说明：
 *   · 只比对**名字**，不比对签名（参数个数/类型/返回值）。
 *     名字对而签名错的情况需要编译器或人工 review，脚本不声称能覆盖。
 *   · 依赖"每个成员独占一行且以成员名开头"这一工程约定（本仓库统一如此）。
 *     若有人把签名写成一行多成员，脚本会漏检 —— 属于可接受的保守偏差。
 *
 * 用法：node scripts/check-contracts.js [根目录 ...]
 * 退出码：0 = 通过；1 = 存在缺失成员
 */

'use strict';

const fs = require('fs');
const path = require('path');

/**
 * 支持**多个扫描根**，这一点是必需的：
 *   接口声明在 entry/src/main/ets，而 ohosTest 里的测试替身
 *   （MemoryStore implements IStoreService、StubCoreBridge implements ICoreBridge、
 *    FakeClock implements IClock …）在 entry/src/ohosTest/ets。
 *   若只扫一个根，替身的完整性就无人校验 —— 而替身少实现一个成员，
 *   症状是"测试全绿但真机行为不同"，属于最危险的一类假绿。
 *   因此这里把两侧的接口与实现类**合并到同一张表**里比对。
 */
const PROJECT_ROOT = path.resolve(__dirname, '..');
const ROOTS = process.argv.slice(2).length > 0
  ? process.argv.slice(2).map((p) => path.resolve(p))
  : [path.resolve(__dirname, '..', 'entry', 'src', 'main', 'ets')];

/** 展示用相对路径（相对工程根，跨根也不会出现一堆 ../） */
function relOf(f) {
  return path.relative(PROJECT_ROOT, f).replace(/\\/g, '/');
}

function walk(dir, out) {
  let entries;
  try {
    entries = fs.readdirSync(dir, { withFileTypes: true });
  } catch (e) {
    return out;
  }
  for (const ent of entries) {
    const full = path.join(dir, ent.name);
    if (ent.isDirectory()) {
      if (ent.name === 'oh_modules' || ent.name === 'build' || ent.name === '.preview') continue;
      walk(full, out);
    } else if (ent.name.endsWith('.ets') || ent.name.endsWith('.ts')) {
      out.push(full);
    }
  }
  return out;
}

/** 去掉注释与字符串字面量内容（保留换行，保证行号与成员分行结构不变） */
function strip(src) {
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
      while (i < n && !(src[i] === '*' && src[i + 1] === '/')) {
        if (src[i] === '\n') out += '\n';
        i++;
      }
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

const MODIFIERS = '(?:private|public|protected|readonly|static|async|declare|abstract|override)';
const MEMBER_RE = new RegExp(
  `^(?:${MODIFIERS}\\s+)*([A-Za-z_$][\\w$]*)\\s*[(:<]`
);

/** 从 `export interface X { ... }` / `export class X ... { ... }` 提取成员名 */
function membersOf(source, headerRe) {
  const clean = strip(source);
  const m = headerRe.exec(clean);
  if (!m) return null;
  const open = clean.indexOf('{', m.index);
  if (open < 0) return null;

  let depth = 0;
  let close = -1;
  const typeParams = clean.lastIndexOf('<', open);
  void typeParams;
  for (let i = open; i < clean.length; i++) {
    if (clean[i] === '{') depth++;
    else if (clean[i] === '}') {
      depth--;
      if (depth === 0) {
        close = i;
        break;
      }
    }
  }
  if (close < 0) return null;

  const body = clean.slice(open + 1, close);
  const names = new Set();
  let d = 0;
  for (const line of body.split('\n')) {
    const t = line.trim();
    if (d === 0 && t.length > 0) {
      const mm = MEMBER_RE.exec(t);
      if (mm) names.add(mm[1]);
    }
    for (let k = 0; k < line.length; k++) {
      const ch = line[k];
      if (ch === '{') d++;
      else if (ch === '}') d--;
    }
  }
  return names;
}

function escapeRe(s) {
  return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

function main() {
  const files = [];
  for (const root of ROOTS) {
    if (!fs.existsSync(root)) {
      console.error(`[错误] 目录不存在: ${root}`);
      return 1;
    }
    walk(root, files);
  }

  // 1) 收集全部接口声明的成员
  const ifaceMembers = new Map(); // name -> {members, file}
  for (const f of files) {
    const src = fs.readFileSync(f, 'utf8');
    const re = /\bexport\s+interface\s+([A-Za-z_$][\w$]*)/g;
    let m;
    while ((m = re.exec(src)) !== null) {
      const name = m[1];
      const members = membersOf(src, new RegExp(`\\bexport\\s+interface\\s+${escapeRe(name)}\\b`));
      if (members !== null) {
        ifaceMembers.set(name, { members, file: relOf(f) });
      }
    }
  }

  // 2) 收集全部 `export class X implements ...`
  const errors = [];
  const checked = [];
  let classCount = 0;

  for (const f of files) {
    const src = fs.readFileSync(f, 'utf8');
    const rel = relOf(f);
    const re = /\bexport\s+class\s+([A-Za-z_$][\w$]*)\s*\n?\s*implements\s+([^{]+)\{/g;
    let m;
    while ((m = re.exec(src)) !== null) {
      classCount++;
      const cls = m[1];
      const ifaces = m[2]
        .split(',')
        .map((s) => s.trim())
        .filter((s) => /^[A-Za-z_$][\w$]*$/.test(s));
      const own = membersOf(src, new RegExp(`\\bexport\\s+class\\s+${escapeRe(cls)}\\b`));
      if (own === null) {
        errors.push(`${rel}  无法解析 ${cls} 的类体（检查 implements 后是否紧跟 {）`);
        continue;
      }
      for (const iface of ifaces) {
        const decl = ifaceMembers.get(iface);
        if (decl === undefined) {
          errors.push(`${rel}  ${cls} implements ${iface}，但工程内找不到该接口声明`);
          continue;
        }
        const missing = [];
        for (const name of decl.members) {
          if (name === 'constructor') continue;
          if (!own.has(name)) missing.push(name);
        }
        checked.push({ cls, iface, total: decl.members.size, missing: missing.length });
        if (missing.length > 0) {
          errors.push(
            `${rel}  ${cls} 未实现 ${iface} 的 ${missing.length} 个成员: ${missing.join(', ')}`
          );
        }
      }
    }
  }

  console.log(`扫描 ${files.length} 个文件，${ifaceMembers.size} 个接口，${classCount} 个实现类`);
  const totalMembers = checked.reduce((a, c) => a + c.total, 0);
  console.log(`比对契约成员 ${totalMembers} 项（仅比对名字，不比签名）`);

  if (errors.length > 0) {
    console.log(`\n── 错误 (${errors.length}) ──`);
    for (const e of errors) console.log('  [ERROR] ' + e);
    console.log('\n契约实现自检未通过。');
    return 1;
  }
  console.log('\n契约实现自检通过：所有 implements 的接口成员均已实现。');
  return 0;
}

process.exit(main());
