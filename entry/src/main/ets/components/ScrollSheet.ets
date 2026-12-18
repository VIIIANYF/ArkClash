import { AppearanceState, appAppearance } from './AppearanceState';
import { SymbolIcon } from './SymbolIcon';
import { HEADER_ACTION, HEADER_GAP, PAGE_GUTTER } from './Theme';
import { WindowInsets, windowInsets } from './WindowInsets';

/** 窄屏多档位抽屉下系统已为 dragBar 预留 16vp，内层标题从 0vp 起以对齐原生 bindSheet 标题栏。 */
export const SHEET_HEADER_TOP_DRAG = 0;
/** 无原生 dragBar（宽屏居中/气泡或单档抽屉）时的标题顶距，与原生标题栏齐平。 */
export const SHEET_HEADER_TOP_PLAIN = 16;
/** 抽屉标题栏底缘到首项正文的统一间距。 */
export const SHEET_CONTENT_GAP = 12;

const SINGLE_LINE_HEADER_HEIGHT = 40;
const TWO_LINE_HEADER_HEIGHT = 44;

@Builder
function emptySheetSlot() {}

@ComponentV2
struct SheetSlot {
  @BuilderParam render: () => void = emptySheetSlot;

  build() {
    this.render()
  }
}

/**
 * 可纵向滚动抽屉的统一外壳（与 TabPage / ScrollDestination 对齐）：
 * - 标题栏顶距对齐系统 bindSheet 原生标题栏（有 dragBar 时 0vp，无 dragBar 时 16vp）；
 * - 标题区与首项正文统一留白 12vp（通过 safeAreaPadding 下推，内容须配合 clipContent(ContentClipMode.SAFE_AREA)）；
 * - 向上滚动时正文从固定标题栏与操作按钮背后穿过，标题区呈现沉浸模糊；
 * - 配合 adaptiveSheet({ showClose: false, ... }) 使用，不传系统 title。
 */
@ComponentV2
export struct ScrollSheet {
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private insets: WindowInsets = windowInsets();
  @Param heading: ResourceStr = '';
  @Param subheading: ResourceStr = '';
  /** 是否为多档位 detents（窄屏下系统会显示 dragBar 并预留 16vp）。 */
  @Param dragBar: boolean = true;
  @Param showClose: boolean = false;
  @Param closable: boolean = true;
  /** 可选自定义左侧标题区（如含搜索框的 HeaderSearch）；传入时替代 heading/subheading。 */
  @Param titleContent?: () => void = undefined;
  /** 可选标题栏右侧操作按钮（位于关闭按钮左侧）。 */
  @Param actions?: () => void = undefined;
  @BuilderParam content: () => void = emptySheetSlot;
  @Event onClose: () => void = (): void => {};
  @Local private measuredHeaderHeight: number = 0;

  private topPadding(): number {
    return this.dragBar && !this.insets.wide ? SHEET_HEADER_TOP_DRAG : SHEET_HEADER_TOP_PLAIN;
  }

  private headerHeight(): number {
    if (this.measuredHeaderHeight > 0) {
      return this.measuredHeaderHeight;
    }
    const base = this.subheading !== '' ? TWO_LINE_HEADER_HEIGHT : SINGLE_LINE_HEADER_HEIGHT;
    return base + this.topPadding() + SHEET_CONTENT_GAP;
  }

  build() {
    Stack({ alignContent: Alignment.Top }) {
      Column() {
        this.content()
      }
      .width('100%')
      .height('100%')
      .safeAreaPadding({ top: this.headerHeight() })

      Column()
        .width('100%')
        .height(this.headerHeight())
        .backgroundColor(this.appStyle.glass === 'none' ? this.appStyle.palette.pageBackground : Color.Transparent)
        .backdropBlur(this.appStyle.glass === 'none' ? 0 : 20)
        .hitTestBehavior(HitTestMode.Transparent)

      Row({ space: HEADER_GAP }) {
        if (this.titleContent !== undefined) {
          Column() {
            SheetSlot({ render: (): void => { this.titleContent?.(); } })
          }
          .layoutWeight(1)
          .height(SINGLE_LINE_HEADER_HEIGHT)
          .justifyContent(FlexAlign.Center)
        } else {
          Column({ space: 1 }) {
            Text(this.heading)
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(20)
              .lineHeight(26)
              .fontWeight(600)
              .fontColor($r('sys.color.font_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            if (this.subheading !== '') {
              Text(this.subheading)
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(12.5)
                .lineHeight(17)
                .fontColor($r('sys.color.font_secondary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
        }

        if (this.actions !== undefined) {
          SheetSlot({ render: (): void => { this.actions?.(); } })
        }

        if (this.showClose) {
          Button({ type: ButtonType.Circle, stateEffect: true }) {
            Stack() {
              SymbolIcon({ symbol: $r('sys.symbol.xmark'), iconSize: 20, iconColor: $r('sys.color.icon_primary') })
            }
            .width('100%')
            .height('100%')
            .backgroundColor($r('sys.color.comp_background_tertiary'))
          }
          .attributeModifier(HEADER_ACTION)
          .backgroundColor(Color.Transparent)
          .clip(true)
          .systemMaterial(this.appStyle.headerMaterial())
          .accessibilityText($r('app.string.action_close'))
          .onClick((): void => { if (this.closable) { this.onClose(); } })
        }
      }
      .width('100%')
      .constraintSize({ minHeight: SINGLE_LINE_HEADER_HEIGHT + this.topPadding() + SHEET_CONTENT_GAP })
      .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: this.topPadding(), bottom: SHEET_CONTENT_GAP })
      .alignItems(VerticalAlign.Center)
      .onSizeChange((_prev: SizeOptions, next: SizeOptions): void => {
        const height = Number(next.height ?? 0);
        if (height > 0 && height !== this.measuredHeaderHeight) {
          this.measuredHeaderHeight = height;
        }
      })
    }
    .width('100%')
    .height('100%')
  }
}
