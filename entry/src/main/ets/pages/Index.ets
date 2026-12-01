/**
 * 首页（FR-01 / FR-02-7 / FR-03-1 的入口）。
 *
 * 职责边界：
 *   · 只做"身份展示 + 连接发起 + 导航"，**不做**会话生命周期管理 ——
 *     那是 SessionPage 的事。若在这里也监听会话状态，就会出现两个页面
 *     同时订阅同一会话、互相覆盖状态的经典竞态。
 *   · 对端 ID 通过 AppStorage 传递给会话页，而不是 router params：
 *     `router.getParams()` 返回 Object，ArkTS 既禁止 `as any`，
 *     也对 Object → Record 的强转与索引访问有约束，硬转会在运行期炸。
 *     AppStorage 是 ArkTS 原生支持的页面间传值通道，类型明确。
 *
 * 约束：本页不 import 任何 service/impl/（SL-1），服务一律从 ServiceLocator 取。
 */

import { promptAction, router } from '@kit.ArkUI';
import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';

import { ServiceLocator } from '../service/ServiceLocator';
import { defaultSessionQuery } from '../service/contract/ServiceTypes';
import type { SessionQuery, SvcStatus } from '../service/contract/ServiceTypes';
import { LinkType, RegisterState } from '../model/Enums';
import type { SessionRecord } from '../model/Records';
import { AppMeta } from '../common/Constants';
import { relativeTime } from '../common/Time';
import { platformIcon, peerListTitle } from '../common/Platform';
import { svcErrText } from '../common/ServiceErr';
import { toAppError } from '../model/Types';

import { EmptyHint } from '../view/EmptyHint';
import { SecurityPasteButton } from '../view/SecurityPasteButton';

/** 与 SessionPage 约定的传值键（两处字面量一致，避免互相 import 造成循环依赖） */
const KEY_PENDING_PEER: string = 'rdlink.pending_peer_id';

/**
 * 对端连接密码的一次性交接键（同样与 SessionPage 字面量一致）。
 *
 * ⚠️ 用 AppStorage 交接是**可接受的**，但必须**读完即刻清空**：
 * AppStorage 是进程级共享容器，任何页面都能 `get` 到键里的值。
 * SessionPage 一读到就把它置空，密码的存活期就只有"首页 → 会话页"这一跳。
 */
const KEY_PENDING_PEER_PWD: string = 'rdlink.pending_peer_pwd';

/** 首页展示的最近连接条数（0.4.24：5 → 8，对齐桌面端最近列表的容量感） */
const RECENT_LIMIT: number = 8;

// ── 收藏设备（0.4.66）──────────────────────────────────────────
/** 收藏独立 preferences 文件：与隐私门禁同款做法，轻量 JSON 数组，不动库表 */
const FAV_STORE: string = 'rdlink_favorites';
const KEY_FAVS: string = 'favorites.v1';
/** 收藏上限：防列表无限膨胀（超限提示，不静默丢弃） */
const FAV_LIMIT: number = 16;

/** 收藏设备的展示信息（对端 ID + 从本地留痕解析出的主机名/平台） */
interface FavDeviceInfo {
  peerId: string;
  /** 最近一次会话留痕里的受控主机名；查不到为 null（只显示 ID） */
  hostname: string | null;
  platform: string | null;
}

// ── 隐私同意门禁（华为应用市场上架硬要求：同意前不得进主界面/不得起服务） ──
/** 独立 preferences 文件，不与业务偏好（rdlink_prefs）混用，避免打开时序耦合 */
const PRIVACY_STORE: string = 'privacy_consent';
const KEY_PRIVACY_AGREED: string = 'privacy.agreed.v1';
/** 线上文档 URL（与 AGC 填报的地址同源，改动须两处同步） */
const URL_PRIVACY_POLICY: string = 'https://chinanewinnovation.com/privacy/rdlink/privacy-policy.html';
const URL_USER_AGREEMENT: string = 'https://chinanewinnovation.com/privacy/rdlink/user-agreement.html';

