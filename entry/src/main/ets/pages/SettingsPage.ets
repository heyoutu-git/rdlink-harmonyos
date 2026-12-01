/**
 * 设置（FR-06 / FR-11-3 / FR-11-5）。
 *
 * 写法要点：
 *   · 一次性 `load()` 拿 SettingsSnapshot 再绑定到 @State，而不是每个开关
 *     各自读一次 Preferences —— 后者会在快速切换时出现"上一个开关把下一个
 *     开关的旧值写回"的覆盖问题（读改写不是原子的）。
 *   · 每个开关改动即落盘（setXxx 内部持久化），不设"保存"按钮：
 *     远程控制类应用最怕"改了没生效"，落盘即时化可消除这个歧义。
 *
 * 保留期下限 180 天是**合规要求**，不是性能建议（PRD §3.9）：
 *   留痕的意义在于事后可追溯，若允许缩短到几天，留痕就形同虚设。
 *   因此这里在 UI 上明确写出下限，并在提交前拦截。
 *
 * 约束：本页不 import 任何 service/impl/（SL-1）。
 */

import { promptAction } from '@kit.ArkUI';

import { ServiceLocator } from '../service/ServiceLocator';
import type { SettingsSnapshot } from '../service/contract/ServiceTypes';
import { QualityLevel, ViewStyle } from '../model/Enums';
import { Retention } from '../common/Constants';
import { toAppError } from '../model/Types';

const QUALITY_ORDER: QualityLevel[] = [
  QualityLevel.SMOOTH,
  QualityLevel.BALANCED,
  QualityLevel.HD,
  QualityLevel.CUSTOM
];
const QUALITY_NAMES: string[] = ['流畅', '均衡', '高清', '自定义'];

const VIEW_STYLE_ORDER: ViewStyle[] = [ViewStyle.ORIGINAL, ViewStyle.FIT];
const VIEW_STYLE_NAMES: string[] = ['原始尺寸', '适应窗口'];

const LOG_LEVELS: string[] = ['DEBUG', 'INFO', 'WARN', 'ERROR'];

const TIMEOUT_MIN: number = 3000;
const TIMEOUT_MAX: number = 60000;

@Entry
@Component
struct SettingsPage {
  @State private loaded: boolean = false;
  @State private punchHoleUdp: boolean = true;
  @State private disableUdp: boolean = false;
  @State private forceRelay: boolean = false;
  @State private connectTimeoutMs: number = 18000;
  @State private viewStyleIndex: number = 1;
  @State private qualityIndex: number = 1;
  @State private showRemoteCursor: boolean = true;
  @State private requireBiometric: boolean = false;
  @State private logLevel: string = 'INFO';
  @State private logLevelIndex: number = 1;
  @State private auditEnabled: boolean = true;
  @State private auditReportEnabled: boolean = false;
  @State private retentionDays: string = '365';
  @State private auditMaskIp: boolean = true;
  @State private pending: number = 0;

  aboutToAppear(): void {
    this.load();
  }

  private async load(): Promise<void> {
    try {
      const s: SettingsSnapshot = await ServiceLocator.config().load();
      this.punchHoleUdp = s.punchHoleUdp;
      this.disableUdp = s.disableUdp;
      this.forceRelay = s.forceRelay;
      this.connectTimeoutMs = s.connectTimeoutMs;
      this.viewStyleIndex = this.indexOfViewStyle(s.viewStyle);
      this.qualityIndex = this.indexOfQuality(s.imageQuality);
      this.showRemoteCursor = s.showRemoteCursor;
      this.requireBiometric = s.requireBiometric;
      this.logLevel = s.logLevel;
      // ⚠️ 存储里是**小写**（setLogLevel 先 toLowerCase 再存），而 LOG_LEVELS 是大写
      //    —— 直接 indexOf 永远 -1，兜底成 1，界面就永远显示 INFO，
      //    让用户以为设置没保存（2026-09-28 排查日志问题时实锤）。必须大小写不敏感。
      const lvIdx: number = LOG_LEVELS.findIndex((x: string): boolean =>
        x.toLowerCase() === s.logLevel.toLowerCase());
      this.logLevelIndex = lvIdx >= 0 ? lvIdx : 1;
      this.auditEnabled = s.auditEnabled;
      this.auditReportEnabled = s.auditReportEnabled;
      this.retentionDays = `${s.auditRetentionDays}`;
      this.auditMaskIp = s.auditMaskIp;
      this.loaded = true;
      this.pending = await ServiceLocator.audit().pendingCount();
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
    }
  }

  private indexOfQuality(q: QualityLevel): number {
    for (let i = 0; i < QUALITY_ORDER.length; i++) {
      if (QUALITY_ORDER[i] === q) {
        return i;
      }
    }
    return 1;
  }

  private indexOfViewStyle(v: ViewStyle): number {
    for (let i = 0; i < VIEW_STYLE_ORDER.length; i++) {
      if (VIEW_STYLE_ORDER[i] === v) {
        return i;
      }
    }
    return 1;
  }

