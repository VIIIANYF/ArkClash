import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { DestinationSearchState, DestinationToolbar } from '../../components/ScrollDestination';
import { Connection, connection } from '../../client/Connection';
import { HeaderMoreButton, MenuSwitch } from '../../components/HeaderMenu';
import { TieredMenu, TieredOption, TieredRow } from '../../components/TieredMenu';
import { HeaderSearch } from '../../components/HeaderSearch';
import {
  HEADER_GAP, PAGE_GUTTER, TAB_HEADER_HEIGHT, TAB_TITLE_LINE_HEIGHT, TAB_TITLE_SIZE
} from '../../components/Theme';
import { ProxyBrowser } from './Proxies';
import { copyProxyStyle, ProxyDensity, ProxyIconStyle, ProxySort } from './ProxyLogic';
import { ProxyGroupView } from './ProxyView';

@ComponentV2
export struct ProxyToolbar {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require browser: ProxyBrowser;
  @Param gutter: number = PAGE_GUTTER;
  private compactSearch: DestinationSearchState = new DestinationSearchState();
  private wideSearch: DestinationSearchState = new DestinationSearchState();
  @Param active: boolean = true;
  @Param motionEnabled: boolean = false;
  @Param searching: boolean = false;
  @Event onSearch: (shown: boolean) => void = (_shown: boolean): void => {};
  @Local link: Connection = connection;
  private densities: ProxyDensity[] = ['loose', 'standard', 'compact'];
  private sorts: ProxySort[] = ['none', 'delay', 'name'];
  private icons: ProxyIconStyle[] = ['filled', 'icon', 'hidden'];
  private menuSwitch: MenuSwitch = new MenuSwitch();

  aboutToAppear(): void {
    // 代理页签会常驻，搜索按钮不能覆盖工具二级页登记的清除动作。
    this.wideSearch.depth = 1;
  }

  @Computed
  get search(): DestinationSearchState {
    return this.gutter === PAGE_GUTTER ? this.compactSearch : this.wideSearch;
  }

  private densityLabel(density: ProxyDensity): ResourceStr {
    switch (density) {
      case 'loose': return $r('app.string.proxy_density_loose');
      case 'compact': return $r('app.string.proxy_density_compact');
      default: return $r('app.string.proxy_density_standard');
    }
  }

  private sortLabel(sort: ProxySort): ResourceStr {
    switch (sort) {
      case 'name': return $r('app.string.proxy_sort_name');
      case 'delay': return $r('app.string.proxy_sort_delay');
      default: return $r('app.string.proxy_sort_none');
    }
  }

  private iconLabel(style: ProxyIconStyle): ResourceStr {
    switch (style) {
      case 'filled': return $r('app.string.proxy_icon_filled');
      case 'icon': return $r('app.string.proxy_icon_only');
      default: return $r('app.string.proxy_icon_hidden');
    }
  }

  private changeDensity(density: ProxyDensity, card: boolean): void {
    const style = copyProxyStyle(this.browser.style);
    if (card) {
      style.cardType = density;
    } else {
      style.layout = density;
    }
    this.browser.changeStyle(style);
  }

  private changeSort(sort: ProxySort): void {
    const style = copyProxyStyle(this.browser.style);
    style.sortType = sort;
    this.browser.changeStyle(style);
  }

  private changeIcon(icon: ProxyIconStyle): void {
    const style = copyProxyStyle(this.browser.style);
    style.iconStyle = icon;
    this.browser.changeStyle(style);
  }

  private toggleTimeout(): void {
    const style = copyProxyStyle(this.browser.style);
    style.hideTimeoutProxies = !style.hideTimeoutProxies;
    this.browser.changeStyle(style);
  }

  // 菜单里的“取消首选”针对展开着的那个组。
  private pinnedGroup(): string {
    const group = this.browser.groups.find((candidate: ProxyGroupView): boolean => candidate.pinned !== '' &&
      candidate.expanded);
    return group?.name ?? '';
  }

  private layoutLabel(density: ProxyDensity): ResourceStr {
    return density === 'compact' ? $r('app.string.proxy_layout_tight') : this.densityLabel(density);
  }

