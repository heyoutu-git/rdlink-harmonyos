/**
 * 全工程常量。
 *
 * ⚠️ 服务端相关常量必须与 rdlink-console 保持一致，此处是客户端侧的镜像。
 *    两者不一致的后果：客户端认为合法、服务端拒绝，记录卡在出队队列里反复重试。
 */

/** 协议版本（对应服务端 GET /api/v1/version 返回的 protocol 字段） */
export const PROTOCOL_VERSION: string = '1';

// ─────────────────────────────────────────────────────────────
// 自托管控制台 API 路径（对照 rdlink-console/internal/httpapi/router.go）
// ─────────────────────────────────────────────────────────────
export class ConsoleApi {
  static readonly HEALTHZ: string = '/healthz';
  static readonly VERSION: string = '/api/v1/version';
  static readonly LOGIN: string = '/api/v1/auth/login';
  static readonly REGISTER: string = '/api/v1/auth/register';
  static readonly LOGOUT: string = '/api/v1/auth/logout';
  static readonly ME: string = '/api/v1/me';
  static readonly CHANGE_PASSWORD: string = '/api/v1/accounts/password';
  static readonly TOTP_SETUP: string = '/api/v1/accounts/2fa/setup';
  static readonly TOTP_ENABLE: string = '/api/v1/accounts/2fa/enable';
  static readonly TOTP_DISABLE: string = '/api/v1/accounts/2fa/disable';
  static readonly CREATE_ACCOUNT: string = '/api/v1/accounts';
  static readonly REPORT_SESSIONS: string = '/api/v1/audit/sessions';
  static readonly REPORT_LOGINS: string = '/api/v1/audit/logins';
  static readonly SESSIONS: string = '/api/v1/sessions';
  static readonly SESSION_STATS: string = '/api/v1/sessions/stats';
  static readonly SESSION_EXPORT: string = '/api/v1/sessions/export';
  static readonly LOGINS: string = '/api/v1/logins';
  static readonly LOGIN_EXPORT: string = '/api/v1/logins/export';
  static readonly DEVICES: string = '/api/v1/devices';
  static readonly AUDIT_EVENTS: string = '/api/v1/audit-events';
}

// ─────────────────────────────────────────────────────────────
// 字段长度上限（对照 dto.go 的 Max*Len 常量）
// ─────────────────────────────────────────────────────────────
export class FieldLimit {
  static readonly ID: number = 64;
  static readonly PLATFORM: number = 32;
  static readonly HOSTNAME: number = 128;
  static readonly REASON: number = 512;
  static readonly IP: number = 64;
  static readonly DEVICE_ID: number = 128;
  static readonly ACCOUNT: number = 128;
  static readonly API_SERVER: number = 255;
  // ── 自助注册字段约束（对照 dto.go 的 Min/Max 常量，两端必须一致）──
  static readonly USERNAME_MIN: number = 3;
  static readonly DISPLAY_NAME: number = 64;
  static readonly PASSWORD_MIN: number = 12;
  static readonly PASSWORD_MAX: number = 72;
  /** 单次补传条数上限，与服务端 MaxBatchItems 对齐 */
  static readonly BATCH_ITEMS: number = 500;
}

// ─────────────────────────────────────────────────────────────
// 保留期（PRD §3.9；合规下限 180 天）
// ─────────────────────────────────────────────────────────────
export class Retention {
  /** 留痕保留天数不可低于此值（合规要求） */
  static readonly MIN_DAYS: number = 180;
  static readonly SESSION_DAYS: number = 365;
  static readonly SESSION_ROWS: number = 20000;
  static readonly LOGIN_DAYS: number = 365;
  static readonly LOGIN_ROWS: number = 5000;
  static readonly AUDIT_DAYS: number = 180;
  static readonly AUDIT_ROWS: number = 5000;
  /** 出队队列失败项最长保留 */
  static readonly OUTBOX_DAYS: number = 7;
  static readonly OUTBOX_ROWS: number = 5000;
}

