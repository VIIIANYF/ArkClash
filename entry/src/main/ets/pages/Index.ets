import { dashboardSettings } from '../features/home/DashboardSettings';
import { BackupPage } from '../features/backup/BackupPage';
import { CloudRestoreSheet } from '../features/backup/CloudRestoreSheet';
import { applyBackupPreferences } from '../client/BackupPreferences';
import { CloudBackupState, cloudBackupState } from '../client/CloudBackup';
import { clearVpnNetworkSettingsCache } from '../client/VpnNetworkSettings';
import { GeneralPage } from '../features/tools/GeneralPage';
import { LogsPage } from '../features/tools/LogsPage';
import { common } from '@kit.AbilityKit';
import { accessibility } from '@kit.AccessibilityKit';
import { AppStorageV2, ComponentContent } from '@kit.ArkUI';
import { HdsBarStyle, HdsTabs, HdsTabsAttribute, HdsTabsBarChangeMode, HdsAnimationMode, HdsTabsController,
  HdsTabsFloatingStyle } from '@kit.UIDesignKit';
import { appUpdateState } from '../client/AppUpdate';
import { backgroundKeep } from '../client/BackgroundKeep';
import { connection, Connection } from '../client/Connection';
import { DiagnosticFeedTarget } from '../client/Diagnostics';
import { generalSettingsState } from '../client/GeneralSettings';
import { traffic } from '../client/Traffic';
import { AppearanceState, appAppearance } from '../components/AppearanceState';
import { AppLauncherIconState, appLauncherIcon } from '../components/AppLauncherIcon';
import { INTERACTIVE_FRAME_RATE } from '../components/Motion';
import {
  ROW_EXPAND_TIMEOUT_MS, RowCornerRadii, RowExpandController, RowExpandLayer, RowExpandRect, RowExpandStyle, destinationMask,
  isRectVisibleInHost, measureRowRect
} from '../components/RowExpandTransition';
import {
  DOCKED_BAR_HEIGHT, FLOATING_BAR_HEIGHT, FLOATING_BAR_MARGIN, TAB_LABEL_SIZE, hdsGlass
} from '../components/Theme';
import { ConnectionBar } from '../features/home/ConnectionBar';
import { ProfileStore } from '../features/profiles/Profiles';
import { ProfilesPage } from '../features/profiles/ProfilesPage';
import { ProfileImportSheet } from '../features/profiles/ProfileImportSheet';
import { ProfileInstallInbox } from './ProfileInstallInbox';
import { ProxyAlertLink, proxyAlertLink } from './ProxyAlertLink';
import { ProxiesPage } from '../features/proxies/ProxiesPage';
import { AboutPage } from '../features/tools/AboutPage';
import { ContributorsPage } from '../features/tools/ContributorsPage';
import { AccessControlPage } from '../features/tools/AccessControlPage';
import { ExtensionsPage } from '../features/tools/ExtensionsPage';
import { LanSharingPage } from '../features/tools/LanSharingPage';
import { NetworkPage } from '../features/tools/NetworkPage';
import { RunPage } from '../features/tools/RunPage';
import { SpeedSubscriptionPage } from '../features/tools/SpeedSubscriptionPage';
import { ThemePage } from '../features/tools/ThemePage';
import { ToolGroup, ToolRowGhost, ToolRowOrigin, ToolsEntry, toolGroupEntries, toolRowCorners } from '../features/tools/ToolRowMeta';
import { ToolRoute } from '../features/tools/ToolRoutes';
import { ToolsPage } from '../features/tools/ToolsPage';
import { KernelResourcesPage } from '../features/resources/KernelResourcesPage';
import { ResourcesPage, ResourcesScope } from '../features/resources/ResourcesPage';
import { ConnectionsPage } from '../features/tools/ConnectionsPage';
import { RequestFeed } from '../features/tools/RecordLogic';
import { DnsPage } from '../features/tools/DnsPage';
import { DnsOverridesPage } from '../features/tools/DnsOverridesPage';
import { ProfileExtensionPage } from '../features/profiles/ProfileExtensionPage';
import { markPendingToolRoot, ToolDetailStack } from '../components/ScrollDestination';
import { image } from '@kit.ImageKit';
import { ScriptEditorPage } from '../features/profiles/ScriptEditorPage';
import { LocalProxiesPage } from '../features/profiles/LocalProxiesPage';
import { ScriptsPage } from '../features/profiles/ScriptsPage';
import { AddedRulesPage } from '../features/tools/AddedRulesPage';
import { RuleSetsPage } from '../features/tools/RuleSetsPage';
import { RuleTestPage } from '../features/tools/RuleTestPage';
import { TrafficStatsPage } from '../features/tools/TrafficStatsPage';
import { ProxyFiltersPage } from '../features/tools/ProxyFiltersPage';
import { IconSetPreviewPage, IconSetsPage } from '../features/tools/IconSetsPage';
import { AppIcon } from '../components/AppIcon';
import { adaptiveSheet, WindowInsets, windowInsets } from '../components/WindowInsets';
import {
  CONNECTION_TILE_CORNERS, ConnectionTileGhost, connectionTileId, connectionTileStyle
} from '../features/home/DashboardConnections';
import { DashboardTab } from './DashboardTab';
import { PipKeepHost } from './PipKeepHost';
import lazy { syncDesktopWidgets } from './DesktopWidgets';

enum Tab {
  Home,
  Proxies,
  Profiles,
  Tools
}

interface IconSetRouteArgument {
  id: string;
}

interface ScriptRouteArgument { id: string; }

interface ConnectionsRouteArgument {
  feed?: RequestFeed;
  query?: string;
}

interface LogsRouteArgument {
  initialView?: string;
}

interface ResourcesRouteArgument {
  scope?: ResourcesScope;
}

interface RuleTestRouteArgument {
  target?: string;
}

interface RootOrigin extends ToolRowOrigin {
  tile?: DiagnosticFeedTarget;
}

interface ActiveToolOrigin {
  destId: string;
  origin: RootOrigin;
}

const TRANSITION_HOST_ID = 'main_transition_host';

// 横向悬浮栏由 HDS 同步计算背景和页签宽度，显式设为 100% 会让背景偏出窗口。
class TabBarWidth implements AttributeModifier<HdsTabsAttribute> {
  private readonly rail: boolean;

  constructor(rail: boolean) {
    this.rail = rail;
  }

  applyNormalAttribute(tabs: HdsTabsAttribute): void {
    if (this.rail) {
      tabs.barWidth(88);
      // 侧边导轨用 Scrollable + ALWAYS_CENTER 紧缩居中，避免四个页签被拉满整屏高度均匀分散。
      tabs.barMode(BarMode.Scrollable, { nonScrollableLayoutStyle: LayoutStyle.ALWAYS_CENTER });
    } else {
      tabs.barMode(BarMode.Fixed);
    }
  }
}

const RAIL_WIDTH = new TabBarWidth(true);
const AUTO_WIDTH = new TabBarWidth(false);
const PRELOAD_ORDER: number[] = [Tab.Proxies, Tab.Profiles, Tab.Tools];
const INITIAL_PRELOAD_DELAY_MS = 350;
const STAGGER_PRELOAD_DELAY_MS = 550;

/**
 * 顶层页签壳层状态：独立于 Index 宿主视图树，避免切页、底栏高亮或搜索态变化触发 Index 整树重建。
 */
