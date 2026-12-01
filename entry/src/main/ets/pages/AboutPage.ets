/**
 * 关于（FR-06-6 / FR-11-11）。
 *
 * 这一页是**合规界面**，不是"彩蛋页"，有三项必须写清楚的内容：
 *   ① 非官方分支声明 —— 避免用户以为是 RustDesk 官方产物；
 *   ② 许可（AGPL-3.0-only）—— 开源义务的入口；
 *   ③ 留痕范围告知 —— 记录哪些字段、保留多久、是否上报到第三方。
 *
 * 第 ③ 项最容易被省略，但它是留痕能被接受的**前提**：
 *   被控端设备的使用者有权知道"有人连过、留下了什么"。
 *   写不出来的留痕，在审计时同样说不清，所以这里必须逐字段列明。
 *
 * 约束：本页不 import 任何 service/impl/（SL-1）。
 */

import { promptAction } from '@kit.ArkUI';

import { ServiceLocator } from '../service/ServiceLocator';
import { AppMeta, Retention } from '../common/Constants';
import { toAppError } from '../model/Types';

// ── 联系我们（0.4.86，合规口径：只放产品向联系，不放业务推广）──────────
const VENDOR_NAME_CN: string = '杭州钮赢科技有限公司';
const VENDOR_NAME_EN: string = 'HANGZHOU NEW WIN INNOVATION TECH. CO., LTD.';
const CONTACT_EMAIL: string = 'youtuhe@hznewinnovation.com';
const CONTACT_WECHAT: string = 'heyoutu';
const CONTACT_SITE: string = 'www.chinanewinnovation.com';
/** App 备案号（0.4.88）：与上架用户协议/隐私政策页脚同源 */
const APP_ICP: string = '浙ICP备2026065819号-3A';

@Entry
@Component
struct AboutPage {
  @State private appVersion: string = '';
  @State private deviceModel: string = '';
  @State private osVersion: string = '';

  aboutToAppear(): void {
    try {
      this.appVersion = ServiceLocator.system().appVersion();
      this.deviceModel = ServiceLocator.system().deviceModel();
      this.osVersion = ServiceLocator.system().osVersion();
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
    }
  }