function registerStateText(s: RegisterState): string {
  if (s === RegisterState.REGISTERED) {
    return '已注册';
  }
  if (s === RegisterState.CONNECTING) {
    return '注册中';
  }
  if (s === RegisterState.FAILED) {
    return '注册失败';
  }
  return '未启动';
}

function registerStateColor(s: RegisterState): string {
  if (s === RegisterState.REGISTERED) {
    return '#2BA471';
  }
  if (s === RegisterState.CONNECTING) {
    return '#E8A33D';
  }
  if (s === RegisterState.FAILED) {
    return '#D9534F';
  }
  return '#8FA3BF';
}

function linkText(v: number | null): string {
  if (v === LinkType.DIRECT) {
    return '直连';
  }
  if (v === LinkType.RELAY) {
    return '中继';
  }
  return '未知';
}

@Entry
@Component
struct Index {
  @State myId: string = '';
  @State peerId: string = '';
  /**
   * 对端连接密码（明文，仅存在于内存）。
   *
   * ⚠️ 这个字段是**必须有的**，而且**不能给默认值**：核心对空密码照样算哈希并发出去
   * （`secure.rs::login` 无条件 `hash_password(password, …)`），而对端设了固定密码时，
   * 空密码必然被拒 —— 回的文案是 `Wrong Password`，与"密码真的打错了"**一字不差**。
   * 本项目真实踩过：症状看起来像"用户输错密码"，实际上 App 从来没有采集过密码。
   *
   * 明文只在 @State 与一次性 AppStorage 交接键里；不落库、不进日志、不进错误 detail。
   */
  @State private pwd: string = '';
  @State regState: RegisterState = RegisterState.IDLE;
  @State regErr: string = '';
  @State regAt: number = 0;
  @State recent: SessionRecord[] = [];
  /** 收藏的对端 ID 列表（保序 = 收藏先后序）；持久化见 loadFavorites/persistFavorites */
  @State favs: string[] = [];
  /** 收藏设备的展示信息（favs 变化后由 resolveFavInfos 重算） */
  @State favInfos: FavDeviceInfo[] = [];
  private favStore: preferences.Preferences | null = null;
  @State busy: boolean = false;
  private statusBound: boolean = false;
  /** startApp 已执行标记：onPageShow 据此判断可以安全刷新（门禁通过前不触发任何查询） */
  private started: boolean = false;
  /** 隐私同意门禁：true = 首启未同意，全屏拦截主界面（同意前不触发任何服务初始化） */
  @State privacyGate: boolean = false;
  private privacyStore: preferences.Preferences | null = null;

  aboutToAppear(): void {
    this.initPrivacyGate();
  }

  /**
   * 读取隐私同意标记（独立 preferences 文件）。
   * 读不出来按「未同意」兜底 —— 多弹一次只是烦，漏弹直接审核被拒。
   */
  private async initPrivacyGate(): Promise<void> {
    try {
      const opt: preferences.Options = { name: PRIVACY_STORE };
      this.privacyStore = await preferences.getPreferences(getContext(this), opt);
      const agreed = await this.privacyStore.get(KEY_PRIVACY_AGREED, false);
      if (typeof agreed === 'boolean' && agreed) {
        this.startApp();
        return;
      }
    } catch (e) {
      // 兜底：任何读失败都视为未同意，展示门禁
    }
    this.privacyGate = true;
  }

  /** 已同意后的启动序列（原 aboutToAppear 内容整体后移，门禁通过才执行） */
  private startApp(): void {
    this.started = true;
    this.bindStatus();
    this.refreshMyId();
    this.loadRecent();
    this.ensureService();
  }

