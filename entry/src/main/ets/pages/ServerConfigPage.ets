/**
 * 服务器配置（FR-02）。
 *
 * ⚠️ **App（ArkTS）层禁止硬编码服务器地址与 Key**（FR-02-5）。
 *    本页是「自定义服务器」的唯一录入入口：所有值都来自用户输入或用户粘贴的
 *    配置文本，App 代码里不出现任何默认 host / 默认 key。
 *    注意：Rust 核心层（fork）已内置云端默认服务器与 Key（编译期常量），
 *    用户零配置即可使用——本页填写的值是对该默认值的**覆盖**，不是必需项。
 *    UI 文案必须如实反映这一点（0.4.65 修正过一次失实文案）。
 *
 * 保存 / 应用分离：
 *    · 保存（saveProfile）只落库，不影响正在运行的核心；
 *    · 应用（applyToCore）才把配置推给核心，FR-02-4 要求**无需重启**生效。
 *   合成一个按钮会让"改错了想撤回"变得不可能 —— 保存后不点应用即可撤。
 *
 * 约束：本页不 import 任何 service/impl/（SL-1）。
 */

import { promptAction } from '@kit.ArkUI';

import { ServiceLocator } from '../service/ServiceLocator';
import type { AddrValidation } from '../service/contract/IConfigService';
import type { SvcStatus } from '../service/contract/ServiceTypes';
import { RegisterState } from '../model/Enums';
import { newServerProfile } from '../model/Records';
import type { ServerProfile } from '../model/Records';
import { toAppError } from '../model/Types';
import { relativeTime } from '../common/Time';
import { svcErrText } from '../common/ServiceErr';

import { EmptyHint } from '../view/EmptyHint';
import { SecurityPasteButton } from '../view/SecurityPasteButton';

function registerText(s: RegisterState): string {
  if (s === RegisterState.REGISTERED) {
    return '注册成功';
  }
  if (s === RegisterState.CONNECTING) {
    return '注册中';
  }
  if (s === RegisterState.FAILED) {
    return '注册失败';
  }
  return '未启动';
}

@Entry
@Component
struct ServerConfigPage {
  @State private profiles: ServerProfile[] = [];
  @State private name: string = '';
  @State private idServer: string = '';
  @State private relayServer: string = '';
  @State private serverKey: string = '';
  @State private idHint: string = '';
  @State private relayHint: string = '';
  @State private probeText: string = '';
  @State private busy: boolean = false;

  aboutToAppear(): void {
    this.reload();
  }

  private async reload(): Promise<void> {
    try {
      this.profiles = await ServiceLocator.config().listServerProfiles();
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
    }
  }

  /** 表单 → ServerProfile（id 为 0 时保存接口应视为新增） */
  private toProfile(): ServerProfile {
    const now: number = ServiceLocator.nowMs();
    const p: ServerProfile = newServerProfile(this.name.trim(), this.idServer.trim(), now);
    p.relay_server = this.relayServer.trim().length > 0 ? this.relayServer.trim() : null;
    p.server_key = this.serverKey.trim().length > 0 ? this.serverKey.trim() : null;
    return p;
  }

  private validateInputs(): boolean {
    const idv: AddrValidation = ServiceLocator.config().validateIdServer(this.idServer.trim());
    this.idHint = idv.valid ? `将保存为 ${idv.normalized}` : idv.reason;
    const rv: AddrValidation = ServiceLocator.config().validateRelayServer(this.relayServer.trim());
    // 中继留空是合法的（由 ID 服务器推导），只在"填了但格式不对"时报错
    this.relayHint = this.relayServer.trim().length === 0 ? '留空表示由 ID 服务器推导'
      : (rv.valid ? `将保存为 ${rv.normalized}` : rv.reason);
    if (!idv.valid) {
      promptAction.showToast({ message: `ID 服务器：${idv.reason}`, duration: 2500 });
      return false;
    }
    if (this.relayServer.trim().length > 0 && !rv.valid) {
      promptAction.showToast({ message: `中继服务器：${rv.reason}`, duration: 2500 });
      return false;
    }
    return true;
  }

  private async save(): Promise<void> {
    if (this.busy) {
      return;
    }
    if (!this.validateInputs()) {
      return;
    }
    if (this.name.trim().length === 0) {
      promptAction.showToast({ message: '请填写配置别名，便于在多套配置间切换', duration: 2500 });
      return;
    }
    this.busy = true;
    try {
      const id: number = await ServiceLocator.config().saveProfile(this.toProfile());
      promptAction.showToast({ message: `已保存（编号 ${id}）`, duration: 2000 });
      this.reload();
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
    } finally {
      this.busy = false;
    }
  }

  private async apply(p: ServerProfile): Promise<void> {
    try {
      await ServiceLocator.config().applyToCore(p);
      promptAction.showToast({ message: '已应用到核心，无需重启', duration: 2000 });
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
    }
  }

