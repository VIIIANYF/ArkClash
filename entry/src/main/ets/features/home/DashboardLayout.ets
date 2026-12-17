// 节点、开关和速率固定在首屏；出站模式是可添加 / 移除的卡片，默认排第一张；旧布局里的 speed 读取时丢弃，status 改为出口卡。
export const DEFAULT_DASHBOARD_CARDS: string[] = ['mode', 'services', 'exit', 'lan', 'groups', 'profile', 'vpn',
  'connections', 'memory'];
export const LEGACY_DASHBOARD_CARDS: string[] = ['exit', 'lan', 'services', 'profile', 'groups', 'connections', 'memory'];
export const DASHBOARD_CARDS: string[] = ['mode', 'services', 'exit', 'profile', 'groups', 'connections', 'vpn', 'lan',
  'memory', 'traffic'];

// 占半宽的卡片：相邻两张并排成一行，出口与内网 IP 占整行以完整显示地址与归属信息。
const HALF_WIDTH_CARDS: string[] = ['profile', 'vpn'];

export function dashboardCardHalf(id: string): boolean {
  return HALF_WIDTH_CARDS.includes(id);
}

export interface DashboardSlot {
  x: number;
  y: number;
  width: number;
  height: number;
}

export const DASHBOARD_GAP = 12;
export const DASHBOARD_WIDE_GUTTER = 24;
// 右栏扣掉首屏和导航窄条后，至少留出 md 最窄窗口的卡片宽度。
const FOUR_COLUMN_WIDTH = 600 - 2 * DASHBOARD_WIDE_GUTTER;

export function dashboardColumns(wide: boolean, width: number): number {
  return wide && width >= FOUR_COLUMN_WIDTH ? 4 : 2;
}

function dashboardSpan(id: string, columns: number): number {
  return id === 'mode' ? columns : dashboardCardHalf(id) ? 1 : 2;
}

export function dashboardCardWidth(id: string, width: number, columns: number, gap: number): number {
  return Math.max(0, (width + gap) * dashboardSpan(id, columns) / columns - gap);
}

// 按保存顺序逐行排，四列时代理组多占下一行的同两列。拖动和真实布局共用原始内容高度，
// 避免换行后仍把原来同行卡片撑出的高度算进去。
export function dashboardSlots(cards: string[], heights: Map<string, number>, width: number,
  gap: number, columns: number = 2): Map<string, DashboardSlot> {
  const slots = new Map<string, DashboardSlot>();
  const rows: number[] = [];
  let groupRow = -1;
  let groupColumn = 0;
  let row = 0;
  let column = 0;
  for (const id of cards) {
    const span = dashboardSpan(id, columns);
    while (true) {
      if (groupRow >= 0 && row === groupRow + 1 && column < groupColumn + 2 && column + span > groupColumn) {
        column = groupColumn + 2;
      }
      if (column + span <= columns) { break; }
      row++;
      column = 0;
    }
    if (columns === 4 && id === 'groups') {
      groupRow = row;
      groupColumn = column;
      rows[row] = rows[row] ?? 0;
    } else {
      rows[row] = Math.max(rows[row] ?? 0, heights.get(id) ?? 0);
    }
    slots.set(id, { x: column * (width + gap) / columns, y: row,
      width: dashboardCardWidth(id, width, columns, gap), height: 0 });
    column += span;
  }
  if (groupRow >= 0) {
    const height = heights.get('groups') ?? 0;
    // 旁边只排了一行时，第二行不额外占据一条空白间距。
    const second = rows[groupRow + 1] ?? 0;
    rows[groupRow] = Math.max(rows[groupRow], height - (second > 0 ? second + gap : 0));
  }
  let y = 0;
  let previous = 0;
  for (const slot of slots.values()) {
    const index = slot.y;
    while (previous < index) {
      const height = rows[previous++] ?? 0;
      if (height > 0) { y += height + gap; }
    }
    slot.y = y;
    slot.height = rows[index];
  }
  const group = slots.get('groups');
  if (group !== undefined && groupRow >= 0 && rows[groupRow + 1] > 0) {
    group.height += rows[groupRow + 1] + (group.height > 0 ? gap : 0);
  }
  return slots;
}

// 只存最近一次真实测量，滚动不触发卡片重排。
export class DashboardGridMetrics {
  width: number = 0;
  columns: number = 2;
  heights: Map<string, number> = new Map<string, number>();
  slots: Map<string, DashboardSlot> = new Map<string, DashboardSlot>();
}

// 宽屏一屏放得下、滚动距离被系统截短时，保留原卡片锚点供再次折叠使用。
export class DashboardScrollAnchor {
  private card: string = '';
  private offset: number;

