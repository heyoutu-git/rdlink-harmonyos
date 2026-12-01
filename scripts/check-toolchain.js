#!/usr/bin/env node
/*
 * HarmonyOS 工具链就绪自检。
 *
 * 存在意义：
 *   本机没有任何鸿蒙工具链时，失败信息往往来自 hvigor/CMake/链接器深处
 *   （例如 "modelVersion mismatch"、"cc not found"、"hdc not found"），
 *   排查成本很高。这个脚本把「前置条件是否齐备」提前、集中、明确地报出来，
 *   并给出每一项的修复动作。
 *
 * 它同时是**装完 DevEco 后的验收依据**：全部 ✓ 才继续往下走。
 *
 * 用法：node scripts/check-toolchain.js
 * 退出码：0 = 就绪；1 = 存在阻塞项
 */
'use strict';

const fs = require('fs');
const path = require('path');
const os = require('os');

const ROOT = path.resolve(__dirname, '..');

// ───────────────────────── 输出 ─────────────────────────
const R = [];               // { ok, level, title, detail, fix }
function ok(title, detail) { R.push({ ok: true, level: 'ok', title, detail: detail || '' }); }
function bad(title, detail, fix) { R.push({ ok: false, level: 'block', title, detail: detail || '', fix: fix || '' }); }
function warn(title, detail, fix) { R.push({ ok: false, level: 'warn', title, detail: detail || '', fix: fix || '' }); }

function exists(p) { try { return fs.existsSync(p); } catch (e) { return false; } }
function isDir(p) { try { return fs.statSync(p).isDirectory(); } catch (e) { return false; } }

/** 限深搜索文件名（避免遍历整个磁盘） */
function findIn(root, names, maxDepth) {
  const hits = [];
  const want = new Set(names.map((n) => n.toLowerCase()));
  const walk = (dir, depth) => {
    if (depth > maxDepth) return;
    let ents;
    try { ents = fs.readdirSync(dir, { withFileTypes: true }); } catch (e) { return; }
    for (const e of ents) {
      const full = path.join(dir, e.name);
      if (e.isDirectory()) {
        // 跳过明显无关的大目录，控制耗时
        if (e.name === 'node_modules' || e.name === 'oh_modules' || e.name === '.git') continue;
        walk(full, depth + 1);
      } else if (want.has(e.name.toLowerCase())) {
        hits.push(full);
      }
    }
  };
  walk(root, 0);
  return hits;
}

// ─────────────────── 1) 工具链根目录 ───────────────────
const CLT_ENV = process.env.DEVECO_CLI_CLT_PATH;
const STUDIO_ENV = process.env.DEVECO_CLI_STUDIO_PATH;

const STUDIO_CANDIDATES = [
  'C:\\Program Files\\Huawei\\DevEco Studio',
  'C:\\Program Files (x86)\\Huawei\\DevEco Studio',
  'D:\\Huawei\\DevEco Studio',
  'E:\\Huawei\\DevEco Studio',
  'D:\\DevEco Studio',
  'E:\\DevEco Studio',
  'E:\\dev-tools\\DevEco Studio',
  // 本机实装位置（自定义安装路径，非官方默认，故必须显式列出）
  'E:\\DevEcoStudio\\DevEcoStudio',
];

const CLT_CANDIDATES = [
  'C:\\command-line-tools',
  'D:\\command-line-tools',
  'E:\\command-line-tools',
  'E:\\dev-tools\\command-line-tools',
  'C:\\Program Files\\Huawei\\command-line-tools',
];

let toolRoot = '';
let toolKind = '';
if (STUDIO_ENV && isDir(STUDIO_ENV)) { toolRoot = STUDIO_ENV; toolKind = 'DevEco Studio（环境变量 DEVECO_CLI_STUDIO_PATH）'; }
else if (CLT_ENV && isDir(CLT_ENV)) { toolRoot = CLT_ENV; toolKind = 'Command Line Tools（环境变量 DEVECO_CLI_CLT_PATH）'; }
else {
  for (const c of STUDIO_CANDIDATES) {
    if (isDir(c)) { toolRoot = c; toolKind = 'DevEco Studio（默认路径探测）'; break; }
  }
  if (!toolRoot) {
    for (const c of CLT_CANDIDATES) {
      if (isDir(c)) { toolRoot = c; toolKind = 'Command Line Tools（默认路径探测）'; break; }
    }
  }
}

