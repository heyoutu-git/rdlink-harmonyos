/**
 * FR-11 纯逻辑断言集（由 scripts/logic-test/run.js 驱动执行）。
 *
 * 关注点全部落在"错了会造成实际后果、且无法靠肉眼看出"的地方：
 *
 *   · 脱敏算法与控制端是否**逐分支一致** → 不一致会导致同一字段两端存的值不同；
 *   · `link_type` 未决时是否发成 `0` 而非省略 → 省略会被服务端直接拒绝；
 *   · 校验是否拦得住注定被拒的条目 → 拦不住就会在出队队列里无限重试；
 *   · CSV 注入防护 → 漏了就是打开导出文件的人中招。
 */

import { maskIp, maskAccountName, maskServerAddr, csvSafe, utf8ByteLen, isMasked } from './common/Mask';
import { msToIso, humanDuration, relativeTime, retentionCutoff, daysToMs } from './common/Time';
import { validateAddr, hostOf, portOf, DEFAULT_ID_PORT, DEFAULT_RELAY_PORT } from './common/Addr';
import { scrubSecrets, scrubUrl } from './common/Log';
import { svcErrText, isKnownSvcErrToken, isCapabilityToken, isRegistrationToken } from './common/ServiceErr';
import { LinkType, LoginAction, SessionResult, Direction, FailCategory, SessionState, failCategoryText } from './model/Enums';
import { shouldKeepFailText } from './model/Session';
import {
  accountIdToWire,
  isSafeToken,
  toLoginReportItem,
  toSessionReportItem,
  validateLoginReportItem,
  validateSessionReportItem,
  LoginReportItem,
  SessionReportItem
} from './model/Dto';
import { newLoginRecord, newSessionRecord } from './model/Records';
import type { Peer } from './model/Records';
import {
  PEER_ALIAS_MAX,
  newPeer,
  normalizeAlias,
  peerSubtitle,
  peerTitle,
  peerWithAlias,
  peerWithFav,
  peerWithGroup,
  toggleFavFlag
} from './common/PeerBook';
import { SHORTCUTS } from './model/Shortcuts';
import { readFileSync } from 'node:fs';

// ─────────────────────────────────────────────────────────────
// 迷你断言框架
// ─────────────────────────────────────────────────────────────

let passed = 0;
const failures: string[] = [];

function check(name: string, cond: boolean, detail: string = ''): void {
  if (cond) {
    passed++;
  } else {
    failures.push(detail.length > 0 ? `${name} — ${detail}` : name);
  }
}

function eq(name: string, actual: unknown, expected: unknown): void {
  const a = JSON.stringify(actual);
  const e = JSON.stringify(expected);
  check(name, a === e, `期望 ${e}，实际 ${a}`);
}

function group(title: string): void {
  console.log(`\n── ${title} ──`);
}

// ─────────────────────────────────────────────────────────────
console.log('RDLink HarmonyOS · FR-11 纯逻辑断言');
// ─────────────────────────────────────────────────────────────

group('脱敏 · IPv4');
eq('IPv4 保留前两段', maskIp('203.0.113.9'), '203.0.*.*');
eq('IPv4 幂等', maskIp(maskIp('203.0.113.9')), '203.0.*.*');
eq('已打码直接返回', maskIp('203.0.*.*'), '203.0.*.*');
eq('空串返回空', maskIp(''), '');
// 下面两个是**故意非法**的 IP 形态（前导零 / 八位组越界），验证打码器落到非 IP 分支；不可能是真实主机地址。
eq('前导零非法（走非 IP 分支）', maskIp('010.1.1.1'), '010.1.1.*'); // scan-allow 非法字面量
eq('超范围八位组非法', maskIp('999.1.1.1'), '999.1.1.*'); // scan-allow 非法字面量
eq('纯主机名无点 → 全遮蔽', maskIp('myhost'), '*');
eq('带点主机名保留前缀', maskIp('myhost.local'), 'myhost.*');
eq('host:port 形式', maskIp('198.51.100.5:21115'), '198.51.100.*');
// 回归用例：曾被误判为 IPv6 而产出 '198.51.100.5:21115::*'（与服务端不一致）
check('host:port 不得被当作 IPv6', maskIp('198.51.100.5:21115').indexOf('21115') < 0);
eq('IPv4 映射的 IPv6 按 IPv4 打码', maskIp('::ffff:198.51.100.5'), '198.51.*.*');
eq('超长段不是 IPv6', maskIp('12345:1'), '12345:1'.lastIndexOf('.') > 0 ? '' : '*');

group('脱敏 · IPv6');
eq('IPv6 保留前两组', maskIp('2001:db8:1234:5678:9abc:def0:1111:2222'), '2001:db8::*');
eq('IPv6 幂等', maskIp(maskIp('2001:db8:1234::1')), '2001:db8::*');
eq('IPv6 压缩形式', maskIp('2001:db8::1'), '2001:db8::*');

group('脱敏 · 账号名（逐分支对齐服务端）');
eq('邮箱 ≥3 字符本地部分', maskAccountName('alice@example.com'), 'a***@example.com');
// 1~2 字符本地部分是打码器的独立分支，需要最短夹具；x.com 仅为域名占位，非真实邮箱。
eq('邮箱 2 字符本地部分', maskAccountName('ab@x.com'), 'a*@x.com'); // scan-allow 占位域名
eq('邮箱 1 字符本地部分', maskAccountName('a@x.com'), '*@x.com'); // scan-allow 占位域名
eq('非邮箱多字符', maskAccountName('alice'), 'a***');
eq('非邮箱单字符', maskAccountName('a'), '*');
eq('空串', maskAccountName(''), '');
eq('账号名幂等', maskAccountName('a***@example.com'), 'a***@example.com');
eq('账号名幂等（2 字符分支）', maskAccountName('a*@x.com'), 'a*@x.com');