  private styleRows(): TieredRow[] {
    const style = this.browser.style;
    const rows: TieredRow[] = [
      {
        key: 'sort', label: $r('app.string.proxy_sort'), icon: $r('sys.symbol.sort'),
        value: this.sortLabel(style.sortType), selected: style.sortType,
        options: this.sorts.map((sort: ProxySort): TieredOption => ({ key: sort, label: this.sortLabel(sort) }))
      },
      {
        key: 'layout', label: $r('app.string.proxy_menu_layout'), icon: $r('sys.symbol.square_grid_2x2'),
        value: this.layoutLabel(style.layout), selected: style.layout,
        options: this.densities.map((density: ProxyDensity): TieredOption =>
          ({ key: density, label: this.layoutLabel(density) }))
      },
      {
        key: 'size', label: $r('app.string.proxy_menu_size'), icon: $r('sys.symbol.textformat'),
        value: this.densityLabel(style.cardType), selected: style.cardType,
        options: this.densities.map((density: ProxyDensity): TieredOption =>
          ({ key: density, label: this.densityLabel(density) }))
      },
      {
        key: 'icon', label: $r('app.string.proxy_menu_icon_style'), icon: $r('sys.symbol.picture'),
        value: this.iconLabel(style.iconStyle), selected: style.iconStyle,
        options: this.icons.map((icon: ProxyIconStyle): TieredOption => ({ key: icon, label: this.iconLabel(icon) }))
      },
      {
        key: 'timeout', label: $r('app.string.proxy_hide_timeout'), icon: $r('sys.symbol.eye_slash'),
        checked: style.hideTimeoutProxies
      }
    ];
    // 按状态出现的动作单独成组放在最后。
    let divider = true;
    if (!this.link.coreReady) {
      rows.push({ key: 'start', label: $r('app.string.proxy_start_core'), icon: $r('sys.symbol.play'),
        divider: divider, disabled: !this.active || this.link.coreStarting });
      divider = false;
    }
    if (this.pinnedGroup() !== '') {
      rows.push({ key: 'unpin', label: $r('app.string.proxy_clear_pin'), icon: $r('sys.symbol.pin'),
        divider: divider, disabled: !this.active || !(this.browser.online || this.browser.offlineWritable) });
      divider = false;
    }
    if (this.browser.loadError || this.browser.preferenceError) {
      rows.push({ key: 'retry', label: $r('app.string.proxy_retry'), icon: $r('sys.symbol.arrow_clockwise'),
        divider: divider });
    }
    return rows;
  }

  private onStyleRow(key: string): void {
    if (key === 'timeout') {
      this.toggleTimeout();
    } else if (key === 'start') {
      this.browser.startCore();
    } else if (key === 'unpin') {
      this.browser.clearPin(this.pinnedGroup());
    } else if (key === 'retry') {
      if (this.browser.preferenceError) {
        this.browser.retryPreferences();
      }
      if (this.browser.loadError) {
        this.browser.refresh();
      }
    }
  }

  private onStyleOption(row: string, option: string): void {
    if (row === 'sort') {
      this.changeSort(option as ProxySort);
    } else if (row === 'layout') {
      this.changeDensity(option as ProxyDensity, false);
    } else if (row === 'size') {
      this.changeDensity(option as ProxyDensity, true);
    } else if (row === 'icon') {
      this.changeIcon(option as ProxyIconStyle);
    }
  }

  // 一级：四个显示样式二级和一个开关；二级按画布原位展开（宽屏放在左侧）。
  @Builder
  private styleMenu() {
    TieredMenu({
      rows: this.styleRows(),
      motionEnabled: this.motionEnabled,
      onRow: (key: string): void => this.onStyleRow(key),
      onOption: (row: string, option: string): void => this.onStyleOption(row, option),
      onClose: (): void => this.menuSwitch.close()
    })
  }

  @Builder
  private titleText() {
    Text($r('app.string.tab_proxies'))
      .fontFamily(this.appStyle.fontFamily)
      .fontSize(TAB_TITLE_SIZE)
      .lineHeight(TAB_TITLE_LINE_HEIGHT)
      .fontWeight(600)
      .fontColor($r('sys.color.font_primary'))
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
  }

  private matchCount(): number {
    if (this.browser.query.trim() === '') {
      return -1;
    }
    let count = 0;
    this.browser.groups.forEach((group: ProxyGroupView): void => { count += group.nodes.length; });
    return count;
  }

  @Builder
  private searchHeader() {
    HeaderSearch({
      dest: this.search,
      trailingGap: HEADER_GAP,
      title: (): void => this.titleText(),
      open: this.searching,
      query: this.browser.query,
      placeholder: $r('app.string.proxy_search'),
      searchLabel: $r('app.string.proxy_search'),
      clearLabel: $r('app.string.header_search_clear'),
      closeLabel: $r('app.string.header_search_close'),
      matchCount: this.matchCount(),
      motionEnabled: this.motionEnabled,
      onOpen: (): void => this.onSearch(true),
      onClose: (): void => this.onSearch(false),
      onQuery: (query: string): void => this.browser.setQuery(query)
    })
  }

  @Builder
  private moreAction() {
    HeaderMoreButton({
      menu: (): void => this.styleMenu(),
      label: $r('app.string.proxy_style'),
      motionEnabled: this.motionEnabled,
      menuSwitch: this.menuSwitch,
      bareMenu: true
    })
  }

  build() {
    Row() {
      DestinationToolbar({
        heading: (): void => this.searchHeader(),
        actions: (): void => this.moreAction(),
        search: this.search, leadingPadding: 0, trailingPadding: 0,
        motionEnabled: this.active && this.motionEnabled
      })
    }
    .width('100%')
    .height(TAB_HEADER_HEIGHT)
    .padding({ left: this.gutter, right: this.gutter })
  }
}
