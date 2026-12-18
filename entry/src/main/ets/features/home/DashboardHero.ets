import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { curves, display } from '@kit.ArkUI';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { AppGlyph } from '../../components/AppGlyph';
import { NodeTagChip } from '../../components/NodeTagChip';
import { PAGE_GUTTER } from '../../components/Theme';
import { connection, Connection, ConnectionState } from '../../client/Connection';
import { getMainGroup, GroupSummary } from '../../client/Controller';
import { exitIpProbe, ExitIpProbe } from '../../client/ExitIp';
import { generalSettingsState, GeneralSettingsState } from '../../client/GeneralSettings';
import { getSharedProxyDelay, proxyDelayState, ProxyDelayState } from '../../client/Proxies';
import { traffic, Traffic } from '../../client/Traffic';
import { generalTestUrl } from '../../shared/GeneralSettings';
import { dashboardRateValue, dashboardTraffic, DashboardTrafficValue } from './DashboardFormat';
import { dashboardDelayFill, dashboardDelayInk } from './DashboardGroupRow';
import { MaskPower } from './DashboardHeroColors';
import { connectionPower, dashboardLink, DashboardLink } from './DashboardLink';
import { PulseDots } from '../../components/PulseDots';
import { DashboardMask } from './DashboardMask';
import {
  displayNodeText, EMPTY_NODE_PARTS, NodeNameParts, nodeRegionCode, nodeRegionName, splitNodeTag
} from '../../components/NodeRegion';
import { MASK_VIEW_HEIGHT, MASK_VIEW_WIDTH } from './DashboardMaskPaths';
import { NODE_BADGE, NODE_BADGE_VIEW } from '../../components/LeafShape';
import { HeroScrollState, PARALLAX_SHRINK, parallaxProgress, parallaxShift } from './DashboardParallax';
import {
  homeForwardInterrupted, homeHasPendingCleanup, homeRunActionLabel, homeRunFailureMessage,
  homeRuntimeAppearsStarted, homeShouldStopRuntime
} from './HomeRunControls';

// 设计稿 390 宽画板里眼罩宽 304、左右各让 27，速率列与两只眼睛对齐。
const MASK_MAX_WIDTH = 304;
const MASK_SIDE = 27;
// 与 HomePage 的内容区上限一致，首帧按屏宽预估眼罩宽度，避免 onSizeChange 后二次改高度。
const HERO_CONTENT_MAX_WIDTH = 560;
// 延迟列与累计流量预留常见最大位数宽度，避免数字或标签变化带着相邻元素横移。
const LATENCY_PILL_MIN_WIDTH = 64;
// 时长（00:00:00）的固定宽度，秒数变化不推挤后面的标签。
const UPTIME_MIN_WIDTH = 64;
// 节点行固定高度：名称一行 + 状态一行，名称长短都不影响下面的眼罩位置。
const NODE_ROW_HEIGHT = 56;
const TOTAL_TRAFFIC_MIN_WIDTH = 62;
// 入场（设计稿 v2.7）：节点行 60ms、眼罩 120ms、速率 240ms、出站模式 300ms 依次上浮出现，
// 眼罩带一点回弹放大到位。只动 opacity / transform，第一帧就是真实内容、可以点。
const ENTER_RISE = 12;
// 直连时节点行除状态外整体变淡。
const DIRECT_OPACITY = 0.36;
const ENTER_MASK_SCALE = 0.92;
const ENTER_CURVE = curves.cubicBezierCurve(0.2, 0.8, 0.2, 1);
const ENTER_MASK_CURVE = curves.cubicBezierCurve(0.22, 1.25, 0.36, 1);

// 本次运行最后一次拿到的主代理组，断开后仍显示上次的节点和延迟。
let lastGroup: GroupSummary | undefined = undefined;

