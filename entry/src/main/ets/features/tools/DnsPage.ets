import { adaptiveSheet } from '../../components/WindowInsets';
import { ScrollControls } from '../../components/ScrollControls';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { accessibility } from '@kit.AccessibilityKit';
import { common } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { connection, Connection } from '../../client/Connection';
import { DiagnosticDnsRecord } from '../../client/Diagnostics';
import { ObjectActionSheet, SheetActionItem, SheetObjectHeader } from '../../components/ActionSheet';
import { DestinationTitle } from '../../components/DestinationTitle';
import {
  HEADER_MENU_FONT, HEADER_MENU_RADIUS, HEADER_MENU_WIDTH, HeaderMoreButton
} from '../../components/HeaderMenu';
import { HeaderSearch } from '../../components/HeaderSearch';
import { ScrollDestination } from '../../components/ScrollDestination';
import { EmptyState } from '../../components/EmptyState';
import { EmptyKind } from '../../components/IllustratedEmpty';
import { HEADER_GAP, PAGE_GUTTER } from '../../components/Theme';
import { LatestPill } from './LatestPill';
import { DnsRecordDetails } from './RecordDetails';
import { RecordFilterChips } from './RecordFilters';
import { recordErrorText } from './RecordLabels';
import { DnsRecordList, RECORD_LIST_ANIMATION, recordListTransition } from './RecordList';
import { dnsRecords, DnsRecordsStore } from './RecordStores';
import { menuIcon } from '../../components/MenuIcon';

let dnsPageOwnerSeq: number = 0;

@ComponentV2
export struct DnsPage {
  private readonly owner: string = `dns-${++dnsPageOwnerSeq}`;
  @Local private appStyle: AppearanceState = appAppearance;
  @Param foreground: boolean = true;
  @Event onAddRule: (target: string) => void = () => {};
  @Event onRuleTest: (target: string) => void = () => {};
  @Local store: DnsRecordsStore = dnsRecords;
  @Local conn: Connection = connection;
  @Local shown: boolean = false;
  @Local searchShown: boolean = false;
  @Local detailsShown: boolean = false;
  @Local actionsShown: boolean = false;
  @Local actionRecord: DiagnosticDnsRecord | undefined = undefined;
  @Local preferencePending: boolean = false;
  @Local reduceMotion: boolean = true;
  private active: boolean = false;
  private generation: number = 0;
  private consumedNotice: number = 0;
  private detailOpen: boolean = false;
  private actionOpen: boolean = false;
  private runtimeBoot: string = '';
  private runtimeRevision: number = 0;
  private runtimeReady: boolean = false;
  private readonly reduceMotionChanged = (enabled: boolean): void => { this.reduceMotion = enabled; };
  private readonly emptyTransition: TransitionEffect = recordListTransition();

  aboutToAppear(): void {
    this.reduceMotion = accessibility.isAnimationReduceEnabledSync();
    accessibility.onAnimationReduceStateChange(this.reduceMotionChanged);
  }

  aboutToDisappear(): void {
    accessibility.offAnimationReduceStateChange(this.reduceMotionChanged);
    this.shown = false;
    this.syncLifecycle();
    this.store.releaseRecords(this.owner);
  }

  @Monitor('foreground', 'conn.coreReady', 'conn.hostState', 'conn.bootId', 'conn.configRevision',
    'conn.state', 'conn.forward', 'conn.vpnCreated', 'conn.tunAttached', 'conn.listenersOpen')
  syncLifecycle(): void {
    const visible = this.shown && this.foreground;
    const ready = this.conn.coreReady && this.conn.hostState === 'running';
    const forwardingReady = this.conn.connected && !this.conn.busy;
    const changed = this.runtimeBoot !== this.conn.bootId || this.runtimeRevision !== this.conn.configRevision;
    const wasActive = this.active;
    const entering = visible && !wasActive;
    if (visible !== wasActive || changed || ready !== this.runtimeReady) {
      ++this.generation;
    }
    this.active = visible;
    this.runtimeReady = ready;
    if (changed) { this.runtimeBoot = this.conn.bootId; this.runtimeRevision = this.conn.configRevision; }
    if (entering) {
      this.store.setListAnimation((apply: () => void): void => {
        if (this.active && !this.reduceMotion) {
          this.getUIContext().animateTo(RECORD_LIST_ANIMATION, apply);
        } else { apply(); }
      }, this.owner);
    }
    if (!visible) {
      this.store.setListAnimation(undefined, this.owner);
      this.store.setVisible(false, this.owner);
    }
    if (!visible || changed) {
      this.detailsShown = false;
      this.actionsShown = false;
      this.actionRecord = undefined;
      if (changed || (wasActive && !this.store.visible)) {
        this.store.select('');
        this.store.clearNotice();
      }
    }
    this.store.setConnection(ready, this.conn.bootId, this.conn.configRevision, forwardingReady);
    if (visible) { this.store.setVisible(true, this.owner); }
    if (entering) { this.restore(this.generation); }
  }