group('脱敏 · 服务器地址与字节长度');
eq('地址保留 scheme+host+port', maskServerAddr('https://console.example.com:21114/api/v1/login?t=x'), 'https://console.example.com:21114/...');
eq('地址无路径原样', maskServerAddr('https://console.example.com:21114'), 'https://console.example.com:21114');
eq('UTF-8 字节长度 · ASCII', utf8ByteLen('abc'), 3);
eq('UTF-8 字节长度 · 中文', utf8ByteLen('中文'), 6);
eq('UTF-8 字节长度 · 代理对', utf8ByteLen('😀'), 4);
check('isMasked 判定', isMasked('a*b') && !isMasked('abc'));

group('CSV 公式注入防护');
eq('等号开头加引号', csvSafe('=cmd|calc'), "'=cmd|calc");
eq('加号开头加引号', csvSafe('+1+1'), "'+1+1");
eq('减号开头加引号', csvSafe('-2+3'), "'-2+3");
eq('@ 开头加引号', csvSafe('@SUM(A1)'), "'@SUM(A1)");
eq('换行折叠为空格', csvSafe('a\nb'), 'a b');
eq('CRLF 折叠为空格', csvSafe('a\r\nb'), 'a b');
eq('普通文本不动', csvSafe('normal-host'), 'normal-host');
eq('空串', csvSafe(''), '');

// RFC 4180 转义（写测试时发现：只做公式注入防护的话，
// fail_reason 里一个英文逗号就会让整行列错位，且不报错）
eq('含逗号必须加双引号', csvSafe('超时, 重试3次'), '"超时, 重试3次"');
eq('含双引号必须翻倍', csvSafe('say "hi"'), '"say ""hi"""');
eq('逗号+双引号同时出现', csvSafe('a"b,c'), '"a""b,c"');
eq('仅有引号', csvSafe('"quoted"'), '"""quoted"""');
eq('无逗号引号时逐字节不变', csvSafe('no-special'), 'no-special');
// 顺序敏感性：先加公式前缀，再加引号包裹
eq('等号开头且含逗号', csvSafe('=a,b'), '"\'=a,b"');

group('字段校验 · 会话上报');
const okSession: SessionReportItem = {
  session_id: 'sess-001',
  direction: Direction.OUTBOUND as number,
  controller_id: '123456789',
  controlled_id: '987654321',
  link_type: LinkType.DIRECT as number,
  started_at: 1758300000000,
  result: SessionResult.SUCCESS as number
};
eq('合法条目无问题', validateSessionReportItem(okSession).length, 0);

const badSid: SessionReportItem = JSON.parse(JSON.stringify(okSession)) as SessionReportItem;
badSid.session_id = 'has space/and,comma';
check('非法字符的 session_id 被拒', validateSessionReportItem(badSid).length > 0);

const badDir: SessionReportItem = JSON.parse(JSON.stringify(okSession)) as SessionReportItem;
badDir.direction = 2;
check('direction=2 被拒', validateSessionReportItem(badDir).length > 0);

const badLink: SessionReportItem = JSON.parse(JSON.stringify(okSession)) as SessionReportItem;
badLink.link_type = 3;
check('link_type=3 被拒', validateSessionReportItem(badLink).length > 0);

const badTime: SessionReportItem = JSON.parse(JSON.stringify(okSession)) as SessionReportItem;
badTime.started_at = 0;
check('started_at=0 被拒', validateSessionReportItem(badTime).length > 0);

const badEnd: SessionReportItem = JSON.parse(JSON.stringify(okSession)) as SessionReportItem;
badEnd.ended_at = badEnd.started_at - 1000;
check('ended_at 早于 started_at 被拒', validateSessionReportItem(badEnd).length > 0);

const longHost: SessionReportItem = JSON.parse(JSON.stringify(okSession)) as SessionReportItem;
longHost.controlled_hostname = 'h'.repeat(129);
check('hostname 超长（>128）被拒', validateSessionReportItem(longHost).length > 0);

group('字段校验 · 登录上报');
const okLogin: LoginReportItem = {
  ts: 1758300000000,
  action: LoginAction.LOGIN as string,
  result: 0,
  device_id: 'uuid-abc'
};
eq('合法登录条目无问题', validateLoginReportItem(okLogin).length, 0);

const badAction: LoginReportItem = JSON.parse(JSON.stringify(okLogin)) as LoginReportItem;
badAction.action = 'sign_in';
check('未知 action 被拒', validateLoginReportItem(badAction).length > 0);

const badResult: LoginReportItem = JSON.parse(JSON.stringify(okLogin)) as LoginReportItem;
badResult.result = 2;
check('登录 result=2 被拒（只允许 0/1）', validateLoginReportItem(badResult).length > 0);

const badDev: LoginReportItem = JSON.parse(JSON.stringify(okLogin)) as LoginReportItem;
badDev.device_id = '';
check('device_id 为空被拒', validateLoginReportItem(badDev).length > 0);

group('account_id：本地 TEXT → 线上数字');
eq('null 转 undefined', accountIdToWire(null), undefined);
eq('空串转 undefined', accountIdToWire(''), undefined);
eq('非数字转 undefined', accountIdToWire('user-uuid'), undefined);
eq('0 转 undefined（账号 ID 从 1 起）', accountIdToWire('0'), undefined);
eq('42 转 42', accountIdToWire('42'), 42);

