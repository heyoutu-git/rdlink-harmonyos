/**
 * 账号登录（FR-11-5 / FR-11-6 / FR-11-10）。
 *
 * 这一页的定位是**可选能力**：
 *   未登录时，连接、控制、留痕全部照常工作，只是上报会降级为纯本地。
 *   因此界面上要明确写出"不登录也能用"，否则用户会以为必须登录，
 *   进而把账号故障误判为应用故障。
 *
 * 安全约束：
 *   · 控制台地址由用户填写，代码里**不内置**任何默认控制台域名；
 *   · 密码只在内存里走到 login() 为止，不入 @State 之外的任何地方、
 *     不写日志、不随导航参数传递；
 *   · 登录成功与失败都会产生登录留痕（由服务层写入），本页不参与细节。
 *
 * 约束：本页不 import 任何 service/impl/（SL-1）。
 */

import { promptAction, router } from '@kit.ArkUI';

import { ServiceLocator } from '../service/ServiceLocator';
import type { LoginInput } from '../service/contract/IAccountService';
import type { AuthState } from '../service/contract/ServiceTypes';
import { maskAccountName } from '../common/Mask';
import { PrefKey } from '../common/Constants';
import { msToIso } from '../common/Time';
import { toAppError } from '../model/Types';

@Entry
@Component
struct AccountPage {
  @State private apiUrl: string = '';
  @State private username: string = '';
  @State private password: string = '';
  /** 双重验证码（账号开启 2FA 后登录必填，FR-11-2FA） */
  @State private verificationCode: string = '';
  @State private loggedIn: boolean = false;
  @State private accountId: string = '';
  @State private accountName: string = '';
  @State private currentApiUrl: string = '';
  @State private expireAt: number = 0;
  @State private busy: boolean = false;
  @State private probeText: string = '';
  /** 账号是否已开启双重验证 */
  @State private totpEnabled: boolean = false;
  /** 双重验证操作进行中（与登录 busy 分开，避免互相禁用） */
  @State private totpBusy: boolean = false;
  /** 双重验证绑定阶段：idle=未在绑定；binding=已取得密钥等待验证码确认 */
  @State private totpStage: string = 'idle';
  /** 绑定密钥（仅绑定期间驻留内存，确认/取消即清空） */
  @State private totpSecret: string = '';
  @State private totpUri: string = '';
  @State private totpCodeInput: string = '';
  /** 关闭双重验证所需的口令确认 */
  @State private disablePwd: string = '';
  /** ── 自助注册 ── true=注册模式（同卡片内切换登录/注册表单） */
  @State private registerMode: boolean = false;
  @State private displayName: string = '';
  @State private confirmPwd: string = '';
  /** ── 两段式登录（FR-11-2FA）────────────────────────────────
   *  阶段一：账号+口令 → 服务端回 2fa_required（口令本身已验证通过，且不计入
   *          防爆破失败次数）；阶段二：只重发验证码，口令在内存随行
   *          （pendingPassword）。验证码错误只清验证码留在阶段二 —— 服务端对
   *          错码计入失败次数，连错 5 次锁 15 分钟，由服务端兜底防枚举。
   */
  @State private twoFaStage: boolean = false;
  @State private twoFaHint: string = '';
  /** 阶段二随行的口令：仅存活于两次请求之间，成功/退出/登出即清空 */
  private pendingPassword: string = '';

  aboutToAppear(): void {
    this.refreshState();
    this.loadApiUrl();
  }

  private syncFrom(state: AuthState): void {
    this.loggedIn = state.loggedIn;
    this.accountId = state.accountId;
    this.accountName = state.accountName;
    this.currentApiUrl = state.apiUrl;
    this.expireAt = state.expireAt;
    this.totpEnabled = state.totpEnabled;
    if (state.apiUrl.length > 0 && this.apiUrl.length === 0) {
      this.apiUrl = state.apiUrl;
    }
  }

