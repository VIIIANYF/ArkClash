import { adaptiveSheet } from '../../components/WindowInsets';
import { common } from '@kit.AbilityKit';
import { accessibility } from '@kit.AccessibilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { Connection, connection } from '../../client/Connection';
import { ControllerSocket } from '../../shared/ControllerSocket';
import {
  getRuntimeProviders, parseRuntimeProvidersEvent, RuntimeProviderItem, RuntimeProvidersSnapshot,
  runtimeProviderError, runtimeProviderKey, updateRuntimeProvider
} from '../../client/RuntimeProviders';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { formatBytes, formatDate, formatDateTime, splitBytes } from '../../components/Format';
import { PAGE_GUTTER } from '../../components/Theme';
import { hostOf } from '../../shared/profiles/Download';
import { errorString } from '../../shared/profiles/Errors';
import { ProfileSummary } from '../../shared/profiles/Summary';
import { DETAIL_CARD_RADIUS, DetailAction, DetailChip, DetailInfoRow, DetailMeter, DetailStat,
  DetailTone } from './ProfileDetailParts';
import { describeError } from './ProfileErrors';
import { DetailProviderRow, ProfileProvidersCard } from './ProfileProvidersCard';
import { ProfileRuntimePreviewSheet } from './ProfileRuntimePreviewSheet';
import { ProfileItem, ProfileStore } from './Profiles';
import { SourceCodeViewer } from '../../components/SourceCodeViewer';
import { SymbolIcon } from '../../components/SymbolIcon';

const DAY_MS = 24 * 60 * 60 * 1000;
const EXPIRY_WARN_DAYS = 7;
const COPY_RESET_MS = 1600;
const METER_LAG_MS = 80;

@ComponentV2
export struct ProfileDetails {
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private conn: Connection = connection;
  @Param @Require store: ProfileStore;
  @Param @Require item: ProfileItem;
  @Event onEdit: () => void = (): void => {};
  @Local private previewShown: boolean = false;
  @Local details: ProfileSummary | undefined = undefined;
  @Local detailsLoading: boolean = true;
  @Local providerRows: DetailProviderRow[] = [];
  @Local providerRuleCount: number = 0;
  @Local providerProxyCount: number = 0;
  @Local providerHasUpdatable: boolean = false;
  @Local batchUpdating: boolean = false;
  @Local providerClock: number = Date.now();
  @Local sourceShown: boolean = false;
  @Local sourceText: string = '';
  @Local loadingSource: boolean = false;
  @Local meterShown: boolean = false;
  @Local reduceMotion: boolean = false;
  @Local copied: boolean = false;
  @Local copyTick: number = 0;
  @Local clock: number = Date.now();
  private visible: boolean = true;
  private copyTimer: number = -1;
  private providerSocket: ControllerSocket | undefined = undefined;
  private providerMap: Map<string, DetailProviderRow> = new Map<string, DetailProviderRow>();
  private providersBootId: string = '';
  private providersConfigRev: number = 0;
  private providersRev: number = -1;
  private providersFetchSeq: number = 0;
  private summarySeq: number = 0;
  private readonly numeric: NumericTextTransition =
    new NumericTextTransition({ flipDirection: FlipDirection.UP, enableBlur: false });
  private reductionListener: (enabled: boolean) => void = (enabled: boolean): void => {
    this.reduceMotion = enabled;
  };

  aboutToAppear(): void {
    this.visible = true;
    this.reduceMotion = accessibility.isAnimationReduceEnabledSync();
    this.meterShown = this.reduceMotion;
    accessibility.onAnimationReduceStateChange(this.reductionListener);
    // 命中内存缓存时首帧直接渲染，避免抽屉上滑途中骨架翻牌导致掉帧。
    const cached = this.store.cachedSummary(this.item.id);
    if (cached !== undefined) {
      this.details = cached;
      this.detailsLoading = false;
    } else {
      this.loadSummary();
    }
    this.syncProviders();
  }

