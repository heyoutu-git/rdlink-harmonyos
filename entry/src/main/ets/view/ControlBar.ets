/**
 * 会话内控制条（FR-03-9/10）。
 *
 * 设计原则：控制条**只发意图，不碰服务**。
 *   所有动作都以回调抛给会话页，由会话页调用 ISessionService 并处理异常。
 *   理由：控制条若在内部直接 await 服务，异常就得在组件里再 toast 一遍，
 *   与页面的错误处理形成两套口径；且组件被复用（如将来画中画）时会重复调用服务。
 *
 * ════════════════════════════════════════════════════════════════
 *  图标来源：**系统内置 symbol 字体**（`sys.symbol.*`），不是 HDS 图标库
 *
 *  · 约束 5 禁的是 HDS（`@hms.hds.*` 那套 HSP）：真机未预装该 HSP，运行期会崩。
 *    本文件用的是 `SymbolGlyph` + `sys.symbol` 前缀的系统 symbol 资源，走系统 ROM 里的
 *    symbol 字体，不发包、不依赖 HSP ⇒ 与约束 5 不冲突。
 *  · ⚠️ **名称必须逐个来自 SDK 清单**，不能凭印象写：
 *    `sdk/default/openharmony/ets/build-tools/ets-loader/sysResource.js` 的 `symbol:` 段
 *    是唯一权威（本机实测 4041 个）。
 *    ✅ 好消息：`check arkts` 带 `resource-name-check`，写错名字会**当 error 报出来**
 *    （不是静默空白）—— 所以这一层校验必须跑，别只看编译是否成功。
 *    ⚠️ 它扫的是**源文件文本**，连注释里的写法都算：注释里别留下任何
 *    带 sys.symbol 前缀的"示例名"，否则会被当成真资源名校验并报 Unknown resource name。
 *  · 本文件用到：power / keyboard / square_grid_2x2 / text_clipboard / display / full_screen / exit_full_screen
 *    （0.4.66：鼠标左/右键与触控板改用自定义 PNG 图标 app.media.ic_mouse_left / ic_mouse_right / ic_touchpad，
 *    线条已重着色为 #E6EDF7 浅色 + 透明底，深色按钮上直接渲染）
 *
 *  ⚠️ **提示层不能参与布局**：hover 提示若用普通子组件"撑"出来，
 *    Flex 的换行结果会在鼠标移入的瞬间变化（按钮跳到下一行），比没有提示更糟。
 *    这里用「固定尺寸 Stack + translate 偏移 + Visibility.Hidden」保证任何 hover 状态下
 *    布局完全一致，并给提示层加 `hitTestBehavior(HitTestMode.None)` 让鼠标穿透，
 *    否则提示会挡住相邻按钮的 hover 判定。
 * ════════════════════════════════════════════════════════════════
 *
 * 布局用 Flex 换行而不是固定一行：手机上按钮塞一行会挤压到看不清，
 * 换行在平板/横屏下又自动铺满，比写两套断点布局更省事也更稳。
 */

/** 图标按钮尺寸；提示层靠它保持布局稳定，故抽成常量避免两处写错 */
const ICON_W: number = 34;
const ICON_H: number = 30;
/** 提示层相对按钮中心的偏移（负值 = 向上） */
const TIP_OFFSET_Y: number = -32;
const TIP_BG: string = '#F0F4FA';
const TIP_FG: string = '#0B1F3A';
const BTN_BG: string = '#12294A';
const BTN_BG_ACTIVE: string = '#1B6BFF';
const BTN_BG_DANGER: string = '#D9534F';
const BTN_FG: string = '#E6EDF7';

/**
 * iconButton 的参数包 —— **必须按引用传递**（0.4.38 教训）：
 * @Builder 按位置传参（按值）时，状态变化**不会**触发 Builder 内 UI 刷新
 * （ArkUI 官方文档明确行为），mic/键盘/全屏等所有状态图标都会"点了不变"。
 * 改为传单个对象字面量（按引用），字面量属性引用的状态变化会刷新 Builder。
 */
interface IconBtnP {
  key: string;
  /** 系统 symbol 资源名（与 img 二选一） */
  sym?: Resource;
  /** 自定义 PNG 图标（0.4.66：鼠标左/右键、触控板；与 sym 二选一） */
  img?: Resource;
  /** 图标下方的名称文字（0.4.66 新增；缺省 = 不显示名称） */
  label?: string;
  tip: string;
  bg: string;
  badge: string;
  onTap: () => void;
}