  private async makeDefault(id: number): Promise<void> {
    try {
      await ServiceLocator.config().setDefault(id);
      promptAction.showToast({ message: '已设为默认配置', duration: 1500 });
      this.reload();
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
    }
  }

  private async remove(id: number): Promise<void> {
    try {
      await ServiceLocator.config().removeProfile(id);
      promptAction.showToast({ message: '已删除该配置', duration: 1500 });
      this.reload();
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
    }
  }

  private async probe(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    try {
      const st: SvcStatus = await ServiceLocator.session().probeServer();
      const when: string = st.lastRegAt > 0 ? `（${relativeTime(ServiceLocator.nowMs(), st.lastRegAt)}）` : '';
      // st.err 是核心给的**机器 token**（见 common/ServiceErr.ets），必须翻译后再显示。
      // 这里是最容易看到裸 token 的地方：用户点"探测"就是想弄明白为什么连不上，
      // 给他一句 `signaling_handshake_failed` 等于什么都没说。
      const why: string = svcErrText(st.err);
      this.probeText = why.length > 0
        ? `${registerText(st.state)}${when} ${why}`
        : `${registerText(st.state)}${when}`;
    } catch (e) {
      this.probeText = toAppError(e).message;
    } finally {
      this.busy = false;
    }
  }

  private async exportCurrent(): Promise<void> {
    try {
      const text: string = ServiceLocator.config().exportProfileText(this.toProfile());
      // 写剪贴板无需权限（读才需要安全控件）
      await ServiceLocator.system().writeClipboard(text);
      promptAction.showToast({ message: '配置文本已复制到剪贴板', duration: 2000 });
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
    }
  }

  private async importText(text: string): Promise<void> {
    try {
      const p: ServerProfile = await ServiceLocator.config().parseProfileText(text);
      this.name = p.name;
      this.idServer = p.id_server;
      this.relayServer = p.relay_server !== null ? p.relay_server : '';
      this.serverKey = p.server_key !== null ? p.server_key : '';
      this.idHint = '';
      this.relayHint = '';
      promptAction.showToast({ message: '已填入表单，确认后再保存', duration: 2500 });
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
    }
  }

  private fillFrom(p: ServerProfile): void {
    this.name = p.name;
    this.idServer = p.id_server;
    this.relayServer = p.relay_server !== null ? p.relay_server : '';
    this.serverKey = p.server_key !== null ? p.server_key : '';
    this.idHint = '';
    this.relayHint = '';
  }

  @Builder
  profileCard(p: ServerProfile) {
    Column() {
      Row() {
        Text(p.name)
          .fontSize(15)
          .fontColor('#E6EDF7')
          .layoutWeight(1)
        if (p.is_default === 1) {
          Text('默认')
            .fontSize(11)
            .fontColor('#2BA471')
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .borderRadius(6)
            .backgroundColor('#0B1F3A')
        }
      }
      .width('100%')

      Text(`ID 服务器：${p.id_server}`)
        .fontSize(12)
        .fontColor('#8FA3BF')
        .margin({ top: 6 })
        .width('100%')
      Text(`中继服务器：${p.relay_server === null || p.relay_server.length === 0 ? '（由 ID 服务器推导）' : p.relay_server}`)
        .fontSize(12)
        .fontColor('#8FA3BF')
        .margin({ top: 2 })
        .width('100%')
      // Key 只显示"是否已设置"，不回显明文：截屏/录屏泄密的代价远高于操作不便
      // ⚠️ 未设置时**必须把后果写出来**：留空不等于"没有 Key"，核心会拿内嵌的官方
      //    RustDesk 公钥去兜底，服务端必然回 LICENSE_MISMATCH —— 而错误文案是
      //    "Key 不一致"，会把人引去查对端（对端没错）。详见 PITFALLS 第 40 条。
      Text(`服务器 Key：${p.server_key === null || p.server_key.length === 0 ? '（未设置 —— 连接会被服务端以「Key 不匹配」拒绝）' : '已设置'}`)
        .fontSize(12)
        .fontColor('#8FA3BF')
        .margin({ top: 2 })
        .width('100%')

      Flex({ wrap: FlexWrap.Wrap }) {
        Button('应用到核心')
          .fontSize(12)
          .height(30)
          .margin({ right: 6, top: 8 })
          .backgroundColor('#1B6BFF')
          .onClick(() => {
            this.apply(p);
          })
        Button('设为默认')
          .fontSize(12)
          .height(30)
          .margin({ right: 6, top: 8 })
          .backgroundColor('#12294A')
          .fontColor('#E6EDF7')
          .onClick(() => {
            this.makeDefault(p.id);
          })
        Button('载入表单')
          .fontSize(12)
          .height(30)
          .margin({ right: 6, top: 8 })
          .backgroundColor('#12294A')
          .fontColor('#E6EDF7')
          .onClick(() => {
            this.fillFrom(p);
          })
        Button('删除')
          .fontSize(12)
          .height(30)
          .margin({ top: 8 })
          .backgroundColor('#D9534F')
          .onClick(() => {
            this.remove(p.id);
          })
      }
      .width('100%')
    }
    .width('100%')
    .padding(14)
    .borderRadius(12)
    .backgroundColor('#12294A')
    .margin({ bottom: 10 })
  }