  aboutToDisappear(): void {
    this.visible = false;
    accessibility.offAnimationReduceStateChange(this.reductionListener);
    this.stopProviders();
    if (this.copyTimer !== -1) {
      clearTimeout(this.copyTimer);
      this.copyTimer = -1;
    }
  }

  private filesDir(): string {
    return (this.getUIContext().getHostContext() as common.UIAbilityContext).filesDir;
  }

  private loadSummary(): void {
    const seq = ++this.summarySeq;
    const targetId = this.item.id;
    this.store.profileSummary(targetId).then((summary: ProfileSummary | undefined): void => {
      if (this.visible && seq === this.summarySeq && this.item.id === targetId) {
        this.details = summary;
        this.detailsLoading = false;
      }
    }).catch((error: Error): void => {
      if (this.visible && seq === this.summarySeq) {
        this.detailsLoading = false;
      }
      this.toastFailure(errorString(error));
    });
  }

  @Computed
  get isRunningProfile(): boolean {
    return this.conn.coreReady && !this.conn.busy && this.store.running === this.item.id && this.conn.bootId !== '';
  }

  @Monitor('item.id')
  onItemChanged(): void {
    if (!this.visible) { return; }
    const cached = this.store.cachedSummary(this.item.id);
    if (cached !== undefined) {
      this.details = cached;
      this.detailsLoading = false;
    } else {
      this.detailsLoading = true;
      this.loadSummary();
    }
    this.syncProviders();
  }

  @Monitor('conn.coreReady', 'conn.connected', 'conn.busy', 'conn.bootId', 'conn.configRevision', 'store.running')
  syncProviders(): void {
    if (!this.visible || !this.isRunningProfile) {
      this.stopProviders();
      return;
    }
    const bootId = this.conn.bootId;
    const configRev = this.conn.configRevision;
    const changed = this.providersBootId !== bootId || this.providersConfigRev !== configRev;
    if (changed) {
      this.providersBootId = bootId;
      this.providersConfigRev = configRev;
      this.providersRev = -1;
      this.providerMap = new Map<string, DetailProviderRow>();
      this.providerRows = [];
      this.providerRuleCount = 0;
      this.providerProxyCount = 0;
      this.providerHasUpdatable = false;
      this.batchUpdating = false;
    }
    if (this.providerSocket === undefined) {
      this.providerSocket = new ControllerSocket('/arkclash/providers/events', (text: string): void => {
        try {
          this.applyProvidersSnapshot(parseRuntimeProvidersEvent(text));
        } catch (_error) {
          // 忽略无法识别的事件帧，等下一次快照或手动刷新同步。
        }
      });
    }
    this.providerSocket.start(this.filesDir());
    if (changed || this.providersRev < 0) {
      const seq = ++this.providersFetchSeq;
      getRuntimeProviders(this.filesDir()).then((snapshot: RuntimeProvidersSnapshot): void => {
        if (this.visible && seq === this.providersFetchSeq) {
          this.applyProvidersSnapshot(snapshot);
        }
      }).catch((): void => {});
    }
  }

  private stopProviders(): void {
    this.providersFetchSeq++;
    if (this.providerSocket !== undefined) {
      this.providerSocket.stop();
      this.providerSocket = undefined;
    }
    this.providersBootId = '';
    this.providersConfigRev = 0;
    this.providersRev = -1;
    this.providerMap = new Map<string, DetailProviderRow>();
    this.providerRows = [];
    this.providerRuleCount = 0;
    this.providerProxyCount = 0;
    this.providerHasUpdatable = false;
    this.batchUpdating = false;
  }

