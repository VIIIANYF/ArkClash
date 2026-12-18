import { fileIo } from '@kit.CoreFileKit';
import { http } from '@kit.NetworkKit';
import { call } from '../shared/ControllerRequest';
import { ControllerSocket } from '../shared/ControllerSocket';

// 文件名和字段与内核 core/internal/usage 一致，两边一起改。
const USAGE_FILE = 'traffic-usage.json';
const HOUR_MS = 3600000;
const OUTBOUND_LIMIT = 12;
const DOMAIN_LIMIT = 16;
const DOMAIN_APP_LIMIT = 8;
const BREAKDOWN_CACHE_LIMIT = 6;
const BREAKDOWN_CONSUMER = 'traffic-stats';
export const USAGE_DAYS = 7;

export type TrafficRange = 'today' | 'week' | 'month';

export interface TrafficUsageHour {
  hour: number;
  upload: number;
  download: number;
}

export interface TrafficNamedUsage {
  name: string;
  upload: number;
  download: number;
  apps?: TrafficAppUsage[];
}

export interface TrafficAppUsage {
  bundle: string;
  upload: number;
  download: number;
}

export interface TrafficHourBreakdown {
  hour: number;
  outbounds: TrafficNamedUsage[];
  domains: TrafficNamedUsage[];
}

export interface TrafficDayBreakdown {
  day: number;
  outbounds: TrafficNamedUsage[];
  domains: TrafficNamedUsage[];
}

export interface TrafficUsageSnapshot {
  hours: TrafficUsageHour[];
  hourBreakdowns: TrafficHourBreakdown[];
  days: TrafficDayBreakdown[];
  breakdownRev: number;
}

export interface TrafficBreakdownResult {
  startHour: number;
  endHour: number;
  breakdownRev: number;
  outbounds: TrafficNamedUsage[];
  domains: TrafficNamedUsage[];
}

export interface TrafficRangeWindow {
  startMs: number;
  endMs: number;
  startHour: number;
  endHour: number;
}

export interface TrafficBarPoint {
  key: string;
  label: string;
  upload: number;
  download: number;
  total: number;
}

export interface TrafficRangeReport {
  download: number;
  upload: number;
  total: number;
  bars: TrafficBarPoint[];
  outbounds: TrafficNamedUsage[];
  domains: TrafficNamedUsage[];
}

interface TrafficUsageDocument {
  version: number;
  hours: TrafficUsageHour[];
  hourBreakdowns?: TrafficHourBreakdown[];
  days?: TrafficDayBreakdown[];
  breakdownRev?: number;
}

interface TrafficBreakdownPayload {
  startHour: number;
  endHour: number;
  breakdownRev: number;
  outbounds?: TrafficNamedUsage[];
  domains?: TrafficNamedUsage[];
}

function usageCount(value: number): boolean {
  return Number.isSafeInteger(value) && value >= 0;
}

function validNamedUsage(item: TrafficNamedUsage): boolean {
  return typeof item.name === 'string' && item.name !== '' &&
    usageCount(item.upload) && usageCount(item.download);
}

function normalizeAppUsage(raw: TrafficAppUsage[] | undefined): TrafficAppUsage[] {
  if (!Array.isArray(raw)) {
    return [];
  }
  return raw.slice(0, DOMAIN_APP_LIMIT).filter((item: TrafficAppUsage): boolean =>
    item !== null && typeof item === 'object' && typeof item.bundle === 'string' &&
    item.bundle !== '' && item.bundle.length <= 256 && usageCount(item.upload) && usageCount(item.download));
}

function normalizeNamedList(raw: TrafficNamedUsage[] | undefined): TrafficNamedUsage[] {
  if (!Array.isArray(raw)) {
    return [];
  }
  return raw.filter((item: TrafficNamedUsage): boolean =>
    item !== null && typeof item === 'object' && validNamedUsage(item));
}

function normalizeHourBreakdowns(raw: TrafficHourBreakdown[] | undefined): TrafficHourBreakdown[] {
  if (!Array.isArray(raw)) {
    return [];
  }
  const result: TrafficHourBreakdown[] = [];
  for (const entry of raw) {
    if (entry === null || typeof entry !== 'object' || !usageCount(entry.hour)) {
      continue;
    }
    result.push({
      hour: entry.hour,
      outbounds: normalizeNamedList(entry.outbounds),
      domains: normalizeNamedList(entry.domains)
    });
  }
  return result;
}

