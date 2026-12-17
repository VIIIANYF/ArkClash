import { common } from '@kit.AbilityKit';
import { OutboundMode } from '../../client/Controller';
import { ProfileSummary } from '../../shared/profiles/Summary';
import {
  ProxyDelayPhase, ProxyNodeSnapshot, ProxySnapshot, PROXY_TEST_URL, isProxyGroup, proxyMemberNode
} from '../../client/Proxies';
import { KeyedListSource } from '../../components/KeyedListSource';
import { nodeRegionCode } from '../../components/NodeRegion';
import {
  canTestProxy, ProxyDensity, ProxyIconStyle, ProxyStyle, ProxyViewState,
  proxyDelayKey, proxyGroupNames, proxyMembers, proxyPinnedMemberId, resolveProxyLeaf, selectableProxyGroup
} from './ProxyLogic';

export interface ProxyBrowserInput {
  context: common.UIAbilityContext;
  profile: string;
  summary: ProfileSummary | undefined;
  ready: boolean;
  visible: boolean;
  online: boolean;
  offlineWritable: boolean;
  bootId: string;
  configRevision: number;
  mode: OutboundMode;
  picker: boolean;
  initialGroup: string;
  defaultTestUrl?: string;
  /** 配置列表尚未读完，或核心刚就绪正在查询当前运行配置 ID；此时 profile 为空不视为「暂无配置」。 */
  resolving?: boolean;
}

export interface ProxyPendingSelection {
  operationId: string;
  target: string;
  clearPin: boolean;
}
export interface ProxyLocateTarget {
  groupIndex: number;
  rowIndex: number;
}

/** 列表级运行态：静止节点只在测速或交互回调里读取 active，避免切页时批量重绘。 */
@ObservedV2
export class ProxyListEnv {
  @Trace wide: boolean = false;
  @Trace active: boolean = false;
  @Trace motionEnabled: boolean = false;
  @Trace textScale: number = 1;
  @Trace dimDelay: boolean = false;
}


@ObservedV2
export class ProxyNodeView {
  key: string;
  id: string;
  name: string;
  @Trace type: string = '';
  @Trace online: boolean = false;
  @Trace addressable: boolean = true;
  @Trace selectable: boolean = false;
  @Trace leafName: string = '';
  @Trace leafRetired: boolean = false;
  @Trace nested: boolean = false;
  @Trace unresolved: boolean = false;
  @Trace selected: boolean = false;
  @Trace pinned: boolean = false;
  @Trace pending: boolean = false;
  @Trace located: boolean = false;
  // 自动类型的组自己挑中、没有手动首选。
  @Trace automatic: boolean = false;
  // 搜索词在节点名里命中的位置，没有命中时 hitStart 为 -1。
  @Trace hitStart: number = -1;
  @Trace hitLength: number = 0;
  @Trace testable: boolean = false;
  @Trace delay: number = 0;
  @Trace phase: ProxyDelayPhase = 'idle';
  delayKey: string = '';

  constructor(key: string, id: string, name: string) {
    this.key = key;
    this.id = id;
    this.name = name;
  }
}

// 单列布局按地区分组时，代理组和直连、认不出地区的节点各归一类。
export const PROXY_REGION_GROUPS = '@groups';
export const PROXY_REGION_OTHER = '@other';

interface ProxyRowSection {
  region: string;
  nodes: ProxyNodeView[];
}

@ObservedV2
export class ProxyNodeRow {
  key: string;
  nodes: ProxyNodeView[];
  blanks: string[];
  readonly columns: number;
  // 非空时这一行上方带地区小标题。
  heading: string = '';
  headingCount: number = 0;
  tight: boolean = false;
  entry: boolean = false;
  @Trace first: boolean = false;
  @Trace last: boolean = false;

  constructor(key: string, nodes: ProxyNodeView[], columns: number) {
    this.key = key;
    this.nodes = nodes;
    this.columns = columns;
    this.blanks = [];
    for (let index = nodes.length; index < columns; index++) {
      this.blanks.push(`blank.${index}`);
    }
  }
}

@ObservedV2
export class ProxyGroupReveal {
  @Trace running: boolean = false;
  @Trace extent: number = 0;
  @Trace rows: ProxyNodeRow[] = [];
  firstRow: number = 0;
  crop: number = 0;
  // 首个绘制行上方被跳过的高度。
  skipped: number = 0;
  fullExtent: number = 0;
  anchorOffset: number = 0;
  version: number = 0;

