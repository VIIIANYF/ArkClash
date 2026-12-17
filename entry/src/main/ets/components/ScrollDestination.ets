import { LengthMetrics, curves } from '@kit.ArkUI';
import { AppGlyph } from './AppGlyph';
import { uiResourceText } from './ResourceText';
import { HdsNavDestination, HdsNavDestinationTitleMode } from '@kit.UIDesignKit';
import { AppearanceState, appAppearance } from './AppearanceState';
import { FLOATING_BAR_INSET, HEADER_ACTION, HEADER_ACTION_SIZE, HEADER_ICON_SIZE, PAGE_GUTTER, immersiveTitleStyle } from './Theme';
import { DestinationMaskState, destinationMask } from './RowExpandTransition';
import { WindowInsets, windowInsets } from './WindowInsets';

const DEFAULT_TITLE_HEIGHT = 56;
// ✕ 从搜索框右端「鼓出」的起点：向左偏 34、缩到 0.3 倍，随后滑回原位（录屏逐帧测量）。
const SPLIT_OFFSET = 34;
// ✕ 从搜索框右端「鼓出」的起点：从完全透明起步，避免 100ms 延迟期间露出缩小的静态 ✕。
const SPLIT_IN: TransitionEffect = TransitionEffect.OPACITY
  .combine(TransitionEffect.translate({ x: -SPLIT_OFFSET }))
  .combine(TransitionEffect.scale({ x: 0.3, y: 0.3 }))
  .animation({ duration: 110, delay: 100, curve: curves.cubicBezierCurve(0.2, 0.7, 0.3, 1) });
const SPLIT_OUT: TransitionEffect = TransitionEffect.opacity(0)
  .combine(TransitionEffect.scale({ x: 0.4, y: 0.4 }))
  .animation({ duration: 70, curve: Curve.EaseIn });
const ACTIONS_TRANSITION: TransitionEffect = TransitionEffect.asymmetric(
  TransitionEffect.OPACITY.animation({ duration: 70, delay: 190, curve: Curve.Linear }),
  TransitionEffect.OPACITY.animation({ duration: 60, delay: 30, curve: Curve.Linear })
);

@Builder
function emptyActions() {}

/**
 * 二级页的搜索展开状态，ScrollDestination 的标题栏与 HeaderSearch 共用：
 * 展开时右侧操作键让位给一枚独立的 ✕，搜索框长满返回键右边的整行；收起时反过来。
 * 标题 builder 属于页面而不是 ScrollDestination 的子节点，取不到 Provider，所以放在模块里共享。
 * depth 大于 0 表示当前有二级页在栈里，HeaderSearch 才走这套；一级页保持原样。
 */
@ObservedV2
export class DestinationSearchState {
  @Trace active: boolean = false;
  @Trace depth: number = 0;
  // ✕ 的作用由 HeaderSearch 登记：有字先清空，空了就收起。
  closeAction: () => void = (): void => {};
  closeLabel: ResourceStr = '';

  get provided(): boolean {
    return this.depth > 0;
  }
}

export const destinationSearch: DestinationSearchState = new DestinationSearchState();

// 切换左栏条目也要经过当前编辑页的返回保护。
export class ToolDetailStack extends NavPathStack {
  guard?: () => boolean;
}

// 分栏根详情页首帧 build() 早于 onReady()，提前登记待打开的根页以在首帧即隐藏返回键，避免闪出后再消失。
let pendingToolRootRoute: string = '';

export function markPendingToolRoot(route: string): void {
  pendingToolRootRoute = route;
}

@ComponentV2
export struct DestinationToolbar {
  @Param leadingPadding: number = PAGE_GUTTER + HEADER_ACTION_SIZE;
  @Param trailingPadding: number = PAGE_GUTTER;
  @Param motionEnabled: boolean = true;
  @BuilderParam heading: () => void = emptyActions;
  @BuilderParam actions: () => void = emptyActions;
  @Local private appStyle: AppearanceState = appAppearance;
  // 标题栏挂上之后才启用出入场过渡：首帧的操作键直接显示，不跟着 190ms 延迟淡入，比搜索键晚出现。
  @Local private motionReady: boolean = false;
  @Param search: DestinationSearchState = destinationSearch;

  build() {
    Row() {
      Row() { this.heading() }.layoutWeight(1).height('100%')
      if (this.search.active) {
        // 搜索展开：右侧只留一枚 ✕，其余操作键让位；标题区随之变宽，搜索框跟着长。
        Row() {
          Button({ type: ButtonType.Circle }) {
            Stack() {
              AppGlyph({ name: 'close', iconSize: HEADER_ICON_SIZE, iconColor: $r('sys.color.icon_primary') })
            }
            .width('100%')
            .height('100%')
            // 动态转场挂载的 Button 叠加 systemMaterial 时会丢失 ButtonStyleMode.NORMAL 底色，内层显式补齐以与返回键、搜索框一致。
            .backgroundColor($r('sys.color.comp_background_tertiary'))
          }
          .attributeModifier(HEADER_ACTION)
          .backgroundColor(Color.Transparent)
          .clip(true)
          .systemMaterial(this.appStyle.headerMaterial())
          .accessibilityText(uiResourceText(this.getUIContext(), this.search.closeLabel))
          .onClick((): void => this.search.closeAction())
        }
        .height('100%')
        // 与原来的操作键一样，右边留出页面边距，✕ 才会落在 ⋯ 原来的位置。
        .padding({ right: this.trailingPadding })
        // ✕ 先藏在搜索框右端，再鼓出来滑到原位，像从框里分裂出去。
        .transition(this.motionEnabled && this.motionReady ? TransitionEffect.asymmetric(SPLIT_IN, SPLIT_OUT) : TransitionEffect.IDENTITY)
      } else {
        // 其余操作键先快速淡掉，不和 ✕ 叠在一起；收起时最后淡回。
        Row() { this.actions() }
          .height('100%')
          .transition(this.motionEnabled && this.motionReady ? ACTIONS_TRANSITION : TransitionEffect.IDENTITY)
      }
    }
    .width('100%').height('100%')
    .padding({ left: this.leadingPadding })
    .hitTestBehavior(HitTestMode.Transparent)
    .onAppear((): void => { this.motionReady = true; })
  }
}