@Component
export struct ControlBar {
  @Prop qualityIndex: number = 1;
  @Prop qualityNames: string[] = [];
  @Prop displayIndex: number = 0;
  @Prop displayCount: number = 1;
  @Prop fullscreen: boolean = false;
  @Prop keyboardOpen: boolean = false;
  /** 快捷键面板展开状态（FR-03-11，面板本体在会话页渲染） */
  @Prop shortcutOpen: boolean = false;
  /** 拖动模式：开 = 单指拖动等价左键按住拖（拖选文字/拖滚动条），关 = 纯移动光标 */
  @Prop dragMode: boolean = false;
  /** 右键模式（0.4.41）：开 = 下一次轻点发送鼠标右键（发完由会话页自动复位） */
  @Prop mouseRight: boolean = false;
  /** 触控板精度模式（0.4.66）：开 = 手指滑动相对移动远端指针，小按钮可逼近后再点 */
  @Prop touchpadMode: boolean = false;
  /** 放大镜查看工具（0.4.76）：开 = 手指按住拖动，圈显示指下远端画面 3 倍放大（只看不点） */
  @Prop magnifierMode: boolean = false;
  /** 滚动锁（0.4.96）：开 = 远端已进入中键自动滚动（sticky），轻点画布退出 */
  @Prop autoScrollOn: boolean = false;
  /** 远端声音开关（0.4.35 单向听声） */
  @Prop audioOn: boolean = true;
  /** 远端音量 0~100（Slider 值域） */
  @Prop audioVolume: number = 100;
  /** 麦克风开关（0.4.37 双向语音） */
  @Prop micOn: boolean = false;

  /**
   * 底部导航条避让高度（vp，0.4.64）。
   * 窗口默认沉浸式时控制条会压进手势条区域，由会话页量出导航条高度传入；
   * 0 = 未量到（退回原有 10vp padding）。
   */
  @Prop bottomInset: number = 0;

  /**
   * 当前被悬停的图标键（'' = 无）。
   * 只驱动提示层的可见性，**不参与任何业务判断** —— 别把它当"选中项"用。
   */
  @State private hoverKey: string = '';

  onDisconnect: () => void = (): void => {
  };
  onQuality: (index: number) => void = (): void => {
  };
  onToggleFullscreen: () => void = (): void => {
  };
  onToggleKeyboard: () => void = (): void => {
  };
  onToggleShortcuts: () => void = (): void => {
  };
  onToggleDrag: () => void = (): void => {
  };
  onToggleMouseRight: () => void = (): void => {
  };
  onToggleTouchpad: () => void = (): void => {
  };
  onToggleMagnifier: () => void = (): void => {
  };
  onToggleAutoScroll: () => void = (): void => {
  };
  onSwitchDisplay: () => void = (): void => {
  };
  onClipboard: () => void = (): void => {
  };
  onToggleAudio: () => void = (): void => {
  };
  onAudioVolume: (v: number) => void = (_v: number): void => {
  };
  onToggleMic: () => void = (): void => {
  };

  /**
   * 图标按钮。
   *
   * · key    悬停键（唯一，勿复用）
   * · sym    系统 symbol 资源，名称须来自 SDK 清单
   * · p     参数包（对象字面量调用 = 按引用，状态变化能刷新图标，见 IconBtnP）
   */
  @Builder
  iconButton(p: IconBtnP) {
    Column() {
      Stack({ alignContent: Alignment.Center }) {
        Button() {
          if (p.img !== undefined) {
            // 自定义 PNG：线条已重着色为 #E6EDF7（与其他 symbol 图标同色系）、
            // 透明底，深色/蓝色激活态按钮上都清晰（资源处理脚本 2026-11-26）
            Image(p.img)
              .width(17)
              .height(17)
              .objectFit(ImageFit.Contain)
          } else {
            SymbolGlyph(p.sym!)
              .fontSize(17)
              .fontColor([BTN_FG])
          }
        }
        .type(ButtonType.Normal)
        .width(ICON_W)
        .height(ICON_H)
        .padding(0)
        .backgroundColor(p.bg)
        .borderRadius(8)
        .accessibilityText(p.tip)
        .onClick(() => {
          p.onTap();
        })
        .onHover((isHover: boolean): void => {
          // 只在"自己是被悬停的那个"时清空，避免快速划过时后一个按钮的 onHover(false)
          // 把前一个按钮刚设上的提示误清（鼠标在相邻按钮间移动必然产生这种交错）
          if (isHover) {
            this.hoverKey = p.key;
          } else if (this.hoverKey === p.key) {
            this.hoverKey = '';
          }
        })

        if (p.badge.length > 0) {
          Text(p.badge)
            .fontSize(8)
            .fontColor('#FFFFFF')
            .backgroundColor(BTN_BG_ACTIVE)
            .borderRadius(4)
            .padding({ left: 3, right: 3, top: 1, bottom: 1 })
            .offset({ x: 13, y: -11 })
            .hitTestBehavior(HitTestMode.None)
        }

        Text(p.tip)
          .fontSize(11)
          .fontColor(TIP_FG)
          .backgroundColor(TIP_BG)
          .borderRadius(6)
          .padding({ left: 8, right: 8, top: 3, bottom: 3 })
          .maxLines(1)
          .translate({ y: TIP_OFFSET_Y })
          .visibility(this.hoverKey === p.key ? Visibility.Visible : Visibility.Hidden)
          // 穿透：提示层悬在按钮上方，若参与命中测试会遮住上面的组合键按钮
          .hitTestBehavior(HitTestMode.None)
      }
      .width(ICON_W)
      .height(ICON_H)

      // 图标名称（0.4.66）：左键/右键/触控板等，位于按钮正下方
      if (p.label !== undefined && p.label.length > 0) {
        Text(p.label)
          .fontSize(10)
          .fontColor('#8FA3BF')
          .margin({ top: 2 })
          .maxLines(1)
      }
    }
    .margin({ right: 6, bottom: 6 })
  }