  /** 统一的写盘入口：任何失败都要 toast，绝不能静默吞掉 */
  private async apply(op: Promise<void>, okMsg: string): Promise<void> {
    try {
      await op;
      if (okMsg.length > 0) {
        promptAction.showToast({ message: okMsg, duration: 1200 });
      }
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
      // 写盘失败后回滚到服务层的真实值，避免 UI 显示与实际不符
      this.load();
    }
  }

  @Builder
  sectionTitle(text: string) {
    Text(text)
      .fontSize(13)
      .fontColor('#8FA3BF')
      .margin({ top: 18, bottom: 8 })
      .width('100%')
  }

  @Builder
  switchRow(label: string, desc: string, value: boolean, onToggle: (v: boolean) => void) {
    Row() {
      Column() {
        Text(label)
          .fontSize(14)
          .fontColor('#E6EDF7')
        if (desc.length > 0) {
          Text(desc)
            .fontSize(11)
            .fontColor('#8FA3BF')
            .margin({ top: 2 })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      Toggle({ type: ToggleType.Switch, isOn: value })
        .selectedColor('#1B6BFF')
        .onChange((v: boolean) => {
          onToggle(v);
        })
    }
    .width('100%')
    .padding({ top: 10, bottom: 10 })
  }

  @Builder
  selectRow(label: string, names: string[], index: number, onPick: (i: number) => void) {
    Row() {
      Text(label)
        .fontSize(14)
        .fontColor('#E6EDF7')
        .layoutWeight(1)
      Select(names.map((n: string) => {
        const opt: SelectOption = { value: n };
        return opt;
      }))
        .selected(index)
        .value(names.length > index ? names[index] : '')
        // Select 没有 .fontSize()，字号归通用属性 .font() 管
        .font({ size: 12 })
        .fontColor('#E6EDF7')
        .backgroundColor('#0B1F3A')
        .height(32)
        .onSelect((i: number) => {
          onPick(i);
        })
    }
    .width('100%')
    .padding({ top: 10, bottom: 10 })
  }

  build() {
    Scroll() {
      Column() {
        Text('设置')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor('#E6EDF7')
          .width('100%')

        if (!this.loaded) {
          Text('正在载入设置…')
            .fontSize(12)
            .fontColor('#8FA3BF')
            .margin({ top: 12 })
            .width('100%')
        }

        // ── 画质与显示 ────────────────────────────────────────
        this.sectionTitle('画质与显示')

        Column() {
          this.selectRow('画质档位', QUALITY_NAMES, this.qualityIndex, (i: number): void => {
            this.qualityIndex = i;
            this.apply(ServiceLocator.config().setImageQuality(QUALITY_ORDER[i]), '画质已更新');
          })
          Divider().color('#0B1F3A')
          this.selectRow('画布模式', VIEW_STYLE_NAMES, this.viewStyleIndex, (i: number): void => {
            this.viewStyleIndex = i;
            this.apply(ServiceLocator.config().setViewStyle(VIEW_STYLE_ORDER[i]), '画布模式已更新');
          })
          Divider().color('#0B1F3A')
          this.switchRow('显示远端光标', '关闭后仅显示本机光标，可减少视觉干扰', this.showRemoteCursor,
            (v: boolean): void => {
              this.showRemoteCursor = v;
              this.apply(ServiceLocator.config().setShowRemoteCursor(v), '');
            })
        }
        .width('100%')
        .padding(14)
        .borderRadius(12)
        .backgroundColor('#12294A')

        // ── 网络 ─────────────────────────────────────────────
        this.sectionTitle('网络')

        Column() {
          this.switchRow('UDP 打洞', '开启后优先尝试直连，直连延迟最低', this.punchHoleUdp,
            (v: boolean): void => {
              this.punchHoleUdp = v;
              this.apply(ServiceLocator.config().setPunchHoleUdp(v), '');
            })
          Divider().color('#0B1F3A')
          this.switchRow('禁用 UDP', '仅走 TCP；在屏蔽 UDP 的网络下使用', this.disableUdp,
            (v: boolean): void => {
              this.disableUdp = v;
              this.apply(ServiceLocator.config().setDisableUdp(v), '');
            })
          Divider().color('#0B1F3A')
          this.switchRow('强制中继', '始终经中继转发，用于排查直连问题', this.forceRelay,
            (v: boolean): void => {
              this.forceRelay = v;
              this.apply(ServiceLocator.config().setForceRelay(v), '');
            })

          Column() {
            Text(`连接超时：${this.connectTimeoutMs} ms`)
              .fontSize(14)
              .fontColor('#E6EDF7')
              .width('100%')
            Slider({
              value: this.connectTimeoutMs,
              min: TIMEOUT_MIN,
              max: TIMEOUT_MAX,
              step: 1000
            })
              .width('100%')
              .margin({ top: 6 })
              .selectedColor('#1B6BFF')
              .onChange((v: number, _mode: SliderChangeMode) => {
                this.connectTimeoutMs = Math.round(v);
              })
          }
          .width('100%')
          .padding({ top: 10, bottom: 6 })

          Button('应用超时设置')
            .fontSize(12)
            .height(32)
            .backgroundColor('#1B6BFF')
            .onClick(() => {
              this.apply(ServiceLocator.config().setConnectTimeoutMs(this.connectTimeoutMs), '超时已更新');
            })
        }
        .width('100%')
        .padding(14)
        .borderRadius(12)
        .backgroundColor('#12294A')

        // ── 留痕 ─────────────────────────────────────────────
        this.sectionTitle('留痕')

        Column() {
          this.switchRow('启用本地留痕', '关闭后不再新增会话与登录记录（已有记录仍按保留期保留）',
            this.auditEnabled, (v: boolean): void => {
              this.auditEnabled = v;
              this.apply(ServiceLocator.config().setAuditEnabled(v), '');
            })
          Divider().color('#0B1F3A')
          this.switchRow('上报到控制台', '需先登录；未登录时自动降级为纯本地留痕，不影响连接功能',
            this.auditReportEnabled, (v: boolean): void => {
              this.auditReportEnabled = v;
              this.apply(ServiceLocator.config().setAuditReportEnabled(v), '');
            })
          Divider().color('#0B1F3A')
          this.switchRow('导出时打码 IP', '导出文件与上报负载中的 IP 一律只保留网段',
            this.auditMaskIp, (v: boolean): void => {
              this.auditMaskIp = v;
              this.apply(ServiceLocator.config().setAuditMaskIp(v), '');
            })

          Column() {
            Text('保留期（天）')
              .fontSize(14)
              .fontColor('#E6EDF7')
              .width('100%')
            TextInput({ placeholder: `${Retention.MIN_DAYS}`, text: this.retentionDays })
              .fontSize(14)
              .fontColor('#E6EDF7')
              .placeholderColor('#8FA3BF')
              .backgroundColor('#0B1F3A')
              .borderRadius(8)
              .margin({ top: 8 })
              .type(InputType.Number)
              .onChange((v: string) => {
                this.retentionDays = v;
              })
            Text(`合规要求：保留期不得低于 ${Retention.MIN_DAYS} 天，且不支持手工删除单条记录。`)
              .fontSize(11)
              .fontColor('#E8A33D')
              .margin({ top: 6 })
              .width('100%')
            Button('应用保留期')
              .fontSize(12)
              .height(32)
              .margin({ top: 8 })
              .backgroundColor('#1B6BFF')
              .onClick(() => {
                const days: number = Number.parseInt(this.retentionDays, 10);
                if (Number.isNaN(days)) {
                  promptAction.showToast({ message: '请输入整数天数', duration: 2000 });
                  return;
                }
                if (days < Retention.MIN_DAYS) {
                  // 就地拦截：与其让服务层抛错再弹一次，不如在输入处说清下限
                  promptAction.showToast({
                    message: `保留期不得低于 ${Retention.MIN_DAYS} 天`,
                    duration: 2500
                  });
                  return;
                }
                this.apply(ServiceLocator.config().setAuditRetentionDays(days), '保留期已更新');
              })
          }
          .width('100%')
          .padding({ top: 10, bottom: 6 })

          Text(`待补传记录：${this.pending} 条`)
            .fontSize(12)
            .fontColor(this.pending > 0 ? '#E8A33D' : '#8FA3BF')
            .width('100%')
        }
        .width('100%')
        .padding(14)
        .borderRadius(12)
        .backgroundColor('#12294A')

        // ── 安全与日志 ───────────────────────────────────────
        this.sectionTitle('安全与日志')

        Column() {
          this.switchRow('连接前生物识别', '发起连接前校验指纹/人脸', this.requireBiometric,
            (v: boolean): void => {
              this.requireBiometric = v;
              this.apply(ServiceLocator.config().setRequireBiometric(v), '');
            })
          Divider().color('#0B1F3A')
          this.selectRow('日志级别', LOG_LEVELS, this.logLevelIndex, (i: number): void => {
            this.logLevelIndex = i;
            this.logLevel = LOG_LEVELS[i];
            this.apply(ServiceLocator.config().setLogLevel(LOG_LEVELS[i]), '日志级别已更新');
          })
          Text('日志中不记录密码、令牌与服务器 Key。')
            .fontSize(11)
            .fontColor('#8FA3BF')
            .margin({ top: 6 })
            .width('100%')
        }
        .width('100%')
        .padding(14)
        .borderRadius(12)
        .backgroundColor('#12294A')
        .margin({ bottom: 24 })
      }
      .width('100%')
      .padding(16)
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#0B1F3A')
    .scrollBar(BarState.Auto)
    // 0.4.64 边界越界规范：滑到边界给回弹效果（华为上架检测 UX 警告项）
    .edgeEffect(EdgeEffect.Spring)
  }
}