  /**
   * 0.4.65 修复（华为审核问题 1）：最近连接此前只在启动时加载一次，
   * 外部数据变化（被控会话落库、子页操作后返回）必须重启应用才可见。
   * onPageShow 在页面每次显示时触发（含从子页返回、应用切回前台），
   * 未同意隐私门禁前 started=false，不会触发任何查询。
   */
  onPageShow(): void {
    if (!this.started) {
      return;
    }
    this.loadRecent();
    this.refreshMyId();
  }

  private async agreePrivacy(): Promise<void> {
    try {
      if (this.privacyStore === null) {
        const opt: preferences.Options = { name: PRIVACY_STORE };
        this.privacyStore = await preferences.getPreferences(getContext(this), opt);
      }
      await this.privacyStore.put(KEY_PRIVACY_AGREED, true);
      await this.privacyStore.flush();
    } catch (e) {
      // 写失败也放行（标记在下一次启动时还会再弹），不阻塞用户使用
    }
    this.privacyGate = false;
    this.startApp();
  }

  /** 不同意 = 拒绝服务，退出应用（市场审核要求不提供绕过路径） */
  private disagreePrivacy(): void {
    (getContext(this) as common.UIAbilityContext).terminateSelf();
  }

  /** 用系统浏览器打开协议全文（openLink 打开 http(s) 链接无需任何权限） */
  private openPrivacyDoc(url: string): void {
    try {
      (getContext(this) as common.UIAbilityContext).openLink(url);
    } catch (e) {
      promptAction.showToast({ message: '打开失败，请检查网络或浏览器', duration: 2000 });
    }
  }

  /** 门禁展示期间吞掉返回手势/返回键，杜绝未同意先进入的绕过路径 */
  onBackPress(): boolean {
    return this.privacyGate;
  }

  /**
   * 注册状态回调只需绑定一次。
   * 注意：ISessionService 只提供 onStatusChange 而没有 off —— 这是契约现状，
   * 因此这里用布尔标记保证不重复注册（重复注册会让同一状态被处理多次，
   * 表现为"已断开"提示连弹两遍）。
   */
  private bindStatus(): void {
    if (this.statusBound) {
      return;
    }
    this.statusBound = true;
    ServiceLocator.session().onStatusChange((s: SvcStatus) => {
      this.regState = s.state;
      this.regErr = s.err;
      this.regAt = s.lastRegAt;
      if (s.myId.length > 0) {
        this.myId = s.myId;
      }
      // 0.4.65：会话状态变化（开始/结束）通常伴随留痕落库，顺带刷新最近连接，
      // 让"被控会话记录"在不离开主页的情况下也能出现（loadRecent 自带 try/catch）
      this.loadRecent();
    });
    const cur: SvcStatus = ServiceLocator.session().status();
    this.regState = cur.state;
    this.regErr = cur.err;
    this.regAt = cur.lastRegAt;
    if (cur.myId.length > 0) {
      this.myId = cur.myId;
    }
  }

  private async refreshMyId(): Promise<void> {
    try {
      const id: string = await ServiceLocator.config().myId();
      if (id.length > 0) {
        this.myId = id;
      }
    } catch (e) {
      // ID 读不出来不该弹窗打断用户（核心可能还没初始化完），只记录后继续
      ServiceLocator.log().warn(`读取本机 ID 失败: ${toAppError(e).message}`, 'Index');
    }
  }

  private async ensureService(): Promise<void> {
    if (this.regState === RegisterState.REGISTERED || this.regState === RegisterState.CONNECTING) {
      return;
    }
    try {
      await ServiceLocator.session().startService();
    } catch (e) {
      // 启动失败时保留状态徽标的错误色，让用户知道"不是网络问题而是服务没起来"
      this.regErr = toAppError(e).message;
      this.regState = RegisterState.FAILED;
    }
  }

