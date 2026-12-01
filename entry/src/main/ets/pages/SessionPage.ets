/**
 * 会话页（FR-03 主体）。
 *
 * ════════════════════════════════════════════════════════════════
 *  三条最容易踩、且踩了就是线上故障的约束，集中说明：
 *
 *  ① **坐标必须换算，且必须取对字段**（FR-03-5）
 *     XComponent 画布的像素尺寸由本机窗口决定，远端桌面分辨率是另一套数。
 *     手势事件里**只有 `fingerList[0].localX/localY` 是组件内绝对位置**；
 *     `event.offsetX/offsetY` 是相对手指按下位置的增量（gesture.d.ts 明确标注），
 *     拿它当坐标用会全部打偏。因此所有输入一律先取 finger 坐标，再过
 *     `SessionContext.toRemoteX/Y(画布坐标, 画布宽高)` 后交给 sendMouse。
 *     坐标基准 remoteWidth/Height 来自核心快照 peerDisplayW/H（登录 peer_info）。
 *
 *  ② **销毁时必须 unsubscribe + unbindSurface**
 *     观察者若不注销，服务层会继续向一个已销毁的组件推状态，轻则内存泄漏，
 *     重则在用户已经切到别的会话后把旧会话状态刷到新页面上（串场）。
 *     surface 不 unbind，解码线程会继续往一块已释放的图形缓冲写，
 *     表现为退出会话后偶发闪退。
 *     核心回调的 `offAll()` 由服务层在 disconnect/unbindSurface 内部收口 ——
 *     UI 层**不应该**直接持有核心桥接（SL-1 / 分层约束），
 *     否则核心引用会散落到页面里，将来换桥接实现要改一堆文件。
 *
 *  ③ **surface 绑定走 XComponentController**
 *     `onLoad` 回调里的 context 是 Object，ArkTS 禁止 `as any` 与动态取属性，
 *     强转拿 surfaceId 既不安全也不稳定。改用
 *     `XComponentController.getXComponentSurfaceId()` 拿明确的 string。
 *
 * 约束：本页不 import 任何 service/impl/（SL-1），服务一律从 ServiceLocator 取。
 * ════════════════════════════════════════════════════════════════
 */

import { display, promptAction, router, window } from '@kit.ArkUI';
import { image } from '@kit.ImageKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { abilityAccessCtrl } from '@kit.AbilityKit';

import { ServiceLocator } from '../service/ServiceLocator';
import type { ISessionObserver } from '../service/contract/ISessionService';
import type { CoreSessionEndEvent } from '../service/contract/ServiceTypes';
import { ConnectPhase, LinkType, QualityLevel, SessionState } from '../model/Enums';
import { defaultConnectOptions, shouldKeepFailText } from '../model/Session';
import type { ConnectOptions, SessionContext } from '../model/Session';
import { toAppError } from '../model/Types';
import type { AppError } from '../model/Types';
import { SHORTCUTS } from '../model/Shortcuts';
import type { ShortcutDef } from '../model/Shortcuts';
import { isCapabilityToken, svcErrText } from '../common/ServiceErr';

import { ControlBar } from '../view/ControlBar';
import { SecurityPasteButton } from '../view/SecurityPasteButton';
import { StatusPill } from '../view/StatusPill';

/** 与 Index 约定的传值键 */
const KEY_PENDING_PEER: string = 'rdlink.pending_peer_id';
/** 与 Index 约定的密码一次性交接键；**读到后必须立刻置空**（见 SessionPage 里的说明） */
const KEY_PENDING_PEER_PWD: string = 'rdlink.pending_peer_pwd';

/** 鼠标按键掩码（对齐核心 MouseEvent.mask） */
const MASK_NONE: number = 0;
const MASK_LEFT: number = 1;
const MASK_RIGHT: number = 2;
/** 中键单击（0.4.96 滚动锁）：core toggle 语义——发一次 Down，随后 MASK_NONE
 * 完成 Up 组成完整单击，Windows 弹出自动滚动图标；再次单击退出 */
const MASK_MIDDLE: number = 3;

/** 虚拟键码（Windows 侧 scancode 口径） */
// 组合键用 ControlKey 名称（sendCombo），VK 常量已废弃


const QUALITY_ORDER: QualityLevel[] = [
  QualityLevel.SMOOTH,
  QualityLevel.BALANCED,
  QualityLevel.HD,
  QualityLevel.CUSTOM
];
const QUALITY_NAMES: string[] = ['流畅', '均衡', '高清', '自定义'];

/** 画布缩放范围：1 = 原始比例，下限 1 表示不允许缩得比窗口还小（会留黑边且无法点击到边缘） */
const SCALE_MIN: number = 1;
const SCALE_MAX: number = 4;
/** 双指滚动：每滚 WHEEL_NOTCH_VP vp 发 1 格滚轮（1 格 = Windows WHEEL_DELTA 120）。
 * 0.4.82：36→24——真机反馈文档场景「上下不容易滚」，一格 3 行偏钝，24vp 更跟手 */
const WHEEL_NOTCH_VP: number = 24;
/** 右缘吸附（0.4.82）：拖选起步时光标已在远端右缘此宽度内（滚动条区）→
 * 全程锁定 X 只走垂直，防止手指水平漂移滑出窄滚动条变成拖选文字 */
const EDGE_SNAP_RX: number = 28;
/** 按住不动多少毫秒后进入拖选态（"长按停顿后拖动 = 选文字"） */
const HOLD_DRAG_MS: number = 400;
/** 手指滑动多少（平方 vp）就取消「按住不动」判定——低于此视为手指抖动 */
const SLIDE_CANCEL_SQ: number = 9;
/** 双指间距变化超过此比例 → 判定为捏合，整段手势进入缩放子模式 */
const WHEEL_ZOOM_RATIO: number = 0.05;
/** 触控板模式指针灵敏度：手指滑 1vp = 指针移动 0.5×(rw/画布宽) 远端像素（0.4.66） */
const TOUCHPAD_GAIN: number = 0.5;
/**
 * 触控板模式长按阈值（0.4.66 回归）：比直接模式的 400ms 长 150ms——双击的
 * 第二下常见按到 400ms 出头，400ms 阈值会把「双击」误判成「长按右键」
 * （真机实测）。550ms 下正常双击（两下都 <550ms）绝不触发右键。
 */
const HOLD_DRAG_MS_TP: number = 550;
/**
 * 触控板模式轻点重锚定距离（恢复 0.4.66/0.4.87 语义，0.4.92）：轻点落点距
 * 虚拟指针超过此值（视觉 vp）→ 视为「点新位置」，指针先拉到手指处再点击。
 */
const TP_REANCHOR_VP: number = 24;
/**
 * 拖选放大镜（0.4.66）：拖选**起点定位阶段**，在手指上方显示远端画面指针周围
 * LOUPE_SRC_W×LOUPE_SRC_H px 的局部放大 + 蓝色插入光标（正中 = 当前指针落点），
 * 解决「手指盖住落点 1-2 个字看不清」的精度问题。截帧走
 * image.createPixelMapFromSurface（视频 surface，GPU 读回小区域，120ms 一帧）。
 * 0.4.67 两点修正（真机反馈）：
 * ① 圈里没有文字 → 根因：旧显示宽公式乘了 canvasW/remoteWidth（手机 ≈0.33），
 *    圈内文字只有 0.66 倍原大，比显示器上还小。改为相对远端像素固定放大
 *    LOUPE_ZOOM 倍，不乘画布缩放；
 * ② 圈跟随到选择结束 → 改为只服务起点定位：手指离开定位基准超过
 *    LOUPE_HIDE_MOVE_VP（拖选已实际开始）即自动收圈。
 */
const LOUPE_SRC_W: number = 130;
const LOUPE_SRC_H: number = 91;
/** 圈内显示倍率（vp / 远端像素）：拖选定位用，1.1 = 文字 1.1 倍原大。
 * 0.4.83 按真机反馈从 1.6 下调（倍率越大上采样越多越糊），源区域同步加大 */
const LOUPE_ZOOM: number = 1.1;
const LOUPE_INTERVAL_MS: number = 120;
/** 定位阶段结束阈值（视觉 vp）：手指离开基准点超过此距离 = 拖选已开始 → 收圈 */
const LOUPE_HIDE_MOVE_VP: number = 28;
/** 放大镜查看工具（0.4.76~80 四调）：圈 240×168vp、源 300×210 远端像素、
 * 倍率 0.8vp/px（用户多轮「区域再宽一点」）。折叠态 surface buffer 仅
 * 1080×608，源区域在 buffer 中仅 ~135px 宽、圈显示 624 物理px = 4.6 倍
 * 上采样——插值是清晰度上限的主要矛盾，故插值走最近邻（None）取锐利。
 * 与拖选放大镜互斥，复用整面读回+取景渲染 */
const MAGNIFIER_SRC_W: number = 300;
const MAGNIFIER_SRC_H: number = 210;
/** 放大镜查看工具圈显示倍率（vp/远端px），与拖选放大镜的 LOUPE_ZOOM=1.1 独立 */
const MAGNIFIER_ZOOM: number = 0.8;
/** 双指子模式 */
const WHEEL_SUB_UNDECIDED: number = 0;
const WHEEL_SUB_SCROLL: number = 1;
const WHEEL_SUB_ZOOM: number = 2;

/**
 * 会话观察者。
 *
 * 用"可空回调字段"而不是让页面直接 implements ISessionObserver：
 * 页面 struct 实现接口后，服务层持有的就是组件实例，组件销毁时序更难推断；
 * 这里用独立对象做中转，页面只负责在 aboutToDisappear 里把它摘掉。
 */
class PageSessionObserver implements ISessionObserver {
  onStateChange: ((c: SessionContext) => void) | null = null;
  onEnd: ((ev: CoreSessionEndEvent) => void) | null = null;
  onErr: ((m: string) => void) | null = null;

  onState(ctx: SessionContext): void {
    if (this.onStateChange !== null) {
      this.onStateChange(ctx);
    }
  }

  onEnded(ev: CoreSessionEndEvent): void {
    if (this.onEnd !== null) {
      this.onEnd(ev);
    }
  }

  onError(message: string): void {
    if (this.onErr !== null) {
      this.onErr(message);
    }
  }
}

/** Area 的 width/height 是 Length（string | number | Resource），统一转成 number */
function lengthToNumber(v: Length): number {
  if (typeof v === 'number') {
    return v;
  }
  if (typeof v === 'string') {
    const n: number = Number.parseFloat(v);
    return Number.isNaN(n) ? 0 : n;
  }
  // Resource 形态的宽高无法在编译期求值，退化为 0：此时坐标换算会返回 0，
  // 由 StatusPill 的错误提示兜底，总比把非法值发给远端强
  return 0;
}

/**
 * 一次视口请求的快照（0.4.39 ROI 重光栅化，补偿变换用）。
 *
 * ROI 模式下解码器把可视区（远端像素）最近邻铺满整块缓冲 —— zoom 烘进像素，
 * 放大不再糊；但 UI 的 .scale/.translate 必须换算成补偿变换，让 ROI 缓冲的
 * 显示结果与逻辑变换（zoomScale/viewX/viewY + B 逆映射）逐像素一致：
 *   z_g = m·z / f；view_g = view + z·c0 + z_g·C − z·C （按轴，推导见
 *   PITFALLS「ROI 补偿变换」：渲染恒等式 P = O + C(1−s) + x·s + t 两边对齐）。
 * applied epoch 追平该请求后 z_g·f = m·z 恒成立 → 显示与逻辑严格一致；
 * 追平前用旧缓冲 + 补偿变换 → 平移/缩放依然跟手（静屏平移不发帧也不卡）。
 */
interface VpRec {
  epoch: number;
  /** true = 「回整帧」请求（zoom≤1 / 退化），applied 后 UI 回逻辑变换 */
  clear: boolean;
  /** ROI 左上角（内容 px，= m·qa0；clear 时为 0） */
  cx0: number;
  cy0: number;
  /** ROI 填充因子（内容 px / 远端 px；clear 时为 1） */
  fx: number;
  fy: number;
  /** 整帧内容映射（内容 px / 远端 px；canvasW/rw、canvasH/rh） */
  mx: number;
  my: number;
}

@Entry
@Component
struct SessionPage {
  @State private sessState: SessionState = SessionState.IDLE;
  @State private phase: ConnectPhase = ConnectPhase.RESOLVING;
  @State private linkType: LinkType = LinkType.UNKNOWN;
  @State private errMsg: string = '';
  /**
   * 能力边界提示（与 errMsg 分开）。
   *
   * errMsg 是"出错了"，走红字 + toast；本字段是"这一版还没做"，用中性文字画在黑底中央。
   * 混在一起会让用户把版本限制读成连接失败 —— 实测踩过（见 common/ServiceErr.ets
   * 的 isCapabilityToken 说明）。
   */
  @State private videoNotice: string = '';
  @State private peerId: string = '';
  /**
   * 本次连接用的对端密码（明文，仅内存）。
   *
   * 注意它不是 @State 意义上的"会驱动 UI 的响应式数据" —— 页面从不在界面上显示它，
   * 用 @State 只是为了让它随组件生命周期存在、随组件销毁消失。
   * 交给核心后立即置空（见 startSession），不在本页留存。
   */
  @State private pwd: string = '';
  @State private qualityIndex: number = 1;
  @State private displayIndex: number = 0;
  @State private displayCount: number = 1;
  /** 远端声音开关/音量（0~100，初值与服务端默认一致） */
  @State private audioOn: boolean = true;
  @State private audioVolume: number = 100;
  /** 麦克风开关（0.4.37 双向语音；默认关，首次开启请求授权） */
  @State private micOn: boolean = false;
  /** 右键模式（0.4.41）：开 = 下一次轻点发送鼠标右键，发完自动复位回左键 */
  @State private mouseRightMode: boolean = false;
  /**
   * 触控板精度模式（0.4.66）：开 = 单指滑动**相对**移动远端指针（带灵敏度系数，
   * 指针位置与手指位置解耦），轻点 = 左键、长按不动抬手 = 右键、长按后拖 = 拖选。
   * 为什么需要：直接映射模式下手指就是指针，点最大化/关闭这类小目标时手指
   * 本身就把目标挡住了，且无法「先逼近再点」——触控板范式解决小目标精度问题。
   * 优先级：zoom>1.001 的单指平移**仍最高**（无例外铁律不变）；此模式生效时
   * dragMode 的「按下即拖选」被抑制（拖动语义让给指针移动）。
   */
  @State private touchpadMode: boolean = false;
  /** 悬浮窗控工具条展开态（0.4.66；覆盖在视频 Stack 右上角） */
  @State private winBarOpen: boolean = true;
  /** 拖选放大镜可见（触控板拖选武装期间，0.4.66） */
  @State private loupeOn: boolean = false;
  /** 放大镜查看工具（0.4.76）：开 = 手指按住拖动查看 3 倍放大画面，与拖选放大镜互斥 */
  @State private magnifierOn: boolean = false;
  /** 滚动锁（0.4.96）：开 = 已向远端发中键单击（Windows sticky 自动滚动），
   * 期间单指滑动=移动指针调滚动速度，轻点画布=再发一次中键单击退出 */
  @State private autoScrollOn: boolean = false;
  /** 放大镜工具开启前的画质档位下标（-1 = 未临时提档，0.4.84）：
   * 糊的根源是流畅档码率低——开启工具自动切高清提信息量，关闭恢复原档 */
  private magnifierQualitySaved: number = -1;
  /** 放大镜取景中心（视觉 vp，跟手指；松手圈停住） */
  @State private magnifierX: number = 0;
  @State private magnifierY: number = 0;
  /** 放大镜锚点（组件内 vp，跟随手指，显示在手指上方） */
  @State private loupeX: number = 0;
  @State private loupeY: number = 0;
  /** 放大镜画面（视频 surface 局部截帧，随 tick 刷新） */
  @State private loupePm: image.PixelMap | null = null;
  private loupeTimerId: number = -1;
  /** 区域截帧不可用时的整面降级画面（0.4.66 兼容链）：全 surface 一帧 */
  @State private loupeFullPm: image.PixelMap | null = null;
  /** 降级画面中目标区域的远端偏移（px，随 tick 更新） */
  @State private loupeRx: number = 0;
  @State private loupeRy: number = 0;
  /** 区域截帧已确认不可用 → 走整面降级 */
  private loupeFallback: boolean = false;
  /** surface（视频流）→ 远端桌面的缩放系数：流分辨率可能 ≠ 远端桌面分辨率
   * （低分辨率编码流），首次整面截帧校准；0 = 未校准（0.4.66 坐标修复） */
  private loupeKx: number = 0;
  private loupeKy: number = 0;
  /** 降级显示用：目标区域尺寸（surface px），随降级 tick 更新 */
  private loupeRsW: number = 0;
  private loupeRsH: number = 0;
  /** 整面降级也连续失败 → 停用放大镜并提示一次 */
  private loupeBroken: boolean = false;
  private loupeFailCount: number = 0;
  /** 区域截帧成功只留痕一次（0.4.68 排查「圈里没内容」：成功无日志无法定案） */
  private loupeLoggedOk: boolean = false;
  /** 整面截帧成功只留痕一次（0.4.71：判整面读回是否有内容/什么格式） */
  private loupeLoggedFullOk: boolean = false;
  /** 每次落指的坐标链留痕预算（0.4.74：手指落下坐标打印比对用） */
  private loupeLogBudget: number = 0;
  /** 异步 tick 重入保护（整面截帧耗时可能超过间隔） */
  private loupeBusy: boolean = false;
  /** 直接映射（拖动模式）下延迟开放大镜：快速轻点不闪圈 */
  private loupeDelayId: number = -1;
  /** 定位基准点（vp，0.4.67）：startLoupe 时的手指/锚点位置，拖动偏离超阈值收圈 */
  private loupeRefX: number = 0;
  private loupeRefY: number = 0;

  // ── 连接时两步验证（0.4.7）────────────────────────────────
  /** 密码已通过对端验证、正在等验证码 → 显示验证码面板 */
  @State private twoFaVisible: boolean = false;
  /** 验证码输入（满 6 位自动提交） */
  @State private twoFaCode: string = '';
  /** 上次提交的码被对端判为不正确 → 黄字提示，输入框清空重输 */
  @State private twoFaWrong: boolean = false;
  /** 提交中（防连点） */
  @State private twoFaBusy: boolean = false;
  /** 显示器摘要（如 "1920×1080"），displayCount<=1 时用于提示文案 */
  @State private displayBrief: string = '';
  /** 实时转发的增量基线：面板内容与远端已键入内容的对齐点 */
  private lastForwarded: string = '';
  /** 程序化清空面板时挡住 onWillChange，防止把清空当成"删光"发一串退格 */
  private isProgrammaticInputClear: boolean = false;
  @State private fullscreen: boolean = false;
  @State private keyboardOpen: boolean = false;
  /** 快捷键面板展开（FR-03-11：完整快捷键集，控制条常显行只放最常用的 6 个） */
  @State private shortcutOpen: boolean = false;
  /** 拖动模式：单指拖动 = 左键按住拖（拖选文字/拖滚动条）。默认开（远程文本编辑主场景） */
  @State private dragMode: boolean = true;
  /** 拖动中记录的最后位置（onActionEnd 事件可能不带 fingerList，用它收尾） */
  private panX: number = 0;
  private panY: number = 0;
  @State private clipboardOpen: boolean = false;
  @State private clipText: string = '';
  @State private keyboardText: string = '';
  // ⚠️ 不能叫 scale：CustomComponent 已有同名的内置通用属性（对应 .scale() 修饰器），
  //    同名成员会报 "Property 'scale' is not assignable to the same property in base type"。
  @State private zoomScale: number = 1;

  private canvasW: number = 0;
  private canvasH: number = 0;
  /** 等比适配后的 XComponent 尺寸（vp）。0 = 尚未量到容器，退回 100%。 */
  // ⚠️ 这两个驱动 XComponent 的 width/height，必须 @State —— 否则 relayoutCanvas
  // 算出的值不会触发 UI 重建，画面永远停在初始 '100%'（拉伸 bug 实锤根因）。
  @State private fitW: number = 0;
  @State private fitH: number = 0;
  /** 容器最近一次量得的尺寸（重算适配的基准）。 */
  private containerW: number = 0;
  private containerH: number = 0;
  private baseScale: number = 1;

