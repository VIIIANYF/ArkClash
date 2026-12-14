import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { pasteboard } from '@kit.BasicServicesKit';
import { Connection, connection } from '../../client/Connection';
import { GeneralSettingsState, generalSettingsState } from '../../client/GeneralSettings';
import {
  diagnosticHeader, DiagnosticState, exportDiagnostics, fetchDiagnosticLogSnapshot, LogRecord, redactLogRecord
} from '../../client/Logs';
import { ObjectActionSheet, SheetActionItem, SheetObjectHeader } from '../../components/ActionSheet';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { CapsuleSeg, CapsuleSegOption } from '../../components/CapsuleSeg';
import { DestinationTitle } from '../../components/DestinationTitle';
import { formatBytes, formatUpdatedAgo } from '../../components/Format';
import { ExpandChevron, InlineExpand } from '../../components/InlineExpand';
import { Tag } from '../../components/Labels';
import { uiResourceText } from '../../components/ResourceText';
import { ScrollDestination } from '../../components/ScrollDestination';
import { CARD_RADIUS, PAGE_GUTTER } from '../../components/Theme';
import { sheetKeyboardBottom, WindowInsets, windowInsets } from '../../components/WindowInsets';
import {
  CoreCrashReport, flushEventLog, readCoreCrashes, readEventLog, redactAppEvent,
  redactDiagnosticLines, sanitizeDiagnosticText
} from '../../shared/EventLog';
import {
  compactGeneralCoreOverrides, DEFAULT_CONTROLLER_ADDRESS, GeneralCoreOverrides, GeneralGeodataLoader, GeneralSettings
} from '../../shared/GeneralSettings';
import {
  GEO_DEFAULT_URLS, GEO_RESOURCE_IDS, GeoResourceId, GeoResourceStatus, validateGeoUrl
} from '../../shared/GeoResources';
import { geoErrorText } from './GeoResourceEditor';
import { GeoResourceItem, resourcesStore, ResourcesStore } from './Resources';
import { ResourcesScope } from './ResourcesPage';
import { runtimeProvidersStore, RuntimeProvidersStore } from './RuntimeProvidersStore';
import { AppIcon } from '../../components/AppIcon';
import { SymbolIcon } from '../../components/SymbolIcon';

const LOG_LEVEL_KEYS: string[] = ['error', 'warning', 'info', 'debug'];
const LOG_LEVEL_OPTIONS: CapsuleSegOption[] = [
  { key: 'error', label: $r('app.string.general_log_error') },
  { key: 'warning', label: $r('app.string.general_log_warning') },
  { key: 'info', label: $r('app.string.general_log_info') },
  { key: 'debug', label: $r('app.string.general_log_debug') }
];

const LOADER_KEYS: GeneralGeodataLoader[] = ['standard', 'memconservative'];
const LOADER_OPTIONS: CapsuleSegOption[] = [
  { key: 'standard', label: $r('app.string.general_core_geodata_standard') },
  { key: 'memconservative', label: $r('app.string.general_core_geodata_memconservative') }
];
const GEO_INTERVAL_PRESETS: number[] = [12, 24, 72, 168];
const KERNEL_RESOURCES_OWNER = 'kernel_resources';

function randomControllerSecret(): string {
  return util.generateRandomUUID(true).replace(/-/g, '').slice(0, 16);
}

function cloneGeneralForKernel(source: GeneralSettings): GeneralSettings {
  let overrides: GeneralCoreOverrides | undefined = undefined;
  if (source.coreOverrides !== undefined) {
    overrides = {};
    if (source.coreOverrides.testUrl !== undefined) { overrides.testUrl = source.coreOverrides.testUrl; }
    if (source.coreOverrides.unifiedDelay !== undefined) { overrides.unifiedDelay = source.coreOverrides.unifiedDelay; }
    if (source.coreOverrides.tcpConcurrent !== undefined) { overrides.tcpConcurrent = source.coreOverrides.tcpConcurrent; }
    if (source.coreOverrides.ipv6 !== undefined) { overrides.ipv6 = source.coreOverrides.ipv6; }
    if (source.coreOverrides.geodataLoader !== undefined) { overrides.geodataLoader = source.coreOverrides.geodataLoader; }
  }
  return {
    revision: source.revision,
    ports: source.ports,
    authentication: source.authentication,
    controllerSecret: source.controllerSecret,
    controllerFromProfile: source.controllerFromProfile,
    userAgent: source.userAgent,
    userAgents: source.userAgents !== undefined ? source.userAgents.slice() : undefined,
    appendSystemDns: source.appendSystemDns,
    hosts: source.hosts,
    delayTimeout: source.delayTimeout,
    closeConnections: source.closeConnections,
    logLevel: source.logLevel,
    captureLogs: source.captureLogs,
    redactLogs: source.redactLogs,
    coreOverrides: overrides
  };
}

// 内核与资源整合页：统一呈现内核参数、外部控制器、Geo 数据展开管理、集合摘要与诊断导出/运行事件入口。
@ComponentV2
export struct KernelResourcesPage {
  @Param foreground: boolean = true;
  @Param reduceMotion: boolean = false;
  @Event onOpenResources: (scope: ResourcesScope) => void = (_scope: ResourcesScope): void => {};
  @Event onOpenEvents: () => void = () => {};
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private insets: WindowInsets = windowInsets();
  @Local private conn: Connection = connection;
  @Local private general: GeneralSettingsState = generalSettingsState;
  @Local private store: ResourcesStore = resourcesStore;
  @Local private providers: RuntimeProvidersStore = runtimeProvidersStore;
  @Local private saving: boolean = false;
  @Local private geoOpen: boolean = false;
  @Local private geoBusy: boolean = false;
  @Local private exporting: boolean = false;
  @Local private secretSheetOpen: boolean = false;
  @Local private secretDraft: string = '';
  @Local private geoIntervalSheetOpen: boolean = false;
  @Local private geoIntervalDraft: string = '';
  @Local private geoIntervalError: string = '';
  @Local private geoItemTarget: GeoResourceId = 'mmdb';
  @Local private geoUrlDraft: string = '';
  @Local private geoUrlRevision: string = '';
  @Local private geoUrlError: string = '';
  @Local private geoItemBusy: boolean = false;
  @Local private diagSheetOpen: boolean = false;
  private geoItemDialogId: number = -1;
  private shown: boolean = false;
  private active: boolean = false;
  private consumedGeoNotice: number = resourcesStore.noticeSerial;

