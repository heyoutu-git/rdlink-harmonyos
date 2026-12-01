/**
 * 连接状态徽标（会话页 / 首页共用）。
 *
 * 为什么把「状态」做成独立组件而不是在页面里写一串 Text：
 *   · 状态色与文案的映射是**业务口径**（直连=成功色、中继=主色、重连=警告色），
 *     散落在各页面必然出现"同一个状态两种颜色"，排查时无法判断哪个是对的；
 *   · 映射规则集中后，将来加状态（如"带宽受限"）只改一处。
 *
 * 只吃基础类型与枚举，不持有任何服务引用 —— 保持为纯展示组件，
 * 便于在无真机的情况下被预览器直接渲染（不触发 ServiceLocator 装配）。
 */

import { ConnectPhase, LinkType, SessionState } from '../model/Enums';

@Component
export struct StatusPill {
  @Prop state: SessionState = SessionState.IDLE;
  @Prop phase: ConnectPhase = ConnectPhase.RESOLVING;
  @Prop linkType: LinkType = LinkType.UNKNOWN;
  /** 附加说明（如失败原因）；非空时优先展示为错误态 */
  @Prop note: string = '';

  private tone(): string {
    if (this.note.length > 0) {
      return '#D9534F';
    }
    if (this.state === SessionState.CONNECTED) {
      // 直连与中继要能一眼分开：前者意味着不经第三方，后者意味着流量过中继
      return this.linkType === LinkType.RELAY ? '#1B6BFF' : '#2BA471';
    }
    if (this.state === SessionState.CONNECTING
      || this.state === SessionState.AUTHENTICATING
      || this.state === SessionState.RECONNECTING) {
      return '#E8A33D';
    }
    return '#8FA3BF';
  }

  private label(): string {
    if (this.note.length > 0) {
      return this.note;
    }
    switch (this.state) {
      case SessionState.CONNECTING:
        return this.phaseText();
      case SessionState.AUTHENTICATING:
        return '认证中';
      case SessionState.RECONNECTING:
        return '重连中';
      case SessionState.CONNECTED:
        if (this.linkType === LinkType.RELAY) {
          return '中继';
        }
        if (this.linkType === LinkType.DIRECT) {
          return '直连';
        }
        return '已连接';
      case SessionState.CLOSED:
        return '已断开';
      default:
        return '未连接';
    }
  }

  private phaseText(): string {
    switch (this.phase) {
      case ConnectPhase.RESOLVING:
        return '解析中';
      case ConnectPhase.PUNCHING:
        return '打洞中';
      case ConnectPhase.RELAYING:
        return '中转中';
      case ConnectPhase.AUTH:
        return '认证中';
      case ConnectPhase.STREAMING:
        return '建流中';
      default:
        return '连接中';
    }
  }

  build() {
    Row() {
      Row() {
        Blank()
      }
      .width(8)
      .height(8)
      .borderRadius(4)
      .backgroundColor(this.tone())

      Text(this.label())
        .fontSize(12)
        .fontColor(this.tone())
        .margin({ left: 6 })
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .padding({ left: 10, right: 10, top: 4, bottom: 4 })
    .borderRadius(10)
    .backgroundColor('#12294A')
    .constraintSize({ maxWidth: 220 })
  }
}

/**
 * 具名再导出。
 *
 * ArkUI 组件以 `export struct` 声明；这里补一条具名导出，
 * 便于 scripts/check-imports.js 做符号存在性校验（该脚本只识别
 * class/interface/enum/function/const/type，识别不了 `export struct`），
 * 同时也让本目录将来打成 HAR 时能被桶文件统一 re-export。
 */
