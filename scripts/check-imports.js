#!/usr/bin/env node
/**
 * ArkTS 工程静态自检（无编译器时的替代品）。
 *
 * 背景：本机没有 DevEco Studio / HarmonyOS SDK，跑不了 hvigor 的 ArkTS 编译。
 * 而在 ArkTS 里，**import 路径写错或导入不存在的符号**不会在编辑期被发现，
 * 只会在打包时才报错 —— 这类低级错误一旦积累，会让人误以为"工程跑不起来是因为环境"。
 *
 * 本脚本做五件事：
 *   1. import 路径可解析（支持 './x'、'../y'、目录 index）
 *   2. 导入的具名符号在目标文件中确实被 export
 *   3. 跨目录违规：contract/ 不得 import impl/（PRD §5.3 SL-2）
 *              pages/ 与 view/ 不得 import impl/（SL-1）
 *   4. 未被使用的 import（警告，非错误）
 *   5. 扩展名合规：`.ts` 不得 import ArkTS 文件（编译器错误码 10605999）
 *
 * 用法：
 *   node scripts/check-imports.js            # 检查默认目录
 *   node scripts/check-imports.js <ets根目录>
 *
 * 退出码：0 = 通过（可有警告）；1 = 存在错误
 */

'use strict';

const fs = require('fs');
const path = require('path');

const ROOT = process.argv[2]
  ? path.resolve(process.argv[2])
  : path.resolve(__dirname, '..', 'entry', 'src', 'main', 'ets');

/** 递归收集 .ets / .ts 文件 */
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
      if (ent.name === 'oh_modules' || ent.name === 'build' || ent.name === '.preview') {
        continue;
      }
      walk(full, out);
    } else if (ent.name.endsWith('.ets') || ent.name.endsWith('.ts')) {
      out.push(full);
    }
  }
  return out;
}

/** 去掉注释与字符串，避免误匹配注释里的 export / import */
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
      const quote = c;
      i++;
      while (i < n && src[i] !== quote) {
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

/** 提取文件导出的具名符号 */
function collectExports(src) {
  const clean = stripCommentsAndStrings(src);
  const names = new Set();

  const patterns = [
    // ArkUI 的组件是 `export struct Xxx`，不是 class —— 漏掉它会导致
    // 检查器误报"未导出符号"，进而诱使开发者加多余的 export {} 造成重复导出
    /\bexport\s+(?:declare\s+)?(?:abstract\s+)?(?:class|struct)\s+([A-Za-z_$][\w$]*)/g,
    /\bexport\s+(?:declare\s+)?interface\s+([A-Za-z_$][\w$]*)/g,
    /\bexport\s+(?:declare\s+)?(?:const\s+)?enum\s+([A-Za-z_$][\w$]*)/g,
    /\bexport\s+(?:declare\s+)?function\s+([A-Za-z_$][\w$]*)/g,
    /\bexport\s+(?:declare\s+)?(?:const|let|var)\s+([A-Za-z_$][\w$]*)/g,
    /\bexport\s+(?:declare\s+)?type\s+([A-Za-z_$][\w$]*)/g,
  ];
  for (const re of patterns) {
    let m;
    while ((m = re.exec(clean)) !== null) {
      names.add(m[1]);
    }
  }

  // export { A, B as C } from '...'  /  export { A }
  const reBraces = /\bexport\s*\{([^}]*)\}/g;
  let mb;
  while ((mb = reBraces.exec(clean)) !== null) {
    for (const piece of mb[1].split(',')) {
      const t = piece.trim();
      if (!t) continue;
      const asMatch = /\bas\s+([A-Za-z_$][\w$]*)$/.exec(t);
      if (asMatch) {
        names.add(asMatch[1]);
      } else {
        const simple = /^([A-Za-z_$][\w$]*)$/.exec(t);
        if (simple) names.add(simple[1]);
      }
    }
  }

  // export type { ... } 已被上面的 type 模式覆盖一半，这里补 export * from
  if (/\bexport\s+\*\s+from/.test(clean)) {
    names.add('*');
  }
  return names;
}

