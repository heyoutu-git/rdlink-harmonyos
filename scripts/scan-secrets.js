#!/usr/bin/env node
/**
 * 敏感信息扫描（上传前的最后一道闸门）。
 *
 * 背景：鸿蒙端会读取控制台地址、服务器 Key、以及生产环境的 IP。
 * 这些一旦进了公开仓库，历史里就再也删不干净（即便后续 filter-repo 重写，
 * 也会留下 commit 时间戳、评审记录、fork 与镜像）。所以宁可在提交前拦一次。
 *
 * 设计取舍：
 *   · **只报告，不修改**。扫描器自动改代码是危险的 —— 它会把
 *     "文档里举例的 IP" 与 "真在用的 IP" 一视同仁地删掉。
 *   · **分级**而不是一刀切。CRITICAL/HIGH 必须处理，MEDIUM 需人看一眼，INFO 只是提示。
 *   · **注释感知**。IP / 凭据字面量这类规则只在"代码部分"生效 ——
 *     文档字符串里举一个 `10.0.0.5` 是正常的，把它报成 HIGH 会让告警失去意义，
 *     进而让人习惯性忽略告警（这才是最危险的后果）。
 *     但私钥、云厂商密钥、JWT 例外：它们出现在注释里同样是真泄漏，一律按 CRITICAL 报。
 *   · **文档地址豁免**。RFC 5737（192.0.2.0/24、198.51.100.0/24、203.0.113.0/24）
 *     与 RFC 2606（example.com 等）按定义就不是真实地址，不该参与告警。
 *   · 支持行内豁免：同一行出现 `scan-allow` 即跳过。用于"这里确实需要写一个真实网段形态的
 *     测试夹具"，豁免理由留在代码里、可评审。
 *
 * 用法：
 *   node scripts/scan-secrets.js              # 扫全工程
 *   node scripts/scan-secrets.js --quiet      # 只输出 CRITICAL/HIGH
 *   node scripts/scan-secrets.js --out scripts/scan-report.txt
 *
 * 退出码：0 = 无 CRITICAL/HIGH；1 = 存在 CRITICAL/HIGH（提交门禁失败）
 */

'use strict';

const fs = require('fs');
const path = require('path');
const { spawnSync } = require('child_process');

const ROOT = path.resolve(__dirname, '..');
const argv = process.argv.slice(2);
const QUIET = argv.includes('--quiet');
const outIdx = argv.indexOf('--out');
const OUT = outIdx >= 0 ? path.resolve(ROOT, argv[outIdx + 1]) : null;

/** 文本类扩展名白名单（二进制不扫，避免误报与乱码） */
const TEXT_EXT = new Set([
  '.ets', '.ts', '.js', '.json', '.json5', '.md', '.txt', '.yml', '.yaml',
  '.cpp', '.c', '.h', '.hpp', '.cmake', '.sh', '.bat', '.cmd', '.xml',
  '.properties', '.toml', '.gitignore', '.rs', '.sql', '.csv', '.env'
]);

const SKIP_DIRS = new Set([
  'node_modules', 'oh_modules', 'build', '.git', '.hvigor', '.cxx',
  '.preview', '.idea', '.vscode', 'docs',
  // `.cache` 是 TypeScript 增量编译缓存（.tsbuildinfo），不是源码。
  // 它是一堆哈希/数字的拼接，会被"中国大陆手机号"规则整片误命中 ——
  // 实测一次跑出 10 条 MEDIUM 全是缓存。扫描器在这种噪声上喊狼来了，
  // 真命中就会被顺手忽略掉，所以必须排除。
  '.cache'
]);

const SKIP_FILES = new Set(['scan-secrets.js', 'oh-package-lock.json5']);

/** 命中即整体跳过扫描的路径片段 */
const PATH_EXEMPT = ['docs/evidence/', 'obfuscation-rules.txt'];

/**
 * IPv4 的单个八位组：只接受 0–255。
 *
 * 绝不能用 `\d{1,3}` 代替：那会把 `26.0.0.821`（DevEco 版本号）之类的
 * 版本串当成 IP 报出来。实测一次跑出 7 条 INFO 全是这种误报 ——
 * 扫描器一旦在这种噪声上喊狼来了，真命中就会被顺手忽略，等于把闸门废掉。
 */