  private applyProvidersSnapshot(snapshot: RuntimeProvidersSnapshot): void {
    if (!this.visible || !this.isRunningProfile) { return; }
    if (snapshot.bootId !== this.conn.bootId || snapshot.configRevision !== this.conn.configRevision) {
      return;
    }
    if (snapshot.profile !== this.item.id) {
      return;
    }
    if (snapshot.revision < this.providersRev) {
      return;
    }
    this.providersRev = snapshot.revision;
    // 复用既有行模型，只原地更新变动项；仅在集合列表结构变化时才替换数组。
    const nextMap = new Map<string, DetailProviderRow>();
    const nextRows: DetailProviderRow[] = [];
    let sameShape = snapshot.items.length === this.providerRows.length;
    let ruleCount = 0;
    let proxyCount = 0;
    let hasUpdatable = false;
    let anyTimestampChanged = false;
    for (let i = 0; i < snapshot.items.length; i++) {
      const item: RuntimeProviderItem = snapshot.items[i];
      if (item.kind === 'rule') {
        ruleCount++;
      } else {
        proxyCount++;
      }
      if (item.updatable) {
        hasUpdatable = true;
      }
      const key = runtimeProviderKey(item.kind, item.name);
      let row = this.providerMap.get(key);
      if (row !== undefined) {
        if (row.updateFrom(item)) {
          anyTimestampChanged = true;
        }
      } else {
        row = new DetailProviderRow(item);
        anyTimestampChanged = true;
        sameShape = false;
      }
      if (sameShape && this.providerRows[i]?.key !== key) {
        sameShape = false;
      }
      nextMap.set(key, row);
      nextRows.push(row);
    }
    this.providerMap = nextMap;
    this.providerRuleCount = ruleCount;
    this.providerProxyCount = proxyCount;
    this.providerHasUpdatable = hasUpdatable;
    if (!sameShape) {
      this.providerRows = nextRows;
    }
    if (anyTimestampChanged) {
      this.providerClock = Date.now();
    }
  }

  private providerErrorMessage(code: string): ResourceStr {
    switch (code) {
      case 'provider_unavailable': return $r('app.string.provider_err_unavailable');
      case 'provider_stale_config': return $r('app.string.provider_err_stale_config');
      case 'provider_not_found': return $r('app.string.provider_err_not_found');
      case 'provider_not_updatable': return $r('app.string.provider_err_not_updatable');
      case 'provider_not_replaceable': return $r('app.string.provider_err_not_replaceable');
      case 'provider_busy': return $r('app.string.provider_err_busy');
      case 'provider_invalid_content': return $r('app.string.provider_err_invalid_content');
      case 'provider_timeout': return $r('app.string.provider_err_timeout');
      case 'provider_io': return $r('app.string.provider_err_io');
      default: return $r('app.string.provider_err_update_failed');
    }
  }

  private async refreshProfile(): Promise<void> {
    if (!this.item.isSubscription || this.item.updating) { return; }
    const failure = await this.store.update(this.item.id);
    if (!this.visible) { return; }
    if (failure !== undefined) {
      this.toastFailure(failure);
      return;
    }
    this.clock = Date.now();
    this.loadSummary();
    this.toast($r('app.string.profile_updated_toast'));
  }

  private async refreshProvider(row: DetailProviderRow): Promise<void> {
    if (!row.updatable) { return; }
    if (!this.isRunningProfile || !this.conn.connected || this.conn.busy) {
      this.toast($r('app.string.provider_connect_to_refresh'));
      return;
    }
    if (row.localBusy || row.phase === 'updating' || this.batchUpdating) { return; }
    row.localBusy = true;
    try {
      const snapshot = await updateRuntimeProvider(this.filesDir(), this.conn.bootId,
        this.conn.configRevision, row.kind, row.name);
      this.applyProvidersSnapshot(snapshot);
      const updated = snapshot.items.find((candidate: RuntimeProviderItem): boolean =>
        candidate.kind === row.kind && candidate.name === row.name);
      if (updated !== undefined && updated.outcome === 'unchanged') {
        this.toast($r('app.string.provider_unchanged', row.name));
      } else {
        this.toast($r('app.string.provider_updated', row.name));
      }
    } catch (error) {
      this.toast(this.providerErrorMessage(runtimeProviderError(error as Object)));
    } finally {
      row.localBusy = false;
    }
  }