group('DTO 转换 · 未决字段的语义（最容易出错的一环）');
const rec = newSessionRecord('sess-9', '111', 'harmony', '222', 1758300000000, '42');
const item = toSessionReportItem(rec, 'dev-uuid');
eq('link_type 未决时发 0 而非省略', item.link_type, 0);
check('JSON 中 link_type 字段确实存在（不可省）', JSON.stringify(item).indexOf('"link_type":0') >= 0);
eq('ended_at 未决时省略', item.ended_at, undefined);
check('JSON 中不含 ended_at', JSON.stringify(item).indexOf('ended_at') < 0);
eq('account_id 映射为数字', item.account_id, 42);
eq('direction 恒为出站', item.direction, 0);
eq('IP 走线上字段名 local_ip', item.local_ip, undefined);
check('JSON 使用 local_ip 而非 local_ip_masked', JSON.stringify(item).indexOf('local_ip_masked') < 0);

const loginRec = newLoginRecord(1758300000000, LoginAction.LOGIN, 0, 'dev-uuid', '42', 'a***@x.com', 'idem-1');
const loginItem = toLoginReportItem(loginRec, 'idem-1');
eq('登录上报带幂等键', loginItem.idem_key, 'idem-1');
eq('登录上报账号名已打码', loginItem.account_name, 'a***@x.com');
eq('登录上报 result=0 成功', loginItem.result, 0);

group('isSafeToken（对齐服务端字符集）');
check('合法 token', isSafeToken('sess-1_2.3'));
check('空串非法', !isSafeToken(''));
check('空格非法', !isSafeToken('a b'));
check('斜杠非法', !isSafeToken('a/b'));
check('中文非法', !isSafeToken('会话1'));

group('时间工具');
eq('msToIso(0) 为空', msToIso(0), '');
eq('msToIso 固定 UTC', msToIso(Date.UTC(2026, 8, 20, 2, 30, 0)), '2026-09-20T02:30:00Z');
eq('humanDuration null', humanDuration(null), '—');
eq('humanDuration 秒', humanDuration(45000), '45 秒');
eq('humanDuration 分', humanDuration(125000), '2 分 5 秒');
eq('relativeTime 刚刚', relativeTime(1758300000000, 1758300000000 - 5000), '刚刚');
eq('relativeTime 分钟', relativeTime(1758300000000, 1758300000000 - 180000), '3 分钟前');
eq('daysToMs', daysToMs(1), 86400000);
eq('daysToMs 负数归零', daysToMs(-5), 0);
eq('retentionCutoff', retentionCutoff(1000000000, 1), 1000000000 - 86400000);

group('失败原因分类（脱敏文案）');
eq('对端离线', failCategoryText(FailCategory.PEER_OFFLINE), '对端离线');
eq('无失败', failCategoryText(FailCategory.NONE), '');
eq('会话已断开', failCategoryText(FailCategory.SESSION_CLOSED), '会话已断开');
eq('核心错误', failCategoryText(FailCategory.CORE_ERROR), '核心错误');
// ⚠️ **反向断言**（比正向重要）：全部 11 个分类里，**只有 NETWORK** 允许声称"网络"。
// 起因：`applyCoreSessionState` 的 CLOSED 分支曾写死 `failCategoryText(NETWORK)`，
// 而核心走到 CLOSED 有"对端关闭会话（TCP EOF）"与"读取失败"两条路径、且都不写
// fail_token ⇒ 「对端自己断了」被显示成「网络不可达」，把人引去排查网络。
// 这类"编一条指向相反方向的原因"必须能被静态钉住，否则下次加新分类时会再犯。
const netClaimers: string[] = (Object.values(FailCategory) as string[])
  .filter((c: string): boolean => failCategoryText(c as FailCategory).indexOf('网络') >= 0);
check(
  '只有 NETWORK 声称网络问题',
  netClaimers.length === 1 && netClaimers[0] === FailCategory.NETWORK,
  `实际声称网络的有 ${netClaimers.length} 个：${netClaimers.join(', ')}`
);

group('失败文案的存续（同族的第四个假信号）');
// 真机实证：自动重连成功后，标题栏仍挂着红字「会话已断开」——界面说"已断开"、实际已连上。
// 判据：只有真正的终态 CLOSED 才配保留失败原因。
eq('CLOSED 保留失败文案', shouldKeepFailText(SessionState.CLOSED), true);
check('RECONNECTING 必须清掉旧失败文案', !shouldKeepFailText(SessionState.RECONNECTING));
check('CONNECTED 必须清掉旧失败文案', !shouldKeepFailText(SessionState.CONNECTED));
check('CONNECTING 必须清掉旧失败文案', !shouldKeepFailText(SessionState.CONNECTING));
check('AUTHENTICATING 必须清掉旧失败文案', !shouldKeepFailText(SessionState.AUTHENTICATING));
check('IDLE 必须清掉旧失败文案', !shouldKeepFailText(SessionState.IDLE));
// 反向（管将来）：全部状态里**只有 CLOSED** 允许保留 —— 以后新增状态时会被这条拦住。
const keepers: string[] = (Object.values(SessionState) as string[])
  .filter((s: string): boolean => shouldKeepFailText(s as SessionState));
