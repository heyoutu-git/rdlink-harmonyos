#!/usr/bin/env node
/**
 * 一键跑完全部离线校验。
 *
 * 存在的意义：本机没有 ArkTS 编译器，这几项检查就是我们的"编译期"替代品。
 * 分散跑容易漏（尤其是改完 UI 只跑其中一项），因此给一个统一入口。
 *
 * 各步各管一段，互不重叠：
 *   check-imports.js     import 路径可解析、符号存在、SL-1/SL-2 跨层约束、未使用导入
 *   check-contracts.js   `implements` 的接口成员是否全部落地（**含 ohosTest 的测试替身**）
 *   check-svc-tokens.js  服务错误 token 两端一致（C 头文件 ↔ ArkTS 文案表）
 *   check-csv-arity.js   手工拼接的 CSV 里「表头列数 == 数据行列数」（列漂移会静默错位）
 *   check-napi-bridge.js libentry.so 的 index.d.ts 声明与 napi_init.cpp 导出表逐名对齐
 *   logic-test/run.js    纯函数行为断言（脱敏 / 校验 / DTO 转换 / 地址解析 / 日志脱敏、CSV 转义）
 *
 * 为什么不检查 ohosTest 的 SL 约束：
 *   测试**必须** import impl（要 new 真实实现类）才算有效测试，
 *   拿 SL-1/SL-2 去约束测试目录是方向性错误。因此对 ohosTest 只做
 *   "import 能否解析、符号是否存在"，不做跨层判断。
 *
 * 用法：node scripts/verify.js
 * 退出码：0 = 全部通过；1 = 任一项失败
 */

'use strict';

const fs = require('fs');
const path = require('path');
const { spawnSync } = require('child_process');

const ETS_MAIN = path.resolve(__dirname, '..', 'entry', 'src', 'main', 'ets');
const ETS_TEST = path.resolve(__dirname, '..', 'entry', 'src', 'ohosTest', 'ets');

/** 组装检查步骤（ohosTest 存在时才纳入，避免脚手架未生成时报错） */
function buildSteps() {
  const steps = [
    {
      name: '静态 import 与跨层约束（主工程）',
      file: 'check-imports.js',
      args: [ETS_MAIN]
    }
  ];
  if (fs.existsSync(ETS_TEST)) {
    steps.push({
      name: '静态 import 可解析性（ohosTest）',
      file: 'check-imports.js',
      args: [ETS_TEST]
    });
  }
  steps.push({
    name: '接口实现完整性（主工程 + ohosTest）',
    file: 'check-contracts.js',
    args: fs.existsSync(ETS_TEST) ? [ETS_MAIN, ETS_TEST] : [ETS_MAIN]
  });
  steps.push({
    name: '服务错误 token 两端一致性（头文件 ↔ ServiceErr）',
    file: 'check-svc-tokens.js',
    args: []
  });
  steps.push({
    name: 'CSV 表头/数据行列数对齐',
    file: 'check-csv-arity.js',
    args: [ETS_MAIN]
  });
  steps.push({
    name: 'NAPI 桥声明与导出表一致性（libentry.so）',
    file: 'check-napi-bridge.js',
    args: []
  });
  steps.push({
    name: '纯逻辑行为断言',
    file: path.join('logic-test', 'run.js'),
    args: []
  });
  return steps;
}

const STEPS = buildSteps();

let failed = 0;
const t0 = Date.now();

for (const step of STEPS) {
  const target = path.join(__dirname, step.file);
  console.log(`\n${'─'.repeat(60)}`);
  console.log(`▶ ${step.name}  (${step.file})`);
  console.log('─'.repeat(60));
  const r = spawnSync(process.execPath, [target].concat(step.args), { stdio: 'inherit' });
  if (r.status !== 0) {
    failed++;
    console.log(`✗ ${step.name} 未通过（exit=${r.status === null ? 'null' : r.status}）`);
  } else {
    console.log(`✓ ${step.name} 通过`);
  }
}

const ms = Date.now() - t0;
console.log(`\n${'='.repeat(60)}`);
if (failed === 0) {
  console.log(`全部离线校验通过（${STEPS.length} 项，用时 ${ms}ms）`);
  console.log('提醒：本套检查**不能**替代 ArkTS 编译与真机验证，');
  console.log('      打包 HAP 与真机回归仍需在装有 DevEco Studio 的环境完成。');
  process.exit(0);
}
console.log(`${failed} / ${STEPS.length} 项未通过`);
process.exit(1);