function heroUptime(milliseconds: number): string {
  const seconds = Math.max(0, Math.floor(milliseconds / 1000));
  const hours = Math.floor(seconds / 3600);
  if (hours > 999) { return '999:59:59'; }
  const pad = (number: number): string => number.toString().padStart(2, '0');
  return `${pad(hours)}:${pad(Math.floor(seconds / 60) % 60)}:${pad(seconds % 60)}`;
}

/** 独立订阅已连接时长：仅在首页可见且已连接时每秒刷新单个 Text，避免每秒重建整块首屏与眼罩。 */
@ComponentV2
struct HeroStatusDetail {
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private conn: Connection = connection;
  @Param visible: boolean = false;
  @Param idleDetail: string = '';
  @Local private clock: number = Date.now();
  private timer: number = -1;

  aboutToAppear(): void {
    this.syncTimer();
  }

  aboutToDisappear(): void {
    this.stopTimer();
  }

  private stopTimer(): void {
    if (this.timer !== -1) {
      clearInterval(this.timer);
      this.timer = -1;
    }
  }

  @Monitor('visible', 'conn.connected', 'conn.connectedAt')
  syncTimer(): void {
    const running = this.visible && this.conn.connected && this.conn.connectedAt > 0;
    if (running) {
      if (this.timer === -1) {
        this.clock = Date.now();
        this.timer = setInterval((): void => { this.clock = Date.now(); }, 1000);
      }
    } else {
      this.stopTimer();
    }
  }

  private detail(): string {
    if (this.conn.connected && this.conn.connectedAt > 0) {
      return heroUptime(this.clock - this.conn.connectedAt);
    }
    return this.idleDetail;
  }

  build() {
    // 已连接时是时长：给固定最小宽度，秒数变化不会推着后面的倍率标签左右抖。
    Text(this.detail())
      .fontFamily(this.appStyle.fontFamily)
      .fontSize(13)
      .lineHeight(18)
      .height(18)
      .fontColor($r('sys.color.font_secondary'))
      .fontFeature('"tnum" on')
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .constraintSize({ minWidth: this.conn.connected ? UPTIME_MIN_WIDTH : 0 })
      .flexShrink(1)
  }
}

/** 独立订阅实时速率与累计流量：每秒推送只重绘速率列本身，不触发 DashboardHero 与眼罩重建。 */
@ComponentV2
struct HeroRateColumn {
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private conn: Connection = connection;
  @Local private stats: Traffic = traffic;
  @Param upload: boolean = false;
  @Param motionEnabled: boolean = false;

  // 速率数字：连上是主色；未连接是冷灰蓝，不发灰；数据过期（连着但没数）才用中性三级色。
  private rateColor(): ResourceColor {
    if (this.conn.connected) {
      return this.stats.stale ? $r('sys.color.font_tertiary') : $r('sys.color.font_primary');
    }
    return this.appStyle.isDark ? '#66FFFFFF' : '#FF8E9BB5';
  }

  private rateValue(): DashboardTrafficValue {
    return dashboardRateValue(this.conn.connected ? (this.upload ? this.stats.up : this.stats.down) : 0);
  }

  private rateAmount(): string {
    return this.conn.connected && this.stats.stale ? '—' : this.rateValue().amount;
  }

  private rateUnit(): string {
    return this.conn.connected && this.stats.stale ? '' : ` ${this.rateValue().unit}`;
  }