  // ── 视口平移（缩放锚定）──────────────────────────────────
  /**
   * 视口偏移（vp，容器坐标系），与 .scale 叠加在 XComponent 上。
   * 为什么必须能平移：1920 宽的桌面压进手机竖屏后，QQ 图片卡的 ×、滚动条
   * 这类小目标只有 1~3 个物理像素，手指根本点不中（2026-09-26 真机反馈：
   * 图片删不掉、滚动条拖不动）。双指缩放以**双指中点为锚**（缩放前后锚点的
   * 视觉位置不变），把目标"放大到手指下面"再单击；回到 1 倍时偏移自动归零。
   * 公式：t1 = t0 + (a − C)·(s0 − s1)，a=锚点（画布局局部）、C=画布中心。
   */
  @State private viewX: number = 0;
  @State private viewY: number = 0;
  /** 双指中点（画布局局部坐标，onActionStart 采样） */
  private pinchAnchorX: number = 0;
  private pinchAnchorY: number = 0;
  /** pinch 起始的视口偏移（与 baseScale 同一时刻采样） */
  private pinchBaseViewX: number = 0;
  private pinchBaseViewY: number = 0;

  // ── ROI 重光栅化（0.4.39）────────────────────────────────
  // 缓冲只装可视区（zoom 烘进像素）⇒ .scale/.translate 必须用补偿变换。
  // 追平前/未生效时补偿退化为逻辑变换本身（uiZoom=zoomScale、uiView=view）。
  /** 实际驱动 .scale/.translate 的值（= 补偿变换输出；必须 @State 才会刷 UI） */
  @State private uiScaleX: number = 1;
  @State private uiScaleY: number = 1;
  @State private uiViewX: number = 0;
  @State private uiViewY: number = 0;
  /** 最近一次请求的 ROI 签名（去重；手势高频触发用） */
  private vpLastSig: string = '';
  /** 最近一次请求是否为 ROI 生效态（false=整帧态），用于模式切换时请求关键帧 */
  private vpEngaged: boolean = false;
  /** applied 追平的请求记录（决定当前补偿变换；null = 逻辑变换） */
  private vpAppliedRec: VpRec | null = null;
  /** 请求记录表：epoch → 快照（applied 只回 epoch，靠这里反查矩形） */
  private vpRecs: VpRec[] = [];

  // ── 双指手势（滚动 + 捏合缩放，同一手势内仲裁）────────────
  /**
   * 为什么双指全收进 pan 手势：若缩放挂容器、滚动挂画布，双指按下时两个
   * 识别器竞争，先动 5vp 的那根手指会让 pan 赢下整段手势 → 捏合永远失效。
   * 收进同一 PanGesture 后按"间距变化 vs 平移"仲裁：捏合进缩放、平行拖进滚动。
   * 模式在起点定死（panWheelMode），子模式 undecided → scroll/zoom（可升级，不回退）。
   */
  private panWheelMode: boolean = false;
  /**
   * 单指拖选态（drag-armed）。进入途径二选一：
   *   ① dragMode 开关开（手型图标）——按下即拖选；
   *   ② 按住不动 HOLD_DRAG_MS（onTouch 定时器）——"长按停顿后拖动"= 拖选，
   *      官方 RustDesk 同款语义。一旦滑动超过 SLIDE_CANCEL_SQ 就取消定时器
   *      （快速轻扫 = 纯移动光标，永不误拖选）。
   * armed 后由 Pan 的 update 持续带 MASK_LEFT，抬手（Pan end）释放左键。
   */
  private panHolding: boolean = false;
  /** 右缘吸附锁定的远端 X（0.4.82）：拖选起步即在滚动条区 → 锁定，拖动只走垂直；
   * -1 = 未吸附。Up/Pan end/新 Down 各路径复位 */
  private edgeSnapRx: number = -1;
  /** 「按住不动」判定定时器（TouchType.Down 起，Move 位移超阈值即取消） */
  private holdTimerId: number = -1;
  /** 本次触屏起点（组件内 vp，与 TouchObject.x 同坐标系，用于抖动阈值判定） */
  private touchDownX: number = 0;
  private touchDownY: number = 0;

  // ── 0.4.42 长按（≥HOLD_DRAG_MS 未拖动）= 鼠标右键 ─────────────────
  // 长按不动直接抬手原本是空操作（武装了拖选但 Pan 从未接管 = 没发过左键），
  // 把这个手势让给右键（官方 RustDesk 移动端同款语义，用户 2026-10-03 提出）。
  // 与拖选天然兼容：按住后**拖动**仍 = 左键拖选（Pan 接管），按住**不动**抬手 = 右键。
  /** 武装来自 400ms 定时器（dragMode 按下即武装不算，避免拖动模式轻点被误判长按） */
  private armedByTimer: boolean = false;
  /** 本次触摸已被 Pan 接管（拖选/平移已开始）——true 时抬手不再补右键 */
  private panTookOver: boolean = false;
  /** 长按右键已发，压制随后的 TapGesture 左键（onTouch Up 与 Tap 在同一抬手都会到） */
  private suppressNextTap: boolean = false;

  // ── 0.4.22/0.4.23 单指平移（zoom>1 时单指拖 = 拖画面）────────────────
  // 用户直觉：放大后单指拖 = 拖画面（看图范式），不是移远端光标。
  // 0.4.23 修订优先级：放大态（zoom>1.001）平移**无例外**——dragMode 立即
  // 武装与 400ms 定时器武装在放大态一律不启动/作废（0.4.22 的 !panHolding
  // 条件被 dragMode 堵死，真机实锤 [pan] start holding=true + zoom/view
  // 全程纹丝不动 =「放大后画面拖不动」）。zoom≈1 时：panHolding > 移光标。
  /** 单指平移进行中（Pan start 进入，Pan end 复位） */
  private panning: boolean = false;
  /** 平移基线：Pan 起点手指位置与视口偏移（update 按绝对差值驱动，比增量稳） */
  private panStartX: number = 0;
  private panStartY: number = 0;
  private viewStartX: number = 0;
  private viewStartY: number = 0;

  // ── 0.4.17 输入/布局诊断埋点 ─────────────────────────────
  // 「页面不能操作」排查（2026-09-27）：输入与布局链路此前零日志，
  // 触摸死在哪一环（onTouch / Pan / 坐标换算 / FFI）无从判定。
  /** 输入日志节流：MASK=0 的纯移动按 150ms 限速；带键事件（MASK≠0）不限，全打 */
  private lastInputLogMs: number = 0;
  /** relayoutCanvas 结果去重：onStateChange 每 300ms 触发一次重算，值不变就不刷屏 */
  private lastLayoutSig: string = '';
  /** 双指子模式（WHEEL_SUB_*） */
  private wheelSubMode: number = WHEEL_SUB_UNDECIDED;
  /** 双指起点间距（vp）：缩放比例的基准 */
  private wheelDistStart: number = 0;
  /** 双指上一帧中点（vp）：平移/滚轮增量共用的基线（每帧更新，子模式切换无缝） */
  private lastMidX: number = 0;
  private lastMidY: number = 0;
  /** 滚轮增量累积（vp）：每满 WHEEL_NOTCH_VP 发 1 格 */
  private wheelAcc: number = 0;
  /** 水平滚轮增量累积（vp，0.4.66）：双指横向滑动 → 水平滚轮 */
  private wheelAccX: number = 0;
  // ── 触控板模式状态（0.4.66）──
  /** 上一帧手指位置（组件内 vp，相对位移的基线） */
  private tpLastX: number = 0;
  private tpLastY: number = 0;
  /** 触控板虚拟指针的远端坐标（px，与手指位置解耦）。
   *  0.4.88 起 @State：驱动画布上的虚拟指针渲染（位置=实际发送坐标）。 */
  @State private tpRemoteX: number = 0;
  @State private tpRemoteY: number = 0;
  /** 触控板指针移动进行中（Pan start 进入，Pan end 复位） */
  private tpMoving: boolean = false;
  /**
   * 触控板指针锚定标记（0.4.66 回归修复）：开启触控板模式后的**首次落指**把
   * 虚拟指针就位到手指处，此后所有 Down 一律**不再**同步——否则「逼近小目标
   * → 抬手 → 轻点」的第二次落指会把指针拉回手指落点，逼近成果被抹掉，
   * 点击落在错误位置（真机实测 0.4.66「失灵」根因）。重新开启模式时复位。
   * ⚠️ 必须是 @State（0.4.94 实锤）：虚拟指针渲染条件 `touchpadMode &&
   * tpInitDone && vmVisX()>=0` 初次求值时 tpInitDone=false 短路，vmVisX()
   * 未执行 → tpRemoteX/Y（@State）未注册为依赖；而本字段自身非 @State
   * 不触发刷新 → if 永不再求值，**指针从 0.4.88 起一次都没渲染过**
   * （四轮「蓝点没出现」的真根因，坐标/遮挡/黑边论全是误诊）。
   */
  @State private tpInitDone: boolean = false;
  /** 触控板移动报文去重/节流：上次已发送的远端坐标与时间（0.4.66 回归修复） */
  private tpSentRx: number = -1;
  private tpSentRy: number = -1;
  private tpSentMs: number = 0;
  /** 拖选方向留痕节流（0.4.89） */
  private tpDragLogMs: number = 0;

  private observer: PageSessionObserver = new PageSessionObserver();
  private subscribed: boolean = false;
  private surfaceId: string = '';
  private probeDone: boolean = false;
  private controller: XComponentController = new XComponentController();

  /** 底部导航条（手势条）避让高度 vp；0.4.64 上架检测要求底部控件避让 ≥28vp */
  @State private navInsetVp: number = 0;

  /**
   * 量底部导航条（Navigation Indicator）高度。
   * 窗口默认沉浸式，控制条若不让位会压进手势条区域（华为上架检测不通过项）。
   * 取不到（异常/未知窗口态）就保持 0，ControlBar 退回 ≥28vp 的兜底 padding。
   */
  private initNavInset(): void {
    try {
      window.getLastWindow(this.getUIContext().getHostContext())
        .then((win: window.Window) => {
          const area = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
          const dpr = display.getDefaultDisplaySync().densityPixels;
          if (dpr > 0 && area.bottomRect.height > 0) {
            this.navInsetVp = area.bottomRect.height / dpr;
          }
        })
        .catch((_e: Error) => {
          // 保持 0，走兜底
        });
    } catch (_e) {
      // 同步段异常吞掉，不影响会话主流程
    }
  }

  aboutToAppear(): void {
    this.initNavInset();
    this.observer.onStateChange = (c: SessionContext): void => {
      this.sessState = c.state;
      this.phase = c.phase;
      this.linkType = c.linkType;
      this.displayIndex = c.displayIndex;
      // 连接时两步验证：awaiting2fa → 弹验证码面板；连上/失败/断开 → 收起
      this.twoFaVisible = c.awaiting2fa;
      this.twoFaWrong = c.twoFaWrong;
      if (!c.awaiting2fa) {
        this.twoFaCode = '';
        this.twoFaBusy = false;
      }
      this.displayCount = c.peerInfo !== null ? c.peerInfo.displays.length : 1;
      if (c.peerInfo !== null && c.peerInfo.displays.length > 0) {
        const d0 = c.peerInfo.displays[0];
        this.displayBrief = `${d0.width}×${d0.height}`;
      } else {
        this.displayBrief = '';
      }
      this.qualityIndex = qualityToIndex(c.quality);
      // peerInfo 到达 = 远端几何可能变了 → 重算等比适配
      this.relayoutCanvas(this.containerW, this.containerH);
      // ROI：applied 轮询（300ms 一拍）+ 视口兜底同步（几何变化时去重挡住）
      this.pollViewport();
      this.syncViewport();
      // 状态回到"活动"侧（连接中/重连中/鉴权/已连）就把上一次的失败文案清掉。
      // 不清的后果是真机实证过的：自动重连成功后，标题栏仍挂着红字「会话已断开」——
      // 界面说"已断开"、实际已连上（与 PITFALLS 51/55/61 同族的假信号）。
      if (!shouldKeepFailText(c.state)) {
        this.errMsg = '';
      }
      // M4-D 第 2 步探针：连接建立后跑一次系统 VP9 解码能力探测，
      // 结果进日志（后续接解码器时以此为决策依据）。只跑一次，不轮询。
      if (c.state === SessionState.CONNECTED && !this.probeDone) {
        this.probeDone = true;
        ServiceLocator.session().videoProbe().then((r: string | null) => {
          ServiceLocator.log().info(`解码器探针结果: ${r ?? 'null'}`, 'SessionPage');
        }).catch((): void => {
          // 探针是诊断手段，失败不影响会话
        });
      }
    };
    this.observer.onEnd = (ev: CoreSessionEndEvent): void => {
      this.sessState = SessionState.CLOSED;
      this.linkType = ev.linkType;
      // 滚动锁是会话态（sticky 标记在远端），断开必清——残留会让下一次
      // 会话的第一次轻点先发一条多余的中键单击（浏览器里=后台开新标签）
      this.autoScrollOn = false;
      if (ev.failReason.length > 0) {
        this.errMsg = ev.failReason;
      }
    };
    this.observer.onErr = (m: string): void => {
      this.errMsg = m;
      promptAction.showToast({ message: m, duration: 2500 });
    };

    // 先订阅再连接：否则连接过程中的首帧状态会因为没有观察者而被丢掉
    ServiceLocator.session().subscribe(this.observer);
    this.subscribed = true;

    const pending: string | undefined = AppStorage.get<string>(KEY_PENDING_PEER);
    this.peerId = pending !== undefined && pending.length > 0 ? pending : '';
    AppStorage.setOrCreate<string>(KEY_PENDING_PEER, '');

    // ⚠️ 密码交接：**读完立刻把 AppStorage 里的那一份清掉**。
    //    AppStorage 是进程级共享容器，任何页面都能 get 到 —— 密码在里面多留一秒，
    //    就多一秒被无关页面读到的可能。清掉后本页仍持有内存副本（this.pwd）用于本次连接，
    //    交给核心后立即置空（见 startSession），页面销毁即彻底消失。
    const pendingPwd: string | undefined = AppStorage.get<string>(KEY_PENDING_PEER_PWD);
    this.pwd = pendingPwd !== undefined ? pendingPwd : '';
    AppStorage.setOrCreate<string>(KEY_PENDING_PEER_PWD, '');

    this.startSession();
  }

  aboutToDisappear(): void {
    // ① 注销观察者：防止旧会话状态在页面销毁后继续刷新已释放的组件
    if (this.subscribed) {
      ServiceLocator.session().unsubscribe(this.observer);
      this.subscribed = false;
    }
    // ② 解绑绘制面：让解码线程停止向已释放的 surface 输出
    this.teardown();
  }

  /**
   * 销毁期的异步收尾。
   *
   * 逐个 await 且各自 try/catch，而不是 Promise.all：
   * 收尾动作之间**不能**因为一个失败就跳过其余（例如 unbindSurface 抛错时，
   * 仍然必须把常亮和长时任务关掉，否则会被系统判为违规占用）。
   */
  private async teardown(): Promise<void> {
    // ROI 视口是核心全局状态，不能跨会话残留
    this.resetVpState();
    try {
      await ServiceLocator.session().unbindSurface();
    } catch (e) {
      ServiceLocator.log().warn(`unbindSurface 失败: ${toAppError(e).message}`, 'SessionPage');
    }
    try {
      await ServiceLocator.system().setKeepScreenOn(false);
    } catch (e) {
      ServiceLocator.log().warn(`关闭常亮失败: ${toAppError(e).message}`, 'SessionPage');
    }
    try {
      await ServiceLocator.system().stopBackgroundTask();
    } catch (e) {
      ServiceLocator.log().warn(`停止长时任务失败: ${toAppError(e).message}`, 'SessionPage');
    }
  }

  private async startSession(): Promise<void> {
    try {
      await ServiceLocator.system().setKeepScreenOn(true);
      await ServiceLocator.system().startBackgroundTask('远程会话进行中', '点击可返回会话');
      const ctx: SessionContext | null = ServiceLocator.session().context();
      if (ctx !== null && ctx.isActive()) {
        return; // 已有进行中的会话（例如从后台回来），不要重复连接
      }
      if (this.peerId.length === 0) {
        this.errMsg = '缺少对端 ID，请返回首页重新输入';
        return;
      }
      const opts: ConnectOptions = defaultConnectOptions();
      // ⚠️ 必须显式赋值：核心对**空**密码也会照常算哈希并发出去（`secure.rs::login`
      //    无条件 `hash_password(password, …)`），而对端设了固定密码时必然被拒，
      //    回的文案是 `Wrong Password` —— 与"用户打错密码"一字不差，极难归因。
      //    这里**不**为空值做特殊处理：留空是合法语义（走"对端手动接受连接"）。
      opts.password = this.pwd;
      // ⚠️ "强制中继"必须从设置快照带进来：`defaultConnectOptions()` 造的是全新
      //    默认值，不含任何用户偏好 —— 漏掉这行，设置页的开关就永远连不到核心，
      //    同网段场景会被 LAN 直连静默绕过（用户勾了中继，状态栏却显示直连）。
      opts.forceRelay = ServiceLocator.config().current().forceRelay;
      await ServiceLocator.session().connect(this.peerId, opts);
      // 已交给核心（核心只在这一次调用里用它，不缓存），本页不再持有这份明文
      this.pwd = '';
    } catch (e) {
      const msg: string = toAppError(e).message;
      this.errMsg = msg;
      promptAction.showToast({ message: msg, duration: 3000 });
    }
  }

  private async onSurfaceReady(): Promise<void> {
    try {
      // 用 controller 取 surfaceId，避免对 onLoad 的 Object 上下文做强转
      const id: string = this.controller.getXComponentSurfaceId();
      if (id.length === 0) {
        return;
      }
      this.surfaceId = id;
      await ServiceLocator.session().bindSurface(id);
      // ⚠️ 绑定新 surface 后必须请求关键帧（2026-09-28 真机实证）：
      //    bind 会重建解码器并清空帧队列（核心侧 clear_frames("rebind")），
      //    而新解码器/P 帧都要等下一个关键帧才能出图 —— 不主动要，用户会看到
      //    一段持续花屏/绿屏（等远端自然 I 帧，取决于远端的 GOP 长度）。
      //    先绑定后请求：请求走会话通道、与 surface 无关，顺序反了会白等一轮。
      ServiceLocator.session().requestKeyframe().catch((): void => {
        // 关键帧是画质优化，失败不影响会话推进
      });
    } catch (e) {
      const err: AppError = toAppError(e);
      if (isCapabilityToken(err.detail)) {
        // 画面子系统尚未实现（M4-D）。这是**版本边界**，不是失败：
        // 不写成 errMsg、不弹"失败"toast —— 否则用户会拿它当连接结果读。
        this.videoNotice = svcErrText(err.detail);
        return;
      }
      const msg: string = err.message;
      this.errMsg = msg;
      promptAction.showToast({ message: msg, duration: 2500 });
    }
  }

  // ── 输入：坐标换算 + 发送 ─────────────────────────────────

  /**
   * 等比适配：把 XComponent 缩到容器内最大且保持远端宽高比的尺寸。
   * remoteWidth/Height 来自 peerInfo（未量到前按 16:9 兜底）。
   */
  private relayoutCanvas(cw: number, ch: number): void {
    if (cw <= 0 || ch <= 0) {
      return;
    }
    // 容器尺寸**真的变了**才走重置路径。onStateChange 每 300ms 也会调本函数、
    // 且传的是同一对 containerW/H —— 不做差异判定就会每 300ms 把用户的缩放
    // 和视口清掉，等于缩放功能被禁用。
    const sizeChanged: boolean = this.containerW > 0 && this.containerH > 0
      && (Math.abs(cw - this.containerW) > 0.5 || Math.abs(ch - this.containerH) > 0.5);
    this.containerW = cw;
    this.containerH = ch;
    const ctx: SessionContext | null = ServiceLocator.session().context();
    const rw = ctx !== null ? ctx.remoteWidth : 0;
    const rh = ctx !== null ? ctx.remoteHeight : 0;
    const aspect = rw > 0 && rh > 0 ? rw / rh : 16 / 9;
    let w = cw;
    let h = cw / aspect;
    if (h > ch) {
      h = ch;
      w = ch * aspect;
    }
    this.fitW = w;
    this.fitH = h;
    // 0.4.17 诊断：布局三元组（容器 / 远端几何 / 适配结果）。「看不到任务栏」
    // 是否为 letterbox 失真（remoteWidth 错、容器没量到、比例算歪）从这条可判。
    const sig: string = `${cw.toFixed(0)}x${ch.toFixed(0)}<-${rw}x${rh}`;
    if (sig !== this.lastLayoutSig) {
      this.lastLayoutSig = sig;
      ServiceLocator.log().info(
        `[layout] container=(${cw.toFixed(0)},${ch.toFixed(0)}) remote=(${rw},${rh}) fit=(${w.toFixed(0)},${h.toFixed(0)})`,
        'SessionPage');
    }
    // ⚠️ 容器尺寸变了（展开折叠屏 / 旋转 / 分屏 / 软键盘收起）必须**重置视口**：
    //    viewX/viewY 是上一次容器尺寸下算出的 clamp 结果，直接套用到新容器上——
    //    要么把画面推出可视区（看到黑边或错位条），要么让 clamp 的 min/max 反转。
    //    zoomScale 同样归 1：旧缩放下 fitW×zoom 的溢出区域在新容器里没有意义。
    //    2026-09-28 真机实证：折叠屏展开后容器 712x466 → 712x633，画面出现
    //    竖向错位带。此处归零后还需**请求关键帧**，因为解码器会因 surface 重建
    //    而重来，等下一个自然关键帧期间画面是花的。
    if (sizeChanged) {
      if (this.zoomScale > 1.001 || this.viewX !== 0 || this.viewY !== 0) {
        this.zoomScale = 1;
        this.viewX = 0;
        this.viewY = 0;
      }
      this.baseScale = 1;
      // 0.4.70：放大镜 k 由 画布×密度 推导，容器变了（折叠展开）必须重推
      this.loupeKx = 0;
      this.loupeKy = 0;
      // ROI 视口随容器重置：旧 ROI 是旧几何下算的，必须清掉重算
      this.syncViewport(true);
      this.refreshTransform();
      ServiceLocator.session().requestKeyframe().catch((): void => {
        // 关键帧是画质优化，失败不影响会话推进
      });
      ServiceLocator.log().info(
        `[layout] 容器尺寸变化 → 视口已重置并请求关键帧（新容器 ${cw.toFixed(0)}x${ch.toFixed(0)}）`,
        'SessionPage');
    }
  }