  private async refreshAllProviders(): Promise<void> {
    if (this.batchUpdating) { return; }
    if (!this.isRunningProfile || !this.conn.connected || this.conn.busy) {
      this.toast($r('app.string.provider_connect_to_refresh'));
      return;
    }
    const targets = this.providerRows.filter((row: DetailProviderRow): boolean => row.updatable);
    if (targets.length === 0) { return; }
    this.batchUpdating = true;
    const bootId = this.conn.bootId;
    const configRev = this.conn.configRevision;
    // 全部目标一齐进入刷新态，底层以 4 路并发拉取并在单项完成后各自落回最新时间。
    for (const row of targets) {
      row.localBusy = true;
      row.error = '';
    }
    let succeeded = 0;
    let failed = 0;
    let cursor = 0;
    const workerCount = Math.min(4, targets.length);
    const runWorker = async (): Promise<void> => {
      while (cursor < targets.length) {
        if (!this.visible || !this.isRunningProfile || !this.conn.connected ||
          this.conn.bootId !== bootId || this.conn.configRevision !== configRev) {
          return;
        }
        const row = targets[cursor++];
        try {
          const snapshot = await updateRuntimeProvider(this.filesDir(), bootId, configRev, row.kind, row.name);
          this.applyProvidersSnapshot(snapshot);
          succeeded++;
        } catch (_error) {
          failed++;
        } finally {
          row.localBusy = false;
        }
      }
    };
    try {
      const workers: Promise<void>[] = [];
      for (let i = 0; i < workerCount; i++) {
        workers.push(runWorker());
      }
      await Promise.all(workers);
      if (this.visible && (succeeded > 0 || failed > 0)) {
        this.toast($r('app.string.provider_batch_result', succeeded, failed));
      }
    } finally {
      for (const row of targets) {
        row.localBusy = false;
      }
      if (this.visible) {
        this.batchUpdating = false;
      }
    }
  }

  private toast(message: ResourceStr): void {
    if (this.visible) { this.getUIContext().getPromptAction().showToast({ message: message }); }
  }

  private toastFailure(failure: string): void { this.toast(describeError(failure)); }

  @Computed
  get titleText(): string { return this.item.name || hostOf(this.item.url) || this.item.id; }

  @Computed
  get typeGlyph(): Resource {
    if (this.item.isSubscription) { return $r('sys.symbol.cloud'); }
    return this.item.type === 'custom' ? $r('sys.symbol.square_and_pencil') : $r('sys.symbol.doc_text');
  }

  @Computed
  get sourceLabel(): ResourceStr {
    if (this.item.isSubscription) { return $r('app.string.profile_source_subscription'); }
    return this.item.type === 'custom' ? $r('app.string.dash_profile_custom_type') :
      $r('app.string.profile_source_local');
  }

  @Computed
  get upload(): number { return Math.max(0, this.item.state.usage?.upload ?? 0); }

  @Computed
  get download(): number { return Math.max(0, this.item.state.usage?.download ?? 0); }

  @Computed
  get used(): number { return this.upload + this.download; }

  @Computed
  get total(): number { return this.item.state.usage?.total ?? 0; }

  @Computed
  get hasUsage(): boolean { return this.item.isSubscription && this.total > 0; }

  @Computed
  get share(): number { return this.total > 0 ? Math.min(1, this.used / this.total) : 0; }

  @Computed
  get usedParts(): string[] { return splitBytes(this.used); }

  @Computed
  get shareText(): string {
    const percent = this.share * 100;
    if (this.used > 0 && percent < 0.1) { return '<0.1%'; }
    // 向下取整：没用完之前不显示 100%。
    return percent < 10 ? `${(Math.floor(percent * 10) / 10).toFixed(1)}%` : `${Math.floor(percent)}%`;
  }

