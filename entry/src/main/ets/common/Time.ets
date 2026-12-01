/**
 * 时间工具。
 *
 * 单独成文件的原因：这些函数是纯逻辑、被多处复用（导出、日志、UI 展示），
 * 且是**可以在没有真机的情况下被单测覆盖**的部分（见 scripts/logic-test）。
 * 把它们塞在某个 ServiceImpl 里会连带把 @kit.* 依赖引进来，导致无法离线测试。
 */

/** 一天的毫秒数 */
export const DAY_MS: number = 24 * 60 * 60 * 1000;

/**
 * 毫秒时间戳 → ISO 8601（UTC，形如 `2026-09-20T02:30:00Z`）。
 *
 * 为什么固定 UTC 而不按本地时区：
 *   导出文件可能被跨时区的人打开（运维在北京、审计在上海、监管方在别处），
 *   本地时区呈现会让"这条记录到底几点"产生歧义。统一 UTC 并在列名体现
 *   （`started_iso` 与 `started_at` 并列），需要本地时间时由阅读者自行换算。
 *
 * 为什么不直接用 `new Date(ms).toISOString()`：
 *   该 API 在部分 ArkTS 运行时版本上行为不一致；手写实现零依赖、可单测。
 */
export function msToIso(ms: number): string {
  if (ms <= 0) {
    return '';
  }
  const d = new Date(ms);
  const pad = (n: number): string => (n < 10 ? `0${n}` : `${n}`);
  return `${d.getUTCFullYear()}-${pad(d.getUTCMonth() + 1)}-${pad(d.getUTCDate())}`
    + `T${pad(d.getUTCHours())}:${pad(d.getUTCMinutes())}:${pad(d.getUTCSeconds())}Z`;
}

/** 天 → 毫秒（带下限保护，避免负数导致的"未来清理"） */
export function daysToMs(days: number): number {
  return days > 0 ? days * DAY_MS : 0;
}

/** 计算保留期截止时间戳（now 往前推 days 天） */
export function retentionCutoff(nowMs: number, days: number): number {
  return nowMs - daysToMs(days);
}

/** 友好的时长文案（用于 UI 与日志，不用于协议） */
export function humanDuration(ms: number | null): string {
  if (ms === null || ms <= 0) {
    return '—';
  }
  const s = Math.floor(ms / 1000);
  if (s < 60) {
    return `${s} 秒`;
  }
  const m = Math.floor(s / 60);
  if (m < 60) {
    return `${m} 分 ${s % 60} 秒`;
  }
  const h = Math.floor(m / 60);
  return `${h} 小时 ${m % 60} 分`;
}

/** 相对时间文案（"3 分钟前"），用于列表 */
export function relativeTime(nowMs: number, ts: number): string {
  if (ts <= 0) {
    return '—';
  }
  const diff = nowMs - ts;
  if (diff < 0) {
    return '刚刚';
  }
  const s = Math.floor(diff / 1000);
  if (s < 60) {
    return '刚刚';
  }
  const m = Math.floor(s / 60);
  if (m < 60) {
    return `${m} 分钟前`;
  }
  const h = Math.floor(m / 60);
  if (h < 24) {
    return `${h} 小时前`;
  }
  const d = Math.floor(h / 24);
  if (d < 30) {
    return `${d} 天前`;
  }
  return msToIso(ts).substring(0, 10);
}
