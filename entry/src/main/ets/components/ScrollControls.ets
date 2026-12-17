import { AppearanceState, appAppearance } from './AppearanceState';

// 控件栏的磨砂底向上延伸到标题区背后，覆盖 HDS 沉浸标题栏底部模糊变弱的那一段，
// 标题与控件栏连成一整块磨砂区，滚动时不在两者之间漏出清晰的正文。取值大于状态栏加标题栏的高度。
const BACKDROP_EXTEND = 160;

@Builder
function emptyScrollContent() {}

@ComponentV2
struct ScrollControlsBar {
  @BuilderParam content: () => void = emptyScrollContent;

  build() {
    Column() { this.content() }
      .width('100%').alignItems(HorizontalAlign.Start)
  }
}

@ComponentV2
export struct ScrollControls {
  @Param @Require controls: () => void;
  @Param backdrop: 'blur' | 'none' = 'blur';
  /** 嵌套在外层 ScrollControls 下方且外层已有磨砂底时关闭向上延伸，避免标题区叠加双层模糊。 */
  @Param extendTop: boolean = true;
  @BuilderParam content: () => void = emptyScrollContent;
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private controlsHeight: number = 0;

  build() {
    Stack({ alignContent: Alignment.Top }) {
      // 搜索框、筛选和表头会改变高度。连续的安全区让列表在它们后方仍能画到页面标题。
      Column() { this.content() }
        .width('100%').height('100%').safeAreaPadding({ top: this.controlsHeight })
      if (this.backdrop === 'blur' && this.controlsHeight > 0) {
        Column()
          .width('100%')
          .height(this.controlsHeight + (this.extendTop ? BACKDROP_EXTEND : 0))
          .position({ x: 0, y: this.extendTop ? -BACKDROP_EXTEND : 0 })
          .backgroundColor(this.appStyle.glass === 'none' ? this.appStyle.palette.pageBackground : Color.Transparent)
          .backdropBlur(this.appStyle.glass !== 'none' ? 20 : 0)
          .hitTestBehavior(HitTestMode.Transparent)
      }
      // @BuilderParam 只能用 @Builder 或箭头函数初始化，直接传 @Param 函数会被编译器告警。
      ScrollControlsBar({ content: (): void => { this.controls(); } })
        .onSizeChange((_previous: SizeOptions, next: SizeOptions): void => {
          this.controlsHeight = Number(next.height ?? 0);
        })
    }
    .width('100%').height('100%')
  }
}