@ComponentV2
export struct ScrollDestination {
  @Param @Require heading: () => void;
  @Param actions: () => void = emptyActions;
  @BuilderParam content: () => void = emptyActions;
  @Event pageShown: (reason: VisibilityChangeReason) => void = () => {};
  @Event pageHidden: (reason: VisibilityChangeReason) => void = () => {};
  @Event handleBack: () => boolean = () => false;
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private insets: WindowInsets = windowInsets();
  @Local private titleAreaHeight: number = 0;
  @Local private destId: string = '';
  @Local private inTools: boolean = false;
  @Local private isRootInTools: boolean = false;
  private tools?: ToolDetailStack;
  private readonly backGuard: () => boolean = (): boolean => this.handleBack();
  @Local private routeName: string = '';
  private search: DestinationSearchState = destinationSearch;
  private transitionMask: DestinationMaskState = destinationMask;

  private hiddenByTransition(): boolean {
    if (this.destId !== '') {
      if (this.transitionMask.hiddenRouteId === this.destId) {
        return true;
      }
      return this.transitionMask.pendingHiddenRoute !== '' && this.routeName === this.transitionMask.pendingHiddenRoute;
    }
    // 首帧 onReady 尚未回调时先按待展开标记隐藏，避免整页闪出一帧。
    return this.transitionMask.pendingHiddenRoute !== '';
  }

  aboutToAppear(): void {
    this.search.depth++;
    const nav = this.queryNavigationInfo();
    if (nav !== undefined && nav.pathStack instanceof ToolDetailStack) {
      this.tools = nav.pathStack;
      this.inTools = true;
      this.isRootInTools = nav.pathStack.size() <= 1;
    } else if (pendingToolRootRoute !== '') {
      // queryNavigationInfo 在首帧挂载前可能尚未就绪，先按待切换的分栏根页隐藏返回键；onReady 会覆写为真实栈状态。
      this.inTools = true;
      this.isRootInTools = true;
    }
    pendingToolRootRoute = '';
  }

  private releaseGuard(): void {
    if (this.tools?.guard === this.backGuard) { this.tools.guard = undefined; }
  }

  aboutToDisappear(): void {
    this.releaseGuard();
    this.search.depth--;
    if (this.search.depth <= 0) { this.search.active = false; }
  }

  // 宽屏分栏（Split）下工具页左侧列表常驻，右栏根详情页无需返回按钮；压入下一层子页或收窄为单栏时再显示。
  private hideBack(): boolean {
    return this.inTools && this.insets.wide && this.isRootInTools;
  }

  @Builder
  Toolbar() {
    // 隐藏返回键时，扣除 DestinationTitle 内置的 12vp 返回间距，使标题左缘与下方卡片（PAGE_GUTTER）对齐。
    DestinationToolbar({
      leadingPadding: this.hideBack() ? PAGE_GUTTER - 12 : PAGE_GUTTER + HEADER_ACTION_SIZE,
      heading: this.heading,
      actions: this.actions
    })
      .onSizeChange((_previous: SizeOptions, next: SizeOptions): void => {
        const height = Number(next.height);
        if (height > 0) { this.titleAreaHeight = height; }
      })
  }

  build() {
    HdsNavDestination() {
      Stack() { this.content() }
        .width('100%').height('100%')
        // HDS 自定义标题区的实测高度已经包含状态栏。首帧先按单行标题预留。
        .safeAreaPadding({
          top: this.titleAreaHeight || this.getUIContext().px2vp(this.insets.top) + DEFAULT_TITLE_HEIGHT,
          bottom: this.inTools && this.insets.wide && this.appStyle.floating ?
            FLOATING_BAR_INSET : this.getUIContext().px2vp(this.insets.bottom)
        })
    }
    .titleBar({
      padding: { start: LengthMetrics.vp(PAGE_GUTTER), end: LengthMetrics.vp(PAGE_GUTTER) },
      avoidLayoutSafeArea: true,
      style: immersiveTitleStyle(this.appStyle.glass),
      content: { stackBuilderContent: { builder: (): void => this.Toolbar(), updated: true } }
    })
    .titleMode(HdsNavDestinationTitleMode.MINI)
    .hideBackButton(this.hideBack())
    .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP])
    .backgroundColor(this.appStyle.palette.pageBackground)
    .opacity(this.hiddenByTransition() ? 0 : 1)
    .onReady((ctx: NavDestinationContext): void => {
      this.destId = ctx.navDestinationId ?? '';
      this.routeName = ctx.pathInfo.name;
      if (ctx.pathStack instanceof ToolDetailStack) {
        this.tools = ctx.pathStack;
        this.inTools = true;
        this.isRootInTools = ctx.pathStack.size() <= 1;
      } else {
        this.tools = undefined;
        this.inTools = false;
        this.isRootInTools = false;
      }
    })
    .onShown((reason: VisibilityChangeReason): void => {
      if (this.tools !== undefined) {
        this.tools.guard = this.backGuard;
        this.isRootInTools = this.tools.size() <= 1;
      }
      this.pageShown(reason);
    })
    .onHidden((reason: VisibilityChangeReason): void => {
      this.releaseGuard();
      this.pageHidden(reason);
    })
    .onBackPressed((): boolean => this.handleBack())
  }
}
