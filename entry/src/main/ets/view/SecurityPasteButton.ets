/**
 * 剪贴板**读取**安全控件。
 *
 * ════════════════════════════════════════════════════════════════
 *  为什么读剪贴板必须用 PasteButton（HarmonyOS NEXT 硬约束）
 *  ────────────────────────────────────────────────────────────
 *  · `ohos.permission.READ_PASTEBOARD` 属**受限权限**，三方应用申请不到
 *    （module.json5 里我们也刻意不声明，见该文件注释）。
 *  · 系统提供的替代方案就是"安全控件"：PasteButton 由系统绘制，
 *    用户点击即视为**一次性授权**，应用在回调内才有权限读到内容。
 *  · 绕过安全控件直接读取，轻则拿到空数据，重则在应用市场上架审核被拒。
 *
 *  为什么不写 `pasteboard.getSystemPasteboard().getData()`：
 *    该路径依赖权限而非用户授权，属于"看起来能跑、实际上线必失败"的写法。
 *    本组件改用 API 12 起的 UnifiedData 读取通道，且**只在 PasteButton
 *    回调判定为授权成功后**才发起读取 —— 授权边界与读取动作严格绑定。
 *
 *  「写」剪贴板不需要任何权限（pasteboard.setData），故不封装在此，
 *  各页面直接走 ISystemService.writeClipboard()。
 * ════════════════════════════════════════════════════════════════
 */

import { promptAction } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
import { unifiedDataChannel } from '@kit.ArkData';

/** 统一数据里"纯文本"记录的 type 值（uniformTypeDescriptor.UniformDataType.PLAIN_TEXT） */
const PLAIN_TEXT_TYPE: string = 'general.plain-text';

/**
 * 在 PasteButton 授权窗口内读取纯文本。
 *
 * 只取纯文本：远程桌面场景要传的是字符串口令/命令，
 * 拉取图片、HTML 等富数据既用不上，也会无谓扩大数据接触面。
 */
async function readPlainText(): Promise<string> {
  const board: pasteboard.SystemPasteboard = pasteboard.getSystemPasteboard();
  const data: unifiedDataChannel.UnifiedData = await board.getUnifiedData();
  const records: unifiedDataChannel.UnifiedRecord[] = data.getRecords();
  for (let i = 0; i < records.length; i++) {
    if (records[i].getType() === PLAIN_TEXT_TYPE) {
      const plain: unifiedDataChannel.PlainText = records[i] as unifiedDataChannel.PlainText;
      return plain.textContent;
    }
  }
  return '';
}

@Component
export struct SecurityPasteButton {
  /** 按钮文案 */
  @Prop label: string = '粘贴';
  /** 读到文本后的回调；空串表示剪贴板里没有纯文本 */
  onText: (text: string) => void = (): void => {
    // 默认空实现，页面未接回调时不产生副作用
  };
  @State private busy: boolean = false;

  private async doPaste(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    try {
      const text: string = await readPlainText();
      if (text.length === 0) {
        promptAction.showToast({ message: '剪贴板中没有文本内容', duration: 2000 });
        return;
      }
      this.onText(text);
    } catch (e) {
      // 授权窗口过期 / 系统服务异常都要有反馈，静默失败会让用户反复点击
      const msg: string = e instanceof Error ? e.message : '读取剪贴板失败';
      promptAction.showToast({ message: msg, duration: 2000 });
    } finally {
      this.busy = false;
    }
  }

  build() {
    PasteButton()
      .width('100%')
      .height(36)
      .fontSize(13)
      .fontColor('#E6EDF7')
      .backgroundColor('#1B6BFF')
      .borderRadius(8)
      .onClick((_event: ClickEvent, result: PasteButtonOnClickResult) => {
        if (result === PasteButtonOnClickResult.SUCCESS) {
          // 仅在"用户点击并授权成功"这一次回调内读取
          this.doPaste();
        } else {
          promptAction.showToast({ message: '未获得剪贴板授权', duration: 2000 });
        }
      })
  }
}