function normalizeDayBreakdowns(raw: TrafficDayBreakdown[] | undefined): TrafficDayBreakdown[] {
  if (!Array.isArray(raw)) {
    return [];
  }
  const result: TrafficDayBreakdown[] = [];
  for (const entry of raw) {
    if (entry === null || typeof entry !== 'object' || !usageCount(entry.day)) {
      continue;
    }
    result.push({
      day: entry.day,
      outbounds: normalizeNamedList(entry.outbounds),
      domains: normalizeNamedList(entry.domains)
    });
  }
  return result;
}

export function parseTrafficUsageSnapshot(text: string): TrafficUsageSnapshot {
  const parsed = JSON.parse(text) as TrafficUsageDocument;
  if (parsed === null || typeof parsed !== 'object' || parsed.version !== 1 || !Array.isArray(parsed.hours) ||
    !parsed.hours.every((item: TrafficUsageHour): boolean =>
      item !== null && typeof item === 'object' &&
      usageCount(item.hour) && usageCount(item.upload) && usageCount(item.download))) {
    throw new Error('usage_invalid_data');
  }
  const breakdownRev = parsed.breakdownRev !== undefined && usageCount(parsed.breakdownRev) ? parsed.breakdownRev : 0;
  return {
    hours: parsed.hours,
    hourBreakdowns: normalizeHourBreakdowns(parsed.hourBreakdowns),
    days: normalizeDayBreakdowns(parsed.days),
    breakdownRev: breakdownRev
  };
}

export function parseTrafficBreakdownResponse(text: string): TrafficBreakdownResult {
  const parsed = JSON.parse(text) as TrafficBreakdownPayload;
  if (parsed === null || typeof parsed !== 'object' ||
    !usageCount(parsed.startHour) || !usageCount(parsed.endHour) || parsed.endHour < parsed.startHour ||
    !usageCount(parsed.breakdownRev)) {
    throw new Error('usage_invalid_data');
  }
  return {
    startHour: parsed.startHour,
    endHour: parsed.endHour,
    breakdownRev: parsed.breakdownRev,
    outbounds: normalizeNamedList(parsed.outbounds),
    domains: normalizeNamedList(parsed.domains)
  };
}

export function parseTrafficUsage(text: string): TrafficUsageHour[] {
  return parseTrafficUsageSnapshot(text).hours;
}

/** 按本地零点计算所选时间范围的毫秒区间与等价 UTC 小时窗口 [startHour, endHour)。 */
export function trafficRangeWindow(range: TrafficRange, now: number): TrafficRangeWindow {
  const todayStart = new Date(now);
  todayStart.setHours(0, 0, 0, 0);
  const todayEnd = new Date(todayStart.getTime());
  todayEnd.setDate(todayEnd.getDate() + 1);
  let startMs = todayStart.getTime();
  const endMs = todayEnd.getTime();
  if (range === 'week') {
    const startDate = new Date(todayStart.getTime());
    startDate.setDate(startDate.getDate() - 6);
    startMs = startDate.getTime();
  } else if (range === 'month') {
    const startDate = new Date(todayStart.getTime());
    startDate.setDate(startDate.getDate() - 29);
    startMs = startDate.getTime();
  }
  // 整数小时 h 满足 h * HOUR_MS ∈ [startMs, endMs) 等价于 h ∈ [ceil(startMs/HOUR_MS), ceil(endMs/HOUR_MS))。
  return {
    startMs: startMs,
    endMs: endMs,
    startHour: Math.ceil(startMs / HOUR_MS),
    endHour: Math.ceil(endMs / HOUR_MS)
  };
}

/** 按本地日期汇总最近 7 天的上下行合计，末项是今天。小时桶按起始时刻归属日期，半小时时区的零点前后最多偏半小时。 */
export function dailyTrafficUsage(hours: TrafficUsageHour[], now: number): number[] {
  const midnight = new Date(now);
  midnight.setHours(0, 0, 0, 0);
  midnight.setDate(midnight.getDate() - (USAGE_DAYS - 1));
  // 8 个本地零点围出 7 天；逐日推进日期，夏令时切换日也对齐零点。
  const starts: number[] = [];
  for (let edge = 0; edge <= USAGE_DAYS; edge++) {
    starts.push(midnight.getTime());
    midnight.setDate(midnight.getDate() + 1);
  }
  const days: number[] = [];
  for (let day = 0; day < USAGE_DAYS; day++) {
    let total = 0;
    for (const item of hours) {
      const at = item.hour * HOUR_MS;
      if (at >= starts[day] && at < starts[day + 1]) { total += item.upload + item.download; }
    }
    days.push(total);
  }
  return days;
}