  private async copySourceUrl(): Promise<void> {
    try {
      // 写剪贴板无需权限（读才需要安全控件）
      await ServiceLocator.system().writeClipboard(AppMeta.SOURCE_URL);
      promptAction.showToast({ message: '已复制源码地址', duration: 1500 });
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2000 });
    }
  }

  /** 联系信息点击复制（0.4.86）：邮箱/微信/官网点一下进剪贴板，免去长按选择 */
  private async copyContact(v: string): Promise<void> {
    try {
      await ServiceLocator.system().writeClipboard(v);
      promptAction.showToast({ message: '已复制', duration: 1200 });
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2000 });
    }
  }

  @Builder
  infoRow(label: string, value: string) {
    Row() {
      Text(label)
        .fontSize(13)
        .fontColor('#8FA3BF')
        .width(96)
      Text(value)
        .fontSize(13)
        .fontColor('#E6EDF7')
        .layoutWeight(1)
        .textAlign(TextAlign.End)
    }
    .width('100%')
    .padding({ top: 8, bottom: 8 })
  }

  /** 联系信息行（0.4.86）：点击整行复制值 */
  @Builder
  contactRow(label: string, value: string) {
    Row() {
      Text(label)
        .fontSize(13)
        .fontColor('#8FA3BF')
        .width(72)
      Text(value)
        .fontSize(13)
        .fontColor('#E6EDF7')
        .layoutWeight(1)
        .textAlign(TextAlign.End)
    }
    .width('100%')
    .padding({ top: 8, bottom: 8 })
    .onClick(() => {
      this.copyContact(value);
    })
  }

  @Builder
  sectionCard(title: string, content: string) {
    Column() {
      Text(title)
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor('#E6EDF7')
        .width('100%')
      Text(content)
        .fontSize(12)
        .fontColor('#8FA3BF')
        .margin({ top: 8 })
        .width('100%')
    }
    .width('100%')
    .padding(14)
    .borderRadius(12)
    .backgroundColor('#12294A')
    .margin({ top: 12 })
  }

  build() {
    Scroll() {
      Column() {
        Column() {
          Text(AppMeta.NAME)
            .fontSize(24)
            .fontWeight(FontWeight.Bold)
            .fontColor('#E6EDF7')
          Text('远即是近')
            .fontSize(13)
            .fontColor('#1B6BFF')
            .margin({ top: 6 })
          Text(`基于 ${AppMeta.UPSTREAM} 修改`)
            .fontSize(12)
            .fontColor('#8FA3BF')
            .margin({ top: 6 })
        }
        .width('100%')
        .padding({ top: 24, bottom: 16 })
        .alignItems(HorizontalAlign.Center)

        // ── 版本与设备 ───────────────────────────────────────
        Column() {
          this.infoRow('应用版本', this.appVersion.length > 0 ? this.appVersion : '—')
          Divider().color('#0B1F3A')
          this.infoRow('设备型号', this.deviceModel.length > 0 ? this.deviceModel : '—')
          Divider().color('#0B1F3A')
          this.infoRow('系统版本', this.osVersion.length > 0 ? this.osVersion : '—')
          Divider().color('#0B1F3A')
          this.infoRow('开源许可', AppMeta.LICENCE)
        }
        .width('100%')
        .padding({ left: 14, right: 14, top: 6, bottom: 6 })
        .borderRadius(12)
        .backgroundColor('#12294A')

        // ── 联系我们（0.4.86）────────────────────────────────
        // 合规口径（华为审核）：只放产品向联系与出品方信息，不放业务推广；
        // 邮箱/微信/官网点击即复制，不做跳转/二维码导流
        Column() {
          Text('联系我们')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor('#E6EDF7')
            .width('100%')
          Text('问题反馈、功能建议与合作联系：')
            .fontSize(12)
            .fontColor('#8FA3BF')
            .margin({ top: 6 })
            .width('100%')
          this.contactRow('出品方', `${VENDOR_NAME_CN}`)
          this.contactRow('（英文）', VENDOR_NAME_EN)
          this.contactRow('邮箱', CONTACT_EMAIL)
          this.contactRow('微信', CONTACT_WECHAT)
          this.contactRow('官网', CONTACT_SITE)
          this.contactRow('备案号', APP_ICP)
        }
        .width('100%')
        .padding(14)
        .borderRadius(12)
        .backgroundColor('#12294A')
        .margin({ top: 12 })

        // ── 非官方分支声明 ───────────────────────────────────
        Column() {
          Text('非官方分支声明')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor('#E8A33D')
            .width('100%')
          Text(AppMeta.NON_OFFICIAL_NOTICE)
            .fontSize(12)
            .fontColor('#E6EDF7')
            .margin({ top: 8 })
            .width('100%')
        }
        .width('100%')
        .padding(14)
        .borderRadius(12)
        .backgroundColor('#12294A')
        .margin({ top: 12 })

        /*
         * 留痕范围告知（FR-11-11）。
         * 逐字段写明，不使用"等""相关信息"这类模糊表述 ——
         * 模糊表述等于没有告知，审计时无法据此判断是否有超范围采集。
         */
        this.sectionCard('留痕记录哪些字段',
          '会话记录：会话 ID、本机 ID（控制端）、被控端 ID、双方平台、被控端主机名、'
          + '链路类型（直连/中继/未知）、开始与结束时间、时长、结果（成功/失败/中断）、'
          + '失败原因分类、本机与对端 IP（仅保留网段，如 203.0.*.*）。'
          + '登录记录：时间、账号 ID、账号名（打码，如 a***@example.com）、'
          + '动作、结果、失败原因分类、控制台地址。'
          + '不记录：密码、服务器 Key、登录令牌、剪贴板内容、屏幕画面与键盘输入内容。')

        this.sectionCard('保留多久',
          `默认 ${Retention.SESSION_DAYS} 天，下限 ${Retention.MIN_DAYS} 天且不可调低。`
          + '到期由系统按保留期自动清理，应用内不提供单条删除入口。')

        this.sectionCard('是否上报',
          '默认**不上报**：留痕仅存于本机。'
          + '只有在「设置」中打开上报开关、并在「账号」页登录自托管控制台后，'
          + '记录才会加密传输到你自己指定的控制台；未登录或网络不可达时会自动降级为纯本地留痕，'
          + '不影响远程连接功能。上报负载中不含密码、Key 与令牌。')

        // ── 源码 ─────────────────────────────────────────────
        Column() {
          Text('源码地址')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor('#E6EDF7')
            .width('100%')
          Text(AppMeta.SOURCE_URL)
            .fontSize(12)
            .fontColor('#1B6BFF')
            .margin({ top: 8 })
            .width('100%')
          Button('复制地址')
            .fontSize(13)
            .height(36)
            .margin({ top: 10 })
            .backgroundColor('#12294A')
            .fontColor('#E6EDF7')
            .onClick(() => {
              this.copySourceUrl();
            })
        }
        .width('100%')
        .padding(14)
        .borderRadius(12)
        .backgroundColor('#12294A')
        .margin({ top: 12, bottom: 24 })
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