/** 提取 import 语句：[{names, from, line}] */
function collectImports(src) {
  const clean = stripCommentsAndStrings(src);
  const results = [];
  const lines = clean.split('\n');

  const re = /\bimport\s+(?:type\s+)?(?:([A-Za-z_$][\w$]*)\s*,\s*)?(?:\{([^}]*)\}|\*\s+as\s+([A-Za-z_$][\w$]*)|([A-Za-z_$][\w$]*))\s+from\s+""|"";/g;
  // 上面的正则无法直接拿到字符串字面量（已被替换为 ""），改用逐行处理
  void re;

  const srcLines = src.split('\n');
  for (let li = 0; li < srcLines.length; li++) {
    const raw = srcLines[li];
    const m = /^\s*import\s+(?:type\s+)?(.+?)\s+from\s+['"]([^'"]+)['"]\s*;?/.exec(raw);
    if (!m) continue;
    const clause = m[1].trim();
    const from = m[2];

    const names = [];
    let star = false;

    const braceIdx = clause.indexOf('{');
    if (braceIdx >= 0) {
      const end = clause.lastIndexOf('}');
      const inner = clause.substring(braceIdx + 1, end);
      for (const piece of inner.split(',')) {
        const t = piece.trim();
        if (!t) continue;
        const asMatch = /^([A-Za-z_$][\w$]*)\s+as\s+([A-Za-z_$][\w$]*)$/.exec(t);
        names.push(asMatch ? asMatch[1] : t);
      }
    } else if (/\*\s+as\s+/.test(clause)) {
      star = true;
    } else {
      // 默认导入
      names.push('default');
    }
    results.push({ names, star, from, line: li + 1 });
  }
  return results;
}

/** 解析 import 路径 → 实际文件 */
function resolveModule(fromFile, spec) {
  const baseDir = path.dirname(fromFile);
  const target = path.resolve(baseDir, spec);
  const candidates = [
    target,
    target + '.ets',
    target + '.ts',
    path.join(target, 'index.ets'),
    path.join(target, 'Index.ets'),
    path.join(target, 'index.ts'),
  ];
  for (const c of candidates) {
    try {
      const st = fs.statSync(c);
      if (st.isFile()) return c;
    } catch (e) {
      /* 继续 */
    }
  }
  return null;
}

/**
 * 取某文件的导出符号集合（**按需加载**）。
 *
 * 为什么必须按需加载：ohosTest 里的测试文件会 import 主工程的模块
 * （`../../../main/ets/...`），这些文件不在扫描根之内。若导出表只预扫扫描根，
 * 跨根导入会被误报成"未导出符号"，进而掩盖真正的错误。
 */
function exportsOf(cache, file) {
  if (!cache.has(file)) {
    let src = '';
    try {
      src = fs.readFileSync(file, 'utf8');
    } catch (e) {
      src = '';
    }
    cache.set(file, collectExports(src));
  }
  return cache.get(file);
}

