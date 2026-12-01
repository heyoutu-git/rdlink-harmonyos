/**
 * 测试宿主 Ability —— 同时也是**用例的起跑点**。
 *
 * 分工说明（⚠️ 与直觉相反，写反了会「编译通过但一条用例都不跑」）：
 *   · 本文件 `onCreate` 里调 `Hypium.hypiumTest(...)`，真正把用例跑起来；
 *   · `testrunner/OpenHarmonyTestRunner` 只负责把本 Ability 拉起来，不碰 Hypium；
 *   · `test/List.test.ets` 负责登记用例集。
 *
 * 依据：本版 DevEco Studio（26.0.0.821 / hvigor 6.26.4）自带官方工程模板
 * `plugins/codegenie-plugin/previewProject/entry/src/ohosTest/ets/testability/TestAbility.ets`
 * —— `hypiumTest` 只在 Ability 里，不存在「runner 里跑 Hypium」的新版模板。
 *
 * 为什么用例必须跑在一个 UIAbility 里：
 *   部分被测接口（如 Preferences、HUKS 相关）依赖 AbilityContext，
 *   纯进程里拿不到。TestAbility 就是这个上下文的提供者。
 *
 * 页面本身只是占位（测试期间不可见），因此不写任何业务 UI。
 */

import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { abilityDelegatorRegistry } from '@kit.TestKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { Hypium } from '@ohos/hypium';
import testsuite from '../test/List.test';

const DOMAIN: number = 0x0000;
const TAG: string = 'RDLinkTest';

/**
 * 「宿主异常销毁」的退出码。
 *
 * 用途：用例还没跑完，TestAbility 就先被销毁（崩溃 / 被系统回收）时，
 * 用非 0 码主动结束测试 —— 否则命令行侧只会看到一次静默的"没有输出"，
 * 分不清是「全过」还是「根本没跑」。
 */
const ON_DESTROY_ERROR: number = -2;

export default class TestAbility extends UIAbility {
  private abilityDelegator: abilityDelegatorRegistry.AbilityDelegator;

  constructor() {
    super();
    this.abilityDelegator = abilityDelegatorRegistry.getAbilityDelegator();
  }

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, TAG, '%{public}s', 'TestAbility onCreate');
    hilog.info(DOMAIN, TAG, 'want: %{public}s', JSON.stringify(want) ?? '');
    hilog.info(DOMAIN, TAG, 'launchParam: %{public}s', JSON.stringify(launchParam) ?? '');

    const abilityDelegatorArguments: abilityDelegatorRegistry.AbilityDelegatorArgs =
      abilityDelegatorRegistry.getArguments();
    hilog.info(DOMAIN, TAG, '%{public}s', '开始执行用例');
    Hypium.hypiumTest(this.abilityDelegator, abilityDelegatorArguments, testsuite);
  }

  onDestroy(): void {
    hilog.info(DOMAIN, TAG, '%{public}s', 'TestAbility onDestroy');
    // 用例正常跑完时 Hypium 已自行 finishTest，这里是幂等兜底；异常销毁时才真正生效
    this.abilityDelegator.finishTest('TestAbility 被意外销毁，用例可能未执行完', ON_DESTROY_ERROR, () => {
    });
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    hilog.info(DOMAIN, TAG, '%{public}s', 'TestAbility onWindowStageCreate');
    windowStage.loadContent('testability/pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, '加载测试页失败: %{public}s', JSON.stringify(err) ?? '');
        return;
      }
      hilog.info(DOMAIN, TAG, '%{public}s', '测试页加载完成');
    });
  }

  onWindowStageDestroy(): void {
    hilog.info(DOMAIN, TAG, '%{public}s', 'TestAbility onWindowStageDestroy');
  }

  onForeground(): void {
    hilog.info(DOMAIN, TAG, '%{public}s', 'TestAbility onForeground');
  }

  onBackground(): void {
    hilog.info(DOMAIN, TAG, '%{public}s', 'TestAbility onBackground');
  }
}