@ObservedV2
class MainTabShell {
  /** 各页签是否已落定激活：拆成独立布尔字段，切页时只通知离开与进入的两个页签宿主，避免无关页签重建。 */
  @Trace homeActive: boolean = true;
  @Trace proxiesActive: boolean = false;
  @Trace profilesActive: boolean = false;
  @Trace toolsActive: boolean = false;
  /** 底栏各页签即时高亮态：点击起手只刷新失焦与获焦两个按钮，不唤醒其余页签按钮。 */
  @Trace homeSelected: boolean = true;
  @Trace proxiesSelected: boolean = false;
  @Trace profilesSelected: boolean = false;
  @Trace toolsSelected: boolean = false;
  /** 代理页尚未预热且正在滑入时提前唤醒加载。 */
  @Trace enteringProxies: boolean = false;
  @Trace tabAlpha: number = 1;
  @Trace foreground: boolean = true;
  @Trace mainVisible: boolean = true;
  @Trace toolsListVisible: boolean = true;
  @Trace toolSelection: string = '';
  @Trace homeEditing: boolean = false;
  @Trace closeEditSignal: number = 0;
  @Trace closeProxySearchSignal: number = 0;
  @Trace closeToolsSearchSignal: number = 0;
  @Trace miniBarExpanded: boolean = false;
  @Trace reduceMotion: boolean = true;
  /** 非观测记录当前已落定页签，供切页去重与动画起手判断使用。 */
  activeTab: number = Tab.Home;

  setSelected(index: number): void {
    const home = index === Tab.Home;
    const proxies = index === Tab.Proxies;
    const profiles = index === Tab.Profiles;
    const tools = index === Tab.Tools;
    if (this.homeSelected !== home) { this.homeSelected = home; }
    if (this.proxiesSelected !== proxies) { this.proxiesSelected = proxies; }
    if (this.profilesSelected !== profiles) { this.profilesSelected = profiles; }
    if (this.toolsSelected !== tools) { this.toolsSelected = tools; }
  }

  setActive(index: number): void {
    this.activeTab = index;
    const home = index === Tab.Home;
    const proxies = index === Tab.Proxies;
    const profiles = index === Tab.Profiles;
    const tools = index === Tab.Tools;
    if (this.homeActive !== home) { this.homeActive = home; }
    if (this.proxiesActive !== proxies) { this.proxiesActive = proxies; }
    if (this.profilesActive !== profiles) { this.profilesActive = profiles; }
    if (this.toolsActive !== tools) { this.toolsActive = tools; }
  }

  isSelected(index: number): boolean {
    if (index === Tab.Home) { return this.homeSelected; }
    if (index === Tab.Proxies) { return this.proxiesSelected; }
    if (index === Tab.Profiles) { return this.profilesSelected; }
    return this.toolsSelected;
  }
}

interface MainTabItemArgs {
  shell: MainTabShell;
  icon: string;
  label: Resource;
  index: Tab;
}

@Builder
function mainTabItem(args: MainTabItemArgs) {
  MainTabBarItem({ shell: args.shell, icon: args.icon, label: args.label, index: args.index })
}

function useTabRail(insets: WindowInsets, style: AppearanceState): boolean {
  return insets.large && !style.floating;
}

@ComponentV2
struct MainTabBarItem {
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private launcherIcon: AppLauncherIconState = appLauncherIcon;
  @Param @Require shell: MainTabShell;
  @Param @Require icon: string;
  @Param @Require label: Resource;
  @Param @Require index: number;
  @Local private insets: WindowInsets = windowInsets();

  build() {
    Column({ space: 3 }) {
      AppIcon({
        name: this.icon, iconSize: 24, solid: this.shell.isSelected(this.index),
        iconColor: this.shell.isSelected(this.index) ? this.appStyle.palette.brand : $r('sys.color.font_secondary')
      })
      Text(this.label)
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(TAB_LABEL_SIZE)
        .fontWeight(600)
        .fontColor(this.shell.isSelected(this.index) ? this.appStyle.palette.brand : $r('sys.color.font_secondary'))
    }
    .justifyContent(FlexAlign.Center)
    .width('100%')
    .height(useTabRail(this.insets, this.appStyle) ? 72 : '100%')
  }
}

@ComponentV2
struct HomeTabHost {
  @Param @Require shell: MainTabShell;
  @Param @Require profiles: ProfileStore;
  @Param @Require scroller: Scroller;
  @Param topInset: number = 0;
  @Event onEditingChanged: (editing: boolean) => void = (): void => {};
  @Event onOpenProfiles: () => void = (): void => {};
  @Event onOpenResources: () => void = (): void => {};
  @Event onOpenDiagnostic: (target: DiagnosticFeedTarget, fromCard: boolean) => void = (): void => {};

  build() {
    Column() {
      DashboardTab({
        store: this.profiles, scroller: this.scroller, topInset: this.topInset,
        visible: this.shell.homeActive && this.shell.foreground && this.shell.mainVisible,
        closeEditSignal: this.shell.closeEditSignal,
        onEditingChanged: this.onEditingChanged,
        onOpenProfiles: this.onOpenProfiles,
        onOpenResources: this.onOpenResources,
        onOpenDiagnostic: this.onOpenDiagnostic
      })
    }
    .width('100%')
    .height('100%')
    .opacity(this.shell.tabAlpha)
  }
}

@ComponentV2
struct ProxiesTabHost {
  @Param @Require shell: MainTabShell;
  @Param @Require profiles: ProfileStore;
  @Param @Require scroller: Scroller;
  @Param topInset: number = 0;
  @Local private conn: Connection = connection;
  @Event onOpenProfiles: () => void = (): void => {};
  @Event onScrollDirection: (down: boolean) => void = (): void => {};
  @Event onSearchingChanged: (searching: boolean) => void = (): void => {};

  private profileResolving(): boolean {
    if (!this.profiles.loaded) {
      return true;
    }
    return this.profiles.coreReady && this.profiles.running === '' &&
      this.profiles.current !== '' && this.profiles.applyError === '';
  }

  build() {
    Column() {
      ProxiesPage({
        scroller: this.scroller,
        topInset: this.topInset,
        visible: this.shell.foreground && (this.shell.proxiesActive || this.shell.enteringProxies),
        profileId: this.profiles.active()?.id ?? '',
        profileReady: this.profiles.ready && (this.conn.coreReady || !this.profiles.summaryPending),
        profileResolving: this.profileResolving(),
        summary: this.profiles.summary,
        online: this.conn.coreReady,
        offlineWritable: this.conn.offlineWritable,
        onOpenProfiles: this.onOpenProfiles,
        onScrollDirection: this.onScrollDirection,
        closeSearchSignal: this.shell.closeProxySearchSignal,
        onSearchingChanged: this.onSearchingChanged
      })
    }
    .width('100%')
    .height('100%')
    .opacity(this.shell.tabAlpha)
  }
}

@ComponentV2
struct ProfilesTabHost {
  @Param @Require shell: MainTabShell;
  @Param @Require profiles: ProfileStore;
  @Param @Require scroller: Scroller;
  @Param topInset: number = 0;
  @Event onScrollDirection: (down: boolean) => void = (): void => {};
  @Event onExtension: (profile: string) => void = (): void => {};

  build() {
    Column() {
      ProfilesPage({
        scroller: this.scroller,
        onScrollDirection: this.onScrollDirection,
        store: this.profiles,
        topInset: this.topInset,
        visible: this.shell.foreground && this.shell.profilesActive,
        reduceMotion: this.shell.reduceMotion,
        onExtension: this.onExtension
      })
    }
    .width('100%')
    .height('100%')
    .opacity(this.shell.tabAlpha)
  }
}

@ComponentV2
struct ToolsTabHost {
  @Param @Require shell: MainTabShell;
  @Param @Require rowTransition: RowExpandController;
  @Local private insets: WindowInsets = windowInsets();
  @Param @Require scroller: Scroller;
  @Param topInset: number = 0;
  @Param transitionHostId: string = '';
  @Event onScrollDirection: (down: boolean) => void = (): void => {};
  @Event onSearchingChanged: (searching: boolean) => void = (): void => {};
  @Event onOpen: (route: ToolRoute, origin?: ToolRowOrigin) => void = (): void => {};

  build() {
    Column() {
      ToolsPage({
        scroller: this.scroller,
        onScrollDirection: this.onScrollDirection,
        topInset: this.topInset,
        // 行展开/收回动画期间工具页仍露在屏幕外侧，延后退订避免「连接」等实时数值在首帧突然消失。
        visible: this.shell.toolsActive && this.shell.foreground &&
          ((this.shell.mainVisible && this.shell.toolsListVisible) || this.rowTransition.active),
        selectedRoute: this.insets.wide ? this.shell.toolSelection : '',
        reduceMotion: this.shell.reduceMotion,
        transitionHostId: this.transitionHostId,
        closeSearchSignal: this.shell.closeToolsSearchSignal,
        onSearchingChanged: this.onSearchingChanged,
        onOpen: this.onOpen
      })
    }
    .width('100%')
    .height('100%')
    .opacity(this.shell.tabAlpha)
  }
}