  /**
   * 输入链路诊断日志（0.4.17）。
   * 一条日志携带换算链每一环：触摸组件坐标 → canvasW/H（0 = onAreaChange 没量到，
   * 全部点击会静默映射到远端 (0,0)）→ fit/remote 几何 → zoom/view 残留态 → 远端坐标。
   * MASK=0 的纯移动 150ms 限速，带键事件全打。
   */
  private logInput(canvasX: number, canvasY: number, rx: number, ry: number, mask: number): void {
    const now: number = Date.now();
    if (mask === 0 && now - this.lastInputLogMs < 150) {
      return;
    }
    this.lastInputLogMs = now;
    const ctx: SessionContext | null = ServiceLocator.session().context();
    const rw: number = ctx !== null ? ctx.remoteWidth : 0;
    const rh: number = ctx !== null ? ctx.remoteHeight : 0;
    ServiceLocator.log().info(
      `[input] m=${mask} c=(${canvasX.toFixed(0)},${canvasY.toFixed(0)})` +
      ` canvasWH=(${this.canvasW.toFixed(0)},${this.canvasH.toFixed(0)})` +
      ` fit=(${this.fitW.toFixed(0)},${this.fitH.toFixed(0)}) remoteWH=(${rw},${rh})` +
      ` zoom=${this.zoomScale.toFixed(2)} view=(${this.viewX.toFixed(0)},${this.viewY.toFixed(0)})` +
      ` r=(${rx},${ry})`,
      'SessionPage');
    // ⚠️ 0.4.21 判别埋点 → 0.4.25 已定案修复：TouchObject.x/y = **视觉坐标**，
    // 正确逆映射 = B 候选（(P−C−view)/z+C，与 reanchorView 捏合锚点公式同一
    // 变换模型）；sendMouseAt/clickAt 已接入 visualToContentX/Y。
    // 埋点保留一轮做回归：修复后 r=（来自新映射）应与 B 相等——真机确认后删除。
    // 旧判别候选备忘：
    //   A（旧现状）：x/y 直接当内容坐标 —— 已定罪：放大态落点跑出视野
    //     （diag-hilog-0424：可见范围 y≤1285，A 落 1413，点击全打在画面外）。
    //   B（已采纳）：logic = (P − center − view)/zoom + center
    //   C：logic = (P − view)/zoom；F：logic = (P − center)/zoom + center − view
    if (this.zoomScale > 1.001 && this.canvasW > 0 && this.canvasH > 0 && rw > 0) {
      const z: number = this.zoomScale;
      const cx2: number = this.canvasW / 2;
      const cy2: number = this.canvasH / 2;
      const toRX: (lx: number) => number = (lx: number): number =>
        Math.round(lx / this.canvasW * rw);
      const toRY: (ly: number) => number = (ly: number): number =>
        Math.round(ly / this.canvasH * rh);
      const bx: number = toRX((canvasX - cx2 - this.viewX) / z + cx2);
      const by: number = toRY((canvasY - cy2 - this.viewY) / z + cy2);
      const cX: number = toRX((canvasX - this.viewX) / z);
      const cY: number = toRY((canvasY - this.viewY) / z);
      const fx: number = toRX((canvasX - cx2) / z + cx2 - this.viewX);
      const fy: number = toRY((canvasY - cy2) / z + cy2 - this.viewY);
      ServiceLocator.log().info(
        `[xform] A=(${rx},${ry}) B=(${bx},${by}) C=(${cX},${cY}) F=(${fx},${fy})` +
        `（点已知位置对照：哪个候选命中即真语义）`,
        'SessionPage');
    }
  }

  /**
   * 画布坐标 → 远端坐标 → sendMouse。
   * 所有鼠标动作的**唯一出口**，保证不存在漏换算的调用点。
   */
  private sendMouseAt(canvasX: number, canvasY: number, mask: number): void {
    const ctx: SessionContext | null = ServiceLocator.session().context();
    if (ctx === null) {
      return;
    }
    const rx: number = ctx.toRemoteX(this.visualToContentX(canvasX), this.canvasW);
    const ry: number = ctx.toRemoteY(this.visualToContentY(canvasY), this.canvasH);
    this.logInput(canvasX, canvasY, rx, ry, mask);
    ServiceLocator.session().sendMouse(ctx.sessionId, mask, rx, ry, 0);
  }

  /**
   * 视觉坐标 → 画面内容坐标（0.4.25 定案，[xform] 判别实验 + 几何证明）。
   *
   * 组件被 `.scale(zoom)`（默认中心锚点）+ `.translate(view)` 变换后，触摸/手势
   * 事件给出的是**视觉坐标 P**，不是内容坐标。本页变换模型（与 reanchorView
   * 捏合锚点公式、clampViewAxis 视觉左缘公式同一模型）：
   *   P = view + C + (q − C)·zoom   （先围绕画布中心缩放，再整体平移）
   * 逆映射：q = (P − view − C)/zoom + C。
   *
   * 真机定罪（diag-hilog-0424，zoom=2.70/view=(-348,-224)）：A 直用（旧逻辑）
   * 把点击打到远端 y≈1413，而屏幕可见范围按 B 变换只到 y≈1285 —— 每次点击
   * 都落在**视野之外** 130+px，用户感知「时钟/任务栏/窗口/桌面全都不能操作」。
   * zoom≈1 时变换为恒等，直通返回（避免浮点扰动已验证无误的 1 倍态）。
   */
  private visualToContentX(px: number): number {
    const z: number = this.zoomScale;
    if (z <= 1.001) {
      return px;
    }
    const c: number = this.canvasW / 2;
    return (px - this.viewX - c) / z + c;
  }

  private visualToContentY(py: number): number {
    const z: number = this.zoomScale;
    if (z <= 1.001) {
      return py;
    }
    const c: number = this.canvasH / 2;
    return (py - this.viewY - c) / z + c;
  }

  /**
   * 虚拟指针渲染坐标（0.4.88）：远端 x → 内容坐标 → 视觉坐标。
   * 与输入链 visualToContentX 同一变换模型（P = view + C + (q−C)·zoom），
   * 保证「画出来的位置 = 实际发送的绝对坐标」严格一致。
   * 会话未就绪时返回 -1（渲染层据此隐藏）。
   */
  private vmVisX(): number {
    const ctx: SessionContext | null = ServiceLocator.session().context();
    if (ctx === null || ctx.remoteWidth <= 0 || this.canvasW <= 0) {
      return -1;
    }
    const cx: number = this.tpRemoteX * this.canvasW / ctx.remoteWidth;
    const z: number = this.zoomScale;
    if (z <= 1.001) {
      return cx;
    }
    const c: number = this.canvasW / 2;
    return this.viewX + c + (cx - c) * z;
  }

  private vmVisY(): number {
    const ctx: SessionContext | null = ServiceLocator.session().context();
    if (ctx === null || ctx.remoteHeight <= 0 || this.canvasH <= 0) {
      return -1;
    }
    const cy: number = this.tpRemoteY * this.canvasH / ctx.remoteHeight;
    const z: number = this.zoomScale;
    if (z <= 1.001) {
      return cy;
    }
    const c: number = this.canvasH / 2;
    return this.viewY + c + (cy - c) * z;
  }

  /**
   * 触控板模式：手指落点是否远离虚拟指针（恢复 0.4.66/0.4.87 语义，0.4.92）。
   * 把手指位置换算成远端坐标后与指针求距，再按画布比例折回视觉 vp 判断
   * （zoom≈1 时 canvasW/rw 即远端像素→视觉 vp 的比例，近似即可）。
   */
  private tpFarFromPointer(px: number, py: number): boolean {
    const ctx: SessionContext | null = ServiceLocator.session().context();
    if (ctx === null || this.canvasW <= 0 || this.canvasH <= 0) {
      return false;
    }
    const rw: number = ctx.remoteWidth;
    const rh: number = ctx.remoteHeight;
    if (rw <= 0 || rh <= 0) {
      return false;
    }
    const ax: number = ctx.toRemoteX(this.visualToContentX(px), this.canvasW);
    const ay: number = ctx.toRemoteY(this.visualToContentY(py), this.canvasH);
    const dRemote: number = Math.hypot(ax - this.tpRemoteX, ay - this.tpRemoteY);
    const dVisual: number = dRemote * (this.canvasW / rw);
    return dVisual > TP_REANCHOR_VP;
  }

  /**
   * ⚠️ 手势事件的组件内坐标只能取 `fingerList[0].localX/localY`（相对组件原始区域）。
   * `event.offsetX/Y` 是**相对手指按下位置的增量**（gesture.d.ts 明确标注 Pan 场景），
   * 拿它当绝对坐标用会把移动/点击全打到错误位置（真机实证 2026-09-25）。
   */
  private fingerX(event: GestureEvent): number {
    const f: FingerInfo[] = event.fingerList;
    const f0: FingerInfo | undefined = f.length > 0 ? f[0] : undefined;
    // 元素级防御（0.4.19 实证崩溃 2026-09-27 15:40:01）：双指切换/抬指瞬间，
    // 框架可能给出 length>0 但 f[0]=undefined 的脏 fingerList（伴随
    // AceGesture "lastPointEvent_ update failed"），直接读 localX =
    // TypeError 未捕获 → 系统杀进程（Kill Reason:Js Error）。
    return f0 === undefined ? 0 : f0.localX;
  }

  private fingerY(event: GestureEvent): number {
    const f: FingerInfo[] = event.fingerList;
    const f0: FingerInfo | undefined = f.length > 0 ? f[0] : undefined;
    return f0 === undefined ? 0 : f0.localY;
  }

  /** 清掉「按住不动」定时器（幂等：未武装/已触发时调用无害） */
  private cancelHoldTimer(): void {
    if (this.holdTimerId >= 0) {
      clearTimeout(this.holdTimerId);
      this.holdTimerId = -1;
    }
  }

  /**
   * 「按住不动 → 拖选」的武装判定（0.4.12，替代误触率高的 LongPressGesture 右键）：
   * Pan 的 onActionStart 在**开始移动**时才触发，拿不到"手指已按住多久"——
   * 计时必须下沉到 onTouch（onTouch 与手势识别互不抢占，Pan 接管后事件仍持续到达）：
   *   Down：记起点、起 HOLD_DRAG_MS 定时器（dragMode 开着则立即武装）；
   *   Move：位移平方超 SLIDE_CANCEL_SQ → 取消定时器（快速轻扫 = 纯移光标，永不误拖选）；
   *   HOLD_DRAG_MS 内没动 → panHolding=true，之后的 Pan 拖动带左键按下语义；
   *   Up/Cancel：清定时器；若已武装但 Pan 从未接管（按住不动直接抬手），
   *              补发 MASK_NONE 释放左键（幂等：Pan end 已释放并复位则跳过）。
   *   第二根手指 Down：撤定时器并释放左键——双指是触控板/缩放模式，绝不拖选。
   */
  private handleCanvasTouch(event: TouchEvent): void {
    // 放大镜查看工具（0.4.76）：手指只拖取景框，绝不向远端发鼠标事件。
    // 双指同样只取第一触点（工具模式期间双指缩放/滚轮暂不可用）。
    if (this.magnifierOn) {
      if (event.type === TouchType.Down || event.type === TouchType.Move) {
        const changed: TouchObject[] = event.changedTouches;
        if (changed.length > 0 && changed[0] !== undefined) {
          this.magnifierX = Math.min(Math.max(changed[0].x, 0), this.canvasW);
          this.magnifierY = Math.min(Math.max(changed[0].y, 0), this.canvasH);
        }
      }
      return;
    }
    if (event.type === TouchType.Down) {
      if (event.touches.length >= 2) {
        ServiceLocator.log().info(`[touch] Down x2 n=${event.touches.length}`, 'SessionPage');
        this.cancelHoldTimer();
        this.stopLoupe();
        if (this.panHolding) {
          // 0.4.66：触控板模式左键按在虚拟指针上，释放也要落在同一位置
          if (this.touchpadMode) {
            this.sendMouseRemote(MASK_NONE, true);
          } else {
            this.sendMouseAt(this.panX, this.panY, MASK_NONE);
          }
          this.panHolding = false;
        }
        return;
      }
      const changed: TouchObject[] = event.changedTouches;
      if (changed.length === 0 || changed[0] === undefined) {
        return; // 脏事件防御（0.4.19）：空/含 undefined 的 changedTouches 不处理
      }
      const t: TouchObject = changed[0];
      this.touchDownX = t.x;
      this.touchDownY = t.y;
      // 0.4.42：新触摸开始，复位长按右键的判定标志
      // （suppressNextTap 一并复位：若长按抬手时 Tap 未随行，标志会残留吃掉下一次轻点）
      this.armedByTimer = false;
      this.panTookOver = false;
      this.suppressNextTap = false;
      this.edgeSnapRx = -1;
      ServiceLocator.log().info(
        `[touch] Down t=(${t.x.toFixed(0)},${t.y.toFixed(0)}) n=${event.touches.length} dragMode=${this.dragMode}`,
        'SessionPage');
      // 起点同步进 panX/panY：按住不动直接抬手时，释放报文打在手指位置
      // （否则会用到上一次手势的陈旧坐标，光标瞬移）。
      this.panX = t.x;
      this.panY = t.y;
      this.cancelHoldTimer();
      // 0.4.66 触控板模式：仅本模式开启后的首次落指把虚拟指针锚定到手指处；
      // 之后每次 Down 只更新相对位移基线（tpLast），指针位置保持持久——
      // 「逼近→抬手→轻点」的轻点落指绝不能把指针拉回手指（失灵根因）。
      if (this.touchpadMode) {
        this.tpLastX = t.x;
        this.tpLastY = t.y;
        if (!this.tpInitDone || this.tpFarFromPointer(t.x, t.y)) {
          // 0.4.92 恢复 0.4.87 语义（0.4.90 的废除被真机推翻）：远触点重锚。
          // 用户习惯「按到哪点到哪」——长按拖选的目标几乎总是手指正按着的
          // 东西；0.4.90 不重锚后武装按在旧蓝点位置（hilog 00:09 手指 (230,100)
          // 蓝点 (384,178)，差 150+vp）→「放大镜定位就偏」「蓝点没出现」。
          // 按下后滑动微调（gain 0.5）才是触控板的正确用法，逼近应该在
          // **按下之后**做，而不是落指之前。
          this.tpAnchorRemote(t.x, t.y);
          this.tpInitDone = true;
        }
        this.loupeX = t.x;
        this.loupeY = t.y;
      }
      // 0.4.23：放大态（zoom>1.001）拖选武装一律不启动——dragMode 立即武装
      // 和 400ms 定时器武装都会把单指平移堵死（0.4.22 真机实锤：dragMode=true
      // → [pan] start holding=true → 平移分支永不进入，画面拖不动）。
      // 放大态要拖选/移光标请先捏合缩回 1 倍。
      if (this.zoomScale <= 1.001) {
        if (this.dragMode && !this.touchpadMode && !this.autoScrollOn) {
          // dragMode 开关：按下即拖选，无需定时器。
          // 0.4.66：触控板模式下抑制——拖动语义已让给「相对移动指针」，
          // 拖选改由长按 400ms 武装（与官方触控板范式一致）。
          // 0.4.98：滚动锁期间同样抑制（单指拖=移动指针调滚动速度）。
          this.panHolding = true;
          // 0.4.82 右缘吸附：起步点在滚动条区（远端右缘）→ 锁 X，拖动只走垂直
          const snapCtx: SessionContext | null = ServiceLocator.session().context();
          if (snapCtx !== null && this.canvasW > 0 && snapCtx.remoteWidth > 0) {
            const rx0: number = snapCtx.toRemoteX(this.visualToContentX(t.x), this.canvasW);
            this.edgeSnapRx = rx0 >= snapCtx.remoteWidth - EDGE_SNAP_RX ? Math.round(rx0) : -1;
          }
          // 0.4.66 拖选放大镜（直接映射）：按下即拖选的场景圈随按随显
          // （延迟 150ms 防快速轻点闪圈）。此前放大镜只挂在触控板模式，
          // 用户开「左键」拖选时看不到圈（真机反馈 2026-11-26）。
          this.loupeX = t.x;
          this.loupeY = t.y;
          this.startLoupeDelayed();
        } else {
          // 触控板模式用更长的长按阈值（550ms）：400ms 会把双击的第二下
          // 误判成右键（0.4.66 真机实测）
          const holdMs: number = this.touchpadMode ? HOLD_DRAG_MS_TP : HOLD_DRAG_MS;
          this.holdTimerId = setTimeout(() => {
            this.holdTimerId = -1;
            // 滚动锁（0.4.96）：期间长按不当左键武装——滚动模式没有拖选语义，
            // 按住左键会在远端拖出选区/拖拽，干扰自动滚动。抬手时走 tap
            // 分支退出滚动锁。
            if (this.autoScrollOn) {
              return;
            }
            if (this.touchpadMode) {
              // 0.4.95：长按武装 = **在虚拟指针当前位置按下**（0.4.89 语义恢复）。
              // 0.4.89 当时失败不是语义错，是蓝点根本没渲染（@State 短路 bug，
              // 0.4.94 定案）——用户看不见指针，「按在指针处」等于按在盲区。
              // 现在指针可见，滑动逼近（glide）工作流成立：
              //   滑动把蓝点逼到滑块上 → 停住长按 550ms → 按在蓝点=滑块上
              //   → 继续滑 = 拖滑块 → 抬手释放。
              // 0.4.92 的「武装重锚到手指」会抹掉逼近成果：按在滑块旁的轨道上
              // （07:59 实锤：按点距滑块 45 远端px，拖 18px 毫无反应 = 「控制
              // 不了滚动条」）。文本拖选习惯不受影响：Down 时远触点已重锚
              // （tpFarFromPointer），武装时指针≈手指，与 0.4.87 行为一致。
              // 0.4.82 右缘吸附：指针落在滚动条区（远端右缘）→ 锁 X
              const snapCtx2: SessionContext | null = ServiceLocator.session().context();
              if (snapCtx2 !== null && snapCtx2.remoteWidth > 0
                && this.tpRemoteX >= snapCtx2.remoteWidth - EDGE_SNAP_RX) {
                this.edgeSnapRx = Math.round(this.tpRemoteX);
              }
              ServiceLocator.log().info(
                `[vmptr] 武装(指针处) 指针=(${this.tpRemoteX.toFixed(0)},${this.tpRemoteY.toFixed(0)})`
                + ` 手指=(${this.panX.toFixed(0)},${this.panY.toFixed(0)}) edgeSnap=${this.edgeSnapRx}`,
                'SessionPage');
              // 武装即开放大镜：圈取景跟指针（loupeTick 取 tpRemote，锚定后
              // 指针=手指位置），拖选中圈里看得清按住的目标
              this.loupeX = this.panX;
              this.loupeY = this.panY;
              this.startLoupe();
            }
            this.panHolding = true;
            // 0.4.42：标记「定时器武装」（区别于 dragMode 按下即武装），
            // 抬手时据此判定长按右键
            this.armedByTimer = true;
          }, holdMs);
        }
      }
      return;
    }
    if (event.type === TouchType.Move) {
      if (this.holdTimerId >= 0) {
        const changed: TouchObject[] = event.changedTouches;
        if (changed.length === 0 || changed[0] === undefined) {
          return; // 脏事件防御（0.4.19）
        }
        const t: TouchObject = changed[0];
        const dx: number = t.x - this.touchDownX;
        const dy: number = t.y - this.touchDownY;
        if (dx * dx + dy * dy > SLIDE_CANCEL_SQ) {
          // 手指在滑 → 不是"按住不动"，取消武装
          ServiceLocator.log().info(`[touch] Move 取消武装 d=(${dx.toFixed(0)},${dy.toFixed(0)})`, 'SessionPage');
          this.cancelHoldTimer();
        }
      }
      return;
    }
    // Up / Cancel 同路：清定时器；武装态收尾。
    ServiceLocator.log().info(`[touch] ${event.type} holding=${this.panHolding}`, 'SessionPage');
    this.cancelHoldTimer();
    this.stopLoupe();
    if (this.panHolding) {
      // 0.4.42：定时器武装（按住 ≥400ms）且 Pan 从未接管（没拖动）= 长按右键。
      // dragMode 按下即武装不算长按（否则拖动模式轻点会变右键）；Pan 已接管
      // （拖选/平移进行中）也不算——那是拖选语义，左键由 Pan end 释放。
      if (event.type === TouchType.Up && this.armedByTimer && !this.panTookOver) {
        ServiceLocator.log().info('[touch] 长按未拖动 → 右键', 'SessionPage');
        // 0.4.66：触控板模式右键落在虚拟指针处（指针与手指位置解耦）
        if (this.touchpadMode) {
          this.clickAtRemote(this.tpRemoteX, this.tpRemoteY, true);
        } else {
          this.clickAt(this.panX, this.panY, true);
        }
        this.suppressNextTap = true; // 压制同一抬手触发的 TapGesture 左键
      } else {
        // 0.4.66：触控板模式释放落在虚拟指针（Cancel 收尾等兜底路径同口径）。
        // force=true：释放绝不能被去重/节流吞掉，否则左键残留按下。
        if (this.touchpadMode) {
          this.sendMouseRemote(MASK_NONE, true);
        } else if (this.edgeSnapRx >= 0) {
          // 0.4.82：吸附拖选的释放也锁 X（拖动中手指水平漂移，不能按手指位置放键）
          const uctx: SessionContext | null = ServiceLocator.session().context();
          if (uctx !== null && this.canvasH > 0) {
            const ry1: number = uctx.toRemoteY(
              this.visualToContentY(this.panY), this.canvasH);
            ServiceLocator.session().sendMouse(uctx.sessionId, MASK_NONE, this.edgeSnapRx, ry1, 0);
          }
        } else {
          this.sendMouseAt(this.panX, this.panY, MASK_NONE);
        }
      }
      this.panHolding = false;
      this.armedByTimer = false;
      this.edgeSnapRx = -1;
    }
  }

