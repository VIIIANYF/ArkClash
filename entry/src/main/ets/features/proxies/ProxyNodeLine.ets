import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { nodeRegionName } from '../../components/NodeRegion';
import { ProxyNodeCard } from './ProxyNodeCard';
import { ProxyNodeEntry } from './ProxyNodeEntry';
import { ProxyDensity, ProxyIconStyle } from './ProxyLogic';
import { PROXY_ROW_GAP, proxyHeadingHeight } from './ProxyMetrics';
import { PROXY_REGION_GROUPS, PROXY_REGION_OTHER, ProxyListEnv, ProxyNodeRow, ProxyNodeView } from './ProxyView';

/** 宽松布局的节点行按地区分段，地区小标题跨满整行。 */
@ComponentV2
export struct ProxyNodeLine {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require row: ProxyNodeRow;
  @Param @Require env: ProxyListEnv;
  @Param cardType: ProxyDensity = 'standard';
  @Param iconStyle: ProxyIconStyle = 'filled';
  @Param nestedSurface: boolean = false;
  @Event onChoose: (node: string) => void = () => {};
  @Event onTest: (node: string) => void = () => {};
  @Event onActions: (node: string) => void = () => {};

  private regionTitle(): ResourceStr {
    if (this.row.heading === PROXY_REGION_GROUPS) {
      return $r('app.string.proxy_region_groups');
    }
    if (this.row.heading === PROXY_REGION_OTHER) {
      return $r('app.string.proxy_region_other');
    }
    return nodeRegionName(this.row.nodes[0].name);
  }

  build() {
    Column() {
      if (this.row.heading !== '') {
        Row({ space: 6 }) {
          Text(this.regionTitle())
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(13)
            .lineHeight(18)
            .fontWeight(600)
            .fontColor($r('sys.color.font_secondary'))
            .maxLines(1)
          Text($r('app.string.proxy_region_count', this.row.headingCount))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(12)
            .lineHeight(18)
            .fontColor($r('sys.color.font_tertiary'))
        }
        .width('100%')
        .height(proxyHeadingHeight(this.env.textScale))
        .padding({ left: 10, right: 10, top: 10, bottom: 4 })
      }
      if (this.row.columns === 1) {
        ProxyNodeEntry({
          node: this.row.nodes[0], env: this.env, cardType: this.cardType, iconStyle: this.iconStyle,
          onChoose: () => this.onChoose(this.row.nodes[0].id),
          onTest: () => this.onTest(this.row.nodes[0].id),
          onActions: () => this.onActions(this.row.nodes[0].id)
        })
      } else {
        Row({ space: PROXY_ROW_GAP }) {
          ForEach(this.row.nodes, (node: ProxyNodeView) => {
            if (this.row.entry) {
              ProxyNodeEntry({
                node: node, env: this.env, cardType: this.cardType, iconStyle: this.iconStyle,
                onChoose: () => this.onChoose(node.id),
                onTest: () => this.onTest(node.id),
                onActions: () => this.onActions(node.id)
              })
                .layoutWeight(1)
            } else {
              ProxyNodeCard({
                node: node, env: this.env, cardType: this.cardType, tight: this.row.tight,
                nestedSurface: this.nestedSurface,
                onChoose: () => this.onChoose(node.id),
                onTest: () => this.onTest(node.id),
                onActions: () => this.onActions(node.id)
              })
                .layoutWeight(1)
            }
          }, (node: ProxyNodeView): string => node.key)
          ForEach(this.row.blanks, (blank: string) => {
            Blank().layoutWeight(1)
          }, (blank: string): string => blank)
        }
        .width('100%')
        .alignItems(VerticalAlign.Top)
        .padding({ bottom: this.row.entry ? 0 : PROXY_ROW_GAP })
      }
    }
    .width('100%')
  }
}