  private async refreshState(): Promise<void> {
    try {
      this.syncFrom(ServiceLocator.account().state());
      const s: AuthState = await ServiceLocator.account().load();
      this.syncFrom(s);
      if (s.loggedIn) {
        // 双重验证状态以服务端为准（本地只有缓存值）
        await ServiceLocator.account().refresh2faState();
        this.totpEnabled = ServiceLocator.account().state().totpEnabled;
      }
    } catch (e) {
      // 刷新失败不阻塞页面：本地缓存值仍在（静默降级）
      const err = toAppError(e);
      if (err.code !== 'NOT_LOGGED_IN') {
        promptAction.showToast({ message: err.message, duration: 2500 });
      }
    }
  }

  private async loadApiUrl(): Promise<void> {
    try {
      const saved: string = await ServiceLocator.store().getString(PrefKey.ACCOUNT_API_URL, '');
      if (saved.length > 0 && this.apiUrl.length === 0) {
        this.apiUrl = saved;
      }
    } catch (e) {
      ServiceLocator.log().warn(`读取控制台地址失败: ${toAppError(e).message}`, 'AccountPage');
    }
  }

  private async login(): Promise<void> {
    if (this.busy) {
      return;
    }
    const url: string = this.apiUrl.trim();
    if (url.length === 0) {
      promptAction.showToast({ message: '请填写自托管控制台地址', duration: 2500 });
      return;
    }
    if (this.username.trim().length === 0) {
      promptAction.showToast({ message: '请填写账号', duration: 2000 });
      return;
    }

    // ── 阶段二：口令已验证通过，本次只补验证码 ──
    if (this.twoFaStage) {
      if (this.verificationCode.trim().length === 0) {
        promptAction.showToast({ message: '请输入 6 位验证码', duration: 2000 });
        return;
      }
      this.busy = true;
      try {
        const s: AuthState = await ServiceLocator.account().login({
          apiUrl: url,
          username: this.username.trim(),
          password: this.pendingPassword,
          verificationCode: this.verificationCode
        });
        this.finishLogin(s);
      } catch (e) {
        const err = toAppError(e);
        if (err.detail === '2fa_invalid_code') {
          // 验证码错：口令仍有效，留在阶段二只清验证码，用户直接重输
          this.verificationCode = '';
          this.twoFaHint = '验证码不正确或已过期，请重输（连错 5 次将锁定 15 分钟）';
          promptAction.showToast({ message: '验证码不正确，请重试', duration: 2500 });
        } else {
          // 其它错误（锁定/网络/账号停用等）：退回阶段一重新走完整流程
          this.exitTwoFa();
          this.password = '';
          promptAction.showToast({ message: err.message, duration: 3000 });
        }
      } finally {
        this.busy = false;
      }
      return;
    }

    // ── 阶段一：账号 + 口令（不带验证码；账号未开 2FA 则直接成功） ──
    if (this.password.length === 0) {
      promptAction.showToast({ message: '请填写密码', duration: 2000 });
      return;
    }
    this.busy = true;
    try {
      const input: LoginInput = {
        apiUrl: url,
        username: this.username.trim(),
        password: this.password,
        verificationCode: ''
      };
      const s: AuthState = await ServiceLocator.account().login(input);
      this.finishLogin(s);
    } catch (e) {
      const err = toAppError(e);
      if (err.detail === '2fa_required') {
        // 口令已通过服务端验证 → 进入阶段二：收起口令框，弹验证码
        this.pendingPassword = this.password;
        this.password = '';
        this.verificationCode = '';
        this.twoFaStage = true;
        this.twoFaHint = '';
        promptAction.showToast({ message: '密码正确，请输入双重验证码', duration: 2500 });
      } else {
        // 口令错误等：清空口令强迫重输（沿用原安全约束）
        this.password = '';
        promptAction.showToast({ message: err.message, duration: 3000 });
      }
    } finally {
      this.busy = false;
    }
  }

  /** 登录成功统一收尾：清掉一切敏感驻留（口令/验证码/阶段态） */
  private finishLogin(s: AuthState): void {
    this.syncFrom(s);
    this.pendingPassword = '';
    this.password = '';
    this.verificationCode = '';
    this.twoFaStage = false;
    this.twoFaHint = '';
    promptAction.showToast({ message: '登录成功', duration: 1800 });
  }

  /** 退出两段式阶段二（用户主动返回 / 不可继续的错误） */
  private exitTwoFa(): void {
    this.twoFaStage = false;
    this.pendingPassword = '';
    this.verificationCode = '';
    this.twoFaHint = '';
  }