function sumHoursInWindow(hours: TrafficUsageHour[], startMs: number, endMs: number): TrafficNamedUsage {
  let upload = 0;
  let download = 0;
  for (const item of hours) {
    const at = item.hour * HOUR_MS;
    if (at >= startMs && at < endMs) {
      upload += item.upload;
      download += item.download;
    }
  }
  return { name: '', upload: upload, download: download };
}

function mergeNamedUsage(totals: Map<string, TrafficNamedUsage>, items: TrafficNamedUsage[], weight: number = 1): void {
  if (weight <= 0) {
    return;
  }
  for (const item of items) {
    let upload = item.upload;
    let download = item.download;
    if (weight < 1) {
      upload = Math.floor(upload * weight);
      download = Math.floor(download * weight);
      if (upload <= 0 && download <= 0) {
        continue;
      }
    }
    const existing = totals.get(item.name);
    if (existing === undefined) {
      totals.set(item.name, { name: item.name, upload: upload, download: download });
    } else {
      existing.upload += upload;
      existing.download += download;
    }
  }
}

function aggregateBreakdowns(
  hours: TrafficUsageHour[],
  hourBreakdowns: TrafficHourBreakdown[],
  legacyDays: TrafficDayBreakdown[],
  startHour: number,
  endHour: number,
  pickHour: (entry: TrafficHourBreakdown) => TrafficNamedUsage[],
  pickDay: (entry: TrafficDayBreakdown) => TrafficNamedUsage[],
  limit: number
): TrafficNamedUsage[] {
  const totals: Map<string, TrafficNamedUsage> = new Map<string, TrafficNamedUsage>();
  const hourlyCovered: Set<number> = new Set<number>();
  for (const entry of hourBreakdowns) {
    hourlyCovered.add(entry.hour);
    if (entry.hour < startHour || entry.hour >= endHour) {
      continue;
    }
    mergeNamedUsage(totals, pickHour(entry));
  }
  // 新版记录器不再写入 legacyDays，旧版按天明细与升级后的小时明细互不重叠；
  // 跨本地零点仅部分重叠的旧天桶按未覆盖小时流量占比折算，与内核 breakdown 口径保持一致。
  for (const entry of legacyDays) {
    const dayStart = entry.day * 24;
    const dayEnd = dayStart + 24;
    if (dayEnd <= startHour || dayStart >= endHour) {
      continue;
    }
    let weight = 1;
    if (dayStart < startHour || dayEnd > endHour) {
      const overlapStart = Math.max(dayStart, startHour);
      const overlapEnd = Math.min(dayEnd, endHour);
      let uncoveredDay = 0;
      let uncoveredOverlap = 0;
      for (const h of hours) {
        if (h.hour < dayStart || h.hour >= dayEnd || hourlyCovered.has(h.hour)) {
          continue;
        }
        const total = h.upload + h.download;
        uncoveredDay += total;
        if (h.hour >= overlapStart && h.hour < overlapEnd) {
          uncoveredOverlap += total;
        }
      }
      if (uncoveredDay > 0) {
        if (uncoveredOverlap <= 0) {
          continue;
        }
        weight = uncoveredOverlap / uncoveredDay;
      }
    }
    mergeNamedUsage(totals, pickDay(entry), weight);
  }
  const list = Array.from<TrafficNamedUsage>(totals.values());
  list.sort((a: TrafficNamedUsage, b: TrafficNamedUsage): number =>
    (b.upload + b.download) - (a.upload + a.download) || a.name.localeCompare(b.name));
  return list.slice(0, limit);
}

const WEEKDAY_SHORT: string[] = ['日', '一', '二', '三', '四', '五', '六'];

