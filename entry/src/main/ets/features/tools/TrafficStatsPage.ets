import { common } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { i18n } from '@kit.LocalizationKit';
import { peekAccessAppLabels } from '../../client/AccessAppLabels';
import { Connection, connection } from '../../client/Connection';
import {
  TrafficAppUsage, TrafficBarPoint, TrafficNamedUsage, TrafficRange, TrafficRangeReport, TrafficUsage, trafficUsage
} from '../../client/TrafficUsage';
import { ObjectActionSheet, SheetActionItem, SheetObjectHeader } from '../../components/ActionSheet';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { CapsuleSeg, CapsuleSegOption } from '../../components/CapsuleSeg';
import { DestinationTitle } from '../../components/DestinationTitle';
import { formatBytes } from '../../components/Format';
import { LeafBadge } from '../../components/LeafBadge';
import { displayNodeText, nodeRegionCode, splitNodeTag } from '../../components/NodeRegion';
import { ScrollDestination } from '../../components/ScrollDestination';
import { PAGE_GUTTER } from '../../components/Theme';
import { hasTrafficAppPermission } from '../../shared/TrafficAppPermission';
import { findAccessCatalogEntry } from './AccessControlCatalog';
import { SettingsSection } from './SettingsSection';
import { SymbolIcon } from '../../components/SymbolIcon';
import { TrafficDomainOwner, trafficDomainOwner } from './TrafficDomainOwner';

const TRAFFIC_RANGES: TrafficRange[] = ['today', 'week', 'month'];
const RANGE_OPTIONS: CapsuleSegOption[] = [
  { key: 'today', label: $r('app.string.traffic_range_today') },
  { key: 'week', label: $r('app.string.traffic_range_week') },
  { key: 'month', label: $r('app.string.traffic_range_month') }
];
const BAR_MAX_HEIGHT = 96;
const BAR_MIN_HEIGHT = 6;

interface RegionKeywordRule {
  code: string;
  pattern: RegExp;
}

interface DomainAppRow {
  bundle: string;
  label: ResourceStr;
  bytes: number;
}

const REGION_KEYWORD_RULES: RegionKeywordRule[] = [
  { code: 'JP', pattern: /日本|东京|大阪|埼玉|横滨|japan|tokyo|osaka/i },
  { code: 'HK', pattern: /香港|港线|hong\s*kong/i },
  { code: 'TW', pattern: /台湾|台北|新北|高雄|彰化|台中|taiwan|taipei/i },
  { code: 'SG', pattern: /新加坡|狮城|singapore/i },
  { code: 'US', pattern: /美国|洛杉矶|圣何塞|硅谷|西雅图|纽约|芝加哥|达拉斯|凤凰城|america|united\s*states/i },
  { code: 'KR', pattern: /韩国|首尔|春川|釜山|korea|seoul/i },
  { code: 'GB', pattern: /英国|伦敦|united\s*kingdom|london|\buk\b/i },
  { code: 'DE', pattern: /德国|法兰克福|germany|frankfurt/i },
  { code: 'FR', pattern: /法国|巴黎|france|paris/i },
  { code: 'NL', pattern: /荷兰|阿姆斯特丹|netherlands/i },
  { code: 'CA', pattern: /加拿大|多伦多|温哥华|canada/i },
  { code: 'AU', pattern: /澳大利亚|澳洲|悉尼|墨尔本|australia|sydney/i },
  { code: 'IN', pattern: /印度|孟买|india/i },
  { code: 'RU', pattern: /俄罗斯|莫斯科|russia/i },
  { code: 'MY', pattern: /马来西亚|吉隆坡|malaysia/i },
  { code: 'TR', pattern: /土耳其|伊斯坦布尔|turkey/i },
  { code: 'AR', pattern: /阿根廷|argentina/i },
  { code: 'VN', pattern: /越南|vietnam/i },
  { code: 'TH', pattern: /泰国|曼谷|thailand/i },
  { code: 'PH', pattern: /菲律宾|philippines/i }
];

const LEADING_FLAG_PREFIX: RegExp = new RegExp('^\\p{Regional_Indicator}{2}\\s*', 'u');