  // 把滚过分组标题的距离换算成首个可见行和它被裁掉的部分。
  seek(extents: number[], distance: number): void {
    let index = 0;
    let skipped = 0;
    while (index < extents.length - 1 && skipped + extents[index] <= distance) {
      skipped += extents[index];
      index++;
    }
    this.firstRow = index;
    this.crop = distance - skipped;
  }

  begin(rows: ProxyNodeRow[], extents: number[], viewportHeight: number, expanded: boolean,
    extraRow: boolean = true): void {
    this.firstRow = Math.max(0, Math.min(rows.length - 1, this.firstRow));
    this.crop = Math.max(0, Math.min(extents[this.firstRow] ?? 0, this.crop));
    this.skipped = 0;
    for (let index = 0; index < this.firstRow; index++) {
      this.skipped += extents[index];
    }
    let end = this.firstRow;
    let height = -this.crop;
    while (end < rows.length && height < viewportHeight) {
      height += extents[end];
      end++;
    }
    // 欠阻尼弹簧需要多绘一行防回弹露空；临界阻尼时可关闭以消除视口外空跑延迟。
    if (extraRow && end < rows.length) {
      height += extents[end];
      end++;
    }
    this.rows = rows.slice(this.firstRow, end);
    this.fullExtent = Math.max(0, height);
    this.extent = expanded ? this.fullExtent : 0;
    this.running = this.rows.length > 0;
  }
}

@ObservedV2
export class ProxyGroupView {
  key: string;
  name: string;
  readonly profile: string;
  @Trace type: string = '';
  @Trace now: string = '';
  @Trace actualRetired: boolean = false;
  // 当前选择最终落到的出口：徽章、延迟胶囊和“组 → 节点”链路都取自这里。
  @Trace currentName: string = '';
  @Trace currentType: string = '';
  @Trace currentNested: boolean = false;
  @Trace chain: string = '';
  @Trace delay: number = 0;
  @Trace phase: ProxyDelayPhase = 'idle';
  delayKey: string = '';
  @Trace pinned: string = '';
  @Trace expanded: boolean = false;
  @Trace dynamic: boolean = false;
  @Trace testing: boolean = false;
  @Trace icon: string = '';
  @Trace iconStyle: ProxyIconStyle = 'filled';
  @Trace cardType: ProxyDensity = 'standard';
  @Trace rowCount: number = 0;
  @Trace rowItems: ProxyNodeRow[] = [];
  @Trace floating: number = 0;
  @Trace lift: number = 0;
  @Trace clipRect: RectResult | undefined = undefined;
  @Trace reveal: ProxyGroupReveal = new ProxyGroupReveal();
  readonly rows: KeyedListSource<ProxyNodeRow> = new KeyedListSource<ProxyNodeRow>();
  nodes: ProxyNodeView[] = [];
  allNodes: Map<string, ProxyNodeView> = new Map<string, ProxyNodeView>();

  constructor(profile: string, name: string) {
    this.profile = profile;
    this.key = JSON.stringify([profile, name]);
    this.name = name;
  }
}

export interface ProxyViewBuild {
  snapshot: ProxySnapshot;
  style: ProxyStyle;
  view: ProxyViewState;
  query: string;
  columns: number;
  latest: Map<string, number>;
  completedForGroup: (groupName: string) => Map<string, number>;
  phases: Map<string, ProxyDelayPhase>;
  pending: Map<string, ProxyPendingSelection>;
  testingGroups: Set<string>;
  previous: ProxyGroupView[];
  picker: boolean;
  defaultTestUrl?: string;
}

function proxyRegion(card: ProxyNodeView): string {
  if (card.nested || card.type === 'Direct') {
    return PROXY_REGION_GROUPS;
  }
  const code = nodeRegionCode(card.name);
  return code === '' ? PROXY_REGION_OTHER : code;
}