check(
  '只有 CLOSED 保留失败文案',
  keepers.length === 1 && keepers[0] === SessionState.CLOSED,
  `实际保留的有 ${keepers.length} 个：${keepers.join(', ')}`
);

// ─────────────────────────────────────────────────────────────
group('服务器地址校验与规范化（common/Addr）');

// —— 合法输入：规范化结果必须与核心期待的 host:port 完全一致
eq('裸主机补 ID 默认端口', validateAddr('rdlink.example.com', DEFAULT_ID_PORT).normalized, 'rdlink.example.com:21116');
eq('显式端口保留', validateAddr('rdlink.example.com:21117', DEFAULT_ID_PORT).normalized, 'rdlink.example.com:21117');
eq('中继默认端口', validateAddr('relay.example.com', DEFAULT_RELAY_PORT).normalized, 'relay.example.com:21117');
eq('大写域名归一为小写', validateAddr('RDLink.Example.COM', DEFAULT_ID_PORT).normalized, 'rdlink.example.com:21116');
eq('IPv4 带端口', validateAddr('192.0.2.10:21116', DEFAULT_ID_PORT).normalized, '192.0.2.10:21116');
eq('单标签内网主机名', validateAddr('nas', DEFAULT_ID_PORT).normalized, 'nas:21116');
eq('IPv6 带端口', validateAddr('[::1]:21116', DEFAULT_ID_PORT).normalized, '[::1]:21116');
eq('首尾空白被裁剪', validateAddr('  nas.local:21116  ', DEFAULT_ID_PORT).normalized, 'nas.local:21116');
// 回归：曾把 IPv6 规范化成裸 `::1:21116`，既可读成 IPv6 也可读成端口，核心无法消歧
eq('IPv6 保留方括号', validateAddr('[FE80::1]', DEFAULT_ID_PORT).normalized, '[fe80::1]:21116');

// —— 非法输入：每一条都对应一个真实出现过的手误
check('空串被拒', !validateAddr('', DEFAULT_ID_PORT).valid);
check('纯空白被拒', !validateAddr('   ', DEFAULT_ID_PORT).valid);
check('http:// 前缀被拒', !validateAddr('http://rdlink.example.com', DEFAULT_ID_PORT).valid);
check('https:// 前缀被拒', !validateAddr('https://rdlink.example.com:21116', DEFAULT_ID_PORT).valid);
check('带路径被拒', !validateAddr('rdlink.example.com/api', DEFAULT_ID_PORT).valid);
check('带查询串被拒', !validateAddr('a.com?x=1', DEFAULT_ID_PORT).valid);
check('含空格被拒', !validateAddr('rd link.com', DEFAULT_ID_PORT).valid);
check('裸 IPv6 有歧义被拒', !validateAddr('::1:21116', DEFAULT_ID_PORT).valid);
check('端口为 0 被拒', !validateAddr('a.com:0', DEFAULT_ID_PORT).valid);
check('端口 65535 合法', validateAddr('a.com:65535', DEFAULT_ID_PORT).valid);
check('端口 65536 被拒', !validateAddr('a.com:65536', DEFAULT_ID_PORT).valid);
check('端口非数字被拒', !validateAddr('a.com:abc', DEFAULT_ID_PORT).valid);
check('端口前导零被拒', !validateAddr('a.com:021116', DEFAULT_ID_PORT).valid);
// 回归：曾把 `a.com:` 当成"没写端口"而补默认端口放行
check('冒号后无端口被拒', !validateAddr('a.com:', DEFAULT_ID_PORT).valid);
check('方括号未闭合被拒', !validateAddr('[::1', DEFAULT_ID_PORT).valid);
check('方括号后非冒号被拒', !validateAddr('[::1]x', DEFAULT_ID_PORT).valid);
check('空方括号被拒', !validateAddr('[]', DEFAULT_ID_PORT).valid);
check('连续点被拒', !validateAddr('a..com', DEFAULT_ID_PORT).valid);
check('首点被拒', !validateAddr('.a.com', DEFAULT_ID_PORT).valid);
check('尾点被拒', !validateAddr('a.com.', DEFAULT_ID_PORT).valid);
check('标签以连字符开头被拒', !validateAddr('-a.com', DEFAULT_ID_PORT).valid);
check('标签以连字符结尾被拒', !validateAddr('a-.com', DEFAULT_ID_PORT).valid);
check('主机名含下划线被拒', !validateAddr('a_b.com', DEFAULT_ID_PORT).valid);
check('超长地址被拒', !validateAddr('a'.repeat(260), DEFAULT_ID_PORT).valid);
check('失败时 normalized 为空', validateAddr('http://x', DEFAULT_ID_PORT).normalized === '');
check('失败时给出可读原因', validateAddr('http://x', DEFAULT_ID_PORT).reason.length > 0);
check('成功时 reason 为空', validateAddr('a.com', DEFAULT_ID_PORT).reason === '');

eq('hostOf 域名', hostOf('a.com:21116'), 'a.com');
eq('hostOf 无端口', hostOf('a.com'), 'a.com');
eq('hostOf IPv6', hostOf('[::1]:21116'), '::1');
eq('portOf 常规', portOf('a.com:21116'), 21116);
eq('portOf 无端口为 0', portOf('a.com'), 0);
eq('portOf IPv6', portOf('[::1]:21117'), 21117);
eq('portOf 仅方括号为 0', portOf('[::1]'), 0);

// ─────────────────────────────────────────────────────────────
group('日志脱敏（common/Log · 凭据不入日志）');

