/**
 * IConfigService —— 配置与设置（FR-02 / FR-06）。
 *
 * 关键职责：**杜绝硬编码**（FR-02-5）。服务器地址与 Key 只能来自
 * 用户输入或构建期注入，本层是唯一的读写入口。
 */

import { ServerProfile } from '../../model/Records';
import { SettingsSnapshot } from './ServiceTypes';

/** 服务器地址校验结果 */
export interface AddrValidation {
  valid: boolean;
  /** 规范化后的 host:port（补默认端口） */
  normalized: string;
  reason: string;
}

export interface IConfigService {
  /** 启动时加载全部设置到内存缓存，避免 UI 逐项读盘 */
  load(): Promise<SettingsSnapshot>;
  current(): SettingsSnapshot;

  // ── 设置项 ───────────────────────────────────────────────
  setPunchHoleUdp(v: boolean): Promise<void>;
  setDisableUdp(v: boolean): Promise<void>;
  setForceRelay(v: boolean): Promise<void>;
  setConnectTimeoutMs(v: number): Promise<void>;
  setViewStyle(v: string): Promise<void>;
  setImageQuality(v: string): Promise<void>;
  setShowRemoteCursor(v: boolean): Promise<void>;
  setRequireBiometric(v: boolean): Promise<void>;
  setLogLevel(v: string): Promise<void>;

  /** 留痕开关（FR-11-3 / FR-11-5） */
  setAuditEnabled(v: boolean): Promise<void>;
  setAuditReportEnabled(v: boolean): Promise<void>;
  /**
   * 设置留痕保留天数。
   * @throws 低于 180 天时抛 INVALID_ARGUMENT（合规下限，PRD §3.9）
   */
  setAuditRetentionDays(days: number): Promise<void>;
  setAuditMaskIp(v: boolean): Promise<void>;

  // ── 服务器配置 ───────────────────────────────────────────
  validateIdServer(input: string): AddrValidation;
  validateRelayServer(input: string): AddrValidation;
  listServerProfiles(): Promise<ServerProfile[]>;
  getDefault(): Promise<ServerProfile | null>;
  saveProfile(p: ServerProfile): Promise<number>;
  removeProfile(id: number): Promise<void>;
  setDefault(id: number): Promise<void>;

  /** 应用服务器配置到核心（FR-02-4：变更后无需重启应用） */
  applyToCore(p: ServerProfile): Promise<void>;

  /** 配置导入 / 导出（二维码 / 文本，FR-02-6） */
  exportProfileText(p: ServerProfile): string;
  parseProfileText(text: string): Promise<ServerProfile>;

  // ── 本机标识 ─────────────────────────────────────────────
  myId(): Promise<string>;
  deviceUuid(): Promise<string>;
  /** 应用核心层生成的新 ID（须二次确认，FR-01-4） */
  regenerateId(): Promise<string>;
}