  private isCurrent(generation: number): boolean {
    return this.active && generation === this.generation;
  }

  private async restore(generation: number): Promise<void> {
    try { await this.store.load(this.getUIContext().getHostContext() as common.UIAbilityContext); }
    catch (_error) {
      if (this.isCurrent(generation)) { this.toast($r('app.string.diagnostics_preferences_failed')); }
    }
  }

  private toast(message: ResourceStr): void {
    if (this.active) { this.getUIContext().getPromptAction().showToast({ message: message }); }
  }

  @Monitor('store.noticeSerial')
  consumeNotice(): void {
    if (this.store.noticeSerial === this.consumedNotice) { return; }
    this.consumedNotice = this.store.noticeSerial;
    const notice = this.store.notice;
    const error = this.store.noticeError;
    this.store.clearNotice();
    if (!this.active) { return; }
    if (notice === 'cacheCleared') { this.toast($r('app.string.diagnostics_cache_cleared')); }
    else if (notice === 'error') { this.toast(recordErrorText(error)); }
  }

  @Monitor('store.selectedId', 'store.version')
  syncSelection(): void {
    if (this.store.selected === undefined) { this.detailsShown = false; }
  }

  @Computed
  get emptyTitle(): ResourceStr {
    if (!this.store.ready) { return $r('app.string.diagnostics_disconnected'); }
    if (this.store.error !== '') { return recordErrorText(this.store.error); }
    if (this.store.streamState === 'failed') { return $r('app.string.diagnostics_stream_failed'); }
    if (!this.store.synced) {
      return $r('app.string.diagnostics_connecting');
    }
    return this.store.totalRecords > 0 ? $r('app.string.diagnostics_no_matches') :
      $r('app.string.diagnostics_no_records');
  }

  @Computed
  get emptyKind(): EmptyKind {
    if (this.store.ready && (this.store.error !== '' || this.store.streamState === 'failed')) { return 'failed'; }
    return this.store.ready && this.store.synced && this.store.totalRecords > 0 ? 'noMatch' : 'empty';
  }

  @Computed
  get emptyHint(): ResourceStr {
    if (!this.store.ready) { return $r('app.string.diagnostics_connect_hint'); }
    if (this.store.totalRecords > 0 && this.store.error === '' && this.store.synced) {
      return $r('app.string.diagnostics_adjust_filters');
    }
    return $r('app.string.diagnostics_collect_hint');
  }

  @Computed
  get emptyAction(): ResourceStr {
    return this.store.ready && (this.store.error !== '' || this.store.streamState === 'failed') ?
      $r('app.string.diagnostics_retry') : '';
  }

  // 旧版本留下的筛选条件仍显示成可移除的胶囊，界面上不再提供新增入口。
  @Computed
  get hasActiveFilters(): boolean {
    return Object.keys(this.store.facets).some((key: string): boolean => this.store.facets[key].length > 0);
  }

  private openDetails(id: string): void {
    if (!this.active || this.detailsShown ||
      this.detailOpen || this.actionsShown || this.actionOpen) { return; }
    this.store.select(id);
    this.detailsShown = this.store.selected !== undefined;
  }

  private openRowActions(record: DiagnosticDnsRecord): void {
    if (!this.active || this.detailsShown ||
      this.detailOpen || this.actionsShown || this.actionOpen) { return; }
    this.actionRecord = record;
    this.actionsShown = true;
  }

  private dnsActionHeader(record: DiagnosticDnsRecord): SheetObjectHeader {
    return {
      badgeText: record.domain !== '' ? record.domain.charAt(0).toUpperCase() : 'D',
      badgeTint: 'brand',
      title: record.domain,
      subtitle: record.cached ? $r('app.string.diagnostics_cached') : (record.upstream || '—')
    };
  }

  private dnsActionItems(record: DiagnosticDnsRecord): SheetActionItem[] {
    const items: SheetActionItem[] = [
      { key: 'copy', label: $r('app.string.records_action_copy_target'), icon: $r('sys.symbol.rectangle_on_rectangle') }
    ];
    if (record.answers.length > 0) {
      items.push({ key: 'copyAnswers', label: $r('app.string.records_action_copy_answers'),
        icon: $r('sys.symbol.doc_plaintext') });
    }
    if (record.domain !== '') {
      items.push({ key: 'rule', label: $r('app.string.records_action_add_rule'), icon: $r('sys.symbol.list_bullet') });
      items.push({ key: 'test', label: $r('app.string.records_action_test_address'), icon: $r('sys.symbol.scope') });
    }
    return items;
  }

