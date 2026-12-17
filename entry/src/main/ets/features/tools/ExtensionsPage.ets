import { common } from '@kit.AbilityKit';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { DestinationTitle } from '../../components/DestinationTitle';
import { ListRow } from '../../components/ListRow';
import { ScrollDestination } from '../../components/ScrollDestination';
import { PAGE_GUTTER } from '../../components/Theme';
import { SettingsSection } from './SettingsSection';
import { ToolRoute } from './ToolRoutes';
import { toolsSummary, ToolsSummaryState } from './ToolsSummary';

interface ExtensionEntry {
  route: ToolRoute;
  icon: string;
  title: Resource;
}

/** 扩展汇总页：聚合规则集、本地节点、代理过滤器、脚本与图标库。 */
@ComponentV2
export struct ExtensionsPage {
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private summary: ToolsSummaryState = toolsSummary;
  @Event onOpen: (route: ToolRoute) => void = (_route: ToolRoute): void => {};
  private readonly entries: ExtensionEntry[] = [
    { route: ToolRoute.RuleSets, icon: 'ruleSets', title: $r('app.string.rule_set_title') },
    { route: ToolRoute.LocalProxies, icon: 'localNode', title: $r('app.string.local_proxy_title') },
    { route: ToolRoute.ProxyFilters, icon: 'proxyFilter', title: $r('app.string.proxy_filters_title') },
    { route: ToolRoute.Scripts, icon: 'script', title: $r('app.string.script_title') },
    { route: ToolRoute.IconSets, icon: 'iconLibrary', title: $r('app.string.icon_sets_title') }
  ];

  private refresh(): void {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (context !== undefined) {
      this.summary.refresh(context).catch((): void => {});
    }
  }

  private countLabel(route: ToolRoute): ResourceStr {
    switch (route) {
      case ToolRoute.RuleSets: return $r('app.string.tools_count_units', this.summary.ruleSetCount);
      case ToolRoute.LocalProxies: return $r('app.string.tools_count_units', this.summary.localProxyCount);
      case ToolRoute.ProxyFilters: return $r('app.string.tools_count_units', this.summary.proxyFilterCount);
      case ToolRoute.Scripts: return $r('app.string.tools_count_units', this.summary.scriptCount);
      case ToolRoute.IconSets: return $r('app.string.tools_count_sets', this.summary.iconSetCount);
      default: return '';
    }
  }

  @Builder
  HeaderTitle() {
    DestinationTitle({ titleText: $r('app.string.tools_extensions') })
  }

  @Builder
  Rows() {
    ForEach(this.entries, (entry: ExtensionEntry, index: number): void => {
      if (index > 0) {
        Divider()
          .color(this.appStyle.palette.divider)
          .margin({ left: 54, right: 0 })
      }
      ListRow({
        iconName: entry.icon,
        title: entry.title,
        value: this.countLabel(entry.route),
        onTap: (): void => this.onOpen(entry.route)
      })
    }, (entry: ExtensionEntry): string => entry.route)
  }

  build() {
    ScrollDestination({
      heading: (): void => this.HeaderTitle(),
      pageShown: (): void => this.refresh()
    }) {
      Scroll() {
        Column() {
          SettingsSection({ rows: (): void => this.Rows() })
        }
        .width('100%')
        .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 16, bottom: 24 })
      }
      .width('100%')
      .height('100%')
      .align(Alignment.Top)
      .clipContent(ContentClipMode.SAFE_AREA)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
    }
  }
}
