import { AppearanceState, appAppearance } from './AppearanceState';
import { LengthMetrics } from '@kit.ArkUI';
import { uiResourceText } from './ResourceText';
import {
  HdsNavigation, HdsNavigationMenuItemOptions, HdsNavigationTitleMode, TitleBarContentOptions
} from '@kit.UIDesignKit';
import {
  FLOATING_BAR_INSET, HEADER_ACTION, HEADER_GAP, HEADER_ICON_SIZE, PAGE_GUTTER, SECTION_GAP, immersiveTitleStyle,
  TAB_HEADER_HEIGHT, TAB_TITLE_LINE_HEIGHT, TAB_TITLE_SIZE
} from './Theme';
import { SymbolIcon } from './SymbolIcon';

// 单帧滚动超过这个距离（vp）才算换了方向，过滤手指的细微抖动。
const DIRECTION_THRESHOLD = 2;

interface TabPageHeaderState {
  title: ResourceStr;
  menus: HdsNavigationMenuItemOptions[];
  customTitle: boolean;
}

/**
 * 一级页面的标题栏叠在内容上，正文可从渐变模糊的标题栏背后滚过。
 * 滚动方向通过 onScrollDirection 交给页面层，由它让 HdsTabs 收起页签栏、展开迷你栏。
 */
@ComponentV2
export struct TabPage {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param title: ResourceStr = '';
  @Param menus: HdsNavigationMenuItemOptions[] = [];
  @Param topInset: number = 0; // 状态栏高度，vp
  @Param @Require scroller: Scroller;
  @Param secondaryScroller: Scroller | undefined = undefined;
  @Param listMode: boolean = false;
  @Param listSpacing: number = SECTION_GAP;
  @Param listLanes: number = 1;
  @Param listGutter: number = 0;
  // 列表为空或加载占位时关闭滚动与起止留白，避免把全屏占位撑出额外可滚距离。
  @Param scrollable: boolean = true;
  @Param contentOwnsScroll: boolean = false;
  // 首页的卡片面板要一路铺到屏幕底边，避免底部留白露出面板底沿阴影，由页面自己留出底部安全距离。
  @Param contentOwnsBottomInset: boolean = false;
  // 正文左右留白；首页的卡片面板要铺满整宽，由页面自己留白。
  @Param gutter: number = PAGE_GUTTER;
  @Param customTitle: boolean = false;
  @BuilderParam titleContent: () => void = emptyContent;
  @BuilderParam headerAction: () => void = emptyContent;
  // 紧跟标题的附加内容（如首页的实时速率），标题过长时先截断标题。
  @BuilderParam titleAccessory: () => void = emptyContent;
  @BuilderParam content: () => void = emptyContent;
  // 滚动方向变化时回调：true = 往下看内容（页签栏该收起），false = 往回滚或回到顶部。
  @Event onScrollDirection: (down: boolean) => void = () => {};
  // 普通滚动模式下每次滚动后的纵向偏移，供首屏视差等跟手效果使用。
  @Event onScrollOffset: (offset: number) => void = (_offset: number): void => {};
  private down: boolean = false;

  private scrollDirection(offset: number, source: ScrollSource): void {
    if (source === ScrollSource.EDGE_EFFECT) {
      return;
    }
    let down = this.down;
    if (this.scroller.currentOffset().yOffset <= 0 && offset <= 0) {
      down = false;
    } else if (Math.abs(offset) >= DIRECTION_THRESHOLD) {
      down = offset > 0;
    }
    if (down !== this.down) {
      this.down = down;
      this.onScrollDirection(down);
    }
  }

  private menuKey(menu: HdsNavigationMenuItemOptions): string {
    const label = menu.content?.label;
    return typeof label === 'string' ? label : `${label?.id ?? -1}`;
  }

  private headerContent(title: ResourceStr, menus: HdsNavigationMenuItemOptions[],
    customTitle: boolean): TitleBarContentOptions {
    // 在 titleBar 的观察边界读取状态；旧 stackBuilder 只在延后执行时读取，未订阅参数更新。
    return {
      stackBuilderContent: {
        builder: (): void => this.Header({ title: title, menus: menus, customTitle: customTitle }),
        updated: true
      }
    };
  }