// 优先从国旗表情提取两位地区码，缺失时按地区关键词兜底；识别不出返回空串以显示统一代理图标。
function outboundRegionCode(name: string): string {
  const flag = nodeRegionCode(name);
  if (flag !== '') {
    return flag;
  }
  for (const rule of REGION_KEYWORD_RULES) {
    if (rule.pattern.test(name)) {
      return rule.code;
    }
  }
  return '';
}

function outboundDisplayName(name: string, regionCode: string): string {
  const normalized = displayNodeText(name);
  const parts = splitNodeTag(normalized);
  const base = parts.name.trim() !== '' ? parts.name.trim() : normalized;
  if (regionCode === '') {
    return base;
  }
  const withoutFlag = base.replace(LEADING_FLAG_PREFIX, '').trim();
  return withoutFlag !== '' ? withoutFlag : base;
}

function outboundTagText(name: string): string {
  return splitNodeTag(name).tag;
}

function isDirectOutbound(name: string): boolean {
  return name.trim().toUpperCase() === 'DIRECT';
}

function isRejectOutbound(name: string): boolean {
  const upper = name.trim().toUpperCase();
  return upper === 'REJECT' || upper === 'REJECT-DROP';
}

// 流量统计页：支持今天 / 7 天 / 30 天维度查看下载与上传总量、分时段柱状图、按出口与按域名排行。
@ComponentV2
export struct TrafficStatsPage {
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private conn: Connection = connection;
  @Local private usage: TrafficUsage = trafficUsage;
  @Param foreground: boolean = true;
  @Param reduceMotion: boolean = false;
  @Event onAddRule: (target: string) => void = () => {};
  @Event onRuleTest: (target: string) => void = () => {};
  @Local private rangeIndex: number = 0;
  @Local private selectedBar: number = -1;
  @Local private actionDomain: string = '';
  @Local private showDomainDetails: boolean = false;
  @Local private actionOwner: TrafficDomainOwner = {};
  @Local private actionApps: DomainAppRow[] = [];
  @Local private actionShown: boolean = false;
  @Local private trafficAppPermission: boolean | undefined = undefined;
  private shown: boolean = false;
  private permissionCheck: number = 0;

  aboutToDisappear(): void {
    this.shown = false;
    this.usage.stop('traffic-stats');
  }

  private async refreshTrafficAppPermission(): Promise<void> {
    const check = ++this.permissionCheck;
    const granted = await hasTrafficAppPermission();
    if (this.shown && check === this.permissionCheck) {
      this.trafficAppPermission = granted;
    }
  }

  @Monitor('foreground', 'conn.coreReady', 'conn.bootId')
  syncObserver(): void {
    const visible = this.shown && this.foreground;
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (!visible || context === undefined) {
      this.usage.stop('traffic-stats');
      return;
    }
    this.usage.observe(context.filesDir, true, this.conn.coreReady, this.conn.bootId, 'traffic-stats');
    this.usage.setRange(TRAFFIC_RANGES[this.rangeIndex] ?? 'today');
  }

  @Computed
  get activeReport(): TrafficRangeReport {
    // 同时读取 usage.revision 与 rangeIndex，确保推送与切换分段都会触发重算。
    const revision = this.usage.revision;
    const range = TRAFFIC_RANGES[this.rangeIndex] ?? 'today';
    return revision >= 0 ? this.usage.report(range) : this.usage.report(range);
  }

  @Computed
  get activeBarIdx(): number {
    const bars = this.activeReport.bars;
    if (this.selectedBar >= 0 && this.selectedBar < bars.length) {
      return this.selectedBar;
    }
    let best = bars.length - 1;
    let bestValue = -1;
    for (let i = 0; i < bars.length; i++) {
      if (bars[i].total >= bestValue) {
        bestValue = bars[i].total;
        best = i;
      }
    }
    return Math.max(0, best);
  }

  @Computed
  get activeBar(): TrafficBarPoint | undefined {
    const bars = this.activeReport.bars;
    return bars.length > 0 ? bars[this.activeBarIdx] : undefined;
  }