// 按地区第一次出现的顺序分段；一个地区也认不出时不分段。
function proxySections(cards: ProxyNodeView[], grouped: boolean): ProxyRowSection[] {
  const sections: ProxyRowSection[] = [];
  let known = false;
  if (grouped) {
    for (const card of cards) {
      const region = proxyRegion(card);
      known = known || !region.startsWith('@');
      const section = sections.find((candidate: ProxyRowSection): boolean => candidate.region === region);
      if (section === undefined) {
        sections.push({ region: region, nodes: [card] });
      } else {
        section.nodes.push(card);
      }
    }
  }
  return known ? sections : [{ region: '', nodes: cards }];
}

function markQueryHit(card: ProxyNodeView, query: string): void {
  const name = card.name.toLowerCase();
  const word = query.trim().toLowerCase().split(new RegExp('\\s+'))
    .find((candidate: string): boolean => candidate !== '' && name.includes(candidate));
  card.hitStart = word === undefined ? -1 : name.indexOf(word);
  card.hitLength = word === undefined ? 0 : word.length;
}

function describeCurrent(group: ProxyGroupView, input: ProxyViewBuild, source: ProxyNodeSnapshot,
  defaultTestUrl: string): void {
  const normalized = input.snapshot.online || input.snapshot.memberNodes[source.name] !== undefined;
  const currentId = normalized ? source.nowId : source.now;
  const current = proxyMemberNode(input.snapshot, source.name, currentId);
  const exit = resolveProxyLeaf(input.snapshot, currentId, source.url, source.name, defaultTestUrl);
  const known = currentId !== '' && exit.resolved;
  const nested = current !== undefined && isProxyGroup(current.type);
  group.currentName = known ? exit.name : source.now;
  group.currentType = known ? exit.type : current?.type ?? '';
  group.currentNested = !known && nested;
  group.chain = known && nested && exit.name !== source.now ? `${source.now} → ${exit.name}` : source.now;
  group.delayKey = known ? proxyDelayKey(input.snapshot, exit) : '';
  group.delay = input.latest.get(group.delayKey) ?? 0;
  group.phase = input.phases.get(group.delayKey) ?? 'idle';
}

/** 仅刷新单个分组的节点行列表，避免折叠/展开时整表重建全部代理组。 */
export function syncProxyGroupRows(group: ProxyGroupView, columns: number, style: ProxyStyle, picker: boolean): void {
  const entry = columns === 1 || style.layout === 'loose';
  const sections = proxySections(group.nodes,
    group.expanded && entry && !picker && style.sortType === 'none');
  if (sections.length > 1) {
    const ordered: ProxyNodeView[] = [];
    for (const section of sections) {
      for (const card of section.nodes) {
        ordered.push(card);
      }
    }
    group.nodes = ordered;
  }
  const tight = style.layout === 'compact';
  const previousRows = group.rows.values();
  const rows: ProxyNodeRow[] = [];
  if (group.expanded) {
    for (const section of sections) {
      for (let index = 0; index < section.nodes.length; index += columns) {
        const cards = section.nodes.slice(index, index + columns);
        const heading = index === 0 ? section.region : '';
        let rowKey = `${group.key}.${columns}.${style.layout}`;
        if (heading !== '') {
          rowKey += `.${heading}#${section.nodes.length}`;
        }
        for (const card of cards) {
          rowKey += `.${card.id.length}:${card.id}`;
        }
        const previousRow = previousRows[rows.length];
        if (previousRow !== undefined && previousRow.key === rowKey && previousRow.nodes.length === cards.length &&
          previousRow.nodes.every((card: ProxyNodeView, position: number): boolean => card === cards[position])) {
          rows.push(previousRow);
        } else {
          const row = new ProxyNodeRow(rowKey, cards, columns);
          row.heading = heading;
          row.headingCount = section.nodes.length;
          row.tight = tight;
          row.entry = entry;
          rows.push(row);
        }
      }
    }
    rows.forEach((row: ProxyNodeRow, index: number): void => {
      row.first = index === 0;
      row.last = index === rows.length - 1;
    });
  }
  group.rowCount = rows.length;
  const rowsSame = group.rowItems.length === rows.length &&
    rows.every((row: ProxyNodeRow, index: number): boolean => row === group.rowItems[index]);
  if (!rowsSame) {
    group.rowItems = rows;
  }
  group.rows.replace(rows);
}

