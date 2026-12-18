import { common } from '@kit.AbilityKit';
import { ProxyDensity } from './ProxyLogic';
import { ProxyGroupView, ProxyNodeRow, ProxyNodeView } from './ProxyView';

export const PROXY_WIDE_GUTTER = 24;
export const PROXY_LANE_GAP = 16;

// 网格里相邻两行节点卡的间距，也是卡片之间的横向间距。
export const PROXY_ROW_GAP = 8;
// 单列节点行之间的纵向间距，与左右内边距（6vp）一致，避免相邻的首选/选中圆角底色紧贴。
export const PROXY_ENTRY_GAP = 6;
// 分组卡纵向间距，对齐配置页列表（listSpacing: 8）。
export const PROXY_GROUP_GAP = 8;
export const PROXY_GROUP_RADIUS = 24;

export function proxyTextScale(ui: UIContext): number {
  const context = ui.getHostContext() as common.UIAbilityContext;
  return ui.isFollowingSystemFontScale() ? Math.min(context.config.fontSizeScale ?? 1, ui.getMaxFontScale()) : 1;
}

// 分组列表按这里的高度计算懒加载位置，组件的实际排版必须与之一致。

/** 分组标题：默认字号下 64，对齐配置页卡片高度。 */
export function proxyHeaderHeight(scale: number): number {
  return 22 + 42 * scale;
}

/** 网格节点卡：默认字号下宽松 90、标准 78、紧凑 60。 */
export function proxyCardHeight(density: ProxyDensity, scale: number): number {
  if (density === 'compact') {
    return 26 + 34 * scale;
  }
  return (density === 'loose' ? 37 : 25) + 53 * scale;
}

/** 单列节点行：默认字号下宽松 72、标准 62（对齐首页节点抽屉）、紧凑 50。 */
export function proxyEntryHeight(density: ProxyDensity, scale: number): number {
  if (density === 'loose') {
    return 33 + 39 * scale;
  }
  if (density === 'compact') {
    return 15 + 35 * scale;
  }
  return 25 + 37 * scale;
}

/** 地区小标题：默认字号下 32。 */
export function proxyHeadingHeight(scale: number): number {
  return 14 + 18 * scale;
}

export function proxyBodyTop(entry: boolean): number {
  return entry ? 2 : 6;
}

export function proxyBodySide(entry: boolean): number {
  return entry ? 6 : 10;
}

/** 展开分组里一行的总高，首末行带节点区的上下内边距。 */
export function proxyRowExtent(row: ProxyNodeRow, density: ProxyDensity, scale: number): number {
  let extent = row.entry ? proxyEntryHeight(density, scale) : proxyCardHeight(density, scale);
  if (row.heading !== '') {
    extent += proxyHeadingHeight(scale);
  }
  if (row.first) {
    extent += proxyBodyTop(row.entry);
  }
  return extent + (row.last ? (row.entry ? 10 : 12) : (row.entry ? PROXY_ENTRY_GAP : PROXY_ROW_GAP));
}

// 列宽变化时行号会变。记录吸顶标题下第一行的节点和露出的部分，换列后按节点重新算偏移。
export class ProxyScrollAnchor {
  readonly groupKey: string;
  private nodeKey: string = '';
  private distance: number;

  constructor(group: ProxyGroupView, distance: number, scale: number) {
    this.groupKey = group.key;
    this.distance = distance;
    for (const row of group.rowItems) {
      const extent = proxyRowExtent(row, group.cardType, scale);
      if (this.distance < extent) {
        this.nodeKey = row.nodes[0].key;
        break;
      }
      this.distance -= extent;
    }
  }

  offsetIn(group: ProxyGroupView, scale: number): number {
    let above = 0;
    for (const row of group.rowItems) {
      const extent = proxyRowExtent(row, group.cardType, scale);
      if (row.nodes.some((node: ProxyNodeView): boolean => node.key === this.nodeKey)) {
        return above + Math.min(this.distance, extent);
      }
      above += extent;
    }
    // 组尾推出吸顶标题时，基准线已越过最后一个节点，保留组尾相对位置。
    return this.nodeKey === '' ? above + this.distance : 0;
  }
}
