/**
 * IAuditService —— 留痕、上报与导出（FR-11 的客户端主体）。
 *
 * 三条不可违反的约束（写在接口上，因为实现极易写错）：
 *
 *  ① **先写后连**（FR-11-1）：beginSession 必须在真正发起连接**之前**完成落库。
 *     若放在连接成功之后，进程被杀/断网时会丢失整条记录 —— 而"失败与中断"
 *     恰恰是留痕最需要回答的问题。
 *
 *  ② **留痕与展示分离**（FR-11-3）：本接口只提供"按条件检索 + 整体导出"，
 *     **不提供单条删除**。UI 上也不得有删除入口。清理只能由保留期策略触发。
 *
 *  ③ **上报幂等且可离线**（FR-11-7）：网络不可达时入队，下次启动补传；
 *     幂等键 = session_id（登录记录为 idem_key），重复补传不产生重复记录。
 */

import { AuditLogEntry, LoginRecord, SessionRecord } from '../../model/Records';
import {
  CoreSessionEndEvent,
  CoreSessionStartEvent,
  ExportOptions,
  ExportResult,
  LoginQuery,
  PageResult,
  ReportOutcome,
  SessionQuery
} from './ServiceTypes';

export interface IAuditService {
  /** 建表/迁移由 IStoreService 负责；这里做缓存预热与启动补传判定 */
  init(): Promise<void>;

  /** 本地留痕总开关（audit.enabled） */
  isEnabled(): boolean;
  /** 上报开关（audit.report_enabled，需已登录才真正生效） */
  isReportEnabled(): boolean;

  // ── 会话留痕 ─────────────────────────────────────────────

  /** 会话发起前调用（**先写后连**），返回生成的 sessionId */
  beginSession(ev: CoreSessionStartEvent): Promise<string>;

  /**
   * 会话主键改写（0.4.65）：核心重指派 sessionId 时，把 beginSession 落下的
   * 记录改挂到核心的 session_id 上。**不产生第二条记录** —— 旧的 rekey
   * 实现（新键插入 + 旧键标 interrupted）让每次连接都成对出现两条记录，
   * 是「最近连接重复」的根因。
   */
  renameSession(oldId: string, newId: string): Promise<void>;

  /** 会话结束/中断/失败时调用，补齐 link_type、ended_at、result、对端信息 */
  finishSession(ev: CoreSessionEndEvent): Promise<void>;

  // ── 登录留痕 ─────────────────────────────────────────────

  /**
   * 记录一次账号动作（登录成功 / 登出 / 登录失败 / 令牌刷新）。
   * accountName 传入**明文**，本方法内部落库前统一打码。
   */
  recordLogin(
    action: string,
    result: number,
    accountId: string,
    accountName: string,
    failReason: string,
    apiServer: string
  ): Promise<void>;

  // ── 上报 ─────────────────────────────────────────────────

  /** 立即上报（会话结束后即时上报；失败即入队） */
  reportNow(): Promise<ReportOutcome>;

  /** 处理出队队列（启动时、网络恢复时、定时各调一次） */
  flushOutbox(): Promise<ReportOutcome>;

  /** 待上报条数（UI 展示"待补传 N 条"） */
  pendingCount(): Promise<number>;

  // ── 检索（只读，无删除） ─────────────────────────────────

  querySessions(q: SessionQuery): Promise<PageResult<SessionRecord>>;
  queryLogins(q: LoginQuery): Promise<PageResult<LoginRecord>>;
  queryAuditEvents(limit: number, offset: number): Promise<PageResult<AuditLogEntry>>;

  // ── 导出 ─────────────────────────────────────────────────

  exportSessions(opts: ExportOptions): Promise<ExportResult>;
  exportLogins(opts: ExportOptions): Promise<ExportResult>;

  /**
   * 生成 CSV 全文（不落盘），便于单测直接断言脱敏与注入防护。
   * UI 通过 ISystemService.pickSaveFile + writeToUri 落地。
   */
  buildSessionsCsv(maskIp: boolean, fromMs: number, toMs: number, limit: number): Promise<string>;
  buildLoginsCsv(maskIp: boolean, fromMs: number, toMs: number, limit: number): Promise<string>;

  /** 按保留期清理（启动时 + 每日）。返回删除行数。 */
  cleanup(): Promise<number>;
}