  /**
   * 单击画布 = 纯远端左键点击，**不再弹手机键盘**（2026-09-26 用户反馈：
   * 每次点击都拉起输入法很碍事）。需要打字时用工具栏的键盘按钮开关键盘面板。
   */

  /**
   * 双击 = 远端**左键双击**（两对按下/抬起几乎同时到达，远端按双击处理）。
   * ⚠️ 之前映射成右键是反直觉的：用户在文本框上双击（Windows 习惯），
   * 收到的是右键 → 弹上下文菜单，焦点永远落不上；且右键已由长按承担。
   */
  private doubleClickAt(x: number, y: number): void {
    this.clickAt(x, y, false);
    this.clickAt(x, y, false);
  }

  /** 键盘面板开合时清空面板并复位增量基线（重开后内容与远端不再有对齐关系）。 */
  private resetKeyboardBaseline(): void {
    this.clearPanelInput();
  }

  /** 键盘面板 TextInput 聚焦（软键盘弹出的前提）。构建完成前聚焦会落空，等一帧再请求。 */
  private focusKbInput(): void {
    setTimeout(() => {
      try {
        this.getUIContext().getFocusController().requestFocus('remoteKbInput');
      } catch (e) {
        // 聚焦失败不影响功能：面板还在，用户可手动点输入框
      }
    }, 120);
  }

  /**
   * 单击：先移动到位 → 按下 → 抬起，成对发送。
   * ⚠️ 服务端 DOWN/UP 不携带定位语义（在"当前光标位置"按下），纯点按不会触发
   * PanGesture 的移动事件，光标可能还停在旧位置——必须先发一条 MASK_NONE 把
   * 光标送到点击点（2026-09-26 真机+探针实证：点任务栏图标落在旧位置）。
   * 附带自愈：若上一会话残留按下状态，这条 MASK_NONE 会先把它释放。
   */
  private clickAt(canvasX: number, canvasY: number, right: boolean): void {
    const ctx: SessionContext | null = ServiceLocator.session().context();
    if (ctx === null) {
      return;
    }
    // 0.4.25：与 sendMouseAt 同款视觉→内容逆映射（放大态点击坐标定案修复）。
    const rx: number = ctx.toRemoteX(this.visualToContentX(canvasX), this.canvasW);
    const ry: number = ctx.toRemoteY(this.visualToContentY(canvasY), this.canvasH);
    const mask: number = right ? MASK_RIGHT : MASK_LEFT;
    this.logInput(canvasX, canvasY, rx, ry, mask);
    ServiceLocator.session().sendMouse(ctx.sessionId, MASK_NONE, rx, ry, 0);
    ServiceLocator.session().sendMouse(ctx.sessionId, mask, rx, ry, 0);
    ServiceLocator.session().sendMouse(ctx.sessionId, MASK_NONE, rx, ry, 0);
  }

  /** 单击一个控制键（down+up 成对）。⚠️ 必须走 ControlKey 联合体——
   * Chr(VK<<16) 是 Translate 模式语义，Legacy 模式把 Chr 当字面字符直接键入（退格会打出乱码）。 */
  private sendControlClick(name: string): void {
    const ctx: SessionContext | null = ServiceLocator.session().context();
    if (ctx === null) {
      return;
    }
    ServiceLocator.session().sendControlKey(ctx.sessionId, name, true);
    ServiceLocator.session().sendControlKey(ctx.sessionId, name, false);
  }

  /**
   * 快捷键：按 SHORTCUTS 表发送（控制条快捷行与快捷键面板共用）。
   * 走组合键专用通道：修饰键随事件 modifiers 字段下发（官方同款语义），
   * 桌面端对带 modifiers 的主键走真实 VK 按键路径——Ctrl+V 才是"粘贴"
   * 而不是打出字面 "v"（2026-09-26 真机实证：字面 Unicode 路径不叠加 Ctrl）。
   */
  private sendCombo(index: number): void {
    if (index < 0 || index >= SHORTCUTS.length) {
      return;
    }
    const ctx: SessionContext | null = ServiceLocator.session().context();
    if (ctx === null) {
      return;
    }
    const def: ShortcutDef = SHORTCUTS[index];
    ServiceLocator.session().sendCombo(ctx.sessionId, def.mods, def.key);
  }

  /**
   * 组合键原始通道（0.4.66 悬浮窗控工具条专用）：SHORTCUTS 表之外的窗口控制
   * 组合键（Win+Up/Down/Left/Right、Alt+F4、F11）直接下发。mods/key 名必须
   * 对照核心 input.rs `control_key_enum` 的 match 表，表外名字被静默丢弃。
   */
  private sendComboRaw(mods: string[], key: string): void {
    const ctx: SessionContext | null = ServiceLocator.session().context();
    if (ctx === null) {
      return;
    }
    ServiceLocator.session().sendCombo(ctx.sessionId, mods, key);
  }

  /** Alt+F4 二次确认（0.4.66）：关窗键高危，误触可能丢失远端未保存内容 */
  private confirmCloseWindow(): void {
    promptAction.showDialog({
      title: '关闭远端窗口？',
      message: '将向远端电脑当前窗口发送 Alt+F4，未保存的内容可能丢失。',
      buttons: [
        { text: '取消', color: '#8FA3BF' },
        { text: '发送 Alt+F4', color: '#FF6B6B' }
      ]
    }).then((result: promptAction.ShowDialogSuccessResponse): void => {
      if (result.index === 1) {
        this.sendComboRaw(['alt'], 'f4');
      }
    }).catch((): void => {
      // 弹窗异常：不发关窗键，宁可让用户再按一次
      ServiceLocator.log().warn('Alt+F4 确认弹窗异常', 'SessionPage');
    });
  }

  /**
   * 悬浮窗控工具条动作分发（0.4.66）。
   * 组合键语义（Windows）：Win+Up=最大化、Win+Down=还原/最小化、
   * Win+Left/Right=左右半屏贴靠、F11=窗口全屏切换、Alt+F4=关闭。
   */
  private winAction(action: string): void {
    switch (action) {
      case 'max':
        this.sendComboRaw(['win'], 'up');
        break;
      case 'min':
        this.sendComboRaw(['win'], 'down');
        break;
      case 'left':
        // Windows Snap 助手会抢焦点：第一次贴靠后焦点落在助手 flyout 上，
        // 直接再发 Win+方向键会把「建议窗口」贴到另一边（真机反馈 2026-11-26）。
        // 先发 Esc 关助手、焦点回到刚贴靠的窗口，再贴靠。
        this.sendComboRaw([], 'esc');
        setTimeout((): void => {
          this.sendComboRaw(['win'], 'left');
        }, 120);
        break;
      case 'right':
        this.sendComboRaw([], 'esc');
        setTimeout((): void => {
          this.sendComboRaw(['win'], 'right');
        }, 120);
        break;
      case 'fullscreen':
        this.sendComboRaw([], 'f11');
        break;
      case 'close':
        this.confirmCloseWindow();
        break;
      default:
        break;
    }
  }

  /**
   * 触控板模式：把虚拟指针锚定到当前手指位置（仅开启模式后的首次落指调用）。
   * 注意：不再在此设置 tpLast 基线——Down 分支已单独维护，锚定与基线分离。
   */
  private tpAnchorRemote(px: number, py: number): void {
    const ctx: SessionContext | null = ServiceLocator.session().context();
    if (ctx === null) {
      return;
    }
    this.tpRemoteX = ctx.toRemoteX(this.visualToContentX(px), this.canvasW);
    this.tpRemoteY = ctx.toRemoteY(this.visualToContentY(py), this.canvasH);
    // 锚定后立即清空发送去重缓存：指针跳变必须完整下发（0.4.66）
    this.tpSentRx = -1;
    this.tpSentRy = -1;
    // 坐标链留痕（0.4.74）：手指视觉位置 → 远端锚定坐标，与圈内容偏差比对
    ServiceLocator.log().info(
      `[loupe] 锚定 手指视觉=(${px.toFixed(1)},${py.toFixed(1)}) 远端锚点=(${this.tpRemoteX.toFixed(1)},${this.tpRemoteY.toFixed(1)}) canvas=(${this.canvasW.toFixed(0)},${this.canvasH.toFixed(0)})`,
      'SessionPage');
    // 0.4.88 虚拟指针诊断：渲染链各环节尺寸一次打全（不显示时对照定位）
    ServiceLocator.log().info(
      `[vmptr] 锚定后 vmVis=(${this.vmVisX().toFixed(1)},${this.vmVisY().toFixed(1)})`
      + ` container=(${this.containerW.toFixed(0)},${this.containerH.toFixed(0)})`
      + ` fit=(${this.fitW.toFixed(0)},${this.fitH.toFixed(0)})`
      + ` canvas=(${this.canvasW.toFixed(0)},${this.canvasH.toFixed(0)})`
      + ` zoom=${this.zoomScale.toFixed(2)} tpInitDone=${this.tpInitDone}`,
      'SessionPage');
  }

  /**
   * 触控板模式：按相对位移移动虚拟指针（0.4.66）。
   * 手指位移（视觉 vp）× TOUCHPAD_GAIN × 内容比例 → 远端像素，clamp 进帧界。
   * 指针与手指解耦：手指滑 30vp、指针只走一半，可以「逼近」小目标再点。
   */
  private tpMoveRemote(dxF: number, dyF: number): void {
    const ctx: SessionContext | null = ServiceLocator.session().context();
    if (ctx === null) {
      return;
    }
    const rw: number = ctx.remoteWidth;
    const rh: number = ctx.remoteHeight;
    if (this.canvasW <= 0 || this.canvasH <= 0 || rw <= 0 || rh <= 0) {
      return;
    }
    // 滚动锁期间指针全速（0.4.97）：0.5 半速是「逼近小目标」的精调增益，
    // 滚动锁场景没有精调需求——速度滞后感 = 用户反馈「操作不灵活」
    const gain: number = this.autoScrollOn ? 1.0 : TOUCHPAD_GAIN;
    this.tpRemoteX = Math.min(Math.max(
      this.tpRemoteX + dxF * gain * (rw / this.canvasW), 0), rw - 1);
    // 0.4.82 右缘吸附：拖选中锁 X（滚动条拖动），水平移动不生效
    if (this.edgeSnapRx >= 0) {
      this.tpRemoteX = this.edgeSnapRx;
    }
    this.tpRemoteY = Math.min(Math.max(
      this.tpRemoteY + dyF * gain * (rh / this.canvasH), 0), rh - 1);
    // 0.4.89 拖选方向留痕：武装态节流 500ms 打一条 dy 链，供「方向反了」类
    // 反馈对照（dyF 手指增量 / tpRemoteY 指针远端 Y / 按键态）
    if (this.panHolding) {
      const nowMs: number = Date.now();
      if (nowMs - this.tpDragLogMs > 500) {
        this.tpDragLogMs = nowMs;
        ServiceLocator.log().info(
          `[vmptr] 拖选 dyF=${dyF.toFixed(1)} 指针Y=${this.tpRemoteY.toFixed(0)}`
          + ` mask=${this.maskName(this.panHolding ? MASK_LEFT : MASK_NONE)}`,
          'SessionPage');
      }
    }
    this.sendMouseRemote(this.panHolding ? MASK_LEFT : MASK_NONE);
  }

  /** 鼠标 mask 调试名（0.4.89 留痕用） */
  private maskName(mask: number): string {
    if (mask === MASK_LEFT) {
      return 'LEFT';
    }
    if (mask === MASK_RIGHT) {
      return 'RIGHT';
    }
    if (mask === MASK_MIDDLE) {
      return 'MIDDLE';
    }
    return 'NONE';
  }

  /** 触控板模式：按虚拟指针的远端坐标直接发鼠标报文（不过坐标换算）。
   *
   * 0.4.66 回归修复（延迟根因）：onActionUpdate 高频触发（真机可达 120Hz），
   * gain=0.5 下过半帧取整后坐标不变——无效报文挤占发送队列，远端指针滞后
   * 追赶。两层治理：
   * ① 去重：纯移动（MASK_NONE）且取整坐标与上次已发相同 → 跳过；
   * ② 节流：纯移动距上次发送 <16ms → 跳过（发的是绝对坐标，丢中间帧安全，
   *    手指停止后最多滞后一帧，可忽略）。
   * 带键报文（MASK_LEFT/MASK_RIGHT）永不去重/节流——按下/抬起状态必须完整传输。
   */
  private sendMouseRemote(mask: number, force: boolean = false): void {
    const ctx: SessionContext | null = ServiceLocator.session().context();
    if (ctx === null) {
      return;
    }
    const rx: number = Math.round(this.tpRemoteX);
    const ry: number = Math.round(this.tpRemoteY);
    if (!force && mask === MASK_NONE) {
      const nowMs: number = Date.now();
      if (rx === this.tpSentRx && ry === this.tpSentRy) {
        return;
      }
      if (nowMs - this.tpSentMs < 16) {
        return;
      }
      this.tpSentRx = rx;
      this.tpSentRy = ry;
      this.tpSentMs = nowMs;
    }
    if (force || mask !== MASK_NONE) {
      // 带键/强制报文走过后，去重缓存以本次位置为准（后续纯移动可正常去重）
      this.tpSentRx = rx;
      this.tpSentRy = ry;
      this.tpSentMs = Date.now();
    }
    ServiceLocator.session().sendMouse(ctx.sessionId, mask, rx, ry, 0);
  }

  /** 触控板模式：在虚拟指针当前位置单击（先就位→按下→抬起，同 clickAt 语义）。 */
  private clickAtRemote(rx: number, ry: number, right: boolean): void {
    const ctx: SessionContext | null = ServiceLocator.session().context();
    if (ctx === null) {
      return;
    }
    const mask: number = right ? MASK_RIGHT : MASK_LEFT;
    const x: number = Math.round(rx);
    const y: number = Math.round(ry);
    ServiceLocator.session().sendMouse(ctx.sessionId, MASK_NONE, x, y, 0);
    ServiceLocator.session().sendMouse(ctx.sessionId, mask, x, y, 0);
    ServiceLocator.session().sendMouse(ctx.sessionId, MASK_NONE, x, y, 0);
  }

  /** 触控板模式：在虚拟指针当前位置双击。 */
  private doubleClickAtRemote(): void {
    this.clickAtRemote(this.tpRemoteX, this.tpRemoteY, false);
    this.clickAtRemote(this.tpRemoteX, this.tpRemoteY, false);
  }

  /** 开/关触控板精度模式（0.4.66）；关闭时释放残留的左键按下态。 */
  private toggleTouchpad(): void {
    this.touchpadMode = !this.touchpadMode;
    if (!this.touchpadMode) {
      this.tpMoving = false;
      this.stopLoupe();
      if (this.autoScrollOn) {
        this.exitAutoScroll(false);
      }
      if (this.panHolding) {
        this.sendMouseRemote(MASK_NONE, true);
        this.panHolding = false;
      }
    } else {
      // 开启：复位锚定标记——开启后的首次落指把指针就位到手指处，
      // 之后指针持久化（0.4.66 回归修复）
      this.tpInitDone = false;
      this.tpSentRx = -1;
      this.tpSentRy = -1;
    }
    promptAction.showToast({
      message: this.touchpadMode
        ? '触控板模式：滑动=移动指针，轻点=左键，长按=右键'
        : '已退出触控板模式',
      duration: 1800
    });
  }

  /**
   * 滚动锁（0.4.96）：模仿鼠标滚轮（中键）点击的自动滚动。
   *
   * 进入：先发一条移动把指针就位到当前位置（可能已被滑动逼近到目标窗口），
   * 再发完整中键单击（MASK_MIDDLE=Down → MASK_NONE=Up）——Windows 的
   * sticky 自动滚动：光标变四向图标（远端画面自绘），此后移动指针、
   * 偏离锚点越远滚动越快。
   * 期间：单指滑动走触控板现有移动链（纯移动报文），不碰按键。
   * 退出：轻点画布或再点本按钮 = 再发一次中键单击。
   */
  private toggleAutoScroll(): void {
    if (this.autoScrollOn) {
      this.exitAutoScroll(true);
      return;
    }
    // 0.4.98：不再要求先开触控板模式——用户反馈两步操作嫌麻烦。滚动锁
    // 内部本就跑在指针体系上（锚点/增量移动/按坐标发报文），与模式无关；
    // 滚动锁期间的手势接管（tap 退出/pan 移指针/长按与 dragMode 抑制/
    // 双指忽略）使两种模式下行为一致。
    // 开锁时把指针重锚到手指最后落点——中键单击发在锚点，滚动图标出现在
    // 用户手指指定的地方（「按到哪锁到哪」）；没落过指时用画布中心兜底。
    if (this.tpInitDone) {
      this.tpAnchorRemote(this.panX, this.panY);
    } else {
      this.tpAnchorRemote(this.canvasW / 2, this.canvasH / 2);
      this.tpInitDone = true;
    }
    ServiceLocator.log().info(
      `[vmptr] 滚动锁重锚 手指=(${this.panX.toFixed(0)},${this.panY.toFixed(0)})`
      + ` 指针=(${this.tpRemoteX.toFixed(0)},${this.tpRemoteY.toFixed(0)})`,
      'SessionPage');
    this.sendMouseRemote(MASK_NONE, true);
    this.sendMouseRemote(MASK_MIDDLE, true);
    this.sendMouseRemote(MASK_NONE, true);
    this.autoScrollOn = true;
    ServiceLocator.log().info(
      `[vmptr] 滚动锁开 指针=(${this.tpRemoteX.toFixed(0)},${this.tpRemoteY.toFixed(0)})`,
      'SessionPage');
    promptAction.showToast({
      message: '滚动锁开：滑动调滚动，轻点画布退出',
      duration: 2200
    });
  }

