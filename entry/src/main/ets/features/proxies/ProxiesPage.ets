import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { accessibility } from '@kit.AccessibilityKit';
import { common } from '@kit.AbilityKit';
import { Connection, connection } from '../../client/Connection';
import { GeneralSettingsState, generalSettingsState } from '../../client/GeneralSettings';
import { TabPage } from '../../components/TabPage';
import { FLOATING_BAR_INSET, PAGE_GUTTER, TAB_HEADER_HEIGHT } from '../../components/Theme';
import { generalTestUrl } from '../../shared/GeneralSettings';
import { proxyNoticeLabel, showProxyToast } from './ProxyNotice';
import { ProfileSummary } from '../../shared/profiles/Summary';
import { ProxyBrowser } from './Proxies';
import { ProxyEmpty, ProxyEmptyKind } from './ProxyEmpty';
import { ProxyGroupList } from './ProxyGroupList';
import { ProxyNodeMenu, ProxyNodeMenuState } from './ProxyNodeMenu';
import { ProxySkeleton } from './ProxySkeleton';
import { ProxyNoticeState } from './ProxyStateCard';
import { ProxyToolbar } from './ProxyToolbar';

@ComponentV2
export struct ProxiesPage {
  @Local private appStyle: AppearanceState = appAppearance;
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
    this.browser.suspend();
  }

  @Monitor('visible', 'profileId', 'summary', 'profileReady', 'profileResolving', 'online', 'offlineWritable',
    'link.mode', 'link.bootId', 'link.coreReady', 'link.configRevision', 'general.saved')
  configureBrowser(): void {
    const transientEmpty = this.profileId === '' && this.profileResolving;
    if (!transientEmpty && this.savedProfile !== this.profileId) {
      this.savedProfile = this.profileId;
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

  @Monitor('browser.groups')
  restoreListScroll(): void {
    if (this.restoreListPending && this.visible &&
      this.browser.groups.length > 0 && this.listOwner === 'groups') {
      this.restoreListPending = false;
      this.scroller.scrollTo({ xOffset: 0, yOffset: this.browser.listOffsets.get(this.profileId) ?? 0, animation: false });
    }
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

  private didScroll(offset: number, source: ScrollSource): void {
    if (this.listOwner === '') {
      return;
    }
    if (this.listOwner === 'groups') {
      this.browser.listOffsets.set(this.profileId, Math.max(0, this.scroller.currentOffset().yOffset + offset));
    }
    if (!this.visible || source === ScrollSource.EDGE_EFFECT) {
      return;
    }
    let down = this.scrollingDown;
    if (this.scroller.currentOffset().yOffset <= 0 && offset <= 0) {
      down = false;
    } else if ((source === ScrollSource.DRAG || source === ScrollSource.FLING) && Math.abs(offset) >= 2) {
      down = offset > 0;
    }
    if (down !== this.scrollingDown) {
      this.scrollingDown = down;
      this.onScrollDirection(down);
    }
  }

  private resizeNodes(): void {
    if (this.availableWidth > 0) {
      this.browser.resize(this.availableWidth - PAGE_GUTTER * 2 - 20);
    }
  }

  private motionEnabled(): boolean {
    return this.visible && !this.reduceMotion;
  }

  @Builder
  private titleToolbar() {
    ProxyToolbar({
      browser: this.browser,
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

  // 直连模式优先说明；否则只在没连接、但选择仍能保存时提示。
  private noticeState(): ProxyNoticeState {
    if (this.link.mode === 'direct') {
      return 'direct';
    }
    return !this.link.connected && !this.link.busy && !this.link.coreStarting &&
      (this.browser.online || this.browser.offlineWritable) ? 'offline' : '';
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

  @Builder
  private pageContent() {
    Stack({ alignContent: Alignment.Top }) {
    Column() {
      if (this.browser.groups.length === 0) {
        List({ scroller: this.scroller }) {
          ListItem() {
            if (!this.browser.loadError && (
              this.browser.loading ||
              (this.profileId === '' && this.profileResolving) ||
              (this.profileId !== '' && (!this.browser.settled || !this.profileReady))
            )) {
              ProxySkeleton({ motionEnabled: this.motionEnabled() })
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
              .height(Math.max(0, this.pageHeight - this.contentInset()))
            }
          }
        }
        .layoutWeight(1)
        .width('100%')
        .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER })
        .safeAreaPadding({ top: this.contentInset() })
        .contentStartOffset(0)
        .contentEndOffset((this.appStyle.floating ? FLOATING_BAR_INSET : 16))
        .clipContent(ContentClipMode.BOUNDARY)
        .edgeEffect(EdgeEffect.Spring)
        .onWillScroll((offset: number, _state: ScrollState, source: ScrollSource): void => {
          if (this.listOwner === 'empty') { this.didScroll(offset, source); }
        })
        .onAppear((): void => this.listReady('empty'))
        .onDisAppear((): void => this.listRelease('empty'))
      } else {
        ProxyGroupList({
          browser: this.browser, scroller: this.scroller, active: this.visible,
          contentInset: this.contentInset(),
          notice: this.noticeState(),
          modeBusy: this.link.modePending || this.link.busy,
          onRuleMode: (): void => { this.useRuleMode(); },
          motionEnabled: !this.reduceMotion,
          onNodeActions: (group: string, node: string): void => { this.nodeMenu.open(this.browser, group, node); },
          onScrollerReady: (): void => this.listReady('groups'),
          onScrollerRelease: (): void => this.listRelease('groups'),
          onListScroll: (offset: number, source: ScrollSource) => this.didScroll(offset, source)
        })
          .layoutWeight(1)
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
        title: $r('app.string.tab_proxies'),
        scroller: this.scroller,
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
