import { curves } from '@kit.ArkUI';
import { AppearanceState, appAppearance } from './AppearanceState';
import { AppGlyph } from './AppGlyph';
import { INTERACTIVE_FRAME_RATE } from './Motion';
import { DestinationSearchState, destinationSearch } from './ScrollDestination';
import { uiResourceText } from './ResourceText';
import { HEADER_ACTION_SIZE, HEADER_ICON_SIZE } from './Theme';

// 展开 / 收起的时序取自录屏逐帧测量（设计稿「标题栏 · 搜索与下拉」）：
// 展开：+50ms 起右缘不动、左缘向左拉开 167ms；收起：+50ms 起左缘向右收回 120ms，是展开的逆过程。
const FIELD_OPEN_CURVE: ICurve = curves.cubicBezierCurve(0.25, 0.05, 0.5, 0.9);
const FIELD_CLOSE_CURVE: ICurve = curves.cubicBezierCurve(0.35, 0.05, 0.45, 0.95);
const FIELD_OPEN_DURATION = 167;
const FIELD_CLOSE_DURATION = 120;
const FIELD_DELAY = 50;
const FIELD_ICON_SIZE = 20;
const COUNT_WIDTH = 30;
const CLEAR_SIZE = 28;
const CLEAR_ICON_SIZE = 14;
// 输入框等搜索框伸展起来再淡入（+100ms 起 90ms，同时从模糊对焦），避免文字挤在半宽的框里；收起时先 45ms 淡掉。
const INPUT_FADE_DELAY = 100;
const INPUT_FADE_IN = 90;
const INPUT_FADE_OUT = 45;
const INPUT_BLUR = 5;

let headerSearchSequence = 0;

@Builder
function emptyHeaderTitle() {}

/**
 * 标题栏里的搜索。收起时就是一枚 40 圆键；点开后右缘不动，向左伸展盖住标题，标题只淡出。
 * 标题栏高度不变，正文、筛选行和其余圆键都不移动（docs/agents/ui.md「状态切换不抖动」）。
 * 放在标题栏的标题位置：title 是原来的标题，组件自己在标题右侧留出圆键的位置。
 */
@ComponentV2
export struct HeaderSearch {
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private areaWidth: number = 0;
  @Local private focused: boolean = false;
  // 输入框出现时的对焦模糊，由 onAppear 里的 animateTo 收到 0。
  @Local private inputBlur: number = 0;
  @Param dest: DestinationSearchState = destinationSearch;
  @BuilderParam title: () => void = emptyHeaderTitle;
  @Param open: boolean = false;
  @Param query: string = '';
  @Param placeholder: ResourceStr = '';
  @Param searchLabel: ResourceStr = '';
  @Param clearLabel: ResourceStr = '';
  @Param closeLabel: ResourceStr = '';
  /** 命中条数；小于 0 时不显示。 */
  @Param matchCount: number = -1;
  /** 展开后左缘离标题区起点的距离：二级页留出与返回键的间隔，一级页为 0。 */
  @Param leadingGap: number = 0;
  /** 圆键与右侧下一个圆键之间的间隔；标题区右边紧接着别的圆键时传 HEADER_GAP。 */
  @Param trailingGap: number = 0;
  @Param available: boolean = true;
  @Param motionEnabled: boolean = true;
  @Event onOpen: () => void = (): void => {};
  @Event onClose: () => void = (): void => {};
  @Event onQuery: (query: string) => void = (_query: string): void => {};
  private readonly inputId: string = `header_search_${++headerSearchSequence}`;

  aboutToAppear(): void {
    this.syncDestination();
  }

  aboutToDisappear(): void {
    if (this.dest.provided && this.open) { this.dest.active = false; }
  }

  // 二级页里展开时，标题栏右侧换成一枚独立的 ✕，作用由这里登记。
  private syncDestination(): void {
    if (!this.dest.provided) { return; }
    this.dest.closeAction = (): void => this.clearOrClose();
    this.dest.closeLabel = this.query !== '' ? this.clearLabel : this.closeLabel;
    this.dest.active = this.open;
  }