eq('password 冒号形式', scrubSecrets('login password: abc123 ok'), 'login password: *** ok');
eq('password 等号形式', scrubSecrets('password=abc123'), 'password=***');
eq('password 带引号（JSON 片段）', scrubSecrets('{"password":"abc123","user":"tom"}'), '{"password":"***","user":"tom"}');
eq('token', scrubSecrets('token: eyJhbGciOi'), 'token: ***');
eq('server_key', scrubSecrets('server_key=AbCd+Ef/12='), 'server_key=***');
eq('长名优先（secret_key 不被 secret 截断）', scrubSecrets('secret_key: zzz'), 'secret_key: ***');
eq('大小写不敏感', scrubSecrets('PASSWORD: abc'), 'PASSWORD: ***');
// 回归：只打码 scheme 会留下真正的凭据，是"假安全感"最典型的一种
eq('Bearer 之后的凭据一并打码', scrubSecrets('Authorization: Bearer eyJhbGciOi.abc.def'), 'Authorization: ***');
eq('token scheme 同理', scrubSecrets('Authorization: token abc.def'), 'Authorization: ***');
eq('多字段同行全部打码', scrubSecrets('user=tom password=abc token=xyz'), 'user=tom password=*** token=***');

// —— 不该被误伤（误打码只是可读性下降，但也要控制）
eq('中文日志不受影响', scrubSecrets('会话留痕已落库（先写后连）: sess-abc'), '会话留痕已落库（先写后连）: sess-abc');
eq('无分隔符的词组不动', scrubSecrets('the keys are here'), 'the keys are here');
eq('前缀为标识符字符时不命中', scrubSecrets('monkey=1'), 'monkey=1');
eq('带点的键名不误伤', scrubSecrets('account.token_enc'), 'account.token_enc');
eq('中文值不被当成凭据', scrubSecrets('（Key 已配置）'), '（Key 已配置）');
eq('空串原样返回', scrubSecrets(''), '');
eq('无敏感字段原样返回', scrubSecrets('连接已建立，延迟 32ms'), '连接已建立，延迟 32ms');

eq('scrubUrl 打码 query 中的令牌', scrubUrl('/api/v1/x?token=abc&a=1'), '/api/v1/x?token=***&a=1');
eq('scrubUrl 无 query 走普通脱敏', scrubUrl('/api/v1/x'), '/api/v1/x');

// ─────────────────────────────────────────────────────────────
group('服务错误 token → 文案（common/ServiceErr · M4-A 信令注册）');
// 这一组的价值：核心给的是**机器 token**（`signaling_handshake_failed`），
// 少翻译一个，用户就会在界面上看到一串英文 —— 既不知道发生了什么，也不知道下一步做什么。
// 同时这里守住两条设计：
//   ① 未知 token 原样透出（那是最有诊断价值的信息，不能吞）；
//   ② 文案只讲"发生了什么 + 该怎么办"，不承诺"重试就行"（Key 类错误重试不会成功）。

eq('空串返回空串', svcErrText(''), '');
eq('未知 token 原样返回，不吞线索', svcErrText('signaling_brand_new_code'), 'signaling_brand_new_code');
eq('人话原样返回（因此混用 token 与 message 是安全的）', svcErrText('连接已断开'), '连接已断开');
check('isKnownSvcErrToken 认空串为已覆盖', isKnownSvcErrToken(''));
check('isKnownSvcErrToken 认未知 token 为未覆盖', !isKnownSvcErrToken('signaling_brand_new_code'));

// 全量已知 token 必须都真的被翻译 —— 防"写了 case 却忘了 return"这类静默失效。
const KNOWN_TOKENS: string[] = [
  'core_unavailable',
  'not_initialized',
  'idle',
  'init_failed',
  'session_not_implemented',
  'video_not_implemented',
  'signaling_server_unset',
  'signaling_key_missing',
  'signaling_connect_failed',
  'signaling_connect_timeout',
  'signaling_handshake_failed',
  'signaling_timeout',
  'signaling_closed',
  'signaling_protocol_error',
  'signaling_uuid_mismatch',
  'signaling_not_deployed',
  'signaling_rejected',
  'signaling_internal',
  // ── 会话建立（M4-B）──
  'session_id_not_exist',
  'session_peer_offline',
  'session_key_mismatch',
  'session_key_overuse',
  'session_punch_failed',
  'session_relay_refused',
  'session_relay_failed',

  // ── 会话握手与登录（M4-C）──
  'session_connect_failed',
  'session_handshake_failed',
  'session_peer_id_mismatch',
  'session_login_rejected',
  'session_need_2fa',

  // ── 发起连接的入参 / 前置状态（M4-C 的 FFI 层）──
  'invalid_argument',
  'session_server_unset',
  'session_already_active'
];
for (const t of KNOWN_TOKENS) {
  const text: string = svcErrText(t);
  check(`已覆盖且已翻译: ${t}`, text.length > 0 && text !== t, `得到 "${text}"`);
}

// 设计 ② 的正向断言：该指向配置的必须指向配置
check('Key 缺失 → 文案提到 Key', svcErrText('signaling_key_missing').indexOf('Key') >= 0);
check('握手失败 → 文案提到核对 Key', svcErrText('signaling_handshake_failed').indexOf('Key') >= 0);
check('服务器未配 → 文案指向配置入口', svcErrText('signaling_server_unset').indexOf('配置') >= 0);
// 反过来：只有真会自愈的两类才允许说"自动重连"
check('超时 → 说明会自动重连', svcErrText('signaling_timeout').indexOf('重连') >= 0);
check('连接被关 → 说明会自动重连', svcErrText('signaling_closed').indexOf('重连') >= 0);
check('握手失败 → 不得暗示自动重连', svcErrText('signaling_handshake_failed').indexOf('重连') < 0);
// 版本边界不是故障：这两类文案里不能出现"失败"字样，否则会被误报成 bug
check(
  '未实现类不写成故障',
  svcErrText('session_not_implemented').indexOf('失败') < 0 &&
    svcErrText('video_not_implemented').indexOf('失败') < 0
);