/** 按「今天 / 7 天 / 30 天」计算分柱、上下行汇总及按本地时区边界对齐的出口/域名 Top-N 排行。 */
export function trafficRangeReport(
  hours: TrafficUsageHour[],
  hourBreakdowns: TrafficHourBreakdown[],
  range: TrafficRange,
  now: number,
  legacyDays: TrafficDayBreakdown[] = [],
  remoteBreakdown?: TrafficBreakdownResult
): TrafficRangeReport {
  const window = trafficRangeWindow(range, now);
  const bars: TrafficBarPoint[] = [];

  if (range === 'today') {
    for (let slot = 0; slot < 6; slot++) {
      // 末桶收尾对齐次日本地零点，避免夏令时 23/25 小时切换日多算或漏算 1 小时。
      const slotStart = Math.min(window.startMs + slot * 4 * HOUR_MS, window.endMs);
      const slotEnd = slot === 5 ? window.endMs : Math.min(slotStart + 4 * HOUR_MS, window.endMs);
      const sum = sumHoursInWindow(hours, slotStart, slotEnd);
      bars.push({
        key: `h-${slot}`,
        label: slot === 0 ? '0 时' : `${slot * 4}`,
        upload: sum.upload,
        download: sum.download,
        total: sum.upload + sum.download
      });
    }
  } else if (range === 'week') {
    const startDate = new Date(window.startMs);
    for (let i = 0; i < 7; i++) {
      const d0 = new Date(startDate.getTime());
      d0.setDate(d0.getDate() + i);
      const d1 = new Date(d0.getTime());
      d1.setDate(d1.getDate() + 1);
      const sum = sumHoursInWindow(hours, d0.getTime(), d1.getTime());
      bars.push({
        key: `d-${i}`,
        label: WEEKDAY_SHORT[d0.getDay()],
        upload: sum.upload,
        download: sum.download,
        total: sum.upload + sum.download
      });
    }
  } else {
    // 30 天按 4 个周期桶汇总（前 3 桶各 7 天，末桶 9 天覆盖至今日）。
    const spans: number[] = [7, 7, 7, 9];
    let cursor = new Date(window.startMs);
    for (let i = 0; i < spans.length; i++) {
      const next = new Date(cursor.getTime());
      next.setDate(next.getDate() + spans[i]);
      const sum = sumHoursInWindow(hours, cursor.getTime(), next.getTime());
      bars.push({
        key: `w-${i}`,
        label: `${i + 1} 周`,
        upload: sum.upload,
        download: sum.download,
        total: sum.upload + sum.download
      });
      cursor = next;
    }
  }

  let download = 0;
  let upload = 0;
  for (const bar of bars) {
    download += bar.download;
    upload += bar.upload;
  }
  const hasRemote = remoteBreakdown !== undefined &&
    remoteBreakdown.startHour === window.startHour && remoteBreakdown.endHour === window.endHour;
  return {
    download: download,
    upload: upload,
    total: download + upload,
    bars: bars,
    outbounds: hasRemote ? remoteBreakdown!.outbounds.slice(0, OUTBOUND_LIMIT) :
      aggregateBreakdowns(hours, hourBreakdowns, legacyDays, window.startHour, window.endHour,
        (entry: TrafficHourBreakdown): TrafficNamedUsage[] => entry.outbounds,
        (entry: TrafficDayBreakdown): TrafficNamedUsage[] => entry.outbounds,
        OUTBOUND_LIMIT),
    domains: hasRemote ? remoteBreakdown!.domains.slice(0, DOMAIN_LIMIT) :
      aggregateBreakdowns(hours, hourBreakdowns, legacyDays, window.startHour, window.endHour,
        (entry: TrafficHourBreakdown): TrafficNamedUsage[] => entry.domains,
        (entry: TrafficDayBreakdown): TrafficNamedUsage[] => entry.domains,
        DOMAIN_LIMIT)
  };
}

/** 首页流量使用卡与流量统计页共用数据源：先读内核落盘文件，在线订阅轻量小时推送，明细仅在统计页按需拉取。 */
@ObservedV2
export class TrafficUsage {
  // 空数组表示还没读到数据。
  @Trace days: number[] = [];
  @Trace revision: number = 0;
  private hours?: TrafficUsageHour[];
  private hourBreakdowns: TrafficHourBreakdown[] = [];
  private legacyDays: TrafficDayBreakdown[] = [];
  private breakdownCache: Map<string, TrafficBreakdownResult> = new Map<string, TrafficBreakdownResult>();
  private breakdownRange: TrafficRange = 'today';
  private latestBreakdownRev: number = -1;
  private breakdownGeneration: number = 0;
  private breakdownInFlight: boolean = false;
  private breakdownDirty: boolean = false;
  private activeFilesDir: string = '';
  private coreReady: boolean = false;
  private bootId: string = '';
  private socket?: ControllerSocket;
  private generation: number = 0;
  // 推送帧比文件新，之后才读完的文件结果要丢掉。
  private frames: number = 0;
  private consumers: Set<string> = new Set<string>();

