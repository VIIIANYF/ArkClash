import { adaptiveSheet } from '../../components/WindowInsets';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { common } from '@kit.AbilityKit';
import { connection, Connection } from '../../client/Connection';
import { memoryStats, MemoryStats, uiMemoryStats, UiMemoryStats } from '../../client/Stats';
import { dashboardTraffic } from './DashboardFormat';
import { AppGlyph } from '../../components/AppGlyph';
import { LabeledValue } from '../../components/Labels';
import { ScrollSheet } from '../../components/ScrollSheet';
import { DASHBOARD_CARD, PAGE_GUTTER } from '../../components/Theme';
import { DashboardCardHeader } from './DashboardCardHeader';

const MEMORY_POLL_MS = 5000;

@ComponentV2
export struct DashboardMemory {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param visible: boolean = false;
  @Param interactive: boolean = true;
  @Local conn: Connection = connection;
  @Local core: MemoryStats = memoryStats;
  @Local ui: UiMemoryStats = uiMemoryStats;
  @Local details: boolean = false;
  private detailScroller: Scroller = new Scroller();
  // 只把格式化后确实发生可见变化的派生值提交到卡片树，避免切页和 5 秒轮询空转重建。
  @Local private staleState: boolean = false;
  @Local private appAmount: string = '—';
  @Local private coreAmount: string = '—';
  @Local private appPercent: number = 0;
  @Local private corePercent: number = 0;
  private timer: number = -1;
  private resumedAt: number = 0;
  private context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;

  aboutToAppear(): void {
    this.sync();
  }

  aboutToDisappear(): void {
    this.stop();
  }

  @Monitor('visible', 'conn.state', 'conn.coreReady', 'conn.hostState')
  sync(): void {
    if (!this.visible) {
      this.details = false;
      this.stop();
      return;
    }
    const now = Date.now();
    if (this.timer === -1) {
      this.resumedAt = now;
    }
    if (this.conn.coreReady) {
      this.core.start(this.context.filesDir, 'dashboard-memory');
    } else {
      this.core.stop('dashboard-memory');
      if (this.conn.hostState === 'stopped') {
        this.core.reset();
      }
    }
    this.refreshSnapshot(now);
    if (this.timer === -1) {
      // 刚切页回来且样本仍在 5 秒有效期内时不重复发起 hidebug IPC，把帧预算留给切页与首屏渲染。
      if (this.ui.sampledAt === 0 || this.ui.failed || now - this.ui.sampledAt >= MEMORY_POLL_MS) {
        this.ui.refresh();
      }
      this.timer = setInterval((): void => {
        this.refreshSnapshot(Date.now());
        this.ui.refresh();
      }, MEMORY_POLL_MS);
    }
  }

  @Monitor('ui.pssSwapBytes', 'ui.rssBytes', 'ui.sampledAt', 'ui.failed',
    'core.corePssSwapBytes', 'core.coreBytes', 'core.received', 'core.sampledAt', 'core.failed')
  onSamplesChanged(): void {
    this.refreshSnapshot(Date.now());
  }

  private stop(): void {
    this.core.stop('dashboard-memory');
    this.ui.stop();
    if (this.timer !== -1) {
      clearInterval(this.timer);
      this.timer = -1;
    }
  }

  private usePss(): boolean {
    return !this.conn.coreReady || !this.core.received || this.core.corePssSwapBytes > 0;
  }

  private appMetricBytes(): number {
    return this.usePss() ? this.ui.pssSwapBytes : this.ui.rssBytes;
  }

  private coreMetricBytes(): number {
    if (!this.conn.coreReady || !this.core.received) {
      return 0;
    }
    return this.usePss() ? this.core.corePssSwapBytes : this.core.coreBytes;
  }

