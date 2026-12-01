/**
 * 测试宿主的占位页面。
 *
 * 测试进程需要一个可加载的页面（UIAbility 的 onWindowStageCreate 必须 loadContent），
 * 但这个页面在测试期间不会被人看到。保持极简，避免把测试失败与 UI 问题混在一起。
 */

@Entry
@Component
struct Index {
  @State message: string = 'RDLink 单元测试运行中';

  build() {
    Row() {
      Column() {
        Text(this.message)
          .fontSize(20)
          .fontWeight(FontWeight.Bold)
      }
      .width('100%')
    }
    .height('100%')
  }
}