  build() {
    Scroll() {
      Column() {
        Text('服务器配置')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor('#E6EDF7')
          .width('100%')

        Text('默认使用 RDLink 云端服务，开箱即用无需任何配置；本页仅用于添加自建服务器（高级功能）。')
          .fontSize(12)
          .fontColor('#8FA3BF')
          .margin({ top: 6 })
          .width('100%')

        // ── 编辑表单 ─────────────────────────────────────────
        Column() {
          TextInput({ placeholder: '配置别名，如「内网」「公网」', text: this.name })
            .fontSize(14)
            .fontColor('#E6EDF7')
            .placeholderColor('#8FA3BF')
            .backgroundColor('#0B1F3A')
            .borderRadius(8)
            .onChange((v: string) => {
              this.name = v;
            })

          TextInput({ placeholder: 'ID 服务器，如 id.example.com:21116', text: this.idServer })
            .fontSize(14)
            .fontColor('#E6EDF7')
            .placeholderColor('#8FA3BF')
            .backgroundColor('#0B1F3A')
            .borderRadius(8)
            .margin({ top: 10 })
            .onChange((v: string) => {
              this.idServer = v;
              this.idHint = '';
            })

          if (this.idHint.length > 0) {
            Text(this.idHint)
              .fontSize(11)
              .fontColor(this.idHint.indexOf('将保存为') === 0 ? '#2BA471' : '#D9534F')
              .margin({ top: 4 })
              .width('100%')
          }

          TextInput({ placeholder: '中继服务器（可留空）', text: this.relayServer })
            .fontSize(14)
            .fontColor('#E6EDF7')
            .placeholderColor('#8FA3BF')
            .backgroundColor('#0B1F3A')
            .borderRadius(8)
            .margin({ top: 10 })
            .onChange((v: string) => {
              this.relayServer = v;
              this.relayHint = '';
            })

          if (this.relayHint.length > 0) {
            Text(this.relayHint)
              .fontSize(11)
              .fontColor(this.relayHint.indexOf('将保存为') === 0 ? '#2BA471' : '#8FA3BF')
              .margin({ top: 4 })
              .width('100%')
          }

          TextInput({ placeholder: '服务器 Key（服务器设了 Key 就必须填，留空会被服务端拒）', text: this.serverKey })
            .fontSize(14)
            .fontColor('#E6EDF7')
            .placeholderColor('#8FA3BF')
            .backgroundColor('#0B1F3A')
            .borderRadius(8)
            .margin({ top: 10 })
            .type(InputType.Password)
            .onChange((v: string) => {
              this.serverKey = v;
            })

          Row() {
            Button('保存配置')
              .fontSize(13)
              .height(38)
              .layoutWeight(1)
              .backgroundColor('#1B6BFF')
              .onClick(() => {
                this.save();
              })
            Button('探测连通性')
              .fontSize(13)
              .height(38)
              .layoutWeight(1)
              .margin({ left: 8 })
              .backgroundColor('#12294A')
              .fontColor('#E6EDF7')
              .onClick(() => {
                this.probe();
              })
          }
          .width('100%')
          .margin({ top: 12 })

          if (this.probeText.length > 0) {
            Text(`探测结果：${this.probeText}`)
              .fontSize(12)
              .fontColor('#8FA3BF')
              .margin({ top: 8 })
              .width('100%')
          }

          Row() {
            Button('导出配置文本')
              .fontSize(13)
              .height(36)
              .layoutWeight(1)
              .backgroundColor('#12294A')
              .fontColor('#E6EDF7')
              .onClick(() => {
                this.exportCurrent();
              })
          }
          .width('100%')
          .margin({ top: 10 })

          SecurityPasteButton({ label: '粘贴并导入配置文本', onText: (t: string): void => {
            this.importText(t);
          } })
            .margin({ top: 8 })
        }
        .width('100%')
        .padding(16)
        .borderRadius(12)
        .backgroundColor('#12294A')
        .margin({ top: 12 })

        // ── 已保存的配置 ─────────────────────────────────────
        Text(`已保存的配置（${this.profiles.length}）`)
          .fontSize(14)
          .fontColor('#E6EDF7')
          .margin({ top: 16, bottom: 8 })
          .width('100%')

        if (this.profiles.length === 0) {
          EmptyHint({
            icon: '🖧',
            title: '还没有保存任何服务器配置',
            message: '填写上面的表单并保存后，可在此切换多套配置',
            actionText: '',
            onAction: (): void => {
            }
          })
        } else {
          ForEach(this.profiles, (p: ServerProfile) => {
            this.profileCard(p)
          }, (p: ServerProfile) => `${p.id}`)
        }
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