export function buildProxyViews(input: ProxyViewBuild): ProxyGroupView[] {
  const defaultTestUrl = input.defaultTestUrl ?? PROXY_TEST_URL;
  const result: ProxyGroupView[] = [];
  for (const name of proxyGroupNames(input.snapshot)) {
    const source = input.snapshot.nodes[name];
    const members = proxyMembers(input.snapshot, source, input.query, input.style,
      input.completedForGroup(name), defaultTestUrl);
    if (input.query.trim() !== '' && members.length === 0) {
      continue;
    }
    const group = input.previous.find((prior: ProxyGroupView): boolean => prior.name === name) ??
      new ProxyGroupView(input.snapshot.profile, name);
    group.type = source.type;
    group.now = source.now;
    describeCurrent(group, input, source, defaultTestUrl);
    group.actualRetired = proxyMemberNode(input.snapshot, name, source.nowId)?.retired ?? false;
    const savedPin = input.snapshot.selected[name] ?? '';
    const pinnedId = proxyPinnedMemberId(input.snapshot, source);
    group.pinned = ['URLTest', 'Fallback'].includes(source.type) ? savedPin : '';
    // 搜索时匹配到的组直接展开，不改动保存的展开状态。
    group.expanded = input.picker || input.query.trim() !== '' || input.view.expanded.includes(name);
    group.dynamic = source.dynamic;
    group.testing = input.testingGroups.has(name);
    group.icon = source.icon;
    group.iconStyle = input.style.iconStyle;
    group.cardType = input.style.cardType;
    const pending = input.pending.get(name);
    group.nodes = members.map((node: ProxyNodeSnapshot): ProxyNodeView => {
      let card = group.allNodes.get(node.id);
      if (card === undefined) {
        card = new ProxyNodeView(JSON.stringify([input.snapshot.profile, name, node.id]), node.id, node.name);
        group.allNodes.set(node.id, card);
      }
      const leaf = resolveProxyLeaf(input.snapshot, node.id, source.url, source.name, defaultTestUrl);
      card.type = node.type;
      card.online = input.snapshot.online;
      card.addressable = node.selectable;
      card.selectable = node.selectable && selectableProxyGroup(source.type) &&
        (input.snapshot.online || input.snapshot.offlineWritable);
      card.leafName = leaf.resolved ? leaf.name : '';
      card.leafRetired = leaf.retired;
      card.nested = isProxyGroup(node.type);
      card.unresolved = !leaf.resolved;
      const normalized = input.snapshot.online || input.snapshot.memberNodes[source.name] !== undefined;
      card.selected = !node.missing && (normalized ? source.nowId : source.now) === node.id;
      card.pinned = !node.missing && pinnedId === node.id && ['URLTest', 'Fallback'].includes(source.type);
      card.pending = pending !== undefined && !pending.clearPin && pending.target === node.id;
      card.automatic = card.selected && !card.pinned && ['URLTest', 'Fallback', 'LoadBalance'].includes(source.type);
      markQueryHit(card, input.query);
      const leafNode = proxyMemberNode(input.snapshot, leaf.group, leaf.id);
      card.testable = input.snapshot.online && leaf.resolved && !leaf.retired && leafNode !== undefined && canTestProxy(leafNode);
      card.delayKey = leaf.resolved ? proxyDelayKey(input.snapshot, leaf) : '';
      card.delay = input.latest.get(card.delayKey) ?? 0;
      card.phase = input.phases.get(card.delayKey) ?? 'idle';
      return card;
    });
    const present = new Set<string>(source.members);
    group.allNodes.forEach((_card: ProxyNodeView, nodeName: string): void => {
      if (!present.has(nodeName)) {
        group.allNodes.delete(nodeName);
      }
    });
    syncProxyGroupRows(group, input.columns, input.style, input.picker);
    result.push(group);
  }
  return result;
}

export function applyProxyDelayViews(groups: ProxyGroupView[], latest: Map<string, number>,
  phases: Map<string, ProxyDelayPhase>, testingGroups: Set<string>): void {
  for (const group of groups) {
    group.testing = testingGroups.has(group.name);
    group.delay = latest.get(group.delayKey) ?? 0;
    group.phase = phases.get(group.delayKey) ?? 'idle';
    for (const card of group.nodes) {
      card.delay = latest.get(card.delayKey) ?? 0;
      card.phase = phases.get(card.delayKey) ?? 'idle';
    }
  }
}
