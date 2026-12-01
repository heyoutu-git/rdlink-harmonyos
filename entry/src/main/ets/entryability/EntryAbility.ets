/**
 * EntryAbility —— 应用入口。
 *
 * 只做三件事，其余一切交给 Bootstrap 与各服务：
 *   ① 启动时装配服务并记录诊断；
 *   ② 创建窗口、加载首页；
 *   ③ 退出时清理（停长时任务、注销核心回调、补传、关库）。
 *
 * ⚠️ 一个容易被忽略但很关键的性质：
 *    `Bootstrap.install()` 在**第一个 await 之前**就完成了全部服务注册
 *    （见 Bootstrap.install 里的注释），因此 onCreate 返回时
 *    ServiceLocator 已经可用。这保证了"页面在 onCreate 之后才创建"这一
 *    鸿蒙生命周期事实下，页面绝不会因为窗口先于装配而拿到 NOT_INITIALIZED。
 *    改动 Bootstrap 的语句顺序时务必保住这条性质。
 */

import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { BusinessError } from '@kit.BasicServicesKit';

import { Bootstrap } from '../service/Bootstrap';
import { ServiceLocator } from '../service/ServiceLocator';
import { StartupDiagnostics } from '../service/contract/ServiceTypes';
import { toAppError } from '../model/Types';

const TAG = 'EntryAbility';

export default class EntryAbility extends UIAbility {
  /** 装配 Promise；onWindowStageCreate 里挂日志用（不重复触发装配） */
  private installing: Promise<StartupDiagnostics> | null = null;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    // 刻意不 await：onCreate 里长时间阻塞会拖慢冷启动首帧，
    // 而页面需要的数据（服务槽位）在 install 的同步段就已经就绪。
    this.installing = Bootstrap.install(this.context);
    this.installing.then((d: StartupDiagnostics): void => {
      const log = ServiceLocator.log();
      if (d.fatalError.length > 0) {
        log.error(`启动致命错误: ${d.fatalError}`, TAG);
      } else if (!d.coreReady) {
        log.warn(`核心不可用，远程控制已禁用: ${d.coreError}`, TAG);
      } else {
        log.info('启动完成，核心可用', TAG);
      }
    }).catch((e: Object): void => {
      // Bootstrap.install 设计上不 reject（内部逐段兜底，且构造器已改为不抛）。
      // 真走到这里说明环境异常到连日志服务都没装上，故**不再依赖 ServiceLocator**。
      console.error(`RDLink 装配异常: ${toAppError(e).message}`);
    });
  }

  onDestroy(): void {
    Bootstrap.shutdown().catch((e: Object): void => {
      console.error(`RDLink 退出清理异常: ${toAppError(e).message}`);
    });
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index', (err: BusinessError): void => {
      if (err !== null && err !== undefined && err.code !== 0) {
        // 首页都加载不出来，只剩日志这一条路（此时任何服务调用都不可靠）
        ServiceLocator.log().error(`首页加载失败: code=${err.code} ${err.message}`, TAG);
      }
    });
  }

  onWindowStageDestroy(): void {
    // 会话页自己的 aboutToDisappear 会 unsubscribe + unbindSurface，
    // 这里不重复处理，避免与页面生命周期竞争同一份资源。
  }

  onForeground(): void {
    // 回到前台：不主动重连。重连策略由 SessionServiceImpl 依据
    // "会话是否仍在"来决策，入口层插手会造成双重连接。
  }

  onBackground(): void {
    // 退到后台：长时任务已由会话页在进入会话时申请（FR-07-2），
    // 此处不做任何事 —— 系统在长时任务有效期内不会冻结本进程。
  }
}
