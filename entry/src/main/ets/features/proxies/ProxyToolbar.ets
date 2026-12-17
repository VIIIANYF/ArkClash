import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { DestinationSearchState, DestinationToolbar } from '../../components/ScrollDestination';
import { Connection, connection } from '../../client/Connection';
import {
  HEADER_MENU_FONT, HEADER_MENU_RADIUS, HEADER_MENU_SUB_MODE, HEADER_MENU_WIDTH, HEADER_SUB_MENU_WIDTH,
  HeaderMoreButton, headerMenuCheckMark
} from '../../components/HeaderMenu';
import { menuIcon } from '../../components/MenuIcon';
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

  private hasActions(): boolean {
    return !this.link.coreReady || this.pinnedGroup() !== '' || this.browser.loadError || this.browser.preferenceError;
  }

  @Builder
  private sortMenu() {
    Menu() {
      ForEach(this.sorts, (sort: ProxySort) => {
        MenuItem({
          content: this.sortLabel(sort),
          symbolEndIcon: headerMenuCheckMark(this.browser.style.sortType === sort, this.appStyle.palette.brand)
        })
          .accessibilitySelected(this.browser.style.sortType === sort)
          .onClick(() => this.changeSort(sort))
      }, (sort: ProxySort): string => sort)
    }
    .font(HEADER_MENU_FONT)
    .width(HEADER_SUB_MENU_WIDTH)
    .radius(HEADER_MENU_RADIUS)
  }

  @Builder
  private gridMenu() {
    Menu() {
      ForEach(this.densities, (density: ProxyDensity) => {
        MenuItem({
          content: this.layoutLabel(density),
          symbolEndIcon: headerMenuCheckMark(this.browser.style.layout === density, this.appStyle.palette.brand)
        })
          .accessibilitySelected(this.browser.style.layout === density)
          .onClick(() => this.changeDensity(density, false))
      }, (density: ProxyDensity): string => density)
    }
    .font(HEADER_MENU_FONT)
    .width(HEADER_SUB_MENU_WIDTH)
    .radius(HEADER_MENU_RADIUS)
  }

  @Builder
  private cardMenu() {
    Menu() {
      ForEach(this.densities, (density: ProxyDensity) => {
        MenuItem({
          content: this.densityLabel(density),
          symbolEndIcon: headerMenuCheckMark(this.browser.style.cardType === density, this.appStyle.palette.brand)
        })
          .accessibilitySelected(this.browser.style.cardType === density)
          .onClick(() => this.changeDensity(density, true))
      }, (density: ProxyDensity): string => density)
    }
    .font(HEADER_MENU_FONT)
    .width(HEADER_SUB_MENU_WIDTH)
    .radius(HEADER_MENU_RADIUS)
  }

  @Builder
  private iconMenu() {
    Menu() {
      ForEach(this.icons, (icon: ProxyIconStyle) => {
        MenuItem({
          content: this.iconLabel(icon),
          symbolEndIcon: headerMenuCheckMark(this.browser.style.iconStyle === icon, this.appStyle.palette.brand)
        })
          .accessibilitySelected(this.browser.style.iconStyle === icon)
          .onClick(() => this.changeIcon(icon))
      }, (icon: ProxyIconStyle): string => icon)
    }
    .font(HEADER_MENU_FONT)
    .width(HEADER_SUB_MENU_WIDTH)
    .radius(HEADER_MENU_RADIUS)
  }

  // 一级：四个显示样式子菜单和一个开关；按状态出现的动作单独成组放在最后。
  @Builder
  private styleMenu() {
    Menu() {
      MenuItem({
        content: $r('app.string.proxy_sort'), labelInfo: this.sortLabel(this.browser.style.sortType),
        startIcon: menuIcon($r('sys.symbol.sort')), builder: this.sortMenu
      })
      MenuItem({
        content: $r('app.string.proxy_menu_layout'), labelInfo: this.layoutLabel(this.browser.style.layout),
        startIcon: menuIcon($r('sys.symbol.square_grid_2x2')), builder: this.gridMenu
      })
      MenuItem({
        content: $r('app.string.proxy_menu_size'), labelInfo: this.densityLabel(this.browser.style.cardType),
        startIcon: menuIcon($r('sys.symbol.textformat')), builder: this.cardMenu
      })
      MenuItem({
        content: $r('app.string.proxy_menu_icon_style'), labelInfo: this.iconLabel(this.browser.style.iconStyle),
        startIcon: menuIcon($r('sys.symbol.picture')), builder: this.iconMenu
      })
      MenuItem({
        content: $r('app.string.proxy_hide_timeout'), startIcon: menuIcon($r('sys.symbol.eye_slash')),
        symbolEndIcon: headerMenuCheckMark(this.browser.style.hideTimeoutProxies, this.appStyle.palette.brand)
      })
        .accessibilitySelected(this.browser.style.hideTimeoutProxies)
        .onClick(() => this.toggleTimeout())
      if (this.hasActions()) {
        MenuItemGroup() {
          if (!this.link.coreReady) {
            MenuItem({ content: $r('app.string.proxy_start_core'), startIcon: menuIcon($r('sys.symbol.play')) })
              .enabled(this.active && !this.link.coreStarting)
              .onClick(() => this.browser.startCore())
          }
          if (this.pinnedGroup() !== '') {
            MenuItem({ content: $r('app.string.proxy_clear_pin'), startIcon: menuIcon($r('sys.symbol.pin')) })
              .enabled(this.active && (this.browser.online || this.browser.offlineWritable))
              .onClick(() => this.browser.clearPin(this.pinnedGroup()))
          }
          if (this.browser.loadError || this.browser.preferenceError) {
            MenuItem({ content: $r('app.string.proxy_retry'), startIcon: menuIcon($r('sys.symbol.arrow_clockwise')) })
              .onClick((): void => {
                if (this.browser.preferenceError) {
                  this.browser.retryPreferences();
                }
                if (this.browser.loadError) {
                  this.browser.refresh();
                }
              })
          }
        }
      }
    }
    .font(HEADER_MENU_FONT)
    .width(HEADER_MENU_WIDTH)
    .radius(HEADER_MENU_RADIUS)
    .subMenuExpandingMode(HEADER_MENU_SUB_MODE)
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
      motionEnabled: this.motionEnabled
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