// ── isCapabilityToken：UI 靠它把"版本限制"与"真故障"分流 ──
// 反向用例比正向更重要：真故障若被判成能力边界，就会被静默降级成一句灰字提示，
// 用户再也看不到红字错误 —— 那是比"把限制读成故障"更严重的假信号。
check('能力边界: video_not_implemented', isCapabilityToken('video_not_implemented'));
check('能力边界: session_not_implemented', isCapabilityToken('session_not_implemented'));
check('真故障不得判成能力边界: session_login_rejected', !isCapabilityToken('session_login_rejected'));
check('真故障不得判成能力边界: session_punch_failed', !isCapabilityToken('session_punch_failed'));
check('真故障不得判成能力边界: signaling_timeout', !isCapabilityToken('signaling_timeout'));
check('空串不是能力边界', !isCapabilityToken(''));
check('未知 token 不是能力边界', !isCapabilityToken('session_not_implemented_v2'));
// 能力边界必须**已翻译**：否则 UI 会在黑屏中央原样晒出裸 token
for (const t of ['video_not_implemented', 'session_not_implemented']) {
  check(`能力边界文案已翻译: ${t}`, svcErrText(t) !== t);
}

// ── isRegistrationToken：挡住核心"全局 last_error"的跨子系统串味 ──
// 背景：核心的 rdlink_svc_last_error() 是一个全局槽位，三个子系统共用、后写者赢。
// svcStatus() 把它当"注册失败原因"读 ⇒ 调过 bindSurface 后，首页会显示
// 「当前版本尚不支持显示远程画面」，而注册完全正常（实测踩过）。
check('注册类: signaling_timeout', isRegistrationToken('signaling_timeout'));
check('注册类: signaling_handshake_failed', isRegistrationToken('signaling_handshake_failed'));
check('注册类: core_unavailable', isRegistrationToken('core_unavailable'));
check('注册类: init_failed', isRegistrationToken('init_failed'));
// ★ 这条就是真缺陷本身：画面 token **不得**出现在注册状态里
check('画面 token 不得混入注册状态', !isRegistrationToken('video_not_implemented'));
check('会话 token 不得混入注册状态', !isRegistrationToken('session_not_implemented'));
check('登录类 token 不得混入注册状态', !isRegistrationToken('session_login_rejected'));
check('入参类 token 不得混入注册状态', !isRegistrationToken('invalid_argument'));
check('空串不是注册 token', !isRegistrationToken(''));
// 未知 token 必须**保留**：不知道它属于谁时，宁可显示错位也不能吞掉线索（设计说明 ①）
check('未知 signaling 前缀 token 保留', isRegistrationToken('signaling_brand_new_code'));
check('未知无前缀 token 保留（不吞线索）', isRegistrationToken('brand_new_code'));

// ── 会话建立（M4-B）：这一组的每条文案都必须指向一个**具体动作** ──
// 打洞失败是最容易被写成"连接失败，请重试"的地方，而实际上：
// ID 错了要改 ID、对端关机会等、Key 不对要改配置、NAT 不兼容只能走中继 ——
// 四件事没有任何一件能靠重试解决。所以逐条钉住"文案里出现了那个关键词"。
check('ID 不存在 → 指向核对 ID', svcErrText('session_id_not_exist').indexOf('ID') >= 0);
check('对端离线 → 说明对方要开机', svcErrText('session_peer_offline').indexOf('在线') >= 0);
check('Key 不匹配 → 指向核对 Key', svcErrText('session_key_mismatch').indexOf('Key') >= 0);
check('Key 超限 → 指向换 Key', svcErrText('session_key_overuse').indexOf('Key') >= 0);
check('打洞失败 → 给出中继这条退路', svcErrText('session_punch_failed').indexOf('中继') >= 0);
check('中继被拒 → 指向对方的允许开关', svcErrText('session_relay_refused').indexOf('拒绝') >= 0);
check('中继不可用 → 指向中继地址', svcErrText('session_relay_failed').indexOf('中继') >= 0);
// 设计 ② 的负向断言：会话建立**不会自愈**，这一组一个都不许说"自动重连"
for (const t of [
  'session_id_not_exist',
  'session_peer_offline',
  'session_key_mismatch',
  'session_key_overuse',
  'session_punch_failed',
  'session_relay_refused',
  'session_relay_failed',
  'session_connect_failed',
  'session_handshake_failed',
  'session_login_rejected',
  'session_need_2fa'
]) {
  check(`会话建立失败不暗示自动重连: ${t}`, svcErrText(t).indexOf('重连') < 0);
}