@ComponentV2
struct MiniBarHost {
  @Param @Require shell: MainTabShell;
  @Param @Require profiles: ProfileStore;
  @Event onOpen: () => void = (): void => {};

  build() {
    ConnectionBar({
      expanded: this.shell.miniBarExpanded,
      visible: this.shell.foreground && this.shell.mainVisible,
      profileId: this.profiles.active()?.id ?? '',
      motionEnabled: !this.shell.reduceMotion,
      onOpen: this.onOpen
    })
  }
}

@Entry
@ComponentV2
struct Index {
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private launcherIcon: AppLauncherIconState = appLauncherIcon;
  @Local private shell: MainTabShell = new MainTabShell();
  @Local stack: NavPathStack = new NavPathStack();
  @Local private toolStack: ToolDetailStack = new ToolDetailStack();
  @Local private previousLayout: image.PixelMap | undefined = undefined;
  @Local private layoutAlpha: number = 0;
  private layoutGeneration: number = 0;
  private defaultTool: boolean = false;
  @Local profiles: ProfileStore = new ProfileStore();
  @Local private proxyAlert: ProxyAlertLink = proxyAlertLink;
  @Local private installInbox: ProfileInstallInbox = AppStorageV2.connect(ProfileInstallInbox,
    () => new ProfileInstallInbox())!;
  @Local private installSource: string = '';
  @Local private installShown: boolean = false;
  @Local private installingProfile: boolean = false;
  @Local private cloudBackup: CloudBackupState = cloudBackupState;
  @Local private cloudRestoreShown: boolean = false;
  @Local private cloudRestoring: boolean = false;
  @Local conn: Connection = connection;
  @Local insets: WindowInsets = windowInsets();
  @Local private rowTransition: RowExpandController = new RowExpandController();
  @Local private ghostOrigin: RootOrigin | undefined = undefined;
  @Local private ghostStyle: RowExpandStyle | undefined = undefined;
  // 非观测字段记录当前页签：避免切页反推 Index 重建，主题/窗口重建时又能把真实页签传给 HdsTabs。
  private currentTab: number = Tab.Home;
  private proxySearching: boolean = false;
  private toolsSearching: boolean = false;
  private pendingToolOrigin: RootOrigin | undefined = undefined;
  private activeRootOrigin: ActiveToolOrigin | undefined = undefined;
  private reductionListener: (enabled: boolean) => void = (enabled: boolean): void => {
    this.shell.reduceMotion = enabled;
    if (enabled) {
      this.clearLayout();
      if (this.shell.tabAlpha !== 1) {
        this.getUIContext().animateTo({ duration: 0 }, () => { this.shell.tabAlpha = 1; });
      }
      this.pendingToolOrigin = undefined;
      this.rowTransition.cancelImmediately();
      this.setGhost(undefined);
    }
  };
  private tabs: HdsTabsController = new HdsTabsController();
  // 页签内容预加载时，原生 Tabs 会重新调用 tabBar 的构建函数。每个按钮独立持有节点，避免图标和文字短暂消失。
  private readonly tabItems: ComponentContent<MainTabItemArgs>[] = [];
  // 每个页签一个 Scroller，绑定给 HdsTabs：首页之外的页面滚动时页签栏收起、连接条展开。
  private scrollers: Scroller[] = [new Scroller(), new ListScroller(), new ListScroller(), new Scroller()];
  private context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
  private warmRequested: boolean = false;
  private readonly preloadedTabs: Set<number> = new Set<number>([Tab.Home]);
  private preloadTimer: number = -1;
  private pipHost?: PipKeepHost;
  @Local private density: number = this.getUIContext().vp2px(1);
  @Local private connectionsSheetShown: boolean = false;

  // 只改变窗口密度时物理宽高不变，windowSizeChange 和 onSizeChange 都可能不触发。
  private readonly onDensityUpdate = (): void => {
    const ui = this.getUIContext();
    this.density = ui.vp2px(1);
    const host = ui.getComponentUtils().getRectangleById(TRANSITION_HOST_ID);
    if (host !== undefined) {
      this.insets.resize(ui.px2vp(host.size.width), ui.px2vp(host.size.height));
    }
  };

  aboutToAppear(): void {
    const ui = this.getUIContext();
    const itemBuilder = wrapBuilder(mainTabItem);
    const addItem = (index: Tab, icon: string, label: Resource): void => {
      this.tabItems[index] = new ComponentContent<MainTabItemArgs>(ui, itemBuilder, {
        shell: this.shell, index: index, icon: icon, label: label
      });
    };
    addItem(Tab.Home, 'dashboard', $r('app.string.tab_home'));
    addItem(Tab.Proxies, 'proxies', $r('app.string.tab_proxies'));
    addItem(Tab.Profiles, 'profiles', $r('app.string.tab_profiles'));
    addItem(Tab.Tools, 'tools', $r('app.string.tab_tools'));
    this.shell.reduceMotion = accessibility.isAnimationReduceEnabledSync();
    this.insets.beforeReflow = (): void => this.captureLayout();
    this.getUIContext().getUIObserver().on('densityUpdate', this.onDensityUpdate);
    this.toolStack.setInterception({ didShow: (): void => {
      this.shell.toolSelection = this.toolStack.getAllPathName()[0] ?? '';
      if (this.toolStack.size() !== 1) { this.defaultTool = false; }
    } });
    this.resetMiniBar();
    accessibility.onAnimationReduceStateChange(this.reductionListener);
    this.profiles.load(this.context);
    this.pipHost = new PipKeepHost(this.context, this.getUIContext());
    backgroundKeep.setPipHost(this.pipHost);
    this.conn.restore(this.context);
    applyBackupPreferences(this.context).then((changed: boolean): void => {
      if (changed) { this.backupChanged(); }
    }).catch((): void => {});
    this.conn.setDiagnosticsReceiverMounted(true);
    this.syncProfiles();
    this.scrollers.forEach((scroller: Scroller, index: number) => this.tabs.bindScroller(index, scroller));
  }

  aboutToDisappear(): void {
    this.insets.beforeReflow = undefined;
    this.getUIContext().getUIObserver().off('densityUpdate', this.onDensityUpdate);
    this.clearLayout();
    this.cancelPreload();
    this.tabItems.forEach((item: ComponentContent<MainTabItemArgs>): void => item.dispose());
    this.tabItems.length = 0;
    this.rowTransition.cancelImmediately();
    this.pendingToolOrigin = undefined;
    this.activeRootOrigin = undefined;
    this.setGhost(undefined);
    this.conn.setDiagnosticsReceiverMounted(false);
    this.shell.foreground = false;
    accessibility.offAnimationReduceStateChange(this.reductionListener);
    this.scrollers.forEach((scroller: Scroller) => this.tabs.unbindScroller(scroller));
    traffic.stop('shell');
    this.conn.observe(this.context, false);
    this.profiles.setForeground(false);
    this.installInbox.finish();
    this.cloudBackup.cancelStartupProbe();
    appUpdateState.setForeground(this.context, false);
    backgroundKeep.setPipHost(undefined);
    this.pipHost = undefined;
  }

  // 画中画状态卡由 BuilderNode 构建，不随系统深浅色、语言或应用图标切换自动刷新，需手动下发。
  @Monitor('appStyle.configEpoch', 'launcherIcon.currentId')
  refreshPipColors(): void {
    this.pipHost?.refreshColors();
  }

  // 不主动清空导航栈，以免通知打断正在编辑的配置。
  @Monitor('proxyAlert.pending', 'shell.foreground', 'shell.mainVisible')
  openProxyAlert(): void {
    if (!this.proxyAlert.pending || !this.shell.foreground || !this.shell.mainVisible) { return; }
    this.proxyAlert.pending = false;
    this.tabs.changeIndex(Tab.Proxies);
  }