  /** 切到注册模式：清两段式阶段态，避免两套表单状态互相污染 */
  private enterRegister(): void {
    this.exitTwoFa();
    this.password = '';
    this.confirmPwd = '';
    this.displayName = '';
    this.verificationCode = '';
    this.registerMode = true;
  }

  /** 切回登录模式：清注册表单的口令驻留 */
  private exitRegister(): void {
    this.registerMode = false;
    this.password = '';
    this.confirmPwd = '';
    this.displayName = '';
  }

  /** 自助注册：本地校验 → 服务端注册即登录 → 复用登录收尾 */
  private async register(): Promise<void> {
    if (this.busy) {
      return;
    }
    const url: string = this.apiUrl.trim();
    if (url.length === 0) {
      promptAction.showToast({ message: '请填写自托管控制台地址', duration: 2500 });
      return;
    }
    if (this.username.trim().length === 0) {
      promptAction.showToast({ message: '请填写用户名', duration: 2000 });
      return;
    }
    if (this.password.length === 0) {
      promptAction.showToast({ message: '请填写密码', duration: 2000 });
      return;
    }
    if (this.password !== this.confirmPwd) {
      promptAction.showToast({ message: '两次输入的密码不一致', duration: 2500 });
      this.confirmPwd = '';
      return;
    }
    this.busy = true;
    try {
      const s: AuthState = await ServiceLocator.account().register({
        apiUrl: url,
        username: this.username.trim(),
        displayName: this.displayName.trim(),
        password: this.password
      });
      this.finishLogin(s);
      this.registerMode = false;
      this.displayName = '';
      this.confirmPwd = '';
    } catch (e) {
      const err = toAppError(e);
      this.password = '';
      this.confirmPwd = '';
      promptAction.showToast({ message: err.message, duration: 3500 });
    } finally {
      this.busy = false;
    }
  }

  private async logout(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    try {
      await ServiceLocator.account().logout();
      this.loggedIn = false;
      this.accountId = '';
      this.accountName = '';
      this.expireAt = 0;
      this.totpEnabled = false;
      this.resetTotpUi();
      promptAction.showToast({ message: '已登出', duration: 1800 });
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
    } finally {
      this.busy = false;
    }
  }

  // ── 双重验证（FR-11-2FA）──