  /** 退出滚动锁：再发一次中键单击（Windows sticky 自动滚动的退出手势）。
   *  quiet=true 用于异常收尾（断连/关触控板），不弹提示 */
  private exitAutoScroll(notice: boolean): void {
    if (!this.autoScrollOn) {
      return;
    }
    this.autoScrollOn = false;
    this.sendMouseRemote(MASK_MIDDLE, true);
    this.sendMouseRemote(MASK_NONE, true);
    if (notice) {
      promptAction.showToast({ message: '滚动锁已退出', duration: 1500 });
    }
  }

  /** 当前模式的截帧源尺寸（远端 px）：拖选放大镜 90×64（1.6 倍），
   * 放大镜查看工具 48×34（3 倍看小字）；圈显示尺寸两者一致 */
  private loupeSrcW(): number {
    return this.magnifierOn ? MAGNIFIER_SRC_W : LOUPE_SRC_W;
  }

  private loupeSrcH(): number {
    return this.magnifierOn ? MAGNIFIER_SRC_H : LOUPE_SRC_H;
  }

  /** 圈显示锚点（视觉 vp）：查看工具跟手指（magnifierX/Y），拖选跟手指
   *  （loupeX/Y，取景内容仍跟指针）。0.4.91/92 曾改成「跟指针 + 黑边 offset」，
   *  真机两轮实锤「定位就偏/拖选不准」——0.4.75~0.4.87 用户校准过的就是
   *  这个无 offset 公式，0.4.93 回滚。offset 该不该加由 0.4.93 双色探针定案，
   *  拍板后此处一次性修正，不再两头猜。 */
  private loupeAnchorX(): number {
    return this.magnifierOn ? this.magnifierX : this.loupeX;
  }

  private loupeAnchorY(): number {
    return this.magnifierOn ? this.magnifierY : this.loupeY;
  }

  /** 放大镜显示宽度（vp，0.4.67）：源区域远端 px × 固定放大倍率，clamp 到可视范围。
   * 旧公式乘 canvasW/remoteWidth（手机 ≈0.33）→ 圈内文字只有 0.66 倍原大，
   * 「圈里没有文字」的根因；现在 1.6vp/远端px，文字恒定 1.6 倍可读。 */
  private loupeW(): number {
    const upper: number = this.canvasW > 0 ? Math.min(260, this.canvasW - 16) : 260;
    const zoom: number = this.magnifierOn ? MAGNIFIER_ZOOM : LOUPE_ZOOM;
    return Math.max(120, Math.min(upper, Math.round(this.loupeSrcW() * zoom)));
  }

  private loupeH(): number {
    return Math.round(this.loupeW() * this.loupeSrcH() / this.loupeSrcW());
  }

  /** 整面降级：全 surface 按圈倍率铺开的显示宽（vp），容器 clip 只露目标区域 */
  private loupeFullW(): number {
    const ctx: SessionContext | null = ServiceLocator.session().context();
    if (ctx === null || ctx.remoteWidth <= 0 || this.loupeRsW <= 0) {
      return this.loupeW() * 4;
    }
    return this.loupeW() * ctx.remoteWidth * this.loupeKx / this.loupeRsW;
  }

  private loupeFullH(): number {
    const ctx: SessionContext | null = ServiceLocator.session().context();
    if (ctx === null || ctx.remoteHeight <= 0 || this.loupeRsH <= 0) {
      return this.loupeH() * 4;
    }
    return this.loupeH() * ctx.remoteHeight * this.loupeKy / this.loupeRsH;
  }

  /** 整面显示定位 X（0.4.75 改 position 方案）：超大图直接定位左上角在
   * -x0（x0 = Rx/RsW×圈宽），使 surface 像素 Rx 处精确落在圈左边缘——
   * 不依赖 Center 溢出 + translate 补偿的对齐语义（0.4.72 的取景在真机上
   * 行为与推演不符，用户实测偏右下/偏上方向不稳定）。数学无歧义： */
  private loupeFullPosX(): number {
    if (this.loupeRsW <= 0) {
      return 0;
    }
    return -(this.loupeRx / this.loupeRsW * this.loupeW());
  }

  /** 整面显示定位 Y：同 loupeFullPosX（图左上角 y = -y0，Ry 落在圈上边缘） */
  private loupeFullPosY(): number {
    if (this.loupeRsH <= 0) {
      return 0;
    }
    return -(this.loupeRy / this.loupeRsH * this.loupeH());
  }

  /**
   * 放大镜截帧一帧（0.4.66：校准 + 三级兼容链）：
   * ⓪ 校准（首次）：整面截一帧读真实流分辨率 —— 视频流分辨率可能 ≠ 远端
   *    桌面分辨率（低带宽走低分辨率编码流），直接拿远端坐标截 surface 区域
   *    会错位（真机反馈：圈内容与光标落点对不上）。kx/ky = 流/远端缩放系数。
   * ① 区域截帧：远端坐标 × k → surface 坐标（开销小，主路径）；
   * ② 区域失败 → 整面截帧 + UI 层 clip/offset 变换裁剪显示（PixelMap 无 crop）；
   * ③ 连续 3 次失败 → 停用放大镜并 toast 一次（画面源不支持读回）。
   * 截帧异常绝不打断拖选主流程。
   */
  private async loupeTick(): Promise<void> {
    if (this.loupeBusy || this.loupeBroken) {
      return;
    }
    const ctx: SessionContext | null = ServiceLocator.session().context();
    if (ctx === null || this.surfaceId.length === 0) {
      return;
    }
    const rw: number = ctx.remoteWidth;
    const rh: number = ctx.remoteHeight;
    if (rw <= 0 || rh <= 0) {
      return;
    }
    // 圈中心 = 当前指针的远端坐标：放大镜查看工具取手指位置逆映射（0.4.76），
    // 触控板模式取虚拟指针（tpRemote），直接映射（拖动模式）取手指位置逆映射
    let cx: number = this.tpRemoteX;
    let cy: number = this.tpRemoteY;
    if (this.magnifierOn) {
      cx = ctx.toRemoteX(this.visualToContentX(this.magnifierX), this.canvasW);
      cy = ctx.toRemoteY(this.visualToContentY(this.magnifierY), this.canvasH);
    } else if (!this.touchpadMode) {
      cx = ctx.toRemoteX(this.visualToContentX(this.panX), this.canvasW);
      cy = ctx.toRemoteY(this.visualToContentY(this.panY), this.canvasH);
    }
    this.loupeBusy = true;
    try {
      // ⓪ k 推导，**不做整面读回**（0.4.70）：hilog 铁证——校准前（纯区域
      // 截帧）出内容；此后每一轮（0.4.66 校准版/0.4.67/0.4.68/0.4.69）都先做
      // 过整面读回，区域与整面的显示内容全空，API 却报成功。改为
      // surface px ≈ 画布 vp × 屏幕密度 推导 k（展开态 2224/684、折叠态
      // 1080/332 均吻合 densityPixels≈3.25），跳过整面校准；若推导不可用
      // 直接走整面降级（降级内会按真实 surface 尺寸回填 k 自校正）。
      if (this.loupeKx <= 0 || this.loupeKy <= 0) {
        const dpr: number = display.getDefaultDisplaySync().densityPixels;
        if (this.canvasW > 0 && this.canvasH > 0 && dpr > 0) {
          this.loupeKx = this.canvasW * dpr / rw;
          this.loupeKy = this.canvasH * dpr / rh;
          ServiceLocator.log().info(
            `[loupe] k 推导 canvas=(${this.canvasW.toFixed(0)},${this.canvasH.toFixed(0)}) dpr=${dpr.toFixed(2)} remote=${rw}x${rh} k=(${this.loupeKx.toFixed(3)},${this.loupeKy.toFixed(3)})`,
            'SessionPage');
        } else {
          this.loupeFallback = true;
        }
      }
      if (!this.loupeFallback) {
        // ① 区域截帧（surface 坐标 = 远端坐标 × 缩放系数）。
        // 0.4.73：去掉 8 对齐（0.4.69 假设已被 0.4.70 像素自证推翻，且对齐
        // 在折叠态把区域高度失真到 11%）——用精确取整尺寸。
        const sw: number = rw * this.loupeKx;
        const sh: number = rh * this.loupeKy;
        const sW: number = Math.max(8, Math.round(this.loupeSrcW() * this.loupeKx));
        const sH: number = Math.max(8, Math.round(this.loupeSrcH() * this.loupeKy));
        const x: number = Math.min(Math.max(Math.round(cx * this.loupeKx) - Math.round(sW / 2), 0),
          Math.max(0, sw - sW));
        const y: number = Math.min(Math.max(Math.round(cy * this.loupeKy) - Math.round(sH / 2), 0),
          Math.max(0, sh - sH));
        try {
          const pm: image.PixelMap = await image.createPixelMapFromSurface(
            this.surfaceId, { x: x, y: y, size: { width: sW, height: sH } });
          const info: image.ImageInfo = await pm.getImageInfo();
          // 尺寸异常（≤0 / 与请求差太多）按失败处理转整面降级
          if (info.size.width <= 0 || info.size.height <= 0 ||
            Math.abs(info.size.width - sW) > 8 || Math.abs(info.size.height - sH) > 8) {
            await pm.release().catch((): void => {
            });
            throw new Error(`regional size abnormal: ${info.size.width}x${info.size.height}`);
          }
          if (!this.loupeLoggedOk) {
            this.loupeLoggedOk = true;
            // 像素级自证（0.4.70）：非零=图有内容；全零=读回真是空图；
            // -1=自证本身异常（不能下空图结论）
            let nz: number = -1;
            let total: number = 0;
            try {
              const buf: ArrayBuffer = new ArrayBuffer(info.size.width * info.size.height * 4);
              await pm.readPixelsToBuffer(buf);
              const u8: Uint8Array = new Uint8Array(buf);
              nz = 0;
              for (let i = 0; i < u8.length; i += 97) {
                total++;
                if (u8[i] !== 0) {
                  nz++;
                }
              }
            } catch (_pe) {
              // 自证失败：nz 保持 -1
            }
            ServiceLocator.log().info(
              `[loupe] 区域截帧 fmt=${info.pixelFormat} 请求=${sW}x${sH} 实际=${info.size.width}x${info.size.height} src=(${x},${y}) 像素自检 采样=${total} 非零=${nz}`,
              'SessionPage');
            if (nz === 0) {
              // 0.4.70 实锤：本机区域读回恒全零（8 对齐/无先导整面都空）。
              // 区域路线死刑，永久切整面路径（当轮生效，不再浪费时间在区域上）
              await pm.release().catch((): void => {
              });
              this.loupeFallback = true;
              ServiceLocator.log().warn(
                '[loupe] 区域读回全零（空图实锤）→ 永久转整面路径', 'SessionPage');
              // 不 return，落到下方整面路径
            }
          }
          if (!this.loupeFallback) {
            const old: image.PixelMap | null = this.loupePm;
            this.loupePm = pm;
            if (old !== null) {
              // 延迟释放（0.4.70）：上一帧可能仍在 ArkUI 上传管线中，
              // 立即 release 可能把它刷成空帧
              setTimeout((): void => {
                old.release().catch((): void => {
                });
              }, 400);
            }
            return;
          }
          await pm.release().catch((): void => {
          });
        } catch (e) {
          const err = e as BusinessError;
          this.loupeFallback = true;
          ServiceLocator.log().warn(
            `[loupe] 区域截帧失败 code=${err.code} msg=${err.message ?? ''}，转整面降级`, 'SessionPage');
        }
      }
      // ② 整面显示（本机唯一可用读回路径，0.4.71 实锤）
      try {
        const pm: image.PixelMap = await image.createPixelMapFromSurface(this.surfaceId);
        const info: image.ImageInfo = await pm.getImageInfo();
        this.loupeKx = info.size.width / rw;
        this.loupeKy = info.size.height / rh;
        this.loupeRsW = Math.max(8, Math.round(this.loupeSrcW() * this.loupeKx));
        this.loupeRsH = Math.max(8, Math.round(this.loupeSrcH() * this.loupeKy));
        this.loupeRx = Math.min(Math.max(Math.round(cx * this.loupeKx) - Math.round(this.loupeRsW / 2), 0),
          Math.max(0, info.size.width - this.loupeRsW));
        this.loupeRy = Math.min(Math.max(Math.round(cy * this.loupeKy) - Math.round(this.loupeRsH / 2), 0),
          Math.max(0, info.size.height - this.loupeRsH));
        if (!this.loupeLoggedFullOk) {
          this.loupeLoggedFullOk = true;
          // 整面读回同款像素自证（0.4.71）：区域全零已实锤，整面是否有内容
          // 决定 surface 读回路线生死——有内容走 clip 显示；也全零则整条
          // ArkTS surface 读回路线死刑，下一版转 Rust 解码帧裁剪
          let nz: number = -1;
          let total: number = 0;
          try {
            const buf: ArrayBuffer = new ArrayBuffer(info.size.width * info.size.height * 4);
            await pm.readPixelsToBuffer(buf);
            const u8: Uint8Array = new Uint8Array(buf);
            nz = 0;
            for (let i = 0; i < u8.length; i += 9973) {
              total++;
              if (u8[i] !== 0) {
                nz++;
              }
            }
          } catch (_pe) {
            // 自证异常：nz=-1，不下空图结论，照常显示
          }
          ServiceLocator.log().info(
            `[loupe] 整面截帧 fmt=${info.pixelFormat} ${info.size.width}x${info.size.height} 像素自检 采样=${total} 非零=${nz}`,
            'SessionPage');
          if (nz === 0) {
            await pm.release().catch((): void => {
            });
            throw new Error('full-frame readback all zero');
          }
        }
        // 坐标链留痕（0.4.74，每次落指前 2 条）：圈中心=指针远端坐标、
        // 截帧区域、surface 实际尺寸——与真机肉眼偏差比对定位系统性偏移
        if (this.loupeLogBudget > 0) {
          this.loupeLogBudget--;
          ServiceLocator.log().info(
            `[loupe] 坐标 c=(${cx.toFixed(1)},${cy.toFixed(1)})远端 触控板=${this.touchpadMode} ` +
            `region=(${this.loupeRx},${this.loupeRy})+${this.loupeRsW}x${this.loupeRsH} ` +
            `surface=${info.size.width}x${info.size.height} k=(${this.loupeKx.toFixed(3)},${this.loupeKy.toFixed(3)})`,
            'SessionPage');
        }
        const old: image.PixelMap | null = this.loupeFullPm;
        this.loupeFullPm = pm;
        if (old !== null) {
          setTimeout((): void => {
            old.release().catch((): void => {
            });
          }, 400);
        }
      } catch (e) {
        const err = e as BusinessError;
        this.loupeFailCount++;
        ServiceLocator.log().warn(
          `[loupe] 整面截帧也失败 code=${err.code} msg=${err.message ?? ''} n=${this.loupeFailCount}`, 'SessionPage');
        if (this.loupeFailCount >= 3) {
          this.loupeBroken = true;
          this.stopLoupe();
          promptAction.showToast({ message: '画面读回不可用，放大镜停用', duration: 2500 });
        }
      }
    } finally {
      this.loupeBusy = false;
    }
  }

  /** 开放大镜（长按武装时调用；锚点 = 当前手指位置） */
  private startLoupe(): void {
    // 互斥（0.4.76）：放大镜查看工具活跃时拖选放大镜绝不启动（手势已拦截，双保险）
    if (this.magnifierOn) {
      return;
    }
    this.cancelLoupeDelay();
    if (this.loupeBroken || this.loupeTimerId >= 0) {
      return;
    }
    // 每次落指允许 2 条坐标留痕（0.4.74 偏差比对）
    this.loupeLogBudget = 2;
    // 定位基准 = 开圈瞬间的锚点（0.4.67：拖动偏离此点超阈值即收圈）
    this.loupeRefX = this.loupeX;
    this.loupeRefY = this.loupeY;
    this.loupeOn = true;
    this.loupeTick();
    this.loupeTimerId = setInterval((): void => {
      this.loupeTick();
    }, LOUPE_INTERVAL_MS);
  }

  /**
   * 拖选是否已实际开始（0.4.67）：手指离开定位基准超过 LOUPE_HIDE_MOVE_VP。
   * 圈只服务「定位起点」阶段——起点定了、拖选动了，圈就该消失（真机反馈：
   * 圈一直跟到选择结束挡视线）。
   */
  private loupeShouldHide(x: number, y: number): boolean {
    const dx: number = x - this.loupeRefX;
    const dy: number = y - this.loupeRefY;
    return dx * dx + dy * dy > LOUPE_HIDE_MOVE_VP * LOUPE_HIDE_MOVE_VP;
  }

  /** 拖动模式：按下后稍候开放大镜（150ms），快速轻点不闪圈 */
  private startLoupeDelayed(): void {
    this.cancelLoupeDelay();
    this.loupeDelayId = setTimeout((): void => {
      this.loupeDelayId = -1;
      this.startLoupe();
    }, 150);
  }

  private cancelLoupeDelay(): void {
    if (this.loupeDelayId >= 0) {
      clearTimeout(this.loupeDelayId);
      this.loupeDelayId = -1;
    }
  }

  /** 关放大镜（抬手/双指接管/退出触控板时调用；幂等） */
  private stopLoupe(): void {
    this.cancelLoupeDelay();
    if (this.loupeTimerId >= 0) {
      clearInterval(this.loupeTimerId);
      this.loupeTimerId = -1;
    }
    this.loupeOn = false;
    // 延迟释放（0.4.70）：在飞帧可能仍在 ArkUI 上传管线，立即 release 空帧
    const p: image.PixelMap | null = this.loupePm;
    this.loupePm = null;
    const full: image.PixelMap | null = this.loupeFullPm;
    this.loupeFullPm = null;
    setTimeout((): void => {
      if (p !== null) {
        p.release().catch((): void => {
        });
      }
      if (full !== null) {
        full.release().catch((): void => {
        });
      }
    }, 400);
  }

  /**
   * 放大镜查看工具开关（0.4.76）：与拖选放大镜互斥，复用同一截帧循环与渲染
   * （loupeTick 内按 magnifierOn 选取景中心与源尺寸）。开启后手指手势全部
   * 拦截为「拖动取景」，不向远端发任何鼠标事件。
   */
  private toggleMagnifier(): void {
    if (this.magnifierOn) {
      this.magnifierOn = false;
      // 关闭 = 清循环与画面（loupeOn 本就为 false，stopLoupe 幂等安全）
      this.stopLoupe();
      // 恢复开启前的画质档（异步，失败静默——主流程不受影响）
      this.restoreMagnifierQuality();
      return;
    }
    // 互斥：先收掉可能存活的拖选放大镜（含其定时器与 PM）
    this.stopLoupe();
    // 滚动锁期间轻点=退出滚动，放大镜的"拖动取景"会收掉轻点通道——
    // 组合态会死锁（滚动锁退不出来），开放大镜先退出滚动锁
    this.exitAutoScroll(false);
    this.magnifierOn = true;
    // 初始取景 = 画布中心
    this.magnifierX = this.canvasW / 2;
    this.magnifierY = this.canvasH / 2;
    if (this.loupeBroken) {
      // 整面读回曾判死刑（连续失败），直接提示不再空转
      promptAction.showToast({ message: '当前设备画面源不支持放大镜', duration: 2500 });
      this.magnifierOn = false;
      return;
    }
    // 自动提档到高清（0.4.84）：放大镜清晰度上限 = 视频流信息量，
    // 流畅档低码率下源就糊；只在用户当前不是高清时临时切换
    this.applyMagnifierQuality();
    this.loupeLogBudget = 1;
    this.loupeTick();
    this.loupeTimerId = setInterval((): void => {
      this.loupeTick();
    }, LOUPE_INTERVAL_MS);
  }

  /** 放大镜工具开启时临时提档到高清（0.4.84）。switchQuality 会同步下拉框
   * UI——临时档期间显示「高清」是真实流状态，恢复后回原档。工具开启期间
   * 用户手动换档的话，关闭时以保存的原档为准（预期行为）。 */
  private applyMagnifierQuality(): void {
    if (this.magnifierQualitySaved >= 0) {
      return; // 已在临时档
    }
    if (this.qualityIndex === qualityToIndex(QualityLevel.HD)) {
      return; // 用户本来就用高清
    }
    this.magnifierQualitySaved = this.qualityIndex;
    this.switchQuality(qualityToIndex(QualityLevel.HD)).catch((): void => {
      this.magnifierQualitySaved = -1;
    });
  }

