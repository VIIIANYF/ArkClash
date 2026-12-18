import { LengthMetrics } from '@kit.ArkUI';
import {
  HdsNavigation, HdsNavigationTitleMode, HdsTitleBarContentStyle, ScrollEffectType, TitleBarContentOptions,
  TitleBarStyleOptions
} from '@kit.UIDesignKit';
import { AppearanceGlass, AppearanceState, appAppearance } from './AppearanceState';
import { SymbolIcon } from './SymbolIcon';
import { HEADER_ACTION, HEADER_GAP, PAGE_GUTTER, hdsGlass } from './Theme';
import { WindowInsets, windowInsets } from './WindowInsets';

/** 抽屉标题栏顶距（16vp），与系统原生 bindSheet 标题栏齐平；配合 dragBar: false 避免系统在顶部 16vp 处裁切按钮与模糊层。 */
export const SHEET_HEADER_TOP = 16;
/** 兼容旧引用：统一指向 SHEET_HEADER_TOP。 */
export const SHEET_HEADER_TOP_PLAIN = SHEET_HEADER_TOP;
/** 抽屉标题栏底缘到首项正文的统一间距。 */
export const SHEET_CONTENT_GAP = 12;

const MINI_TITLE_BAR_HEIGHT = 56;
const SINGLE_LINE_HEADER_HEIGHT = 40;
/** 主标题 26vp 相对 40vp 圆形按钮居中时的顶偏：(40 - 26) / 2 = 7vp，单双行标题统一以此对齐。 */
const TITLE_BASELINE_OFFSET = 7;
const TWO_LINE_HEADER_HEIGHT = TITLE_BASELINE_OFFSET + 26 + 1 + 17;

const SHEET_TITLE_CONTENT_STYLE: HdsTitleBarContentStyle = {
  titleStyle: { mainTitleColor: $r('sys.color.font_primary') },
  backIconStyle: { iconColor: $r('sys.color.icon_primary'), backgroundColor: $r('sys.color.comp_background_tertiary') },
  menuStyle: { iconColor: $r('sys.color.icon_primary'), backgroundColor: $r('sys.color.comp_background_tertiary') }
};

function sheetTitleStyle(glass: AppearanceGlass): TitleBarStyleOptions {
  // 抽屉首行可能紧贴标题栏（如无外卡的纯文字行）；启用滚动过渡，未滚动时完全透明不模糊内容，上滑后再渐进显现。
  return {
    scrollEffectOpts: {
      enableScrollEffect: true,
      scrollEffectType: ScrollEffectType.IMMERSIVE_GRADIENT_BLUR,
      blurEffectiveStartOffset: LengthMetrics.vp(0),
      blurEffectiveEndOffset: LengthMetrics.vp(24)
    },
    systemMaterialEffect: hdsGlass(glass),
    originalStyle: { contentStyle: SHEET_TITLE_CONTENT_STYLE },
    scrollEffectStyle: { contentStyle: SHEET_TITLE_CONTENT_STYLE }
  };
}