  @Monitor('installInbox.pending', 'shell.foreground', 'profiles.loaded', 'profiles.loadError')
  showPendingInstall(): void {
    if (!this.shell.foreground || !this.profiles.loaded || this.profiles.loadError !== '' || this.installSource !== '' ||
      this.installInbox.pending === '') { return; }
    this.installSource = this.installInbox.take();
    this.installShown = true;
  }

  @Monitor('cloudBackup.restoreOfferPending', 'shell.foreground', 'shell.mainVisible', 'installShown', 'profiles.items')
  showCloudRestoreOffer(): void {
    if (!this.cloudBackup.restoreOfferPending || !this.shell.foreground || !this.shell.mainVisible ||
      this.installShown || this.cloudRestoreShown || this.profiles.items.length > 0) {
      return;
    }
    this.cloudRestoreShown = true;
  }

  private finishInstall(): void {
    this.installSource = '';
    this.installInbox.finish();
    this.showPendingInstall();
  }

  // 配置的更新由谁负责、要不要订阅 VPN 进程的推送，取决于连接状态和应用是否在前台（ADR-0009）。
  // @Monitor 不在初始化时触发，aboutToAppear 里先按缓存的状态调一次。
  @Monitor('conn.state', 'conn.hostState', 'conn.coreReady', 'shell.foreground', 'profiles.loaded', 'profiles.loadError')
  syncProfiles(): void {
    this.conn.observe(this.context, this.shell.foreground);
    if (!this.profiles.loaded) {
      return;
    }
    this.profiles.setCoreReady(this.conn.coreReady, this.conn.offlineWritable);
    // 交接：正在连接、正在断开时界面不发起新的更新。
    this.profiles.setForeground(this.shell.foreground && !this.conn.busy);
    if (this.shell.foreground && this.profiles.loadError === '' && !this.warmRequested) {
      this.warmRequested = true;
      this.conn.ensureReady(this.context, true).catch((): void => {});
    }
    if (this.shell.foreground && this.profiles.loadError === '' && this.profiles.items.length === 0) {
      this.cloudBackup.scheduleStartupProbe(this.context);
    } else if (this.profiles.items.length > 0) {
      this.cloudBackup.cancelStartupProbe();
    }
  }

  private backupChanged(): void {
    clearVpnNetworkSettingsCache();
    this.profiles.retryLoad();
    dashboardSettings.refresh(this.context).catch((): void => {});
    this.conn.restore(this.context);
    this.appStyle.load(this.context).catch((): void => {});
  }

  private cancelPreload(): void {
    if (this.preloadTimer !== -1) {
      clearTimeout(this.preloadTimer);
      this.preloadTimer = -1;
    }
  }

  // 首屏就绪后分拍预热代理、配置与工具页签，避免首次切页同步构建整页卡顿，同时不影响冷启动耗时。
  private scheduleNextPreload(delayMs: number): void {
    if (this.preloadTimer !== -1 || !this.shell.foreground) {
      return;
    }
    const next = PRELOAD_ORDER.find((candidate: number): boolean => !this.preloadedTabs.has(candidate));
    if (next === undefined) {
      return;
    }
    this.preloadTimer = setTimeout((): void => {
      this.preloadTimer = -1;
      if (!this.shell.foreground || this.preloadedTabs.has(next)) {
        this.scheduleNextPreload(STAGGER_PRELOAD_DELAY_MS);
        return;
      }
      this.preloadedTabs.add(next);
      this.tabs.preloadItems([next]).then((): void => {
        this.scheduleNextPreload(STAGGER_PRELOAD_DELAY_MS);
      }).catch((): void => {
        this.preloadedTabs.delete(next);
      });
    }, delayMs);
  }

  @Monitor('conn.state', 'conn.hostState', 'conn.allowLan', 'conn.configRevision', 'conn.forward', 'profiles.current')
  updateDesktopForms(): void {
    syncDesktopWidgets(this.context);
  }

  // 流量推送只在有人看的时候订阅：连接条展开着。
  @Monitor('shell.foreground', 'shell.miniBarExpanded', 'conn.state')
  syncTraffic(): void {
    const watching = this.shell.foreground && this.shell.miniBarExpanded;
    if (watching && this.conn.connected) {
      traffic.start(this.context.filesDir, 'shell');
    } else {
      traffic.stop('shell');
    }
  }

  onPageShow(): void {
    // 从后台经桌面图标切回时收起画中画小窗，保留退后台自动拉起；应用内手动点「开启小窗」不触发此处。
    if (!this.shell.foreground && backgroundKeep.pipWindowVisible) {
      backgroundKeep.stopPipWindow().catch((): void => {});
    }
    this.shell.foreground = true;
    this.openProxyAlert();
    appUpdateState.setForeground(this.context, true);
    this.scheduleNextPreload(INITIAL_PRELOAD_DELAY_MS);
  }

  onPageHide(): void {
    this.clearLayout();
    this.cancelPreload();
    this.shell.enteringProxies = false;
    this.warmRequested = false;
    this.shell.foreground = false;
    this.cloudBackup.cancelStartupProbe();
    appUpdateState.setForeground(this.context, false);
  }

  onBackPress(): boolean {
    if (this.currentTab === Tab.Home && this.shell.homeEditing) {
      ++this.shell.closeEditSignal;
      return true;
    }
    if (this.currentTab === Tab.Proxies && this.proxySearching) {
      ++this.shell.closeProxySearchSignal;
      return true;
    }
    if (this.currentTab === Tab.Tools && this.toolsSearching) {
      ++this.shell.closeToolsSearchSignal;
      return true;
    }
    return false;
  }

  // 往下看内容时展开连接条、收起页签栏，往回滚时恢复。滚动不会自动触发，要应用自己调控制器。
  private onScrollDirection(down: boolean): void {
    if (!this.insets.wide && this.appStyle.floating && down !== this.shell.miniBarExpanded) {
      this.tabs.applyMiniBarStyle(down ? HdsBarStyle.EXPAND : HdsBarStyle.COLLAPSE);
    }
  }

  private topInset(): number {
    return this.insets.top / this.density;
  }

  @Computed
  get rail(): boolean {
    return useTabRail(this.insets, this.appStyle);
  }

  @Computed
  get hideTabs(): boolean {
    // 仅从分栏收窄且右栏仍有详情时需要让出底栏，保留正在编辑的页面。
    return !this.insets.wide && this.shell.toolsActive && this.shell.toolSelection !== '';
  }

  @Computed
  get floatingBarStyle(): HdsTabsFloatingStyle | undefined {
    if (!this.appStyle.floating || this.hideTabs) { return undefined; }
    const wide = this.insets.wide;
    const span = wide ? Math.min(288, (this.insets.widthVp - 64) / 2) : 0;
    return {
      barWidth: wide ? { mediumWidth: span, largeWidth: span } : undefined,
      barSideMargin: wide ? 24 : undefined,
      barBottomMargin: FLOATING_BAR_MARGIN,
      adaptToHandedness: true,
      systemMaterialEffect: hdsGlass(this.appStyle.glass),
      // 设置里关掉连接按钮就不放迷你栏，只剩页签。
      miniBar: this.appStyle.runButton ? {
        miniBarBuilder: (): void => this.MiniBar(),
        miniBarWidth: wide ? { mediumWidth: span, largeWidth: span } : undefined,
        miniBarStyle: wide ? HdsBarStyle.EXPAND : undefined,
        onBarStyleChange: (miniBarStyle: HdsBarStyle, _tabBarStyle: HdsBarStyle, _miniBarWidth: number,
          _tabBarWidth: number, _mode: HdsTabsBarChangeMode) => {
          this.shell.miniBarExpanded = this.appStyle.floating && this.appStyle.runButton &&
            (this.insets.wide || miniBarStyle === HdsBarStyle.EXPAND);
        }
      } : undefined
    };
  }