// ── 会话握手与登录（M4-C）的语义断言 ──
// 这一组的共同点：**都发生在"链路已经通了"之后**。文案必须让用户能区分
// "网络问题"（会自愈）与"需要去改的东西"（改密码 / 换网络 / 拿动态码）。
check(
  '身份不符 → 指明是安全事件且不要重试',
  svcErrText('session_peer_id_mismatch').indexOf('安全') >= 0 &&
    svcErrText('session_peer_id_mismatch').indexOf('重试') >= 0
);
check(
  '握手失败 → 说明不降级明文（这点必须让用户知道）',
  svcErrText('session_handshake_failed').indexOf('明文') >= 0
);
check(
  '登录被拒 → 指向核对密码',
  svcErrText('session_login_rejected').indexOf('密码') >= 0
);
check(
  '需要二次验证 → 指向动态码，且**不得**说成密码问题',
  svcErrText('session_need_2fa').indexOf('动态') >= 0 &&
    svcErrText('session_need_2fa').indexOf('密码') < 0
);
check(
  '连不上对端 → 给出中继这条退路',
  svcErrText('session_connect_failed').indexOf('中继') >= 0
);

// ── 快捷键表（FR-03-11）的静态合法性断言 ──
// 快捷键"按了没反应"最难肉眼排查：核心 on_control_key 对不认识的名字**静默丢弃**。
// 这里把 input.rs control_key_message 的合法名字表复刻为常量，逐条校验
// SHORTCUTS 的 mods / key —— 名字写错在这层就会被拦住，不用等到真机。
group('快捷键 · 名称合法性（对照核心 input.rs KEY_MAP）');

/**
 * `control_key_enum` 合法名字的镜像表。
 *
 * ⚠️ 为什么是手抄的、为什么必须两边一起改：
 *   手抄的理由和 `check-svc-tokens.js` 头部写的一样 —— 那条路刻意不去读工程外
 *   的 Rust 源码，否则 `verify.js` 就得依赖本机绝对路径，违背它「没装 Studio 的
 *   机器也能跑」的定位。**代价是这张表会静默漂移。**
 *
 *   实锤一次（2026-09-28）：核心补了 `"printscreen"` 这一格（UI 之前没有这个键，
 *   报文在手机侧就被丢掉），但忘了同步这里，于是守卫反过来把**正确**的 UI 配置
 *   判成非法、把漏改的那一行放过。守卫失灵比没有守卫更危险。
 *
 * 收敛办法在下面 `readCoreControlKeys()`：装了 rustdesk fork 的机器上会实测一遍
 * 镜像与源是否一致，不一致直接判失败，把漂移变成硬错误；找不到源就退回这张表，
 * 保持可移植性。改 `input.rs` 的 control_key_enum 时，这里必须同步。
 */
const MIRROR_CONTROL_KEYS: string[] = [
  'backspace', 'enter', 'esc', 'tab', 'delete', 'home', 'end', 'pageup', 'pagedown',
  'up', 'down', 'left', 'right', 'ctrl', 'alt', 'shift', 'win', 'capslock',
  'printscreen',
  'f1', 'f2', 'f3', 'f4', 'f5', 'f6', 'f7', 'f8', 'f9', 'f10', 'f11', 'f12'
];

/**
 * 从 rustdesk fork 里**实测** `control_key_enum` 的键名；找不到就返回 null。
 *
 * 只在装了 fork 的机器上生效，位置与 `scripts/build-core.sh` 的默认值一致。
 */
function readCoreControlKeys(): string[] | null {
  const src = process.env['RDLINK_RUSTDESK_SRC'] || 'E:/dev-tools/src/rustdesk';
  const file = src + '/libs/librustdesk_core/src/input.rs';
  let text: string;
  try {
    text = readFileSync(file, 'utf8');
  } catch (e) {
    return null;
  }
  const start = text.indexOf('fn control_key_enum');
  if (start < 0) return null;
  // 只取这个函数体（到下一个 `\nfn ` 为止），避免 match 到别处的同名模式
  const end = text.indexOf('\nfn ', start + 1);
  const body = end > start ? text.substring(start, end) : text.substring(start);
  const names: string[] = [];
  const re = /"([a-z][a-z0-9_]*)"\s*=>/g;
  let m: RegExpExecArray | null;
  while ((m = re.exec(body)) !== null) {
    if (names.indexOf(m[1]) < 0) names.push(m[1]);
  }
  // 正则失配导致"全绿"是这类脚本最危险的失败模式，提取到 0 个就当没读到
  return names.length === 0 ? null : names;
}

const coreControlKeys = readCoreControlKeys();
if (coreControlKeys === null) {
  console.log('  · 未找到核心 input.rs（RDLINK_RUSTDESK_SRC），跳过镜像一致性比对；');
  console.log('    装了 rustdesk fork 的机器上会自动开启这项。');
} else {
  const missing = coreControlKeys.filter((k) => MIRROR_CONTROL_KEYS.indexOf(k) < 0);
  const extra = MIRROR_CONTROL_KEYS.filter((k) => coreControlKeys.indexOf(k) < 0);
  check(
    `镜像表与核心 control_key_enum 完全一致（实测从 ${coreControlKeys.length} 个名字）`,
    missing.length === 0 && extra.length === 0,
    missing.length > 0
      ? `镜像漏了：${missing.join(', ')}`
      : `镜像多出核心没有的：${extra.join(', ')}`
  );
}

