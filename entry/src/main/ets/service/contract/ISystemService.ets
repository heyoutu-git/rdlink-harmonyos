/**
 * ISystemService —— 鸿蒙系统能力封装（FR-07）。
 *
 * 把权限、长时任务、通知、网络状态、剪贴板、文件选择器收拢在一个接口后面。
 * 理由：这些都是"有真机才好测"的能力，UI 层不应直接散落调用系统 API；
 * 且 Mock 实现可让无真机回归跑通会话状态机（PRD §4.6）。
 */

import { NetworkKind } from '../../model/Enums';

export interface INetworkListener {
  /** 网络类型变化（Wi-Fi ↔ 蜂窝 → 触发重连，FR-07-5） */
  onNetworkChange(kind: NetworkKind): void;
}

export interface ISystemService {
  /** 申请会话期所需权限（INTERNET 等为安装即授，这里主要做可用性确认） */
  ensurePermissions(): Promise<boolean>;

  /**
   * 申请长时任务（FR-07-2）。
   *
   * ⚠️ R-05：同一 UIAbility 同时只能有 1 个长时任务；重复申请会失败。
   *    实现必须记录"已申请"状态并做幂等。
   */
  startBackgroundTask(title: string, content: string): Promise<void>;

  /**
   * 主动取消长时任务（FR-07-3）。
   * 不取消会被系统判定违规；用户划掉通知栏消息也会触发系统停止，
   * 该回调需通过 onBackgroundTaskCanceled 注册处理（FR-07-4）。
   */
  stopBackgroundTask(): Promise<void>;

  /** 长时任务进度打点（R-05：>10 分钟不更新会被取消，故每 5 分钟一次） */
  updateBackgroundProgress(progress: number): Promise<void>;

  /** 用户从通知栏划掉 → 系统停止任务；调用方需据此结束会话 */
  onBackgroundTaskCanceled(cb: () => void): void;

  /** 发通知 */
  notify(id: number, title: string, content: string): Promise<void>;
  cancelNotification(id: number): Promise<void>;

  /** 监听网络变化；返回取消监听的句柄 */
  watchNetwork(listener: INetworkListener): Promise<number>;
  unwatchNetwork(handle: number): Promise<void>;
  currentNetwork(): Promise<NetworkKind>;

  /**
   * 写剪贴板（无需权限）。
   * ⚠️ 读剪贴板在 HarmonyOS NEXT 属受限权限，三方应用必须用
   *    UI 安全控件 PasteButton（用户点击即授权），见 view/SecurityPasteButton.ets。
   *    本服务与测试替身故意不提供 readClipboard()。
   */
  writeClipboard(text: string): Promise<void>;

  /** 系统文件选择器（FR-07-7）：返回用户授权的目标 URI；取消返回空串 */
  pickSaveFile(suggestedName: string): Promise<string>;
  pickOpenFile(): Promise<string>;
  /** 写入用户选定的 URI */
  writeToUri(uri: string, content: string): Promise<void>;
  readFromUri(uri: string): Promise<string>;

  /** 保持屏幕常亮（会话中） */
  setKeepScreenOn(on: boolean): Promise<void>;
  /** 临时横屏全屏（FR-07-8） */
  setLandscapeFullScreen(on: boolean): Promise<void>;

  /** 设备信息（FR-06-4 诊断） */
  appVersion(): string;
  deviceModel(): string;
  osVersion(): string;
}