  private switchTab(index: number): void {
    this.currentTab = index;
    this.shell.setSelected(index);
    this.preloadedTabs.add(index);
    if (index === this.shell.activeTab) { return; }
    if (this.appStyle.motion === 'fade' && !this.shell.reduceMotion) {
      const ui = this.getUIContext();
      ui.animateTo({ duration: 0 }, () => { this.shell.tabAlpha = 0; this.shell.setActive(index); });
      ui.animateTo({
        duration: 220, curve: Curve.EaseOut, expectedFrameRateRange: INTERACTIVE_FRAME_RATE
      }, () => { this.shell.tabAlpha = 1; });
    } else {
      this.shell.setActive(index);
    }
    if (index !== Tab.Home && this.shell.homeEditing) { ++this.shell.closeEditSignal; }
    if (index !== Tab.Tools && this.toolsSearching) { ++this.shell.closeToolsSearchSignal; }
    this.onScrollDirection(false);
  }

  // 编辑首页组件时浮动栏滑出，让出屏幕底部。
  @Monitor('shell.homeEditing')
  syncHomeBar(): void {
    if (this.shell.homeEditing) {
      this.tabs.applyHideAnimation(HdsAnimationMode.CLICK_ANIMATION);
    } else {
      this.tabs.applyShowAnimation(HdsAnimationMode.CLICK_ANIMATION);
    }
  }

  @Monitor('appStyle.floating', 'appStyle.runButton', 'insets.wide')
  resetMiniBar(): void {
    this.shell.miniBarExpanded = this.appStyle.floating && this.appStyle.runButton && this.insets.wide;
  }

  @Monitor('shell.toolsActive', 'insets.wide')
  syncToolsLayout(): void {
    if (!this.insets.wide && this.defaultTool && this.toolStack.size() === 1) {
      this.defaultTool = false;
      this.toolStack.pop(false);
    } else if (this.shell.toolsActive && this.insets.wide && this.toolStack.size() === 0) {
      this.defaultTool = true;
      markPendingToolRoot(ToolRoute.Connections);
      this.toolStack.pushPath({ name: ToolRoute.Connections }, false);
    }
  }

  private clearLayout(): void {
    ++this.layoutGeneration;
    this.previousLayout = undefined;
  }

  private captureLayout(): void {
    this.clearLayout();
    if (this.rowTransition.active) { this.rowTransition.cancelImmediately(); }
    if (this.shell.reduceMotion || !this.shell.foreground) { return; }
    const generation = this.layoutGeneration;
    const ui = this.getUIContext();
    // 只在跨断点时保留一张降采样的旧帧，原页签树继续接收尺寸变化。
    ui.getComponentSnapshot().get(TRANSITION_HOST_ID, { scale: 0.5 }).then((frame: image.PixelMap): void => {
      if (generation !== this.layoutGeneration) { frame.release(); return; }
      this.previousLayout = frame;
      this.layoutAlpha = 1;
      ui.animateTo({ duration: 320, curve: Curve.EaseOut, onFinish: (): void => {
        if (generation === this.layoutGeneration) { this.clearLayout(); }
      } }, (): void => { this.layoutAlpha = 0; });
    }).catch((): void => { /* 窗口表面切换时可能无法取帧，原生布局仍按新尺寸显示。 */ });
  }

  private openProfileExtension(profile: string): void {
    const argumentsForPage: ScriptRouteArgument = { id: profile };
    this.stack.pushPath({ name: ToolRoute.ProfileExtension, param: argumentsForPage });
  }

  private openScriptEditor(paths: NavPathStack, id: string): void {
    const argumentsForPage: ScriptRouteArgument = { id: id };
    paths.pushPath({ name: ToolRoute.ScriptEditor, param: argumentsForPage });
  }

  private openIconSet(paths: NavPathStack, id: string): void {
    const argument: IconSetRouteArgument = { id: id };
    paths.pushPath({ name: ToolRoute.IconSetPreview, param: argument });
  }

  private openDiagnostic(paths: NavPathStack, target: DiagnosticFeedTarget, query: string = ''): void {
    if (target === 'dns') {
      paths.pushPath({ name: ToolRoute.Dns });
      return;
    }
    const argument: ConnectionsRouteArgument = { feed: target, query: query };
    paths.pushPath({ name: target === 'recent' ? ToolRoute.Requests : ToolRoute.Connections, param: argument });
  }

  private openAddRuleForTarget(paths: NavPathStack, target: string): void {
    const argument: RuleTestRouteArgument = { target: target };
    paths.pushPath({ name: ToolRoute.AddedRules, param: argument });
  }

  private openRuleTestForTarget(paths: NavPathStack, target: string): void {
    const argument: RuleTestRouteArgument = { target: target };
    paths.pushPath({ name: ToolRoute.RuleTest, param: argument });
  }

  private openHomeDiagnostic(target: DiagnosticFeedTarget, fromCard: boolean): void {
    if (this.rowTransition.active) { return; }
    // 仪表盘顶栏波形按钮改为半屏/全屏抽屉，与节点切换等首页卡片交互统一。
    if (!fromCard && target === 'live') {
      this.connectionsSheetShown = true;
      return;
    }
    if (fromCard && !this.shell.reduceMotion && this.stack.size() === 0) {
      const rowId = connectionTileId(target);
      const rect = measureRowRect(this.getUIContext(), rowId, TRANSITION_HOST_ID, CONNECTION_TILE_CORNERS);
      const route = target === 'dns' ? ToolRoute.Dns : target === 'recent' ? ToolRoute.Requests : ToolRoute.Connections;
      const entry = toolGroupEntries(ToolGroup.Records, false).find((item: ToolsEntry): boolean => item.route === route);
      if (rect !== undefined && isRectVisibleInHost(rect) && entry !== undefined) {
        this.pendingToolOrigin = { entry: entry, rowId: rowId, rect: rect, tile: target };
        destinationMask.pendingHiddenRoute = route;
      }
    }
    this.openDiagnostic(this.stack, target);
  }

  private openToolRoute(route: ToolRoute, origin?: ToolRowOrigin): void {
    if (this.rowTransition.active) { return; }
    if (this.insets.wide) {
      this.defaultTool = false;
      if (this.toolStack.size() === 1 && this.shell.toolSelection === route) { return; }
      if (this.toolStack.guard?.()) { return; }
      // 分栏下 setPathStack 原地替换栈顶（1 -> 1）会在 libace_compatible.z.so 触发空指针 SIGSEGV，改用标准栈操作。
      const size = this.toolStack.size();
      if (size === 0) {
        markPendingToolRoot(route);
        this.toolStack.pushPath({ name: route }, false);
      } else {
        if (size > 1) {
          this.toolStack.popToIndex(0, false);
        }
        if (this.toolStack.getAllPathName()[0] !== route) {
          markPendingToolRoot(route);
          this.toolStack.replacePath({ name: route }, false);
        }
      }
      return;
    }
    // 手机详情由外层导航覆盖整个页签，返回动画期间不拆装悬浮栏。
    if (origin !== undefined && !this.shell.reduceMotion && this.currentTab === Tab.Tools && this.stack.size() === 0) {
      this.pendingToolOrigin = { entry: origin.entry, rowId: origin.rowId, rect: origin.rect };
      destinationMask.pendingHiddenRoute = route;
    } else {
      this.pendingToolOrigin = undefined;
      destinationMask.pendingHiddenRoute = '';
    }
    this.stack.pushPath({ name: route });
  }

  private setGhost(origin: RootOrigin | undefined, width: number = 0): void {
    this.ghostOrigin = origin;
    this.ghostStyle = origin?.tile !== undefined ?
      connectionTileStyle(width, this.insets.wide, this.appStyle.palette.tileBackground) : undefined;
  }