const VALID_CONTROL_KEYS: string[] = MIRROR_CONTROL_KEYS;
check('快捷键表非空且 ≥ 30 项', SHORTCUTS.length >= 30, `实际 ${SHORTCUTS.length} 项`);
for (const s of SHORTCUTS) {
  check(
    `快捷键 ${s.name} 的修饰键全部合法`,
    s.mods.length > 0 ? s.mods.every((m: string) => VALID_CONTROL_KEYS.indexOf(m) >= 0) : true,
    JSON.stringify(s.mods)
  );
  check(
    `快捷键 ${s.name} 的主键合法`,
    // 单字符 = Unicode 字面字符；多字符必须在 ControlKey 表里
    s.key.length === 1 || VALID_CONTROL_KEYS.indexOf(s.key) >= 0,
    `key="${s.key}"`
  );
  check(`快捷键 ${s.name} 有显示名`, s.name.length > 0);
}
// Ctrl+Alt+Del 必须存在且主键是 delete（错写成 del / forwarddelete 会被核心丢弃）
const cad = SHORTCUTS.find((s) => s.name === 'Ctrl+Alt+Del');
check('Ctrl+Alt+Del 存在且主键为 delete', cad !== undefined && cad.key === 'delete');

// ─────────────────────────────────────────────────────────────
// 地址簿（0.5.01）：字段级合并 —— 最易写出"顺手清空别的字段"的 bug
// ─────────────────────────────────────────────────────────────
group('地址簿 · peer 字段级合并');

const basePeer: Peer = {
  peer_id: '123456789',
  alias: '张三的办公机',
  hostname: 'WIN-ABCD',
  platform: 'Windows 11',
  username: 'zhangsan',
  password_enc: new Uint8Array([1, 2, 3]),
  pwd_iv: new Uint8Array([4, 5, 6]),
  group_id: 7,
  is_fav: 1,
  last_connected_at: 1700000000000,
  created_at: 1600000000000
};

const favOff = peerWithFav(basePeer, 0);
check('改收藏态不动备注', favOff.alias === '张三的办公机');
check('改收藏态不动分组', favOff.group_id === 7);
check('改收藏态不动主机名/平台/账号', favOff.hostname === 'WIN-ABCD' && favOff.platform === 'Windows 11' && favOff.username === 'zhangsan');
check('改收藏态不动密码密文与 IV', favOff.password_enc === basePeer.password_enc && favOff.pwd_iv === basePeer.pwd_iv);
check('改收藏态不动 created_at/last_connected_at', favOff.created_at === 1600000000000 && favOff.last_connected_at === 1700000000000);
check('收藏态被置为 0', favOff.is_fav === 0);
check('改收藏态返回新对象（不就地改）', favOff !== basePeer);
check('原对象收藏态未被就地改写', basePeer.is_fav === 1);

const aliasChanged = peerWithAlias(basePeer, '李四的笔记本');
check('改备注不动收藏态', aliasChanged.is_fav === 1);
check('改备注不动分组', aliasChanged.group_id === 7);
check('改备注值生效', aliasChanged.alias === '李四的笔记本');
check('改备注返回新对象', aliasChanged !== basePeer);
check('清空备注（显式 null）可写入', peerWithAlias(basePeer, null).alias === null);

const groupChanged = peerWithGroup(basePeer, 9);
check('改分组不动备注', groupChanged.alias === '张三的办公机');
check('改分组不动收藏态', groupChanged.is_fav === 1);
check('改分组值生效', groupChanged.group_id === 9);
check('移出分组（null）可写入', peerWithGroup(basePeer, null).group_id === null);

eq('收藏态取反 0→1', toggleFavFlag(0), 1);
eq('收藏态取反 1→0', toggleFavFlag(1), 0);
eq('收藏态取反：非 0/1 的脏值按未收藏处理', toggleFavFlag(2), 1);

group('地址簿 · 备注规范化');
eq('空串归一为 null', normalizeAlias(''), null);
eq('纯空白归一为 null', normalizeAlias('   \t '), null);
eq('去首尾空白', normalizeAlias('  张三的机器  '), '张三的机器');
eq('超长备注截断到上限', normalizeAlias('x'.repeat(200)).length, PEER_ALIAS_MAX);
eq('未超长备注原样保留', normalizeAlias('abc'), 'abc');

group('地址簿 · 新建记录初始态');
const np = newPeer('987654321', 1700000000000);
eq('新记录未收藏', np.is_fav, 0);
eq('新记录无备注', np.alias, null);
eq('新记录无分组', np.group_id, null);
eq('新记录 created_at 取传入值', np.created_at, 1700000000000);
eq('新记录 peer_id 取传入值', np.peer_id, '987654321');
check('新记录不含密码明文', np.password_enc === null && np.pwd_iv === null);

group('地址簿 · 列表标题/副标题');
eq('有备注时标题用备注', peerTitle(basePeer), '张三的办公机');
eq('无备注有主机名时标题用主机名', peerTitle({ ...basePeer, alias: null }), 'WIN-ABCD');
eq('都无时标题退回 ID', peerTitle({ ...basePeer, alias: null, hostname: null }), '123456789');
check('有备注时副标题不再重复主机名', peerSubtitle(basePeer, 1700000000000).indexOf('WIN-ABCD') < 0);
check('无备注时副标题带主机名', peerSubtitle({ ...basePeer, alias: null }, 1700000000000).indexOf('WIN-ABCD') >= 0);
check('副标题含平台与账号', peerSubtitle(basePeer, 1700000000000).indexOf('Windows 11') >= 0 && peerSubtitle(basePeer, 1700000000000).indexOf('zhangsan') >= 0);

// ─────────────────────────────────────────────────────────────
console.log(`\n${'='.repeat(56)}`);
if (failures.length === 0) {
  console.log(`全部通过：${passed} 项断言`);
  process.exit(0);
}
console.log(`通过 ${passed} / 失败 ${failures.length}`);
for (const f of failures) {
  console.log('  [FAIL] ' + f);
}
process.exit(1);