  private refreshSnapshot(now: number): void {
    const uiAnchor = Math.max(this.ui.sampledAt, this.resumedAt);
    const coreAnchor = Math.max(this.core.sampledAt, this.resumedAt);
    const nextStale = this.ui.failed || this.core.failed ||
      (this.ui.sampledAt > 0 && now - uiAnchor > 10000) ||
      (this.conn.coreReady && this.core.sampledAt > 0 && now - coreAnchor > 5000);
    const appBytes = this.appMetricBytes();
    const coreBytes = this.coreMetricBytes();
    const total = appBytes + coreBytes;
    const nextAppAmount = this.ui.sampledAt > 0 ? dashboardTraffic(appBytes) : '—';
    const nextCoreAmount = this.conn.coreReady && this.core.received ? dashboardTraffic(coreBytes) : '—';
    // 进度条按 0.5% 步进量化，忽略不足 1vp 的细微字节波动，静止待机时不触发无意义重绘。
    const nextAppPercent = this.ui.sampledAt > 0 && total > 0 ? Math.round((appBytes / total) * 200) / 2 : 0;
    const nextCorePercent = this.conn.coreReady && this.core.received && total > 0 ?
      Math.round((coreBytes / total) * 200) / 2 : 0;

    if (this.staleState !== nextStale) { this.staleState = nextStale; }
    if (this.appAmount !== nextAppAmount) { this.appAmount = nextAppAmount; }
    if (this.coreAmount !== nextCoreAmount) { this.coreAmount = nextCoreAmount; }
    if (this.appPercent !== nextAppPercent) { this.appPercent = nextAppPercent; }
    if (this.corePercent !== nextCorePercent) { this.corePercent = nextCorePercent; }
  }

  @Builder
  Details() {
    ScrollSheet({
      heading: $r('app.string.card_memory'),
      showClose: true,
      scroller: this.detailScroller,
      onClose: (): void => { this.details = false; }
    }) {
      DashboardMemoryDetails({ conn: this.conn, core: this.core, ui: this.ui, stale: this.staleState,
        scroller: this.detailScroller })
    }
  }

