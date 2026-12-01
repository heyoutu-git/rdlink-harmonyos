/**
 * RDB 建表 DDL 与版本迁移（PRD §6.2）。
 *
 * 三条设计约束，写在最前面（都是踩过才知道疼的）：
 *
 *  ① **建表语句必须幂等**（`IF NOT EXISTS`）。
 *     应用被强杀时迁移可能只执行了一半，下次启动必须能安全重跑。
 *
 *  ② **不在迁移里做数据修补**。迁移只负责"把结构变成目标形态"，
 *     数据修正走独立的一次性任务并记录标记 —— 混在一起会让迁移不可重入。
 *
 *  ③ `session_record` 的主键是 `session_id`，**不是**自增 id。
 *     因为 session_id 是两端对齐与幂等上报的基准（R-14），
 *     必须由它来保证唯一性，自增主键会掩盖重复上报。
 */

export interface Migration {
  version: number;
  statements: string[];
}

/** v1：初始结构 */
const V1: string[] = [
  // ── 迁移版本表 ──────────────────────────────────────────
  `CREATE TABLE IF NOT EXISTS schema_version (
     version    INTEGER PRIMARY KEY,
     updated_at INTEGER NOT NULL
   )`,

  // ── 服务器配置（支持多套） ──────────────────────────────
  `CREATE TABLE IF NOT EXISTS server_profile (
     id           INTEGER PRIMARY KEY AUTOINCREMENT,
     name         TEXT    NOT NULL,
     id_server    TEXT    NOT NULL,
     relay_server TEXT,
     server_key   TEXT,
     is_default   INTEGER NOT NULL DEFAULT 0,
     created_at   INTEGER NOT NULL,
     updated_at   INTEGER NOT NULL
   )`,
  `CREATE UNIQUE INDEX IF NOT EXISTS idx_server_profile_name ON server_profile (name)`,
  `CREATE INDEX IF NOT EXISTS idx_server_profile_default ON server_profile (is_default)`,

  // ── 地址簿 ──────────────────────────────────────────────
  `CREATE TABLE IF NOT EXISTS peer_group (
     group_id   INTEGER PRIMARY KEY AUTOINCREMENT,
     name       TEXT    NOT NULL,
     sort_order INTEGER NOT NULL DEFAULT 0
   )`,
  `CREATE UNIQUE INDEX IF NOT EXISTS idx_peer_group_name ON peer_group (name)`,

  `CREATE TABLE IF NOT EXISTS peer (
     peer_id           TEXT    PRIMARY KEY,
     alias             TEXT,
     hostname          TEXT,
     platform          TEXT,
     username          TEXT,
     password_enc      BLOB,
     pwd_iv            BLOB,
     group_id          INTEGER,
     is_fav            INTEGER NOT NULL DEFAULT 0,
     last_connected_at INTEGER,
     created_at        INTEGER NOT NULL
   )`,
  `CREATE INDEX IF NOT EXISTS idx_peer_fav_time ON peer (is_fav, last_connected_at DESC)`,
  `CREATE INDEX IF NOT EXISTS idx_peer_group ON peer (group_id)`,

  // ── 会话留痕（双端同构，PRD §6.2 核心表） ───────────────
  `CREATE TABLE IF NOT EXISTS session_record (
     session_id          TEXT    PRIMARY KEY,
     direction           INTEGER NOT NULL DEFAULT 0,
     account_id          TEXT,
     controller_id       TEXT    NOT NULL,
     controller_platform TEXT,
     controlled_id       TEXT    NOT NULL,
     controlled_platform TEXT,
     controlled_hostname TEXT,
     link_type           INTEGER,
     started_at          INTEGER NOT NULL,
     ended_at            INTEGER,
     duration_ms         INTEGER,
     result              INTEGER NOT NULL,
     fail_reason         TEXT,
     local_ip_masked     TEXT,
     remote_ip_masked    TEXT,
     reported            INTEGER NOT NULL DEFAULT 0
   )`,
  `CREATE INDEX IF NOT EXISTS idx_session_started ON session_record (started_at DESC)`,
  `CREATE INDEX IF NOT EXISTS idx_session_controlled ON session_record (controlled_id, started_at DESC)`,
  `CREATE INDEX IF NOT EXISTS idx_session_controller ON session_record (controller_id, started_at DESC)`,
  `CREATE INDEX IF NOT EXISTS idx_session_account ON session_record (account_id, started_at DESC)`,
  `CREATE INDEX IF NOT EXISTS idx_session_reported ON session_record (reported)`,

  // ── 可信设备 ────────────────────────────────────────────
  `CREATE TABLE IF NOT EXISTS trusted_device (
     hwid         BLOB    PRIMARY KEY,
     peer_id      TEXT,
     name         TEXT,
     platform     TEXT,
     trusted_at   INTEGER NOT NULL,
     last_seen_at INTEGER
   )`,

  // ── 审计事件（面向留痕，UI 不提供单条删除） ─────────────
  `CREATE TABLE IF NOT EXISTS audit_log (
     id            INTEGER PRIMARY KEY AUTOINCREMENT,
     ts            INTEGER NOT NULL,
     event         TEXT    NOT NULL,
     session_id    TEXT,
     account_id    TEXT,
     role          INTEGER NOT NULL DEFAULT 0,
     peer_id       TEXT,
     peer_platform TEXT,
     link_type     INTEGER,
     detail        TEXT
   )`,
  `CREATE INDEX IF NOT EXISTS idx_audit_ts ON audit_log (ts DESC)`,
  `CREATE INDEX IF NOT EXISTS idx_audit_session ON audit_log (session_id)`,
  `CREATE INDEX IF NOT EXISTS idx_audit_event ON audit_log (event, ts DESC)`,

  // ── 登录留痕 ────────────────────────────────────────────
  `CREATE TABLE IF NOT EXISTS login_record (
     id           INTEGER PRIMARY KEY AUTOINCREMENT,
     ts           INTEGER NOT NULL,
     account_id   TEXT,
     account_name TEXT,
     action       TEXT    NOT NULL,
     method       TEXT,
     result       INTEGER NOT NULL,
     fail_reason  TEXT,
     api_server   TEXT,
     device_id    TEXT    NOT NULL,
     my_id        TEXT,
     idem_key     TEXT
   )`,
  `CREATE INDEX IF NOT EXISTS idx_login_ts ON login_record (ts DESC)`,
  `CREATE INDEX IF NOT EXISTS idx_login_account ON login_record (account_id, ts DESC)`,
  `CREATE UNIQUE INDEX IF NOT EXISTS idx_login_idem ON login_record (idem_key)`,

  // ── 待上报队列（离线补传） ──────────────────────────────
  `CREATE TABLE IF NOT EXISTS audit_outbox (
     seq             INTEGER PRIMARY KEY AUTOINCREMENT,
     kind            TEXT    NOT NULL,
     payload         TEXT    NOT NULL,
     idempotency_key TEXT    NOT NULL,
     created_at      INTEGER NOT NULL,
     retry_count     INTEGER NOT NULL DEFAULT 0,
     last_error      TEXT
   )`,
  `CREATE UNIQUE INDEX IF NOT EXISTS idx_outbox_idem ON audit_outbox (idempotency_key)`,
  `CREATE INDEX IF NOT EXISTS idx_outbox_created ON audit_outbox (created_at)`,

  // ── 文件传输（P2，先建表不实现） ────────────────────────
  `CREATE TABLE IF NOT EXISTS transfer_task (
     id          TEXT    PRIMARY KEY,
     peer_id     TEXT    NOT NULL,
     direction   INTEGER NOT NULL,
     file_name   TEXT    NOT NULL,
     file_size   INTEGER NOT NULL,
     transferred INTEGER NOT NULL DEFAULT 0,
     state       INTEGER NOT NULL,
     local_path  TEXT,
     updated_at  INTEGER NOT NULL
   )`,
];

/** 全部迁移，按 version 升序执行 */
export const MIGRATIONS: Migration[] = [
  { version: 1, statements: V1 }
];

/**
 * 会话留痕的清理条件（**必须**排除未上报记录）。
 *
 * 单独抽出来是因为这是合规红线：一旦写成 `DELETE FROM session_record WHERE started_at < ?`，
 * 离线期间的留痕会在启动清理时静默消失，且没有任何报错 —— 属于"看起来正常"的严重缺陷。
 */
export const SESSION_CLEANUP_CONDITION: string =
  'reported = 1 AND started_at < ?';

/** 建表语句总数（自检用，防止有人改 DDL 忘了加索引） */
export function countStatements(): number {
  let n = 0;
  for (const m of MIGRATIONS) {
    n += m.statements.length;
  }
  return n;
}
