/**
 * SystemServiceImpl —— 鸿蒙系统能力封装（FR-07）。
 *
 * 把权限 / 长时任务 / 通知 / 网络 / 剪贴板 / 文件选择器 / 窗口收拢在一个类后面。
 * 收益不是"代码好看"，而是两件具体的事：
 *   · UI 层（pages/view）不再 import 任何 @kit.* 系统模块，可以纯粹按状态渲染；
 *   · ohosTest 里换一个 Mock 实现，就能在无真机的情况下回归会话状态机
 *     （PRD §4.6「关键链路具备可注入的模拟层」）。
 *
 * ⚠️ 三条容易踩的鸿蒙约束，已在此实现中处理：
 *
 * ① **长时任务同一 UIAbility 只能有 1 个**（R-05）。重复 start 会失败并抛错。
 *    因此 startBackgroundTask 必须幂等：已在运行则直接返回，不重复申请。
 *
 * ② **长时任务进度超过 10 分钟不更新会被系统取消**（R-05）。故内部起一个
 *    5 分钟的定时器周期性调用 updateBackgroundRunning 打点。定时器必须在
 *    stopBackgroundTask 里清掉，否则会话结束后还在空跑。
 *
 * ③ **读剪贴板是受限权限**，三方应用不能静默读取。本类**刻意不提供
 *    readClipboard()** —— 读操作只能由 UI 安全控件 PasteButton 在用户点击后
 *    触发（见 view/SecurityPasteButton.ets）。契约里没有这个方法，是为了让
 *    "想在服务层偷偷读剪贴板"这件事在编译期就做不到。
 */

import {
  abilityAccessCtrl,
  bundleManager,
  common,
  PermissionRequestResult,
  Permissions,
  WantAgent,
  wantAgent
} from '@kit.AbilityKit';
// ⚠️ backgroundTaskManager 由 BackgroundTasksKit 导出，**不在** AbilityKit 里。
//    写进上面那个 import 会报 "Module '@kit.AbilityKit' has no exported member"。
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
// 0.4.48：audioPlayback 长时任务要求应用持有**已激活的 AVSession**，
// 否则系统校验不过（start 成功但几秒内被回收）。故引入 AVSessionKit。
import { avSession as avSessionManager } from '@kit.AVSessionKit';
import { connection } from '@kit.NetworkKit';
import { notificationManager } from '@kit.NotificationKit';
import { deviceInfo, pasteboard } from '@kit.BasicServicesKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { window } from '@kit.ArkUI';
import { buffer } from '@kit.ArkTS';

import { NetworkKind } from '../../model/Enums';
import { ErrCode, fail, toAppError } from '../../model/Types';
import { BACKGROUND_TICK_MS } from '../../common/Constants';
import { ILogger } from '../contract/IEnv';
import { INetworkListener, ISystemService } from '../contract/ISystemService';

/** 安装即授的系统权限（无弹窗）。刻意只有这三项，理由见 module.json5 注释。 */
const REQUIRED_PERMS: Permissions[] = [
  'ohos.permission.INTERNET',
  'ohos.permission.GET_NETWORK_INFO',
  'ohos.permission.KEEP_BACKGROUND_RUNNING'
];

/** 本应用自己的会话通知 ID（与长时任务的系统通知是两个不同 ID） */
const NOTIFY_SESSION: number = 1001;

/**
 * 长时任务的"模式"字符串。
 *
 * 权威取值表（不是猜的）就在 SDK 里：
 *   sdk/default/openharmony/toolchains/configcheck/configSchema_rich.json
 *   → abilities[].backgroundModes.items.enum
 * 合法值共 9 个：dataTransfer / audioPlayback / audioRecording / location /
 *   bluetoothInteraction / multiDeviceConnection / wifiInteraction / voip / taskKeeping
 * 本应用是远程控制的数据传输，取 dataTransfer。
 */
const BACKGROUND_MODE_DATA_TRANSFER: string = 'dataTransfer';

/**
 * 0.4.48 新增音频后台模式。
 *
 * 为什么必须加：实测（10-04 hilog 采集电平数据）发现，仅 dataTransfer 模式下
 * **息屏后系统把 JS 定时器限流到 ~1Hz**，麦克风采集泵（20ms setInterval）
 * 只能读到 2-10% 的实时样本 → 上行「抖动/断流」，下行播放泵同饿 → 「卡顿/杂音」。
 * dataTransfer 只豁免「后台挂起」，不豁免**息屏低功耗限流**；
 * 音频类模式（audioPlayback/audioRecording）才豁免——这是 VOIP 应用息屏连讲的
 * 标准姿势。三个模式经 updateBackgroundRunning 一起声明（start 只能传一个，
 * update 可传数组）。
 */
