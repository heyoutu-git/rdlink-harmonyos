/**
 * 核心上报的**机器可读 token** → 用户可读文案。
 *
 * 为什么需要这一层：
 *   `rdlink_svc_last_error()` 按契约返回的是短 token（`signaling_timeout` 这类），
 *   不是给人看的句子 —— 契约这么设计是为了让文案的翻译与后续调整留在 ArkTS 侧
 *   （核心只负责"说清楚是哪一类失败"，不负责"怎么跟用户说"）。
 *   在此之前 UI 直接把裸 token 拼进提示里，用户看到的是 `signaling_handshake_failed`，
 *   既不知道发生了什么，也不知道下一步该做什么。
 *
 * 两条刻意的设计：
 *   ① **认识才翻译，不认识就原样返回**。绝不把未知 token 显示成"未知错误" ——
 *      未知 token 本身就是最有诊断价值的信息（多半是核心加了新的失败类型而这里没跟上），
 *      把它盖掉等于把线索扔掉。
 *   ② **文案只描述"发生了什么 + 该怎么办"**，不承诺"重试就行"。
 *      例如 Key 不匹配这一类，重试一万次也不会成功，必须去改配置。
 *
 *   ③ **本模块同时是"token 归属"的唯一裁决处**（`isCapabilityToken` / `isRegistrationToken`）。
 *      多个子系统共用一个 token 表时，"这句 token 该不该在这里显示"是个**读方问题** ——
 *      核心只知道"我失败了，token 是这个"，不知道谁在读。所以过滤规则放在文案层，
 *      与 token 表同源，改一处即可。
 *
 * 与核心的对应关系：`core/include/rustdesk_core.h` 的
 * 「rdlink_svc_last_error() 的取值」一节；两边改动必须同步。
 * ⚠️ 但上面 ③ 的**归属过滤**是 ArkTS 侧独有的知识，核心侧没有对应物 —— 别去头文件里找。
 */

/**
 * token → 文案。
 *
 * @param token 核心返回的 token（可能为空串、也可能是本函数不认识的取值）
 * @returns 可展示文案；空串原样返回；未知 token 原样返回
 */
export function svcErrText(token: string): string {
  if (token.length === 0) {
    return '';
  }
  switch (token) {
    // ── 核心/配置类（这几个在 M3 就在了）──
    case 'core_unavailable':
      return '核心库未加载（当前安装包缺少本地核心，功能不可用）';
    case 'not_initialized':
      return '核心尚未初始化，请重启应用';
    case 'idle':
      return '尚未开始注册';
    case 'init_failed':
      return '核心初始化失败：配置目录不可写';

    // ── 尚未实现的能力边界（不是故障，是版本限制）──
    case 'session_not_implemented':
      return '当前版本尚不支持建立远程会话';
    case 'video_not_implemented':
      return '当前版本尚不支持显示远程画面';

    // ── 画面子系统（M4-D）──
    case 'video_bind_failed':
      return '绑定视频渲染面失败';

    // ── 信令注册（M4-A）──
    // 这一组的粒度是刻意的：配置错、网络错、密钥错、服务端拒绝，四类处置方式完全不同。
    case 'signaling_server_unset':
      return '未配置 ID 服务器地址，请先在“服务器配置”里填写';
    case 'signaling_key_missing':
      return 'Key 格式不正确：应为 32 字节公钥的 base64 文本';
    case 'signaling_connect_failed':
      return '连不上 ID 服务器：请检查地址是否正确、网络是否可达';
    case 'signaling_connect_timeout':
      return '连接 ID 服务器超时：请确认服务器已启动且公网端口已映射';
    case 'signaling_handshake_failed':
      return '与服务器的密钥协商失败：Key 与服务端不匹配，请核对 Key';
    case 'signaling_timeout':
      return '与服务器失去联系：长时间未收到心跳，正在自动重连';
    case 'signaling_closed':
      return '连接被服务器关闭，正在自动重连';
    case 'signaling_protocol_error':
      return '与服务器的协议不一致：收到的消息无法解析';
    case 'signaling_uuid_mismatch':
      return '服务端记录的设备指纹与本机不一致：该 ID 可能已被占用，可在设置中重新生成 ID';
    case 'signaling_not_deployed':
      return '该设备尚未在服务端登记，请联系运维登记后再试';
    case 'signaling_rejected':
      return '服务器拒绝注册：ID 已存在或请求过于频繁';
    case 'signaling_internal':
      return '核心后台任务启动失败（应用内部错误）';

    // ── 会话建立（M4-B）──
    // 这一组同样刻意做细：用户在下一次操作里能做的事情完全不同 ——
    // 改 ID、等对端上线、去对两端 Key、还是换个网络（NAT 不兼容只能走中继）。
    // 混成一句"连接失败"，用户除了反复点重试没有别的选择。
    case 'session_id_not_exist':
      return '对方 ID 不存在：请核对 ID 是否输错';
    case 'session_peer_offline':
      return '对方不在线：请确认对方设备已开机并运行本应用';
    case 'session_key_mismatch':
      return '与本机 Key 不匹配：两端必须使用同一个服务器的同一个 Key，请核对配置';
    case 'session_key_overuse':
      return '授权设备数已超限：该 Key 绑定的设备过多，请更换 Key 或联系运维';
    case 'session_punch_failed':
      return '无法直连对方：网络环境（NAT）不兼容，可尝试使用中继连接';
    case 'session_relay_refused':
      return '对方拒绝了本次连接：请确认对方允许被控制';
    case 'session_relay_failed':
      return '中继服务器不可用：直连失败后也未能接上中继，请检查中继地址与端口';

    // ── 会话握手与登录（M4-C）──
    // 与上一组的区别：上一组是"找不到 / 连不上对端"，这一组是"连上了但没能与对方
    // 建立可通信的会话"。用户要做的动作同样彼此不同：换网络、换 Key、
    // 去对端允许连接、或去拿动态码。合并成"连接失败"会让用户只能盲目重试。
    case 'session_connect_failed':
      return '已找到对方但无法建立连接：对方可能在受限网络后，可尝试改用中继';
    case 'session_handshake_failed':
      return '与对方的加密握手失败：对方版本可能过旧。为保证安全，本应用不会降级为明文连接';
    case 'session_peer_id_mismatch':
      return '安全校验未通过：对方身份与目标 ID 不符，已中止本次连接。请勿重试，先核对服务器配置';
    case 'session_login_rejected':
      return '对方拒绝了登录：请核对连接密码；若对方需要手动接受连接，请让对方确认';
    case 'session_need_2fa':
      return '对方开启了二次验证：请输入对方设备上显示的动态验证码';

    // ── 发起连接的入参/前置状态（M4-C 的 FFI 层）──
    // 这一组不是"对端的问题"，而是"本机这次调用本身就不该发生"：
    // 参数写错、没配服务器、或上一次会话还没结束又点了一次。
    // 与前两组分开写，是因为它们**不需要排查网络与对端**，改本机状态即可。
    case 'invalid_argument':
      return '连接参数不合法：请检查对方 ID 是否为空；“仅直连”与“强制中继”不能同时开启';
    case 'session_server_unset':
      return '未获取到可用的 ID 服务器：默认使用 RDLink 云端服务无需配置；若在“服务器配置”页修改过，请检查填写是否正确';
    case 'session_already_active':
      return '已有正在进行的远程会话：请先断开当前会话再发起新的连接';

    default:
      // 见文件头设计说明 ①：未知 token 原样透出，不吞掉
      return token;
  }
}

