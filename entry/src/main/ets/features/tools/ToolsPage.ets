import { common } from '@kit.AbilityKit';
import { appUpdateState, AppUpdateState } from '../../client/AppUpdate';
import { BackgroundKeep, backgroundKeep } from '../../client/BackgroundKeep';
import { Connection, connection } from '../../client/Connection';
import { DiagnosticStats, diagnosticStats } from '../../client/Diagnostics';
import { GeneralSettingsState, generalSettingsState } from '../../client/GeneralSettings';
import { TrafficUsage, trafficUsage } from '../../client/TrafficUsage';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { HeaderSearch } from '../../components/HeaderSearch';
import { IllustratedEmpty } from '../../components/IllustratedEmpty';
import { ListRow } from '../../components/ListRow';
import { uiResourceText } from '../../components/ResourceText';
import { measureRowRect, rowCornerRadii } from '../../components/RowExpandTransition';
import { TabPage } from '../../components/TabPage';
import { DestinationSearchState } from '../../components/ScrollDestination';
import {
  CARD_RADIUS, FLOATING_BAR_INSET, PAGE_GUTTER, TAB_HEADER_HEIGHT, TAB_TITLE_LINE_HEIGHT, TAB_TITLE_SIZE
} from '../../components/Theme';
import { WindowInsets, windowInsets } from '../../components/WindowInsets';
import { SettingsSection } from './SettingsSection';
import {
  ToolGroup, ToolRowOrigin, ToolsEntry, toolEntryValue, toolEntryValueDot, toolGroupEntries, toolRowId
} from './ToolRowMeta';
import { ToolRoute } from './ToolRoutes';
import {
  buildToolSearchIndex, filterToolSearchItems, splitToolHighlight, ToolHighlightSegment, ToolSearchItem
} from './ToolSearchIndex';
import { toolsSummary, ToolsSummaryState } from './ToolsSummary';
import { SymbolIcon } from '../../components/SymbolIcon';

/** 单行工具入口：各行只订阅自己路由用到的实时状态，连接/流量等每秒推送只刷新对应的 1-2 行，不波及整页。 */
@ComponentV2
struct ToolEntryRow {
  @Param @Require entry: ToolsEntry;
  @Param selected: boolean = false;
  @Local private appStyle: AppearanceState = appAppearance;
  @Event onTap: () => void = (): void => {};
  @Local private conn: Connection = connection;
  @Local private keep: BackgroundKeep = backgroundKeep;
  @Local private stats: DiagnosticStats = diagnosticStats;
  @Local private usage: TrafficUsage = trafficUsage;
  @Local private general: GeneralSettingsState = generalSettingsState;
  @Local private updates: AppUpdateState = appUpdateState;
  @Local private summary: ToolsSummaryState = toolsSummary;

  build() {
    ListRow({
      iconName: this.entry.icon,
      iconColor: this.selected ? this.appStyle.palette.brand : $r('sys.color.icon_secondary'),
      titleColor: this.selected ? this.appStyle.palette.brand : $r('sys.color.font_primary'),
      chevron: !this.selected,
      title: this.entry.title,
      value: toolEntryValue(this.entry.route, this.conn, this.keep, this.stats,
        this.usage, this.general, this.updates, this.summary),
      valueDot: toolEntryValueDot(this.entry.route, this.conn, this.keep, this.stats, this.updates),
      onTap: this.onTap
    })
  }
}

/** 工具一级页：按工具 v3 设计稿分为 5 组，并支持标题栏原地展开搜索设置。 */
@ComponentV2
export struct ToolsPage {
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private insets: WindowInsets = windowInsets();
  @Local private conn: Connection = connection;
  @Local private stats: DiagnosticStats = diagnosticStats;
  @Local private usage: TrafficUsage = trafficUsage;
  @Local private general: GeneralSettingsState = generalSettingsState;
  @Local private summary: ToolsSummaryState = toolsSummary;
  @Local private searching: boolean = false;
  private readonly listSearch: DestinationSearchState = new DestinationSearchState();
  @Param selectedRoute: string = '';
  @Local private searchQuery: string = '';
  @Param @Require scroller: Scroller;
  @Param topInset: number = 0;
  @Param visible: boolean = false;
  @Param reduceMotion: boolean = true;
  /** 顶层转场覆盖层宿主容器的 id，用于把被点行坐标换算到覆盖层坐标系。 */
  @Param transitionHostId: string = '';
  /** 系统返回时由宿主递增，搜索开着就先收起搜索。 */
  @Param closeSearchSignal: number = 0;
  @Event onScrollDirection: (down: boolean) => void = (_down: boolean): void => {};
  @Event onSearchingChanged: (searching: boolean) => void = (_searching: boolean): void => {};
  @Event onOpen: (route: ToolRoute, origin?: ToolRowOrigin) => void =
    (_route: ToolRoute, _origin?: ToolRowOrigin): void => {};
  private readonly searchIndex: ToolSearchItem[] = buildToolSearchIndex();

