/**
 * 地址簿（peer 表）纯逻辑助手。
 *
 * 为什么单独成文件：地址簿涉及三处写入路径（首页星标、首页"添加到地址簿"、
 * 地址簿页编辑/批量操作），每处都要"只改要改的字段、其余原样保留"。
 * 这类**字段级合并**最容易写出"顺手把别的字段清空"的 bug，而它在线下
 * 看不出来、只有真机上备注/分组凭空消失才暴露 —— 所以抽成纯函数，
 * 让 logic-test 能逐字段断言。
 *
 * 铁律：
 *   ① upsert 用 `ON_CONFLICT_REPLACE`，是**整行替换**语义 ——
 *      所以写入前必须把读出来的旧行原样带回，只改目标字段；
 *   ② `alias`（备注）是用户资产，任何路径都不得在未被显式要求时清空；
 *   ③ 收藏态 `is_fav` 只有 0/1 两态。
 *
 * 本文件零平台依赖（不 import @kit.*），可被 scripts/logic-test 直接取用。
 */

import type { Peer } from '../model/Records';
import { relativeTime } from './Time';

/** 备注（alias）最大长度：超长截断，防单条备注把列表撑爆 */
export const PEER_ALIAS_MAX: number = 40;

/** 收藏上限：防列表无限膨胀（超限提示，不静默丢弃） */
export const PEER_FAV_LIMIT: number = 16;

/** 备注规范化：去空白；空串归一为 null（库里存 NULL，不存空串） */
export function normalizeAlias(raw: string): string | null {
  const t: string = raw.trim();
  if (t.length === 0) {
    return null;
  }
  if (t.length > PEER_ALIAS_MAX) {
    return t.substring(0, PEER_ALIAS_MAX);
  }
  return t;
}

/** 新建一条 peer 记录（加入地址簿时的初始态：未收藏、未分组、无备注） */
export function newPeer(peerId: string, nowMs: number): Peer {
  return {
    peer_id: peerId,
    alias: null,
    hostname: null,
    platform: null,
    username: null,
    password_enc: null,
    pwd_iv: null,
    group_id: null,
    is_fav: 0,
    last_connected_at: null,
    created_at: nowMs
  };
}

/**
 * 仅切换收藏态，其余字段原样保留。
 *
 * ⚠️ 不能就地改传入对象再 return —— ArkUI 的 @State 观测的是引用，
 * 就地改会绕过观测导致界面不刷新。这里一律返回**新对象**。
 */
export function peerWithFav(p: Peer, isFav: number): Peer {
  return {
    peer_id: p.peer_id,
    alias: p.alias,
    hostname: p.hostname,
    platform: p.platform,
    username: p.username,
    password_enc: p.password_enc,
    pwd_iv: p.pwd_iv,
    group_id: p.group_id,
    is_fav: isFav === 1 ? 1 : 0,
    last_connected_at: p.last_connected_at,
    created_at: p.created_at
  };
}

/** 仅改备注（alias）。传 null 表示清空备注（用户显式清空才允许） */
export function peerWithAlias(p: Peer, alias: string | null): Peer {
  return {
    peer_id: p.peer_id,
    alias: alias,
    hostname: p.hostname,
    platform: p.platform,
    username: p.username,
    password_enc: p.password_enc,
    pwd_iv: p.pwd_iv,
    group_id: p.group_id,
    is_fav: p.is_fav,
    last_connected_at: p.last_connected_at,
    created_at: p.created_at
  };
}

/** 仅改分组（group_id）。传 null 表示移出分组 */
export function peerWithGroup(p: Peer, groupId: number | null): Peer {
  return {
    peer_id: p.peer_id,
    alias: p.alias,
    hostname: p.hostname,
    platform: p.platform,
    username: p.username,
    password_enc: p.password_enc,
    pwd_iv: p.pwd_iv,
    group_id: groupId,
    is_fav: p.is_fav,
    last_connected_at: p.last_connected_at,
    created_at: p.created_at
  };
}

/** 收藏态取反：0 ↔ 1 */
export function toggleFavFlag(isFav: number): number {
  return isFav === 1 ? 0 : 1;
}

/**
 * 列表主标题：**备注优先**。
 *
 * 用户给设备起备注的目的就是"一眼认出这是谁的机器"，所以备注的优先级
 * 高于主机名 —— 主机名往往是 "WIN-XXXX" 这类随机串，认不出人。
 */
export function peerTitle(p: Peer): string {
  if (p.alias !== null && p.alias.length > 0) {
    return p.alias;
  }
  if (p.hostname !== null && p.hostname.length > 0) {
    return p.hostname;
  }
  return p.peer_id;
}

/** 副标题：备注存在时，主标题让给备注，副标题退回 ID / 平台 */
export function peerSubtitle(p: Peer, nowMs: number): string {
  const parts: string[] = [];
  if (p.alias === null || p.alias.length === 0) {
    // 没有备注时，副标题才承担"这台是谁"的补充信息
    if (p.hostname !== null && p.hostname.length > 0) {
      parts.push(p.hostname);
    }
  }
  if (p.platform !== null && p.platform.length > 0) {
    parts.push(p.platform);
  }
  if (p.username !== null && p.username.length > 0) {
    parts.push(p.username);
  }
  if (p.last_connected_at !== null && p.last_connected_at > 0) {
    parts.push(`最近 ${relativeTime(nowMs, p.last_connected_at)}`);
  }
  if (parts.length === 0) {
    return p.peer_id;
  }
  return parts.join(' · ');
}