  build() {
    Column() {
      Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
        this.iconButton({
          key: 'disconnect',
          sym: $r('sys.symbol.power'),
          label: '断开',
          tip: '断开',
          bg: BTN_BG_DANGER,
          badge: '',
          onTap: (): void => {
            this.onDisconnect();
          }
        })
        this.iconButton({
          key: 'keyboard',
          sym: $r('sys.symbol.keyboard'),
          label: '键盘',
          tip: this.keyboardOpen ? '收起键盘' : '键盘',
          bg: this.keyboardOpen ? BTN_BG_ACTIVE : BTN_BG,
          badge: '',
          onTap: (): void => {
            this.onToggleKeyboard();
          }
        })
        // 快捷键面板开关（图标 = 九宫格：一组按键块）
        this.iconButton({
          key: 'shortcuts',
          sym: $r('sys.symbol.square_grid_2x2'),
          label: '快捷键',
          tip: this.shortcutOpen ? '收起快捷键' : '快捷键',
          bg: this.shortcutOpen ? BTN_BG_ACTIVE : BTN_BG,
          badge: '',
          onTap: (): void => {
            this.onToggleShortcuts();
          }
        })
        // 拖动模式开关（0.4.66 换自定义图标 = 鼠标左键）：选中文字、拖滚动条、
        // 拖窗口都靠它（单指按住拖 = 左键按住拖）
        this.iconButton({
          key: 'drag',
          img: $r('app.media.ic_mouse_left'),
          label: '左键',
          tip: this.dragMode ? '拖动模式开（点击关闭）' : '拖动模式关（点击开启）',
          bg: this.dragMode ? BTN_BG_ACTIVE : BTN_BG,
          badge: '',
          onTap: (): void => {
            this.onToggleDrag();
          }
        })
        // 右键模式开关（0.4.41）：开 = 下一次轻点发送鼠标右键（发完自动复位）。
        // 0.4.66 换自定义图标 = 鼠标右键，名称「右键」取代原 badge「右」。
        this.iconButton({
          key: 'mouseright',
          img: $r('app.media.ic_mouse_right'),
          label: '右键',
          tip: this.mouseRight ? '右键模式开（下次轻点=右键）' : '右键模式',
          bg: this.mouseRight ? BTN_BG_ACTIVE : BTN_BG,
          badge: '',
          onTap: (): void => {
            this.onToggleMouseRight();
          }
        })
        // 触控板精度模式（0.4.66）：自定义图标 = 触控板，名称「触控板」取代原 badge「板」
        this.iconButton({
          key: 'touchpad',
          img: $r('app.media.ic_touchpad'),
          label: '触控板',
          tip: this.touchpadMode ? '触控板模式开（滑动=移指针，轻点=左键）' : '触控板模式（小按钮精点）',
          bg: this.touchpadMode ? BTN_BG_ACTIVE : BTN_BG,
          badge: '',
          onTap: (): void => {
            this.onToggleTouchpad();
          }
        })
        // 放大镜查看工具（0.4.76）：手指按住拖动 = 圈实时显示指下远端画面放大 3 倍，
        // 只看不点（期间不发任何鼠标事件）；松手圈停住可细看，再点一次退出
        this.iconButton({
          key: 'magnifier',
          sym: $r('sys.symbol.magnifyingglass'),
          label: '放大镜',
          tip: this.magnifierMode ? '放大镜开（按住拖动查看，点击关闭）' : '放大镜（查看小字）',
          bg: this.magnifierMode ? BTN_BG_ACTIVE : BTN_BG,
          badge: '',
          onTap: (): void => {
            this.onToggleMagnifier();
          }
        })
        this.iconButton({
          key: 'clipboard',
          sym: $r('sys.symbol.text_clipboard'),
          label: '剪贴板',
          tip: '剪贴板',
          bg: BTN_BG,
          badge: '',
          onTap: (): void => {
            this.onClipboard();
          }
        })
        // 滚动锁（0.4.96/98）：模仿鼠标滚轮（中键）点击——发中键单击后 Windows
        // 光标变四向滚动图标，单指滑动调滚动（偏离锚点越远滚越快），
        // 轻点画布或再点本按钮退出。0.4.98 起独立使用，无需先开触控板
        this.iconButton({
          key: 'autoscroll',
          img: $r('app.media.ic_scroll'),
          label: '滚动锁',
          tip: this.autoScrollOn ? '滚动锁开（滑动调滚动，轻点画布退出）' : '滚动锁（仿中键自动滚动）',
          bg: this.autoScrollOn ? BTN_BG_ACTIVE : BTN_BG,
          badge: '',
          onTap: (): void => {
            this.onToggleAutoScroll();
          }
        })
        // 远端声音（0.4.35）：开关 + 音量滑条（仅开启时显示滑条）
        this.iconButton({
          key: 'audio',
          sym: this.audioOn ? $r('sys.symbol.speaker') : $r('sys.symbol.speaker_slash'),
          label: '音量',
          tip: this.audioOn ? '关闭远端声音' : '开启远端声音',
          bg: this.audioOn ? BTN_BG_ACTIVE : BTN_BG,
          badge: '',
          onTap: (): void => {
            this.onToggleAudio();
          }
        })
        if (this.audioOn) {
          Row() {
            Text('-')
              .fontSize(10)
              .fontColor('#8FA3BF')
            Slider({ value: this.audioVolume, min: 0, max: 100, step: 1, style: SliderStyle.OutSet })
              .layoutWeight(1)
              .onChange((value: number, mode: SliderChangeMode): void => {
                if (mode !== SliderChangeMode.End || value !== this.audioVolume) {
                  this.onAudioVolume(value);
                }
              })
            Text('+')
              .fontSize(10)
              .fontColor('#8FA3BF')
          }
          .width(100)
          .margin({ right: 6 })
          .height(ICON_H)
          .alignItems(VerticalAlign.Center)
        }
        // 麦克风（0.4.37 双向语音）：手机声音送对端播放。外放+麦克风同开会回声，建议耳机
        this.iconButton({
          key: 'mic',
          sym: this.micOn ? $r('sys.symbol.mic') : $r('sys.symbol.mic_slash'),
          label: '麦克风',
          tip: this.micOn ? '关闭麦克风' : '开启麦克风（双向语音）',
          bg: this.micOn ? BTN_BG_ACTIVE : BTN_BG,
          badge: '',
          onTap: (): void => {
            this.onToggleMic();
          }
        })
        // 图标表达不了"第几个 / 共几个"，所以多显示器时补一个角标
        this.iconButton({
          key: 'display',
          sym: $r('sys.symbol.display'),
          label: '显示器',
          tip: this.displayCount > 1 ? `显示器 ${this.displayIndex + 1}/${this.displayCount}` : '显示器',
          bg: BTN_BG,
          badge: this.displayCount > 1 ? `${this.displayIndex + 1}/${this.displayCount}` : '',
          onTap: (): void => {
            this.onSwitchDisplay();
          }
        })
        this.iconButton({
          key: 'fullscreen',
          sym: this.fullscreen ? $r('sys.symbol.exit_full_screen') : $r('sys.symbol.full_screen'),
          label: '全屏',
          tip: this.fullscreen ? '退出全屏' : '全屏',
          bg: BTN_BG,
          badge: '',
          onTap: (): void => {
            this.onToggleFullscreen();
          }
        })

        Column() {
          Select(this.qualityNames.map((n: string) => {
            const opt: SelectOption = { value: n };
            return opt;
          }))
            .selected(this.qualityIndex)
            .value(this.qualityNames.length > this.qualityIndex ? this.qualityNames[this.qualityIndex] : '')
            // Select 没有 .fontSize()，字号归通用属性 .font() 管
            .font({ size: 12 })
            .fontColor(BTN_FG)
            .backgroundColor(BTN_BG)
            .height(30)
            .onSelect((index: number) => {
              this.onQuality(index);
            })
          Text('模式')
            .fontSize(10)
            .fontColor('#8FA3BF')
            .margin({ top: 2 })
        }
        .margin({ right: 6, bottom: 6 })
      }
      .width('100%')
      // 0.4.64 导航条避让：手势条高度 + 原有间距，且兜底不低于 28vp
      // （华为上架检测要求底部控件抬高避让 ≥28vp）
      .padding({ left: 10, right: 10, bottom: Math.max(10 + this.bottomInset, 28) })
    }
    .width('100%')
    .backgroundColor('#0B1F3A')
    .padding({ top: 8 })
  }
}