  observe(filesDir: string, visible: boolean, ready: boolean, bootId: string, consumer: string = 'dashboard'): void {
    if (visible) {
      this.consumers.add(consumer);
    } else {
      this.consumers.delete(consumer);
      if (consumer === BREAKDOWN_CONSUMER) {
        this.cancelBreakdowns();
      }
    }
    this.activeFilesDir = filesDir;
    this.coreReady = ready;
    if (this.consumers.size === 0) {
      this.stopStream();
      return;
    }
    const bootChanged = bootId !== this.bootId;
    if (!ready || bootChanged || this.socket?.state === 'failed') {
      this.stopStream();
    }
    if (!ready || bootChanged) {
      this.resetBreakdownCache();
    }
    this.bootId = bootId;
    // 离页期间可能跨天，先用手头的数据重新归类。
    this.publish();
    if (this.socket === undefined) {
      this.load(filesDir);
      if (ready) {
        this.start(filesDir);
      }
    }
    if (ready && this.consumers.has(BREAKDOWN_CONSUMER)) {
      this.refreshBreakdownIfNeeded(false);
    }
  }

  /** 流量统计页切换时间范围时通知数据源按需拉取该本地窗口的排行明细。 */
  setRange(range: TrafficRange): void {
    this.breakdownRange = range;
    ++this.revision;
    if (this.coreReady && this.activeFilesDir !== '' && this.consumers.has(BREAKDOWN_CONSUMER)) {
      this.refreshBreakdownIfNeeded(false);
    }
  }

  stop(consumer: string = 'dashboard'): void {
    this.consumers.delete(consumer);
    if (consumer === BREAKDOWN_CONSUMER) {
      this.cancelBreakdowns();
    }
    if (this.consumers.size === 0) {
      this.stopStream();
    }
  }

  report(range: TrafficRange, now: number = Date.now()): TrafficRangeReport {
    const window = trafficRangeWindow(range, now);
    const cached = this.breakdownCache.get(`${window.startHour}:${window.endHour}`);
    return trafficRangeReport(this.hours ?? [], this.hourBreakdowns, range, now, this.legacyDays, cached);
  }

  domainApps(domain: string, range: TrafficRange, now: number): TrafficAppUsage[] {
    const window = trafficRangeWindow(range, now);
    const cached = this.breakdownCache.get(`${window.startHour}:${window.endHour}`);
    const current = cached?.domains.find((item: TrafficNamedUsage): boolean => item.name === domain);
    if (current !== undefined) {
      return normalizeAppUsage(current.apps);
    }
    const totals = new Map<string, TrafficAppUsage>();
    for (const hour of this.hourBreakdowns) {
      if (hour.hour < window.startHour || hour.hour >= window.endHour) {
        continue;
      }
      const entry = hour.domains.find((item: TrafficNamedUsage): boolean => item.name === domain);
      for (const app of normalizeAppUsage(entry?.apps)) {
        const existing = totals.get(app.bundle);
        totals.set(app.bundle, {
          bundle: app.bundle,
          upload: (existing?.upload ?? 0) + app.upload,
          download: (existing?.download ?? 0) + app.download
        });
      }
    }
    return Array.from(totals.values()).sort((left: TrafficAppUsage, right: TrafficAppUsage): number =>
      (right.upload + right.download) - (left.upload + left.download) || left.bundle.localeCompare(right.bundle))
      .slice(0, DOMAIN_APP_LIMIT);
  }

  private cancelBreakdowns(): void {
    ++this.breakdownGeneration;
    this.breakdownInFlight = false;
    this.breakdownDirty = false;
  }

  private resetBreakdownCache(): void {
    ++this.breakdownGeneration;
    this.breakdownInFlight = false;
    this.breakdownDirty = false;
    this.latestBreakdownRev = -1;
    this.breakdownCache.clear();
  }

  private stopStream(): void {
    ++this.generation;
    const socket = this.socket;
    this.socket = undefined;
    socket?.stop();
  }