if (toolRoot) {
  ok('工具链根目录', `${toolRoot}\n      来源：${toolKind}`);
} else {
  bad(
    '工具链根目录未找到',
    '既没有 DEVECO_CLI_STUDIO_PATH / DEVECO_CLI_CLT_PATH 环境变量，\n' +
    '      默认候选路径也不存在。这一项不解决，后面全部无法进行。',
    '安装 DevEco Studio（≥6.1.1 或 ≥6.0.0）或 Command Line Tools（≥26.0.0），\n' +
    '      然后二选一：\n' +
    '        · DevEco Studio 装在默认目录，无需设置环境变量；\n' +
    '        · 装在他处 → 设置 DEVECO_CLI_STUDIO_PATH=<安装根>\n' +
    '          （CLT 则设 DEVECO_CLI_CLT_PATH=<解压根>）\n' +
    '      下载：https://developer.huawei.com/consumer/cn/download/ （需登录华为账号）'
  );
}

// ─────────────────── 2) SDK 与关键可执行文件 ───────────────────
let hdcPath = '';
let sdkPlatform = '';   // 期望的 modelVersion 来源
let sdkApi = '';
if (toolRoot) {
  const sdkDirs = [];
  const guessSdk = path.join(toolRoot, 'sdk');
  if (isDir(guessSdk)) sdkDirs.push(guessSdk);
  // 部分版本 SDK 在 toolRoot 下自带版本号目录
  try {
    for (const e of fs.readdirSync(toolRoot, { withFileTypes: true })) {
      if (e.isDirectory() && /^sdk$/i.test(e.name)) sdkDirs.push(path.join(toolRoot, e.name));
    }
  } catch (e) { /* 忽略 */ }

  if (sdkDirs.length === 0) {
    warn('未发现 sdk 子目录', `在 ${toolRoot} 下没有 sdk/ 目录。\n      首次启动 DevEco Studio 会自动下载 SDK；CLT 解压后应自带。`,
      '打开 DevEco Studio 完成首次配置（登录华为账号 → 自动安装 SDK），\n      或确认 CLT 解压完整。');
  } else {
    const hits = [];
    for (const d of sdkDirs) hits.push(...findIn(d, ['hdc.exe', 'hdc'], 6));
    if (hits.length > 0) {
      hdcPath = hits[0];
      ok('hdc（设备调试工具）', hdcPath);
    } else {
      warn('未在 SDK 中找到 hdc', `已扫描：${sdkDirs.join(', ')}`,
        'SDK 可能未下载完整。在 DevEco Studio 的 SDK 管理器中确认 Toolchains 已安装。');
    }

    // native 工具链（交叉编译 Rust 与 libentry.so 需要 clang / sysroot）
    const nativeHits = [];
    for (const d of sdkDirs) nativeHits.push(...findIn(d, ['clang.exe', 'clang'], 7));
    if (nativeHits.length > 0) {
      ok('Native 工具链（clang）', nativeHits[0]);
    } else {
      warn('未在 SDK 中找到 clang（native 工具链）',
        '缺少它会导致两件事都失败：\n' +
        '        · CMake 编译 libentry.so（NAPI 桥）\n' +
        '        · Rust 交叉编译 librustdesk_core.a（M0 报告里 ring 的 "cc not found" 根因）',
        '在 DevEco Studio 的 SDK 管理器中确认已安装 Native（NDK）组件。');
    }

    // Rust 交叉编译的第二个卡点：libc / openssl-sys 需要 OHOS sysroot
    const sysrootHits = [];
    for (const d of sdkDirs) sysrootHits.push(...findIn(d, ['libc.so'], 8));
    if (sysrootHits.length > 0) {
      ok('OHOS sysroot（libc.so）', sysrootHits[0]);
    } else {
      warn('未找到 OHOS sysroot（libc.so）', `已扫描：${sdkDirs.join(', ')}`,
        'Rust 侧 openssl-sys / libc 的交叉编译需要它。确认 SDK 的 Native 组件完整。');
    }

    // SDK 平台版本 → 它就是工程 modelVersion 必须等于的值（换装机版本会变）
    for (const d of sdkDirs) {
      const pkg = findIn(d, ['sdk-pkg.json'], 3)[0];
      if (!pkg) continue;
      try {
        const j = JSON.parse(fs.readFileSync(pkg, 'utf8'));
        if (j && j.data && j.data.platformVersion) {
          sdkPlatform = j.data.platformVersion;
          sdkApi = j.data.apiVersion || '';
          break;
        }
      } catch (e) { /* 解析失败当作没读到 */ }
    }
    if (sdkPlatform) {
      ok('SDK 平台版本', `HarmonyOS ${sdkPlatform}${sdkApi ? `（API ${sdkApi}）` : ''}`);
    } else {
      warn('未读到 SDK 平台版本', `已扫描：${sdkDirs.join(', ')}`, '确认 SDK 下载/解压完整。');
    }
  }
}