  private resolveCurrentToolRect(origin: RootOrigin): RowExpandRect | undefined {
    const corners: RowCornerRadii | undefined = origin.tile !== undefined ? CONNECTION_TILE_CORNERS :
      toolRowCorners(origin.entry.route, generalSettingsState.saved.captureLogs);
    if (corners === undefined) {
      return undefined;
    }
    const ui = this.getUIContext();
    const fresh = measureRowRect(ui, origin.rowId, TRANSITION_HOST_ID, corners);
    if (fresh !== undefined) {
      return isRectVisibleInHost(fresh) ? fresh : undefined;
    }
    // 返回首帧 NavBar 尚未完成布局时沿用进入时记录的位置；若窗口尺寸已变（如旋转或分屏）则退回系统默认转场。
    try {
      const host = ui.getComponentUtils().getRectangleById(TRANSITION_HOST_ID);
      if (host !== undefined && origin.rect.hostWidth > 0 && origin.rect.hostHeight > 0) {
        const curW = ui.px2vp(host.size.width);
        const curH = ui.px2vp(host.size.height);
        if (Math.abs(curW - origin.rect.hostWidth) > 1 || Math.abs(curH - origin.rect.hostHeight) > 1) {
          return undefined;
        }
      }
    } catch (e) {
      return undefined;
    }
    const fallback: RowExpandRect = {
      x: origin.rect.x,
      y: origin.rect.y,
      width: origin.rect.width,
      height: origin.rect.height,
      topRadius: corners.top,
      bottomRadius: corners.bottom,
      hostWidth: origin.rect.hostWidth,
      hostHeight: origin.rect.hostHeight
    };
    return isRectVisibleInHost(fallback) ? fallback : undefined;
  }

  private customRouteTransition(from: NavContentInfo, to: NavContentInfo,
    operation: NavigationOperation): NavigationAnimatedTransition | undefined {
    if (operation === NavigationOperation.PUSH && from.index === -1) {
      const pending = this.pendingToolOrigin;
      this.pendingToolOrigin = undefined;
      if (pending === undefined || this.shell.reduceMotion ||
        this.currentTab !== (pending.tile !== undefined ? Tab.Home : Tab.Tools) ||
        to.name !== pending.entry.route || to.navDestinationId === undefined || to.navDestinationId === '') {
        destinationMask.pendingHiddenRoute = '';
        this.activeRootOrigin = undefined;
        return undefined;
      }
      const destId = to.navDestinationId;
      this.activeRootOrigin = { destId: destId, origin: pending };
      let token = 0;
      const animation: NavigationAnimatedTransition = {
        timeout: ROW_EXPAND_TIMEOUT_MS,
        transition: (proxy: NavigationTransitionProxy): void => {
          this.setGhost(pending, pending.rect.width);
          token = this.rowTransition.beginOpen(pending.rect, destId, proxy);
        },
        onTransitionEnd: (_success: boolean): void => {
          this.rowTransition.onSystemEnd(token);
        }
      };
      return animation;
    }
    if (operation === NavigationOperation.POP && to.index === -1) {
      this.pendingToolOrigin = undefined;
      const tracked = this.activeRootOrigin;
      this.activeRootOrigin = undefined;
      if (tracked === undefined || this.shell.reduceMotion ||
        this.currentTab !== (tracked.origin.tile !== undefined ? Tab.Home : Tab.Tools) ||
        from.navDestinationId !== tracked.destId) {
        destinationMask.clear();
        return undefined;
      }
      const initialRect = this.resolveCurrentToolRect(tracked.origin);
      if (initialRect === undefined) {
        destinationMask.clear();
        return undefined;
      }
      const destId = tracked.destId;
      const origin = tracked.origin;
      let token = 0;
      const animation: NavigationAnimatedTransition = {
        timeout: ROW_EXPAND_TIMEOUT_MS,
        transition: (proxy: NavigationTransitionProxy): void => {
          const live = this.resolveCurrentToolRect(origin) ?? initialRect;
          this.setGhost(origin, live.width);
          token = this.rowTransition.beginClose(live, destId, proxy,
            (): RowExpandRect | undefined => this.resolveCurrentToolRect(origin));
        },
        onTransitionEnd: (_success: boolean): void => {
          this.rowTransition.onSystemEnd(token);
        }
      };
      return animation;
    }
    if (operation === NavigationOperation.REPLACE && (from.index <= 0 || to.index <= 0)) {
      this.pendingToolOrigin = undefined;
      this.activeRootOrigin = undefined;
      destinationMask.clear();
    }
    return undefined;
  }

  @Builder
  TransitionRowGhost() {
    if (this.ghostOrigin !== undefined) {
      if (this.ghostOrigin.tile !== undefined && this.ghostStyle !== undefined) {
        ConnectionTileGhost({ target: this.ghostOrigin.tile, title: this.ghostOrigin.entry.title,
          controller: this.rowTransition, sourceStyle: this.ghostStyle })
      } else {
        ToolRowGhost({ entry: this.ghostOrigin.entry, controller: this.rowTransition })
      }
    }
  }

  @Builder
  Routes(name: string, param: Object) {
    this.Destination(name, param, this.stack)
  }

  @Builder
  ToolRoutes(name: string, param: Object) {
    this.Destination(name, param, this.toolStack)
  }

  private routeForeground(paths: NavPathStack): boolean {
    return this.shell.foreground && (paths !== this.toolStack || (this.shell.toolsActive && this.shell.mainVisible));
  }

