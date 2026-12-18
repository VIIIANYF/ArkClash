import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { accessibility } from '@kit.AccessibilityKit';
import { FrameCallback, LengthMetrics } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { Connection, connection } from '../../client/Connection';
import { GeneralSettingsState, generalSettingsState } from '../../client/GeneralSettings';
import { TabPage } from '../../components/TabPage';
import { WindowInsets, windowInsets } from '../../components/WindowInsets';
import { FLOATING_BAR_INSET, PAGE_GUTTER, TAB_HEADER_HEIGHT } from '../../components/Theme';
import { generalTestUrl } from '../../shared/GeneralSettings';
import { proxyNoticeLabel, showProxyToast } from './ProxyNotice';
import { ProfileSummary } from '../../shared/profiles/Summary';
import { ProxyBrowser, ProxyLane } from './Proxies';
import { PROXY_GROUP_GAP, PROXY_LANE_GAP, PROXY_WIDE_GUTTER, ProxyScrollAnchor, proxyTextScale } from './ProxyMetrics';
import { ProxyEmpty, ProxyEmptyKind } from './ProxyEmpty';
import { ProxyGroupList } from './ProxyGroupList';
import { ProxyNodeMenu, ProxyNodeMenuState } from './ProxyNodeMenu';
import { ProxySkeleton } from './ProxySkeleton';
import { ProxyToolbar } from './ProxyToolbar';
import { ProxyGroupView } from './ProxyView';

class ProxyAfterLayout extends FrameCallback {
  private action: () => void;

  constructor(action: () => void) {
    super();
    this.action = action;
  }

  onIdle(_timeLeftInNano: number): void { this.action(); }
}

// 标题要用同一个对象：每次重算 TabPage 参数时新建的 $r 会被当成标题变了，标题栏连同 ⋯ 菜单整块重建、菜单被删。
const PROXIES_TITLE: Resource = $r('app.string.tab_proxies');

@ComponentV2
export struct ProxiesPage {
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private insets: WindowInsets = windowInsets();
  @Param @Require scroller: Scroller;
  @Param topInset: number = 0;
  @Param visible: boolean = false;
  @Param profileId: string = '';
  @Param summary: ProfileSummary | undefined = undefined;
  @Param profileReady: boolean = false;
  @Param profileResolving: boolean = false;
  @Param online: boolean = false;
  @Param offlineWritable: boolean = false;
  @Event onScrollDirection: (down: boolean) => void = () => {};
  @Event onOpenProfiles: () => void = () => {};
  /** 系统返回时由宿主递增，搜索开着就先收起搜索。 */
  @Param closeSearchSignal: number = 0;
  @Event onSearchingChanged: (searching: boolean) => void = (_searching: boolean): void => {};
  @Local browser: ProxyBrowser = new ProxyBrowser();
  @Local link: Connection = connection;
  @Local general: GeneralSettingsState = generalSettingsState;
  @Local reduceMotion: boolean = true;
  @Local private nodeMenu: ProxyNodeMenuState = new ProxyNodeMenuState();
  @Local searchShown: boolean = false;
  @Local pageHeight: number = 0;
  private reductionListener: (enabled: boolean) => void = (enabled: boolean): void => {
    this.reduceMotion = enabled;
  };
  private availableWidth: number = 0;
  private rightScroller: Scroller = new Scroller();
  private rightBound: boolean = false;
  private rightActive: boolean = false;
  private leftAnchor?: ProxyScrollAnchor;
  private rightAnchor?: ProxyScrollAnchor;
  private reflowPending: boolean = false;
  private reflowVersion: number = 0;
  private scrollingDown: boolean = false;
  private savedProfile: string = '';
  private restoreListPending: boolean = true;
  private listOwner: string = '';