const OCTET = '(?:25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)';

/**
 * 规则。
 *   scope: 'raw'      → 原始行（注释里出现也是泄漏，如私钥）
 *          'code'     → 仅代码部分（注释里举例不算）
 *          'both'     → 代码部分报正式级别，注释部分降为 INFO
 */
const RULES = [
  {
    level: 'CRITICAL',
    scope: 'raw',
    name: '私钥/证书块',
    re: /-----BEGIN\s+(?:RSA|EC|DSA|OPENSSH|PGP|PRIVATE)?\s*PRIVATE KEY-----/g
  },
  {
    level: 'CRITICAL',
    scope: 'raw',
    name: '云厂商长期密钥（AWS / 阿里云 / 腾讯云）',
    re: /\b(?:AKIA[0-9A-Z]{16}|LTAI[0-9A-Za-z]{12,}|AKID[A-Za-z0-9]{13,})\b/g
  },
  {
    level: 'CRITICAL',
    scope: 'raw',
    name: '大模型 API Key（sk- 前缀）',
    re: /\bsk-[A-Za-z0-9_-]{16,}\b/g
  },
  {
    level: 'CRITICAL',
    scope: 'raw',
    name: 'JWT（三段 base64url）',
    re: /\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b/g
  },
  {
    level: 'HIGH',
    scope: 'both',
    name: '凭据字段被赋了字面量',
    re: /\b(password|passwd|pwd|secret|token|api[_-]?key|access[_-]?key|app[_-]?(?:key|secret)|private[_-]?key|server[_-]?key)\s*[:=]\s*['"]([^'"\s]{6,})['"]/gi,
    /** 协议字面量不是凭据：`LoginMethod.PASSWORD = 'password'` 这类枚举必须放行 */
    filter: (m) => {
      const field = m[1].toLowerCase().replace(/[_-]/g, '');
      const value = m[2].toLowerCase().replace(/[_-]/g, '');
      const PROTOCOL_TOKENS = ['password', 'passwd', 'pwd', 'secret', 'token', 'bearer', 'oauth',
        'ldap', 'web', 'apikey', 'accesskey', 'secretkey', 'serverkey', 'privatekey'];
      return !(field === value || PROTOCOL_TOKENS.includes(value));
    }
  },
  {
    level: 'HIGH',
    scope: 'both',
    name: '内网 IP 字面量（生产/办公网段）',
    // 三个私网段各自需要的**后缀组数**不同，必须分别写全：
    //   10.x.y.z → 前缀后 3 组；192.168.x.y / 172.16-31.x.y → 前缀后 2 组。
    // 用 OCTET 而不是 \d{1,3}：后者会把 `26.0.0.821` 这类版本号误判成 IP，
    // 噪声一多，真命中就会被顺手忽略（实测踩过）。
    re: new RegExp('\\b(?:10(?:\\.' + OCTET + '){3}'
      + '|192\\.168(?:\\.' + OCTET + '){2}'
      + '|172\\.(?:1[6-9]|2\\d|3[01])(?:\\.' + OCTET + '){2})\\b', 'g')
  },
  {
    level: 'MEDIUM',
    scope: 'both',
    name: '公网 IP 字面量（确认为真实生产地址？）',
    re: new RegExp('\\b(?!10\\.|192\\.168\\.|172\\.(?:1[6-9]|2\\d|3[01])\\.|127\\.|0\\.|255\\.)'
      + '(' + OCTET + ')(?:\\.' + OCTET + '){3}\\b', 'g')
  },
  {
    level: 'MEDIUM',
    scope: 'both',
    name: '中国大陆手机号',
    re: /(?<!\d)1[3-9]\d{9}(?!\d)/g
  },
  {
    level: 'INFO',
    scope: 'both',
    name: '邮箱地址',
    re: /\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b/g
  }
];

// ─────────────────────────────────────────────────────────────
// 文档地址豁免（按定义就不是真实地址）
// ─────────────────────────────────────────────────────────────

