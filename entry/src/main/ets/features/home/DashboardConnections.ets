import { common } from '@kit.AbilityKit';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { connection, Connection } from '../../client/Connection';
import { DiagnosticFeedTarget, diagnosticStats, DiagnosticStats } from '../../client/Diagnostics';
import { uiResourceText } from '../../components/ResourceText';
import { DASHBOARD_CARD } from '../../components/Theme';
import { WindowInsets, windowInsets } from '../../components/WindowInsets';
import { AppGlyph } from '../../components/AppGlyph';
import { traffic, Traffic, TrafficSample } from '../../client/Traffic';
import { DashboardCardHeader } from './DashboardCardHeader';
import { dashboardLink, DashboardLink } from './DashboardLink';
import { dashboardCount, dashboardRateValue } from './DashboardFormat';
import { DashboardSparkline } from './DashboardSparkline';

// 下行走势图的满刻度至少 16 KB/s。
const MIN_RATE_PEAK = 16 * 1024;
// 请求和 DNS 走势的满刻度至少为每秒 4 次，零星一次不顶满。
const MIN_COUNT_PEAK = 4;

@ComponentV2
export struct DashboardConnections {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param visible: boolean = false;
  @Param interactive: boolean = true;
  @Event onOpen: (target: DiagnosticFeedTarget) => void = (_target: DiagnosticFeedTarget): void => {};
  @Local private conn: Connection = connection;
  // 卡片和采样都跟随隔帧的连接状态（DashboardLink），连接、断开那一帧不重算这张卡。
  @Local private link: DashboardLink = dashboardLink;
  @Local private stats: DiagnosticStats = diagnosticStats;
  @Local private flow: Traffic = traffic;
  private context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;

  aboutToAppear(): void {
    this.sync();
  }

  aboutToDisappear(): void {
    this.stats.stop();
    this.flow.stop('dashboard-connections');
  }

  @Monitor('flow.sampledAt')
  sample(): void {
    if (this.visible && this.link.connected) { this.stats.sample(); }
  }

  @Monitor('visible', 'conn.state', 'conn.coreReady', 'conn.hostState', 'conn.bootId', 'conn.configRevision',
    'link.connected')
  sync(): void {
    const ready = this.conn.coreReady && this.conn.hostState === 'running';
    this.stats.observe(this.context.filesDir, this.visible, ready, this.conn.bootId, this.conn.configRevision);
    if (this.visible && this.link.connected) {
      this.flow.start(this.context.filesDir, 'dashboard-connections');
    } else {
      this.flow.stop('dashboard-connections');
    }
  }

  build() {
    Column({ space: 12 }) {
      DashboardCardHeader({ title: $r('app.string.card_conn_stats'), glyph: 'connections' })
      // 三块磁贴各自订阅自己的数据流，每秒下行速率推送只重绘实时块，不波及近期请求与 DNS 走势图。
      Row({ space: 8 }) {
        LiveConnectionTile({
          interactive: this.interactive,
          onOpen: (): void => { this.onOpen('live'); }
        })
          .layoutWeight(1)
        RecentConnectionTile({
          interactive: this.interactive,
          onOpen: (): void => { this.onOpen('recent'); }
        })
          .layoutWeight(1)
        DnsConnectionTile({
          interactive: this.interactive,
          onOpen: (): void => { this.onOpen('dns'); }
        })
          .layoutWeight(1)
      }
      .width('100%')
    }
    .alignItems(HorizontalAlign.Start)
    .attributeModifier(DASHBOARD_CARD)
    .backgroundColor(this.appStyle.palette.cardBackground)
    .id('dashboard_diagnostics')
    .accessibilityText($r('app.string.card_conn_stats'))
  }
}

@ComponentV2
struct LiveConnectionTile {
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private link: DashboardLink = dashboardLink;
  @Local private stats: DiagnosticStats = diagnosticStats;
  @Local private flow: Traffic = traffic;
  @Local private trend: number[] = [];
  @Param interactive: boolean = true;
  @Event onOpen: () => void = (): void => {};

  aboutToAppear(): void {
    this.updateTrend();
  }

  @Monitor('flow.sampledAt', 'link.connected')
  updateTrend(): void {
    if (!this.link.connected) {
      if (this.trend.length > 0) {
        this.trend = [];
      }
      return;
    }
    this.trend = this.flow.samples.map((sample: TrafficSample): number => sample.available ? sample.down : 0);
  }

  private caption(): ResourceStr {
    if (!this.link.connected) {
      return $r('app.string.status_disconnected');
    }
    if (this.flow.stale) {
      return '—';
    }
    const rate = dashboardRateValue(this.flow.down);
    return `↓ ${rate.amount} ${rate.unit}`;
  }

  private accent(): ResourceColor {
    return this.link.connected ? this.appStyle.palette.brand : $r('sys.color.font_tertiary');
  }

  build() {
    ConnectionStatTile({
      label: $r('app.string.dash_conn_live'),
      count: this.stats.live,
      caption: this.caption(),
      captionColor: this.accent(),
      trendColor: this.accent(),
      filled: this.link.connected,
      trend: this.trend,
      minPeak: MIN_RATE_PEAK,
      interactive: this.interactive,
      onPress: this.onOpen
    })
  }
}