const BACKGROUND_MODE_AUDIO_PLAYBACK: string = 'audioPlayback';
const BACKGROUND_MODE_AUDIO_RECORDING: string = 'audioRecording';

function netKindOf(bearers: connection.NetBearType[]): NetworkKind {
  let wifi = false;
  let cellular = false;
  let ethernet = false;
  for (let i = 0; i < bearers.length; i++) {
    const b: connection.NetBearType = bearers[i];
    if (b === connection.NetBearType.BEARER_WIFI) {
      wifi = true;
    } else if (b === connection.NetBearType.BEARER_CELLULAR) {
      cellular = true;
    } else if (b === connection.NetBearType.BEARER_ETHERNET) {
      ethernet = true;
    }
  }
  // 优先级：以太网 > Wi-Fi > 蜂窝。多承载同时存在时（如手机热点 + Wi-Fi calling），
  // 报"更稳的那条"更有指导意义 —— 重连策略会按这个判断是否值得立刻重试。
  if (ethernet) {
    return NetworkKind.ETHERNET;
  }
  if (wifi) {
    return NetworkKind.WIFI;
  }
  if (cellular) {
    return NetworkKind.CELLULAR;
  }
  return NetworkKind.UNKNOWN;
}

export class SystemServiceImpl implements ISystemService {
  private readonly ctx: common.Context;
  private readonly log: ILogger;

  /** 长时任务是否已在运行（R-05 幂等所需的唯一状态） */
  private bgRunning: boolean = false;
  private bgWantAgent: WantAgent | null = null;
  private bgTitle: string = '';
  private bgProgress: number = 0;
  /** 0.4.48：audioPlayback 长时任务的 AVSession 凭证（start 建、stop 销毁） */
  private avSession: avSessionManager.AVSession | null = null;
  private tickId: number = -1;
  private cancelCb: (() => void) | null = null;
  private cancelRegistered: boolean = false;

  /** 网络监听句柄 → NetConnection 映射（unwatch 时要用它 unregister） */
  private netSeq: number = 0;
  private netConns: Map<number, connection.NetConnection> = new Map<number, connection.NetConnection>();
  private netListeners: Map<number, INetworkListener> = new Map<number, INetworkListener>();
  /** 每个监听句柄上一次上报的网络类型，用于抑制"同一网络反复触发重连" */
  private lastKindByHandle: Map<number, NetworkKind> = new Map<number, NetworkKind>();

  constructor(ctx: common.Context, log: ILogger) {
    this.ctx = ctx;
    this.log = log;
  }

  // ─────────────────────────────────────────────────────────
  // 权限
  // ─────────────────────────────────────────────────────────