interface ScrollSheetHeaderState {
  heading: ResourceStr;
  subheading: ResourceStr;
  showClose: boolean;
  closable: boolean;
  topPadding: number;
  hasCustomTitle: boolean;
  hasActions: boolean;
}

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
 * 可纵向滚动抽屉的统一外壳（与 TabPage / ScrollDestination 共用 HDS 原生沉浸渐变模糊标题栏）：
 * - 标题栏顶距统一 16vp，与系统 bindSheet 原生标题栏齐平；
 * - 单双行主标题均按 40vp 按钮垂直居中基线（+7vp）对齐，Header 容器固定 56vp 避免 HDS MINI 栏纵向居中偏移；
 * - 标题区与首项正文统一留白 12vp（通过 safeAreaPadding 下推，内容须配合 clipContent(ContentClipMode.SAFE_AREA)）；
 * - 向上滚动时正文从固定标题栏与操作按钮背后穿过，标题区复用 immersiveTitleStyle 原生渐进模糊；
 * - 配合 adaptiveSheet({ showClose: false, dragBar: false, ... }) 使用，不传系统 title；窄屏多档位由本组件叠绘 36×4 指示条。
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
  /** 可选绑定内部滚动容器的 Scroller，供 HDS 在滚动偏移为 0 时保持标题栏透明、上滑后渐进模糊。 */
  @Param scroller?: Scroller = undefined;
  @Param secondaryScroller?: Scroller = undefined;
  @BuilderParam content: () => void = emptySheetSlot;
  @Event onClose: () => void = (): void => {};

  private topPadding(): number {
    return SHEET_HEADER_TOP;
  }

  private estimatedHeaderHeight(topPad: number): number {
    const base = this.subheading !== '' ? TWO_LINE_HEADER_HEIGHT : SINGLE_LINE_HEADER_HEIGHT;
    return base + topPad + SHEET_CONTENT_GAP;
  }

  private headerHeight(): number {
    return this.estimatedHeaderHeight(this.topPadding());
  }

  private titleBarContent(): TitleBarContentOptions {
    // 在 titleBar 的观察边界读取状态，确保 heading/subheading/topPadding 变化时 HDS 标题栏同步刷新。
    const state: ScrollSheetHeaderState = {
      heading: this.heading,
      subheading: this.subheading,
      showClose: this.showClose,
      closable: this.closable,
      topPadding: this.topPadding(),
      hasCustomTitle: this.titleContent !== undefined,
      hasActions: this.actions !== undefined
    };
    return {
      stackBuilderContent: {
        builder: (): void => this.Header(state),
        updated: true
      }
    };
  }

  @Builder
  Header($$: ScrollSheetHeaderState) {
    Row({ space: HEADER_GAP }) {
      if ($$.hasCustomTitle) {
        Column() {
          SheetSlot({ render: (): void => { this.titleContent?.(); } })
        }
        .layoutWeight(1)
        .height(SINGLE_LINE_HEADER_HEIGHT)
        .justifyContent(FlexAlign.Center)
      } else {
        Column({ space: 1 }) {
          Text($$.heading)
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(20)
            .lineHeight(26)
            .fontWeight(600)
            .fontColor($r('sys.color.font_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if ($$.subheading !== '') {
            Text($$.subheading)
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
        .padding({ top: TITLE_BASELINE_OFFSET })
      }

      if ($$.hasActions) {
        SheetSlot({ render: (): void => { this.actions?.(); } })
      }

      if ($$.showClose) {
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
        .onClick((): void => { if ($$.closable) { this.onClose(); } })
      }
    }
    .width('100%')
    // HdsNavigation MINI 栏高固定 56vp 且会纵向居中 stackBuilderContent：固定 56vp（16vp 顶距 + 40vp 按钮）
    // 使单双行主标题与按钮均精确落在与原生「出口信息」一致的 16vp 位置，副标题向下自然延伸。
    .height(MINI_TITLE_BAR_HEIGHT)
    .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: $$.topPadding })
    .alignItems(VerticalAlign.Top)
    .clip(false)
  }

  private boundScrollers(): Scroller[] {
    const list: Scroller[] = [];
    if (this.scroller !== undefined) { list.push(this.scroller); }
    if (this.secondaryScroller !== undefined) { list.push(this.secondaryScroller); }
    return list;
  }

  build() {
    Stack({ alignContent: Alignment.Top }) {
      HdsNavigation() {
        Stack() {
          this.content()
        }
        .width('100%')
        .height('100%')
        .safeAreaPadding({ top: this.headerHeight() })
      }
      .titleBar({
        padding: { start: LengthMetrics.vp(0), end: LengthMetrics.vp(0) },
        avoidLayoutSafeArea: false,
        style: sheetTitleStyle(this.appStyle.glass),
        content: this.titleBarContent()
      })
      .titleMode(HdsNavigationTitleMode.MINI)
      .hideBackButton(true)
      .hideToolBar(true)
      .mode(NavigationMode.Stack)
      .backgroundColor(Color.Transparent)
      .bindToScrollable(this.boundScrollers())
      .width('100%')
      .height('100%')

      // 关闭原生 dragBar 后由 ScrollSheet 在顶部 8vp 处叠绘同尺寸指示条，让渐进模糊延伸至抽屉圆角顶边且不裁切按钮阴影。
      if (this.dragBar && !this.insets.wide) {
        Row()
          .width(36)
          .height(4)
          .borderRadius(2)
          .backgroundColor($r('sys.color.icon_fourth'))
          .margin({ top: 8 })
          .hitTestBehavior(HitTestMode.None)
      }
    }
    .width('100%')
    .height('100%')
  }
}