  private start(filesDir: string): void {
    const generation = ++this.generation;
    const socket = new ControllerSocket('/arkclash/usage', (text: string): void => {
      if (generation !== this.generation) { return; }
      let snapshot: TrafficUsageSnapshot;
      try {
        snapshot = parseTrafficUsageSnapshot(text);
      } catch (_error) {
        socket.fail('usage_invalid_data');
        return;
      }
      this.hours = snapshot.hours;
      // 兼容旧内核或测试直接推送完整明细帧，同时支持新内核只推送 breakdownRev。
      if (snapshot.hourBreakdowns.length > 0) {
        this.hourBreakdowns = snapshot.hourBreakdowns;
      }
      if (snapshot.days.length > 0) {
        this.legacyDays = snapshot.days;
      }
      const revChanged = snapshot.breakdownRev !== this.latestBreakdownRev;
      this.latestBreakdownRev = snapshot.breakdownRev;
      this.frames++;
      this.publish();
      if (revChanged && this.consumers.has(BREAKDOWN_CONSUMER)) {
        this.refreshBreakdownIfNeeded(true);
      }
    });
    this.socket = socket;
    socket.start(filesDir);
  }

  private refreshBreakdownIfNeeded(force: boolean): void {
    if (!this.coreReady || this.activeFilesDir === '' || !this.consumers.has(BREAKDOWN_CONSUMER)) {
      return;
    }
    const window = trafficRangeWindow(this.breakdownRange, Date.now());
    const key = `${window.startHour}:${window.endHour}`;
    const cached = this.breakdownCache.get(key);
    if (!force && cached !== undefined &&
      (this.latestBreakdownRev < 0 || cached.breakdownRev === this.latestBreakdownRev)) {
      return;
    }
    if (this.breakdownInFlight) {
      this.breakdownDirty = true;
      return;
    }
    this.fetchBreakdown(this.activeFilesDir, window.startHour, window.endHour, key);
  }

  private async fetchBreakdown(filesDir: string, startHour: number, endHour: number, key: string): Promise<void> {
    const generation = this.breakdownGeneration;
    this.breakdownInFlight = true;
    this.breakdownDirty = false;
    try {
      const query = `/arkclash/usage/breakdown?startHour=${startHour}&endHour=${endHour}` +
        `&outboundLimit=${OUTBOUND_LIMIT}&domainLimit=${DOMAIN_LIMIT}`;
      const result = parseTrafficBreakdownResponse(await call(filesDir, http.RequestMethod.GET, query));
      if (generation !== this.breakdownGeneration || !this.consumers.has(BREAKDOWN_CONSUMER)) {
        return;
      }
      this.breakdownCache.delete(key);
      this.breakdownCache.set(key, result);
      while (this.breakdownCache.size > BREAKDOWN_CACHE_LIMIT) {
        const keys = Array.from<string>(this.breakdownCache.keys());
        if (keys.length === 0) {
          break;
        }
        this.breakdownCache.delete(keys[0]);
      }
      ++this.revision;
    } catch (_error) {
      // 在线拉取失败时保留已缓存或落盘的本地小时明细，等待下次修订号变化重试。
    } finally {
      if (generation === this.breakdownGeneration) {
        this.breakdownInFlight = false;
        if (this.breakdownDirty && this.consumers.has(BREAKDOWN_CONSUMER)) {
          this.breakdownDirty = false;
          this.refreshBreakdownIfNeeded(false);
        }
      }
    }
  }

  private async load(filesDir: string): Promise<void> {
    const frames = this.frames;
    try {
      const path = `${filesDir}/${USAGE_FILE}`;
      const snapshot: TrafficUsageSnapshot = await fileIo.access(path) ?
        parseTrafficUsageSnapshot(await fileIo.readText(path)) :
        { hours: [], hourBreakdowns: [], days: [], breakdownRev: 0 };
      if (frames !== this.frames) { return; }
      this.hours = snapshot.hours;
      this.hourBreakdowns = snapshot.hourBreakdowns;
      this.legacyDays = snapshot.days;
      this.publish();
    } catch (_error) {
      // 读不出缓存时保持原样，内核推送到达后覆盖。
    }
  }

  private publish(): void {
    if (this.hours !== undefined) {
      this.days = dailyTrafficUsage(this.hours, Date.now());
      ++this.revision;
    }
  }
}

export const trafficUsage: TrafficUsage = new TrafficUsage();