  aboutToAppear(): void {
    this.reduceMotion = accessibility.isAnimationReduceEnabledSync();
    accessibility.onAnimationReduceStateChange(this.reductionListener);
    if (!this.general.loaded) {
      this.general.load(this.getUIContext().getHostContext() as common.UIAbilityContext).catch((): void => {});
    }
    this.configureBrowser();
  }

  aboutToDisappear(): void {
    accessibility.offAnimationReduceStateChange(this.reductionListener);
    this.listOwner = '';
    this.rightBound = false;
    this.cancelReflow();
    this.browser.suspend();
  }

  @Monitor('visible', 'profileId', 'summary', 'profileReady', 'profileResolving', 'online', 'offlineWritable',
    'link.mode', 'link.bootId', 'link.coreReady', 'link.configRevision', 'general.saved')
  configureBrowser(): void {
    const transientEmpty = this.profileId === '' && this.profileResolving;
    if (!transientEmpty && this.savedProfile !== this.profileId) {
      this.savedProfile = this.profileId;
      this.cancelReflow();
      this.leftAnchor = undefined;
      this.rightAnchor = undefined;
      this.rightActive = false;
      this.restoreListPending = true;
      this.setSearchShown(false);
      if (this.browser.query !== '') {
        this.browser.setQuery('');
      }
    }
    this.browser.configure({
      context: this.getUIContext().getHostContext() as common.UIAbilityContext,
      profile: this.profileId, summary: this.summary, ready: this.profileReady, visible: this.visible,
      online: this.link.coreReady, offlineWritable: this.offlineWritable,
      bootId: this.link.bootId, mode: this.link.mode === '' ? 'rule' : this.link.mode,
      configRevision: this.link.configRevision,
      picker: false, initialGroup: '',
      defaultTestUrl: generalTestUrl(this.general.saved),
      resolving: this.profileResolving
    });
  }

  private toast(message: Resource): void {
    if (!this.visible || this.profileId === '') {
      return;
    }
    showProxyToast(this.getUIContext(), message);
  }

  @Monitor('browser.notice', 'browser.noticeVersion')
  showNotice(): void {
    if (this.browser.notice !== '') {
      this.toast(proxyNoticeLabel(this.browser.notice));
    }
  }

  @Monitor('browser.loadError')
  showLoadError(): void {
    if (this.browser.loadError && this.browser.stale) {
      this.toast($r('app.string.proxy_stale'));
    }
  }

  @Monitor('browser.appearance.error')
  showPreferenceError(): void {
    if (this.browser.preferenceError) {
      this.toast($r('app.string.proxy_preferences_failed'));
    }
  }

  @Monitor('browser.appearance.style')
  applyStyle(): void {
    this.restoreListPending = true;
    this.restoreListScroll();
    this.resizeNodes();
  }

  @Monitor('browser.query')
  resetSearchScroll(): void {
    this.cancelReflow();
    this.restoreListPending = true;
    this.restoreListScroll();
  }

  private restoreOffset(lane: ProxyLane, scroller: Scroller): void {
    const y = this.browser.query.trim() === '' ? lane.offsets.get(this.profileId) ?? 0 : 0;
    scroller.scrollTo({ xOffset: 0, yOffset: y, animation: false });
  }

  @Monitor('browser.groups', 'visible')
  restoreListScroll(): void {
    if (this.restoreListPending && this.visible && !this.reflowPending &&
      this.browser.groups.length > 0 && this.listOwner === 'groups') {
      this.restoreListPending = false;
      this.restoreOffset(this.browser.primary, this.scroller);
      if (this.rightBound) { this.restoreOffset(this.browser.secondary, this.rightScroller); }
    }
  }

  private rightReady(): void {
    this.rightBound = true;
    if (!this.reflowPending && this.visible) { this.restoreOffset(this.browser.secondary, this.rightScroller); }
  }

  private listReady(owner: string): void {
    this.listOwner = owner;
    this.restoreListScroll();
  }