/**
 * 该 token 是否已被本模块认识。
 *
 * 用途是**测试与自检**：核心侧新增 token 而这里没跟上时，能通过断言立刻发现，
 * 而不是等用户看到一串英文再回头查。
 */
export function isKnownSvcErrToken(token: string): boolean {
  if (token.length === 0) {
    return true;
  }
  return svcErrText(token) !== token;
}

/**
 * 该 token 描述的是「能力边界」还是「故障」。
 *
 * 为什么必须分开：能力边界（本版本没做到）与故障（本该做到却失败了）对用户是
 * **两种完全不同的处境** —— 前者重试无用，后者才值得排查。若把边界走错误通道渲染成
 * 红字 + "失败"toast，用户会去反复重试一件不可能变的事，进而怀疑网络、怀疑密码、
 * 怀疑服务器（本项目已经真实发生过：把"画面未实现"读成了"连接失败"）。
 *
 * 判据只有一条：这些能力**在代码里就是未实现的**，与运行时的网络/对端状态无关。
 */
export function isCapabilityToken(token: string): boolean {
  return token === 'session_not_implemented' || token === 'video_not_implemented';
}

/**
 * 该 token 是否属于「信令注册」这一子系统（含核心/配置类）。
 *
 * 存在的理由是一个**真实缺陷**：核心的 `rdlink_svc_last_error()` 是**一个全局槽位**，
 * 信令、会话、画面三个子系统共用它、后写者赢。而 `svcStatus()` 把它当作
 * "注册失败的原因"读取 ⇒ 只要调用过 `bindSurface`（必然写入 `video_not_implemented`），
 * 首页的注册状态旁就会显示「当前版本尚不支持显示远程画面」，**而注册其实完全正常**。
 * 实测踩过：用户据此以为"连不上是因为画面没实现"，从而去了错误的方向。
 *
 * 判据分三类，刻意不对称：
 *   · `signaling_*` 与四个核心/配置 token ⇒ 属于注册，**保留**；
 *   · **已知**但不属于注册（`session_*` / 两个 not_implemented / `invalid_argument`）
 *     ⇒ 明确的跨子系统串味，**丢弃**；
 *   · **未知** token ⇒ “不知道它属于谁”，**保留** —— 见本文件设计说明 ①，
 *     未知 token 本身就是最有诊断价值的线索，宁可显示错位也不能吞掉。
 */
export function isRegistrationToken(token: string): boolean {
  if (token.length === 0) {
    return false;
  }
  if (token.startsWith('signaling_')) {
    return true;
  }
  if (
    token === 'core_unavailable' ||
    token === 'not_initialized' ||
    token === 'idle' ||
    token === 'init_failed'
  ) {
    return true;
  }
  return !isKnownSvcErrToken(token);
}
