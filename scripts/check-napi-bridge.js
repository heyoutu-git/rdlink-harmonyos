#!/usr/bin/env node
/**
 * NAPI 桥一致性校验：libentry.so 的「ArkTS 类型声明」与「C++ 导出表」必须一一对应。
 *
 * ── 为什么必须有这项检查（编译器管不到）────────────────────────────
 *   ArkTS 侧看到的是 entry/src/main/cpp/types/libentry/index.d.ts，
 *   而真正的导出发生在 napi_init.cpp 的 napi_property_descriptor desc[] 里。
 *   两份清单不一致时：
 *     · d.ts 多声明 → ArkTS **编译通过**，运行期拿到 undefined，调用即抛
 *       "xxx is not a function"。这是最难查的一类：类型系统说它有，运行时没有。
 *     · cpp 多导出 → 纯冗余，不报错，ArkTS 侧永远看不到。
 *   编译器两边都不会提示，所以只能在校验期锁住。
 *
 *   CoreBridgeImpl.ets 里那句 `import core from 'libentry.so'` 之所以能编译，
 *   靠的正是 index.d.ts；一旦它和 cpp 脱节，CI 全绿而真机一调就崩。
 *
 * ── 判定规则（两侧名字集合必须完全相等）──────────────────────────
 *   d.ts:  /^export const (\w+)\s*:/gm
 *   cpp :  `napi_property_descriptor desc[] = { ... };` 块内的 {"name", ...}
 *
 *   解析依据是这两处的固定写法。写法变了就**报错退出**，绝不静默判成
 *   "一侧为空"——那会把不一致伪装成一致（本项目的 CSV 校验器也遵循同一条原则）。
 *
 * 用法：node scripts/check-napi-bridge.js [项目根]
 * 退出码：0 = 两侧一致；1 = 不一致或解析失败
 */

'use strict';

const fs = require('fs');
const path = require('path');

const ROOT = process.argv[2] ? path.resolve(process.argv[2]) : path.resolve(__dirname, '..');

const DTS = path.join(ROOT, 'entry', 'src', 'main', 'cpp', 'types', 'libentry', 'index.d.ts');
const CPP = path.join(ROOT, 'entry', 'src', 'main', 'cpp', 'napi_init.cpp');

function die(msg) {
  console.error(`\n✗ ${msg}\n`);
  process.exit(1);
}

function readOrDie(p, what) {
  if (!fs.existsSync(p)) {
    die(`找不到${what}：${p}`);
  }
  return fs.readFileSync(p, 'utf8');
}

/** d.ts 侧：export const NAME: ... —— 只认顶层导出的 const 声明 */
function parseDts(src) {
  const names = [];
  const re = /^export const (\w+)\s*:/gm;
  let m;
  while ((m = re.exec(src)) !== null) {
    names.push(m[1]);
  }
  return names;
}

/** cpp 侧：导出表块内的 {"name", ...} */
function parseCpp(src) {
  const OPEN = 'napi_property_descriptor desc[] = {';
  const start = src.indexOf(OPEN);
  if (start < 0) {
    die('在 napi_init.cpp 里找不到导出表（napi_property_descriptor desc[] = {）。\n' +
        '  该表是本次校验的解析依据；如果它被改名或改写，请同步更新本脚本。\n' +
        '  不能默认"没有导出"——那会把问题伪装成通过。');
  }
  // 表内每一行以 "}," 结尾，整表以 "};" 收尾，故第一个 "};" 就是表尾
  const end = src.indexOf('};', start);
  if (end < 0) {
    die('napi_init.cpp 的导出表未正常结束（找不到 "};"），无法可靠解析。');
  }
  const block = src.slice(start, end);
  const names = [];
  const re = /\{\s*"(\w+)"/g;
  let m;
  while ((m = re.exec(block)) !== null) {
    names.push(m[1]);
  }
  if (names.length === 0) {
    die('napi_init.cpp 的导出表被解析为 0 项，这几乎一定是解析失效而非真的没有导出。');
  }
  return names;
}

const dtsNames = parseDts(readOrDie(DTS, '类型声明文件'));
const cppNames = parseCpp(readOrDie(CPP, 'NAPI 实现文件'));

if (dtsNames.length === 0) {
  die(`${DTS} 里没有解析到任何 "export const X:" 声明，解析失效。`);
}

const dtsSet = new Set(dtsNames);
const cppSet = new Set(cppNames);

const onlyDts = dtsNames.filter((n) => !cppSet.has(n));
const onlyCpp = cppNames.filter((n) => !dtsSet.has(n));

// 重复项单独报：同一名字写两次时，后一项会覆盖前一项，属隐患
const dupDts = dtsNames.filter((n, i) => dtsNames.indexOf(n) !== i);
const dupCpp = cppNames.filter((n, i) => cppNames.indexOf(n) !== i);

console.log('NAPI 桥一致性 · index.d.ts ↔ napi_init.cpp');
console.log(`  d.ts 声明 ${dtsNames.length} 项 / cpp 导出 ${cppNames.length} 项`);

let bad = false;

if (onlyDts.length > 0) {
  bad = true;
  console.log('');
  console.log('  ✗ d.ts 声明了、但 cpp 未导出（运行期会得到 undefined，调用即抛 "is not a function"）：');
  for (const n of onlyDts) {
    console.log(`      · ${n}`);
  }
}

if (onlyCpp.length > 0) {
  bad = true;
  console.log('');
  console.log('  ✗ cpp 导出了、但 d.ts 未声明（ArkTS 侧永远看不到，属冗余或漏声明）：');
  for (const n of onlyCpp) {
    console.log(`      · ${n}`);
  }
}

if (dupDts.length > 0 || dupCpp.length > 0) {
  bad = true;
  console.log('');
  if (dupDts.length > 0) {
    console.log(`  ✗ d.ts 存在重复声明：${Array.from(new Set(dupDts)).join(', ')}`);
  }
  if (dupCpp.length > 0) {
    console.log(`  ✗ cpp 导出表存在重复项：${Array.from(new Set(dupCpp)).join(', ')}`);
  }
}

if (bad) {
  console.log('');
  console.log('  修法：让两份清单名字完全一致。native 侧改了属性表，就同步 index.d.ts，反之亦然。');
  console.log('');
  process.exit(1);
}

console.log(`  ✓ 两侧完全一致（${dtsNames.length} 个导出）`);
console.log('');
process.exit(0);