  private handleActionSheet(key: string): void {
    const record = this.actionRecord;
    this.actionsShown = false;
    if (record === undefined) { return; }
    if (key === 'copy') {
      this.copyText(record.domain);
    } else if (key === 'copyAnswers') {
      this.copyText(record.answers.join('\n'));
    } else if (key === 'rule' && record.domain !== '') {
      this.onAddRule(record.domain);
    } else if (key === 'test' && record.domain !== '') {
      this.onRuleTest(record.domain);
    }
  }

  private async copyText(text: string): Promise<void> {
    if (!this.active || text === '') { return; }
    const generation = this.generation;
    try {
      await pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text));
      if (this.isCurrent(generation)) { this.toast($r('app.string.diagnostics_copied')); }
    } catch (_error) {
      if (this.isCurrent(generation)) { this.toast($r('app.string.diagnostics_copy_failed')); }
    }
  }

  private async clearCache(): Promise<void> {
    if (!this.active || !this.store.canAct || this.detailsShown || this.detailOpen) { return; }
    await this.store.clearCache();
  }

  private async retryPreferences(): Promise<void> {
    if (!this.active || this.preferencePending) { return; }
    const generation = this.generation;
    this.preferencePending = true;
    try { await this.store.retryPreferences(); }
    catch (_error) {
      if (this.isCurrent(generation)) { this.toast($r('app.string.diagnostics_preferences_failed')); }
    } finally { this.preferencePending = false; }
  }

  @Builder
  HeaderTitle() {
    DestinationTitle({ titleText: $r('app.string.tools_dns') })
  }

  @Builder
  SearchHeading() {
    // 搜索圆键原地向左伸展到返回键旁，盖住标题；标题栏高度、筛选条件和列表都不动。
    HeaderSearch({
      title: (): void => this.HeaderTitle(),
      open: this.searchShown || this.store.query !== '',
      query: this.store.query,
      placeholder: $r('app.string.diagnostics_search'),
      searchLabel: $r('app.string.diagnostics_search'),
      clearLabel: $r('app.string.header_search_clear'),
      closeLabel: $r('app.string.header_search_close'),
      leadingGap: HEADER_GAP,
      trailingGap: HEADER_GAP,
      motionEnabled: !this.reduceMotion,
      onOpen: (): void => { this.searchShown = true; },
      onClose: (): void => { this.closeSearch(); },
      onQuery: (query: string): void => { this.store.setQuery(query); }
    })
  }

  private closeSearch(): void {
    this.searchShown = false;
    if (this.store.query !== '') {
      this.store.setQuery('');
    }
  }

  // 系统返回：搜索开着时先收起搜索。
  private closeSearchOnBack(): boolean {
    if (!this.searchShown && this.store.query === '') {
      return false;
    }
    this.closeSearch();
    return true;
  }

  // 菜单内容按设计稿：只有「清空 DNS 缓存」。
  @Builder
  MoreMenu() {
    Menu() {
      MenuItem({
        content: $r('app.string.diagnostics_clear_cache'),
        startIcon: menuIcon($r('sys.symbol.arrow_2_circlepath'))
      })
        .enabled(this.store.canAct)
        .onClick((): void => { this.clearCache(); })
    }
    .font(HEADER_MENU_FONT)
    .width(HEADER_MENU_WIDTH)
    .radius(HEADER_MENU_RADIUS)
  }

  @Builder
  HeaderMenus() {
    Row({ space: HEADER_GAP }) {
      HeaderMoreButton({
        menu: (): void => this.MoreMenu(),
        label: $r('app.string.diagnostics_more'),
        busy: this.store.actionPending,
        motionEnabled: !this.reduceMotion
      })
    }
    .height('100%')
    .alignItems(VerticalAlign.Center)
    .padding({ right: PAGE_GUTTER })
  }

  @Builder
  DetailSheet() {
    DnsRecordDetails({
      record: this.store.selected,
      onCopy: (text: string): void => { this.copyText(text); },
      onAddRule: (target: string): void => {
        this.detailsShown = false;
        this.onAddRule(target);
      },
      onRuleTest: (target: string): void => {
        this.detailsShown = false;
        this.onRuleTest(target);
      }
    })
  }

  @Builder
  ActionSheetContent() {
    if (this.actionRecord !== undefined) {
      ObjectActionSheet({
        header: this.dnsActionHeader(this.actionRecord),
        actions: this.dnsActionItems(this.actionRecord),
        onAction: (key: string): void => { this.handleActionSheet(key); }
      })
    }
  }

  @Builder
  StatusContent() {
    if (this.store.visibleRecords > 0) {
      if (!this.store.ready) {
        Text($r('app.string.diagnostics_disconnected')).fontFamily(this.appStyle.fontFamily).fontSize(13).fontColor($r('sys.color.font_secondary'))
          .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, bottom: 6 })
      } else if (this.store.error !== '' || this.store.streamState === 'failed') {
        Row({ space: 8 }) {
          Text(this.emptyTitle).fontFamily(this.appStyle.fontFamily).fontSize(13).fontColor($r('app.color.status_error')).layoutWeight(1)
          Button($r('app.string.diagnostics_retry')).fontFamily(this.appStyle.fontFamily).buttonStyle(ButtonStyleMode.NORMAL)
            .onClick((): void => { this.store.retry(); })
        }
        .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, bottom: 6 })
      } else if (this.store.streamState === 'retrying') {
        Text($r('app.string.diagnostics_connecting')).fontFamily(this.appStyle.fontFamily).fontSize(13).fontColor($r('sys.color.font_secondary'))
          .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, bottom: 6 })
      }
    }
    if (this.store.preferenceError !== '') {
      Row({ space: 8 }) {
        Text(recordErrorText(this.store.preferenceError)).fontFamily(this.appStyle.fontFamily).fontSize(13)
          .fontColor($r('app.color.status_error')).layoutWeight(1)
        Button($r('app.string.diagnostics_retry_preferences')).fontFamily(this.appStyle.fontFamily).buttonStyle(ButtonStyleMode.NORMAL)
          .enabled(!this.preferencePending).onClick((): void => { this.retryPreferences(); })
      }
      .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, bottom: 6 })
    }
  }

  @Builder
  FilterControls() {
    Column() {
      if (this.hasActiveFilters) {
        RecordFilterChips({ facets: this.store.facets,
          onRemove: (field: string, option: string): void => { this.store.toggleFacet(field, option); } })
      }
      this.StatusContent()
    }
    .width('100%').alignItems(HorizontalAlign.Start)
  }

  @Computed
  private get hasStatusContent(): boolean {
    if (this.store.preferenceError !== '') {
      return true;
    }
    return this.store.visibleRecords > 0 && (!this.store.ready ||
      this.store.error !== '' || this.store.streamState === 'failed' || this.store.streamState === 'retrying');
  }

  build() {
    ScrollDestination({
      heading: (): void => this.SearchHeading(),
      handleBack: (): boolean => this.closeSearchOnBack(),
      actions: (): void => this.HeaderMenus(),
      pageShown: (_reason: VisibilityChangeReason): void => { this.shown = true; this.syncLifecycle(); },
      pageHidden: (_reason: VisibilityChangeReason): void => { this.shown = false; this.syncLifecycle(); }
    }) {
      ScrollControls({ controls: (): void => this.FilterControls() }) {
        Stack({ alignContent: Alignment.Bottom }) {
          DnsRecordList({ store: this.store, active: this.shown && this.foreground, reduceMotion: this.reduceMotion,
            outerControlsVisible: this.hasActiveFilters || this.hasStatusContent,
            onOpen: (id: string): void => { this.openDetails(id); },
            onActions: (record: DiagnosticDnsRecord): void => { this.openRowActions(record); } })
            .width('100%').height('100%')
          if (this.store.visibleRecords === 0) {
            Scroll() {
              EmptyState({ kind: this.emptyKind, title: this.emptyTitle, hint: this.emptyHint,
                actionLabel: this.emptyAction, onAction: (): void => { this.store.retry(); } })
            }
            .width('100%').height('100%')
            .clipContent(ContentClipMode.SAFE_AREA)
            .transition(this.reduceMotion ? TransitionEffect.IDENTITY : this.emptyTransition)
          }
          // 恢复跟随会刷新 store.version，DnsRecordList 据此滚回首项，这里不用直接操作列表。
          LatestPill({
            shown: !this.store.following,
            label: $r('app.string.diagnostics_latest'),
            inspectorId: 'dns-follow',
            reduceMotion: this.reduceMotion,
            onPress: (): void => { this.store.setFollowing(true); }
          })
        }
        .layoutWeight(1).width('100%')
        Column().bindSheet($$this.detailsShown, this.DetailSheet, adaptiveSheet({
          scrollSizeMode: ScrollSizeMode.CONTINUOUS,
          height: SheetSize.FIT_CONTENT, systemMaterial: this.appStyle.sheetMaterial(), showClose: false,
          onWillAppear: (): void => { this.detailOpen = true; },
          onDisappear: (): void => { this.detailOpen = false; this.store.select(''); }
        }))
        Column().bindSheet($$this.actionsShown, this.ActionSheetContent, adaptiveSheet({
          scrollSizeMode: ScrollSizeMode.CONTINUOUS,
          height: SheetSize.FIT_CONTENT,
          systemMaterial: this.appStyle.sheetMaterial(), showClose: false,
          onWillAppear: (): void => { this.actionOpen = true; },
          onDisappear: (): void => { this.actionOpen = false; this.actionRecord = undefined; }
        }))
      }
    }
  }
}