// ─────────────────────────────────────────────────────────────
// 网络与超时
// ─────────────────────────────────────────────────────────────
export class NetTimeout {
  /** 控制台 HTTP 请求超时 */
  static readonly HTTP_MS: number = 8000;
  /** 登录请求超时（口令校验含 bcrypt，服务端较慢，给足时间） */
  static readonly LOGIN_MS: number = 15000;
  /** 连接超时，对齐核心 CONNECT_TIMEOUT */
  static readonly CONNECT_MS: number = 18000;
  /** 信令心跳间隔（核心 REG_INTERVAL） */
  static readonly HEARTBEAT_MS: number = 15000;
}

/** 重连退避序列（毫秒），最后一档为上限 */
export const RECONNECT_BACKOFF_MS: number[] = [3000, 5000, 10000, 30000];

/** 出队重试退避序列（毫秒） */
export const OUTBOX_BACKOFF_MS: number[] = [5000, 15000, 60000, 300000, 900000];

/**
 * 长时任务进度打点间隔。
 *
 * ⚠️ R-05：DATA_TRANSFER 长时任务若进度超过 10 分钟不更新会被系统取消。
 *    取 5 分钟留一倍余量。
 */
export const BACKGROUND_TICK_MS: number = 5 * 60 * 1000;

/** 日志轮转：单文件上限与保留个数 */
export const LOG_MAX_BYTES: number = 10 * 1024 * 1024;
export const LOG_MAX_FILES: number = 3;

/** Preferences 键名（PRD §6.3） */
export class PrefKey {
  static readonly APP_ID: string = 'app.id';
  static readonly APP_UUID: string = 'app.uuid';
  static readonly APP_VERSION_CODE: string = 'app.version_code';
  static readonly NET_PUNCH_HOLE_UDP: string = 'net.punch_hole_udp';
  static readonly NET_DISABLE_UDP: string = 'net.disable_udp';
  static readonly NET_FORCE_RELAY: string = 'net.force_relay';
  static readonly NET_CONNECT_TIMEOUT_MS: string = 'net.connect_timeout_ms';
  static readonly DISPLAY_VIEW_STYLE: string = 'display.view_style';
  static readonly DISPLAY_IMAGE_QUALITY: string = 'display.image_quality';
  static readonly DISPLAY_SHOW_REMOTE_CURSOR: string = 'display.show_remote_cursor';
  static readonly SECURITY_REQUIRE_BIOMETRIC: string = 'security.require_biometric';
  static readonly SECURITY_PWD_HASH: string = 'security.pwd_hash';
  static readonly SECURITY_PWD_SALT: string = 'security.pwd_salt';
  static readonly LOG_LEVEL: string = 'log.level';
  static readonly LOG_RETENTION_DAYS: string = 'log.retention_days';
  static readonly ACCOUNT_API_URL: string = 'account.api_url';
  static readonly ACCOUNT_USER_ID: string = 'account.user_id';
  static readonly ACCOUNT_USER_NAME: string = 'account.user_name';
  static readonly ACCOUNT_TOKEN_ENC: string = 'account.token_enc';
  static readonly ACCOUNT_TOKEN_EXPIRE_AT: string = 'account.token_expire_at';
  static readonly ACCOUNT_TOTP_ENABLED: string = 'account.totp_enabled';
  static readonly AUDIT_ENABLED: string = 'audit.enabled';
  static readonly AUDIT_REPORT_ENABLED: string = 'audit.report_enabled';
  static readonly AUDIT_RETENTION_DAYS: string = 'audit.retention_days';
  static readonly AUDIT_MASK_IP: string = 'audit.mask_ip';
  /** 首次启动告知是否已确认（FR-11-11） */
  static readonly AUDIT_NOTICE_ACK: string = 'audit.notice_ack';
}

/** RDB 库名与版本（§6.2） */
export const RDB_NAME: string = 'rdlink.db';
export const SCHEMA_VERSION: number = 1;

/** 品牌与合规文案（FR-06-6） */
export class AppMeta {
  static readonly NAME: string = 'RDLink';
  static readonly UPSTREAM: string = 'RustDesk 1.4.9';
  static readonly LICENCE: string = 'AGPL-3.0-only';
  static readonly SOURCE_URL: string = 'https://github.com/heyoutu-git/rdlink';
  static readonly NON_OFFICIAL_NOTICE: string =
    'RDLink 是非官方分支，基于 RustDesk 修改而来，不隶属于 RustDesk 项目，亦未获其背书。';
}