  private listRelease(owner: string): void {
    if (this.listOwner === owner) {
      this.listOwner = '';
      this.restoreListPending = true;
    }
  }

  private interact(right: boolean): void {
    this.cancelReflow();
    this.rightActive = right;
  }

  private didScroll(offset: number, source: ScrollSource, right: boolean = false): void {
    if (right ? !this.rightBound : this.listOwner === '') { return; }
    if (source === ScrollSource.DRAG || source === ScrollSource.SCROLL_BAR || source === ScrollSource.OTHER_USER_INPUT) {
      this.interact(right);
    }
    const current = (right ? this.rightScroller : this.scroller).currentOffset().yOffset;
    if (!this.reflowPending && this.browser.query.trim() === '' && (right || this.listOwner === 'groups')) {
      const lane = right ? this.browser.secondary : this.browser.primary;
      lane.offsets.set(this.profileId, Math.max(0, current + offset));
    }
    if (!this.visible || source === ScrollSource.EDGE_EFFECT) {
      return;
    }
    let down = this.scrollingDown;
    if (current <= 0 && offset <= 0) {
      down = false;
    } else if ((source === ScrollSource.DRAG || source === ScrollSource.FLING) && Math.abs(offset) >= 2) {
      down = offset > 0;
    }
    if (down !== this.scrollingDown) {
      this.scrollingDown = down;
      this.onScrollDirection(down);
    }
  }

  private gutter(): number {
    return this.insets.wide ? PROXY_WIDE_GUTTER : PAGE_GUTTER;
  }

  private cancelReflow(): void {
    if (this.reflowPending) {
      this.reflowPending = false;
      this.reflowVersion++;
    }
  }

  private capture(lane: ProxyLane, scroller: Scroller, notice: number): ProxyScrollAnchor | undefined {
    if (lane.totalCount() === 0) { return undefined; }
    const y = this.contentInset();
    const x = PROXY_WIDE_GUTTER + 1;
    let index = scroller.getItemIndex(x, y);
    if (index < 0) { index = scroller.getItemIndex(x, y + PROXY_GROUP_GAP + 1); }
    if (index < notice || index - notice >= lane.totalCount()) { return undefined; }
    const rect = scroller.getItemRect(index);
    if (rect.height <= 0) { return undefined; }
    return new ProxyScrollAnchor(lane.getData(index - notice), y - rect.y, proxyTextScale(this.getUIContext()));
  }

  private capturePositions(): void {
    if (this.reflowPending || this.listOwner !== 'groups') { return; }
    const anchor = this.capture(this.browser.primary, this.scroller, this.link.mode === 'direct' ? 1 : 0);
    if (this.browser.split) {
      this.leftAnchor = anchor;
      if (this.rightBound) { this.rightAnchor = this.capture(this.browser.secondary, this.rightScroller, 0); }
    } else {
      // 单列里的当前组可能落在右栏。另一栏仍回到上次双栏时的位置。
      const index = this.browser.groups.findIndex((group: ProxyGroupView): boolean => group.key === anchor?.groupKey);
      this.rightActive = index >= Math.ceil(this.browser.groups.length / 2);
      if (this.rightActive) { this.rightAnchor = anchor; } else { this.leftAnchor = anchor; }
    }
    this.reflowPending = true;
  }

  private restoreAnchor(lane: ProxyLane, scroller: Scroller, anchor: ProxyScrollAnchor | undefined, notice: number): void {
    if (anchor === undefined) {
      if (this.browser.split && lane === this.browser.primary && this.rightActive) {
        scroller.scrollTo({ xOffset: 0, yOffset: 0, animation: false });
      } else {
        this.restoreOffset(lane, scroller);
      }
      return;
    }
    const index = lane.values().findIndex((group: ProxyGroupView): boolean => group.key === anchor.groupKey);
    if (index < 0) { return; }
    const delta = anchor.offsetIn(lane.getData(index), proxyTextScale(this.getUIContext()));
    scroller.scrollToIndex(index + notice, false, ScrollAlign.START, { extraOffset: LengthMetrics.vp(delta) });
  }