  build() {
    Column({ space: 3 }) {
      Row({ space: 4 }) {
        AppGlyph({ name: this.upload ? 'arrowUp' : 'arrowDown', iconSize: 12,
          iconColor: !this.upload && this.conn.connected ? this.appStyle.palette.brand : $r('sys.color.font_secondary') })
        Text(this.upload ? $r('app.string.traffic_upload') : $r('app.string.traffic_download'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(12)
          .lineHeight(16)
          .height(16)
          .letterSpacing(0.4)
          .fontColor($r('sys.color.font_secondary'))
          .maxLines(1)
        Row({ space: 4 }) {
          Text('·')
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(12)
            .lineHeight(16)
            .height(16)
            .fontColor($r('sys.color.font_tertiary'))
          Text($r('app.string.traffic_total',
            dashboardTraffic(this.conn.connected ? (this.upload ? this.stats.upTotal : this.stats.downTotal) : 0)))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(12)
            .lineHeight(16)
            .height(16)
            .fontColor($r('sys.color.font_tertiary'))
            .fontFeature('"tnum" on')
            .textAlign(TextAlign.Start)
            .constraintSize({ minWidth: TOTAL_TRAFFIC_MIN_WIDTH })
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .flexShrink(1)
        }
        .opacity(this.conn.connected ? 1 : 0.65)
        .animation({ duration: this.motionEnabled ? 200 : 0, curve: Curve.EaseOut })
      }
      .height(16)
      .justifyContent(FlexAlign.Center)
      Text() {
        Span(this.rateAmount())
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(30)
          .fontWeight(600)
          .letterSpacing(-0.5)
          .fontColor(this.rateColor())
        Span(this.rateUnit())
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(12.5)
          .fontWeight(500)
          .fontColor($r('sys.color.font_secondary'))
      }
      .lineHeight(34)
      .height(34)
      .fontFeature('"tnum" on')
      .maxLines(1)
    }
    .layoutWeight(1)
    .alignItems(HorizontalAlign.Center)
    .accessibilityGroup(true)
  }
}

/**
 * 首页首屏：节点行、眼罩开关、实时速率和出站模式。下方卡片面板从它后面盖上来，
 * 首屏随滚动带视差淡出。只在页面可见时订阅流量和刷新计时。
 */
@ComponentV2
export struct DashboardHero {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param visible: boolean = false;
  @Param interactive: boolean = true;
  @Param motionEnabled: boolean = false;
  @Param ambientActive: boolean = false;
  @Param profileLoaded: boolean = true;
  @Param profileReady: boolean = false;
  @Param profileId: string = '';
  @Param scroll: HeroScrollState = new HeroScrollState();
  @Param entering: boolean = false;
  @Param latencyTesting: boolean = false;
  // 测速结束后递增，首屏重读内核里的最新延迟。
  @Param latencyRevision: number = 0;
  @Event onOpenNodes: (group: string) => void = (_group: string): void => {};
  @Event onTestLatency: (group: string) => void = (_group: string): void => {};
  @Local conn: Connection = connection;
  @Local private general: GeneralSettingsState = generalSettingsState;
  @Local private delayState: ProxyDelayState = proxyDelayState;
  @Local private link: DashboardLink = dashboardLink;
  @Local stats: Traffic = traffic;
  @Local probe: ExitIpProbe = exitIpProbe;
  @Local group: GroupSummary | undefined = lastGroup;
  @Local heroWidth: number = 0;
  @Local private shown: boolean = true;
  private appeared: boolean = false;
  private groupGeneration: number = 0;
  private context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;

  aboutToAppear(): void {
    this.shown = !this.entering;
    this.appeared = true;
    this.heroWidth = this.initialHeroWidth();
    this.sync();
    this.refreshGroup();
  }

  private initialHeroWidth(): number {
    try {
      const screenWidth = this.getUIContext().px2vp(display.getDefaultDisplaySync().width);
      if (screenWidth > PAGE_GUTTER * 2) {
        return Math.min(HERO_CONTENT_MAX_WIDTH, screenWidth) - PAGE_GUTTER * 2;
      }
    } catch (_error) {
      // 拿不到屏幕宽度时回退到 onSizeChange 回填。
    }
    return 0;
  }

  aboutToDisappear(): void {
    this.appeared = false;
    this.groupGeneration++;
    this.probe.cancel();
    this.stats.stop('dashboard-hero');
  }

  @Monitor('visible', 'profileId', 'conn.routeRevision', 'conn.forward', 'conn.mode', 'conn.sessionMode', 'conn.state',
    'conn.intent', 'link.connected')
  sync(): void {
    if (!this.appeared) { return; }
    const route = this.link.connected ?
      `${this.profileId}:${this.conn.routeRevision}:${this.conn.mode}:${this.conn.sessionMode}:${this.conn.forward}` :
      'direct';
    // 未连接时直连探测当前正常网络的出口 IP 与类型质量；连接/断开切换时 routed 变化会自动重测。
    // 探测跟出口卡一起隔帧（DashboardLink），连接、断开那一帧不动出口结果。
    this.probe.observe(this.context.filesDir, route, this.link.connected, this.visible);
    if (this.visible && this.conn.connected) {
      this.stats.start(this.context.filesDir, 'dashboard-hero');
    } else {
      this.stats.stop('dashboard-hero');
    }
    if (this.conn.forward === 'stopped' && this.conn.intent === 'stopped') {
      this.stats.reset();
    }
  }

  private withSharedDelay(group: GroupSummary | undefined): GroupSummary | undefined {
    if (group === undefined || group.nodeId === '' || group.testUrl === '') {
      return group;
    }
    const shared = getSharedProxyDelay(this.conn.bootId, this.conn.configRevision, group.testUrl, group.nodeId);
    if (shared === undefined || shared === group.delay) {
      return group;
    }
    return {
      group: group.group, node: group.node, nodeId: group.nodeId, testUrl: group.testUrl,
      type: group.type, delay: shared, retired: group.retired, groups: group.groups
    };
  }

  @Monitor('delayState.version')
  syncSharedDelay(): void {
    const next = this.withSharedDelay(this.group);
    if (next !== this.group) {
      lastGroup = next;
      this.group = next;
    }
  }

  @Monitor('visible', 'profileId', 'conn.coreReady', 'conn.routeRevision', 'conn.mode', 'conn.state',
    'latencyRevision', 'general.saved')
  refreshGroup(): void {
    const generation = ++this.groupGeneration;
    if (this.profileId === '') {
      lastGroup = undefined;
      this.group = undefined;
      return;
    }
    if (!this.appeared || !this.visible || !this.conn.coreReady) { return; }
    getMainGroup(this.context.filesDir, generalTestUrl(this.general.saved)).then((group: GroupSummary | undefined): void => {
      // 直连模式没有可见的组，保留上一次的节点，变淡显示。
      if (generation === this.groupGeneration && this.appeared && !(group === undefined && this.conn.mode === 'direct')) {
        const merged = this.withSharedDelay(group);
        lastGroup = merged;
        this.group = merged;
      }
    }).catch((): void => {});
  }

  private power(): MaskPower {
    return connectionPower(this.conn);
  }

  private cleanupPending(): boolean {
    return homeHasPendingCleanup(this.conn.forward, this.conn.listenersOpen, this.conn.tunAttached,
      this.conn.vpnCreated, this.conn.hostState);
  }

  private interrupted(): boolean {
    return homeForwardInterrupted(this.conn.forward, this.conn.hostState);
  }

  private shouldStop(): boolean {
    return homeShouldStopRuntime(this.conn.intent, this.conn.forward, this.conn.listenersOpen, this.conn.tunAttached,
      this.conn.vpnCreated, this.conn.hostState);
  }

  private canToggle(): boolean {
    return this.interactive && (this.profileReady || this.shouldStop()) &&
      this.conn.state !== ConnectionState.Disconnecting &&
      !(this.conn.coreStarting && !this.conn.busy && !this.shouldStop());
  }

  private showError(message: ResourceStr): void {
    if (this.appeared && this.visible) {
      this.getUIContext().getPromptAction().showToast({ message: message, duration: 4000 });
    }
  }

  private async toggleRun(): Promise<void> {
    if (!this.canToggle() || (this.conn.busy && !this.shouldStop())) {
      return;
    }
    const shouldStop = this.shouldStop();
    try {
      if (shouldStop) {
        await this.conn.disconnect(this.context);
      } else {
        hilog.info(0x0A11, 'ArkClashBench', 'vpn_connect_click');
        await this.conn.connect(this.context);
      }
    } catch (e) {
      this.showError(homeRunFailureMessage((e as Error).message, this.cleanupPending(),
        shouldStop ? $r('app.string.dash_vpn_stop_failed') : $r('app.string.dash_vpn_connect_failed')));
    }
  }

  @Monitor('conn.backgroundConnectFailureId')
  onBackgroundConnectFailure(): void {
    if (!this.appeared || !this.visible || this.conn.backgroundConnectFailureId <= 0) {
      return;
    }
    this.showError(homeRunFailureMessage(this.conn.error, this.cleanupPending(),
      $r('app.string.dash_vpn_connect_failed'), this.interrupted()));
  }

  private statusText(): ResourceStr {
    if (this.conn.coreStarting && !this.conn.busy) {
      return $r('app.string.dash_core_starting');
    }
    if (this.conn.hostState === 'unknown' && !this.conn.busy) {
      return $r('app.string.dash_runtime_unknown');
    }
    if (this.cleanupPending() && this.conn.state !== ConnectionState.Disconnecting) {
      return $r('app.string.dash_cleanup_required');
    }
    if (this.interrupted() && this.conn.state !== ConnectionState.Disconnecting) {
      return $r('app.string.dash_vpn_interrupted');
    }
    if (this.conn.forward === 'paused') {
      return $r('app.string.dash_paused');
    }
    if (this.conn.connected) {
      return $r('app.string.status_connected');
    }
    if (this.conn.state === ConnectionState.Disconnecting) {
      return $r('app.string.status_disconnecting');
    }
    if (this.conn.forward === 'preparing' || this.conn.state === ConnectionState.Connecting) {
      return $r('app.string.status_connecting');
    }
    return $r('app.string.status_disconnected');
  }

  private statusColor(): ResourceColor {
    if (this.conn.coreStarting && !this.conn.busy) {
      return this.appStyle.palette.brand;
    }
    if (this.cleanupPending() || this.interrupted() || (this.conn.hostState === 'unknown' && !this.conn.busy)) {
      return $r('app.color.warning');
    }
    if (this.conn.connected) {
      return $r('app.color.success_foreground');
    }
    return this.power() === 'busy' ? this.appStyle.palette.brand : $r('sys.color.font_secondary');
  }

  private statusTap(): void {
    if (!this.interactive) { return; }
    if ((this.cleanupPending() || this.interrupted() || this.conn.hostState === 'unknown') &&
      this.conn.state !== ConnectionState.Disconnecting) {
      this.toggleRun();
    }
  }

  private nodeName(): ResourceStr {
    // 列表还在读取或内核刚就绪尚未查到运行配置时，不提前闪成「未添加配置」。
    if (this.profileLoaded && !this.profileReady && !this.conn.busy && !this.conn.coreReady) {
      return $r('app.string.home_no_profile');
    }
    if (this.group !== undefined && this.group.node !== '') {
      return this.group.node;
    }
    if (!this.profileLoaded || this.conn.coreStarting) {
      return $r('app.string.dash_loading_node');
    }
    if (!this.conn.coreReady && this.conn.mode !== 'direct') {
      return $r('app.string.proxy_core_idle');
    }
    return this.conn.mode === 'direct' ? $r('app.string.mode_direct') : $r('app.string.node_after_connect');
  }

  private nodeKey(): string {
    return this.group?.node ?? '';
  }

  private nodeOpacity(): number {
    return this.conn.mode === 'direct' ? DIRECT_OPACITY : 1;
  }

  // 未连接和切换中显示节点的地区和协议；已连接时长由 HeroStatusDetail 独立定时更新。
  private idleDetail(): string {
    if (this.group === undefined) {
      return '';
    }
    const detail = [nodeRegionName(this.group.node), this.group.type]
      .filter((part: string): boolean => part !== '').join(' · ');
    return detail !== '' ? detail : displayNodeText(this.group.group);
  }

  private latency(): ResourceStr {
    const delay = this.group?.delay ?? 0;
    if (delay === -1) { return $r('app.string.proxy_test_timeout'); }
    if (delay === -2) { return $r('app.string.proxy_test_failed'); }
    return delay > 0 ? `${delay}` : '—';
  }

  private openNodes(): void {
    if (this.interactive && this.profileReady && !this.conn.coreStarting && this.conn.mode !== 'direct') {
      this.onOpenNodes(this.group?.group ?? '');
    }
  }

  private testLatency(): void {
    if (!this.interactive || this.latencyTesting || this.conn.mode === 'direct') { return; }
    if (!this.conn.connected || this.group === undefined) {
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.dash_test_after_connect') });
      return;
    }
    this.onTestLatency(this.group.group);
  }

  // 内核启动中、连接中或刚连上等待代理出口探测时显示加载态，不沿用未连接时的直连地区（如 CN）。
  private badgeLoading(): boolean {
    if (this.conn.coreStarting || this.conn.state === ConnectionState.Connecting || this.conn.forward === 'preparing') {
      return true;
    }
    if (this.conn.connected && this.conn.mode !== 'direct') {
      const hasRoutedResult = this.probe.result?.routed === true;
      if (!hasRoutedResult && (!this.link.connected || !this.probe.routed || this.probe.busy || !this.probe.failed)) {
        return true;
      }
    }
    return false;
  }

  // 连接后仅以已走代理的实测出口为准；未连接、直连或还没测到时用节点名里的地区。
  private countryCode(): string {
    const measured = this.conn.connected && this.conn.mode !== 'direct' && this.probe.result?.routed === true ?
      this.probe.result.countryCode.toUpperCase() : '';
    return measured !== '' ? measured : nodeRegionCode(this.group?.node ?? '');
  }

  private maskWidth(): number {
    if (this.heroWidth <= 0) { return MASK_MAX_WIDTH; }
    return Math.min(MASK_MAX_WIDTH, this.heroWidth - MASK_SIDE * 2);
  }

  @Builder
  NodeBadge() {
    Stack() {
      Shape() {
        Path().commands(NODE_BADGE)
          .fill(this.conn.connected ? this.appStyle.palette.brandSoft : (this.appStyle.isDark ? '#14FFFFFF' : '#1F6078B0'))
          .strokeWidth(0)
          .animation({ duration: this.motionEnabled ? 500 : 0, curve: Curve.EaseOut })
      }
      .viewPort({ x: '0px', y: '0px', width: `${NODE_BADGE_VIEW}px`, height: `${NODE_BADGE_VIEW}px` })
      .width(52)
      .height(52)
      if (this.badgeLoading()) {
        LoadingProgress()
          .width(22)
          .height(22)
          .color(this.appStyle.palette.brand)
      } else if (this.countryCode() === '') {
        AppGlyph({ name: 'proxies', iconSize: 22,
          iconColor: this.conn.connected ? this.appStyle.palette.brand : $r('sys.color.font_secondary') })
      } else {
        Text(this.countryCode())
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(15)
          .fontWeight(FontWeight.Bold)
          .letterSpacing(0.4)
          .fontColor(this.conn.connected ? this.appStyle.palette.brand : $r('sys.color.font_secondary'))
          .maxLines(1)
      }
    }
    .width(52)
    .height(52)
    .accessibilityLevel('no')
  }

  // 名称拆出倍率/标签；占位文案（Resource）不拆。
  private nodeParts(): NodeNameParts {
    const name = this.nodeName();
    return typeof name === 'string' ? splitNodeTag(name) : EMPTY_NODE_PARTS;
  }

  private nodeTitle(): ResourceStr {
    const name = this.nodeName();
    return typeof name === 'string' ? displayNodeText(splitNodeTag(name).name) : name;
  }

  // 倍率标签：大于 1 偏暖（更耗流量），小于 1 偏绿，其余是中性灰。
  // 延迟胶囊：状态点 + 数字 + ms；测速中换成三个点。固定最小宽度，数字变长不挤旁边。
  @Builder
  LatencyPill() {
    Row({ space: 5 }) {
      Row()
        .width(6)
        .height(6)
        .borderRadius(3)
        .backgroundColor(dashboardDelayInk(this.group?.delay ?? 0))
        .animation({ duration: this.motionEnabled ? 250 : 0, curve: Curve.EaseOut })
      if (this.latencyTesting) {
        PulseDots({ motionEnabled: this.ambientActive })
      } else {
        Text() {
          Span(this.latency())
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(13.5)
            .fontWeight(600)
            .fontColor(dashboardDelayInk(this.group?.delay ?? 0))
          Span((this.group?.delay ?? 0) > 0 ? ' ms' : '')
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(10.5)
            .fontColor(dashboardDelayInk(this.group?.delay ?? 0))
        }
        .lineHeight(18)
        .height(18)
        .fontFeature('"tnum" on')
        .maxLines(1)
      }
    }
    .height(26)
    .constraintSize({ minWidth: LATENCY_PILL_MIN_WIDTH })
    .padding({ left: 9, right: 10 })
    .justifyContent(FlexAlign.Center)
    .borderRadius(13)
    .backgroundColor(dashboardDelayFill(this.group?.delay ?? 0, this.appStyle.palette.track))
    .accessibilityGroup(true)
    .accessibilityText(this.conn.connected ? $r('app.string.dash_latency') : $r('app.string.dash_last_latency'))
    .onClick((): void => { this.testLatency(); })
    .opacity(this.nodeOpacity())
    .animation({ duration: this.motionEnabled ? 350 : 0 })
  }

  // 节点行：国家徽章 + 名称（单行省略）；下面一行是状态 / 时长（固定宽度，秒数变化不推挤）、倍率标签，延迟胶囊靠右。
  @Builder
  NodeRow() {
    Row({ space: 12 }) {
      Column() {
        this.NodeBadge()
      }
      .opacity(this.nodeOpacity())
      .animation({ duration: this.motionEnabled ? 350 : 0 })
      Column({ space: 4 }) {
        Row({ space: 4 }) {
          // 以节点名为键：换节点时旧名上移淡出、新名从下方翻入。占位文案之间切换不换键，避免叠影。
          Stack({ alignContent: Alignment.Start }) {
            ForEach([this.nodeKey()], (_key: string): void => {
              Text(this.nodeTitle())
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(21)
                .lineHeight(26)
                .fontWeight(600)
                .fontColor($r('sys.color.font_primary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                // 按字符截断，省略号紧挨着下拉箭头。
                .wordBreak(WordBreak.BREAK_ALL)
                .transition(this.motionEnabled ? TransitionEffect.asymmetric(
                  TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: 12 })),
                  TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: -12 })))
                  .animation({ duration: 350, curve: ENTER_CURVE }) : TransitionEffect.IDENTITY)
            }, (key: string): string => key)
          }
          .flexShrink(1)
          AppGlyph({ name: 'chevronDown', iconSize: 16, iconColor: $r('sys.color.font_tertiary') })
            .visibility(this.profileReady && !this.conn.coreStarting ? Visibility.Visible : Visibility.Hidden)
        }
        // 给定整行宽度，长节点名才会让出箭头的位置。
        .width('100%')
        .height(26)
        .opacity(this.nodeOpacity())
        .animation({ duration: this.motionEnabled ? 350 : 0 })
        .onClick((): void => { this.openNodes(); })
        .accessibilityGroup(true)
        Row({ space: 8 }) {
          Row({ space: 6 }) {
            Row({ space: 5 }) {
              // 用背景色画圆点：Circle.fill 不参与属性动画，状态切色时会跳变。
              Row()
                .width(6)
                .height(6)
                .borderRadius(3)
                .backgroundColor(this.statusColor())
                .animation({ duration: this.motionEnabled ? 250 : 0, curve: Curve.EaseOut })
              Text(this.statusText())
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(13)
                .lineHeight(18)
                .height(18)
                .fontWeight(600)
                .fontColor(this.statusColor())
                .maxLines(1)
            }
            .flexShrink(0)
            .alignItems(VerticalAlign.Center)
            .onClick((): void => { this.statusTap(); })
            .accessibilityGroup(true)
            HeroStatusDetail({ visible: this.visible, idleDetail: this.idleDetail() })
            if (this.nodeParts().tag !== '') {
              NodeTagChip({ tag: this.nodeParts().tag, multiplier: this.nodeParts().multiplier, vertical: 2 })
            }
          }
          .layoutWeight(1)
          .alignItems(VerticalAlign.Center)
          .clip(true)
          this.LatencyPill()
        }
        .width('100%')
        .height(26)
        .alignItems(VerticalAlign.Center)
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
    }
    .width('100%')
    .height(NODE_ROW_HEIGHT)
    .alignItems(VerticalAlign.Center)
    .padding({ left: 4, right: 4 })
  }

  private enterMotion(duration: number, delay: number, curve: ICurve = ENTER_CURVE): AnimateParam {
    return this.entering ? { duration: duration, delay: delay, curve: curve } : { duration: 0 };
  }

  build() {
    Column() {
      Column() {
        this.NodeRow()
      }
      .width('100%')
      .opacity(this.shown ? 1 : 0)
      .translate({ y: this.shown ? 0 : ENTER_RISE })
      .animation(this.enterMotion(500, 60))
      Row() {
        DashboardMask({
          power: this.power(),
          stale: this.conn.connected && this.stats.stale,
          failedTrigger: this.conn.connectFailureId,
          motionEnabled: this.motionEnabled,
          ambientActive: this.ambientActive,
          interactive: this.canToggle(),
          maskWidth: this.maskWidth(),
          label: homeRunActionLabel(this.conn.intent, this.conn.forward, this.conn.listenersOpen, this.conn.tunAttached,
            this.conn.vpnCreated, this.conn.hostState),
          entering: this.entering,
          onToggle: (): void => { this.toggleRun(); }
        })
      }
      .width('100%')
      .height(this.maskWidth() * MASK_VIEW_HEIGHT / MASK_VIEW_WIDTH)
      .justifyContent(FlexAlign.Center)
      .margin({ top: 18 })
      .opacity(this.shown ? (this.conn.coreStarting && !this.conn.busy ? 0.6 : 1) : 0)
      .scale({ x: this.shown ? 1 : ENTER_MASK_SCALE, y: this.shown ? 1 : ENTER_MASK_SCALE })
      .animation(this.enterMotion(700, 120, ENTER_MASK_CURVE))
      Row() {
        HeroRateColumn({ upload: false, motionEnabled: this.motionEnabled })
        HeroRateColumn({ upload: true, motionEnabled: this.motionEnabled })
      }
      .width('100%')
      .padding({ left: MASK_SIDE, right: MASK_SIDE })
      .margin({ top: 8 })
      .opacity(this.shown ? 1 : 0)
      .translate({ y: this.shown ? 0 : ENTER_RISE })
      .animation(this.enterMotion(500, 240))
    }
    .width('100%')
    .padding({ bottom: 14 })
    .onAppear((): void => { this.shown = true; })
    .translate({ y: parallaxShift(this.scroll.offset) })
    .scale({ x: 1 - parallaxProgress(this.scroll.offset) * PARALLAX_SHRINK,
      y: 1 - parallaxProgress(this.scroll.offset) * PARALLAX_SHRINK, centerY: 0 })
    .opacity(1 - parallaxProgress(this.scroll.offset))
    .onSizeChange((_previous: SizeOptions, current: SizeOptions): void => { this.heroWidth = Number(current.width); })
  }
}