// ─────────────────── 3) Node / devecocli ───────────────────
const NODE_MIN = 22;
const nodeMajor = parseInt(process.versions.node.split('.')[0], 10);
if (nodeMajor >= NODE_MIN) {
  ok('Node.js 版本', `v${process.versions.node}（deveco-cli 要求 ≥${NODE_MIN}）`);
} else {
  bad('Node.js 版本过低', `当前 v${process.versions.node}，deveco-cli 要求 ≥${NODE_MIN}`,
    '安装 Node.js 22 或更高版本后重试。');
}

// devecocli：优先 PATH，其次本机已装位置
let devecocli = '';
try {
  const { execFileSync } = require('child_process');
  const which = process.platform === 'win32' ? 'where' : 'which';
  const out = execFileSync(which, ['devecocli'], { stdio: ['ignore', 'pipe', 'ignore'] }).toString();
  devecocli = out.split(/\r?\n/).find((l) => l.trim()) || '';
} catch (e) { /* 未在 PATH */ }

if (!devecocli) {
  const guess = 'C:\\Users\\ABC\\.workbuddy\\binaries\\node\\workspace\\node_modules\\@deveco\\deveco-cli\\dist\\cli.js';
  if (exists(guess)) devecocli = guess;
}
if (devecocli) {
  ok('deveco-cli', devecocli);
} else {
  warn('未发现 deveco-cli', '它是驱动 hvigor / ohpm / hdc 的统一入口，也是 AI Agent 操作鸿蒙工程的方式。',
    'npm install -g @deveco/deveco-cli@stable\n' +
    '      （本机已装在隔离目录：C:\\Users\\ABC\\.workbuddy\\binaries\\node\\workspace）');
}

// ─────────────────── 4) 工程侧必需文件 ───────────────────
const required = [
  ['build-profile.json5', '应用级构建配置'],
  ['oh-package.json5', '依赖与 modelVersion'],
  ['hvigorfile.ts', '根构建脚本'],
  ['hvigor/hvigor-config.json5', 'hvigor 版本（modelVersion）'],
  ['AppScope/app.json5', '应用元信息'],
  ['entry/build-profile.json5', '模块构建配置'],
  ['entry/hvigorfile.ts', '模块构建脚本'],
  ['entry/src/main/module.json5', '模块声明'],
];

const missingReq = required.filter(([f]) => !exists(path.join(ROOT, f)));
if (missingReq.length === 0) {
  ok('工程必需配置文件', `${required.length} 项齐全`);
} else {
  bad('工程缺少必需配置', missingReq.map(([f, d]) => `${f}（${d}）`).join('\n      '),
    '这些文件缺失时 hvigor 无法同步。可从 DevEco Studio 新建工程模板对照补齐。');
}

// hvigor wrapper：仅旧版 DevEco 在 Sync 时生成。
// DevEco Studio 26.0.0.821 的官方脚手架（devecocli create）产出的工程里
// **没有** hvigorw / hvigorw.bat / hvigor-wrapper.js —— 构建入口改由工具链自带的
// tools/hvigor/bin/hvigorw.js 提供。所以"工程内缺 wrapper"在新版下是正常的，
// 只有当工具链侧那个入口也找不到时才真正算问题。
const wrapper = ['hvigorw', 'hvigorw.bat', 'hvigor/hvigor-wrapper.js'];
const missingWrapper = wrapper.filter((f) => !exists(path.join(ROOT, f)));
const toolHvigorw = toolRoot
  ? findIn(path.join(toolRoot, 'tools', 'hvigor', 'bin'), ['hvigorw.js'], 2)[0]
  : '';