  constructor(offset: number, gridTop: number, slots: Map<string, DashboardSlot>) {
    this.offset = Math.max(0, offset);
    const y = offset - gridTop;
    let top = -1;
    // 跨两行的代理组和下一行都可见时以较近的一行为准。
    slots.forEach((slot: DashboardSlot, id: string): void => {
      if (slot.y <= y && slot.y > top) {
        top = slot.y;
        this.card = id;
        this.offset = y - top;
      }
    });
  }

  resolve(gridTop: number, slots: Map<string, DashboardSlot>): number {
    const slot = slots.get(this.card);
    if (slot === undefined) { return this.offset >= gridTop ? 0 : this.offset; }
    return gridTop + slot.y + this.offset;
  }
}

// 两种顺序下落位相同时，手要朝换位方向偏出这么远才换。
const SAME_SLOT_SHIFT = 32;

// 同一轮拖动中其他卡片的相对次序不变，浮起时算一次所有候选位置，跟手帧只比较距离。
export function dashboardDropTargets(cards: string[], id: string, grid: DashboardGridMetrics): DashboardSlot[] {
  const from = cards.indexOf(id);
  const targets: DashboardSlot[] = [];
  for (let to = 0; to < cards.length; to++) {
    const slots = from === to ? grid.slots : dashboardSlots(movedDashboardCards(cards, from, to),
      grid.heights, grid.width, DASHBOARD_GAP, grid.columns);
    targets.push(slots.get(id) as DashboardSlot);
  }
  return targets;
}

function centerDistance(slot: DashboardSlot, x: number, y: number): number {
  return Math.hypot(slot.x + slot.width / 2 - x, slot.y + slot.height / 2 - y);
}

// 只有比当前顺序近出 slack 以上才换，避免在两个落位的分界上来回跳。
export function dashboardDropIndex(targets: DashboardSlot[], from: number, x: number, y: number, slack: number): number {
  const current = targets[from];
  let best = from;
  let nearest = centerDistance(current, x, y) - slack;
  for (let to = 0; to < targets.length; to++) {
    if (to === from) { continue; }
    const next = centerDistance(targets[to], x, y);
    if (next < nearest) {
      best = to;
      nearest = next;
    }
  }
  // 整行卡越过落单的半宽卡时自身落位不变，这种情况看手偏向哪边。
  if (best === from) {
    const offset = y - current.y - current.height / 2;
    const step = offset > 0 ? 1 : -1;
    const adjacent = targets[from + step];
    if (Math.abs(offset) > SAME_SLOT_SHIFT && adjacent !== undefined && adjacent.x === current.x &&
      adjacent.y === current.y) {
      return from + step;
    }
  }
  return best;
}

const CARD_NAMES: Record<string, string> = {
  'status': 'exit', 'currentOutbound': 'exit', 'networkSpeed': 'speed', 'outboundMode': 'mode', 'outboundModeV2': 'mode',
  'profiles': 'profile', 'proxyGroups': 'groups', 'vpnButton': 'vpn', 'serviceStatus': 'services',
  'connectionStats': 'connections', 'intranetIp': 'lan', 'memoryInfo': 'memory',
  'connections': 'connections', 'requests': 'connections', 'dnsQueries': 'connections',
  'trafficUsage': 'traffic', 'networkDetection': 'lan', 'lanp': 'lan'
};

export function dashboardCards(stored: string[]): string[] {
  const cards: string[] = [];
  for (const name of stored) {
    const id = CARD_NAMES[name] ?? name;
    if (DASHBOARD_CARDS.includes(id) && !cards.includes(id)) {
      cards.push(id);
    }
  }
  return cards;
}

export function movedDashboardCards(cards: string[], from: number, to: number): string[] {
  if (from < 0 || from >= cards.length || to < 0 || to >= cards.length) {
    return cards.slice();
  }
  const changed = cards.slice();
  const moved = changed.splice(from, 1)[0];
  changed.splice(to, 0, moved);
  return changed;
}

export function dashboardCardTitle(id: string): ResourceStr {
  switch (id) {
    case 'mode': return $r('app.string.card_mode');
    case 'exit': return $r('app.string.card_exit');
    case 'profile': return $r('app.string.card_profile');
    case 'groups': return $r('app.string.card_group');
    case 'vpn': return $r('app.string.dash_vpn');
    case 'services': return $r('app.string.card_services');
    case 'connections': return $r('app.string.card_conn_stats');
    case 'lan': return $r('app.string.card_lan_ip');
    case 'memory': return $r('app.string.card_memory');
    case 'traffic': return $r('app.string.card_traffic_usage');
    default: return id;
  }
}

export function dashboardCardGlyph(id: string): string {
  switch (id) {
    case 'mode': return 'split';
    case 'exit': return 'locate';
    case 'profile': return 'profiles';
    case 'groups': return 'layers';
    case 'vpn': return 'vpn';
    case 'services': return 'verified';
    case 'connections': return 'connections';
    case 'lan': return 'devices';
    case 'traffic': return 'usage';
    default: return 'memory';
  }
}