  @Monitor('query', 'dest')
  onQueryChanged(): void {
    this.syncDestination();
  }

  @Monitor('open')
  onOpenChanged(): void {
    this.syncDestination();
    // 输入框随展开新建，先带着模糊出现，onAppear 再对焦。
    this.inputBlur = this.open && this.motionEnabled ? INPUT_BLUR : 0;
  }

  // 宽度动画：展开与收起各用一条曲线；收起时右缘不动，圆键就是收尽后的搜索框本身，不需要交接。
  private fieldAnimation(): AnimateParam {
    if (!this.motionEnabled) { return { duration: 0 }; }
    return this.open ?
      {
        duration: FIELD_OPEN_DURATION, delay: FIELD_DELAY, curve: FIELD_OPEN_CURVE,
        expectedFrameRateRange: INTERACTIVE_FRAME_RATE
      } :
      {
        duration: FIELD_CLOSE_DURATION, delay: FIELD_DELAY, curve: FIELD_CLOSE_CURVE,
        expectedFrameRateRange: INTERACTIVE_FRAME_RATE
      };
  }

  private fieldWidth(): number {
    if (!this.open) {
      return HEADER_ACTION_SIZE;
    }
    return Math.max(HEADER_ACTION_SIZE, this.areaWidth - this.leadingGap - this.trailingGap);
  }

  private focusInput(): void {
    try {
      this.getUIContext().getFocusController().requestFocus(this.inputId);
    } catch (e) {
      // 页面已经离开时要不到焦点，忽略。
    }
  }

  private dismissKeyboard(): void {
    try {
      this.getUIContext().getFocusController().clearFocus();
    } catch (e) {
      // 页面已经离开时没有焦点可清，忽略。
    }
  }

  private searchIconColor(): ResourceColor {
    if (this.open && this.focused) {
      return this.appStyle.palette.brand;
    }
    return this.open ? $r('sys.color.font_tertiary') : $r('sys.color.icon_primary');
  }

  // 有字先清空并保持输入；已经空了再点就收起。
  private clearOrClose(): void {
    if (this.query !== '') {
      this.onQuery('');
      this.focusInput();
    } else {
      this.onClose();
    }
  }