  @Computed
  get meterTone(): DetailTone | 'warning' {
    if (this.share >= 1) { return 'error'; }
    return this.share >= 0.9 ? 'warning' : 'brand';
  }

  @Computed
  get expireMs(): number { return (this.item.state.usage?.expire ?? 0) * 1000; }

  @Computed
  get expired(): boolean { return this.expireMs > 0 && this.expireMs <= this.clock; }

  @Computed
  get daysLeft(): number { return Math.max(0, Math.floor((this.expireMs - this.clock) / DAY_MS)); }

  @Computed
  get intervalText(): ResourceStr {
    if (!this.item.autoUpdate) { return $r('app.string.profile_detail_off'); }
    const minutes = this.item.intervalMinutes;
    return minutes % 60 === 0 ? $r('app.string.profile_detail_every_hours', minutes / 60) :
      $r('app.string.profile_detail_every_minutes', minutes);
  }

  private toneColor(tone: DetailTone | 'warning'): ResourceColor {
    if (tone === 'error') { return $r('app.color.status_error'); }
    if (tone === 'warning') { return $r('app.color.warning'); }
    return tone === 'brand' ? this.appStyle.palette.brand : $r('sys.color.font_primary');
  }

  private expiryColor(): ResourceColor {
    if (this.expired) { return $r('app.color.status_error'); }
    return this.daysLeft <= EXPIRY_WARN_DAYS ? $r('app.color.warning') : $r('sys.color.font_primary');
  }

  private countText(count: number | undefined): string {
    return count === undefined ? '—' : `${count}`;
  }

  private async openSource(): Promise<void> {
    if (this.loadingSource) { return; }
    this.loadingSource = true;
    try {
      const text = await this.store.source(this.item.id);
      if (this.visible) { this.sourceText = text; this.sourceShown = true; }
    } catch (e) {
      this.toastFailure(errorString(e as Object));
    } finally {
      if (this.visible) { this.loadingSource = false; }
    }
  }