  @Computed
  get geoUpdating(): boolean {
    return this.geoBusy || this.store.items.some((item: GeoResourceItem): boolean => item.phase !== 'idle');
  }

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private toast(message: ResourceStr): void {
    if (this.shown && this.foreground) {
      this.getUIContext().getPromptAction().showToast({ message: message });
    }
  }

  aboutToDisappear(): void {
    this.shown = false;
    this.closeGeoItemDialog();
    this.syncLifecycle();
  }

  @Monitor('foreground', 'conn.state', 'conn.forward', 'conn.bootId', 'conn.coreReady', 'conn.vpnCreated',
    'conn.tunAttached', 'conn.configRevision')
  syncLifecycle(): void {
    const coreOnline = this.conn.coreReady && !this.conn.busy;
    this.store.setConnection(coreOnline, this.conn.bootId);
    this.providers.setConnection(coreOnline, this.conn.connected && !this.conn.busy,
      this.conn.bootId, this.conn.configRevision);
    const visible = this.shown && this.foreground;
    this.store.setVisible(visible, KERNEL_RESOURCES_OWNER);
    this.providers.setVisible(visible, KERNEL_RESOURCES_OWNER);
    if (visible === this.active) {
      return;
    }
    this.active = visible;
    if (visible) {
      const ctx = this.context();
      this.general.load(ctx).catch((): void => {});
      this.store.load(ctx).catch((): void => {});
      this.providers.load(ctx);
    } else {
      this.store.clearNotice();
    }
  }

  @Monitor('store.noticeSerial')
  consumeGeoNotice(): void {
    if (this.consumedGeoNotice === this.store.noticeSerial) { return; }
    this.consumedGeoNotice = this.store.noticeSerial;
    const notice = this.store.notice;
    this.store.clearNotice();
    if (!this.active || notice === undefined) { return; }
    if (notice.kind === 'error') {
      this.toast(geoErrorText(notice.error));
    } else if (notice.kind === 'single') {
      const item = notice.items[0];
      if (item === undefined) { return; }
      if (item.outcome === 'updated') { this.toast($r('app.string.geo_updated', item.id.toUpperCase())); }
      else if (item.outcome === 'unchanged') { this.toast($r('app.string.geo_unchanged', item.id.toUpperCase())); }
      else { this.toast(geoErrorText(item.outcome === 'canceled' ? 'geo_canceled' : item.error)); }
    } else if (notice.kind === 'batch') {
      const failed = notice.items.filter((item: GeoResourceStatus): boolean =>
        item.outcome === 'failed' || item.outcome === 'canceled');
      this.toast($r('app.string.geo_batch_result', notice.items.length - failed.length, failed.length));
    }
  }

  private logLevelIndex(): number {
    const idx = LOG_LEVEL_KEYS.indexOf(this.general.saved.logLevel);
    return idx >= 0 ? idx : 0;
  }

  private loaderIndex(): number {
    return this.general.saved.coreOverrides?.geodataLoader === 'memconservative' ? 1 : 0;
  }

  private controllerEnabled(): boolean {
    return this.general.saved.controllerSecret !== '';
  }

  private latestGeoUpdated(): ResourceStr {
    let latest = 0;
    for (const item of this.store.items) {
      if (item.managed !== false && item.modifiedAt > latest) {
        latest = item.modifiedAt;
      }
    }
    return latest > 0 ? formatUpdatedAgo(latest, this.store.now) : $r('app.string.kernel_geo_builtin');
  }

  private geoItemLabel(id: string): string {
    switch (id) {
      case 'geoip': return 'GeoIP';
      case 'geosite': return 'GeoSite';
      case 'mmdb': return 'MMDB';
      case 'asn': return 'ASN';
      default: return id.toUpperCase();
    }
  }

  private geoItemSummary(item: GeoResourceItem): string {
    if (item.error !== '') {
      return uiResourceText(this.getUIContext(), geoErrorText(item.error));
    }
    const sizeText = item.size > 0 ? formatBytes(item.size) : '';
    const agoText = item.exists && item.managed === false ?
      uiResourceText(this.getUIContext(), $r('app.string.kernel_geo_builtin')) :
      (item.modifiedAt > 0 ? uiResourceText(this.getUIContext(), formatUpdatedAgo(item.modifiedAt, this.store.now)) : '');
    if (agoText !== '' && sizeText !== '') {
      return `${agoText} · ${sizeText}`;
    }
    return sizeText || agoText || '—';
  }

  private async saveGeneral(update: (draft: GeneralSettings) => void): Promise<boolean> {
    if (this.saving) {
      return false;
    }
    this.saving = true;
    try {
      const draft = cloneGeneralForKernel(this.general.saved);
      update(draft);
      draft.coreOverrides = compactGeneralCoreOverrides(draft.coreOverrides);
      await this.general.save(this.context(), draft);
      return true;
    } catch (_error) {
      this.toast($r('app.string.network_save_failed'));
      return false;
    } finally {
      this.saving = false;
    }
  }

  private selectLogLevel(index: number): void {
    const level = LOG_LEVEL_KEYS[index] ?? 'error';
    if (level === this.general.saved.logLevel) {
      return;
    }
    this.saveGeneral((draft: GeneralSettings): void => {
      draft.logLevel = level;
    });
  }

  private async toggleCaptureLogs(isOn: boolean): Promise<void> {
    if (isOn === this.general.saved.captureLogs) {
      return;
    }
    const ok = await this.saveGeneral((draft: GeneralSettings): void => {
      draft.captureLogs = isOn;
    });
    if (ok) {
      this.toast(isOn ? $r('app.string.kernel_log_started') : $r('app.string.kernel_log_stopped'));
    }
  }

  private controllerFromProfile(): boolean {
    return this.general.saved.controllerFromProfile === true;
  }

  // 内核在线时用运行快照里的实际地址；离线且从配置读取时还不知道配置写了什么，返回空串。
  private controllerAddress(): string {
    if (this.conn.coreReady && this.conn.panelAddress !== '') {
      return this.conn.panelAddress;
    }
    return this.controllerFromProfile() ? '' : DEFAULT_CONTROLLER_ADDRESS;
  }

  private controllerUnavailable(): boolean {
    return this.conn.coreReady && this.conn.panelAddress !== '' && !this.conn.panelOpen;
  }

  private controllerSecretFromProfile(): boolean {
    return this.conn.coreReady && this.conn.panelSecretFromProfile;
  }

  private toggleControllerFromProfile(isOn: boolean): void {
    if (isOn === this.controllerFromProfile()) {
      return;
    }
    this.saveGeneral((draft: GeneralSettings): void => {
      draft.controllerFromProfile = isOn;
    });
  }

