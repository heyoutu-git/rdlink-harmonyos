#!/usr/bin/env node
/**
 * 服务错误 token 两端一致性检查（C 头文件 ↔ ArkTS 文案表）。
 *
 * 为什么需要它：
 *   `rdlink_svc_last_error()` 返回的是**机器 token**，文案在 ArkTS 侧翻译
 *   （`common/ServiceErr.ets`）。这是一个**跨语言、跨仓库层**的手工同步点：
 *   核心加了一个新失败类型，而 ArkTS 没跟上时，用户界面上就会直接冒出
 *   `signaling_xxx` 这样的裸 token。编译器和 lint **都不会报**，只有用户会看到。
 *   `core/include/rustdesk_core.h` 的文件头自己写着「两边改动必须同步」——
 *   凡是这种"靠注释维系的约定"，都应该有一条机器可跑的检查。
 *
 * 检查三个方向：
 *   ① 头文件声明了、ArkTS 没翻译   → 用户会看到裸 token（最严重）
 *   ② ArkTS 翻译了、头文件没声明   → 死代码，说明有一侧被删漏了
 *   ③ ArkTS 同一个 token 写了多次  → switch 里后面那条永远不生效（静默失效）
 *
 * ⚠️ 刻意**不**检查 Rust 侧的 `codes.rs` 常量表：它在工程目录之外
 *    （`E:/dev-tools/src/rustdesk/libs/librustdesk_core/`），写进本脚本会让
 *    `verify.js` 依赖本机绝对路径，违背它"没装 Studio 的机器也能跑"的定位。
 *    头文件是工程内的权威副本，以它为准。
 *
 * ⚠️ 两个"检查器自己失效"的防线：任一方向提取到 0 个 token 就**报错**，
 *    而不是默默通过 —— 正则失配导致"全绿"是这类脚本最危险的失败模式。
 *
 * 用法：node scripts/check-svc-tokens.js
 * 退出码：0 = 一致；1 = 存在不一致
 */

'use strict';

const fs = require('fs');
const path = require('path');

const ROOT = path.resolve(__dirname, '..');
const HEADER = path.join(ROOT, 'core', 'include', 'rustdesk_core.h');
const ERR_ETS = path.join(ROOT, 'entry', 'src', 'main', 'ets', 'common', 'ServiceErr.ets');

const problems = [];

function fail(msg) {
  problems.push(msg);
}

/** 读取头文件中「rdlink_svc_last_error() 的取值」那一节 */
function readHeaderTokens() {
  const src = fs.readFileSync(HEADER, 'utf8');
  const lines = src.split('\n');

  let start = -1;
  for (let i = 0; i < lines.length; i++) {
    if (lines[i].includes('rdlink_svc_last_error() 的取值')) {
      start = i;
      break;
    }
  }
  if (start < 0) {
    fail(`未在 ${path.relative(ROOT, HEADER)} 找到「rdlink_svc_last_error() 的取值」小节标题`);
    return [];
  }

  // 该节到函数声明前结束
  let end = lines.length;
  for (let i = start + 1; i < lines.length; i++) {
    if (lines[i].includes('rdlink_string_free')) {
      end = i;
      break;
    }
  }

  // 行格式：  ` *   core_unavailable            桩构建（静态库缺失）`
  // 排除小节里的说明文字（`* ── …` 与 `* 中文…`）：要求 token 后面至少两个空格再跟说明。
  const re = /^\s*\*\s{2,}([a-z][a-z0-9_]{3,})\s{2,}\S/;
  const tokens = [];
  for (let i = start + 1; i < end; i++) {
    const m = re.exec(lines[i]);
    if (m) tokens.push({ token: m[1], line: i + 1 });
  }
  return tokens;
}

/** 读取 ArkTS 文案表里的 `case 'token':` */
function readEtsCases() {
  const src = fs.readFileSync(ERR_ETS, 'utf8');
  const lines = src.split('\n').map((s) => s.trim());
  const cases = [];
  for (let i = 0; i < lines.length; i++) {
    const m = /^case\s+'([^']+)'\s*:/.exec(lines[i]);
    if (m) cases.push({ token: m[1], line: i + 1 });
  }
  return cases;
}

// ── 主流程 ────────────────────────────────────────────────────
console.log('服务错误 token 两端一致性（core/include/rustdesk_core.h ↔ common/ServiceErr.ets）');

const headerTokens = readHeaderTokens();
const etsCases = readEtsCases();

// 防线：任一方向为空说明提取逻辑本身失效，必须报错而不是通过
if (headerTokens.length === 0) {
  fail('从头文件提取到 0 个 token —— 提取规则可能已失配，检查的并不可信');
}
if (etsCases.length === 0) {
  fail('从 ServiceErr.ets 提取到 0 个 case —— 提取规则可能已失配，检查的并不可信');
}

const headerSet = new Set(headerTokens.map((t) => t.token));
const etsSet = new Set(etsCases.map((t) => t.token));

// ① 头文件有、ArkTS 没有
for (const t of headerTokens) {
  if (!etsSet.has(t.token)) {
    fail(`头文件第 ${t.line} 行声明了 "${t.token}"，但 ServiceErr.ets 没有对应 case（用户会看到裸 token）`);
  }
}

// ② ArkTS 有、头文件没有
for (const t of etsCases) {
  if (!headerSet.has(t.token)) {
    fail(`ServiceErr.ets 第 ${t.line} 行翻译了 "${t.token}"，但头文件未声明（死代码，或有一侧被删漏）`);
  }
}

// ③ ArkTS 内部重复
const seen = new Map();
for (const t of etsCases) {
  if (seen.has(t.token)) {
    fail(`ServiceErr.ets 的 "${t.token}" 出现在第 ${seen.get(t.token)} 与 ${t.line} 行：switch 里后面那条永远不会命中`);
  } else {
    seen.set(t.token, t.line);
  }
}

console.log(`  头文件 token ${headerTokens.length} 个 / ArkTS case ${etsCases.length} 个`);

if (problems.length === 0) {
  console.log(`✓ 两端一致（${headerSet.size} 个 token）`);
  process.exit(0);
}
console.log(`✗ 发现 ${problems.length} 处不一致：`);
for (const p of problems) {
  console.log('  · ' + p);
}
process.exit(1);