  /** 绑定第一步：取得密钥并展示给用户录入验证器 */
  private async startTotp(): Promise<void> {
    if (this.totpBusy) {
      return;
    }
    this.totpBusy = true;
    try {
      const parts: string[] = await ServiceLocator.account().setup2fa();
      this.totpSecret = parts[0];
      this.totpUri = parts[1];
      this.totpCodeInput = '';
      this.totpStage = 'binding';
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 3000 });
    } finally {
      this.totpBusy = false;
    }
  }

  /** 绑定第二步：用验证器当前验证码确认启用 */
  private async confirmTotp(): Promise<void> {
    if (this.totpBusy) {
      return;
    }
    this.totpBusy = true;
    try {
      await ServiceLocator.account().enable2fa(this.totpCodeInput);
      this.totpEnabled = true;
      this.resetTotpUi();
      promptAction.showToast({ message: '双重验证已开启', duration: 2000 });
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 3000 });
    } finally {
      this.totpBusy = false;
    }
  }

  private async doDisableTotp(): Promise<void> {
    if (this.totpBusy) {
      return;
    }
    this.totpBusy = true;
    try {
      await ServiceLocator.account().disable2fa(this.disablePwd);
      this.totpEnabled = false;
      this.disablePwd = '';
      promptAction.showToast({ message: '双重验证已关闭', duration: 2000 });
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 3000 });
    } finally {
      this.totpBusy = false;
    }
  }

  /** 绑定中途放弃 / 完成：清空密钥驻留 */
  private resetTotpUi(): void {
    this.totpStage = 'idle';
    this.totpSecret = '';
    this.totpUri = '';
    this.totpCodeInput = '';
  }

  private async probe(): Promise<void> {
    const url: string = this.apiUrl.trim();
    if (url.length === 0) {
      promptAction.showToast({ message: '请填写控制台地址', duration: 2000 });
      return;
    }
    try {
      const v: string = await ServiceLocator.account().probe(url);
      this.probeText = `可达，协议版本 ${v}`;
    } catch (e) {
      this.probeText = toAppError(e).message;
    }
  }

  private async saveApiUrl(): Promise<void> {
    try {
      await ServiceLocator.account().setApiUrl(this.apiUrl.trim());
      promptAction.showToast({ message: '控制台地址已保存', duration: 1500 });
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
    }
  }

  build() {
    Scroll() {
      Column() {
        Text('账号')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor('#E6EDF7')
          .width('100%')

        Text('账号为可选项：不登录也能正常使用远程连接，仅"上报到控制台"不可用。')
          .fontSize(12)
          .fontColor('#8FA3BF')
          .margin({ top: 6 })
          .width('100%')

        // ── 当前登录态 ───────────────────────────────────────
        Column() {
          Row() {
            Text('当前状态')
              .fontSize(13)
              .fontColor('#8FA3BF')
            Blank()
            Text(this.loggedIn ? '已登录' : '未登录')
              .fontSize(13)
              .fontColor(this.loggedIn ? '#2BA471' : '#8FA3BF')
          }
          .width('100%')

          if (this.loggedIn) {
            Text(`账号：${this.accountName.length > 0 ? maskAccountName(this.accountName) : this.accountId}`)
              .fontSize(12)
              .fontColor('#E6EDF7')
              .margin({ top: 8 })
              .width('100%')
            Text(`控制台：${this.currentApiUrl}`)
              .fontSize(12)
              .fontColor('#8FA3BF')
              .margin({ top: 2 })
              .width('100%')
            Text(this.expireAt > 0 ? `令牌过期：${msToIso(this.expireAt)}` : '令牌过期时间未知')
              .fontSize(12)
              .fontColor('#8FA3BF')
              .margin({ top: 2 })
              .width('100%')

            // ── 双重验证（FR-11-2FA）──
            Divider()
              .color('#1E3A5F')
              .margin({ top: 12, bottom: 10 })
            Row() {
              Text('双重验证')
                .fontSize(13)
                .fontColor('#8FA3BF')
              Blank()
              Text(this.totpEnabled ? '已开启' : '未开启')
                .fontSize(13)
                .fontColor(this.totpEnabled ? '#2BA471' : '#8FA3BF')
            }
            .width('100%')

            if (this.totpStage === 'binding') {
              // 绑定中：展示密钥等待录入验证器
              Text('第 1 步：在验证器 App（如 Google Authenticator）中手动录入以下密钥：')
                .fontSize(12)
                .fontColor('#E6EDF7')
                .margin({ top: 10 })
                .width('100%')
              Text(this.totpSecret)
                .fontSize(14)
                .fontColor('#FFD166')
                .copyOption(CopyOptions.LocalDevice)
                .margin({ top: 4 })
                .width('100%')
              if (this.totpUri.length > 0) {
                Text(this.totpUri)
                  .fontSize(10)
                  .fontColor('#8FA3BF')
                  .copyOption(CopyOptions.LocalDevice)
                  .margin({ top: 4 })
                  .width('100%')
              }
              TextInput({ placeholder: '第 2 步：输入验证器当前的 6 位验证码', text: this.totpCodeInput })
                .fontSize(14)
                .fontColor('#E6EDF7')
                .placeholderColor('#8FA3BF')
                .backgroundColor('#0B1F3A')
                .borderRadius(8)
                .margin({ top: 10 })
                .maxLength(6)
                .onChange((v: string) => {
                  this.totpCodeInput = v;
                })
              Row() {
                Button(this.totpBusy ? '确认中…' : '确认开启')
                  .fontSize(13)
                  .height(36)
                  .layoutWeight(1)
                  .backgroundColor('#1B6BFF')
                  .onClick(() => {
                    this.confirmTotp();
                  })
                Button('取消')
                  .fontSize(13)
                  .height(36)
                  .layoutWeight(1)
                  .margin({ left: 8 })
                  .backgroundColor('#12294A')
                  .fontColor('#E6EDF7')
                  .onClick(() => {
                    this.resetTotpUi();
                  })
              }
              .width('100%')
              .margin({ top: 10 })
            } else if (!this.totpEnabled) {
              Button(this.totpBusy ? '获取中…' : '开启双重验证')
                .width('100%')
                .height(36)
                .fontSize(13)
                .margin({ top: 10 })
                .backgroundColor('#12294A')
                .fontColor('#E6EDF7')
                .onClick(() => {
                  this.startTotp();
                })
            } else {
              TextInput({ placeholder: '输入口令以关闭双重验证', text: this.disablePwd })
                .fontSize(14)
                .fontColor('#E6EDF7')
                .placeholderColor('#8FA3BF')
                .backgroundColor('#0B1F3A')
                .borderRadius(8)
                .margin({ top: 10 })
                .type(InputType.Password)
                .onChange((v: string) => {
                  this.disablePwd = v;
                })
              Button(this.totpBusy ? '关闭中…' : '关闭双重验证')
                .width('100%')
                .height(36)
                .fontSize(13)
                .margin({ top: 10 })
                .backgroundColor('#12294A')
                .fontColor('#D9534F')
                .onClick(() => {
                  this.doDisableTotp();
                })
            }

            Row() {
              Button('返回首页')
                .layoutWeight(1)
                .height(38)
                .fontSize(14)
                .backgroundColor('#1E3A5F')
                .fontColor('#E6EDF7')
                .onClick(() => {
                  router.back();
                })
              Button('登出')
                .layoutWeight(1)
                .height(38)
                .fontSize(14)
                .margin({ left: 10 })
                .backgroundColor('#D9534F')
                .onClick(() => {
                  this.logout();
                })
            }
            .width('100%')
            .margin({ top: 12 })
          }
        }
        .width('100%')
        .padding(14)
        .borderRadius(12)
        .backgroundColor('#12294A')
        .margin({ top: 12 })

        // ── 登录表单（两段式：阶段一只见地址/账号/密码；阶段二只补验证码） ──
        if (!this.loggedIn) {
          Column() {
            TextInput({ placeholder: '控制台地址，如 https://console.example.com:21114', text: this.apiUrl })
              .fontSize(14)
              .fontColor('#E6EDF7')
              .placeholderColor('#8FA3BF')
              .backgroundColor('#0B1F3A')
              .borderRadius(8)
              .onChange((v: string) => {
                this.apiUrl = v;
              })

            if (this.registerMode) {
              // ── 注册表单（与登录共用控制台地址输入）──
              TextInput({ placeholder: '用户名（字母、数字、_ . @ -，至少 3 个字符）', text: this.username })
                .fontSize(14)
                .fontColor('#E6EDF7')
                .placeholderColor('#8FA3BF')
                .backgroundColor('#0B1F3A')
                .borderRadius(8)
                .margin({ top: 10 })
                .onChange((v: string) => {
                  this.username = v;
                })

              TextInput({ placeholder: '展示名（可选，仅用于界面显示）', text: this.displayName })
                .fontSize(14)
                .fontColor('#E6EDF7')
                .placeholderColor('#8FA3BF')
                .backgroundColor('#0B1F3A')
                .borderRadius(8)
                .margin({ top: 10 })
                .onChange((v: string) => {
                  this.displayName = v;
                })

              TextInput({ placeholder: '密码（至少 12 个字符）', text: this.password })
                .fontSize(14)
                .fontColor('#E6EDF7')
                .placeholderColor('#8FA3BF')
                .backgroundColor('#0B1F3A')
                .borderRadius(8)
                .margin({ top: 10 })
                .type(InputType.Password)
                .onChange((v: string) => {
                  this.password = v;
                })

              TextInput({ placeholder: '确认密码', text: this.confirmPwd })
                .fontSize(14)
                .fontColor('#E6EDF7')
                .placeholderColor('#8FA3BF')
                .backgroundColor('#0B1F3A')
                .borderRadius(8)
                .margin({ top: 10 })
                .type(InputType.Password)
                .onChange((v: string) => {
                  this.confirmPwd = v;
                })

              Text('注册需控制台开启自助注册；注册成功即自动登录。密码不会被记录到日志或留痕中。')
                .fontSize(11)
                .fontColor('#8FA3BF')
                .margin({ top: 6 })
                .width('100%')

              Button(this.busy ? '注册中…' : '注册并登录')
                .width('100%')
                .height(42)
                .fontSize(15)
                .margin({ top: 12 })
                .backgroundColor('#1B6BFF')
                .onClick(() => {
                  this.register();
                })

              Text('已有账号？返回登录')
                .fontSize(13)
                .fontColor('#1B6BFF')
                .margin({ top: 10 })
                .onClick(() => {
                  this.exitRegister();
                })
            } else if (!this.twoFaStage) {
              TextInput({ placeholder: '账号', text: this.username })
                .fontSize(14)
                .fontColor('#E6EDF7')
                .placeholderColor('#8FA3BF')
                .backgroundColor('#0B1F3A')
                .borderRadius(8)
                .margin({ top: 10 })
                .onChange((v: string) => {
                  this.username = v;
                })

              TextInput({ placeholder: '密码', text: this.password })
                .fontSize(14)
                .fontColor('#E6EDF7')
                .placeholderColor('#8FA3BF')
                .backgroundColor('#0B1F3A')
                .borderRadius(8)
                .margin({ top: 10 })
                .type(InputType.Password)
                .onChange((v: string) => {
                  this.password = v;
                })
            }

            if (this.twoFaStage) {
              Text(`账号 ${this.username.trim()} 密码已验证，请输入验证器上的 6 位验证码`)
                .fontSize(12)
                .fontColor('#8FA3BF')
                .margin({ top: 10 })
                .width('100%')

              TextInput({ placeholder: '双重验证码（6 位数字）', text: this.verificationCode })
                .fontSize(20)
                .fontColor('#E6EDF7')
                .placeholderColor('#8FA3BF')
                .backgroundColor('#0B1F3A')
                .borderRadius(8)
                .margin({ top: 8 })
                .maxLength(6)
                .onChange((v: string) => {
                  this.verificationCode = v;
                  // 满 6 位自动提交（验证码输完即登录，免再按一次按钮）
                  if (v.length === 6 && !this.busy) {
                    this.login();
                  }
                })

              if (this.twoFaHint.length > 0) {
                Text(this.twoFaHint)
                  .fontSize(12)
                  .fontColor('#D9A441')
                  .margin({ top: 6 })
                  .width('100%')
              }

              Text('返回重新输入密码')
                .fontSize(13)
                .fontColor('#1B6BFF')
                .margin({ top: 8 })
                .onClick(() => {
                  this.exitTwoFa();
                })
            }

            if (!this.registerMode) {
              Text('密码不会被记录到日志或留痕中。')
                .fontSize(11)
                .fontColor('#8FA3BF')
                .margin({ top: 6 })
                .width('100%')

              Button(this.busy ? '验证中…' : (this.twoFaStage ? '验证并登录' : '登录'))
                .width('100%')
                .height(42)
                .fontSize(15)
                .margin({ top: 12 })
                .backgroundColor('#1B6BFF')
                .onClick(() => {
                  this.login();
                })

              if (!this.twoFaStage) {
                Text('没有账号？注册新账号')
                  .fontSize(13)
                  .fontColor('#1B6BFF')
                  .margin({ top: 10 })
                  .onClick(() => {
                    this.enterRegister();
                  })
              }
            }

            Row() {
              Button('探测控制台')
                .fontSize(13)
                .height(36)
                .layoutWeight(1)
                .backgroundColor('#12294A')
                .fontColor('#E6EDF7')
                .onClick(() => {
                  this.probe();
                })
              Button('仅保存地址')
                .fontSize(13)
                .height(36)
                .layoutWeight(1)
                .margin({ left: 8 })
                .backgroundColor('#12294A')
                .fontColor('#E6EDF7')
                .onClick(() => {
                  this.saveApiUrl();
                })
            }
            .width('100%')
            .margin({ top: 10 })

            if (this.probeText.length > 0) {
              Text(this.probeText)
                .fontSize(12)
                .fontColor('#8FA3BF')
                .margin({ top: 8 })
                .width('100%')
            }
          }
          .width('100%')
          .padding(14)
          .borderRadius(12)
          .backgroundColor('#12294A')
          .margin({ top: 12 })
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