  async ensurePermissions(): Promise<boolean> {
    try {
      const info: bundleManager.BundleInfo = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION
      );
      const tokenId: number = info.appInfo.accessTokenId;
      const at: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();

      const missing: Permissions[] = [];
      for (let i = 0; i < REQUIRED_PERMS.length; i++) {
        const status: abilityAccessCtrl.GrantStatus =
          at.checkAccessTokenSync(tokenId, REQUIRED_PERMS[i]);
        if (status !== abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
          missing.push(REQUIRED_PERMS[i]);
        }
      }
      if (missing.length === 0) {
        return true;
      }
      // 这三项都是 system_grant，正常不会弹窗也不会被拒；
      // 走到这里通常意味着签名/profile 有问题，故把结果如实返回给 UI 展示。
      // PermissionRequestResult 是 AbilityKit 的**顶层导出类型**，
      // 不是 abilityAccessCtrl 命名空间的成员（写成 abilityAccessCtrl.X 编译不过）
      const res: PermissionRequestResult =
        await at.requestPermissionsFromUser(this.ctx, missing);
      let allGranted = true;
      for (let i = 0; i < res.authResults.length; i++) {
        if (res.authResults[i] !== 0) {
          allGranted = false;
        }
      }
      if (!allGranted) {
        this.log.warn('部分系统权限被拒，核心连接功能可能不可用', 'system');
      }
      return allGranted;
    } catch (e) {
      this.log.error(`权限检查失败: ${toAppError(e).message}`, 'system');
      return false;
    }
  }

  // ─────────────────────────────────────────────────────────
  // 长时任务（FR-07-2 / FR-07-3 / FR-07-4，R-05）
  // ─────────────────────────────────────────────────────────

  async startBackgroundTask(title: string, content: string): Promise<void> {
    if (this.bgRunning) {
      // 幂等：R-05 规定同一 UIAbility 只能有一个长时任务，重复申请会被系统拒绝
      this.log.debug('长时任务已在运行，跳过重复申请', 'system');
      return;
    }
    try {
      const info: wantAgent.WantAgentInfo = {
        wants: [{ bundleName: this.bundleName(), abilityName: 'EntryAbility' }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      };
      this.bgWantAgent = await wantAgent.getWantAgent(info);

      await backgroundTaskManager.startBackgroundRunning(
        this.ctx,
        backgroundTaskManager.BackgroundMode.DATA_TRANSFER,
        this.bgWantAgent
      );

      // 0.4.48：升级为音频长时任务（息屏豁免限流）。
      // start 只能传单模式，多模式走 updateBackgroundRunning（数组）。
      // audioPlayback 的系统校验要求 AVSession 已创建并激活，缺了会被回收。
      try {
        this.avSession = await avSessionManager.createAVSession(this.ctx, 'rdlink-audio', 'audio');
        await this.avSession.activate();
      } catch (e) {
        // AVSession 建不出来不阻断会话：音频长时任务可能被系统降级，
        // 但会话本身（视频/控制）仍可运行，只把结果记下来便于排查。
        this.log.warn(`AVSession 创建失败（音频后台可能受限）: ${toAppError(e).message}`, 'system');
        this.avSession = null;
      }
      try {
        await backgroundTaskManager.updateBackgroundRunning(this.ctx, [
          BACKGROUND_MODE_DATA_TRANSFER,
          BACKGROUND_MODE_AUDIO_PLAYBACK,
          BACKGROUND_MODE_AUDIO_RECORDING
        ]);
      } catch (e) {
        // update 失败退回纯 dataTransfer（旧行为），不影响会话可用性
        this.log.warn(`音频长时任务升级失败（退回 dataTransfer）: ${toAppError(e).message}`, 'system');
      }

      this.bgRunning = true;
      this.bgTitle = title;
      this.bgProgress = 0;

      // 系统生成的长时任务通知文案固定，无法自定义。为了让用户看到有意义的
      // 「远程会话进行中」，本应用再发一条自己的通知（ID 固定，便于取消）。
      // 若产品上不接受两条通知，删掉下面这行即可 —— 长时任务本身不受影响。
      await this.notify(NOTIFY_SESSION, title, content);

      this.registerCancelListener();
      this.startTick();
      this.log.info('长时任务已启动', 'system');
    } catch (e) {
      this.bgRunning = false;
      this.bgWantAgent = null;
      throw fail(ErrCode.CORE, '无法启动长时任务（后台会话可能被系统中断）', toAppError(e).message);
    }
  }

  async stopBackgroundTask(): Promise<void> {
    this.stopTick();
    try {
      await this.cancelNotification(NOTIFY_SESSION);
    } catch (e) {
      this.log.debug(`取消会话通知失败: ${toAppError(e).message}`, 'system');
    }
    if (this.bgRunning) {
      try {
        await backgroundTaskManager.stopBackgroundRunning(this.ctx);
      } catch (e) {
        // 已经是"未运行"状态时 stop 会报错，这属于正常竞态，不当失败处理
        this.log.debug(`停止长时任务返回: ${toAppError(e).message}`, 'system');
      }
    }
    this.bgRunning = false;
    this.bgWantAgent = null;
    this.bgProgress = 0;
    // 0.4.48：顺手销毁 AVSession，不留后台残留
    if (this.avSession !== null) {
      try {
        await this.avSession.deactivate();
        await this.avSession.destroy();
      } catch (e) {
        this.log.debug(`AVSession 销毁返回: ${toAppError(e).message}`, 'system');
      }
      this.avSession = null;
    }
    this.unregisterCancelListener();
  }

  async updateBackgroundProgress(progress: number): Promise<void> {
    if (!this.bgRunning) {
      return;
    }
    this.bgProgress = progress;
    if (this.bgWantAgent === null) {
      return;
    }
    try {
      // 每 5 分钟打一次点：超过 10 分钟不更新，系统会判定为"任务已无进展"并取消（R-05）
      //
      // ⚠️ 参数形状与 startBackgroundRunning **不同**，别照抄：
      //   start  = (context, bgMode: BackgroundMode, wantAgent)   ← 3 参
      //   update = (context, bgModes: string[])                   ← 2 参，无枚举、无 wantAgent
      // 传成 3 参就是 "Expected 2 arguments, but got 3"。
      await backgroundTaskManager.updateBackgroundRunning(this.ctx, [BACKGROUND_MODE_DATA_TRANSFER]);
    } catch (e) {
      this.log.warn(`长时任务打点失败: ${toAppError(e).message}`, 'system');
    }
  }

  onBackgroundTaskCanceled(cb: () => void): void {
    this.cancelCb = cb;
    // 若任务已在运行，补注册一次（调用方通常在 onPageShow 里注册，晚于启动）
    if (this.bgRunning) {
      this.registerCancelListener();
    }
  }

  private registerCancelListener(): void {
    if (this.cancelRegistered) {
      return;
    }
    try {
      // 用户从通知栏划掉长时任务通知 → 系统停止任务 → 必须结束会话，
      // 否则应用会以为"还在控制中"，而实际上后台已被冻结（FR-07-4）。
      backgroundTaskManager.on('continuousTaskCancel', (info: backgroundTaskManager.ContinuousTaskCancelInfo) => {
        this.log.warn(`长时任务被系统取消: reason=${info.reason}`, 'system');
        this.bgRunning = false;
        this.stopTick();
        if (this.cancelCb !== null) {
          this.cancelCb();
        }
      });
      this.cancelRegistered = true;
    } catch (e) {
      this.log.warn(`注册长时任务取消监听失败: ${toAppError(e).message}`, 'system');
    }
  }

  private unregisterCancelListener(): void {
    if (!this.cancelRegistered) {
      return;
    }
    try {
      backgroundTaskManager.off('continuousTaskCancel');
    } catch (e) {
      this.log.debug(`注销长时任务监听失败: ${toAppError(e).message}`, 'system');
    }
    this.cancelRegistered = false;
  }

  private startTick(): void {
    if (this.tickId >= 0) {
      return;
    }
    this.tickId = setInterval(() => {
      this.updateBackgroundProgress(this.bgProgress).catch((e: Object): void => {
        this.log.debug(`定时打点异常: ${toAppError(e).message}`, 'system');
      });
    }, BACKGROUND_TICK_MS);
  }

  private stopTick(): void {
    if (this.tickId < 0) {
      return;
    }
    clearInterval(this.tickId);
    this.tickId = -1;
  }

  private bundleName(): string {
    try {
      return this.ctx.applicationInfo.name;
    } catch (e) {
      return 'com.rdlink.remote';
    }
  }

  // ─────────────────────────────────────────────────────────
  // 通知
  // ─────────────────────────────────────────────────────────

  async notify(id: number, title: string, content: string): Promise<void> {
    const request: notificationManager.NotificationRequest = {
      id: id,
      content: {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
        normal: { title: title, text: content }
      }
    };
    try {
      await notificationManager.publish(request);
    } catch (e) {
      // 通知发不出去不该让会话失败（用户可能关了通知权限）
      this.log.warn(`发送通知失败: ${toAppError(e).message}`, 'system');
    }
  }

  async cancelNotification(id: number): Promise<void> {
    try {
      await notificationManager.cancel(id);
    } catch (e) {
      this.log.debug(`取消通知失败: ${toAppError(e).message}`, 'system');
    }
  }

  // ─────────────────────────────────────────────────────────
  // 网络
  // ─────────────────────────────────────────────────────────

  async watchNetwork(listener: INetworkListener): Promise<number> {
    const conn: connection.NetConnection = connection.createNetConnection();
    const handle: number = ++this.netSeq;
    const onChange = (): void => {
      this.emitNetworkChange(handle);
    };
    try {
      conn.on('netAvailable', onChange);
      conn.on('netLost', onChange);
      conn.on('netUnavailable', onChange);
      conn.on('netCapabilitiesChange', onChange);
      // 必须显式 register 才会真正收到回调 —— 只 on() 不 register 是静默失效的
      conn.register((err: Object): void => {
        if (err !== null && err !== undefined) {
          this.log.warn(`网络监听注册失败: ${toAppError(err).message}`, 'system');
        }
      });
    } catch (e) {
      throw fail(ErrCode.UNKNOWN, '无法监听网络状态', toAppError(e).message);
    }
    this.netConns.set(handle, conn);
    this.netListeners.set(handle, listener);
    // 立刻回报一次当前网络，避免 UI 在首次变化前一直显示"未知"
    this.emitNetworkChange(handle);
    return handle;
  }

  async unwatchNetwork(handle: number): Promise<void> {
    const conn: connection.NetConnection | undefined = this.netConns.get(handle);
    this.netConns.delete(handle);
    this.netListeners.delete(handle);
    this.lastKindByHandle.delete(handle);
    if (conn === undefined) {
      return;
    }
    try {
      conn.unregister((err: Object): void => {
        if (err !== null && err !== undefined) {
          this.log.debug(`网络监听注销返回: ${toAppError(err).message}`, 'system');
        }
      });
    } catch (e) {
      this.log.debug(`网络监听注销异常: ${toAppError(e).message}`, 'system');
    }
  }

  async currentNetwork(): Promise<NetworkKind> {
    try {
      const net: connection.NetHandle = connection.getDefaultNetSync();
      if (net === null || net === undefined || net.netId === 0) {
        return NetworkKind.NONE;
      }
      const caps: connection.NetCapabilities = connection.getNetCapabilitiesSync(net);
      return netKindOf(caps.bearerTypes);
    } catch (e) {
      this.log.debug(`读取网络类型失败: ${toAppError(e).message}`, 'system');
      return NetworkKind.UNKNOWN;
    }
  }

  /**
   * 读取当前网络并回调。
   *
   * 去重是必要的：netCapabilitiesChange 在信号强度变化时也会触发，
   * 若每次都回调，SessionServiceImpl 会把"同一张 Wi-Fi 上的信号波动"
   * 当成"网络切换"而反复触发重连。
   */
  private emitNetworkChange(handle: number): void {
    const listener: INetworkListener | undefined = this.netListeners.get(handle);
    if (listener === undefined) {
      return;
    }
    this.currentNetwork().then((kind: NetworkKind): void => {
      const prev: NetworkKind | undefined = this.lastKindByHandle.get(handle);
      this.lastKindByHandle.set(handle, kind);
      if (prev !== undefined && prev === kind) {
        // 类型没变就不回调：netCapabilitiesChange 在信号强度波动时也会触发，
        // 若每次都回调，上层会把"同一张 Wi-Fi 的信号波动"当成"网络切换"而反复重连。
        return;
      }
      listener.onNetworkChange(kind);
    }).catch((e: Object): void => {
      this.log.debug(`回报网络类型失败: ${toAppError(e).message}`, 'system');
    });
  }

  // ─────────────────────────────────────────────────────────
  // 剪贴板（只写）
  // ─────────────────────────────────────────────────────────

  async writeClipboard(text: string): Promise<void> {
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      await pasteboard.getSystemPasteboard().setData(data);
    } catch (e) {
      throw fail(ErrCode.UNKNOWN, '写入剪贴板失败', toAppError(e).message);
    }
  }

  // ─────────────────────────────────────────────────────────
  // 文件选择与读写（FR-07-7）
  // ─────────────────────────────────────────────────────────

  async pickSaveFile(suggestedName: string): Promise<string> {
    const name: string = suggestedName.trim().length > 0 ? suggestedName.trim() : 'rdlink-export.csv';
    try {
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(this.ctx);
      const opts: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      opts.newFileNames = [name];
      const uris: string[] = await documentPicker.save(opts);
      if (uris === undefined || uris === null || uris.length === 0) {
        return '';
      }
      return uris[0];
    } catch (e) {
      // 用户取消在选择器里表现为异常，不该当成错误弹给用户
      this.log.debug(`保存文件选择器返回: ${toAppError(e).message}`, 'system');
      return '';
    }
  }

  async pickOpenFile(): Promise<string> {
    try {
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(this.ctx);
      const opts: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
      opts.maxSelectNumber = 1;
      const uris: string[] = await documentPicker.select(opts);
      if (uris === undefined || uris === null || uris.length === 0) {
        return '';
      }
      return uris[0];
    } catch (e) {
      this.log.debug(`打开文件选择器返回: ${toAppError(e).message}`, 'system');
      return '';
    }
  }

  /**
   * 写入用户选定的 URI。
   *
   * 用 TRUNC 而不是默认模式：导出场景要的是"覆盖"，不截断会在旧文件尾留下残留字节，
   * 表现为"导出的 CSV 后面多了一截乱码"。
   */
  async writeToUri(uri: string, content: string): Promise<void> {
    if (uri.length === 0) {
      throw fail(ErrCode.INVALID_ARGUMENT, '未指定目标文件');
    }
    let file: fileIo.File | null = null;
    try {
      file = fileIo.openSync(uri, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(file.fd, content);
      fileIo.fsyncSync(file.fd);
    } catch (e) {
      throw fail(ErrCode.EXPORT, '写入文件失败', toAppError(e).message);
    } finally {
      if (file !== null) {
        try {
          fileIo.closeSync(file);
        } catch (e) {
          this.log.debug(`关闭文件失败: ${toAppError(e).message}`, 'system');
        }
      }
    }
  }

  async readFromUri(uri: string): Promise<string> {
    if (uri.length === 0) {
      throw fail(ErrCode.INVALID_ARGUMENT, '未指定来源文件');
    }
    let file: fileIo.File | null = null;
    try {
      file = fileIo.openSync(uri, fileIo.OpenMode.READ_ONLY);
      const stat: fileIo.Stat = fileIo.statSync(file.fd);
      const size: number = stat.size;
      if (size <= 0) {
        return '';
      }
      // 配置文本不该超过 1MB；超过说明选错了文件，读进来只会浪费内存
      if (size > 1024 * 1024) {
        throw fail(ErrCode.INVALID_ARGUMENT, '文件过大，可能不是服务器配置文本');
      }
      const buf: ArrayBuffer = new ArrayBuffer(size);
      const readLen: number = fileIo.readSync(file.fd, buf);
      return buffer.from(buf.slice(0, readLen)).toString('utf-8');
    } catch (e) {
      // toAppError 对 AppError 原样透传，因此上面那条"文件过大"能保住 INVALID_ARGUMENT 码
      throw toAppError(e, ErrCode.EXPORT);
    } finally {
      if (file !== null) {
        try {
          fileIo.closeSync(file);
        } catch (e) {
          this.log.debug(`关闭文件失败: ${toAppError(e).message}`, 'system');
        }
      }
    }
  }

  // ─────────────────────────────────────────────────────────
  // 窗口
  // ─────────────────────────────────────────────────────────

  async setKeepScreenOn(on: boolean): Promise<void> {
    try {
      const win: window.Window = await window.getLastWindow(this.ctx);
      await win.setWindowKeepScreenOn(on);
    } catch (e) {
      // 会话已经建立了，只是屏幕会自动熄 —— 提示但不阻断
      this.log.warn(`设置屏幕常亮失败: ${toAppError(e).message}`, 'system');
    }
  }

  async setLandscapeFullScreen(on: boolean): Promise<void> {
    try {
      const win: window.Window = await window.getLastWindow(this.ctx);
      await win.setWindowLayoutFullScreen(on);
      await win.setPreferredOrientation(
        on ? window.Orientation.LANDSCAPE : window.Orientation.PORTRAIT
      );
    } catch (e) {
      this.log.warn(`切换横屏全屏失败: ${toAppError(e).message}`, 'system');
    }
  }

  // ─────────────────────────────────────────────────────────
  // 设备信息（FR-06-4 诊断）
  // ─────────────────────────────────────────────────────────

  appVersion(): string {
    try {
      const info: bundleManager.BundleInfo = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT
      );
      return info.versionName;
    } catch (e) {
      return 'unknown';
    }
  }

  deviceModel(): string {
    try {
      const model: string = deviceInfo.productModel;
      return model !== undefined && model.length > 0 ? model : 'HarmonyOS Device';
    } catch (e) {
      return 'HarmonyOS Device';
    }
  }

  osVersion(): string {
    try {
      const v: string = deviceInfo.osFullName;
      if (v !== undefined && v.length > 0) {
        return v;
      }
      return `API ${deviceInfo.sdkApiVersion}`;
    } catch (e) {
      return 'unknown';
    }
  }
}