  /** 关闭放大镜工具时恢复原画质档（幂等） */
  private restoreMagnifierQuality(): void {
    if (this.magnifierQualitySaved < 0) {
      return;
    }
    const saved: number = this.magnifierQualitySaved;
    this.magnifierQualitySaved = -1;
    this.switchQuality(saved).catch((): void => {
    });
  }

  /**
   * 实时转发：把面板输入的增量以 Seq 报文键入远端焦点窗口。
   * - 追加：发增量 Seq（down/press=false，官方 input_string 同款）
   * - 删减：按差值发退格（ControlKey::Backspace，down+up 成对单击）
   * - 替换（IME 自动纠正等）：先退格清旧再发新串
   * 拼音组合态由 onWillChange 的 previewText 过滤，不会到这里。
   */
  private forwardDelta(content: string): void {
    const ctx: SessionContext | null = ServiceLocator.session().context();
    if (ctx === null) {
      return;
    }
    try {
      if (content.startsWith(this.lastForwarded)) {
        const delta: string = content.substring(this.lastForwarded.length);
        if (delta.length > 0) {
          ServiceLocator.session().sendText(ctx.sessionId, delta);
        }
      } else if (this.lastForwarded.startsWith(content)) {
        const bs: number = this.lastForwarded.length - content.length;
        for (let i = 0; i < bs; i++) {
          this.sendControlClick('backspace');
        }
      } else {
        for (let i = 0; i < this.lastForwarded.length; i++) {
          this.sendControlClick('backspace');
        }
        if (content.length > 0) {
          ServiceLocator.session().sendText(ctx.sessionId, content);
        }
      }
      this.lastForwarded = content;
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2000 });
    }
  }

  /** 「换行」按钮：向远端发 Enter（聊天框发送/表单提交），并清空面板。 */
  private sendEnterKey(): void {
    const ctx: SessionContext | null = ServiceLocator.session().context();
    if (ctx === null) {
      return;
    }
    try {
      this.sendControlClick('enter');
      this.clearPanelInput();
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2000 });
    }
  }

  /** 清空面板输入并复位增量基线（程序化清空要挡住 onWillChange，防止误发退格）。 */
  private clearPanelInput(): void {
    this.isProgrammaticInputClear = true;
    this.keyboardText = '';
    this.lastForwarded = '';
    // 下一帧解除挡板（程序化变更同步完成）
    setTimeout(() => {
      this.isProgrammaticInputClear = false;
    }, 50);
  }

  // ── 连接时两步验证 ───────────────────────────────────────

  /**
   * 提交连接验证码（满 6 位自动触发）。
   *
   * 乐观清空输入框：提交结果不直接返回 —— 对了核心快照跳 CONNECTED（面板收起），
   * 错了 `twoFaWrong` 置位（黄字提示留在面板上），两种结局都不需要本页再做什么。
   */
  private submit2fa(): void {
    if (this.twoFaBusy) {
      return;
    }
    const code: string = this.twoFaCode.trim();
    if (code.length === 0) {
      return;
    }
    const ctx: SessionContext | null = ServiceLocator.session().context();
    if (ctx === null) {
      return;
    }
    this.twoFaBusy = true;
    this.twoFaCode = '';
    ServiceLocator.session().send2fa(ctx.sessionId, code);
    this.twoFaBusy = false;
  }

  /** 等码阶段放弃：断开会话并返回（后台任务的取消判据会在半秒内中止等码） */
  private cancel2fa(): void {
    this.disconnect();
  }

  // ── 会话内控制 ───────────────────────────────────────────

  /**
   * 系统返回拦截（页面生命周期）：左划返回手势 / 返回键都会走到这里。
   *
   * 会话仍在进行时**不直接退出**，弹确认框问用户是否结束连接——
   * 全面屏手势下左划极易误触，掉线重连的代价比多按一下高得多。
   * 返回 true 表示本页已消费本次返回事件（系统不再执行默认后退）。
   *
   * 注意：无活跃会话（失败页/已断开页）必须返回 false 走系统默认，
   * 否则用户会被困在本页出不去。
   */
  onBackPress(): boolean {
    if (!this.isSessionLive()) {
      return false;
    }
    this.requestBack();
    return true;
  }

  /** 会话是否处于「离开即断线」的生命周期 */
  private isSessionLive(): boolean {
    return this.sessState === SessionState.CONNECTING
      || this.sessState === SessionState.AUTHENTICATING
      || this.sessState === SessionState.CONNECTED
      || this.sessState === SessionState.RECONNECTING;
  }

  /**
   * 返回统一入口（顶栏「返回」与左划手势共用）：
   * 活跃会话先确认，非活跃会话维持原有行为（直接断开并返回）。
   */
  private requestBack(): void {
    if (!this.isSessionLive()) {
      this.disconnect();
      return;
    }
    promptAction.showDialog({
      title: '结束连接？',
      message: '当前会话仍在进行，结束后将断开与远端桌面的连接。',
      buttons: [
        { text: '继续连接', color: '#8FA3BF' },
        { text: '结束连接', color: '#FF6B6B' }
      ]
    }).then((result: promptAction.ShowDialogSuccessResponse): void => {
      if (result.index === 1) {
        this.disconnect();
      }
      // 选「继续连接」或点击遮罩取消：留在会话页，什么都不做
    }).catch((): void => {
      // 弹窗异常（极少见）：宁可留在会话页也不能静默退出
      ServiceLocator.log().warn('结束连接确认弹窗异常，已留在会话页', 'SessionPage');
    });
  }

  private async disconnect(): Promise<void> {
    try {
      await ServiceLocator.session().disconnect();
      this.sessState = SessionState.CLOSED;
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2000 });
    }
    try {
      // router.back() 是同步 API（返回 void，非 Promise），不能 await ——
      // 编译器不报，Code Linter 的 @typescript-eslint/await-thenable 会判 Error。
      router.back();
    } catch (e) {
      ServiceLocator.log().warn(`返回失败: ${toAppError(e).message}`, 'SessionPage');
    }
  }

  /** 开/关远端声音；失败回滚开关状态，避免 UI 与实际状态漂移 */
  private async toggleAudio(): Promise<void> {
    const next: boolean = !this.audioOn;
    this.audioOn = next;
    try {
      await ServiceLocator.session().setAudioEnabled(next);
    } catch (e) {
      this.audioOn = !next;
      ServiceLocator.log().warn(`切换远端声音失败: ${toAppError(e).message}`, 'SessionPage');
    }
  }

  /**
   * 请求麦克风权限（0.4.37）。user_grant 权限，首次开启弹系统授权框。
   * 返回 true = 已授权（含之前授过）。
   */
  private async ensureMicPermission(): Promise<boolean> {
    try {
      const atManager = abilityAccessCtrl.createAtManager();
      const result = await atManager.requestPermissionsFromUser(getContext(this),
        ['ohos.permission.MICROPHONE']);
      for (let i = 0; i < result.authResults.length; i++) {
        if (result.authResults[i] !== 0) {
          return false;
        }
      }
      return result.authResults.length > 0;
    } catch (e) {
      ServiceLocator.log().warn(`麦克风权限请求失败: ${toAppError(e).message}`, 'SessionPage');
      return false;
    }
  }

  /** 开/关右键模式（0.4.41）：toggle 时提示交互语义 */
  private toggleMouseRight(): void {
    this.mouseRightMode = !this.mouseRightMode;
    promptAction.showToast({
      message: this.mouseRightMode ? '右键模式：下一次轻点 = 鼠标右键' : '已恢复左键',
      duration: 1500
    });
  }

  /** 开/关麦克风；拒绝授权或开启失败回滚开关状态 */
  private async toggleMic(): Promise<void> {
    const next: boolean = !this.micOn;
    if (next && !(await this.ensureMicPermission())) {
      promptAction.showToast({ message: '未获麦克风权限，无法开启双向语音', duration: 2000 });
      return;
    }
    this.micOn = next;
    try {
      await ServiceLocator.session().setMicEnabled(next);
    } catch (e) {
      this.micOn = !next;
      promptAction.showToast({ message: `切换麦克风失败: ${toAppError(e).message}`, duration: 2000 });
      ServiceLocator.log().warn(`切换麦克风失败: ${toAppError(e).message}`, 'SessionPage');
    }
  }

  private async switchQuality(index: number): Promise<void> {
    if (index < 0 || index >= QUALITY_ORDER.length) {
      return;
    }
    this.qualityIndex = index;
    try {
      await ServiceLocator.session().setQuality(QUALITY_ORDER[index]);
      // 画质变更后必须请求关键帧，否则要等下一个 GOP 才刷新，用户会看到长时间糊屏
      await ServiceLocator.session().requestKeyframe();
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2000 });
    }
  }

  private async switchDisplay(): Promise<void> {
    if (this.displayCount <= 1) {
      // 带上分辨率自证数据来自对端真实 PeerInfo（而非数据缺失时的兜底）
      const suffix: string = this.displayBrief.length > 0 ? `（${this.displayBrief}）` : '';
      promptAction.showToast({ message: `远端只有 1 个显示器${suffix}，无需切换`, duration: 1800 });
      return;
    }
    const next: number = (this.displayIndex + 1) % this.displayCount;
    try {
      await ServiceLocator.session().switchDisplay(next);
      this.displayIndex = next;
      await ServiceLocator.session().requestKeyframe();
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2000 });
    }
  }

  private async toggleFullscreen(): Promise<void> {
    try {
      await ServiceLocator.system().setLandscapeFullScreen(!this.fullscreen);
      this.fullscreen = !this.fullscreen;
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2000 });
    }
  }

  private async sendLocalClipboard(): Promise<void> {
    if (this.clipText.length === 0) {
      promptAction.showToast({ message: '剪贴板内容为空', duration: 1500 });
      return;
    }
    const ctx: SessionContext | null = ServiceLocator.session().context();
    if (ctx === null) {
      return;
    }
    try {
      await ServiceLocator.session().sendClipboard(ctx.sessionId, this.clipText);
      promptAction.showToast({ message: '已发送到远端', duration: 1500 });
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2000 });
    }
  }

  private applyScale(v: number): void {
    const clamped: number = v < SCALE_MIN ? SCALE_MIN : (v > SCALE_MAX ? SCALE_MAX : v);
    if (Math.abs(clamped - this.zoomScale) > 0.01) {
      ServiceLocator.log().info(
        `[zoom] ${this.zoomScale.toFixed(2)}→${clamped.toFixed(2)}（请求 ${v.toFixed(2)}）`,
        'SessionPage');
    }
    this.zoomScale = clamped;
    // ROI：zoom 变了 ⇒ 可视区变了 ⇒ 同步视口 + 刷新补偿变换
    this.syncViewport();
    this.refreshTransform();
  }

  /** 缩放后重锚视口：锚点的视觉位置在缩放前后保持不变，再夹取防黑边。 */
  private reanchorView(): void {
    if (this.fitW <= 0 || this.fitH <= 0 || this.containerW <= 0 || this.containerH <= 0) {
      return;
    }
    const s0: number = this.baseScale;
    const s1: number = this.zoomScale;
    const cx: number = this.fitW / 2;
    const cy: number = this.fitH / 2;
    const tx: number = this.pinchBaseViewX + (this.pinchAnchorX - cx) * (s0 - s1);
    const ty: number = this.pinchBaseViewY + (this.pinchAnchorY - cy) * (s0 - s1);
    this.viewX = this.clampViewAxis(tx, this.fitW, this.containerW, cx);
    this.viewY = this.clampViewAxis(ty, this.fitH, this.containerH, cy);
    // ROI：view 变了 ⇒ 可视区变了 ⇒ 同步视口 + 刷新补偿变换
    this.syncViewport();
    this.refreshTransform();
  }

  /**
   * 单轴视口夹取：画布视觉宽盖不住容器 → 归零（保持居中，等价未缩放的 letterbox）；
   * 盖得住 → 限制平移范围，画布左缘不出容器左缘、右缘不出容器右缘。
   * 视觉左缘 L = O + C·(1−s) + t（O=画布原点、C=画布中心、t=本轴偏移）。
   */
  private clampViewAxis(t: number, fit: number, container: number, c: number): number {
    const free: number = fit * this.zoomScale - container;
    if (free <= 0) {
      return 0;
    }
    const o: number = (container - fit) / 2;
    const max: number = -o - c * (1 - this.zoomScale);
    const min: number = max - free;
    if (t > max) {
      return max;
    }
    if (t < min) {
      return min;
    }
    return t;
  }

  // ── ROI 重光栅化（0.4.39）────────────────────────────────

  private clampFinite(v: number, lo: number, hi: number): number {
    if (!Number.isFinite(v)) {
      return 1;
    }
    return v < lo ? lo : (v > hi ? hi : v);
  }

  /**
   * 逻辑变换（zoomScale/viewX/viewY）→ 实际 UI 变换（uiScaleX/...）。
   * 无生效 ROI（vpAppliedRec 为 null / clear）= 恒等拷贝；
   * 有生效 ROI = 补偿变换（见 VpRec 注释），applied 追平后与逻辑显示逐像素一致。
   */
  private refreshTransform(): void {
    const rec: VpRec | null = this.vpAppliedRec;
    const z: number = this.zoomScale;
    if (rec === null || rec.clear || this.canvasW <= 0 || this.canvasH <= 0) {
      this.uiScaleX = z;
      this.uiScaleY = z;
      this.uiViewX = this.viewX;
      this.uiViewY = this.viewY;
      return;
    }
    const gx: number = this.clampFinite(rec.mx * z / rec.fx, 0.05, 20);
    const gy: number = this.clampFinite(rec.my * z / rec.fy, 0.05, 20);
    this.uiScaleX = gx;
    this.uiScaleY = gy;
    this.uiViewX = this.viewX + z * rec.cx0 + gx * (this.canvasW / 2) - z * (this.canvasW / 2);
    this.uiViewY = this.viewY + z * rec.cy0 + gy * (this.canvasH / 2) - z * (this.canvasH / 2);
  }

  /**
   * 把当前逻辑视口同步给核心（zoom/view/几何变化时调用；按签名去重）。
   * zoom>1.001 ⇒ 请求可视区（ROI 模式）；≤1.001 ⇒ 清除回整帧。
   * ROI 坐标推导：容器 [0,K] 按渲染恒等式 L = O + C(1−s) + t 逆映射到内容、
   * 再映射到远端像素（与 clampViewAxis / B 逆映射同一坐标约定）。
   */
  private syncViewport(force: boolean = false): void {
    const ctx: SessionContext | null = ServiceLocator.session().context();
    const rw: number = ctx !== null ? ctx.remoteWidth : 0;
    const rh: number = ctx !== null ? ctx.remoteHeight : 0;
    const z: number = this.zoomScale;
    const ready: boolean = this.canvasW > 0 && this.canvasH > 0
      && this.containerW > 0 && this.containerH > 0 && rw > 0 && rh > 0;
    if (!ready || z <= 1.001) {
      if (this.vpEngaged || force) {
        this.requestVp(0, 0, 0, 0, true);
      }
      return;
    }
    const ox: number = (this.containerW - this.canvasW) / 2;
    const oy: number = (this.containerH - this.canvasH) / 2;
    const q0x: number = (0 - ox - (this.canvasW / 2) * (1 - z) - this.viewX) / z * (rw / this.canvasW);
    const q0y: number = (0 - oy - (this.canvasH / 2) * (1 - z) - this.viewY) / z * (rh / this.canvasH);
    // 0.4.77 拉扁根修：ROI 尺寸改按 **canvas 比例**（rw/z × rh/z），不再按容器可视区。
    // 旧算法请求 ROI 比例 = 容器比（竖屏 346:487），而核心把 ROI「最近邻铺满整块
    // 缓冲」→ 缓冲内容比例（应=canvas 346:194）被拉成容器比；竖屏容器高维请求
    // qh=2711/z 在 z<2.5 时必越帧界被 clamp 成全高，横向却按 z 缩——捏合过程中
    // 「缓冲新 ROI 先上屏、ArkTS 补偿记录 300ms 后追平」的窗口里横/纵失真不同步，
    // 双指放大字被拉扁（小屏容器越高于 canvas 越明显）。
    // canvas 比例 ROI：缓冲拉伸恒等比；陈旧期失真=全轴统一（仅瞬时倍率偏差，
    // 无比例失真）；且 z>1 ⇒ 恒在帧界内，clamp 分支不再触发。
    const qw: number = rw / z;
    const qh: number = rh / z;
    // 偶对齐（I420 色度半采样）+ clamp 进帧界；<32px 的离谱放大回整帧
    let x: number = Math.floor(Math.max(0, Math.min(q0x, rw - 2)) / 2) * 2;
    let y: number = Math.floor(Math.max(0, Math.min(q0y, rh - 2)) / 2) * 2;
    let w: number = Math.floor(Math.max(32, Math.min(qw, rw - x)) / 2) * 2;
    let h: number = Math.floor(Math.max(32, Math.min(qh, rh - y)) / 2) * 2;
    if (x + w > rw) {
      w = Math.floor((rw - x) / 2) * 2;
    }
    if (y + h > rh) {
      h = Math.floor((rh - y) / 2) * 2;
    }
    if (w < 32 || h < 32) {
      this.requestVp(0, 0, 0, 0, true);
      return;
    }
    const sig: string = `${x},${y},${w},${h}`;
    if (!force && sig === this.vpLastSig) {
      return;
    }
    this.requestVp(x, y, w, h, false);
  }

  /** 发视口请求并登记 epoch→快照（异步返回 epoch，追平前用旧记录补偿）。 */
  private requestVp(x: number, y: number, w: number, h: number, clear: boolean): void {
    const engage: boolean = !clear;
    const modeChanged: boolean = engage !== this.vpEngaged;
    this.vpEngaged = engage;
    this.vpLastSig = clear ? 'clear' : `${x},${y},${w},${h}`;
    ServiceLocator.session().setViewport(x, y, w, h).then((epoch: number): void => {
      if (epoch <= 0) {
        return;
      }
      const ctx2: SessionContext | null = ServiceLocator.session().context();
      const rw2: number = ctx2 !== null ? ctx2.remoteWidth : 0;
      const rh2: number = ctx2 !== null ? ctx2.remoteHeight : 0;
      const rec: VpRec = {
        epoch: epoch,
        clear: clear,
        cx0: !clear && rw2 > 0 && this.canvasW > 0 ? Math.round(x * this.canvasW / rw2) : 0,
        cy0: !clear && rh2 > 0 && this.canvasH > 0 ? Math.round(y * this.canvasH / rh2) : 0,
        fx: !clear && w > 0 && this.canvasW > 0 ? this.canvasW / w : 1,
        fy: !clear && h > 0 && this.canvasH > 0 ? this.canvasH / h : 1,
        mx: !clear && rw2 > 0 && this.canvasW > 0 ? this.canvasW / rw2 : 1,
        my: !clear && rh2 > 0 && this.canvasH > 0 ? this.canvasH / rh2 : 1
      };
      this.vpRecs.push(rec);
      if (this.vpRecs.length > 64) {
        this.vpRecs.splice(0, this.vpRecs.length - 64);
      }
    }).catch((): void => {
      // 视口是画质优化：失败只影响清晰度
    });
    if (modeChanged) {
      // 模式切换补关键帧：静屏时编码器不出帧，ROI 要等帧才生效，
      // 不补的话进入放大态后最长要等下一处画面变化才变清晰。
      ServiceLocator.session().requestKeyframe().catch((): void => {
      });
      ServiceLocator.log().info(
        `[roi] ${engage ? '进入' : '退出'} ROI 模式（已补关键帧）`, 'SessionPage');
    }
  }

  /** 300ms 轮询（onStateChange 调用）：applied 追平 → 更新补偿变换。 */
  private pollViewport(): void {
    ServiceLocator.session().viewportApplied().then((epoch: number): void => {
      if (epoch <= 0 || this.vpRecs.length === 0) {
        return;
      }
      let rec: VpRec | null = null;
      for (const r of this.vpRecs) {
        if (r.epoch <= epoch) {
          rec = r;
        }
      }
      if (rec === null) {
        return;
      }
      if (this.vpAppliedRec !== null && this.vpAppliedRec.epoch === rec.epoch) {
        return;
      }
      this.vpAppliedRec = rec;
      this.refreshTransform();
      ServiceLocator.log().info(
        `[roi] applied epoch=${epoch} clear=${rec.clear}`, 'SessionPage');
    }).catch((): void => {
    });
  }

  /** 会话收尾：清视口 + 清记录（全局核心状态不能跨会话残留）。 */
  private resetVpState(): void {
    this.vpLastSig = '';
    if (this.vpEngaged) {
      this.vpEngaged = false;
      ServiceLocator.session().setViewport(0, 0, 0, 0).catch((): void => {
      });
    }
    this.vpRecs = [];
    this.vpAppliedRec = null;
    this.refreshTransform();
  }

  /**
   * 单指进行中升级双指（0.4.81）：拖选/平移/触控板移动进行中落下第二根手指
   * → 立即切双指滚动/缩放。此前 Pan 的 onActionStart 早在单指时触发过
   * （panWheelMode=false），第二指完全被忽略——「拖选进行中滚不动」，
   * 只能抬手重来（真机反馈：滚动和文字拖选冲突）。左键释放/收圈/清定时器
   * 已由 onTouch Down 的多指分支完成，这里只接管手势态。
   * 返回 true = 已升级，调用方紧接着走 handleTwoFingerUpdate（首帧
   * dist==wheelDistStart、dMid=0，无跳变）。
   */
  private upgradeToTwoFinger(event: GestureEvent): boolean {
    const f: FingerInfo[] = event.fingerList;
    // 滚动锁（0.4.98）：期间禁止升级双指——升级会清 tpMoving 打断指针移动，
    // 双指滚轮报文也会与 sticky 自动滚动叠加
    if (this.autoScrollOn) {
      return false;
    }
    if (this.panWheelMode || f.length < 2
      || f[0] === undefined || f[1] === undefined) {
      return false;
    }
    this.panWheelMode = true;
    this.panning = false;
    this.tpMoving = false;
    this.wheelSubMode = WHEEL_SUB_UNDECIDED;
    this.wheelAcc = 0;
    this.wheelAccX = 0;
    const dx: number = f[0].localX - f[1].localX;
    const dy: number = f[0].localY - f[1].localY;
    this.wheelDistStart = Math.sqrt(dx * dx + dy * dy);
    this.lastMidX = (f[0].localX + f[1].localX) / 2;
    this.lastMidY = (f[0].localY + f[1].localY) / 2;
    this.baseScale = this.zoomScale;
    ServiceLocator.log().info('[pan2] 单指升级双指（拖选/平移 → 滚动/缩放）', 'SessionPage');
    return true;
  }

  /**
   * 双指 update 仲裁（见 panWheelMode 注释）。
   * - 间距变化超阈值 → zoom 子模式：按 dist/distStart 驱动锚点缩放；
   * - 平行移动 → 按**缩放状态**分流（0.4.20）：
   *     zoomScale > 1（画面溢出容器）→ **平移视口**（X/Y 跟手，clamp 防黑边）——
   *       放大后「屏幕拖不动」的修复：此前平移无任何手势承担，溢出区域永远看不到；
   *     zoomScale ≈ 1（无溢出，平移无意义）→ 滚轮：中点 Y 增量按格折算；
   * - scroll/pan 可升级为 zoom（先拖后捏），zoom 不回退（捏合的中点位移不算滚动）。
   */
  private handleTwoFingerUpdate(event: GestureEvent): void {
    const f: FingerInfo[] = event.fingerList;
    if (f.length < 2 || this.wheelDistStart <= 0) {
      return; // 抬起一根：整段冻结，等 onActionEnd 收尾
    }
    // 同源脏事件防御（0.4.19）：length≥2 但元素为 undefined → 一并冻结
    if (f[0] === undefined || f[1] === undefined) {
      return;
    }
    const dx: number = f[0].localX - f[1].localX;
    const dy: number = f[0].localY - f[1].localY;
    const dist: number = Math.sqrt(dx * dx + dy * dy);
    const midX: number = (f[0].localX + f[1].localX) / 2;
    const midY: number = (f[0].localY + f[1].localY) / 2;
    // 中点位移先算后存：zoom/pan/滚轮三分支共用同一基线，
    // 子模式切换（先滚后捏/先捏后拖）不会产生跨模式的巨大跳变
    const dMidX: number = midX - this.lastMidX;
    const dMidY: number = midY - this.lastMidY;
    this.lastMidX = midX;
    this.lastMidY = midY;

    if (this.wheelSubMode !== WHEEL_SUB_ZOOM
      && Math.abs(dist - this.wheelDistStart) / this.wheelDistStart > WHEEL_ZOOM_RATIO) {
      // 进入/升级为缩放：锚点取当前双指中点（手指在哪，目标就在哪），
      // 比例与视口基准同步采样，此后中点位移不再算滚动/平移。
      this.wheelSubMode = WHEEL_SUB_ZOOM;
      this.wheelDistStart = dist;
      this.baseScale = this.zoomScale;
      this.pinchAnchorX = midX;
      this.pinchAnchorY = midY;
      this.pinchBaseViewX = this.viewX;
      this.pinchBaseViewY = this.viewY;
      ServiceLocator.log().info(
        `[pan2] 进缩放 dist=${dist.toFixed(0)} 锚=(${midX.toFixed(0)},${midY.toFixed(0)})`,
        'SessionPage');
    }
    if (this.wheelSubMode === WHEEL_SUB_ZOOM) {
      this.applyScale(this.baseScale * dist / this.wheelDistStart);
      this.reanchorView();
      return;
    }
    if (this.zoomScale > 1.001) {
      // 平移视口（跟手）：手指右拖 = 画面右移（内容跟随手指，与 clampViewAxis
      // 的视觉左缘公式对齐），clamp 限制在溢出范围内。不发鼠标报文——纯视口操作。
      const nvx: number = this.clampViewAxis(
        this.viewX + dMidX, this.fitW, this.containerW, this.fitW / 2);
      const nvy: number = this.clampViewAxis(
        this.viewY + dMidY, this.fitH, this.containerH, this.fitH / 2);
      if (nvx !== this.viewX || nvy !== this.viewY) {
        this.viewX = nvx;
        this.viewY = nvy;
        this.syncViewport();
        this.refreshTransform();
        ServiceLocator.log().info(
          `[pan2] 平移 view=(${nvx.toFixed(0)},${nvy.toFixed(0)}) zoom=${this.zoomScale.toFixed(2)}`,
          'SessionPage');
      }
      return;
    }
    // 滚动（未放大时）：中点增量。上滑（dy<0）= 下滚看较晚内容；左滑（dx<0）
    // = 视野右滚（内容跟手指），与手机触屏方向一致（0.4.66 双轴）。
    this.wheelAcc += dMidY;
    this.wheelAccX += dMidX;
    const notches: number = Math.trunc(this.wheelAcc / WHEEL_NOTCH_VP);
    const notchesX: number = Math.trunc(this.wheelAccX / WHEEL_NOTCH_VP);
    if (notches !== 0) {
      this.wheelAcc -= notches * WHEEL_NOTCH_VP;
    }
    if (notchesX !== 0) {
      this.wheelAccX -= notchesX * WHEEL_NOTCH_VP;
    }
    if (notches !== 0 || notchesX !== 0) {
      ServiceLocator.log().info(`[pan2] wheel dx=${notchesX} dy=${notches}`, 'SessionPage');
      this.sendWheelNotches(notchesX, notches);
    }
  }

  /** 双指滚动的唯一出口（坐标无关：滚轮作用于远端光标当前位置的窗口）。 */
  private sendWheelNotches(notchesX: number, notchesY: number): void {
    if (notchesX === 0 && notchesY === 0) {
      return;
    }
    const ctx: SessionContext | null = ServiceLocator.session().context();
    if (ctx === null) {
      return;
    }
    ServiceLocator.session().sendWheelXy(ctx.sessionId, notchesX, notchesY);
  }

  /**
   * 悬浮窗控工具条按钮（0.4.66：图标在上、文字在下）。全是静态样式 + 静态参数
   * （无状态驱动刷新），不踩 0.4.38 的「@Builder 按值传参不刷新」坑——刷新态
   * （winBarOpen）在外层 if/按钮文案里，不进 Builder。
   * 图标为自定义 PNG（线条已重着色 #E6EDF7 透明底），深色/红色底上都清晰。
   */
  @Builder
  winBtn(img: Resource, label: string, danger: boolean, onTap: () => void) {
    Column({ space: 1 }) {
      Image(img)
        .width(13)
        .height(13)
        .objectFit(ImageFit.Contain)
        .draggable(false)
      Text(label)
        .fontSize(9)
        .fontColor('#E6EDF7')
        .maxLines(1)
    }
    .alignItems(HorizontalAlign.Center)
    .padding({ left: 7, right: 7, top: 4, bottom: 4 })
    .backgroundColor(danger ? '#CCD9534F' : '#CC12294A')
    .borderRadius(7)
    .onClick(() => {
      onTap();
    })
  }

  build() {
    Column() {
      // ── 顶栏 ───────────────────────────────────────────────
      Row() {
        Button('返回')
          .fontSize(12)
          .height(30)
          .backgroundColor('#12294A')
          .fontColor('#E6EDF7')
          .onClick(() => {
            // 与左划返回手势同一入口：会话进行中先询问是否结束连接
            this.requestBack();
          })

        StatusPill({
          state: this.sessState,
          phase: this.phase,
          linkType: this.linkType,
          note: ''
        })
          .margin({ left: 8 })

        Blank()

        Text(this.peerId)
          .fontSize(13)
          .fontColor('#8FA3BF')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .padding({ left: 10, right: 10, top: 8, bottom: 8 })

      if (this.errMsg.length > 0) {
        Text(this.errMsg)
          .fontSize(12)
          .fontColor('#D9534F')
          .padding({ left: 10, right: 10, bottom: 6 })
          .width('100%')
      }

      // ── 连接时两步验证面板 ────────────────────────────────
      // 密码已通过对端验证、等动态码（0.4.7）。满 6 位自动提交；
      // 错码不断连接（对端只回 Wrong 2FA Code），黄字提示后原地重输。
      if (this.twoFaVisible) {
        Column() {
          Text('双重身份验证')
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor('#E6EDF7')

          Text('密码已验证，请输入受控电脑绑定的验证器 6 位动态码')
            .fontSize(12)
            .fontColor('#8FA3BF')
            .margin({ top: 4 })
            .width('100%')

          TextInput({ placeholder: '6 位动态验证码', text: this.twoFaCode })
            .fontSize(20)
            .fontColor('#E6EDF7')
            .placeholderColor('#8FA3BF')
            .backgroundColor('#0B1F3A')
            .borderRadius(8)
            .margin({ top: 10 })
            .maxLength(6)
            .width('100%')
            .onChange((v: string) => {
              this.twoFaCode = v;
              if (v.length === 6 && !this.twoFaBusy) {
                this.submit2fa();
              }
            })

          if (this.twoFaWrong) {
            Text('验证码不正确或已过期，请重输（连续错多次可能被对端临时拒绝）')
              .fontSize(12)
              .fontColor('#D9A441')
              .margin({ top: 6 })
              .width('100%')
          }

          Row() {
            Button('取消连接')
              .fontSize(13)
              .height(36)
              .layoutWeight(1)
              .backgroundColor('#12294A')
              .fontColor('#E6EDF7')
              .onClick(() => {
                this.cancel2fa();
              })
            Button('重新提交')
              .fontSize(13)
              .height(36)
              .layoutWeight(1)
              .margin({ left: 8 })
              .backgroundColor('#1B6BFF')
              .fontColor('#FFFFFF')
              .onClick(() => {
                this.submit2fa();
              })
          }
          .width('100%')
          .margin({ top: 10 })
        }
        .width('100%')
        .padding(14)
        .borderRadius(12)
        .backgroundColor('#12294A')
        .margin({ left: 10, right: 10, bottom: 8 })
      }

      // ── 视频面 + 手势 ──────────────────────────────────────
      // 等比适配（letterbox）：XComponent 按远端宽高比缩放到容器内，黑边由
      // Stack 背景色兜住。手势挂在 **XComponent 自身** —— offsetX/Y 就是画面
      // 内坐标，canvasW/H 用 XComponent 实际尺寸，坐标换算天然对齐。
      Stack() {
        XComponent({
          id: 'remoteSurface',
          type: XComponentType.SURFACE,
          controller: this.controller
        })
          .width(this.fitW > 0 ? `${this.fitW}vp` : '100%')
          .height(this.fitH > 0 ? `${this.fitH}vp` : '100%')
          .scale({ x: this.uiScaleX, y: this.uiScaleY })
          // 视口平移（双指缩放锚定产生 + ROI 补偿变换输出）。translate 不受
          // scale 缩放，缩回 1 倍时 clampViewAxis 归零 → 回到原始 letterbox 居中。
          .translate({ x: this.uiViewX, y: this.uiViewY })
          .onLoad(() => {
            this.onSurfaceReady();
          })
          .onAreaChange((_old: Area, newValue: Area) => {
            // 画布尺寸是坐标换算的分母，必须在尺寸变化时同步，否则点击位置会漂
            this.canvasW = lengthToNumber(newValue.width);
            this.canvasH = lengthToNumber(newValue.height);
            // ROI：画布几何进了视口/补偿公式，尺寸变了要重算（内部有去重）
            this.syncViewport();
            this.refreshTransform();
            // 0.4.17 诊断：canvasWH=0 会让所有点击静默映射到远端 (0,0)
            ServiceLocator.log().info(
              `[canvas] WH=(${this.canvasW.toFixed(0)},${this.canvasH.toFixed(0)})`,
              'SessionPage');
          })
          .onTouch((event: TouchEvent) => {
            // 「按住不动 → 拖选」武装判定 + 双指让位（见 handleCanvasTouch 注释）
            this.handleCanvasTouch(event);
          })
          .gesture(
            GestureGroup(GestureMode.Exclusive,
              TapGesture({ count: 2 })
                .onAction((event: GestureEvent) => {
                  if (this.magnifierOn) {
                    return;
                  }
                  // 0.4.66：触控板模式双击落在虚拟指针当前位置
                  if (this.touchpadMode) {
                    this.doubleClickAtRemote();
                    return;
                  }
                  this.doubleClickAt(this.fingerX(event), this.fingerY(event));
                }),
              TapGesture({ count: 1 })
                .onAction((event: GestureEvent) => {
                  if (this.magnifierOn) {
                    return;
                  }
                  // 0.4.42：长按右键已在 onTouch Up 发过，压制这里随行的左键
                  // （同一抬手 onTouch 与 Tap 都会收到）
                  if (this.suppressNextTap) {
                    this.suppressNextTap = false;
                    return;
                  }
                  // 滚动锁（0.4.96）：期间任何轻点 = 退出滚动（再发一次中键单击），
                  // 绝不发左键——左键点击会点到滚动图标位置附近的目标上
                  if (this.autoScrollOn) {
                    this.exitAutoScroll(true);
                    return;
                  }
                  // 纯点击：不拉起手机键盘（键盘走工具栏开关按钮）
                  // 右键模式（0.4.41）：开 = 这次轻点发右键，发完自动复位（单次生效）
                  // 0.4.66：触控板模式点击落在虚拟指针当前位置（可逼近小目标再点）
                  if (this.touchpadMode) {
                    this.clickAtRemote(this.tpRemoteX, this.tpRemoteY, this.mouseRightMode);
                  } else {
                    this.clickAt(this.fingerX(event), this.fingerY(event), this.mouseRightMode);
                  }
                  if (this.mouseRightMode) {
                    this.mouseRightMode = false;
                  }
                }),
              PanGesture({ direction: PanDirection.All })
                .onActionStart((event: GestureEvent) => {
                  if (this.magnifierOn) {
                    return;
                  }
                  // 双指按下 = 触控板模式：光标先就位（滚轮作用于光标下的窗口），
                  // 之后按"间距变化 vs 平移"仲裁为滚动或捏合缩放。
                  // 脏双指防御（0.4.19）：length≥2 但元素 undefined 的事件不进
                  // 触控板模式，也不当单指拖动（手指数与 panHolding 语义已乱），
                  // 直接忽略等 update/end 收尾。
                  const f: FingerInfo[] = event.fingerList;
                  // 滚动锁（0.4.98）：期间忽略双指——双指滚轮报文会与 sticky
                  // 自动滚动叠加出怪状态，双指缩放也会打断滚动操作
                  if (this.autoScrollOn && f.length >= 2) {
                    return;
                  }
                  if (f.length >= 2 && f[0] !== undefined && f[1] !== undefined) {
                    this.panWheelMode = true;
                    this.wheelSubMode = WHEEL_SUB_UNDECIDED;
                    this.wheelAcc = 0;
                    this.wheelAccX = 0;
                    ServiceLocator.log().info('[pan2] start（触控板/缩放模式）', 'SessionPage');
                    const dx: number = f[0].localX - f[1].localX;
                    const dy: number = f[0].localY - f[1].localY;
                    this.wheelDistStart = Math.sqrt(dx * dx + dy * dy);
                    this.lastMidX = (f[0].localX + f[1].localX) / 2;
                    this.lastMidY = (f[0].localY + f[1].localY) / 2;
                    this.baseScale = this.zoomScale;
                    this.panX = this.fingerX(event);
                    this.panY = this.fingerY(event);
                    this.sendMouseAt(this.panX, this.panY, MASK_NONE);
                    return;
                  }
                  if (f.length >= 2) {
                    return;
                  }
                  this.panWheelMode = false;
                  this.cancelHoldTimer();
                  this.panX = this.fingerX(event);
                  this.panY = this.fingerY(event);
                  // 0.4.23：放大态（zoom>1.001）单指拖 = **平移视口**，无例外。
                  // 0.4.22 的 !panHolding 条件被 dragMode 立即武装堵死（真机实锤
                  // 18:38 [pan] start holding=true + zoom=2.39 view 全程不变）。
                  // 武装在 onTouch 已不启动；此处再清一次兜底——武装态从未发过
                  // MASK_LEFT（按下报文在本分支后面的 start 常规路径才发），直接
                  // 复位无残留按下态，Up/Cancel 的补发逻辑也不会误触发。
                  if (this.zoomScale > 1.001) {
                    if (this.panHolding) {
                      this.panHolding = false;
                    }
                    this.panning = true;
                    this.panStartX = this.panX;
                    this.panStartY = this.panY;
                    this.viewStartX = this.viewX;
                    this.viewStartY = this.viewY;
                    ServiceLocator.log().info(
                      `[pan] 平移模式起 zoom=${this.zoomScale.toFixed(2)} base=(${this.viewX.toFixed(0)},${this.viewY.toFixed(0)})`,
                      'SessionPage');
                    return;
                  }
                  // 0.4.66 触控板模式（zoom≈1）：单指拖动 = 相对移动虚拟指针。
                  // 基线在 Down 已就位（前 5vp 识别死区指针不动 = 天然精度余量），
                  // 这里只置态；拖选语义（panHolding）由长按定时器武装，update 照带。
                  // 0.4.98 滚动锁：与触控板共用同一移动分支（增量驱动指针，
                  // gain 1.0 全速），不再要求先开触控板模式
                  if (this.touchpadMode || this.autoScrollOn) {
                    this.tpMoving = true;
                    this.tpLastX = this.panX;
                    this.tpLastY = this.panY;
                    this.panTookOver = true;
                    ServiceLocator.log().info(
                      `[tp] start p=(${this.panX.toFixed(0)},${this.panY.toFixed(0)}) holding=${this.panHolding}`,
                      'SessionPage');
                    return;
                  }
                  ServiceLocator.log().info(
                    `[pan] start p=(${this.fingerX(event).toFixed(0)},${this.fingerY(event).toFixed(0)}) holding=${this.panHolding}`,
                    'SessionPage');
                  // 0.4.42：Pan 接管（拖选开始）→ 抬手不再触发长按右键
                  this.panTookOver = true;
                  // 单指：武装判定已在 onTouch 完成（dragMode 按下即武装 /
                  // 按住不动 HOLD_DRAG_MS 定时器武装 / 滑动取消）。Pan 在这里
                  // 只**读** panHolding 决定带不带左键——不能写 panHolding，
                  // 否则会把定时器已武装的态覆写掉（按住 400ms 后拖 = 拖选）。
                  this.panX = this.fingerX(event);
                  this.panY = this.fingerY(event);
                  // ⚠️ DOWN/UP 不带定位语义（clickAt 注释 2026-09-26 探针实证：在
                  // "当前光标位置"按下）——这里若直接发 MASK_LEFT，左键按在**旧光标
                  // 位置**而非手指位置：光标停在别处时拖滚动条/拖滑块全部按错地方
                  // （拖选文字碰巧能用是因为光标常已在文字区附近）。先 MASK_NONE
                  // 就位（兼清残留按下态），再按武装态补 MASK_LEFT——与双指分支、
                  // clickAt 的"先就位"语义对齐（0.4.13 拖滑块不灵的真机反馈修复）。
                  this.sendMouseAt(this.panX, this.panY, MASK_NONE);
                  if (this.panHolding) {
                    this.sendMouseAt(this.panX, this.panY, MASK_LEFT);
                  }
                })
                .onActionUpdate((event: GestureEvent) => {
                  // 0.4.81：拖选/平移进行中第二指落下 → 升级为双指滚动/缩放
                  //（左键抬起已由 onTouch 多指 Down 分支完成）
                  this.upgradeToTwoFinger(event);
                  if (this.panWheelMode) {
                    this.handleTwoFingerUpdate(event);
                    return;
                  }
                  if (this.panning) {
                    // 单指平移：视口 = 起点 + 手指位移（绝对基线式，丢帧无漂移），
                    // clampViewAxis 限制在溢出范围内（防黑边）。不发任何鼠标报文。
                    const curX: number = this.fingerX(event);
                    const curY: number = this.fingerY(event);
                    const nvx: number = this.clampViewAxis(
                      this.viewStartX + curX - this.panStartX,
                      this.fitW, this.containerW, this.fitW / 2);
                    const nvy: number = this.clampViewAxis(
                      this.viewStartY + curY - this.panStartY,
                      this.fitH, this.containerH, this.fitH / 2);
                    if (nvx !== this.viewX || nvy !== this.viewY) {
                      this.viewX = nvx;
                      this.viewY = nvy;
                      this.syncViewport();
                      this.refreshTransform();
                    }
                    return;
                  }
                  // 竞态守卫（0.4.19 实证崩溃 15:40:01）：单指 Pan 进行中第二指
                  // 落下/抬起瞬间，update 可能带脏 fingerList（length>0 但元素
                  // undefined）或双指列表——第二指按下时 onTouch 已发 MASK_NONE
                  // 释放左键，此处再发包只会注入错误按下态。非纯单指 update
                  // 一律忽略，等 onActionEnd 收尾。
                  // 0.4.66 触控板模式：相对位移驱动虚拟指针（非纯单指 update
                  // 一律忽略，与下方守卫同一口径）
                  if (this.tpMoving) {
                    if (event.fingerList.length !== 1) {
                      return;
                    }
                    const curX: number = this.fingerX(event);
                    const curY: number = this.fingerY(event);
                    const dxF: number = curX - this.tpLastX;
                    const dyF: number = curY - this.tpLastY;
                    this.tpLastX = curX;
                    this.tpLastY = curY;
                    this.panX = curX;
                    this.panY = curY;
                    this.loupeX = curX;
                    this.loupeY = curY;
                    // 0.4.67：拖动已实际开始（偏离定位基准）→ 收圈，只留起点定位阶段
                    if (this.loupeOn && this.loupeShouldHide(curX, curY)) {
                      this.stopLoupe();
                    }
                    if (dxF !== 0 || dyF !== 0) {
                      this.tpMoveRemote(dxF, dyF);
                    }
                    return;
                  }
                  if (event.fingerList.length !== 1) {
                    return;
                  }
                  // localX/Y 是组件内绝对位置（拖动=移动鼠标），offsetX/Y 是增量不可用
                  this.panX = this.fingerX(event);
                  this.panY = this.fingerY(event);
                  // 放大镜锚点跟随手指（直接映射拖选，0.4.66；0.4.67 拖动开始即收圈）
                  if (this.loupeOn || this.loupeDelayId >= 0) {
                    this.loupeX = this.panX;
                    this.loupeY = this.panY;
                    // 0.4.67：偏离定位基准超阈值 = 拖选已开始 → 收圈
                    //（顺带取消未触发的延迟开圈：快速拖动永不闪圈）
                    if (this.loupeShouldHide(this.panX, this.panY)) {
                      this.stopLoupe();
                    }
                  }
                  // 武装与否由 onTouch 定时器在 Pan 之前定死，update 只按当前态发包：
                  // 拖选态持续带"左键已按下"语义（translate 对已按下的重复按下发
                  // 纯移动报文，桌面端注入的按下状态保持 → 拖选连续有效）；
                  // 未拖选：纯移动（光标就位）
                  if (this.panHolding && this.edgeSnapRx >= 0) {
                    // 0.4.82 右缘吸附：滚动条拖动，X 锁死只走垂直
                    const sctx: SessionContext | null = ServiceLocator.session().context();
                    if (sctx !== null && this.canvasH > 0) {
                      const ry0: number = sctx.toRemoteY(
                        this.visualToContentY(this.panY), this.canvasH);
                      ServiceLocator.session().sendMouse(
                        sctx.sessionId, MASK_LEFT, this.edgeSnapRx, ry0, 0);
                    }
                  } else {
                    this.sendMouseAt(this.panX, this.panY,
                      this.panHolding ? MASK_LEFT : MASK_NONE);
                  }
                })
                .onActionEnd((_event: GestureEvent) => {
                  if (this.panWheelMode) {
                    this.panWheelMode = false;
                    this.wheelSubMode = WHEEL_SUB_UNDECIDED;
                    this.baseScale = this.zoomScale;
                    ServiceLocator.log().info(`[pan2] end zoom=${this.zoomScale.toFixed(2)}`, 'SessionPage');
                    return;
                  }
                  if (this.panning) {
                    this.panning = false;
                    ServiceLocator.log().info(
                      `[pan] 平移结束 view=(${this.viewX.toFixed(0)},${this.viewY.toFixed(0)})`,
                      'SessionPage');
                    return;
                  }
                  // 0.4.66 触控板模式收尾：拖选态释放左键（虚拟指针位置）。
                  // force=true：拖选结束的释放绝不能被去重/节流吞掉。
                  if (this.tpMoving) {
                    this.tpMoving = false;
                    if (this.panHolding) {
                      this.sendMouseRemote(MASK_NONE, true);
                    }
                    this.panHolding = false;
                    ServiceLocator.log().info('[tp] end', 'SessionPage');
                    return;
                  }
                  ServiceLocator.log().info(
                    `[pan] end p=(${this.panX.toFixed(0)},${this.panY.toFixed(0)}) holding=${this.panHolding}`,
                    'SessionPage');
                  if (this.panHolding) {
                    // 抬起左键，结束拖选（位置用最后已知点，end 事件可能不带 fingerList）
                    this.sendMouseAt(this.panX, this.panY, MASK_NONE);
                  }
                  this.panHolding = false;
                  this.edgeSnapRx = -1;
                })
            )
          )

        // 黑屏的唯一**真实**原因说明。只在画面子系统尚未实现时出现（M4-D 未落地），
        // 因此不存在"挡住手势"的问题 —— 此时本来就没有画面可点。
        if (this.videoNotice.length > 0) {
          Text(this.videoNotice)
            .fontSize(13)
            .fontColor('#8FA3BF')
            .textAlign(TextAlign.Center)
            .padding({ left: 24, right: 24 })
        }

        // ── 悬浮窗控工具条（0.4.66）─────────────────────────
        // 手机屏上最大化/最小化/关闭/滚动条这类小目标点不中：工具条把窗口
        // 控制映射为远端组合键（Win+Up/Down/Left/Right、F11、Alt+F4）。
        // 覆盖层 Stack 与内层 Column 都设 HitTestMode.None：层自身不参与
        // 命中测试（不挡视频区手势），子按钮照常可点。
        if (this.sessState === SessionState.CONNECTED) {
          Stack({ alignContent: Alignment.TopEnd }) {
            // 0.4.87：按钮排与收起开关并排**单行**——旧两行布局（开关在上、
            // 按钮排在下）的第二行天然压进视频区，远端 F11 全屏后内容顶到
            // 视频区顶部时按钮正好盖在内容上（真机反馈「全屏时按钮下来了」）。
            // 单行只占 ~32vp 顶边高度，全屏时也只压最上一条。
            Row({ space: 4 }) {
              if (this.winBarOpen) {
                this.winBtn($r('app.media.ic_win_min'), '最小化', false, (): void => {
                  this.winAction('min');
                })
                this.winBtn($r('app.media.ic_win_max'), '最大化', false, (): void => {
                  this.winAction('max');
                })
                this.winBtn($r('app.media.ic_win_left'), '贴左', false, (): void => {
                  this.winAction('left');
                })
                this.winBtn($r('app.media.ic_win_right'), '贴右', false, (): void => {
                  this.winAction('right');
                })
                this.winBtn($r('app.media.ic_win_full'), '全屏', false, (): void => {
                  this.winAction('fullscreen');
                })
                this.winBtn($r('app.media.ic_win_close'), '关闭', true, (): void => {
                  this.winAction('close');
                })
              }
              Button(this.winBarOpen ? '收起窗控 ▲' : '窗控 ▼')
                .fontSize(10)
                .height(24)
                .padding({ left: 8, right: 8 })
                .backgroundColor('#CC0D1E38')
                .fontColor('#8FA3BF')
                .borderRadius(8)
                .onClick(() => {
                  this.winBarOpen = !this.winBarOpen;
                })
            }
            .width('100%')
            .justifyContent(FlexAlign.End)
            .hitTestBehavior(HitTestMode.None)
            .padding({ left: 8, top: 8, right: 8 })
          }
          .width('100%')
          .height('100%')
          .hitTestBehavior(HitTestMode.None)
        }

        // ── 拖选放大镜（0.4.66）+ 放大镜查看工具（0.4.76）───────────────
        // 两者共用截帧循环/整面取景渲染，互斥激活。蓝线（插入光标）只在
        // 拖选放大镜显示——查看工具定位的是「手指下的内容」，没有光标语义。
        // 显示层自身不参与命中测试，不挡视频手势。
        if ((this.loupeOn || this.magnifierOn)
          && (this.loupePm !== null || this.loupeFullPm !== null)) {
          Stack({ alignContent: Alignment.Center }) {
            if (this.loupePm !== null) {
              Image(this.loupePm)
                .width(this.loupeW())
                .height(this.loupeH())
                .objectFit(ImageFit.Fill)
                // 0.4.80 起统一最近邻（None）：两种模式折叠态上采样都远超 2 倍
                // （拖选源 130px 在 buffer 仅 ~73px，显示 ~465 物理px ≈ 6 倍），
                // High 双线性发虚，最近邻块状硬边观感更锐，读文字场景锯齿可接受
                .interpolation(ImageInterpolation.None)
                .draggable(false)
            } else {
              // 整面降级：全画面图按倍率铺开，容器 clip 只露目标区域。
              // 0.4.75：Image 用 position 直接钉左上角（-x0,-y0），Rx/Ry 处
              // 像素精确落在圈左/上边缘，蓝线（容器正中）= 截帧区域中心
              Image(this.loupeFullPm)
                .width(this.loupeFullW())
                .height(this.loupeFullH())
                .objectFit(ImageFit.Fill)
                .interpolation(ImageInterpolation.None)
                .position({ x: this.loupeFullPosX(), y: this.loupeFullPosY() })
                .draggable(false)
            }
            if (!this.magnifierOn) {
              Column()
                .width(2)
                .height(this.loupeH() * 0.62)
                .backgroundColor('#1B6BFF')
                .borderRadius(1)
            }
          }
          .width(this.loupeW())
          .height(this.loupeH())
          // 0.4.67：圈放大后（~256×179vp）药丸形（radius=H/2）会裁掉两端文字，
          // 改圆角矩形，文本行完整可读
          .borderRadius(20)
          .clip(true)
          .borderWidth(2)
          .borderColor('#1B6BFF')
          .position({
            x: Math.max(4, this.loupeAnchorX() - this.loupeW() / 2),
            y: Math.max(4, this.loupeAnchorY() - this.loupeH() - 16)
          })
          .hitTestBehavior(HitTestMode.None)
        }

        // ── 虚拟指针（0.4.88）────────────────────────────────────────
        // 触控板模式可见指针：位置=tpRemoteX/Y 逆映射（vmVisX/Y，与实际发送
        // 的绝对坐标严格一致），渲染用**画布坐标裸值**（0.4.93 双色探针真机
        // 定案：橙点准 = 裸值即正确，黑边 offset 论是 0.4.89 误诊，已删除）。
        // 滑动逼近（glide）→ 停住长按 → 按在指针处 → 拖动（0.4.95）。
        // 橙圈+蓝心：白背景上白圈不可见、蓝圈融进视频，此组合深浅背景都高对比。
        if ((this.touchpadMode || this.autoScrollOn) && this.tpInitDone
          && this.vmVisX() >= 0 && this.vmVisY() >= 0) {
          if (this.autoScrollOn) {
            // 滚动锁激活（0.4.99）：指针 = 半透明圆底 + 白色上下箭头图标，
            // 与 Windows 远端滚动图标呼应——触点形态直接提示「这是滚动锚点」
            Column() {
              Image($r('app.media.ic_scroll'))
                .width(22)
                .height(22)
                .objectFit(ImageFit.Contain)
            }
            .width(30)
            .height(30)
            .borderRadius(15)
            .backgroundColor('#59202020')
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
            .position({
              x: Math.min(Math.max(this.vmVisX() - 14, 4),
                Math.max(4, this.containerW - 34)),
              y: Math.min(Math.max(this.vmVisY() - 14, 4),
                Math.max(4, this.containerH - 34))
            })
            .hitTestBehavior(HitTestMode.None)
          } else {
            Column() {
              Column()
                .width(8)
                .height(8)
                .borderRadius(4)
                .backgroundColor('#FF1B6BFF')
            }
            .width(20)
            .height(20)
            .borderRadius(10)
            .borderWidth(2.5)
            .borderColor('#E6FF7A00')
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
            .position({
              x: Math.min(Math.max(this.vmVisX() - 9, 4),
                Math.max(4, this.containerW - 22)),
              y: Math.min(Math.max(this.vmVisY() - 9, 4),
                Math.max(4, this.containerH - 22))
            })
            .hitTestBehavior(HitTestMode.None)
          }
        }
      }
      .width('100%')
      .layoutWeight(1)
      .backgroundColor('#000000')
      .onAreaChange((_old: Area, newValue: Area) => {
        // 容器尺寸变化 → 重算等比适配的 XComponent 尺寸
        this.relayoutCanvas(lengthToNumber(newValue.width), lengthToNumber(newValue.height));
      })
      // 双指捏合缩放并入 XComponent 的 PanGesture（见 panWheelMode 注释）——
      // 若缩放挂容器、双指滚动挂画布，两个识别器竞争会让捏合永远输给先动的手指。

      // ── 键盘面板 ───────────────────────────────────────────
      if (this.keyboardOpen) {
        Row() {
          TextInput({ placeholder: '输入直接键入远端（拼音上屏后发送）', text: this.keyboardText })
            .id('remoteKbInput')
            .layoutWeight(1)
            .fontSize(14)
            .fontColor('#E6EDF7')
            .placeholderColor('#8FA3BF')
            .backgroundColor('#12294A')
            .borderRadius(8)
            .onChange((v: string) => {
              this.keyboardText = v;
            })
            .onWillChange((v: EditableTextChangeValue): boolean => {
              // 实时转发：拼音组合态（previewText 存在）不上屏，等 IME 提交后再发增量。
              if (!this.isProgrammaticInputClear) {
                const composing: boolean = v.previewText !== undefined
                  && v.previewText !== null
                  && v.previewText.value.length > 0;
                if (!composing) {
                  this.forwardDelta(v.content);
                }
              }
              return true;
            })
          Button('⌫')
            .fontSize(14)
            .height(36)
            .margin({ left: 8 })
            .backgroundColor('#12294A')
            .fontColor('#E6EDF7')
            .onClick(() => {
              // 独立退格：不依赖输入条内容。输入条在换行/清空/面板重开后
              // 基线复位，与远端内容不再对齐，彼时 IME 的 ⌫ 只能删空条，
              // forwardDelta 永远不会发退格 → 远端上一轮键入的文字成孤岛
              // 删不掉（2026-10-07 用户实测）。此按钮直发远端退格，兜住该场景。
              this.sendControlClick('backspace');
            })
          Button('换行')
            .fontSize(12)
            .height(36)
            .margin({ left: 8 })
            .backgroundColor('#1B6BFF')
            .onClick(() => {
              this.sendEnterKey();
            })
        }
        .width('100%')
        .padding({ left: 10, right: 10, top: 6 })
      }

      // ── 快捷键面板（FR-03-11）──────────────────────────────
      // SHORTCUTS 表统一驱动，唯一入口（控制条不再单设常显快捷行，避免重复）。
      if (this.shortcutOpen) {
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(SHORTCUTS, (def: ShortcutDef, index: number) => {
            Button(def.name)
              .fontSize(11)
              .height(28)
              .padding({ left: 10, right: 10 })
              .backgroundColor('#12294A')
              .fontColor('#E6EDF7')
              .margin({ right: 6, bottom: 6 })
              .onClick(() => {
                this.sendCombo(index);
              })
          }, (def: ShortcutDef) => def.name)
        }
        .width('100%')
        .padding({ left: 10, right: 10, top: 6 })
      }

      // ── 剪贴板面板 ─────────────────────────────────────────
      if (this.clipboardOpen) {
        Column() {
          Row() {
            /*
             * 读本机剪贴板只能走安全控件：READ_PASTEBOARD 是受限权限，
             * 三方应用申请不到，用户点击 PasteButton 才有一性次授权。
             */
            SecurityPasteButton({ label: '读取本机剪贴板', onText: (t: string): void => {
              this.clipText = t;
            } })
              .layoutWeight(1)
            Button('发送到远端')
              .fontSize(12)
              .height(36)
              .margin({ left: 8 })
              .backgroundColor('#1B6BFF')
              .onClick(() => {
                this.sendLocalClipboard();
              })
          }
          .width('100%')

          Text(this.clipText.length > 0 ? this.clipText : '尚未读取剪贴板')
            .fontSize(12)
            .fontColor('#8FA3BF')
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .margin({ top: 6 })
            .width('100%')
        }
        .width('100%')
        .padding({ left: 10, right: 10, top: 6, bottom: 6 })
      }

      ControlBar({
        qualityIndex: this.qualityIndex,
        qualityNames: QUALITY_NAMES,
        displayIndex: this.displayIndex,
        displayCount: this.displayCount,
        fullscreen: this.fullscreen,
        keyboardOpen: this.keyboardOpen,
        shortcutOpen: this.shortcutOpen,
        dragMode: this.dragMode,
        mouseRight: this.mouseRightMode,
        touchpadMode: this.touchpadMode,
        magnifierMode: this.magnifierOn,
        audioOn: this.audioOn,
        audioVolume: this.audioVolume,
        micOn: this.micOn,
        bottomInset: this.navInsetVp,
        onDisconnect: (): void => {
          this.disconnect();
        },
        onToggleAudio: (): void => {
          void this.toggleAudio();
        },
        onAudioVolume: (v: number): void => {
          this.audioVolume = v;
          void ServiceLocator.session().setAudioVolume(v / 100);
        },
        onToggleMic: (): void => {
          void this.toggleMic();
        },
        onToggleMouseRight: (): void => {
          this.toggleMouseRight();
        },
        onToggleTouchpad: (): void => {
          this.toggleTouchpad();
        },
        onToggleMagnifier: (): void => {
          this.toggleMagnifier();
        },
        autoScrollOn: this.autoScrollOn,
        onToggleAutoScroll: (): void => {
          this.toggleAutoScroll();
        },
        onQuality: (index: number): void => {
          this.switchQuality(index);
        },
        onToggleFullscreen: (): void => {
          this.toggleFullscreen();
        },
        onToggleKeyboard: (): void => {
          this.keyboardOpen = !this.keyboardOpen;
          this.resetKeyboardBaseline();
          if (this.keyboardOpen) {
            this.focusKbInput();
          }
        },
        onToggleShortcuts: (): void => {
          this.shortcutOpen = !this.shortcutOpen;
        },
        onToggleDrag: (): void => {
          // 关闭拖动模式时若左键还处于"按下"状态，补一条释放，防残留
          if (this.dragMode) {
            this.sendMouseAt(this.panX, this.panY, MASK_NONE);
          }
          this.dragMode = !this.dragMode;
        },
        onSwitchDisplay: (): void => {
          this.switchDisplay();
        },
        onClipboard: (): void => {
          this.clipboardOpen = !this.clipboardOpen;
        }
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#0B1F3A')
  }
}

/** 画质档位 → 下拉框下标（枚举不能直接当下标用，避免 string→enum 的强转） */
function qualityToIndex(q: QualityLevel): number {
  for (let i = 0; i < QUALITY_ORDER.length; i++) {
    if (QUALITY_ORDER[i] === q) {
      return i;
    }
  }
  return 1;
}