/** RFC 5737 文档用 IPv4 段 + 常见保留段 */
const DOC_IPV4_PREFIXES = ['192.0.2.', '198.51.100.', '203.0.113.', '233.252.0.'];
/** RFC 2606 / RFC 6761 保留域名与 TLD */
const DOC_DOMAIN_SUFFIXES = [
  'example.com', 'example.org', 'example.net', 'example.edu',
  '.test', '.invalid', '.localhost', 'example'
];

function isDocAddress(hit) {
  for (const p of DOC_IPV4_PREFIXES) {
    if (hit.startsWith(p)) return true;
  }
  const lower = hit.toLowerCase();
  for (const d of DOC_DOMAIN_SUFFIXES) {
    if (d.startsWith('.')) {
      if (lower.endsWith(d)) return true;
    } else if (lower === d || lower.endsWith(`.${d}`) || lower.endsWith(`@${d}`)) {
      return true;
    }
  }
  return false;
}

// ─────────────────────────────────────────────────────────────
// 注释感知：把注释内容替换为等长空格，保留字符串字面量
// ─────────────────────────────────────────────────────────────

function blankComments(text) {
  const out = [];
  let inBlock = false;
  for (const line of text.split('\n')) {
    let res = '';
    let i = 0;
    while (i < line.length) {
      const c = line[i];
      const c2 = line[i + 1];
      if (inBlock) {
        if (c === '*' && c2 === '/') {
          inBlock = false;
          res += '  ';
          i += 2;
        } else {
          res += ' ';
          i++;
        }
        continue;
      }
      if (c === '/' && c2 === '/') {
        res += ' '.repeat(line.length - i);
        break;
      }
      if (c === '/' && c2 === '*') {
        inBlock = true;
        res += '  ';
        i += 2;
        continue;
      }
      if (c === '"' || c === "'" || c === '`') {
        const q = c;
        res += c;
        i++;
        while (i < line.length) {
          if (line[i] === '\\') {
            res += line[i];
            i++;
            if (i < line.length) {
              res += line[i];
              i++;
            }
            continue;
          }
          res += line[i];
          const done = line[i] === q;
          i++;
          if (done) break;
        }
        continue;
      }
      res += c;
      i++;
    }
    out.push(res);
  }
  return out;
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
      if (SKIP_DIRS.has(ent.name)) continue;
      walk(full, out);
    } else {
      if (SKIP_FILES.has(ent.name)) continue;
      const ext = path.extname(ent.name).toLowerCase();
      const dotfile = ent.name.startsWith('.');
      if (ext === '' && !dotfile) continue;
      if (!TEXT_EXT.has(ext) && !dotfile) continue;
      out.push(full);
    }
  }
  return out;
}

/**
 * 收集**待提交**的文件清单。
 *
 * 为什么不用全工程 walk：本脚本是"提交门禁"，判定的对象是**要进仓库的内容**。
 * 而工程目录里散落着大量被 gitignore 的本地诊断转储（hilog-*.txt / diag-*.txt /
 * crash-hilog.txt，单文件可到 80MB），它们里必然含真实 IP 与 JWT —— 那是**排障现场**，
 * 不是待发布内容。把它们算进门禁，会让门禁永远红；久而久之没人再看它的输出，
 * 真命中时也被人顺手忽略 —— 那才是真正的风险（狼来了效应）。
 *
 * 口径：`git ls-files -c -o --exclude-standard`
 *   -c 已跟踪文件 + -o 未跟踪但**未被 ignore** 的文件（= 下次 commit 的内容）
 *
 * git 不可用时退回全工程 walk（保持旧行为，不让脚本失能）。
 */
function collectFiles() {
  try {
    const r = spawnSync('git', ['ls-files', '-c', '-o', '--exclude-standard', '-z'], {
      cwd: ROOT,
      encoding: 'utf8',
      maxBuffer: 64 * 1024 * 1024
    });
    if (r.status === 0 && typeof r.stdout === 'string' && r.stdout.length > 0) {
      const out = [];
      for (const rel of r.stdout.split('\0')) {
        if (!rel) continue;
        const base = path.basename(rel);
        if (SKIP_FILES.has(base)) continue;
        const ext = path.extname(base).toLowerCase();
        const dotfile = base.startsWith('.');
        if (ext === '' && !dotfile) continue;
        if (!TEXT_EXT.has(ext) && !dotfile) continue;
        out.push(path.join(ROOT, rel));
      }
      return out;
    }
  } catch (e) {
    // git 不可用 → 退回 walk
  }
  return walk(ROOT, []);
}