  @Computed
  get maxBarTotal(): number {
    let maxVal = 0;
    for (const bar of this.activeReport.bars) {
      if (bar.total > maxVal) {
        maxVal = bar.total;
      }
    }
    return maxVal;
  }

  @Computed
  get outboundShareBase(): number {
    let sum = 0;
    for (const item of this.activeReport.outbounds) {
      sum += item.upload + item.download;
    }
    return Math.max(this.activeReport.total, sum);
  }

  // Repeat 按 name 复用行时普通对象字段不会自动触发子表达式刷新，统一从最新的 activeReport 取实时字节数。
  private barTotalByKey(key: string, fallback: TrafficBarPoint): number {
    for (const bar of this.activeReport.bars) {
      if (bar.key === key) {
        return bar.total;
      }
    }
    return fallback.total;
  }

  private outboundBytesByName(name: string, fallback: TrafficNamedUsage): number {
    for (const item of this.activeReport.outbounds) {
      if (item.name === name) {
        return item.upload + item.download;
      }
    }
    return fallback.upload + fallback.download;
  }

  private domainBytesByName(name: string, fallback: TrafficNamedUsage): number {
    for (const item of this.activeReport.domains) {
      if (item.name === name) {
        return item.upload + item.download;
      }
    }
    return fallback.upload + fallback.download;
  }

  private barHeightForTotal(total: number, maxVal: number): number {
    if (maxVal <= 0 || total <= 0) {
      return BAR_MIN_HEIGHT;
    }
    return Math.max(BAR_MIN_HEIGHT, Math.round((total / maxVal) * BAR_MAX_HEIGHT));
  }

  private outboundMeterPercent(total: number, base: number): string {
    if (base <= 0 || total <= 0) {
      return '0%';
    }
    return `${Math.max(4, Math.min(100, Math.round((total / base) * 100)))}%`;
  }

  private outboundShareLabel(total: number, base: number): string {
    if (base <= 0 || total <= 0) {
      return '0%';
    }
    const pct = (total / base) * 100;
    if (pct < 1) {
      return '<1%';
    }
    return `${Math.min(100, Math.round(pct))}%`;
  }

  private toast(message: ResourceStr): void {
    if (this.shown && this.foreground) {
      this.getUIContext().getPromptAction().showToast({ message: message });
    }
  }