  @Monitor('insets.wide', 'insets.large')
  resizeNodes(): void {
    const inner = this.availableWidth - this.gutter() * 2;
    // 手机保留原有节点区宽度口径。大屏以组卡外框计列数，实测页面宽度已扣除固定导航栏。
    const width = this.insets.large ? (inner - PROXY_LANE_GAP) / 2 : this.insets.wide ? inner : inner - 20;
    if (!this.browser.resize(width, this.insets.large, (): void => this.capturePositions()) || !this.reflowPending) {
      return;
    }
    const version = ++this.reflowVersion;
    this.getUIContext().postFrameCallback(new ProxyAfterLayout((): void => {
      if (version !== this.reflowVersion) { return; }
      this.reflowPending = false;
      if (this.listOwner !== 'groups') { return; }
      const anchor = !this.browser.split && this.rightActive ? this.rightAnchor : this.leftAnchor;
      this.restoreAnchor(this.browser.primary, this.scroller, anchor, this.link.mode === 'direct' ? 1 : 0);
      if (this.browser.split && this.rightBound) {
        this.restoreAnchor(this.browser.secondary, this.rightScroller, this.rightAnchor, 0);
      }
    }));
  }

  private motionEnabled(): boolean {
    return this.visible && !this.reduceMotion;
  }

  @Builder
  private titleToolbar() {
    ProxyToolbar({
      browser: this.browser, gutter: this.gutter(),
      active: this.visible,
      motionEnabled: !this.reduceMotion,
      searching: this.searchShown,
      onSearch: (shown: boolean): void => this.showSearch(shown)
    })
  }

  private emptyKind(): ProxyEmptyKind {
    if (this.profileId === '') {
      return 'noProfile';
    }
    if (this.browser.query.trim() !== '') {
      return 'noMatch';
    }
    if (!this.link.coreReady) {
      return 'coreIdle';
    }
    return this.browser.loadError ? 'failed' : 'noGroups';
  }

  private async useRuleMode(): Promise<void> {
    try {
      await this.link.changeMode('rule');
      this.toast($r('app.string.proxy_rule_switched'));
    } catch (e) {
      this.toast($r('app.string.dash_mode_failed'));
    }
  }

  @Monitor('closeSearchSignal')
  closeSearchOnBack(): void {
    if (this.searchShown) {
      this.showSearch(false);
    }
  }

  private setSearchShown(shown: boolean): void {
    if (this.searchShown !== shown) {
      this.searchShown = shown;
      this.onSearchingChanged(shown);
    }
  }

  private showSearch(shown: boolean): void {
    this.setSearchShown(shown);
    if (!shown && this.browser.query !== '') {
      this.browser.setQuery('');
    }
  }

  private contentInset(): number {
    return this.topInset + TAB_HEADER_HEIGHT;
  }

  private showingSkeleton(): boolean {
    return !this.browser.loadError && (
      this.browser.loading ||
      (this.profileId === '' && this.profileResolving) ||
      (this.profileId !== '' && (!this.browser.settled || !this.profileReady))
    );
  }

  private emptyBottomInset(): number {
    return this.appStyle.floating ? FLOATING_BAR_INSET : 16;
  }