  private async loadRecent(): Promise<void> {
    try {
      const q: SessionQuery = defaultSessionQuery();
      q.limit = RECENT_LIMIT;
      const page = await ServiceLocator.audit().querySessions(q);
      this.recent = page.items;
      // 收藏展示信息依赖最近列表做缓存命中，跟在 recent 刷新之后重算
      // （0.4.65：会话状态回调也会触发 loadRecent，收藏区随留痕自动刷新）
      await this.loadFavorites();
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2000 });
    }
  }

  /**
   * 读收藏列表（0.4.66）：preferences JSON 数组，保序。
   * 读失败（文件损坏/IO 异常）按空列表继续——收藏是便利功能，不能挡主流程。
   */
  private async loadFavorites(): Promise<void> {
    try {
      if (this.favStore === null) {
        const opt: preferences.Options = { name: FAV_STORE };
        this.favStore = await preferences.getPreferences(getContext(this), opt);
      }
      const raw = await this.favStore.get(KEY_FAVS, '[]');
      this.favs = JSON.parse(raw as string) as string[];
      await this.resolveFavInfos();
    } catch (e) {
      ServiceLocator.log().warn(`读取收藏失败: ${toAppError(e).message}`, 'Index');
    }
  }

  /**
   * 收藏展示信息解析：优先命中「最近连接」缓存（免查库）；未命中的 ID 逐个
   * 查留痕表取最近一条记录的 hostname/平台。查不到就只显示 ID（不阻塞渲染）。
   */
  private async resolveFavInfos(): Promise<void> {
    const infos: FavDeviceInfo[] = [];
    for (const pid of this.favs) {
      let hostname: string | null = null;
      let platform: string | null = null;
      const hit = this.recent.find((r: SessionRecord): boolean => r.controlled_id === pid);
      if (hit !== undefined) {
        hostname = hit.controlled_hostname;
        platform = hit.controlled_platform;
      } else {
        try {
          const q: SessionQuery = defaultSessionQuery();
          q.controlledId = pid;
          q.limit = 1;
          const page = await ServiceLocator.audit().querySessions(q);
          if (page.items.length > 0) {
            hostname = page.items[0].controlled_hostname;
            platform = page.items[0].controlled_platform;
          }
        } catch (e) {
          // 单个 ID 查询失败只影响该行展示，继续解析其余收藏
        }
      }
      infos.push({ peerId: pid, hostname: hostname, platform: platform });
    }
    this.favInfos = infos;
  }

  /** 收藏/取消收藏（0.4.66）：内存态先改再持久化；超限拒绝并提示。 */
  private async toggleFavorite(peerId: string): Promise<void> {
    const idx: number = this.favs.indexOf(peerId);
    if (idx >= 0) {
      this.favs.splice(idx, 1);
      promptAction.showToast({ message: '已取消收藏', duration: 1500 });
    } else {
      if (this.favs.length >= FAV_LIMIT) {
        promptAction.showToast({ message: `收藏已满（上限 ${FAV_LIMIT} 台），请先取消一些`, duration: 2200 });
        return;
      }
      this.favs.push(peerId);
      promptAction.showToast({ message: '已收藏，可在「收藏设备」一键连接', duration: 1800 });
    }
    this.favs = this.favs.slice(); // 重新赋值触发 @State 刷新（星标即时变色）
    try {
      if (this.favStore === null) {
        const opt: preferences.Options = { name: FAV_STORE };
        this.favStore = await preferences.getPreferences(getContext(this), opt);
      }
      await this.favStore.put(KEY_FAVS, JSON.stringify(this.favs));
      await this.favStore.flush();
    } catch (e) {
      ServiceLocator.log().warn(`保存收藏失败: ${toAppError(e).message}`, 'Index');
    }
    await this.resolveFavInfos();
  }

  /** 从收藏/最近列表发起连接：与手输 ID 同一条 connect() 链路（权限/交接/跳转）。 */
  private connectById(peerId: string): void {
    this.peerId = peerId;
    this.connect();
  }

  private async copyMyId(): Promise<void> {
    if (this.myId.length === 0) {
      promptAction.showToast({ message: '本机 ID 尚未生成', duration: 2000 });
      return;
    }
    try {
      // 写剪贴板无需权限，也不需要安全控件（读才需要，见 SecurityPasteButton）
      await ServiceLocator.system().writeClipboard(this.myId);
      promptAction.showToast({ message: '已复制本机 ID', duration: 1500 });
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2000 });
    }
  }

  /**
   * 清空连接表单（0.4.65 用户需求）：对端 ID 与对端密码一并清空。
   * 密码本来就只在内存（@State），置空即抹除；不碰任何持久化数据。
   */
  private resetConnectForm(): void {
    this.peerId = '';
    this.pwd = '';
    promptAction.showToast({ message: '已清空对端 ID 与密码', duration: 1500 });
  }

  private async connect(): Promise<void> {
    const target: string = this.peerId.trim();
    if (target.length === 0) {
      promptAction.showToast({ message: '请输入对端 ID', duration: 2000 });
      return;
    }
    if (this.busy) {
      return;
    }
    this.busy = true;
    try {
      await ServiceLocator.system().ensurePermissions();
      // 只做参数交接，真正的 connect() 由会话页发起：
      // 会话页负责订阅观察者与绑定 surface，把连接动作放那里才不会漏掉任何一步
      AppStorage.setOrCreate<string>(KEY_PENDING_PEER, target);
      AppStorage.setOrCreate<string>(KEY_PENDING_PEER_PWD, this.pwd);
      await router.pushUrl({ url: 'pages/SessionPage' });
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
    } finally {
      this.busy = false;
    }
  }

  private async goto(url: string): Promise<void> {
    try {
      await router.pushUrl({ url: url });
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2000 });
    }
  }

  @Builder
  navButton(label: string, target: string) {
    Button(label)
      .fontSize(13)
      .height(40)
      .backgroundColor('#12294A')
      .fontColor('#E6EDF7')
      .layoutWeight(1)
      .margin({ right: 6, bottom: 6 })
      .onClick(() => {
        this.goto(target);
      })
  }

  build() {
    Stack() {
      Scroll() {
      Column() {
        // ── 顶部：本机 ID ─────────────────────────────────────
      Column() {
        Row() {
          Text('本机 ID')
            .fontSize(12)
            .fontColor('#8FA3BF')
          Blank()
          Text(registerStateText(this.regState))
            .fontSize(12)
            .fontColor(registerStateColor(this.regState))
        }
        .width('100%')

        Row() {
          Text(this.myId.length > 0 ? this.myId : '—')
            .fontSize(26)
            .fontWeight(FontWeight.Bold)
            .fontColor('#E6EDF7')
            .fontFamily('monospace')
            .layoutWeight(1)
          Button('复制')
            .fontSize(12)
            .height(30)
            .backgroundColor('#1B6BFF')
            .onClick(() => {
              this.copyMyId();
            })
        }
        .width('100%')
        .margin({ top: 8 })

        if (this.regErr.length > 0) {
          // 核心上报的是机器 token，翻译后再显示（见 common/ServiceErr.ets）。
          // 未知 token 会被原样返回 —— 那是刻意的，见该文件的说明 ①。
          Text(svcErrText(this.regErr))
            .fontSize(12)
            .fontColor('#D9534F')
            .margin({ top: 8 })
            .width('100%')
        } else if (this.regAt > 0) {
          Text(`最近注册成功：${relativeTime(ServiceLocator.nowMs(), this.regAt)}`)
            .fontSize(12)
            .fontColor('#8FA3BF')
            .margin({ top: 8 })
            .width('100%')
        }
      }
      .width('100%')
      .padding(16)
      .borderRadius(12)
      .backgroundColor('#12294A')

      // ── 连接区 ───────────────────────────────────────────
      Column() {
        Text('连接到其他设备')
          .fontSize(14)
          .fontColor('#E6EDF7')
          .width('100%')

        TextInput({ placeholder: '请输入对端 ID', text: this.peerId })
          .fontSize(15)
          .fontColor('#E6EDF7')
          .placeholderColor('#8FA3BF')
          .backgroundColor('#0B1F3A')
          .borderRadius(8)
          .margin({ top: 10 })
          .onChange((v: string) => {
            this.peerId = v;
          })

        /*
         * 读剪贴板填充对端 ID 必须用安全控件：
         * READ_PASTEBOARD 是受限权限，三方应用拿不到，只有用户点击
         * PasteButton 时系统才会给出一次性授权。
         */
        SecurityPasteButton({ label: '从剪贴板粘贴对端 ID', onText: (t: string): void => {
          this.peerId = t.trim();
        } })
          .margin({ top: 8 })

        /*
         * 对端连接密码。
         *
         * 为什么必须有这个输入框：核心对**空**密码也会照常算哈希并发出去，对端设了固定密码时
         * 必然被拒，而拒绝文案是 `Wrong Password` —— 与"用户打错密码"完全一样。
         * 没有这个输入框，用户就永远只有一种结果，且完全无从下手。
         *
         * 留空的语义是明确的：走"对端手动接受连接"那条路（对端没设固定密码时才有意义）。
         * 所以这里**不**做非空校验 —— 强行必填会把合法的空密码场景也堵死。
         */
        TextInput({ placeholder: '对端连接密码（对端设了固定密码时必填）', text: this.pwd })
          .type(InputType.Password)
          // 0.4.65：深色背景下系统默认眼睛图标偏暗看不清，自定义纯白双态图标
          .passwordIcon({
            onIconSrc: $r('app.media.ic_eye_off_white'),
            offIconSrc: $r('app.media.ic_eye_white')
          })
          .fontSize(15)
          .fontColor('#E6EDF7')
          .placeholderColor('#8FA3BF')
          .backgroundColor('#0B1F3A')
          .borderRadius(8)
          .margin({ top: 8 })
          .onChange((v: string) => {
            this.pwd = v;
          })

        Text('密码只保留在本次运行的内存里，不落盘、不写日志、不进留痕。')
          .fontSize(11)
          .fontColor('#8FA3BF')
          .margin({ top: 6 })
          .width('100%')

        Row({ space: 10 }) {
          Button(this.busy ? '连接中…' : '连接')
            .layoutWeight(1)
            .height(44)
            .fontSize(15)
            .backgroundColor('#1B6BFF')
            .onClick(() => {
              this.connect();
            })
          Button('重置')
            .layoutWeight(1) // 与连接等宽（0.4.85）：连接占权重 1、重置原为内容宽
            .height(44)
            .fontSize(15)
            .backgroundColor('#1A3557')
            .fontColor('#E6EDF7')
            .onClick(() => {
              this.resetConnectForm();
            })
        }
        .width('100%')
        .margin({ top: 12 })
      }
      .width('100%')
      .padding(16)
      .borderRadius(12)
      .backgroundColor('#12294A')
      .margin({ top: 12 })

      // ── 收藏设备（0.4.66）────────────────────────────────
      // 空列表整块隐藏：不收藏的用户界面零变化（与方案 A 一致）
      if (this.favInfos.length > 0) {
        Column() {
          Row() {
            Text('收藏设备')
              .fontSize(14)
              .fontColor('#E6EDF7')
              .layoutWeight(1)
            Text(`${this.favInfos.length}/${FAV_LIMIT}`)
              .fontSize(11)
              .fontColor('#8FA3BF')
          }
          .width('100%')

          Column() {
            ForEach(this.favInfos, (info: FavDeviceInfo) => {
              Row() {
                // 主区域可点 = 一键连接；★ 是**兄弟节点**而非子节点——
                // ArkUI onClick 会冒泡，星标嵌进可点行会同时触发连接
                Row() {
                  Text(platformIcon(info.platform))
                    .fontSize(22)
                    .margin({ right: 10 })
                  Column() {
                    Text(peerListTitle(info.hostname, info.peerId))
                      .fontSize(14)
                      .fontColor('#E6EDF7')
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(info.peerId)
                      .fontSize(11)
                      .fontColor('#8FA3BF')
                      .margin({ top: 2 })
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)

                  Button('重连')
                    .fontSize(12)
                    .height(28)
                    .backgroundColor('#1B6BFF')
                    .onClick(() => {
                      this.connectById(info.peerId);
                    })
                }
                .layoutWeight(1)
                .onClick(() => {
                  this.connectById(info.peerId);
                })

                Text('★')
                  .fontSize(20)
                  .fontColor('#F5C542')
                  .padding({ left: 10, right: 2, top: 4, bottom: 4 })
                  .onClick(() => {
                    this.toggleFavorite(info.peerId);
                  })
              }
              .width('100%')
              .padding({ top: 8, bottom: 8 })
            }, (info: FavDeviceInfo) => info.peerId)
          }
          .width('100%')
        }
        .width('100%')
        .padding(16)
        .borderRadius(12)
        .backgroundColor('#12294A')
        .margin({ top: 12 })
      }

      // ── 最近连接 ─────────────────────────────────────────
      Column() {
        Row() {
          Text('最近连接')
            .fontSize(14)
            .fontColor('#E6EDF7')
            .layoutWeight(1)
          Text('查看留痕')
            .fontSize(12)
            .fontColor('#1B6BFF')
            .onClick(() => {
              this.goto('pages/AuditPage');
            })
        }
        .width('100%')

        if (this.recent.length === 0) {
          EmptyHint({
            icon: '🕘',
            title: '还没有连接记录',
            message: '发起一次连接后，这里会显示最近 8 台连过的设备，点一下即可再连',
            actionText: '',
            onAction: (): void => {
            }
          })
        } else {
          Column() {
            ForEach(this.recent, (rec: SessionRecord) => {
              Row() {
                // 主区域（图标/信息/重连）可点 = 再连接；★ 为兄弟节点防冒泡
                Row() {
                  Text(platformIcon(rec.controlled_platform))
                    .fontSize(22)
                    .margin({ right: 10 })
                  Column() {
                    Text(peerListTitle(rec.controlled_hostname, rec.controlled_id))
                      .fontSize(14)
                      .fontColor('#E6EDF7')
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(`${rec.controlled_id} · ${linkText(rec.link_type)} · ${relativeTime(ServiceLocator.nowMs(), rec.started_at)}`)
                      .fontSize(11)
                      .fontColor('#8FA3BF')
                      .margin({ top: 2 })
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)

                  Button('重连')
                    .fontSize(12)
                    .height(28)
                    .backgroundColor('#1B6BFF')
                    .onClick(() => {
                      this.connectById(rec.controlled_id);
                    })
                }
                .layoutWeight(1)
                .onClick(() => {
                  // 0.4.24：整行可点 = 再连接（桌面端最近列表同款交互；
                  // 右侧「重连」按钮保留，只是显性提示）。
                  this.connectById(rec.controlled_id);
                })

                // 收藏开关（0.4.66）：★ 已收藏 / ☆ 未收藏；点击切换并持久化
                Text(this.favs.includes(rec.controlled_id) ? '★' : '☆')
                  .fontSize(20)
                  .fontColor(this.favs.includes(rec.controlled_id) ? '#F5C542' : '#8FA3BF')
                  .padding({ left: 10, right: 2, top: 4, bottom: 4 })
                  .onClick(() => {
                    this.toggleFavorite(rec.controlled_id);
                  })
              }
              .width('100%')
              .padding({ top: 8, bottom: 8 })
              .borderRadius(8)
            }, (rec: SessionRecord) => rec.session_id)
          }
          .width('100%')
        }
      }
      .width('100%')
      .padding(16)
      .borderRadius(12)
      .backgroundColor('#12294A')
      .margin({ top: 12 })

      // ── 导航 ─────────────────────────────────────────────
      Flex({ wrap: FlexWrap.Wrap }) {
        this.navButton('地址簿', 'pages/AddressBookPage')
        this.navButton('服务器配置', 'pages/ServerConfigPage')
        this.navButton('设置', 'pages/SettingsPage')
        this.navButton('留痕', 'pages/AuditPage')
        this.navButton('账号', 'pages/AccountPage')
        this.navButton('关于', 'pages/AboutPage')
      }
      .width('100%')
      .margin({ top: 12 })

      Text(AppMeta.NON_OFFICIAL_NOTICE)
        .fontSize(11)
        .fontColor('#8FA3BF')
        .margin({ top: 16, bottom: 8 })
        .textAlign(TextAlign.Center)
      }
      .width('100%')
      .padding(16)
      .backgroundColor('#0B1F3A')
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#0B1F3A')
    .scrollBar(BarState.Auto)
    // 0.4.64 边界越界规范：滑到边界给回弹效果（华为上架检测 UX 警告项）
    .edgeEffect(EdgeEffect.Spring)

      if (this.privacyGate) {
        this.privacyGateBuilder()
      }
    }
    .width('100%')
    .height('100%')
  }

  /**
   * 首启隐私同意门禁（全屏遮罩 + 卡片）。
   * 审核要求：① 同意前不可进入主界面（本遮罩拦在 Stack 顶层）；② 不得提供
   * 绕过路径（返回键被 onBackPress 吞掉，「不同意」直接退出应用）；
   * ③ 协议全文可达（点击链接用系统浏览器打开线上版）。
   */
  @Builder
  privacyGateBuilder() {
    Column() {
      Column() {
        Text('服务协议与隐私政策')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor('#E6EDF7')
          .margin({ bottom: 14 })

        Text('欢迎使用 RDLink。在你使用本应用前，请阅读并了解以下条款：')
          .fontSize(14)
          .fontColor('#C9D6E8')
          .margin({ bottom: 10 })

        Text('为提供远程控制与连接审计功能，本应用会收集账号信息、设备信息与连接留痕（含连接时间、方式与设备标识）；会话与登录留痕默认保留 365 天，到期自动清理；登录令牌经设备可信环境加密存储。我们不会将你的信息用于广告推送或提供给无关第三方。')
          .fontSize(13)
          .fontColor('#8FA3BF')
          .lineHeight(20)
          .margin({ bottom: 10 })

        Flex({ wrap: FlexWrap.Wrap }) {
          Text('《隐私政策》')
            .fontSize(13)
            .fontColor('#1B6BFF')
            .margin({ right: 16, bottom: 8 })
            .onClick(() => {
              this.openPrivacyDoc(URL_PRIVACY_POLICY);
            })
          Text('《用户服务协议》')
            .fontSize(13)
            .fontColor('#1B6BFF')
            .margin({ bottom: 8 })
            .onClick(() => {
              this.openPrivacyDoc(URL_USER_AGREEMENT);
            })
        }
        .width('100%')
        .margin({ bottom: 6 })

        Text('点击「同意并继续」即表示你已阅读并同意上述全部条款。')
          .fontSize(12)
          .fontColor('#8FA3BF')
          .margin({ bottom: 16 })

        Row() {
          Button('不同意')
            .fontSize(14)
            .height(42)
            .layoutWeight(1)
            .backgroundColor('#12294A')
            .fontColor('#8FA3BF')
            .margin({ right: 10 })
            .onClick(() => {
              this.disagreePrivacy();
            })
          Button('同意并继续')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .height(42)
            .layoutWeight(1)
            .backgroundColor('#1B6BFF')
            .fontColor('#FFFFFF')
            .onClick(() => {
              this.agreePrivacy();
            })
        }
        .width('100%')
      }
      .width('86%')
      .padding(20)
      .borderRadius(16)
      .backgroundColor('#12294A')
      .border({ width: 1, color: '#1E3A5F' })
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#061527F2')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
  }
}