  @Builder
  Destination(name: string, param: Object, paths: NavPathStack) {
    if (name === ToolRoute.Run) {
      RunPage({ foreground: this.routeForeground(paths), reduceMotion: this.shell.reduceMotion })
    } else if (name === ToolRoute.LanSharing) {
      LanSharingPage({
        foreground: this.routeForeground(paths),
        reduceMotion: this.shell.reduceMotion,
        onOpenDevice: (ip: string): void => this.openDiagnostic(paths, 'live', ip)
      })
    } else if (name === ToolRoute.Theme) {
      ThemePage({ reduceMotion: this.shell.reduceMotion })
    } else if (name === ToolRoute.AccessControl) {
      AccessControlPage({ foreground: this.routeForeground(paths), reduceMotion: this.shell.reduceMotion,
        onClose: (): void => { paths.pop(); } })
    } else if (name === ToolRoute.General) {
      GeneralPage()
    } else if (name === ToolRoute.Logs) {
      LogsPage({
        foreground: this.routeForeground(paths),
        reduceMotion: this.shell.reduceMotion,
        initialView: param !== undefined ? ((param as LogsRouteArgument).initialView ?? '') : ''
      })
    } else if (name === ToolRoute.Extensions) {
      ExtensionsPage({ onOpen: (route: ToolRoute): void => { paths.pushPath({ name: route }); } })
    } else if (name === ToolRoute.Network) {
      NetworkPage({
        foreground: this.routeForeground(paths),
        reduceMotion: this.shell.reduceMotion
      })
    } else if (name === ToolRoute.SpeedSubscription) {
      SpeedSubscriptionPage({ foreground: this.routeForeground(paths), reduceMotion: this.shell.reduceMotion })
    } else if (name === ToolRoute.KernelResources) {
      KernelResourcesPage({
        foreground: this.routeForeground(paths),
        reduceMotion: this.shell.reduceMotion,
        onOpenResources: (scope: ResourcesScope): void => {
          const argument: ResourcesRouteArgument = { scope: scope };
          paths.pushPath({ name: ToolRoute.Resources, param: argument });
        },
        onOpenEvents: (): void => {
          const argument: LogsRouteArgument = { initialView: 'events' };
          paths.pushPath({ name: ToolRoute.Logs, param: argument });
        }
      })
    } else if (name === ToolRoute.DnsOverrides) {
      DnsOverridesPage({ foreground: this.routeForeground(paths), reduceMotion: this.shell.reduceMotion })
    } else if (name === ToolRoute.AddedRules) {
      AddedRulesPage({
        foreground: this.routeForeground(paths),
        reduceMotion: this.shell.reduceMotion,
        initialTarget: param !== undefined ? ((param as RuleTestRouteArgument).target ?? '') : ''
      })
    } else if (name === ToolRoute.LocalProxies) {
      LocalProxiesPage({ foreground: this.routeForeground(paths) })
    } else if (name === ToolRoute.RuleSets) {
      RuleSetsPage({ foreground: this.routeForeground(paths) })
    } else if (name === ToolRoute.ProxyFilters) {
      ProxyFiltersPage({ foreground: this.routeForeground(paths) })
    } else if (name === ToolRoute.IconSets) {
      IconSetsPage({ foreground: this.routeForeground(paths), onPreview: (id: string): void => this.openIconSet(paths, id) })
    } else if (name === ToolRoute.IconSetPreview) {
      IconSetPreviewPage({ setId: (param as IconSetRouteArgument).id })
    } else if (name === ToolRoute.Scripts) {
      ScriptsPage({ foreground: this.routeForeground(paths), reduceMotion: this.shell.reduceMotion,
        onEdit: (id: string): void => this.openScriptEditor(paths, id) })
    } else if (name === ToolRoute.ScriptEditor) {
      ScriptEditorPage({ scriptId: (param as ScriptRouteArgument).id, foreground: this.routeForeground(paths),
        onClose: (): void => { paths.pop(); } })
    } else if (name === ToolRoute.ProfileExtension) {
      ProfileExtensionPage({ profileId: (param as ScriptRouteArgument).id, currentProfile: this.profiles.current,
        foreground: this.routeForeground(paths), onScripts: (): void => { paths.pushPath({ name: ToolRoute.Scripts }); },
        onStandardRules: (): void => { paths.pushPath({ name: ToolRoute.ProfileRules, param: param }); } })
    } else if (name === ToolRoute.ProfileRules) {
      AddedRulesPage({ profileId: (param as ScriptRouteArgument).id,
        foreground: this.routeForeground(paths), reduceMotion: this.shell.reduceMotion,
        onGlobalRules: (): void => { paths.pushPath({ name: ToolRoute.AddedRules }); } })
    } else if (name === ToolRoute.Resources) {
      ResourcesPage({
        foreground: this.routeForeground(paths),
        scope: param !== undefined ? ((param as ResourcesRouteArgument).scope ?? 'all') : 'all',
        onScript: (id: string): void => this.openScriptEditor(paths, id)
      })
    } else if (name === ToolRoute.Connections) {
      ConnectionsPage({
        foreground: this.routeForeground(paths),
        initialFeed: 'live',
        initialQuery: param !== undefined ? ((param as ConnectionsRouteArgument).query ?? '') : '',
        onAddRule: (target: string): void => this.openAddRuleForTarget(paths, target),
        onRuleTest: (target: string): void => this.openRuleTestForTarget(paths, target)
      })
    } else if (name === ToolRoute.Requests) {
      ConnectionsPage({
        foreground: this.routeForeground(paths),
        initialFeed: 'recent',
        initialQuery: param !== undefined ? ((param as ConnectionsRouteArgument).query ?? '') : '',
        onAddRule: (target: string): void => this.openAddRuleForTarget(paths, target),
        onRuleTest: (target: string): void => this.openRuleTestForTarget(paths, target)
      })
    } else if (name === ToolRoute.Dns) {
      DnsPage({
        foreground: this.routeForeground(paths),
        onAddRule: (target: string): void => this.openAddRuleForTarget(paths, target),
        onRuleTest: (target: string): void => this.openRuleTestForTarget(paths, target)
      })
    } else if (name === ToolRoute.RuleTest) {
      RuleTestPage({
        foreground: this.routeForeground(paths),
        initialTarget: param !== undefined ? ((param as RuleTestRouteArgument).target ?? '') : '',
        onAddRule: (target: string): void => this.openAddRuleForTarget(paths, target)
      })
    } else if (name === ToolRoute.TrafficStats) {
      TrafficStatsPage({
        foreground: this.routeForeground(paths),
        reduceMotion: this.shell.reduceMotion,
        onAddRule: (target: string): void => this.openAddRuleForTarget(paths, target),
        onRuleTest: (target: string): void => this.openRuleTestForTarget(paths, target)
      })
    } else if (name === ToolRoute.Backup) {
      BackupPage({
        foreground: this.routeForeground(paths),
        reduceMotion: this.shell.reduceMotion,
        onChanged: (): void => this.backupChanged()
      })
    } else if (name === ToolRoute.About) {
      AboutPage({
        foreground: this.routeForeground(paths),
        reduceMotion: this.shell.reduceMotion,
        onOpenContributors: (): void => { paths.pushPath({ name: ToolRoute.Contributors }); }
      })
    } else if (name === ToolRoute.Contributors) {
      ContributorsPage({ foreground: this.routeForeground(paths), reduceMotion: this.shell.reduceMotion })
    }
  }

  @Builder
  InstallSheet() {
    ProfileImportSheet({ store: this.profiles, initialSource: this.installSource,
      onBusy: (busy: boolean): void => { this.installingProfile = busy; },
      onClose: (): void => { if (!this.installingProfile) { this.installShown = false; } },
      onDone: (): void => {
        this.installShown = false;
        if (this.shell.mainVisible) { this.tabs.changeIndex(Tab.Profiles); }
      } })
  }

  @Builder
  CloudRestorePrompt() {
    CloudRestoreSheet({
      cloud: this.cloudBackup,
      reduceMotion: this.shell.reduceMotion,
      onBusy: (busy: boolean): void => { this.cloudRestoring = busy; },
      onRestored: (pendingApply: boolean): void => {
        this.cloudRestoring = false;
        this.cloudRestoreShown = false;
        this.backupChanged();
        if (this.shell.foreground) {
          this.getUIContext().getPromptAction().showToast({
            message: pendingApply ? $r('app.string.backup_restore_pending') : $r('app.string.backup_restored')
          });
        }
      },
      onDismiss: (): void => {
        this.cloudRestoreShown = false;
        this.cloudBackup.dismissRestoreOffer(this.context).catch((): void => {});
      }
    })
  }

  @Monitor('appStyle.configEpoch')
  refreshTabConfiguration(): void {
    this.tabItems.forEach((item: ComponentContent<MainTabItemArgs>): void => item.updateConfiguration());
  }

  build() {
    // 动态换色走界面主题作用域，弹出的菜单可从宿主节点继承主题。
    WithTheme({ theme: this.appStyle.componentTheme }) {
      this.PageContent()
    }
  }