  private toggleController(isOn: boolean): void {
    if (isOn === this.controllerEnabled()) {
      return;
    }
    this.saveGeneral((draft: GeneralSettings): void => {
      draft.controllerSecret = isOn ? randomControllerSecret() : '';
    });
  }

  private selectLoader(index: number): void {
    const loader = LOADER_KEYS[index] ?? 'standard';
    this.saveGeneral((draft: GeneralSettings): void => {
      const overrides: GeneralCoreOverrides = draft.coreOverrides ?? {};
      overrides.geodataLoader = loader;
      draft.coreOverrides = overrides;
    });
  }

  private async copyControllerAddress(): Promise<void> {
    const address = this.controllerAddress();
    if (address === '') {
      return;
    }
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, address);
      await pasteboard.getSystemPasteboard().setData(data);
      this.toast($r('app.string.lan_sharing_copied'));
    } catch (_error) {
      this.toast($r('app.string.dash_copy_failed'));
    }
  }

  private openSecretSheet(): void {
    if (this.controllerSecretFromProfile()) {
      this.toast($r('app.string.kernel_controller_secret_in_profile'));
      return;
    }
    this.secretDraft = this.general.saved.controllerSecret;
    this.secretSheetOpen = true;
  }

  private async saveSecret(): Promise<void> {
    const clean = this.secretDraft.trim();
    if (clean === '' || clean.includes(' ')) {
      return;
    }
    const ok = await this.saveGeneral((draft: GeneralSettings): void => {
      draft.controllerSecret = clean;
    });
    if (ok) {
      this.secretSheetOpen = false;
      this.toast($r('app.string.lan_sharing_saved'));
    }
  }

  private async toggleGeoAuto(isOn: boolean): Promise<void> {
    if (!this.store.loaded || this.store.saving) {
      return;
    }
    try {
      await this.store.saveAutoUpdate(isOn);
    } catch (error) {
      this.toast(geoErrorText((error as Error).message));
    }
  }

  private geoIntervalPresetLabel(hours: number): ResourceStr {
    return hours > 24 && hours % 24 === 0 ?
      $r('app.string.geo_interval_preset_days', hours / 24) :
      $r('app.string.geo_interval_value', hours);
  }

  private geoIntervalValueText(hours: number): ResourceStr {
    return hours > 24 && hours % 24 === 0 ?
      $r('app.string.provider_interval_days', hours / 24) :
      $r('app.string.profile_detail_every_hours', hours);
  }

  private parseGeoInterval(text: string): number {
    const trimmed = text.trim();
    if (!new RegExp('^[0-9]+$').test(trimmed)) {
      return -1;
    }
    const hours = Number(trimmed);
    return Number.isInteger(hours) && hours >= 1 && hours <= 8760 ? hours : -1;
  }

  private openGeoIntervalSheet(): void {
    this.geoIntervalDraft = `${this.store.settings.intervalHours}`;
    this.geoIntervalError = '';
    this.geoIntervalSheetOpen = true;
  }

  private async saveGeoInterval(): Promise<void> {
    if (!this.store.loaded || this.store.saving) {
      return;
    }
    const hours = this.parseGeoInterval(this.geoIntervalDraft);
    if (hours < 0) {
      this.geoIntervalError = 'geo_invalid_interval';
      return;
    }
    try {
      await this.store.saveInterval(hours);
      this.geoIntervalSheetOpen = false;
    } catch (error) {
      this.toast(geoErrorText((error as Error).message));
    }
  }

  private geoSourceUrl(id: GeoResourceId): string {
    switch (id) {
      case 'mmdb': return this.store.settings.urls.mmdb;
      case 'asn': return this.store.settings.urls.asn;
      case 'geoip': return this.store.settings.urls.geoip;
      case 'geosite': return this.store.settings.urls.geosite;
    }
  }

  private geoDefaultUrl(id: GeoResourceId): string {
    switch (id) {
      case 'mmdb': return GEO_DEFAULT_URLS.mmdb;
      case 'asn': return GEO_DEFAULT_URLS.asn;
      case 'geoip': return GEO_DEFAULT_URLS.geoip;
      case 'geosite': return GEO_DEFAULT_URLS.geosite;
    }
  }

  private geoItemById(id: GeoResourceId): GeoResourceItem | undefined {
    return this.store.items.find((item: GeoResourceItem): boolean => item.id === id);
  }

  private isGeoItemUpdating(id: GeoResourceId): boolean {
    const item = this.geoItemById(id);
    return item !== undefined && item.phase !== 'idle';
  }

  private closeGeoItemDialog(): void {
    const id = this.geoItemDialogId;
    if (id < 0) {
      return;
    }
    this.geoItemDialogId = -1;
    try {
      this.getUIContext().getPromptAction().closeCustomDialog(id);
    } catch (_error) {}
  }

  private openGeoItemDialog(id: GeoResourceId): void {
    this.closeGeoItemDialog();
    this.geoItemTarget = id;
    this.geoUrlDraft = this.geoSourceUrl(id);
    this.geoUrlRevision = this.store.settings.revision;
    this.geoUrlError = '';
    this.getUIContext().getPromptAction().openCustomDialog({
      builder: (): void => { this.GeoItemDialog(); },
      alignment: DialogAlignment.Center,
      autoCancel: true,
      cornerRadius: 28,
      width: '88%',
      systemMaterial: this.appStyle.sheetMaterial(),
      onDidDisappear: (): void => {
        this.geoItemDialogId = -1;
      }
    }).then((dialogId: number): void => {
      this.geoItemDialogId = dialogId;
    }).catch((): void => {});
  }

  private geoUrlChanged(): boolean {
    return this.geoUrlDraft.trim() !== this.geoSourceUrl(this.geoItemTarget);
  }

  private geoUrlCanRestore(): boolean {
    return this.geoUrlDraft.trim() !== this.geoDefaultUrl(this.geoItemTarget);
  }

  private async saveGeoUrl(): Promise<boolean> {
    const nextUrl = this.geoUrlDraft.trim();
    if (!validateGeoUrl(nextUrl)) {
      this.geoUrlError = 'geo_invalid_url';
      return false;
    }
    this.geoUrlError = '';
    try {
      await this.store.saveUrl(this.geoItemTarget, nextUrl, this.geoUrlRevision);
      this.geoUrlDraft = nextUrl;
      this.geoUrlRevision = this.store.settings.revision;
      return true;
    } catch (error) {
      this.geoUrlError = (error as Error).message;
      return false;
    }
  }

  private async saveGeoUrlAndClose(): Promise<void> {
    if (this.store.saving || this.geoItemBusy) {
      return;
    }
    if (!this.geoUrlChanged()) {
      this.closeGeoItemDialog();
      return;
    }
    if (await this.saveGeoUrl()) {
      this.closeGeoItemDialog();
    }
  }

  private async syncSingleGeoItem(): Promise<void> {
    if (this.store.saving || this.geoItemBusy || this.isGeoItemUpdating(this.geoItemTarget)) {
      return;
    }
    this.geoItemBusy = true;
    try {
      if (this.geoUrlChanged()) {
        const saved = await this.saveGeoUrl();
        if (!saved) {
          return;
        }
      }
      if (!this.store.canSync) {
        this.toast($r('app.string.geo_connect_to_update'));
        return;
      }
      await this.store.sync([this.geoItemTarget]);
      this.closeGeoItemDialog();
    } catch (error) {
      this.toast(geoErrorText((error as Error).message));
    } finally {
      this.geoItemBusy = false;
    }
  }

  private async syncGeoNow(): Promise<void> {
    if (this.geoUpdating) {
      return;
    }
    if (!this.store.canSync) {
      this.toast($r('app.string.geo_connect_to_update'));
      return;
    }
    this.geoBusy = true;
    try {
      await this.store.sync(GEO_RESOURCE_IDS);
    } catch (error) {
      this.toast(geoErrorText((error as Error).message));
    } finally {
      this.geoBusy = false;
    }
  }

  private async exportDiag(redact: boolean): Promise<void> {
    if (this.exporting) {
      return;
    }
    this.exporting = true;
    const state: DiagnosticState = {
      hostState: this.conn.hostState,
      coreReady: this.conn.coreReady,
      forward: this.conn.forward,
      vpnCreated: this.conn.vpnCreated,
      tunAttached: this.conn.tunAttached,
      coreVersion: this.conn.coreVersion,
      captureLogs: this.general.saved.captureLogs,
      logLevel: this.general.saved.logLevel
    };
    try {
      const ctx = this.context();
      await flushEventLog();
      const events = await readEventLog(ctx.filesDir);
      const header = await diagnosticHeader(ctx, state);
      header.push(`redaction: ${redact ? 'on' : 'off'}`);
      const crashes = (await readCoreCrashes(ctx.filesDir)).map((crash: CoreCrashReport): CoreCrashReport =>
        redact ? {
          t: crash.t,
          name: crash.name,
          message: sanitizeDiagnosticText(crash.message, '', Number.MAX_SAFE_INTEGER),
          frame: crash.frame,
          text: redactDiagnosticLines(crash.text)
        } : crash);
      const snapshot = this.conn.coreReady && this.general.saved.captureLogs
        ? await fetchDiagnosticLogSnapshot(ctx.filesDir, this.conn.bootId)
        : [];
      const coreLogs = redact ? snapshot.map(redactLogRecord) : snapshot;
      if (await exportDiagnostics(ctx, header, redact ? events.map(redactAppEvent) : events, coreLogs, crashes)) {
        this.toast($r('app.string.logs_exported'));
      }
    } catch (_error) {
      this.toast($r('app.string.logs_export_failed'));
    } finally {
      this.exporting = false;
    }
  }

  @Builder
  HeaderTitle() {
    DestinationTitle({ titleText: $r('app.string.tools_kernel_resources') })
  }

  @Builder
  SectionLabel(title: ResourceStr) {
    Text(title)
      .fontFamily(this.appStyle.fontFamily)
      .fontSize(13)
      .lineHeight(18)
      .fontWeight(600)
      .fontColor($r('sys.color.font_secondary'))
      .padding({ left: 4, right: 4 })
  }

  @Builder
  Rule() {
    Divider().color(this.appStyle.palette.divider).margin({ left: 16, right: 16 })
  }

  @Builder
  ControllerExpandedBody() {
    this.Rule()
    Row({ space: 12 }) {
      Column({ space: 2 }) {
        Text($r('app.string.kernel_controller_from_profile'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(16)
          .fontColor($r('sys.color.font_primary'))
        Text($r('app.string.kernel_controller_from_profile_hint'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(12)
          .fontColor($r('sys.color.font_secondary'))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      Toggle({ type: ToggleType.Switch, isOn: this.controllerFromProfile() })
        .accessibilityText(uiResourceText(this.getUIContext(), $r('app.string.kernel_controller_from_profile')))
        .selectedColor(this.appStyle.palette.brand)
        .onChange((isOn: boolean): void => this.toggleControllerFromProfile(isOn))
    }
    .width('100%')
    .constraintSize({ minHeight: 64 })
    .padding({ left: 16, right: 16, top: 10, bottom: 10 })
    .alignItems(VerticalAlign.Center)

    this.Rule()
    Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Row({ space: 12 }) {
        // 来源和可用状态用行内标签标出，不加副标题行，行高与标题位置保持不变。
        Row({ space: 8 }) {
          Text($r('app.string.kernel_controller_address'))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(16)
            .fontColor($r('sys.color.font_primary'))
            .flexShrink(0)
          if (this.controllerUnavailable()) {
            Tag({
              text: $r('app.string.general_controller_pending'),
              color: $r('app.color.status_error'),
              tint: $r('app.color.error_soft'),
              dot: true
            })
          } else if (this.conn.coreReady && this.conn.panelAddressFromProfile) {
            Tag({
              text: $r('app.string.kernel_controller_source_profile'),
              color: this.appStyle.palette.brand,
              tint: this.appStyle.palette.brandSoft
            })
          }
        }
        .layoutWeight(1)
        .alignItems(VerticalAlign.Center)
        Text(this.controllerAddress() !== '' ? this.controllerAddress() : $r('app.string.kernel_controller_read_on_connect'))
          .fontFamily(this.controllerAddress() !== '' ? 'monospace' : this.appStyle.fontFamily)
          .fontSize(13)
          .fontColor($r('sys.color.font_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Row() {
          SymbolIcon({ symbol: $r('sys.symbol.rectangle_on_rectangle'), iconSize: 16, iconColor: this.appStyle.palette.brand })
        }
        .visibility(this.controllerAddress() !== '' ? Visibility.Visible : Visibility.Hidden)
      }
      .width('100%')
      .constraintSize({ minHeight: 54 })
      .padding({ left: 16, right: 16 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding(0)
    .borderRadius(0)
    .backgroundColor(Color.Transparent)
    .onClick((): void => { this.copyControllerAddress(); })

    this.Rule()
    Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Row({ space: 12 }) {
        Row({ space: 8 }) {
          Text($r('app.string.kernel_controller_secret'))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(16)
            .fontColor($r('sys.color.font_primary'))
            .flexShrink(0)
          if (this.controllerSecretFromProfile()) {
            Tag({
              text: $r('app.string.kernel_controller_source_profile'),
              color: this.appStyle.palette.brand,
              tint: this.appStyle.palette.brandSoft
            })
          }
        }
        .layoutWeight(1)
        .alignItems(VerticalAlign.Center)
        Text('••••••')
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(14)
          .fontColor($r('sys.color.font_secondary'))
        Row() {
          SymbolIcon({ symbol: $r('sys.symbol.chevron_right'), iconSize: 14, iconColor: $r('sys.color.icon_secondary') })
        }
        .visibility(this.controllerSecretFromProfile() ? Visibility.Hidden : Visibility.Visible)
      }
      .width('100%')
      .constraintSize({ minHeight: 54 })
      .padding({ left: 16, right: 16 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding(0)
    .borderRadius(0)
    .backgroundColor(Color.Transparent)
    .onClick((): void => this.openSecretSheet())
  }

  @Builder
  GeoExpandedBody() {
    // 展开内容收进内嵌浅底区块，与同卡片内的「代理集合」「规则集合」区分层级；
    // 底部把自动更新开关与手动更新胶囊按钮合并到同一操作栏，避免两整行平铺显得空旷割裂。
    Column() {
      Column() {
        ForEach(this.store.items, (item: GeoResourceItem, index: number) => {
          if (index > 0) {
            Divider().color(this.appStyle.palette.divider).margin({ left: 14, right: 14 })
          }
          Row({ space: 8 }) {
            Text(this.geoItemLabel(item.id))
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_primary'))
              .layoutWeight(1)
            if (item.phase === 'updating' || item.phase === 'queued') {
              LoadingProgress()
                .width(16)
                .height(16)
                .color(this.appStyle.palette.brand)
            } else {
              Text(this.geoItemSummary(item))
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(12.5)
                .fontFeature('"tnum" on')
                .fontColor(item.error !== '' ? $r('app.color.status_error') : $r('sys.color.font_secondary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            SymbolIcon({ symbol: $r('sys.symbol.chevron_right'), iconSize: 13, iconColor: $r('sys.color.font_tertiary') })
          }
          .width('100%')
          .constraintSize({ minHeight: 42 })
          .padding({ left: 14, right: 14 })
          .alignItems(VerticalAlign.Center)
          .onClick((): void => { this.openGeoItemDialog(item.id); })
        }, (item: GeoResourceItem): string => item.id)

        if (this.store.items.length > 0) {
          Divider().color(this.appStyle.palette.divider)
        }

        Row({ space: 12 }) {
          Row({ space: 8 }) {
            Text($r('app.string.geo_auto_update'))
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .flexShrink(1)
            Toggle({ type: ToggleType.Switch, isOn: this.store.settings.autoUpdate })
              .accessibilityText(uiResourceText(this.getUIContext(), $r('app.string.geo_auto_update')))
              .selectedColor(this.appStyle.palette.brand)
              .enabled(this.store.loaded && !this.store.saving)
              .onChange((isOn: boolean): void => { this.toggleGeoAuto(isOn); })
          }
          .layoutWeight(1)
          .alignItems(VerticalAlign.Center)

          Button({ type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.NORMAL, stateEffect: true }) {
            Row({ space: 6 }) {
              Stack() {
                if (this.geoUpdating) {
                  LoadingProgress().width(15).height(15).color(this.appStyle.palette.brand)
                } else {
                  SymbolIcon({ symbol: $r('sys.symbol.arrow_2_circlepath'), iconSize: 15,
                    iconColor: this.appStyle.palette.brand })
                }
              }
              .width(16)
              .height(16)
              Text(this.geoUpdating ? $r('app.string.profile_detail_updating') : $r('app.string.kernel_geo_update_now'))
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(13.5)
                .fontWeight(600)
                .fontColor(this.appStyle.palette.brand)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .alignItems(VerticalAlign.Center)
          }
          .height(36)
          .padding({ left: 14, right: 14 })
          .backgroundColor(this.appStyle.palette.brandSoft)
          .enabled(!this.geoUpdating)
          .onClick((): void => { this.syncGeoNow(); })
        }
        .width('100%')
        .constraintSize({ minHeight: 52 })
        .padding({ left: 14, right: 14, top: 8, bottom: 8 })
        .alignItems(VerticalAlign.Center)

        InlineExpand({
          expanded: this.store.settings.autoUpdate,
          reduceMotion: this.reduceMotion,
          content: (): void => this.GeoIntervalRow()
        })
      }
      .width('100%')
      .borderRadius(12)
      .clip(true)
      .backgroundColor(this.appStyle.palette.surfaceBlock)
    }
    .width('100%')
    .padding({ left: 12, right: 12, bottom: 12 })
  }

  @Builder
  GeoIntervalRow() {
    Divider().color(this.appStyle.palette.divider).margin({ left: 14, right: 14 })
    Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Row({ space: 8 }) {
        Text($r('app.string.geo_interval'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)
        Text(this.geoIntervalValueText(this.store.settings.intervalHours))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(13)
          .fontFeature('"tnum" on')
          .fontColor($r('sys.color.font_secondary'))
        SymbolIcon({ symbol: $r('sys.symbol.chevron_right'), iconSize: 13, iconColor: $r('sys.color.icon_secondary') })
      }
      .width('100%')
      .constraintSize({ minHeight: 44 })
      .padding({ left: 14, right: 14 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding(0)
    .borderRadius(0)
    .backgroundColor(Color.Transparent)
    .enabled(this.store.loaded && !this.store.saving)
    .onClick((): void => { this.openGeoIntervalSheet(); })
  }

  @Builder
  GeoIntervalSheet() {
    Column({ space: 14 }) {
      Column({ space: 4 }) {
        Text($r('app.string.geo_interval'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(19)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .width('100%')
        Text($r('app.string.geo_interval_hint'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(13)
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
      }
      .width('100%')

      Row({ space: 8 }) {
        ForEach(GEO_INTERVAL_PRESETS, (hours: number) => {
          Button({ type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.NORMAL, stateEffect: true }) {
            Text(this.geoIntervalPresetLabel(hours))
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(13)
              .fontWeight(this.parseGeoInterval(this.geoIntervalDraft) === hours ? 600 : FontWeight.Medium)
              .fontColor(this.parseGeoInterval(this.geoIntervalDraft) === hours ?
                this.appStyle.palette.brand : $r('sys.color.font_secondary'))
              .maxLines(1)
          }
          .layoutWeight(1)
          .height(34)
          .padding({ left: 6, right: 6 })
          .backgroundColor(this.parseGeoInterval(this.geoIntervalDraft) === hours ?
            this.appStyle.palette.brandSoft : this.appStyle.palette.surfaceBlock)
          .onClick((): void => {
            this.geoIntervalDraft = `${hours}`;
            this.geoIntervalError = '';
          })
        }, (hours: number): string => `${hours}`)
      }
      .width('100%')

      TextInput({ text: this.geoIntervalDraft, placeholder: $r('app.string.geo_interval_hours') })
        .type(InputType.Number)
        .maxLength(4)
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(15)
        .height(46)
        .borderRadius(12)
        .backgroundColor(this.appStyle.palette.surfaceBlock)
        .onChange((value: string): void => {
          this.geoIntervalDraft = value;
          this.geoIntervalError = '';
        })
        .onSubmit((): void => { this.saveGeoInterval(); })

      if (this.geoIntervalError !== '') {
        Text(geoErrorText(this.geoIntervalError))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(13)
          .fontColor($r('app.color.status_error'))
          .width('100%')
      }

      Row({ space: 10 }) {
        Button($r('app.string.action_cancel'))
          .fontFamily(this.appStyle.fontFamily)
          .layoutWeight(1)
          .constraintSize({ minHeight: 44 })
          .buttonStyle(ButtonStyleMode.NORMAL)
          .onClick((): void => { this.geoIntervalSheetOpen = false; })
        Button($r('app.string.action_save'))
          .fontFamily(this.appStyle.fontFamily)
          .layoutWeight(1)
          .constraintSize({ minHeight: 44 })
          .backgroundColor(this.appStyle.palette.brand)
          .fontColor(this.appStyle.palette.onBrand)
          .enabled(!this.store.saving && this.parseGeoInterval(this.geoIntervalDraft) > 0)
          .onClick((): void => { this.saveGeoInterval(); })
      }
      .width('100%')
    }
    .width('100%')
    .padding({
      left: 20, right: 20, top: 20,
      bottom: sheetKeyboardBottom(this.getUIContext(), this.insets)
    })
  }

  @Builder
  GeoItemDialog() {
    Column({ space: 14 }) {
      Row({ space: 8 }) {
        Text(this.geoItemLabel(this.geoItemTarget))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(18)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)
        if (this.geoUrlCanRestore()) {
          Button($r('app.string.geo_restore_default'), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(13)
            .fontColor(this.appStyle.palette.brand)
            .height(28)
            .padding({ left: 8, right: 8 })
            .enabled(!this.store.saving && !this.geoItemBusy)
            .onClick((): void => {
              this.geoUrlDraft = this.geoDefaultUrl(this.geoItemTarget);
              this.geoUrlError = '';
            })
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      TextArea({ text: this.geoUrlDraft, placeholder: $r('app.string.geo_url') })
        .id('kernel-geo-url-input')
        .fontFamily('monospace')
        .fontSize(13.5)
        .lineHeight(20)
        .width('100%')
        .height(104)
        .borderRadius(14)
        .backgroundColor(this.appStyle.palette.surfaceBlock)
        .enabled(!this.store.saving && !this.geoItemBusy)
        .accessibilityText($r('app.string.geo_url'))
        .onChange((value: string): void => {
          this.geoUrlDraft = value;
          this.geoUrlError = '';
        })

      if (this.geoUrlError !== '') {
        Text(geoErrorText(this.geoUrlError))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(12.5)
          .fontColor($r('app.color.status_error'))
          .width('100%')
      }

      Row({ space: 10 }) {
        Button($r('app.string.action_save'))
          .fontFamily(this.appStyle.fontFamily)
          .layoutWeight(1)
          .constraintSize({ minHeight: 42 })
          .buttonStyle(ButtonStyleMode.NORMAL)
          .enabled(!this.store.saving && !this.geoItemBusy && this.geoUrlChanged())
          .onClick((): void => { this.saveGeoUrlAndClose(); })
        Button({ type: ButtonType.Capsule, stateEffect: true }) {
          Row({ space: 6 }) {
            if (this.geoItemBusy || this.isGeoItemUpdating(this.geoItemTarget)) {
              LoadingProgress()
                .width(15)
                .height(15)
                .color(this.appStyle.palette.onBrand)
            }
            Text(this.geoItemBusy || this.isGeoItemUpdating(this.geoItemTarget) ?
              $r('app.string.profile_detail_updating') : $r('app.string.kernel_geo_update_now'))
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.appStyle.palette.onBrand)
              .maxLines(1)
          }
          .alignItems(VerticalAlign.Center)
        }
        .layoutWeight(1)
        .constraintSize({ minHeight: 42 })
        .backgroundColor(this.appStyle.palette.brand)
        .enabled(!this.store.saving && !this.geoItemBusy && !this.isGeoItemUpdating(this.geoItemTarget))
        .onClick((): void => { this.syncSingleGeoItem(); })
      }
      .width('100%')
    }
    .width('100%')
    .constraintSize({ maxWidth: 400 })
    .padding(20)
  }

  @Builder
  SecretSheet() {
    Column({ space: 14 }) {
      Text($r('app.string.kernel_controller_secret'))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(19)
        .fontWeight(600)
        .fontColor($r('sys.color.font_primary'))
        .width('100%')
      TextInput({ text: this.secretDraft, placeholder: $r('app.string.kernel_controller_secret') })
        .id('kernel-secret-input')
        .defaultFocus(true)
        .fontFamily('monospace')
        .fontSize(14)
        .height(46)
        .borderRadius(12)
        .backgroundColor(this.appStyle.palette.surfaceBlock)
        .onAppear((): void => {
          this.getUIContext().getFocusController().requestFocus('kernel-secret-input');
        })
        .onChange((value: string): void => { this.secretDraft = value; })
        .onSubmit((): void => { this.saveSecret(); })
      Row({ space: 10 }) {
        Button($r('app.string.kernel_secret_regenerate'))
          .fontFamily(this.appStyle.fontFamily)
          .layoutWeight(1)
          .constraintSize({ minHeight: 44 })
          .buttonStyle(ButtonStyleMode.NORMAL)
          .onClick((): void => { this.secretDraft = randomControllerSecret(); })
        Button($r('app.string.action_save'))
          .fontFamily(this.appStyle.fontFamily)
          .layoutWeight(1)
          .constraintSize({ minHeight: 44 })
          .backgroundColor(this.appStyle.palette.brand)
          .fontColor(this.appStyle.palette.onBrand)
          .enabled(!this.saving && this.secretDraft.trim() !== '' && !this.secretDraft.trim().includes(' '))
          .onClick((): void => { this.saveSecret(); })
      }
      .width('100%')
    }
    .width('100%')
    .padding({
      left: 20, right: 20, top: 20,
      bottom: sheetKeyboardBottom(this.getUIContext(), this.insets)
    })
  }

  @Builder
  DiagnosticSheet() {
    ObjectActionSheet({
      header: {
        badgeIcon: $r('sys.symbol.doc_plaintext'),
        badgeTint: 'brand',
        title: $r('app.string.logs_export_diagnostics'),
        subtitle: $r('app.string.kernel_diag_hint')
      } as SheetObjectHeader,
      actions: [
        { key: 'redacted', label: $r('app.string.logs_export_redacted'), icon: $r('sys.symbol.checkmark_shield') },
        { key: 'raw', label: $r('app.string.logs_export_raw'), icon: $r('sys.symbol.doc_plaintext') }
      ] as SheetActionItem[],
      onAction: (key: string): void => {
        this.diagSheetOpen = false;
        this.exportDiag(key !== 'raw');
      }
    })
  }

  build() {
    ScrollDestination({
      heading: (): void => this.HeaderTitle(),
      pageShown: (): void => {
        this.shown = true;
        this.syncLifecycle();
      },
      pageHidden: (): void => {
        this.shown = false;
        this.syncLifecycle();
      }
    }) {
      Stack() {
        Scroll() {
        Column({ space: 16 }) {
          // 内核区块
          Column({ space: 8 }) {
            this.SectionLabel($r('app.string.kernel_section_core'))
            Column() {
              Row({ space: 12 }) {
                Text($r('app.string.about_version'))
                  .fontFamily(this.appStyle.fontFamily)
                  .fontSize(16)
                  .fontColor($r('sys.color.font_primary'))
                  .layoutWeight(1)
                Text(this.conn.coreVersion !== '' ? `mihomo ${this.conn.coreVersion}` : $r('app.string.about_core_idle'))
                  .fontFamily('monospace')
                  .fontSize(13)
                  .fontColor($r('sys.color.font_secondary'))
              }
              .width('100%')
              .constraintSize({ minHeight: 54 })
              .padding({ left: 16, right: 16 })

              this.Rule()
              Column({ space: 10 }) {
                Text($r('app.string.general_log_level'))
                  .fontFamily(this.appStyle.fontFamily)
                  .fontSize(15)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('sys.color.font_primary'))
                  .width('100%')
                CapsuleSeg({
                  options: LOG_LEVEL_OPTIONS,
                  selectedIndex: this.logLevelIndex(),
                  reduceMotion: this.reduceMotion,
                  onSelect: (index: number): void => this.selectLogLevel(index)
                })
              }
              .width('100%')
              .padding({ left: 16, right: 16, top: 14, bottom: 14 })

              this.Rule()
              Row({ space: 12 }) {
                Text($r('app.string.kernel_capture_logs'))
                  .fontFamily(this.appStyle.fontFamily)
                  .fontSize(16)
                  .fontColor($r('sys.color.font_primary'))
                  .layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.general.saved.captureLogs })
                  .accessibilityText(uiResourceText(this.getUIContext(), $r('app.string.kernel_capture_logs')))
                  .selectedColor(this.appStyle.palette.brand)
                  .onChange((isOn: boolean): void => { this.toggleCaptureLogs(isOn); })
              }
              .width('100%')
              .constraintSize({ minHeight: 56 })
              .padding({ left: 16, right: 16 })

              this.Rule()
              Row({ space: 12 }) {
                Text($r('app.string.kernel_external_controller'))
                  .fontFamily(this.appStyle.fontFamily)
                  .fontSize(16)
                  .fontColor($r('sys.color.font_primary'))
                  .layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.controllerEnabled() })
                  .accessibilityText(uiResourceText(this.getUIContext(), $r('app.string.kernel_external_controller')))
                  .selectedColor(this.appStyle.palette.brand)
                  .onChange((isOn: boolean): void => this.toggleController(isOn))
              }
              .width('100%')
              .constraintSize({ minHeight: 56 })
              .padding({ left: 16, right: 16 })

              InlineExpand({
                expanded: this.controllerEnabled(),
                reduceMotion: this.reduceMotion,
                content: (): void => this.ControllerExpandedBody()
              })

              this.Rule()
              Column({ space: 10 }) {
                Text($r('app.string.general_core_geodata_loader'))
                  .fontFamily(this.appStyle.fontFamily)
                  .fontSize(15)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('sys.color.font_primary'))
                  .width('100%')
                CapsuleSeg({
                  options: LOADER_OPTIONS,
                  selectedIndex: this.loaderIndex(),
                  reduceMotion: this.reduceMotion,
                  onSelect: (index: number): void => this.selectLoader(index)
                })
              }
              .width('100%')
              .padding({ left: 16, right: 16, top: 14, bottom: 14 })
            }
            .width('100%')
            .borderRadius(CARD_RADIUS)
            .clip(true)
            .backgroundColor(this.appStyle.palette.cardBackground)
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          // 资源区块
          Column({ space: 8 }) {
            this.SectionLabel($r('app.string.kernel_section_resources'))
            Column() {
              Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
                Row({ space: 12 }) {
                  SymbolIcon({ symbol: $r('sys.symbol.cloud'), iconSize: 20, iconColor: $r('sys.color.icon_secondary') })
                  Text($r('app.string.geo_section_title'))
                    .fontFamily(this.appStyle.fontFamily)
                    .fontSize(16)
                    .fontColor($r('sys.color.font_primary'))
                    .layoutWeight(1)
                  Text(this.latestGeoUpdated())
                    .fontFamily(this.appStyle.fontFamily)
                    .fontSize(13)
                    .fontColor($r('sys.color.font_secondary'))
                  ExpandChevron({ expanded: this.geoOpen, reduceMotion: this.reduceMotion })
                }
                .width('100%')
                .constraintSize({ minHeight: 56 })
                .padding({ left: 16, right: 16 })
                .alignItems(VerticalAlign.Center)
              }
              .width('100%')
              .padding(0)
              .borderRadius(0)
              .backgroundColor(Color.Transparent)
              .onClick((): void => { this.geoOpen = !this.geoOpen; })

              InlineExpand({
                expanded: this.geoOpen,
                reduceMotion: this.reduceMotion,
                content: (): void => this.GeoExpandedBody()
              })

              this.Rule()
              Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
                Row({ space: 12 }) {
                  AppIcon({ name: 'proxies', iconSize: 20, iconColor: $r('sys.color.icon_secondary') })
                  Text($r('app.string.provider_proxy_section'))
                    .fontFamily(this.appStyle.fontFamily)
                    .fontSize(16)
                    .fontColor($r('sys.color.font_primary'))
                    .layoutWeight(1)
                  Text($r('app.string.dns_override_count', this.providers.proxyItems.length))
                    .fontFamily(this.appStyle.fontFamily)
                    .fontSize(13)
                    .fontColor($r('sys.color.font_secondary'))
                  SymbolIcon({ symbol: $r('sys.symbol.chevron_right'), iconSize: 14, iconColor: $r('sys.color.icon_secondary') })
                }
                .width('100%')
                .constraintSize({ minHeight: 56 })
                .padding({ left: 16, right: 16 })
                .alignItems(VerticalAlign.Center)
              }
              .width('100%')
              .padding(0)
              .borderRadius(0)
              .backgroundColor(Color.Transparent)
              .onClick((): void => this.onOpenResources('proxy'))

              this.Rule()
              Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
                Row({ space: 12 }) {
                  AppIcon({ name: 'ruleSets', iconSize: 20, iconColor: $r('sys.color.icon_secondary') })
                  Text($r('app.string.provider_rule_section'))
                    .fontFamily(this.appStyle.fontFamily)
                    .fontSize(16)
                    .fontColor($r('sys.color.font_primary'))
                    .layoutWeight(1)
                  Text($r('app.string.dns_override_count', this.providers.ruleItems.length))
                    .fontFamily(this.appStyle.fontFamily)
                    .fontSize(13)
                    .fontColor($r('sys.color.font_secondary'))
                  SymbolIcon({ symbol: $r('sys.symbol.chevron_right'), iconSize: 14, iconColor: $r('sys.color.icon_secondary') })
                }
                .width('100%')
                .constraintSize({ minHeight: 56 })
                .padding({ left: 16, right: 16 })
                .alignItems(VerticalAlign.Center)
              }
              .width('100%')
              .padding(0)
              .borderRadius(0)
              .backgroundColor(Color.Transparent)
              .onClick((): void => this.onOpenResources('rule'))
            }
            .width('100%')
            .borderRadius(CARD_RADIUS)
            .clip(true)
            .backgroundColor(this.appStyle.palette.cardBackground)
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          // 诊断区块（含 ADR-0047 运行事件稳定入口）
          Column({ space: 8 }) {
            this.SectionLabel($r('app.string.kernel_section_diagnostics'))
            Column() {
              Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
                Row({ space: 12 }) {
                  SymbolIcon({ symbol: $r('sys.symbol.doc_plaintext'), iconSize: 20, iconColor: $r('sys.color.icon_secondary') })
                  Text($r('app.string.logs_export_diagnostics'))
                    .fontFamily(this.appStyle.fontFamily)
                    .fontSize(16)
                    .fontColor($r('sys.color.font_primary'))
                    .layoutWeight(1)
                  if (this.exporting) {
                    LoadingProgress().width(18).height(18).color(this.appStyle.palette.brand)
                  } else {
                    SymbolIcon({ symbol: $r('sys.symbol.chevron_right'), iconSize: 14, iconColor: $r('sys.color.icon_secondary') })
                  }
                }
                .width('100%')
                .constraintSize({ minHeight: 56 })
                .padding({ left: 16, right: 16 })
                .alignItems(VerticalAlign.Center)
              }
              .width('100%')
              .padding(0)
              .borderRadius(0)
              .backgroundColor(Color.Transparent)
              .enabled(!this.exporting)
              .onClick((): void => { this.diagSheetOpen = true; })

              this.Rule()
              Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
                Row({ space: 12 }) {
                  AppIcon({ name: 'record', iconSize: 20, iconColor: $r('sys.color.icon_secondary') })
                  Text($r('app.string.kernel_runtime_events'))
                    .fontFamily(this.appStyle.fontFamily)
                    .fontSize(16)
                    .fontColor($r('sys.color.font_primary'))
                    .layoutWeight(1)
                  SymbolIcon({ symbol: $r('sys.symbol.chevron_right'), iconSize: 14, iconColor: $r('sys.color.icon_secondary') })
                }
                .width('100%')
                .constraintSize({ minHeight: 56 })
                .padding({ left: 16, right: 16 })
                .alignItems(VerticalAlign.Center)
              }
              .width('100%')
              .padding(0)
              .borderRadius(0)
              .backgroundColor(Color.Transparent)
              .onClick((): void => this.onOpenEvents())
            }
            .width('100%')
            .borderRadius(CARD_RADIUS)
            .clip(true)
            .backgroundColor(this.appStyle.palette.cardBackground)
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 16, bottom: 28 })
      }
      .width('100%')
      .height('100%')
      .align(Alignment.Top)
      .clipContent(ContentClipMode.SAFE_AREA)
      .scrollBar(BarState.Off)
        // 多个半模态分挂独立空节点，避免同节点后一个覆盖前一个。
        Column()
          .bindSheet($$this.secretSheetOpen, this.SecretSheet, {
            scrollSizeMode: ScrollSizeMode.CONTINUOUS,
            height: SheetSize.FIT_CONTENT,
            preferType: SheetType.BOTTOM,
            showClose: false,
            keyboardAvoidMode: SheetKeyboardAvoidMode.NONE,
            systemMaterial: this.appStyle.sheetMaterial(),
            backgroundColor: this.appStyle.palette.cardBackground
          })
        Column()
          .bindSheet($$this.geoIntervalSheetOpen, this.GeoIntervalSheet, {
            scrollSizeMode: ScrollSizeMode.CONTINUOUS,
            height: SheetSize.FIT_CONTENT,
            preferType: SheetType.BOTTOM,
            showClose: false,
            keyboardAvoidMode: SheetKeyboardAvoidMode.NONE,
            systemMaterial: this.appStyle.sheetMaterial(),
            backgroundColor: this.appStyle.palette.cardBackground
          })
        Column()
          .bindSheet($$this.diagSheetOpen, this.DiagnosticSheet, {
            scrollSizeMode: ScrollSizeMode.CONTINUOUS,
            height: SheetSize.FIT_CONTENT,
            preferType: SheetType.BOTTOM,
            showClose: false,
            systemMaterial: this.appStyle.sheetMaterial(),
            backgroundColor: this.appStyle.palette.pageBackground
          })
      }
      .width('100%')
      .height('100%')
    }
  }
}