@ComponentV2
struct RecentConnectionTile {
  @Local private link: DashboardLink = dashboardLink;
  @Local private stats: DiagnosticStats = diagnosticStats;
  @Param interactive: boolean = true;
  @Event onOpen: () => void = (): void => {};

  private caption(): ResourceStr {
    return this.link.connected ? $r('app.string.dash_conn_failed', this.stats.failed) : '—';
  }

  build() {
    ConnectionStatTile({
      label: $r('app.string.dash_conn_recent'),
      count: this.stats.recent,
      caption: this.caption(),
      captionColor: this.link.connected && this.stats.failed > 0 ? $r('app.color.status_error') :
        $r('sys.color.font_tertiary'),
      trendColor: this.link.connected ? $r('app.color.warning') : $r('sys.color.font_tertiary'),
      filled: this.link.connected,
      trend: this.link.connected ? this.stats.requestTrend : [],
      minPeak: MIN_COUNT_PEAK,
      interactive: this.interactive,
      onPress: this.onOpen
    })
  }
}

@ComponentV2
struct DnsConnectionTile {
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private link: DashboardLink = dashboardLink;
  @Local private stats: DiagnosticStats = diagnosticStats;
  @Param interactive: boolean = true;
  @Event onOpen: () => void = (): void => {};

  private caption(): ResourceStr {
    if (!this.link.connected || this.stats.dns === 0) {
      return '—';
    }
    // 两个计数分别读取，极端时缓存数可能比总数多一条。
    const percent = Math.min(100, Math.round(this.stats.dnsCached * 100 / this.stats.dns));
    return $r('app.string.dash_conn_cached', `${percent}%`);
  }

  build() {
    ConnectionStatTile({
      label: $r('app.string.dash_conn_dns'),
      count: this.stats.dns,
      caption: this.caption(),
      captionColor: $r('sys.color.font_tertiary'),
      trendColor: this.link.connected ? this.appStyle.palette.brand : $r('sys.color.font_tertiary'),
      filled: this.link.connected,
      trend: this.link.connected ? this.stats.dnsTrend : [],
      minPeak: MIN_COUNT_PEAK,
      interactive: this.interactive,
      onPress: this.onOpen
    })
  }
}

@ComponentV2
struct ConnectionStatTile {
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private insets: WindowInsets = windowInsets();
  @Local private narrow: boolean = false;
  @Param @Require label: ResourceStr;
  @Param count: number = 0;
  @Param caption: ResourceStr = '';
  @Param captionColor: ResourceColor = Color.Transparent;
  @Param trend: number[] = [];
  @Param trendColor: ResourceColor = Color.Transparent;
  @Param filled: boolean = false;
  @Param minPeak: number = 1;
  @Param interactive: boolean = true;
  @Event onPress: () => void = (): void => {};

  private spoken(): string {
    const context = this.getUIContext();
    return `${uiResourceText(context, this.label)} ${dashboardCount(this.count)} ` +
      uiResourceText(context, this.caption);
  }

  build() {
    Button({ type: ButtonType.Normal, stateEffect: true }) {
      Column({ space: 2 }) {
        Row({ space: this.insets.wide && this.narrow ? 1 : 4 }) {
          Text(this.label)
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(12.5)
            .minFontSize(this.insets.wide && this.narrow ? 10 : 0)
            .maxFontSize(12.5)
            .lineHeight(17)
            .height(17)
            .fontWeight(500)
            .fontColor($r('sys.color.font_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          AppGlyph({ name: 'chevronForward', iconSize: 12, iconColor: $r('sys.color.font_tertiary') })
            // 编辑组件时磁贴不能点开，箭头一并收起。
            .visibility(this.interactive ? Visibility.Visible : Visibility.Hidden)
        }
        .width('100%')
        .height(17)
        Text(dashboardCount(this.count))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(22)
          .minFontSize(16)
          .maxFontSize(22)
          .heightAdaptivePolicy(TextHeightAdaptivePolicy.MIN_FONT_SIZE_FIRST)
          .lineHeight(28)
          .height(28)
          .width('100%')
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .fontFeature('"tnum" on')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.caption)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(12)
          .minFontSize(9)
          .maxFontSize(12)
          .heightAdaptivePolicy(TextHeightAdaptivePolicy.MIN_FONT_SIZE_FIRST)
          .height(16)
          .width('100%')
          .fontColor(this.captionColor)
          .fontFeature('"tnum" on')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Column() {
          DashboardSparkline({ values: this.trend, color: this.trendColor, filled: this.filled,
            minPeak: this.minPeak })
        }
        .width('100%')
        .margin({ top: 4 })
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .padding({ left: this.insets.wide && this.narrow ? 8 : 14,
      right: this.insets.wide && this.narrow ? 6 : 12, top: 12, bottom: 11 })
    .onSizeChange((_before: SizeOptions, size: SizeOptions): void => { this.narrow = Number(size.width) < 94; })
    .borderRadius(18)
    .backgroundColor(this.appStyle.palette.tileBackground)
    // 编辑态不用 enabled(false)：系统会把按钮内容整体调淡。
    .stateEffect(this.interactive)
    .hitTestBehavior(this.interactive ? HitTestMode.Default : HitTestMode.None)
    .accessibilityText(this.spoken())
    .onClick((): void => { if (this.interactive) { this.onPress(); } })
  }
}