  @Builder
  PageContent() {
    // 窗口是沉浸式布局（EntryAbility）：背景和 Tabs 铺满整个窗口，悬浮栏的 barBottomMargin
    // 从屏幕底边算起；各页签用 TabPage 让开状态栏，内容从标题栏下面滚过去。
    Stack() {
      this.Backdrop()
      Navigation(this.stack) {
        HdsTabs({ barPosition: this.rail ? BarPosition.Start : BarPosition.End, controller: this.tabs, index: this.currentTab }) {
          TabContent() {
            HomeTabHost({
              shell: this.shell, profiles: this.profiles, scroller: this.scrollers[Tab.Home], topInset: this.topInset(),
              onEditingChanged: (editing: boolean): void => { this.shell.homeEditing = editing; },
              onOpenProfiles: (): void => { this.tabs.changeIndex(Tab.Profiles); },
              onOpenResources: (): void => { this.stack.pushPath({ name: ToolRoute.Resources }); },
              onOpenDiagnostic: (target: DiagnosticFeedTarget, fromCard: boolean): void =>
                this.openHomeDiagnostic(target, fromCard)
            })
          }
          .tabBar(this.tabItems[Tab.Home])

          TabContent() {
            ProxiesTabHost({
              shell: this.shell, profiles: this.profiles, scroller: this.scrollers[Tab.Proxies], topInset: this.topInset(),
              onOpenProfiles: (): void => { this.tabs.changeIndex(Tab.Profiles); },
              onScrollDirection: (down: boolean): void => this.onScrollDirection(down),
              onSearchingChanged: (searching: boolean): void => { this.proxySearching = searching; }
            })
          }
          .tabBar(this.tabItems[Tab.Proxies])

          TabContent() {
            ProfilesTabHost({
              shell: this.shell, profiles: this.profiles, scroller: this.scrollers[Tab.Profiles], topInset: this.topInset(),
              onScrollDirection: (down: boolean): void => this.onScrollDirection(down),
              onExtension: (profile: string): void => this.openProfileExtension(profile)
            })
          }
          .tabBar(this.tabItems[Tab.Profiles])

          TabContent() {
            Navigation(this.toolStack) {
              ToolsTabHost({
                shell: this.shell, rowTransition: this.rowTransition, scroller: this.scrollers[Tab.Tools],
                topInset: this.topInset(), transitionHostId: TRANSITION_HOST_ID,
                onScrollDirection: (down: boolean): void => this.onScrollDirection(down),
                onSearchingChanged: (searching: boolean): void => { this.toolsSearching = searching; },
                onOpen: (route: ToolRoute, origin?: ToolRowOrigin): void => this.openToolRoute(route, origin)
              })
            }
            .mode(this.insets.wide ? NavigationMode.Split : NavigationMode.Stack)
            .navBarWidth(this.insets.large ? 380 : 320)
            .hideTitleBar(true)
            .hideToolBar(true)
            .backgroundColor(Color.Transparent)
            .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP, LayoutSafeAreaEdge.BOTTOM])
            .onNavBarStateChange((visible: boolean): void => { this.shell.toolsListVisible = visible; })
            .navDestination(this.ToolRoutes)
          }
          .tabBar(this.tabItems[Tab.Tools])
        }
        .scrollable(false)
        .cachedMaxCount(3, TabsCacheMode.CACHE_BOTH_SIDE)
        .animationDuration(this.shell.reduceMotion || this.appStyle.motion === 'fade' ? 0 : 300)
        .barOverlap(this.appStyle.floating)
        .barPosition(this.rail ? BarPosition.Start : BarPosition.End)
        .attributeModifier(this.rail ? RAIL_WIDTH : AUTO_WIDTH)
        .barHeight(this.rail ? '100%' : this.hideTabs ? 0 : this.appStyle.floating ? FLOATING_BAR_HEIGHT : DOCKED_BAR_HEIGHT)
        .barBackgroundColor(this.appStyle.floating ? Color.Transparent : this.appStyle.palette.cardBackground)
        .vertical(this.rail)
        .barFloatingStyle(this.floatingBarStyle)
        .onSelected((index: number): void => {
          this.currentTab = index;
          this.shell.setSelected(index);
          this.preloadedTabs.add(index);
        })
        .onAnimationStart((_index: number, targetIndex: number): void => {
          this.shell.enteringProxies = !this.shell.reduceMotion && this.appStyle.motion !== 'fade' &&
            targetIndex === Tab.Proxies && targetIndex !== this.shell.activeTab &&
            !this.preloadedTabs.has(Tab.Proxies);
        })
        .onChange((index: number): void => {
          this.shell.enteringProxies = false;
          this.switchTab(index);
        })
        // 不避让键盘：输入法弹出时页签栏留在键盘后面，不被顶到屏幕中间。
        .expandSafeArea([SafeAreaType.KEYBOARD])
        .height(LayoutPolicy.matchParent)
        .safeAreaPadding({ bottom: this.appStyle.floating ? 0 : this.insets.bottom / this.density })
        .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], this.appStyle.floating ?
          [LayoutSafeAreaEdge.TOP, LayoutSafeAreaEdge.BOTTOM] : [LayoutSafeAreaEdge.TOP])
      }
      .id(TRANSITION_HOST_ID)
      .expandSafeArea([SafeAreaType.KEYBOARD])
      // 转场蒙层跟随整页铺到状态栏背后，标题和按钮在各个 NavDestination 内避让。
      .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP])
      .backgroundColor(Color.Transparent)
      .mode(NavigationMode.Stack)
      .hideTitleBar(true)
      .hideToolBar(true)
      .onNavBarStateChange((visible: boolean): void => {
        this.shell.mainVisible = visible;
        if (visible && !this.rowTransition.active && this.stack.size() === 0) {
          this.activeRootOrigin = undefined;
          this.pendingToolOrigin = undefined;
          destinationMask.clear();
        } else if (!visible && !this.rowTransition.active && this.pendingToolOrigin === undefined &&
          destinationMask.pendingHiddenRoute !== '') {
          destinationMask.pendingHiddenRoute = '';
        }
      })
      .customNavContentTransition((from: NavContentInfo, to: NavContentInfo,
        operation: NavigationOperation): NavigationAnimatedTransition | undefined => {
        return this.customRouteTransition(from, to, operation);
      })
      .navDestination(this.Routes)
      .bindSheet($$this.installShown, this.InstallSheet(), adaptiveSheet({
        scrollSizeMode: ScrollSizeMode.CONTINUOUS,
        height: SheetSize.LARGE, systemMaterial: this.appStyle.sheetMaterial(), showClose: false,
        onWillDismiss: (action: DismissSheetAction): void => { if (!this.installingProfile) { action.dismiss(); } },
        onDisappear: (): void => this.finishInstall()
      }, false))
      if (this.previousLayout !== undefined) {
        Image(this.previousLayout)
          .width('100%').height('100%')
          .objectFit(ImageFit.Fill)
          .syncLoad(true)
          .opacity(this.layoutAlpha)
          .scale({ x: 0.97 + 0.03 * this.layoutAlpha, y: 0.97 + 0.03 * this.layoutAlpha })
          .hitTestBehavior(HitTestMode.None)
      }
      if (this.rowTransition.active) {
        RowExpandLayer({
          controller: this.rowTransition,
          sourceStyle: this.ghostStyle,
          topInset: this.topInset(),
          ghost: (): void => this.TransitionRowGhost()
        })
      }
      Column().bindSheet($$this.connectionsSheetShown, this.ConnectionsSheet(), adaptiveSheet({
        detents: ['76%', SheetSize.LARGE],
        scrollSizeMode: ScrollSizeMode.CONTINUOUS,
        keyboardAvoidMode: SheetKeyboardAvoidMode.TRANSLATE_AND_RESIZE,
        systemMaterial: this.appStyle.sheetMaterial(),
        showClose: false,
        dragBar: false,
        onDisappear: (): void => { this.connectionsSheetShown = false; }
      }))
    }
    .width('100%')
    .height('100%')
    .onSizeChange((_old: SizeOptions, size: SizeOptions): void => {
      this.insets.resize(Number(size.width), Number(size.height));
    })
    .onTouch((event: TouchEvent): void => {
      if (this.insets.wide && event.type === TouchType.Down && event.touches.length > 0) {
        this.insets.touchX = event.touches[0].windowX;
      }
    })
    .expandSafeArea([SafeAreaType.KEYBOARD])
    .bindSheet($$this.cloudRestoreShown, this.CloudRestorePrompt(), adaptiveSheet({
      scrollSizeMode: ScrollSizeMode.CONTINUOUS,
      height: SheetSize.FIT_CONTENT,
      systemMaterial: this.appStyle.sheetMaterial(),
      showClose: false,
      enableOutsideInteractive: false,
      onWillDismiss: (action: DismissSheetAction): void => {
        if (!this.cloudRestoring) { action.dismiss(); }
      },
      onDisappear: (): void => {
        if (!this.cloudRestoring && this.cloudBackup.restoreOfferPending) {
          this.cloudBackup.dismissRestoreOffer(this.context).catch((): void => {});
        }
      }
    }, false))
  }

  @Builder
  ConnectionsSheet() {
    ConnectionsPage({
      foreground: this.shell.foreground && this.connectionsSheetShown,
      initialFeed: 'live',
      inSheet: true,
      onClose: (): void => { this.connectionsSheetShown = false; },
      onAddRule: (target: string): void => {
        this.connectionsSheetShown = false;
        this.openAddRuleForTarget(this.stack, target);
      },
      onRuleTest: (target: string): void => {
        this.connectionsSheetShown = false;
        this.openRuleTestForTarget(this.stack, target);
      }
    })
  }

  @Builder
  MiniBar() {
    MiniBarHost({
      shell: this.shell,
      profiles: this.profiles,
      onOpen: (): void => { this.tabs.changeIndex(Tab.Proxies); }
    })
  }
  @Builder
  Backdrop() {
    Column()
      .width('100%')
      .height('100%')
      .backgroundColor(this.appStyle.palette.pageBackground)
  }
}