  build() {
    Stack({ alignContent: Alignment.End }) {
      Row() { this.title() }
        .width('100%')
        .height('100%')
        .padding({ right: HEADER_ACTION_SIZE + this.trailingGap })
        .opacity(this.open ? 0 : 1)
        // 展开：+20ms 起 70ms 淡出；收起：+50ms 起 90ms 淡回，随胶囊让出。
        .animation({ duration: this.motionEnabled ? (this.open ? 70 : 90) : 0, delay: this.open ? 20 : FIELD_DELAY, curve: Curve.Linear })
        .hitTestBehavior(this.open ? HitTestMode.None : HitTestMode.Default)

      Row() {
        Row() {
          Button({ type: ButtonType.Circle }) {
            AppGlyph({
              name: 'search', iconSize: this.open ? FIELD_ICON_SIZE : HEADER_ICON_SIZE, iconColor: this.searchIconColor()
            })
          }
          .width(HEADER_ACTION_SIZE)
          .height(HEADER_ACTION_SIZE)
          .padding(0)
          .backgroundColor(Color.Transparent)
          .stateEffect(!this.open)
          .enabled(this.open || this.available)
          .accessibilityText(uiResourceText(this.getUIContext(), this.open ? this.placeholder : this.searchLabel))
          .onClick((): void => {
            if (this.open) {
              this.focusInput();
            } else {
              this.onOpen();
            }
          })

          if (this.open) {
            TextInput({ text: this.query, placeholder: this.placeholder })
              .id(this.inputId)
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(15)
              .placeholderFont({ size: 15, family: this.appStyle.fontFamily })
              .placeholderColor($r('sys.color.font_tertiary'))
              .layoutWeight(1)
              .height(HEADER_ACTION_SIZE)
              .padding(0)
              .borderRadius(0)
              .backgroundColor(Color.Transparent)
              .caretColor(this.appStyle.palette.brand)
              .enterKeyType(EnterKeyType.Search)
              .onChange((query: string): void => { this.onQuery(query); })
              .onFocus((): void => { this.focused = true; })
              .onBlur((): void => { this.focused = false; })
              .onSubmit((): void => { this.dismissKeyboard(); })
              .blur(this.inputBlur)
              .onAppear((): void => {
                // 挂载后的下一拍再要焦点，输入框此时才在焦点树里。
                setTimeout((): void => { this.focusInput(); }, 0);
                if (this.inputBlur > 0) {
                  this.getUIContext().animateTo({
                    duration: INPUT_FADE_IN, delay: INPUT_FADE_DELAY, curve: Curve.Linear,
                    expectedFrameRateRange: INTERACTIVE_FRAME_RATE
                  }, (): void => {
                    this.inputBlur = 0;
                  });
                }
              })
              .transition(this.motionEnabled ?
                TransitionEffect.asymmetric(
                  TransitionEffect.OPACITY.animation({ duration: INPUT_FADE_IN, delay: INPUT_FADE_DELAY, curve: Curve.Linear }),
                  TransitionEffect.OPACITY.animation({ duration: INPUT_FADE_OUT, curve: Curve.Linear })
                ) :
                TransitionEffect.IDENTITY)

            // 命中数和清除键宽度固定，数字变化不挤动输入区。
            Text(this.matchCount >= 0 ? this.matchCount.toString() : '')
              .width(COUNT_WIDTH)
              .textAlign(TextAlign.End)
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(13)
              .fontWeight(500)
              .fontFeature('"tnum" on')
              .fontColor($r('sys.color.font_tertiary'))
              .maxLines(1)
              .visibility(this.query.trim() !== '' && this.matchCount >= 0 ? Visibility.Visible : Visibility.Hidden)

            if (!this.dest.provided) { Button({ type: ButtonType.Circle }) {
              AppGlyph({ name: 'close', iconSize: CLEAR_ICON_SIZE, iconColor: $r('sys.color.font_secondary') })
            }
            .width(CLEAR_SIZE)
            .height(CLEAR_SIZE)
            .padding(0)
            .margin({ left: 6, right: 6 })
            .backgroundColor(this.appStyle.palette.track)
            .accessibilityText(uiResourceText(this.getUIContext(), this.query !== '' ? this.clearLabel : this.closeLabel))
            .onClick((): void => { this.clearOrClose(); })
            .transition(this.motionEnabled ?
              TransitionEffect.OPACITY.combine(TransitionEffect.scale({ x: 0.6, y: 0.6 }))
                .animation({ duration: INPUT_FADE_IN, delay: INPUT_FADE_DELAY, curve: Curve.Linear }) :
              TransitionEffect.IDENTITY)
            }
          }
        }
        .width('100%')
        .height('100%')
        // systemMaterial 会覆盖宿主容器自身的 backgroundColor，在内层叠加 comp_background_tertiary 才能与 ButtonStyleMode.NORMAL 对齐。
        .backgroundColor($r('sys.color.comp_background_tertiary'))
      }
      .width(this.fieldWidth())
      .constraintSize({ maxWidth: '100%' })
      .height(HEADER_ACTION_SIZE)
      .borderRadius(HEADER_ACTION_SIZE / 2)
      .clip(true)
      .systemMaterial(this.appStyle.headerMaterial())
      .margin({ right: this.trailingGap })
      .animation(this.fieldAnimation())
    }
    .width('100%')
    .height('100%')
    .onSizeChange((_previous: SizeOptions, next: SizeOptions): void => {
      const width = Number(next.width);
      if (width > 0 && width !== this.areaWidth) {
        this.areaWidth = width;
      }
    })
  }
}