  build() {
    Column({ space: 12 }) {
      // 过期提示与详情箭头放在标题行右侧占位，不为错误态或编辑态改动布局高度。
      Row({ space: 8 }) {
        Row() {
          DashboardCardHeader({ title: $r('app.string.card_memory'), glyph: 'memory' })
        }
        .layoutWeight(1)
        Text($r('app.string.dash_memory_stale'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(12)
          .lineHeight(18)
          .height(18)
          .fontColor($r('app.color.warning'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ maxWidth: '52%' })
          .visibility(this.staleState ? Visibility.Visible : Visibility.Hidden)
        AppGlyph({ name: 'chevronForward', iconSize: 14, iconColor: $r('sys.color.font_tertiary') })
          .visibility(this.interactive ? Visibility.Visible : Visibility.Hidden)
      }
      .width('100%')
      .height(18)
      Column({ space: 10 }) {
        DashboardMemoryMeter({ label: $r('app.string.dash_memory_app'), sharePercent: this.appPercent,
          amount: this.appAmount, color: this.appStyle.palette.brand })
        DashboardMemoryMeter({ label: $r('app.string.dash_memory_core'), sharePercent: this.corePercent,
          amount: this.coreAmount, color: this.appStyle.palette.dashSeriesSecondary })
      }
      .alignItems(HorizontalAlign.Start)
      .width('100%')
    }
    .alignItems(HorizontalAlign.Start)
    .attributeModifier(DASHBOARD_CARD)
    .backgroundColor(this.appStyle.palette.cardBackground)
    .onClick((): void => { if (this.interactive) { this.details = true; } })
    .bindSheet($$this.details, this.Details, adaptiveSheet({
      detents: [SheetSize.MEDIUM, SheetSize.LARGE], scrollSizeMode: ScrollSizeMode.CONTINUOUS,
      systemMaterial: this.appStyle.sheetMaterial(), showClose: false, dragBar: false
    }))
  }
}

/** 内存详情抽屉独立组件：仅在抽屉打开时订阅原始字节与采样时间，不影响首页卡片常驻开销。 */
@ComponentV2
struct DashboardMemoryDetails {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require conn: Connection;
  @Param @Require core: MemoryStats;
  @Param @Require ui: UiMemoryStats;
  @Param stale: boolean = false;
  @Param scroller: Scroller = new Scroller();

  private usePss(): boolean {
    return !this.conn.coreReady || !this.core.received || this.core.corePssSwapBytes > 0;
  }

  private totalRss(): number {
    return this.ui.rssBytes + (this.conn.coreReady && this.core.received ? this.core.coreBytes : 0);
  }

  private totalPssSwap(): number {
    return this.ui.pssSwapBytes + (this.conn.coreReady && this.core.received ? this.core.corePssSwapBytes : 0);
  }

  private memoryReady(): boolean {
    return this.ui.sampledAt > 0 && (this.conn.coreReady ? this.core.received :
      this.conn.hostState === 'stopped');
  }

  build() {
    Scroll(this.scroller) {
      Column({ space: 16 }) {
        Column({ space: 8 }) {
          if (this.usePss()) {
            LabeledValue({ label: $r('app.string.dash_total_pss_swap'),
              value: this.memoryReady() ? dashboardTraffic(this.totalPssSwap()) : '—' })
              .width('100%')
          }
          LabeledValue({ label: $r('app.string.dash_total_rss'),
            value: this.memoryReady() ? dashboardTraffic(this.totalRss()) : '—' })
            .width('100%')
        }
        .width('100%')
        .padding({ left: 5, right: 5 })
        Column({ space: 12 }) {
          Text($r('app.string.dash_memory_app'))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(15)
            .lineHeight(20)
            .fontWeight(600)
          LabeledValue({ label: $r('app.string.dash_ui_pss_swap'),
            value: this.ui.sampledAt > 0 ? dashboardTraffic(this.ui.pssSwapBytes) : '—' })
            .width('100%')
          LabeledValue({ label: $r('app.string.dash_ui_rss'),
            value: this.ui.sampledAt > 0 ? dashboardTraffic(this.ui.rssBytes) : '—' })
            .width('100%')
          Text(this.ui.sampledAt > 0 ? new Date(this.ui.sampledAt).toLocaleString() : '—')
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(12)
            .lineHeight(16)
            .fontColor($r('sys.color.font_tertiary'))
            .width('100%')
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding(16)
        .borderRadius(22)
        .backgroundColor(this.appStyle.palette.tileBackground)
        Column({ space: 12 }) {
          Text($r('app.string.dash_memory_core'))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(15)
            .lineHeight(20)
            .fontWeight(600)
          if (this.core.corePssSwapBytes > 0) {
            LabeledValue({ label: $r('app.string.dash_vpn_pss_swap'),
              value: this.core.sampledAt > 0 ? dashboardTraffic(this.core.corePssSwapBytes) : '—' })
              .width('100%')
          }
          LabeledValue({ label: $r('app.string.dash_vpn_rss'),
            value: this.core.sampledAt > 0 ? dashboardTraffic(this.core.coreBytes) : '—' })
            .width('100%')
          Text(this.core.sampledAt > 0 ? new Date(this.core.sampledAt).toLocaleString() : '—')
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(12)
            .lineHeight(16)
            .fontColor($r('sys.color.font_tertiary'))
            .width('100%')
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding(16)
        .borderRadius(22)
        .backgroundColor(this.appStyle.palette.tileBackground)
        Text($r('app.string.dash_memory_stale'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(12)
          .lineHeight(16)
          .height(16)
          .fontColor($r('app.color.warning'))
          .width('100%')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .visibility(this.stale ? Visibility.Visible : Visibility.Hidden)
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, bottom: 24 })
    }
    .width('100%')
    .height('100%')
    .align(Alignment.TopStart)
    .clipContent(ContentClipMode.SAFE_AREA)
    .scrollBar(BarState.Off)
  }
}

/** 内存卡的一行：名称、占两者合计比例的细条和内存占用数值（优先 PSS + SwapPss）。 */
@ComponentV2
struct DashboardMemoryMeter {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require label: ResourceStr;
  @Param sharePercent: number = 0;
  @Param amount: string = '—';
  @Param color: ResourceColor = Color.Transparent;

  build() {
    Row({ space: 10 }) {
      Text(this.label)
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(13)
        .minFontSize(9)
        .maxFontSize(13)
        .fontColor($r('sys.color.font_secondary'))
        .maxLines(1)
        .width(34)
      Row() {
        Row()
          .width(`${this.sharePercent}%`)
          .height(6)
          .borderRadius(3)
          .backgroundColor(this.color)
      }
      .layoutWeight(1)
      .height(6)
      .borderRadius(3)
      .backgroundColor(this.appStyle.palette.track)
      .clip(true)
      Text(this.amount)
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(13)
        .minFontSize(9)
        .maxFontSize(13)
        .fontWeight(600)
        .fontFeature('"tnum" on')
        .textAlign(TextAlign.End)
        .maxLines(1)
        .width(72)
    }
    .width('100%')
    .height(18)
  }
}
