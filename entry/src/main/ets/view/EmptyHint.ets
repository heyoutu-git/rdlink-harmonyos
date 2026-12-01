/**
 * 空状态提示（图标 + 文案 + 可选操作）。
 *
 * 为什么要有统一的空状态组件：
 *   列表"查不到数据"有三种截然不同的含义 —— 真的没有数据、查询条件太窄、
 *   服务还没准备好。若每处都临时写一句"暂无数据"，用户无法据此行动，
 *   排障时也会误判成"功能坏了"。因此统一要求：给出**原因** + **下一步动作**。
 *
 * 图标用 Unicode 符号而非图片资源：
 *   · 不引入 HDS/自定义图标库，避免真机缺 HSP 崩溃（约束 5）；
 *   · 省掉多分辨率切图，深色主题下由 fontColor 直接控制。
 */

@Component
export struct EmptyHint {
  /** 图标字符（如 '📇'）；传空串则不显示图标 */
  @Prop icon: string = '🔍';
  @Prop title: string = '暂无数据';
  @Prop message: string = '';
  /** 操作按钮文案；非空才渲染按钮 */
  @Prop actionText: string = '';
  onAction: () => void = (): void => {
    // 默认空实现：未传回调时点击无副作用，避免页面侧写判空分支
  };

  build() {
    Column() {
      if (this.icon.length > 0) {
        Text(this.icon)
          .fontSize(40)
          .margin({ bottom: 12 })
          .opacity(0.75)
      }

      Text(this.title)
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor('#E6EDF7')

      if (this.message.length > 0) {
        Text(this.message)
          .fontSize(12)
          .fontColor('#8FA3BF')
          .margin({ top: 8 })
          .textAlign(TextAlign.Center)
          .padding({ left: 24, right: 24 })
      }

      if (this.actionText.length > 0) {
        Button(this.actionText)
          .margin({ top: 16 })
          .fontSize(13)
          .backgroundColor('#1B6BFF')
          .onClick(() => {
            this.onAction();
          })
      }
    }
    .width('100%')
    .padding({ top: 36, bottom: 36 })
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
  }
}