  @Builder
  private pageContent() {
    Stack({ alignContent: Alignment.Top }) {
    Column() {
      if (this.browser.groups.length === 0) {
        List({ scroller: this.scroller }) {
          ListItem() {
            if (this.showingSkeleton()) {
              Row({ space: PROXY_LANE_GAP }) {
                ProxySkeleton({ motionEnabled: this.motionEnabled() }).layoutWeight(1)
                if (this.insets.large) {
                  ProxySkeleton({ motionEnabled: this.motionEnabled() }).layoutWeight(1)
                }
              }
              .width('100%')
            } else {
              Column() {
                ProxyEmpty({
                  kind: this.emptyKind(), motion: this.motionEnabled(),
                  available: !this.link.coreStarting,
                  onProfiles: (): void => this.onOpenProfiles(),
                  onStart: (): void => { this.browser.startCore(); },
                  onRetry: (): void => { this.browser.refresh(); }
                })
              }
              .width('100%')
              .height('100%')
              .padding({ top: this.contentInset(), bottom: this.emptyBottomInset() })
            }
          }
        }
        .layoutWeight(1)
        .width('100%')
        .padding({ left: this.gutter(), right: this.gutter() })
        .safeAreaPadding({ top: this.showingSkeleton() ? this.contentInset() : 0 })
        .contentStartOffset(0)
        .contentEndOffset(this.showingSkeleton() ? this.emptyBottomInset() : 0)
        .clipContent(ContentClipMode.BOUNDARY)
        .enableScrollInteraction(this.showingSkeleton())
        .edgeEffect(this.showingSkeleton() ? EdgeEffect.Spring : EdgeEffect.None)
        .onWillScroll((offset: number, _state: ScrollState, source: ScrollSource): void => {
          if (this.listOwner === 'empty') { this.didScroll(offset, source); }
        })
        .onAppear((): void => this.listReady('empty'))
        .onDisAppear((): void => this.listRelease('empty'))
      } else {
        Row() {
          ProxyGroupList({
            browser: this.browser, lane: this.browser.primary, scroller: this.scroller, active: this.visible,
            gutter: this.gutter(), onInteract: (): void => this.interact(false),
            contentInset: this.contentInset(),
            showDirectMode: this.link.mode === 'direct',
            modeBusy: this.link.modePending || this.link.busy,
            onRuleMode: (): void => { this.useRuleMode(); },
            motionEnabled: !this.reduceMotion,
            onNodeActions: (group: string, node: string): void => { this.nodeMenu.open(this.browser, group, node); },
            onScrollerReady: (): void => this.listReady('groups'),
            onScrollerRelease: (): void => this.listRelease('groups'),
            onListScroll: (offset: number, source: ScrollSource) => this.didScroll(offset, source)
          })
            .layoutWeight(1)
          if (this.browser.split) {
            ProxyGroupList({
              browser: this.browser, lane: this.browser.secondary, scroller: this.rightScroller, active: this.visible,
              gutter: this.gutter(), onInteract: (): void => this.interact(true),
              contentInset: this.contentInset(), motionEnabled: !this.reduceMotion,
              onNodeActions: (group: string, node: string): void => { this.nodeMenu.open(this.browser, group, node); },
              onScrollerReady: (): void => this.rightReady(),
              onScrollerRelease: (): void => { this.rightBound = false; },
              onListScroll: (offset: number, source: ScrollSource) => this.didScroll(offset, source, true)
            })
              .layoutWeight(1)
          }
        }
        .layoutWeight(1)
        .width('100%')
      }
    }
    .width('100%')
    .height('100%')
    }
    .width('100%')
    .height('100%')
    .onSizeChange((_before: SizeOptions, after: SizeOptions): void => {
      this.availableWidth = Number(after.width);
      this.pageHeight = Number(after.height);
      this.resizeNodes();
    })
  }

  build() {
    Column() {
      TabPage({
        title: PROXIES_TITLE,
        scroller: this.scroller,
        secondaryScroller: this.browser.split && this.browser.groups.length > 0 ? this.rightScroller : undefined,
        topInset: this.topInset,
        contentOwnsScroll: true,
        customTitle: true,
        titleContent: (): void => this.titleToolbar(),
        content: (): void => this.pageContent()
      })
      ProxyNodeMenu({ menu: this.nodeMenu, browser: this.browser, visible: this.visible, profileId: this.profileId })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.appStyle.palette.pageBackground)
  }
}