  @Builder
  Header($$: TabPageHeaderState) {
    if ($$.customTitle) {
      this.titleContent()
    } else {
      Row({ space: HEADER_GAP }) {
        Text($$.title)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(TAB_TITLE_SIZE)
          .lineHeight(TAB_TITLE_LINE_HEIGHT)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .flexShrink(1)
        this.titleAccessory()
        Blank()
          .layoutWeight(1)
        this.headerAction()
        Repeat($$.menus).each((menu: RepeatItem<HdsNavigationMenuItemOptions>): void => {
          Button({ type: ButtonType.Circle }) {
            if (menu.item.content?.icon !== undefined) {
              SymbolIcon({ symbol: menu.item.content.icon as Resource, iconSize: HEADER_ICON_SIZE, iconColor: $r('sys.color.icon_primary') })
            }
          }
          .attributeModifier(HEADER_ACTION)
          .systemMaterial(this.appStyle.headerMaterial())
          .enabled(menu.item.content?.isEnabled ?? true)
          .accessibilityText(uiResourceText(this.getUIContext(), menu.item.content?.label ?? ''))
          .onClick((): void => { menu.item.content?.action?.(); })
        }).key((menu: HdsNavigationMenuItemOptions): string => this.menuKey(menu))
      }
      .width('100%')
      .height(TAB_HEADER_HEIGHT)
      .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER })
    }
  }

  build() {
    HdsNavigation() {
      if (this.contentOwnsScroll) {
        this.content()
      } else if (this.listMode) {
        List({ scroller: this.scroller, space: this.listSpacing }) {
          this.content()
        }
        .width('100%')
        .height('100%')
        .padding({ left: this.gutter, right: this.gutter })
        .contentStartOffset(this.scrollable ? this.topInset + TAB_HEADER_HEIGHT : 0)
        .contentEndOffset(this.scrollable ? (this.appStyle.floating ? FLOATING_BAR_INSET : 16) : 0)
        .cachedCount(4)
        .lanes(this.listLanes, this.listGutter)
        .scrollBar(BarState.Off)
        .enableScrollInteraction(this.scrollable)
        .edgeEffect(this.scrollable ? EdgeEffect.Spring : EdgeEffect.None)
        .onWillScroll((offset: number, _state: ScrollState, source: ScrollSource): void => {
          this.scrollDirection(offset, source);
        })
      } else {
      Scroll(this.scroller) {
        Column({ space: SECTION_GAP }) {
          this.content()
        }
        .width('100%')
        .padding({
          left: this.gutter,
          right: this.gutter,
          top: this.topInset + TAB_HEADER_HEIGHT,
          bottom: this.contentOwnsBottomInset ? 0 : (this.appStyle.floating ? FLOATING_BAR_INSET : 16)
        })
      }
      .width('100%')
      .height('100%')
      .align(Alignment.Top)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .onWillScroll((_x: number, y: number, _state: ScrollState, source: ScrollSource) => {
        this.scrollDirection(y, source);
      })
      .onDidScroll((): void => { this.onScrollOffset(this.scroller.currentOffset().yOffset); })
      }
    }
    .titleBar({
      padding: { start: LengthMetrics.vp(0), end: LengthMetrics.vp(0) },
      // 窗口是沉浸式布局，标题栏要自己让开状态栏。
      avoidLayoutSafeArea: true,
      style: immersiveTitleStyle(this.appStyle.glass),
      content: this.headerContent(this.title, this.menus, this.customTitle)
    })
    // 内容铺进状态栏，从状态栏和标题栏下面滚过；标题栏自己让开状态栏（avoidLayoutSafeArea）。
    .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP, LayoutSafeAreaEdge.BOTTOM])
    .titleMode(HdsNavigationTitleMode.MINI)
    .hideBackButton(true)
    .hideToolBar(true)
    .mode(NavigationMode.Stack)
    .backgroundColor(Color.Transparent)
    .bindToScrollable(this.secondaryScroller === undefined ? [this.scroller] : [this.scroller, this.secondaryScroller])
  }
}

@Builder
function emptyContent() {
}