  aboutToAppear(): void {
    this.summary.seedFromCache();
    this.syncVisibility();
  }

  aboutToDisappear(): void {
    this.stats.stop('tools');
    this.usage.stop('tools');
  }

  @Monitor('closeSearchSignal')
  handleCloseSearchSignal(): void {
    if (this.searching) {
      this.setSearchOpen(false);
    }
  }

  @Monitor('visible', 'conn.coreReady', 'conn.hostState', 'conn.bootId', 'conn.configRevision')
  syncVisibility(): void {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (context === undefined) {
      return;
    }
    const ready = this.conn.coreReady && this.conn.hostState === 'running';
    this.stats.observe(context.filesDir, this.visible, ready, this.conn.bootId, this.conn.configRevision, 'tools');
    this.usage.observe(context.filesDir, this.visible, ready, this.conn.bootId, 'tools');
    if (this.visible) {
      this.summary.refresh(context).catch((): void => {});
    }
  }

  private setSearchOpen(open: boolean): void {
    if (this.searching === open && (open || this.searchQuery === '')) {
      return;
    }
    this.searching = open;
    if (!open) {
      this.searchQuery = '';
    }
    this.onSearchingChanged(open);
  }

  private openFromSearch(route: ToolRoute): void {
    this.setSearchOpen(false);
    this.onOpen(route);
  }

  private openFromRow(entry: ToolsEntry, index: number, count: number): void {
    if (this.reduceMotion) {
      this.onOpen(entry.route);
      return;
    }
    const rowId = toolRowId(entry.route);
    const rect = measureRowRect(this.getUIContext(), rowId, this.transitionHostId,
      rowCornerRadii(index, count, CARD_RADIUS));
    if (rect === undefined) {
      this.onOpen(entry.route);
      return;
    }
    const origin: ToolRowOrigin = { entry: entry, rowId: rowId, rect: rect };
    this.onOpen(entry.route, origin);
  }

  private groupEntries(group: ToolGroup): ToolsEntry[] {
    return toolGroupEntries(group, this.general.saved.captureLogs);
  }

  private filteredSearchItems(): ToolSearchItem[] {
    const ui = this.getUIContext();
    return filterToolSearchItems(
      this.searchIndex,
      this.searchQuery,
      (item: ToolSearchItem): string => uiResourceText(ui, item.title),
      (item: ToolSearchItem): string => uiResourceText(ui, item.section)
    );
  }

  @Builder
  TitleText() {
    Text($r('app.string.tab_tools'))
      .fontFamily(this.appStyle.fontFamily)
      .fontSize(TAB_TITLE_SIZE)
      .lineHeight(TAB_TITLE_LINE_HEIGHT)
      .fontWeight(600)
      .fontColor($r('sys.color.font_primary'))
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
  }