function main() {
  if (!fs.existsSync(ROOT)) {
    console.error(`[错误] 目录不存在: ${ROOT}`);
    return 1;
  }
  const files = walk(ROOT, []);
  const errors = [];
  const warnings = [];
  const exportCache = new Map();

  for (const f of files) {
    const src = fs.readFileSync(f, 'utf8');
    exportCache.set(f, collectExports(src));
  }

  for (const f of files) {
    const src = fs.readFileSync(f, 'utf8');
    const rel = path.relative(ROOT, f).replace(/\\/g, '/');
    const imports = collectImports(src);
    const clean = stripCommentsAndStrings(src);
    const dirParts = rel.split('/');
    const isInContract = rel.startsWith('service/contract/');
    const isInPagesOrView = dirParts[0] === 'pages' || dirParts[0] === 'view';
    // `.d.ts` 是纯声明文件，不受 10605999 约束（N-API 的 index.d.ts 就属此类）
    const isPlainTs = f.endsWith('.ts') && !f.endsWith('.d.ts');

    for (const imp of imports) {
      // ── 10605999：JS/TS 侧不得 import ArkTS 文件 ───────────────
      // 实测（DevEco 26.0.0.821 / hvigor 6.26.4）：ohosTest 的 runner 一旦用
      // `.ts` 后缀，它 import `@ohos/hypium`、import 相对 `.ets` 都会报
      //   `10605999 Importing ArkTS files in JS and TS files is forbidden`
      // 且报错只指向那两行 import，**完全不提示"应改名为 .ets"**，极难定位
      // （本项目实测踩过：整包编译失败 8 个错误，根因只是扩展名）。
      // 离线把这条拦住，比等编译快得多。
      if (isPlainTs) {
        if (imp.from.endsWith('.ets')) {
          errors.push(
            `${rel}:${imp.line}  [10605999] .ts 不得 import 相对 .ets → '${imp.from}'；请把本文件改名为 .ets`
          );
        } else if (/^@(?:ohos|kit|hms)\b/.test(imp.from)) {
          errors.push(
            `${rel}:${imp.line}  [10605999] .ts 不得 import ArkTS 声明模块 '${imp.from}'；请把本文件改名为 .ets`
          );
        }
      }

      // 只检查相对路径；@ohos / @kit / @hms 等系统模块不检查
      if (!imp.from.startsWith('.')) {
        continue;
      }
      const resolved = resolveModule(f, imp.from);
      if (!resolved) {
        errors.push(`${rel}:${imp.line}  无法解析模块 '${imp.from}'`);
        continue;
      }

      // 省略扩展名但解析到 .ets 的情况（含目录 index.ets），同样属 10605999
      if (isPlainTs && resolved.endsWith('.ets')) {
        errors.push(
          `${rel}:${imp.line}  [10605999] .ts 间接 import 到 ArkTS 文件 → '${imp.from}'；请把本文件改名为 .ets`
        );
        continue;
      }

      // 跨目录违规检查（PRD §5.3 SL-1 / SL-2）
      // impl 判定同时看"相对扫描根"和"绝对路径中的 /service/impl/"，
      // 后者是必需的：ohosTest 的测试必须 import impl（要 new 真实实现类），
      // 而测试替身也住在被测代码的同一层级，跨根时前者会算不准。
      const targetRel = path.relative(ROOT, resolved).replace(/\\/g, '/');
      const resolvedAbs = resolved.replace(/\\/g, '/');
      const importsImpl = targetRel.startsWith('service/impl/')
        || resolvedAbs.indexOf('/service/impl/') >= 0;
      const importsModuleRaw = /\/impl\//.test(imp.from);
      if (importsImpl || importsModuleRaw) {
        if (isInContract) {
          errors.push(`${rel}:${imp.line}  [SL-2 违规] contract/ 不得 import impl/ → ${imp.from}`);
        }
        if (isInPagesOrView) {
          errors.push(`${rel}:${imp.line}  [SL-1 违规] pages/ 与 view/ 不得 import impl/ → ${imp.from}`);
        }
      }

      // 符号存在性
      if (!imp.star) {
        const exps = exportsOf(exportCache, resolved);
        if (!exps.has('*')) {
          for (const nm of imp.names) {
            if (nm === 'default') {
              // 检查是否有 default export
              const tsrc = fs.readFileSync(resolved, 'utf8');
              if (!/export\s+default\b/.test(tsrc)) {
                errors.push(`${rel}:${imp.line}  模块 '${imp.from}' 没有 default 导出`);
              }
              continue;
            }
            if (!exps.has(nm)) {
              errors.push(`${rel}:${imp.line}  模块 '${imp.from}' 未导出符号 '${nm}'`);
            }
          }
        }
      }

      // 未使用的导入（警告）
      for (const nm of imp.names) {
        if (nm === 'default') continue;
        // 统计除 import 行以外出现次数
        const body = clean.split('\n').filter((_, idx) => idx !== imp.line - 1).join('\n');
        const re = new RegExp('\\b' + nm.replace(/\$/g, '\\$') + '\\b', 'g');
        const cnt = (body.match(re) || []).length;
        if (cnt === 0) {
          warnings.push(`${rel}:${imp.line}  导入了 '${nm}' 但未使用`);
        }
      }
    }
  }

  console.log(`扫描 ${files.length} 个 ArkTS/TS 文件`);
  console.log(`导出符号表: ${exportCache.size} 个模块`);
  if (warnings.length > 0) {
    console.log(`\n── 警告 (${warnings.length}) ──`);
    for (const w of warnings) console.log('  [WARN] ' + w);
  }
  if (errors.length > 0) {
    console.log(`\n── 错误 (${errors.length}) ──`);
    for (const e of errors) console.log('  [ERROR] ' + e);
    console.log('\n自检未通过。');
    return 1;
  }
  console.log('\n自检通过：import 路径、导入符号、跨目录约束均无问题。');
  return 0;
}

process.exit(main());