if (missingWrapper.length === 0) {
  ok('hvigor wrapper', 'hvigorw / hvigorw.bat / hvigor-wrapper.js 齐全（工程自带）');
} else if (toolHvigorw) {
  ok('hvigor 构建入口', `${toolHvigorw}\n      （工程内无 wrapper：DevEco Studio 26.0.0 官方模板同样不含，属正常形态）`);
} else {
  warn('hvigor wrapper 不完整', `缺：${missingWrapper.join(', ')}`,
    '用 DevEco Studio 打开本工程并执行一次 Sync，wrapper 会自动生成。\n' +
    '      （CLT 场景下需手动准备，或直接用 devecocli 驱动构建。）');
}

// modelVersion 一致性：三处必须相同
const mv = { 'oh-package.json5': '', 'hvigor/hvigor-config.json5': '', 'build-profile.json5': '' };
for (const f of Object.keys(mv)) {
  const p = path.join(ROOT, f);
  if (!exists(p)) continue;
  const src = fs.readFileSync(p, 'utf8');
  // 注意：json5 的 key 可带引号也可不带，两种都要支持。
  // 写成 modelVersion["']?\s*: 才是对的 —— 带引号时字符序是 modelVersion " :，
  // 若漏掉 ["']? 则永远匹配不到（本脚本初版就栽在这里，靠实跑才发现）。
  const m = /modelVersion["']?\s*:\s*["']([^"']+)["']/.exec(src);
  if (m) mv[f] = m[1];
}
const mvVals = Object.entries(mv).filter(([, v]) => v);
if (mvVals.length === 0) {
  warn('未读到 modelVersion', '三个配置文件里都没找到 modelVersion 字段。', '按 DevEco Studio 新建工程模板补齐。');
} else {
  const uniq = Array.from(new Set(mvVals.map(([, v]) => v)));
  if (uniq.length === 1) {
    ok('modelVersion 一致', `${uniq[0]}（${mvVals.length} 处声明相同）`);
    // 三处一致只是必要条件；还必须等于本机 SDK 的平台版本，否则 hvigor 拒绝同步
    if (sdkPlatform) {
      if (uniq[0] === sdkPlatform) {
        ok('modelVersion 与本机 SDK 匹配', `${uniq[0]} == SDK 平台版本 ${sdkPlatform}`);
      } else {
        bad('modelVersion 与本机 SDK 不匹配',
          `工程声明 ${uniq[0]}，本机 SDK 平台版本是 ${sdkPlatform}`,
          'hvigor 会报 "modelVersion mismatch" 并拒绝构建。\n' +
          '      不要靠猜，用官方脚手架实测抄值：\n' +
          '        devecocli create --project-path <临时目录> --app-name TplProbe\n' +
          '      再对照它的 oh-package.json5 / hvigor/hvigor-config.json5。');
      }
    }
  } else {
    bad('modelVersion 不一致', mvVals.map(([f, v]) => `${f} = ${v}`).join('\n      '),
      'modelVersion 不一致会导致 hvigor 报 "modelVersion mismatch"。\n' +
      '      三处必须与所装 DevEco Studio / CLT 版本一致。');
  }
}