  private async copyDomain(domain: string): Promise<void> {
    if (domain === '') { return; }
    try {
      await pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, domain));
      this.toast($r('app.string.diagnostics_copied'));
    } catch (_error) {
      this.toast($r('app.string.diagnostics_copy_failed'));
    }
  }

  private domainActionHeader(): SheetObjectHeader {
    return {
      badgeText: this.actionDomain !== '' ? this.actionDomain.charAt(0).toUpperCase() : 'D',
      badgeTint: 'brand',
      title: this.actionDomain
    };
  }

  private domainActionItems(): SheetActionItem[] {
    return [
      { key: 'copy', label: $r('app.string.records_action_copy_target'), icon: $r('sys.symbol.rectangle_on_rectangle') },
      { key: 'rule', label: $r('app.string.records_action_add_rule'), icon: $r('sys.symbol.list_bullet') },
      { key: 'test', label: $r('app.string.records_action_test_address'), icon: $r('sys.symbol.scope') }
    ];
  }

  private handleDomainAction(key: string): void {
    const domain = this.actionDomain;
    this.actionShown = false;
    if (domain === '') { return; }
    if (key === 'copy') {
      this.copyDomain(domain);
    } else if (key === 'rule') {
      this.onAddRule(domain);
    } else if (key === 'test') {
      this.onRuleTest(domain);
    }
  }

  private openDomain(domain: string, showDetails: boolean): void {
    this.actionDomain = domain;
    this.showDomainDetails = showDetails;
    if (showDetails) {
      this.actionOwner = trafficDomainOwner(domain);
      this.actionApps = this.domainAppRows(domain);
    }
    this.actionShown = true;
  }

  private domainAppRows(domain: string): DomainAppRow[] {
    const range = TRAFFIC_RANGES[this.rangeIndex] ?? 'today';
    const now = Date.now();
    const selected = this.usage.report(range, now).domains.find((item: TrafficNamedUsage): boolean => item.name === domain);
    const apps = this.usage.domainApps(domain, range, now);
    const chinese = i18n.System.getSystemLanguage().startsWith('zh');
    const labels = peekAccessAppLabels();
    const rows = apps.map((app: TrafficAppUsage): DomainAppRow => {
      const known = findAccessCatalogEntry(app.bundle);
      const fallback = known === undefined ? app.bundle : (chinese ? known.nameZh : known.nameEn);
      return { bundle: app.bundle, label: labels?.get(app.bundle) ?? fallback, bytes: app.upload + app.download };
    });
    const knownBytes = rows.reduce((total: number, row: DomainAppRow): number => total + row.bytes, 0);
    const unknownBytes = Math.max(0, (selected?.upload ?? 0) + (selected?.download ?? 0) - knownBytes);
    if (unknownBytes > 0 || rows.length === 0) {
      rows.push({ bundle: '', label: $r('app.string.traffic_domain_app_unknown'), bytes: unknownBytes });
    }
    return rows;
  }

  @Computed
  get domainAppPermissionNotice(): ResourceStr | undefined {
    if (this.actionApps.length !== 1 || this.actionApps[0].bundle !== '' || this.trafficAppPermission === true) {
      return undefined;
    }
    return this.trafficAppPermission === false ? $r('app.string.traffic_domain_app_permission_denied') : '—';
  }

  @Builder
  private DomainDetailRow(label: ResourceStr, value: ResourceStr) {
    Row({ space: 12 }) {
      Text(label)
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(14)
        .fontColor($r('sys.color.font_secondary'))
      Text(value)
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(15)
        .fontColor($r('sys.color.font_primary'))
        .textAlign(TextAlign.End)
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
    }
    .width('100%')
    .constraintSize({ minHeight: 48 })
    .padding({ left: 16, right: 16, top: 10, bottom: 10 })
  }

  @Builder
  private DomainDetails() {
    SettingsSection() {
      this.DomainDetailRow($r('app.string.traffic_domain_owner'),
        this.actionOwner.service ?? $r('app.string.traffic_domain_owner_unknown'))
      if (this.actionOwner.cdn !== undefined) {
        Divider().margin({ left: 16, right: 16 }).color(this.appStyle.palette.divider)
        this.DomainDetailRow($r('app.string.traffic_domain_cdn'), this.actionOwner.cdn)
      }
    }
  }

  @Builder
  private DomainApps() {
    SettingsSection({ heading: $r('app.string.traffic_domain_apps') }) {
      ForEach(this.actionApps, (row: DomainAppRow, index: number): void => {
        if (index > 0) {
          Divider().margin({ left: 16, right: 16 }).color(this.appStyle.palette.divider)
        }
        Row({ space: 12 }) {
          Text(this.domainAppPermissionNotice ?? row.label)
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(15)
            .fontColor($r('sys.color.font_primary'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          if (this.domainAppPermissionNotice === undefined && row.bytes > 0) {
            Text(formatBytes(row.bytes))
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(14)
              .fontColor($r('sys.color.font_secondary'))
              .fontFeature('"tnum" on')
          }
        }
        .width('100%')
        .constraintSize({ minHeight: 48 })
        .padding({ left: 16, right: 16, top: 10, bottom: 10 })
      }, (row: DomainAppRow): string => row.bundle)
    }
  }

  @Builder
  private PageTitle() {
    DestinationTitle({ titleText: $r('app.string.tools_traffic_stats') })
  }

  @Builder
  private DomainSheetDetails() {
    if (this.showDomainDetails) {
      Column({ space: 12 }) {
        this.DomainDetails()
        this.DomainApps()
      }
      .width('100%')
    }
  }

  @Builder
  private ActionSheetContent() {
    if (this.actionDomain !== '') {
      Scroll() {
        ObjectActionSheet({
          header: this.domainActionHeader(),
          actions: this.domainActionItems(),
          details: (): void => { this.DomainSheetDetails(); },
          onAction: (key: string): void => { this.handleDomainAction(key); }
        })
      }
      .scrollBar(BarState.Off)
    }
  }

  @Builder
  private SummaryCard() {
    Column({ space: 18 }) {
      Row({ space: 12 }) {
        Column({ space: 4 }) {
          Text($r('app.string.diagnostics_download'))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(13)
            .fontColor($r('sys.color.font_secondary'))
          Text(formatBytes(this.activeReport.download))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(26)
            .fontWeight(600)
            .fontColor($r('sys.color.font_primary'))
            .fontFeature('"tnum" on')
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Column({ space: 4 }) {
          Text($r('app.string.diagnostics_upload'))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(13)
            .fontColor($r('sys.color.font_secondary'))
          Text(formatBytes(this.activeReport.upload))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(26)
            .fontWeight(600)
            .fontColor($r('sys.color.font_primary'))
            .fontFeature('"tnum" on')
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')

      // 交互式柱状图：点选任意柱条查看对应时段的下载/上传细分。
      Column({ space: 10 }) {
        Row({ space: 8 }) {
          Repeat<TrafficBarPoint>(this.activeReport.bars).each((ri: RepeatItem<TrafficBarPoint>): void => {
            Column({ space: 8 }) {
              Stack({ alignContent: Alignment.Bottom }) {
                Row()
                  .width('100%')
                  .constraintSize({ maxWidth: 32 })
                  .height(this.barHeightForTotal(this.barTotalByKey(ri.item.key, ri.item), this.maxBarTotal))
                  .borderRadius(8)
                  .backgroundColor(this.activeBarIdx === ri.index ?
                    this.appStyle.palette.brand : this.appStyle.palette.surfaceBlock)
                  .animation(this.reduceMotion ? { duration: 0 } : { duration: 180, curve: Curve.EaseOut })
              }
              .width('100%')
              .height(BAR_MAX_HEIGHT)
              Text(ri.item.label)
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(12)
                .fontWeight(this.activeBarIdx === ri.index ? FontWeight.Medium : FontWeight.Normal)
                .fontColor(this.activeBarIdx === ri.index ?
                  $r('sys.color.font_primary') : $r('sys.color.font_tertiary'))
                .fontFeature('"tnum" on')
                .maxLines(1)
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Center)
            .transition(this.reduceMotion ? TransitionEffect.IDENTITY :
              TransitionEffect.OPACITY.combine(TransitionEffect.scale({ x: 0.92, y: 0.92 }))
                .animation({ duration: 220, curve: Curve.EaseOut }))
            .onClick((): void => {
              if (this.reduceMotion) {
                this.selectedBar = ri.index;
              } else {
                this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut }, (): void => {
                  this.selectedBar = ri.index;
                });
              }
            })
          }).key((bar: TrafficBarPoint): string => bar.key)
        }
        .width('100%')
        .alignItems(VerticalAlign.Bottom)

        if (this.activeBar !== undefined) {
          Row({ space: 8 }) {
            Text(this.activeBar?.label ?? '')
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(12)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_secondary'))
            Text(`↓ ${formatBytes(this.activeBar?.download ?? 0)}`)
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(12)
              .fontColor(this.appStyle.palette.brand)
              .fontFeature('"tnum" on')
            Text(`↑ ${formatBytes(this.activeBar?.upload ?? 0)}`)
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(12)
              .fontColor($r('app.color.upload'))
              .fontFeature('"tnum" on')
          }
          .width('100%')
        }
      }
      .width('100%')
    }
    .width('100%')
    .padding(16)
    .backgroundColor(this.appStyle.palette.cardBackground)
    .borderRadius(16)
  }

  @Builder
  private OutboundSection() {
    Column({ space: 8 }) {
      Row() {
        Text($r('app.string.traffic_by_outbound'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(13)
          .fontWeight(600)
          .fontColor($r('sys.color.font_secondary'))
          .layoutWeight(1)
        Text($r('app.string.traffic_total_note', formatBytes(this.activeReport.total)))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(12)
          .fontColor($r('sys.color.font_tertiary'))
          .fontFeature('"tnum" on')
      }
      .width('100%')
      .padding({ left: 4, right: 4 })

      Column() {
        if (this.activeReport.outbounds.length === 0) {
          Text($r('app.string.traffic_breakdown_empty'))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(14)
            .fontColor($r('sys.color.font_tertiary'))
            .width('100%')
            .padding({ left: 16, right: 16, top: 18, bottom: 18 })
        } else {
          Repeat<TrafficNamedUsage>(this.activeReport.outbounds).each((ri: RepeatItem<TrafficNamedUsage>): void => {
            Column() {
              if (ri.index > 0) {
                Divider().color(this.appStyle.palette.divider).margin({ left: 66, right: 16 })
              }
              Row({ space: 12 }) {
                if (isDirectOutbound(ri.item.name)) {
                  LeafBadge({ glyph: 'swap', leafSize: 38, active: false })
                } else if (isRejectOutbound(ri.item.name)) {
                  Stack() {
                    SymbolIcon({ symbol: $r('sys.symbol.exclamationmark_circle'), iconSize: 18, iconColor: $r('app.color.status_error') })
                  }
                  .width(38)
                  .height(38)
                  .borderRadius(12)
                  .backgroundColor($r('app.color.error_soft'))
                } else {
                  LeafBadge({
                    code: outboundRegionCode(ri.item.name),
                    glyph: outboundRegionCode(ri.item.name) === '' ? 'proxies' : '',
                    leafSize: 38,
                    codeSize: 12,
                    active: true
                  })
                }

                Column({ space: 5 }) {
                  Row({ space: 6 }) {
                    Text(isDirectOutbound(ri.item.name) ? $r('app.string.records_exit_direct') :
                      (isRejectOutbound(ri.item.name) ? $r('app.string.records_exit_reject') :
                        outboundDisplayName(ri.item.name, outboundRegionCode(ri.item.name))))
                      .fontFamily(this.appStyle.fontFamily)
                      .fontSize(15)
                      .fontWeight(FontWeight.Medium)
                      .fontColor($r('sys.color.font_primary'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1)
                    if (!isDirectOutbound(ri.item.name) && !isRejectOutbound(ri.item.name) &&
                      outboundTagText(ri.item.name) !== '') {
                      Text(outboundTagText(ri.item.name))
                        .fontFamily(this.appStyle.fontFamily)
                        .fontSize(11)
                        .fontWeight(FontWeight.Medium)
                        .fontColor(this.appStyle.palette.brand)
                        .backgroundColor(this.appStyle.palette.brandSoft)
                        .borderRadius(6)
                        .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                        .maxLines(1)
                    }
                    Text(`${formatBytes(this.outboundBytesByName(ri.item.name, ri.item))} · ${this.outboundShareLabel(this.outboundBytesByName(ri.item.name, ri.item), this.outboundShareBase)}`)
                      .fontFamily(this.appStyle.fontFamily)
                      .fontSize(13)
                      .fontColor($r('sys.color.font_secondary'))
                      .fontFeature('"tnum" on')
                      .maxLines(1)
                  }
                  .width('100%')
                  .alignItems(VerticalAlign.Center)

                  Stack({ alignContent: Alignment.Start }) {
                    Row()
                      .width('100%')
                      .height(4)
                      .borderRadius(2)
                      .backgroundColor(this.appStyle.palette.surfaceBlock)
                    Row()
                      .width(this.outboundMeterPercent(this.outboundBytesByName(ri.item.name, ri.item), this.outboundShareBase))
                      .height(4)
                      .borderRadius(2)
                      .backgroundColor(isRejectOutbound(ri.item.name) ? $r('app.color.status_error') :
                        this.appStyle.palette.brand)
                      .animation(this.reduceMotion ? { duration: 0 } : { duration: 240, curve: Curve.EaseOut })
                  }
                  .width('100%')
                  .height(4)
                }
                .layoutWeight(1)
              }
              .width('100%')
              .padding({ left: 16, right: 16, top: 12, bottom: 12 })
              .alignItems(VerticalAlign.Center)
            }
            .width('100%')
          }).key((item: TrafficNamedUsage): string => item.name)
        }
      }
      .width('100%')
      .backgroundColor(this.appStyle.palette.cardBackground)
      .borderRadius(16)
      .clip(true)
    }
    .width('100%')
  }

  @Builder
  private DomainSection() {
    SettingsSection({ heading: $r('app.string.traffic_by_domain') }) {
      if (this.activeReport.domains.length === 0) {
        Text($r('app.string.traffic_breakdown_empty'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(14)
          .fontColor($r('sys.color.font_tertiary'))
          .width('100%')
          .padding({ left: 16, right: 16, top: 18, bottom: 18 })
      } else {
        Repeat<TrafficNamedUsage>(this.activeReport.domains).each((ri: RepeatItem<TrafficNamedUsage>): void => {
          Column() {
            if (ri.index > 0) {
              Divider().color(this.appStyle.palette.divider).margin({ left: 66, right: 16 })
            }
            Row({ space: 12 }) {
              Stack() {
                Text(ri.item.name.charAt(0).toUpperCase())
                  .fontFamily(this.appStyle.fontFamily)
                  .fontSize(14)
                  .fontWeight(600)
                  .fontColor(this.appStyle.palette.brand)
              }
              .width(38)
              .height(38)
              .borderRadius(10)
              .backgroundColor(this.appStyle.palette.brandSoft)

              Text(ri.item.name)
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.font_primary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)

              Text(formatBytes(this.domainBytesByName(ri.item.name, ri.item)))
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(14)
                .fontColor($r('sys.color.font_secondary'))
                .fontFeature('"tnum" on')
            }
            .width('100%')
            .constraintSize({ minHeight: 58 })
            .padding({ left: 16, right: 16, top: 10, bottom: 10 })
            .alignItems(VerticalAlign.Center)
            .onClick((): void => { this.openDomain(ri.item.name, true); })
            .gesture(LongPressGesture({ repeat: false }).onAction((): void => { this.openDomain(ri.item.name, false); }))
          }
          .width('100%')
        }).key((item: TrafficNamedUsage): string => item.name)
      }
    }
  }

  build() {
    ScrollDestination({
      heading: (): void => this.PageTitle(),
      pageShown: (): void => {
        this.shown = true;
        this.syncObserver();
        this.refreshTrafficAppPermission();
      },
      pageHidden: (): void => {
        this.shown = false;
        this.syncObserver();
      }
    }) {
      Scroll() {
        Column({ space: 20 }) {
          CapsuleSeg({
            options: RANGE_OPTIONS,
            selectedIndex: this.rangeIndex,
            reduceMotion: this.reduceMotion,
            onSelect: (index: number): void => {
              if (index === this.rangeIndex) {
                return;
              }
              const applyRange = (): void => {
                this.rangeIndex = index;
                this.selectedBar = -1;
                this.usage.setRange(TRAFFIC_RANGES[index] ?? 'today');
              };
              if (this.reduceMotion) {
                applyRange();
              } else {
                this.getUIContext().animateTo({ duration: 240, curve: Curve.EaseOut }, applyRange);
              }
            }
          })

          this.SummaryCard()
          this.OutboundSection()
          this.DomainSection()
        }
        .width('100%')
        .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 16, bottom: 28 })
      }
      .width('100%')
      .height('100%')
      .align(Alignment.Top)
      .clipContent(ContentClipMode.SAFE_AREA)
      .edgeEffect(EdgeEffect.Spring)
      .scrollBar(BarState.Off)
      .bindSheet($$this.actionShown, this.ActionSheetContent, {
        scrollSizeMode: ScrollSizeMode.CONTINUOUS,
        height: SheetSize.FIT_CONTENT,
        preferType: SheetType.BOTTOM,
        systemMaterial: this.appStyle.sheetMaterial(),
        showClose: false,
        onDisappear: (): void => {
          this.actionDomain = '';
          this.actionApps = [];
        }
      })
    }
  }
}