  @Builder
  Toolbar() {
    Row() {
      HeaderSearch({
        dest: this.listSearch,
        title: (): void => this.TitleText(),
        open: this.searching,
        query: this.searchQuery,
        placeholder: $r('app.string.tools_search_placeholder'),
        searchLabel: $r('app.string.tools_search_placeholder'),
        clearLabel: $r('app.string.header_search_clear'),
        closeLabel: $r('app.string.header_search_close'),
        motionEnabled: !this.reduceMotion,
        onOpen: (): void => this.setSearchOpen(true),
        onClose: (): void => this.setSearchOpen(false),
        onQuery: (nextQuery: string): void => { this.searchQuery = nextQuery; }
      })
        .layoutWeight(1)
    }
    .width('100%')
    .height(TAB_HEADER_HEIGHT)
    .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER })
  }

  @Builder
  SearchHitRow(item: ToolSearchItem) {
    Row({ space: 12 }) {
      Column() {
        SymbolIcon({ symbol: item.icon, iconSize: 22, iconColor: $r('sys.color.icon_secondary') })
      }
      .width(40)
      .height(40)
      .borderRadius(12)
      .backgroundColor(this.appStyle.palette.tileBackground)
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Center)

      Column({ space: 2 }) {
        Text() {
          ForEach(splitToolHighlight(uiResourceText(this.getUIContext(), item.title), this.searchQuery),
            (segment: ToolHighlightSegment): void => {
              Span(segment.text)
                .fontColor(segment.highlighted ? this.appStyle.palette.brand : $r('sys.color.font_primary'))
            }, (segment: ToolHighlightSegment, index: number): string => `${index}:${segment.highlighted}:${segment.text}`)
        }
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(16)
        .lineHeight(22)
        .fontWeight(FontWeight.Medium)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })

        Text(item.section)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(13)
          .lineHeight(18)
          .fontColor($r('sys.color.font_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      SymbolIcon({ symbol: $r('sys.symbol.chevron_right'), iconSize: 18, iconColor: $r('sys.color.font_tertiary') })
    }
    .width('100%')
    .constraintSize({ minHeight: 64 })
    .padding({ left: 14, right: 14, top: 10, bottom: 10 })
    .stateStyles({
      pressed: {
        .backgroundColor($r('sys.color.interactive_pressed'))
      },
      normal: {
        .backgroundColor(Color.Transparent)
      }
    })
    .onClick((): void => this.openFromSearch(item.route))
  }

  /**
   * 搜索无结果的占位高度：和代理页一样占满标题栏与底栏之间的区域，浣熊大小、位置两页一致。
   * 这里是滚动容器，百分比高度撑不开，按窗口高度减去状态栏、标题栏和底部留白计算。
   */
  private emptyHeight(): number {
    const bottom = this.appStyle.floating ? FLOATING_BAR_INSET : 16;
    return Math.max(0, this.insets.heightVp - this.topInset - TAB_HEADER_HEIGHT - bottom);
  }

  @Builder
  SearchResults(hits: ToolSearchItem[]) {
    if (hits.length === 0) {
      Column() {
        IllustratedEmpty({
          kind: 'noMatch',
          motion: !this.reduceMotion,
          heading: $r('app.string.tools_search_empty_title'),
          hint: $r('app.string.tools_search_empty_hint')
        })
      }
      .width('100%')
      .height(this.emptyHeight())
    } else {
      Column() {
        ForEach(hits, (item: ToolSearchItem, index: number): void => {
          if (index > 0) {
            Divider()
              .color(this.appStyle.palette.divider)
              .margin({ left: 66, right: 0 })
          }
          this.SearchHitRow(item)
        }, (item: ToolSearchItem): string => item.id)
      }
      .width('100%')
      .borderRadius(CARD_RADIUS)
      .clip(true)
      .backgroundColor(this.appStyle.palette.cardBackground)
    }
  }

  @Builder
  Content() {
    if (this.searchQuery.trim() !== '') {
      this.SearchResults(this.filteredSearchItems())
    } else {
      Column({ space: 20 }) {
        SettingsSection({
          heading: $r('app.string.tools_group_records'),
          rows: (): void => this.Rows(ToolGroup.Records)
        })
        SettingsSection({
          heading: $r('app.string.tools_group_daily'),
          rows: (): void => this.Rows(ToolGroup.Daily)
        })
        SettingsSection({
          heading: $r('app.string.tools_group_rules'),
          rows: (): void => this.Rows(ToolGroup.Rules)
        })
        SettingsSection({
          heading: $r('app.string.tools_group_network_kernel'),
          rows: (): void => this.Rows(ToolGroup.NetworkKernel)
        })
        SettingsSection({
          heading: $r('app.string.tools_other'),
          rows: (): void => this.Rows(ToolGroup.Other)
        })
      }
      .width('100%')
    }
  }

  build() {
    TabPage({
      customTitle: true,
      titleContent: (): void => this.Toolbar(),
      topInset: this.topInset,
      scroller: this.scroller,
      onScrollDirection: (down: boolean): void => this.onScrollDirection(down),
      content: (): void => this.Content()
    })
  }

  // 行数组要在 ForEach 参数里现取：由调用方算好再传进来，ForEach 只记住首帧那份数组，
  // 在内核与资源页开关「记录日志」后，日志行不会跟着出现或消失。
  @Builder
  Rows(group: ToolGroup) {
    ForEach(this.groupEntries(group), (entry: ToolsEntry, index: number): void => {
      if (index > 0) {
        Divider()
          .color(this.appStyle.palette.divider)
          .margin({ left: 54, right: 0 })
      }
      Column() {
        ToolEntryRow({
          entry: entry,
          selected: this.selectedRoute === entry.route,
          onTap: (): void => this.openFromRow(entry, index, this.groupEntries(group).length)
        })
      }
      .width('100%')
      .backgroundColor(this.selectedRoute === entry.route ? this.appStyle.palette.brandSoft : Color.Transparent)
      .id(toolRowId(entry.route))
    }, (entry: ToolsEntry): string => entry.route)
  }
}