  private async copyLink(): Promise<void> {
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.item.url);
      await pasteboard.getSystemPasteboard().setData(data);
    } catch (e) {
      this.toastFailure('io');
      return;
    }
    if (!this.visible) { return; }
    this.toast($r('app.string.copied'));
    this.setCopied(true);
    if (this.copyTimer !== -1) { clearTimeout(this.copyTimer); }
    this.copyTimer = setTimeout((): void => {
      this.copyTimer = -1;
      if (this.visible) { this.setCopied(false); }
    }, COPY_RESET_MS);
  }

  private setCopied(copied: boolean): void {
    if (this.copied === copied) { return; }
    this.copied = copied;
    if (!this.reduceMotion) { this.copyTick++; }
  }

  @Builder
  RuntimePreview() {
    ProfileRuntimePreviewSheet({ profileId: this.item.id, profileName: this.item.name,
      onClose: (): void => { this.previewShown = false; } })
  }

  @Builder
  SourcePreview() {
    SourceCodeViewer({
      titleText: this.titleText,
      sourceText: this.sourceText,
      mode: 'yaml',
      showHeader: true,
      reduceMotion: this.reduceMotion,
      onClose: (): void => { this.sourceShown = false; }
    })
  }

  @Builder
  Separator(inset: number) {
    Row().height(0.5).width('100%').backgroundColor(this.appStyle.palette.divider).margin({ left: inset, right: 16 })
  }

  @Builder
  Hero() {
    Row({ space: 14 }) {
      Stack() {
        SymbolIcon({ symbol: this.typeGlyph, iconSize: 26, iconColor: this.appStyle.palette.brand })
      }
      .width(56)
      .height(56)
      .borderRadius(18)
      .backgroundColor(this.appStyle.palette.profileExpiryTonal)
      Column() {
        Text(this.titleText)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(20)
          .lineHeight(26)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
        // 会出现、消失的胶囊排在末尾，显隐时前面的胶囊不跟着跳。
        Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
          DetailChip({ shown: this.store.coreReady && this.store.running === this.item.id,
            label: $r('app.string.profile_running'), tone: 'brand', dot: true, motion: !this.reduceMotion })
          DetailChip({ shown: this.store.current === this.item.id, label: $r('app.string.profile_current'),
            icon: $r('sys.symbol.checkmark'), tone: 'brand', motion: !this.reduceMotion })
          DetailChip({ label: this.sourceLabel, motion: !this.reduceMotion })
          DetailChip({ shown: this.item.updating, label: $r('app.string.profile_detail_updating'), busy: true,
            motion: !this.reduceMotion })
        }
        .width('100%')
        .margin({ top: 2 })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .padding({ top: 4, bottom: 4 })
  }

  @Builder
  ErrorNote() {
    Row({ space: 12 }) {
      SymbolIcon({ symbol: $r('sys.symbol.exclamationmark_triangle'), iconSize: 20, iconColor: $r('app.color.status_error') })
      Text(describeError(this.item.state.error ?? 'network'))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(14)
        .lineHeight(20)
        .fontColor($r('app.color.status_error'))
        .layoutWeight(1)
    }
    .width('100%')
    .alignItems(VerticalAlign.Top)
    .padding(16)
    .borderRadius(20)
    .backgroundColor($r('app.color.profile_expiry_error_tonal'))
  }

  @Builder
  Usage() {
    Column() {
      Row() {
        Text($r('app.string.profile_detail_used'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(13)
          .lineHeight(18)
          .fontWeight(500)
          .fontColor($r('sys.color.font_secondary'))
          .layoutWeight(1)
        Text(this.shareText)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(13)
          .lineHeight(18)
          .fontWeight(600)
          .fontFeature('"tnum" on')
          .fontColor(this.toneColor(this.meterTone))
          .contentTransition(this.reduceMotion ? undefined : this.numeric)
      }
      .width('100%')
      Flex({ alignItems: ItemAlign.Baseline }) {
        Text(this.usedParts[0])
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(34)
          .lineHeight(42)
          .fontWeight(700)
          .fontFeature('"tnum" on')
          .fontColor($r('sys.color.font_primary'))
          .contentTransition(this.reduceMotion ? undefined : this.numeric)
        Text(this.usedParts[1])
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(16)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .margin({ left: 4 })
        Text($r('app.string.profile_detail_total', formatBytes(this.total)))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(15)
          .fontFeature('"tnum" on')
          .fontColor($r('sys.color.font_secondary'))
          .margin({ left: 8 })
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .flexShrink(1)
      }
      .width('100%')
      .margin({ top: 4 })
      DetailMeter({ share: this.share, color: this.toneColor(this.meterTone), shown: this.meterShown,
        motion: !this.reduceMotion, delayMs: METER_LAG_MS })
        .margin({ top: 14 })
      Row({ space: 14 }) {
        Row({ space: 3 }) {
          SymbolIcon({ symbol: $r('sys.symbol.arrow_up'), iconSize: 12, iconColor: $r('sys.color.font_secondary') })
          Text(formatBytes(this.upload))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(12)
            .lineHeight(16)
            .fontFeature('"tnum" on')
            .fontColor($r('sys.color.font_secondary'))
        }
        .accessibilityGroup(true)
        .accessibilityText($r('app.string.profile_detail_upload', formatBytes(this.upload)))
        Row({ space: 3 }) {
          SymbolIcon({ symbol: $r('sys.symbol.arrow_down'), iconSize: 12, iconColor: $r('sys.color.font_secondary') })
          Text(formatBytes(this.download))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(12)
            .lineHeight(16)
            .fontFeature('"tnum" on')
            .fontColor($r('sys.color.font_secondary'))
        }
        .accessibilityGroup(true)
        .accessibilityText($r('app.string.profile_detail_download', formatBytes(this.download)))
        Blank()
        Text($r('app.string.profile_detail_remaining', formatBytes(Math.max(0, this.total - this.used))))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(12)
          .lineHeight(16)
          .fontFeature('"tnum" on')
          .fontColor($r('sys.color.font_secondary'))
          .maxLines(1)
      }
      .width('100%')
      .margin({ top: 12 })
    }
    .width('100%')
    .padding({ left: 20, right: 20, top: 18, bottom: 18 })
    .borderRadius(DETAIL_CARD_RADIUS)
    .backgroundColor(this.appStyle.palette.cardBackground)
  }

  @Builder
  Stats() {
    Row({ space: 10 }) {
      DetailStat({ figure: this.countText(this.details?.proxies), label: $r('app.string.profile_detail_nodes'),
        loading: this.detailsLoading, motion: !this.reduceMotion })
        .layoutWeight(1)
      DetailStat({ figure: this.countText(this.details?.groups.length), label: $r('app.string.card_group'),
        loading: this.detailsLoading, motion: !this.reduceMotion })
        .layoutWeight(1)
      if (this.expireMs > 0) {
        DetailStat({
          figure: this.expired ? $r('app.string.profile_detail_expired') : `${this.daysLeft}`,
          unit: this.expired ? '' : $r('app.string.profile_detail_days_unit'),
          label: this.expired ? formatDate(this.expireMs) : $r('app.string.profile_detail_days_left'),
          tone: this.expiryColor(), motion: !this.reduceMotion
        })
          .layoutWeight(1)
      }
    }
    .width('100%')
  }

  private hasProvidersSection(): boolean {
    if (this.isRunningProfile) {
      return this.providerRows.length > 0;
    }
    return (this.details?.ruleProviders ?? 0) > 0 || (this.details?.proxyProviders ?? 0) > 0;
  }

  @Builder
  LinkRow() {
    Row({ space: 12 }) {
      SymbolIcon({ symbol: $r('sys.symbol.link'), iconSize: 20, iconColor: $r('sys.color.font_secondary') })
      Text($r('app.string.profile_detail_link'))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(15)
        .lineHeight(20)
        .fontColor($r('sys.color.font_primary'))
        .maxLines(1)
      // 只露出主机名：完整订阅地址带鉴权参数，截图分享时容易泄露，点按整行复制完整地址。
      Text(hostOf(this.item.url) || '—')
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(13)
        .lineHeight(18)
        .fontColor($r('sys.color.font_secondary'))
        .textAlign(TextAlign.End)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
      SymbolIcon({ symbol: this.copied ? $r('sys.symbol.checkmark') : $r('sys.symbol.rectangle_on_rectangle'), iconSize: 18, iconColor: this.copied ? this.appStyle.palette.brand : $r('sys.color.font_secondary') })
    }
    .width('100%')
    .height(52)
    .padding({ left: 16, right: 16 })
    .stateStyles({
      pressed: { .backgroundColor($r('sys.color.interactive_pressed')) },
      normal: { .backgroundColor(Color.Transparent) }
    })
    .accessibilityGroup(true)
    .accessibilityDescription($r('app.string.action_copy_link'))
    .onClick((): void => { this.copyLink(); })
  }

  @Builder
  Info() {
    Column() {
      if (this.item.isSubscription) {
        this.LinkRow()
        this.Separator(48)
      }
      if (this.expireMs > 0) {
        DetailInfoRow({ icon: $r('sys.symbol.calendar'), label: $r('app.string.profile_detail_expire_at'),
          value: formatDate(this.expireMs),
          tone: this.expired ? $r('app.color.status_error') : $r('sys.color.font_secondary') })
        this.Separator(48)
      }
      DetailInfoRow({ icon: $r('sys.symbol.clock'), label: $r('app.string.profile_detail_updated_at'),
        value: this.item.state.updatedAt > 0 ? formatDateTime(this.item.state.updatedAt) : '—' })
      if (this.item.isSubscription) {
        this.Separator(48)
        DetailInfoRow({ icon: $r('sys.symbol.arrow_2_circlepath'), label: $r('app.string.field_auto_update'),
          value: this.intervalText })
      }
      if (this.details?.rules !== undefined) {
        this.Separator(48)
        DetailInfoRow({ icon: $r('sys.symbol.list_bullet'), label: $r('app.string.dash_rules'),
          value: $r('app.string.tools_count_rules', this.details.rules) })
      }
    }
    .width('100%')
    .borderRadius(DETAIL_CARD_RADIUS)
    .backgroundColor(this.appStyle.palette.cardBackground)
    .clip(true)
  }

  @Builder
  Actions() {
    Column() {
      if (this.item.isSubscription) {
        DetailAction({ icon: $r('sys.symbol.arrow_clockwise'), label: $r('app.string.action_update'),
          busy: this.item.updating, onTap: (): void => { this.refreshProfile(); } })
        this.Separator(48)
      }
      DetailAction({ icon: $r('sys.symbol.doc_plaintext'), label: $r('app.string.profile_source_preview'),
        busy: this.loadingSource, onTap: (): void => { this.openSource(); } })
      this.Separator(48)
      DetailAction({ icon: $r('sys.symbol.layer'), label: $r('app.string.profile_runtime_preview'),
        onTap: (): void => { this.previewShown = true; } })
      this.Separator(48)
      DetailAction({ icon: $r('sys.symbol.pencil_line'), label: $r('app.string.action_edit'),
        onTap: (): void => this.onEdit() })
    }
    .width('100%')
    .borderRadius(DETAIL_CARD_RADIUS)
    .backgroundColor(this.appStyle.palette.cardBackground)
    .clip(true)
    .bindSheet($$this.previewShown, this.RuntimePreview(), adaptiveSheet({
      scrollSizeMode: ScrollSizeMode.CONTINUOUS,
      height: SheetSize.LARGE, systemMaterial: this.appStyle.sheetMaterial(), showClose: false,
      keyboardAvoidMode: SheetKeyboardAvoidMode.TRANSLATE_AND_RESIZE
    }))
  }

  build() {
    Scroll() {
      Column({ space: 12 }) {
        this.Hero()
        if (this.item.state.error !== undefined) {
          this.ErrorNote()
        }
        if (this.hasUsage) {
          this.Usage()
        }
        this.Stats()
        this.Info()
        this.Actions()
        if (this.hasProvidersSection()) {
          ProfileProvidersCard({
            staticRuleProviders: this.details?.ruleProviders ?? 0,
            staticProxyProviders: this.details?.proxyProviders ?? 0,
            isRunningProfile: this.isRunningProfile,
            connected: this.conn.connected && !this.conn.busy,
            rows: this.providerRows,
            ruleCount: this.providerRuleCount,
            proxyCount: this.providerProxyCount,
            hasUpdatable: this.providerHasUpdatable,
            batchUpdating: this.batchUpdating,
            now: this.providerClock,
            reduceMotion: this.reduceMotion,
            onRefreshOne: (row: DetailProviderRow): void => { this.refreshProvider(row); },
            onRefreshAll: (): void => { this.refreshAllProviders(); }
          })
        }
      }
      .width('100%')
      .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 4, bottom: 32 })
    }
    .height('100%')
    .width('100%')
    .align(Alignment.TopStart)
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
    .onAppear((): void => { this.meterShown = true; })
    .bindSheet($$this.sourceShown, this.SourcePreview(), adaptiveSheet({
      scrollSizeMode: ScrollSizeMode.CONTINUOUS,
      height: SheetSize.LARGE,
      systemMaterial: this.appStyle.sheetMaterial(),
      showClose: false,
      keyboardAvoidMode: SheetKeyboardAvoidMode.TRANSLATE_AND_RESIZE,
      onDisappear: (): void => { this.sourceText = ''; }
    }))
  }
}
