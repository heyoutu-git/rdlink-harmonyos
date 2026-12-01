/**
 * ohosTest 的测试驱动入口（由 hvigor 的 ohosTest 任务调用）。
 *
 * 分工说明（⚠️ 与直觉相反，写反了会「编译通过但一条用例都不跑」或直接编译失败）：
 *   · 本文件**只负责把 TestAbility 拉起来**，不 import Hypium；
 *   · Hypium 的驱动在 `testability/TestAbility.onCreate`（那里才是用例的起跑点）；
 *   · `test/List.test.ets` 负责登记用例集。
 *
 * 依据：本版 DevEco Studio（26.0.0.821 / hvigor 6.26.4）自带的官方工程模板
 * `plugins/codegenie-plugin/previewProject` 就是这个分工；`hypiumTest` 只出现在
 * `TestAbility.ets` 里，runner 里一次也没有。
 *
 * ⚠️ 为什么本文件必须是 `.ets` 而不是 `.ts`：
 *   ohosTest 的编译单元里，`.ts` 被当作 JS/TS 侧源码，一旦 import `.ets`
 *   或 ArkTS 声明模块，就报错
 *   `10605999 Importing ArkTS files in JS and TS files is forbidden`。
 *   本文件必然要 import `@kit.TestKit` 等 ArkTS 声明，因此只能是 `.ets`。
 *   （旧版 DevEco 模板用 `.ts`，照抄到新版会直接编译失败 —— 本项目踩过。）
 *
 * 运行方式（需已连接真机或模拟器）：
 *   devecocli build --modules entry@ohosTest --build-mode debug
 *   然后 hdc 安装 ohosTest HAP，再 `aa test -b <bundle> -m entry_test -s unittest OpenHarmonyTestRunner`
 */

import { abilityDelegatorRegistry, TestRunner } from '@kit.TestKit';
import { UIAbility, Want } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0000;
const TAG: string = 'RDLinkTest';
/** 与 ohosTest/module.json5 的 abilities[0].name 一致 */
const TEST_ABILITY: string = 'TestAbility';
/** `-m` 缺失时的兜底模块名，与 ohosTest/module.json5 的 module.name 一致 */
const FALLBACK_MODULE: string = 'entry_test';

/** TestAbility 真正创建起来时回调 —— 用来证明宿主进程可用，便于排障 */
function onAbilityCreateCallback(data: UIAbility): void {
  hilog.info(DOMAIN, TAG, '%{public}s', 'TestAbility 已创建，测试宿主就绪');
}

/** 监视器注册失败的回调（注册不上会导致用例永远不开始） */
function addAbilityMonitorCallback(err: BusinessError): void {
  hilog.error(DOMAIN, TAG, 'addAbilityMonitor 失败: %{public}s', JSON.stringify(err) ?? '');
}

export default class OpenHarmonyTestRunner implements TestRunner {
  constructor() {
  }

  onPrepare(): void {
    hilog.info(DOMAIN, TAG, '%{public}s', 'OpenHarmonyTestRunner onPrepare');
  }

  async onRun(): Promise<void> {
    hilog.info(DOMAIN, TAG, '%{public}s', 'OpenHarmonyTestRunner onRun 开始');
    const abilityDelegatorArguments: abilityDelegatorRegistry.AbilityDelegatorArgs =
      abilityDelegatorRegistry.getArguments();
    const abilityDelegator: abilityDelegatorRegistry.AbilityDelegator =
      abilityDelegatorRegistry.getAbilityDelegator();

    // `-m` 由 aa test 命令行透传；缺了就用兜底值，避免拿到空串后 startAbility 静默失败
    const rawModule: string = abilityDelegatorArguments.parameters['-m'];
    const moduleName: string = rawModule === undefined || rawModule === '' ? FALLBACK_MODULE : rawModule;

    // 先挂监视器再启动：顺序反了会漏掉 onAbilityCreate 回调
    const monitor: abilityDelegatorRegistry.AbilityMonitor = {
      abilityName: TEST_ABILITY,
      onAbilityCreate: onAbilityCreateCallback,
      moduleName: moduleName
    };
    abilityDelegator.addAbilityMonitor(monitor, addAbilityMonitorCallback);

    const want: Want = {
      bundleName: abilityDelegatorArguments.bundleName,
      abilityName: TEST_ABILITY,
      moduleName: moduleName
    };
    abilityDelegator.startAbility(want, (err: BusinessError, data: void) => {
      if (err) {
        hilog.error(DOMAIN, TAG, 'startAbility 失败: %{public}s', JSON.stringify(err) ?? '');
        return;
      }
      hilog.info(DOMAIN, TAG, 'startAbility 成功: %{public}s', JSON.stringify(data) ?? '');
    });

    hilog.info(DOMAIN, TAG, '%{public}s', 'OpenHarmonyTestRunner onRun 结束（用例由 TestAbility 驱动）');
  }
}
