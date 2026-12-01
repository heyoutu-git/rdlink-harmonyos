/**
 * 对端平台 → 图标字符。
 *
 * 数据来源：会话留痕的 controlled_platform（登录 peer_info.platform，
 * 连接成功后由 finishSession 回填）。取值是核心透传的对端字符串
 * （Windows / Android / MacOS / Linux…），这里做宽松匹配：
 * 未知平台或尚未回填（null）时给中性图标，不猜具体平台。
 *
 * 两处消费方：Index.ets（首页最近连接）、AddressBookPage.ets（地址簿最近列表）。
 */
export function platformIcon(platform: string | null): string {
  if (platform === null || platform.length === 0) {
    return '🖥';
  }
  const v: string = platform.toLowerCase();
  if (v.indexOf('win') >= 0) {
    return '🪟';
  }
  if (v.indexOf('android') >= 0) {
    return '🤖';
  }
  if (v.indexOf('mac') >= 0 || v.indexOf('darwin') >= 0 || v.indexOf('ios') >= 0) {
    return '🍎';
  }
  if (v.indexOf('linux') >= 0) {
    return '🐧';
  }
  return '🖥';
}

/**
 * 列表主标题：主机名优先（桌面端最近列表同款「用户名@主机」的可读性），
 * 未回填时退回对端 ID —— ID 永远可见，不会出现无标题条目。
 */
export function peerListTitle(hostname: string | null, peerId: string): string {
  if (hostname !== null && hostname.length > 0) {
    return hostname;
  }
  return peerId;
}