// ─────────────────── 签名链路就绪度（"装真机"的前置，非编译前置）───────────────────
// 编译 / check arkts / build 都不需要签名；只有装到真机、跑 ohosTest 才需要。
// devecocli signature generate 的账号侧前置（2026-09-20 全部实测）：
//   ① 开发者实名认证 → 否则 REALNAME_REQUIRED           —— ✅ 已办结（人脸识别）
//   ② AGC 团队列表非空（硬要求 teamList.length > 0）   —— ✅ 已随实名自动出现
//   ③ 设备：AGC 云侧设备列表非空 或 本地是模拟器 → 否则 DEVICE_MISSING —— ❌ 当前唯一阻塞
//      ⚠️ USB 直连真机不算「有设备」：checkDevice 回退本地后只认 serial 以 127.0.0.1: 开头
//         （即模拟器），真机必须先在 AGC 网页把 UDID 注册进设备列表。
// 本项刻意不联网、不调 CLI，只做静态判断，避免拖慢脚本。
const stripComments = (s) => s
  .replace(/\/\*[\s\S]*?\*\//g, '')
  .replace(/(^|[^:])\/\/[^\n]*/g, '$1');

let bpRaw = '';
try { bpRaw = fs.readFileSync(path.join(ROOT, 'build-profile.json5'), 'utf8'); } catch (e) { /* 下面统一报 */ }
if (bpRaw === '') {
  bad('读不到 build-profile.json5', '工程根缺少该文件', '确认在工程根目录运行本脚本。');
} else {
  // storeFile 这个 key 只出现在 signingConfigs 里，用它判断签名是否已写入
  const hasSigning = /storeFile\s*:/.test(stripComments(bpRaw));
  const signFiles = [];
  for (const d of [path.join(ROOT, 'signature'), ROOT]) {
    if (!isDir(d)) continue;
    let ents = [];
    try { ents = fs.readdirSync(d, { withFileTypes: true }); } catch (e) { continue; }
    for (const en of ents) {
      if (en.isFile() && /\.(p12|p7b|cer|csr)$/i.test(en.name)) {
        signFiles.push(path.relative(ROOT, path.join(d, en.name)));
      }
    }
  }
  if (hasSigning && signFiles.length > 0) {
    ok('调试签名已就绪', `signingConfigs 已含 storeFile；签名材料 ${signFiles.length} 个（${signFiles.join(', ')}）`);
  } else {
    const miss = [];
    if (!hasSigning) miss.push('build-profile.json5 的 signingConfigs 仍为空');
    if (signFiles.length === 0) miss.push('工程内找不到 .p12 / .p7b 签名材料');
    warn('调试签名未生成（不影响编译，只影响装真机）', miss.join('；'),
      '生成命令：devecocli signature generate --product default\n' +
      '      账号侧前置的实测状态（2026-09-20）：\n' +
      '        ✅ 开发者实名认证 —— 已办结（个人开发者·人脸识别，即时通过）\n' +
      '        ✅ AGC 团队列表 —— 已出现（80086000310838040 何友土），随实名自动生成\n' +
      '        ❌ 设备 —— AGC 云侧仍无设备，这是当前**唯一阻塞**\n' +
      '           ⚠️ USB 直连真机**不算**有设备！CLI 本地校验只认模拟器\n' +
      '              （serial 以 127.0.0.1: 开头），真机须先到 AGC 网页注册 UDID：\n' +
      '              「证书、App ID 和 Profile」→「设备」→「添加设备」\n' +
      '              本机真机 UDID：\n' +
      '              1DA0E78AA01EE26D34020C157637F12C6D61700CB68358D4B0EF0B7352EC2261\n' +
      '      免签名替代：模拟器可跳过签名（CLI 原话 "installing HAP on an emulator,\n' +
      '      signature step can be skipped"），但需先下载镜像：devecocli emulator image download ...');
  }
}

// local.properties：由 DevEco 生成，缺失只提示
if (!exists(path.join(ROOT, 'local.properties'))) {
  warn('缺 local.properties', '它记录本机 SDK 路径，通常由 DevEco Studio 自动生成。',
    '用 DevEco Studio 打开工程并 Sync 即可生成。该文件含本机绝对路径，不应提交到版本库。');
}

// ─────────────────── 输出 ───────────────────
console.log('\n════════ HarmonyOS 工具链自检 ════════\n');
for (const r of R) {
  const mark = r.ok ? '  ✓' : (r.level === 'block' ? '  ✗' : '  !');
  console.log(`${mark} ${r.title}`);
  if (r.detail) console.log(`      ${r.detail}`);
  if (!r.ok && r.fix) console.log(`      → 修复：${r.fix}`);
  console.log('');
}

const blockers = R.filter((r) => !r.ok && r.level === 'block');
const warnings = R.filter((r) => !r.ok && r.level === 'warn');

console.log('─────────────────────────────────────');
console.log(`阻塞项 ${blockers.length} 个 · 待办项 ${warnings.length} 个`);

if (blockers.length === 0) {
  console.log('\n工具链就绪。下一步：\n');
  console.log('  devecocli check arkts          # 语法检查（比完整 build 快）');
  console.log('  devecocli build                # 编译打包 HAP');
  console.log('  devecocli device list          # 确认真机已连接（✅ HUAWEI Mate X5）');
  console.log('');
  console.log('  签名链路（登录/实名/团队均已通，只差设备）：');
  console.log('  ★ 到 AGC 网页注册真机 UDID     # 「证书、App ID 和 Profile」→「设备」→「添加设备」');
  console.log('                                 # 类型选「手机」，UDID 见上面提示；USB 直连不算');
  console.log('  devecocli signature generate   # 设备注册后执行，一次生成证书+Profile 并写入工程');
  console.log('  devecocli run                  # 安装到真机并启动（含 smoke check）');
  console.log('');
  process.exit(0);
} else {
  console.log('\n存在阻塞项，请先按上面的「修复」逐项处理。\n');
  process.exit(1);
}