function main() {
  const files = collectFiles();
  const findings = [];

  for (const f of files) {
    const rel = path.relative(ROOT, f).replace(/\\/g, '/');
    if (PATH_EXEMPT.some((p) => rel.includes(p))) continue;

    let text;
    try {
      text = fs.readFileSync(f, 'utf8');
    } catch (e) {
      continue;
    }
    if (text.indexOf('\u0000') >= 0) continue;

    const rawLines = text.split('\n');
    const codeLines = blankComments(text);

    for (let i = 0; i < rawLines.length; i++) {
      const raw = rawLines[i];
      const code = codeLines[i];
      if (raw.includes('scan-allow')) continue;

      for (const rule of RULES) {
        const targets = [];
        if (rule.scope === 'raw') {
          targets.push({ text: raw, level: rule.level });
        } else if (rule.scope === 'code') {
          targets.push({ text: code, level: rule.level });
        } else {
          targets.push({ text: code, level: rule.level });
          targets.push({ text: raw, level: 'INFO', inComment: true });
        }

        const seenOnLine = new Set();
        for (const t of targets) {
          rule.re.lastIndex = 0;
          let m;
          while ((m = rule.re.exec(t.text)) !== null) {
            if (m.index === rule.re.lastIndex) rule.re.lastIndex++;
            if (rule.filter && !rule.filter(m)) continue;
            const hit = m[0];
            if (isDocAddress(hit)) continue;
            // 注释命中的同一内容，若代码部分已报过就不重复报
            const key = `${hit}@${m.index}`;
            if (t.inComment && seenOnLine.has(key)) continue;
            if (!t.inComment) seenOnLine.add(key);
            findings.push({
              level: t.level,
              rule: rule.name + (t.inComment ? '（出现在注释中）' : ''),
              file: rel,
              line: i + 1,
              hit: hit.length > 60 ? `${hit.slice(0, 57)}...` : hit
            });
          }
          // 代码部分优先：同一行注释里相同内容不再重复
          if (!t.inComment) {
            for (const k of seenOnLine) {
              const idx = k.lastIndexOf('@');
              void idx;
            }
          }
        }
      }
    }
  }

  const order = { CRITICAL: 0, HIGH: 1, MEDIUM: 2, INFO: 3 };
  findings.sort((a, b) => order[a.level] - order[b.level] || a.file.localeCompare(b.file) || a.line - b.line);

  const count = (lv) => findings.filter((x) => x.level === lv).length;
  const lines = [];
  lines.push('RDLink HarmonyOS · 敏感信息扫描报告');
  lines.push(`扫描文件: ${files.length}`);
  lines.push(`命中: CRITICAL=${count('CRITICAL')} HIGH=${count('HIGH')} `
    + `MEDIUM=${count('MEDIUM')} INFO=${count('INFO')}`);
  lines.push('');
  const shown = QUIET ? findings.filter((x) => x.level === 'CRITICAL' || x.level === 'HIGH') : findings;
  if (shown.length === 0) {
    lines.push('未发现需要处理的内容。');
  }
  for (const x of shown) {
    lines.push(`[${x.level}] ${x.rule}`);
    lines.push(`    ${x.file}:${x.line}  →  ${x.hit}`);
  }
  const report = lines.join('\n');
  console.log(report);
  if (OUT !== null) {
    fs.writeFileSync(OUT, report + '\n', 'utf8');
    console.log(`\n报告已写入 ${path.relative(ROOT, OUT)}`);
  }

  const blocking = findings.filter((x) => x.level === 'CRITICAL' || x.level === 'HIGH');
  if (blocking.length > 0) {
    console.log(`\n存在 ${blocking.length} 处 CRITICAL/HIGH，视为提交门禁失败。`);
    return 1;
  }
  console.log('\n无 CRITICAL/HIGH 命中。');
  return 0;
}

process.exit(main());
