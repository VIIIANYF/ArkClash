import { common } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { Connection, connection } from '../../client/Connection';
import { ControllerSocket, ControllerSocketState } from '../../client/ControllerSocket';
import { GeneralSettingsState, generalSettingsState } from '../../client/GeneralSettings';
import {
  clearDiagnosticLogs, diagnosticHeader, DiagnosticState, exportDiagnostics, fetchDiagnosticLogSnapshot, LogFrame,
  LogRecord, logStream, LOG_LIMIT, redactLogRecord
} from '../../client/Logs';
import {
  DiagnosticExportSheet, ObjectActionSheet, SheetActionItem, SheetObjectHeader
} from '../../components/ActionSheet';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { CapsuleSeg, CapsuleSegOption } from '../../components/CapsuleSeg';
import { DestinationTitle } from '../../components/DestinationTitle';
import {
  HEADER_MENU_FONT, HEADER_MENU_RADIUS, HEADER_MENU_SUB_MODE, HEADER_MENU_WIDTH, HEADER_SUB_MENU_WIDTH,
  HeaderMoreButton, headerMenuCheckMark
} from '../../components/HeaderMenu';
import { HeaderSearch } from '../../components/HeaderSearch';
import { EmptyState } from '../../components/EmptyState';
import { KeyedListSource } from '../../components/KeyedListSource';
import { uiResourceText } from '../../components/ResourceText';
import { ScrollControls } from '../../components/ScrollControls';
import { ScrollDestination } from '../../components/ScrollDestination';
import { HEADER_GAP, PAGE_GUTTER } from '../../components/Theme';
import {
  AppEvent, clearEventLog, CoreCrashReport, EVENT_READ_LIMIT, flushEventLog, readCoreCrashes, readEventLog,
  redactAppEvent, redactDiagnosticLines, sanitizeDiagnosticText
} from '../../shared/EventLog';
import { GeneralSettings, GENERAL_LEVELS } from '../../shared/GeneralSettings';
import { LatestPill } from './LatestPill';
import { appEventRecords } from './LogEvents';
import { LogHistory, LogListRow } from './LogHistory';
import { logCopyText, logLevelLabel, logSummaryLabel } from './LogLabels';
import { logLevelLetter, LogRecordDetails, LogRecordItem } from './LogRecordView';
import { RecordActionMenu, RecordMenuOption, RecordMenuState } from './RecordFilters';
import { RECORD_LIST_ANIMATION, recordListTransition, RecordListViewport } from './RecordList';
import { menuIcon } from '../../components/MenuIcon';

const LOG_SEGMENT_LEVELS: string[] = ['', 'error', 'warning', 'info'];
const LOG_GAP_TOAST_COOLDOWN_MS = 15000;
// 连接状态连续变化时合并为一次重读，单次最多读 6 个 64 KiB 文件。
const EVENT_RELOAD_DELAY_MS = 400;
// core = 内核实时日志（经 controller），events = 落盘运行事件（内核未运行时也可读）。
type LogView = 'core' | 'events';

interface CachedLogsState {
  bootId: string;
  redacted: boolean;
  records: LogRecord[];
  dropped: number;
}

let cachedLogsState: CachedLogsState | undefined = undefined;
// 本进程内记住用户上次手动选的视图；没选过时按内核是否就绪决定。
let chosenLogView: LogView | undefined = undefined;

function cloneGeneralSettings(saved: GeneralSettings): GeneralSettings {
  return {
    revision: saved.revision,
    ports: saved.ports,
    authentication: saved.authentication,
    controllerSecret: saved.controllerSecret,
    controllerFromProfile: saved.controllerFromProfile,
    userAgent: saved.userAgent,
    userAgents: saved.userAgents,
    appendSystemDns: saved.appendSystemDns,
    hosts: saved.hosts,
    delayTimeout: saved.delayTimeout,
    closeConnections: saved.closeConnections,
    logLevel: saved.logLevel,
    captureLogs: saved.captureLogs,
    redactLogs: saved.redactLogs,
    coreOverrides: saved.coreOverrides
  };
}

@ComponentV2
export struct LogsPage {
  @Param foreground: boolean = false;
  @Param reduceMotion: boolean = true;
  @Param initialView: string = '';
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private conn: Connection = connection;
  @Local private settings: GeneralSettingsState = generalSettingsState;
  @Local private shown: boolean = false;
  @Local private streamState: ControllerSocketState = 'closed';
  @Local private searchShown: boolean = false;
  @Local private query: string = '';
  @Local private levelFilters: string[] = [];
  @Local private expandedKeys: string[] = [];
  @Local private paused: boolean = false;
  @Local private pending: number = 0;
  @Local private animatedBatch: number = 0;
  @Local private isExporting: boolean = false;
  @Local private isClearing: boolean = false;
  @Local private isUpdatingSettings: boolean = false;
  @Local private detailsShown: boolean = false;
  @Local private selected?: LogListRow;
  @Local private actionsShown: boolean = false;
  @Local private actionRow?: LogListRow;
  @Local private exportShown: boolean = false;
  @Local private shownCount: number = 0;
  @Local private recordCount: number = 0;
  @Local private logView: LogView = 'core';
  @Local private eventsLoaded: boolean = false;
  @Local private menuState: RecordMenuState = new RecordMenuState();
  private socket?: ControllerSocket;
  private boot: string = '';
  private session: string = '';
  private seq: number = 0;
  private eventLoadSeq: number = 0;
  private eventReloadTimer: number = -1;
  // 上次读取时的脱敏开关；变化后要整份重建，否则按 id 复用的旧行仍是旧文本。
  private eventRedaction: boolean = false;
  // 内核日志行按哪种开关状态显示。切换后重新订阅，从内核环形缓冲的快照按新状态重建列表。
  private coreRedaction: boolean = false;
  private seenDropped: number = -1;
  private gapToastAt: number = 0;
  private readonly labels: Map<number, string> = new Map<number, string>();
  private readonly history: LogHistory = new LogHistory(LOG_LIMIT, (record: LogRecord): string => this.summary(record));
  private readonly eventHistory: LogHistory =
    new LogHistory(EVENT_READ_LIMIT, (record: LogRecord): string => this.summary(record));
  private readonly viewport: RecordListViewport = new RecordListViewport();
  private readonly arrivalTransition: TransitionEffect = recordListTransition(-8);
  private readonly emptyTransition: TransitionEffect = recordListTransition();
  private detailOpen: boolean = false;
  private actionOpen: boolean = false;
  private exportOpen: boolean = false;
  private pendingExportRedact: boolean | undefined = undefined;
  private followingBeforeDetail: boolean = false;
  private readonly rows: KeyedListSource<LogListRow> = new KeyedListSource<LogListRow>();

  aboutToAppear(): void {
    if (!this.settings.loaded) {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.settings.load(context).catch((): void => {});
    }
    if (this.initialView === 'events' || this.initialView === 'core') {
      this.logView = this.initialView as LogView;
    } else {
      this.logView = chosenLogView ??
        (this.conn.coreReady && (!this.settings.loaded || this.settings.saved.captureLogs) ? 'core' : 'events');
    }
    if (this.settings.saved.captureLogs && this.conn.coreReady && this.conn.bootId !== '' &&
      cachedLogsState !== undefined && cachedLogsState.bootId === this.conn.bootId &&
      cachedLogsState.redacted === (this.settings.saved.redactLogs === true) && cachedLogsState.records.length > 0) {
      this.boot = this.conn.bootId;
      this.coreRedaction = cachedLogsState.redacted;
      this.seenDropped = cachedLogsState.dropped;
      this.history.receive(cachedLogsState.records, 'snapshot', true);
      this.refreshRows(false, false);
    }
  }

  aboutToDisappear(): void {
    this.shown = false;
    this.sync();
    // 离页销毁后释放模块级日志缓存与列表行，重进日志页时由内核环形缓冲重新下发快照。
    cachedLogsState = undefined;
    this.labels.clear();
    this.selected = undefined;
    this.actionRow = undefined;
    this.history.clear();
    this.eventHistory.clear();
    this.rows.replace([]);
  }

  @Computed
  get active(): boolean {
    return this.shown && this.foreground;
  }

  @Computed
  get hasFilters(): boolean {
    return this.levelFilters.length > 0;
  }

  @Computed
  get canClear(): boolean {
    if (this.isClearing || this.recordCount === 0) { return false; }
    if (this.logView === 'events') { return true; }
    return this.settings.saved.captureLogs && this.conn.coreReady && this.conn.bootId !== '';
  }

  @Computed
  get viewTitle(): ResourceStr {
    return this.logView === 'events' ? $r('app.string.logs_view_events') : $r('app.string.logs_view_core');
  }

  private currentHistory(): LogHistory {
    return this.logView === 'events' ? this.eventHistory : this.history;
  }

  private emptyTitle(): ResourceStr {
    if (this.logView === 'events') {
      if (!this.eventsLoaded) { return ''; }
      return this.recordCount > 0 ? $r('app.string.logs_no_matches') : $r('app.string.logs_events_empty');
    }
    if (!this.conn.coreReady) { return $r('app.string.logs_core_offline'); }
    if (!this.settings.saved.captureLogs) { return $r('app.string.logs_capture_off'); }
    if (this.settings.saved.logLevel === 'silent') { return $r('app.string.logs_silent'); }
    if (!this.conn.coreReady || this.streamState === 'failed' || this.streamState === 'retrying') {
      return $r('app.string.logs_disconnected');
    }
    if (this.streamState === 'connecting') { return $r('app.string.logs_connecting'); }
    if (this.recordCount > 0) { return $r('app.string.logs_no_matches'); }
    return $r('app.string.logs_empty');
  }

  private emptyHint(): ResourceStr {
    if (this.logView === 'events') {
      if (!this.eventsLoaded) { return ''; }
      return this.recordCount > 0 ? $r('app.string.diagnostics_adjust_filters') : $r('app.string.logs_events_hint');
    }
    if (!this.conn.coreReady) { return $r('app.string.logs_core_offline_hint'); }
    if (!this.settings.saved.captureLogs) { return $r('app.string.logs_capture_off_hint'); }
    if (this.settings.saved.logLevel === 'silent') { return $r('app.string.logs_silent_hint'); }
    if (!this.conn.coreReady || this.streamState === 'failed' || this.streamState === 'retrying') {
      return $r('app.string.logs_disconnected_hint');
    }
    if (this.streamState === 'connecting') { return ''; }
    if (this.recordCount > 0) { return $r('app.string.diagnostics_adjust_filters'); }
    const levelText = uiResourceText(this.getUIContext(), logLevelLabel(this.settings.saved.logLevel));
    return $r('app.string.logs_empty_hint', levelText);
  }

  private emptyAction(): ResourceStr {
    if (this.logView === 'events') {
      return this.recordCount > 0 && (this.query !== '' || this.levelFilters.length > 0) ?
        $r('app.string.logs_clear_filters') : '';
    }
    if (!this.conn.coreReady) { return $r('app.string.logs_show_events'); }
    if (!this.settings.saved.captureLogs) { return $r('app.string.logs_enable_capture'); }
    if (this.settings.saved.logLevel === 'silent') { return $r('app.string.logs_set_info_level'); }
    if (this.conn.coreReady && this.streamState === 'failed' && this.recordCount === 0) {
      return $r('app.string.action_retry');
    }
    if (this.recordCount > 0 && (this.query !== '' || this.levelFilters.length > 0)) {
      return $r('app.string.logs_clear_filters');
    }
    return '';
  }

  // 宿主状态变化多半伴随新的落盘事件，运行事件视图据此重新读取。
  @Monitor('foreground', 'conn.coreReady', 'conn.bootId', 'conn.error', 'conn.hostState', 'conn.state', 'settings.saved')
  sync(): void {
    if (!this.shown || !this.foreground) {
      this.eventLoadSeq++;
      clearTimeout(this.eventReloadTimer);
      this.eventReloadTimer = -1;
      this.viewport.activate(false);
      this.dismissOverlays();
      this.stop();
      return;
    }
    this.viewport.activate(true);
    if (this.logView === 'events') {
      // 内核日志流只在其视图可见时订阅；切回时从内核环形缓冲的快照恢复。
      this.stop();
      if (!this.eventsLoaded) {
        this.loadEvents();
      } else {
        clearTimeout(this.eventReloadTimer);
        this.eventReloadTimer = setTimeout((): void => {
          this.eventReloadTimer = -1;
          this.loadEvents();
        }, EVENT_RELOAD_DELAY_MS);
      }
      return;
    }
    if (!this.conn.coreReady || this.conn.bootId === '') {
      this.stop();
      return;
    }
    if (!this.settings.saved.captureLogs) {
      cachedLogsState = undefined;
      this.dismissOverlays();
      this.stop();
      this.clear();
      this.boot = '';
      return;
    }
    const redact = this.settings.saved.redactLogs === true;
    if (this.boot !== this.conn.bootId || this.coreRedaction !== redact) {
      if (cachedLogsState !== undefined &&
        (cachedLogsState.bootId !== this.conn.bootId || cachedLogsState.redacted !== redact)) {
        cachedLogsState = undefined;
      }
      this.stop();
      this.clear();
      this.boot = this.conn.bootId;
      this.coreRedaction = redact;
    }
    if (this.socket === undefined) {
      this.socket = logStream(this.boot,
        (frame: LogFrame): void => this.receive(frame),
        (state: ControllerSocketState): void => {
          this.streamState = state;
        });
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.socket.start(context.filesDir);
    }
  }

  private loadEvents(): void {
    const seq = ++this.eventLoadSeq;
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    // 先把本进程尚未落盘的事件写完，刚发生的启动和连接结果才读得到。
    flushEventLog().then((): Promise<AppEvent[]> => readEventLog(context.filesDir)).then((events: AppEvent[]): void => {
      if (seq !== this.eventLoadSeq || this.logView !== 'events' || !this.active) {
        return;
      }
      const redact = this.settings.saved.redactLogs === true;
      if (redact !== this.eventRedaction) {
        this.eventRedaction = redact;
        this.eventHistory.clear();
      }
      const first = !this.eventsLoaded;
      this.eventHistory.receive(appEventRecords(redact ? events.map(redactAppEvent) : events), 'snapshot', false);
      this.eventsLoaded = true;
      this.refreshRows(false, first);
    }).catch((): void => {
      if (seq === this.eventLoadSeq) {
        this.eventsLoaded = true;
        this.refreshRows();
      }
    });
  }

  private openViewMenu(): void {
    if (!this.active || this.detailsShown || this.detailOpen || this.actionsShown ||
      this.actionOpen || this.exportShown || this.exportOpen || this.menuState.shown) {
      return;
    }
    const choices: RecordMenuOption[] = [
      { key: 'core', title: $r('app.string.logs_view_core') },
      { key: 'events', title: $r('app.string.logs_view_events') }
    ];
    this.menuState.open($r('app.string.logs_view_menu'), choices, (choice: string): void => {
      if (choice === 'core' || choice === 'events') {
        this.selectView(choice as LogView);
      }
    });
  }

  private selectView(next: LogView): void {
    chosenLogView = next;
    if (this.logView === next) {
      return;
    }
    this.logView = next;
    this.paused = false;
    this.expandedKeys = [];
    this.history.setFollowing(true);
    this.eventHistory.setFollowing(true);
    this.refreshRows(false, true);
    this.sync();
  }

  private dismissOverlays(): void {
    this.detailsShown = false;
    this.selected = undefined;
    this.actionsShown = false;
    this.actionRow = undefined;
    this.exportShown = false;
    this.pendingExportRedact = undefined;
  }

  private stop(): void {
    this.socket?.stop();
    this.socket = undefined;
    this.session = '';
    this.seq = 0;
  }

  private clear(): void {
    this.labels.clear();
    this.followingBeforeDetail = false;
    this.selected = undefined;
    this.detailsShown = false;
    this.history.clear();
    this.seenDropped = -1;
    this.gapToastAt = 0;
    this.paused = false;
    this.refreshRows();
  }

  private notifyGap(): void {
    const now = Date.now();
    if (now - this.gapToastAt < LOG_GAP_TOAST_COOLDOWN_MS) { return; }
    this.gapToastAt = now;
    this.toast($r('app.string.logs_gap'));
  }

  private summary(record: LogRecord): string {
    const label = logSummaryLabel(record);
    if (typeof label === 'string') { return label; }
    const cached = this.labels.get(label.id);
    if (cached !== undefined) { return cached; }
    const text = uiResourceText(this.getUIContext(), label);
    this.labels.set(label.id, text);
    return text;
  }

  private receive(frame: LogFrame): void {
    const newSession = frame.kind === 'snapshot' && frame.seq === 1 && frame.sessionId !== this.session;
    if (frame.kind === 'snapshot' && frame.seq === 1) {
      const previousDropped = this.seenDropped;
      this.session = frame.sessionId;
      this.seenDropped = frame.dropped;
      if (previousDropped >= 0 && frame.dropped > previousDropped) {
        this.notifyGap();
      }
    } else if (frame.sessionId !== this.session || frame.seq !== this.seq + 1) {
      this.notifyGap();
      this.socket?.fail('log_sequence');
      return;
    } else if (frame.kind === 'reset' && frame.logs.length === 0) {
      this.seenDropped = frame.dropped;
    } else if (frame.dropped > this.seenDropped) {
      const hadBaseline = this.seenDropped >= 0;
      this.seenDropped = frame.dropped;
      if (hadBaseline) {
        this.notifyGap();
      }
    }
    this.seq = frame.seq;
    // 内核按采集时的开关处理新记录；开关打开前采集的旧记录在这里补做，屏幕、复制和导出看到的一致。
    this.history.receive(this.coreRedaction ? frame.logs.map(redactLogRecord) : frame.logs, frame.kind, newSession);
    if (this.boot !== '') {
      cachedLogsState = {
        bootId: this.boot,
        redacted: this.coreRedaction,
        records: this.history.window.latest().map((row: LogListRow): LogRecord => row.record),
        dropped: this.seenDropped
      };
    }
    this.refreshRows(frame.kind === 'delta', newSession);
  }

  private refreshRows(delta: boolean = false, forceTop: boolean = false): void {
    const history = this.currentHistory();
    this.recordCount = history.window.latestCount;
    const filtered = history.filter(this.query, this.levelFilters);
    const animate = delta && this.active && !this.reduceMotion && !this.paused;
    this.animatedBatch = animate ? history.batch : 0;
    this.rows.replace(filtered, animate ? (apply: () => void): void => {
      this.getUIContext().animateTo(RECORD_LIST_ANIMATION, apply);
    } : undefined, delta);
    this.shownCount = filtered.length;
    this.pending = history.pending;
    this.viewport.reconcile<LogListRow>(this.getUIContext(), this.rows, !this.paused, history.window.anchor, forceTop);
  }

  private setPaused(paused: boolean): void {
    if (this.paused === paused) { return; }
    this.paused = paused;
    this.currentHistory().setFollowing(!paused);
    this.refreshRows(false, !paused);
  }

  private backToLatest(): void {
    this.setPaused(false);
  }

  private segmentIndex(): number {
    if (this.levelFilters.length !== 1) { return 0; }
    const idx = LOG_SEGMENT_LEVELS.indexOf(this.levelFilters[0]);
    return idx >= 0 ? idx : 0;
  }

  private segmentOptions(): CapsuleSegOption[] {
    return [
      { key: 'all', label: $r('app.string.records_only_all') },
      { key: 'error', label: $r('app.string.general_log_error') },
      { key: 'warning', label: $r('app.string.general_log_warning') },
      { key: 'info', label: $r('app.string.general_log_info') }
    ];
  }

  private selectSegment(index: number): void {
    const level = LOG_SEGMENT_LEVELS[index] ?? '';
    this.levelFilters = level === '' ? [] : [level];
    this.refreshRows(false, true);
  }

  private toggleLevelFilter(level: string): void {
    if (this.levelFilters.length === 1 && this.levelFilters[0] === level) {
      this.levelFilters = [];
    } else if (LOG_SEGMENT_LEVELS.includes(level)) {
      this.levelFilters = [level];
    } else {
      this.levelFilters = [level];
    }
    this.refreshRows(false, true);
  }

  private toggleExpandRow(row: LogListRow): void {
    if (!this.active) { return; }
    const exists = this.expandedKeys.includes(row.key);
    const apply = (): void => {
      this.expandedKeys = exists ?
        this.expandedKeys.filter((item: string): boolean => item !== row.key) :
        [...this.expandedKeys, row.key];
    };
    if (!this.reduceMotion) {
      this.getUIContext().animateTo({ duration: 200, curve: Curve.EaseOut }, apply);
    } else {
      apply();
    }
  }

  private openRowActions(row: LogListRow): void {
    if (!this.active || this.detailsShown || this.detailOpen || this.actionsShown || this.actionOpen ||
      this.exportShown || this.exportOpen) {
      return;
    }
    this.actionRow = row;
    this.actionsShown = true;
  }

  private logActionHeader(row: LogListRow): SheetObjectHeader {
    const level = row.record.level;
    const tint: 'brand' | 'error' | 'warning' | 'neutral' = level === 'error' ? 'error' :
      (level === 'warning' ? 'warning' : (level === 'info' ? 'brand' : 'neutral'));
    return {
      badgeText: logLevelLetter(level),
      badgeTint: tint,
      title: row.record.message || row.summary,
      subtitle: row.clock
    };
  }

  private logActionItems(row: LogListRow): SheetActionItem[] {
    const items: SheetActionItem[] = [
      { key: 'copy', label: $r('app.string.records_log_copy_line'), icon: $r('sys.symbol.rectangle_on_rectangle') }
    ];
    if ((row.record.tag ?? '') !== '' || (row.record.source ?? '') !== '') {
      items.push({ key: 'sameSource', label: $r('app.string.records_log_same_source'),
        icon: $r('sys.symbol.magnifyingglass') });
    }
    items.push({ key: 'detail', label: $r('app.string.logs_detail'), icon: $r('sys.symbol.info_circle') });
    return items;
  }

  private handleLogAction(key: string): void {
    const row = this.actionRow;
    this.actionsShown = false;
    if (row === undefined) { return; }
    if (key === 'copy') {
      this.copyText(logCopyText(row.record, row.summary));
    } else if (key === 'sameSource') {
      const token = (row.record.tag ?? '') !== '' ? `[${row.record.tag}]` : (row.record.source ?? '');
      if (token !== '') {
        this.query = token;
        this.searchShown = true;
        this.refreshRows(false, true);
      }
    } else if (key === 'detail') {
      this.openDetails(row);
    }
  }

  private openDetails(row: LogListRow): void {
    if (!this.active || this.detailsShown || this.detailOpen || this.exportShown || this.exportOpen) {
      return;
    }
    this.followingBeforeDetail = !this.paused;
    if (!this.paused) { this.setPaused(true); }
    this.selected = row;
    this.detailsShown = true;
  }

  private closeDetails(): void {
    this.detailOpen = false;
    this.selected = undefined;
    if (this.followingBeforeDetail && this.paused && this.pending === 0 && this.active) {
      this.setPaused(false);
    }
    this.followingBeforeDetail = false;
  }

  // 关联号写在每条事件的正文里（run=xxx），用搜索即可筛出同一次启动在三方的全部事件。
  private showRun(run: string): void {
    if (run === '') { return; }
    this.detailsShown = false;
    this.query = `run=${run}`;
    this.searchShown = true;
    this.refreshRows(false, true);
  }

  private toast(message: ResourceStr): void {
    if (this.active) {
      this.getUIContext().getPromptAction().showToast({ message: message });
    }
  }

  private async copyText(text: string): Promise<void> {
    if (text === '' || !this.active) { return; }
    let message: Resource = $r('app.string.diagnostics_copied');
    try {
      await pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text));
    } catch (_error) {
      message = $r('app.string.diagnostics_copy_failed');
    }
    this.toast(message);
  }

  private async copySelected(): Promise<void> {
    const row = this.selected;
    if (row === undefined) { return; }
    // 列表行已按开关处理，复制的就是屏幕上看到的内容。
    await this.copyText(logCopyText(row.record, row.summary));
  }

  // 导出会离开应用沙箱，每次由用户明确选择是否脱敏，不跟随屏幕显示的开关（ADR-0047）。
  private openExportMenu(): void {
    if (!this.active || this.isExporting || this.menuState.shown || this.detailsShown || this.detailOpen ||
      this.actionsShown || this.actionOpen || this.exportShown || this.exportOpen) {
      return;
    }
    this.pendingExportRedact = undefined;
    this.exportShown = true;
  }

  private finishExportSheet(): void {
    this.exportOpen = false;
    const redact = this.pendingExportRedact;
    this.pendingExportRedact = undefined;
    if (redact !== undefined) {
      this.saveFile(redact);
    }
  }

  private async saveFile(redact: boolean): Promise<void> {
    if (this.isExporting) { return; }
    this.isExporting = true;
    // 导出未过滤的完整快照：优先取当前页面已收到的内核日志，为空时按需向运行中的核心拉取缓冲快照。
    const state: DiagnosticState = {
      hostState: this.conn.hostState, coreReady: this.conn.coreReady, forward: this.conn.forward,
      vpnCreated: this.conn.vpnCreated, tunAttached: this.conn.tunAttached, coreVersion: this.conn.coreVersion,
      captureLogs: this.settings.saved.captureLogs, logLevel: this.settings.saved.logLevel
    };
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      await flushEventLog();
      const events = await readEventLog(context.filesDir);
      const header = await diagnosticHeader(context, state);
      header.push(`redaction: ${redact ? 'on' : 'off'}`);
      const crashes = (await readCoreCrashes(context.filesDir)).map((crash: CoreCrashReport): CoreCrashReport =>
        redact ? { t: crash.t, name: crash.name, message: sanitizeDiagnosticText(crash.message, '', Number.MAX_SAFE_INTEGER),
          frame: crash.frame, text: redactDiagnosticLines(crash.text) } : crash);
      let snapshot = this.history.window.latest().map((row: LogListRow): LogRecord => row.record);
      if (snapshot.length === 0 && this.conn.coreReady && this.settings.saved.captureLogs) {
        snapshot = await fetchDiagnosticLogSnapshot(context.filesDir, this.conn.bootId);
      }
      const coreLogs = redact ? snapshot.map(redactLogRecord) : snapshot;
      if (await exportDiagnostics(context, header, redact ? events.map(redactAppEvent) : events, coreLogs, crashes)) {
        this.toast($r('app.string.logs_exported'));
      }
    } catch (_error) {
      this.toast($r('app.string.logs_export_failed'));
    } finally {
      this.isExporting = false;
    }
  }

  private async clearCoreLogs(): Promise<void> {
    if (!this.canClear) { return; }
    this.isClearing = true;
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      if (this.logView === 'events') {
        await clearEventLog(context.filesDir);
        this.eventHistory.clear();
        this.refreshRows(false, true);
        this.loadEvents();
      } else {
        const bootId = this.conn.bootId;
        if (bootId === '') { return; }
        await clearDiagnosticLogs(context.filesDir, bootId);
      }
      this.toast($r('app.string.logs_cleared'));
    } catch (_error) {
      this.toast($r('app.string.logs_clear_failed'));
    } finally {
      this.isClearing = false;
    }
  }

  private async updateLogSettings(capture: boolean, level?: string, redact?: boolean): Promise<void> {
    if (this.isUpdatingSettings) { return; }
    this.isUpdatingSettings = true;
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      if (!this.settings.loaded) {
        await this.settings.load(context);
      }
      const draft = cloneGeneralSettings(this.settings.saved);
      draft.captureLogs = capture;
      if (level !== undefined) { draft.logLevel = level; }
      if (redact !== undefined) { draft.redactLogs = redact; }
      await this.settings.save(context, draft);
      this.toast($r('app.string.general_saved'));
    } catch (_error) {
      this.toast($r('app.string.general_save_failed'));
    } finally {
      this.isUpdatingSettings = false;
    }
  }

  private handleEmptyAction(): void {
    if (this.logView === 'events') {
      if (this.recordCount > 0) {
        this.query = '';
        this.levelFilters = [];
        this.searchShown = false;
        this.refreshRows(false, true);
      }
      return;
    }
    if (!this.conn.coreReady) {
      this.selectView('events');
      return;
    }
    if (!this.settings.saved.captureLogs) {
      const nextLevel = this.settings.saved.logLevel === 'silent' ? 'info' : undefined;
      this.updateLogSettings(true, nextLevel);
      return;
    }
    if (this.settings.saved.logLevel === 'silent') {
      this.updateLogSettings(true, 'info');
      return;
    }
    if (this.conn.coreReady && this.streamState === 'failed' && this.recordCount === 0) {
      this.stop();
      this.sync();
      return;
    }
    if (this.recordCount > 0) {
      this.query = '';
      this.levelFilters = [];
      this.searchShown = false;
      this.refreshRows(false, true);
    }
  }

  @Builder
  Header() {
    DestinationTitle({ titleText: this.viewTitle, selectable: true, onSelect: (): void => { this.openViewMenu(); } })
  }

  private searchAvailable(): boolean {
    return this.logView === 'events' || this.settings.saved.captureLogs;
  }

  @Builder
  SearchHeading() {
    // 搜索圆键原地向左伸展到返回键旁，盖住标题；标题栏高度、级别条件和列表都不动。
    HeaderSearch({
      title: (): void => this.Header(),
      open: this.searchAvailable() && (this.searchShown || this.query !== ''),
      query: this.query,
      placeholder: $r('app.string.logs_search'),
      searchLabel: $r('app.string.logs_search'),
      clearLabel: $r('app.string.header_search_clear'),
      closeLabel: $r('app.string.header_search_close'),
      matchCount: this.query.trim() !== '' ? this.shownCount : -1,
      leadingGap: HEADER_GAP,
      trailingGap: HEADER_GAP,
      available: this.searchAvailable(),
      motionEnabled: !this.reduceMotion,
      onOpen: (): void => { this.searchShown = true; },
      onClose: (): void => { this.closeSearch(); },
      onQuery: (text: string): void => {
        this.query = text;
        this.refreshRows(false, true);
      }
    })
  }

  private closeSearch(): void {
    this.searchShown = false;
    if (this.query !== '') {
      this.query = '';
      this.refreshRows(false, true);
    }
  }

  // 系统返回：搜索开着时先收起搜索。
  private closeSearchOnBack(): boolean {
    if (!this.searchShown && this.query === '') {
      return false;
    }
    this.closeSearch();
    return true;
  }

  @Builder
  LevelSubmenu() {
    Menu() {
      ForEach(GENERAL_LEVELS, (level: string) => {
        MenuItem({
          content: logLevelLabel(level),
          symbolEndIcon: headerMenuCheckMark(this.settings.saved.logLevel === level, this.appStyle.palette.brand)
        })
          .accessibilitySelected(this.settings.saved.logLevel === level)
          .enabled(!this.isUpdatingSettings)
          .onClick((): void => {
            if (this.settings.saved.logLevel !== level) {
              this.updateLogSettings(this.settings.saved.captureLogs, level);
            }
          })
      }, (level: string): string => level)
    }
    .font(HEADER_MENU_FONT)
    .width(HEADER_SUB_MENU_WIDTH)
    .radius(HEADER_MENU_RADIUS)
  }

  @Builder
  MoreMenu() {
    Menu() {
      MenuItem({
        content: this.paused ? $r('app.string.records_log_resume') : $r('app.string.records_log_pause'),
        startIcon: menuIcon(this.paused ? $r('sys.symbol.play') : $r('sys.symbol.pause'))
      })
        .onClick((): void => { this.setPaused(!this.paused); })
      MenuItem({
        content: $r('app.string.logs_level_menu'),
        labelInfo: logLevelLabel(this.settings.saved.logLevel),
        startIcon: menuIcon($r('sys.symbol.slider_horizontal_2')),
        builder: this.LevelSubmenu
      })
      MenuItem({
        content: $r('app.string.general_capture_logs'),
        startIcon: menuIcon($r('sys.symbol.waveform_path_ecg_square')),
        symbolEndIcon: headerMenuCheckMark(this.settings.saved.captureLogs, this.appStyle.palette.brand)
      })
        .accessibilitySelected(this.settings.saved.captureLogs)
        .enabled(!this.isUpdatingSettings)
        .onClick((): void => { this.updateLogSettings(!this.settings.saved.captureLogs); })
      MenuItem({
        content: $r('app.string.logs_redact'),
        startIcon: menuIcon($r('sys.symbol.eye_slash')),
        symbolEndIcon: headerMenuCheckMark(this.settings.saved.redactLogs === true, this.appStyle.palette.brand)
      })
        .accessibilitySelected(this.settings.saved.redactLogs === true)
        .enabled(!this.isUpdatingSettings)
        .onClick((): void => {
          this.updateLogSettings(this.settings.saved.captureLogs, undefined, this.settings.saved.redactLogs !== true);
        })
      MenuItem({
        content: $r('app.string.logs_export_diagnostics'),
        startIcon: menuIcon($r('sys.symbol.arrow_down_to_line'))
      })
        .enabled(!this.isExporting)
        .onClick((): void => { this.openExportMenu(); })
      MenuItemGroup() {
        MenuItem({
          content: $r('app.string.logs_clear'),
          startIcon: menuIcon($r('sys.symbol.trash'), true)
        })
          .contentFontColor($r('app.color.status_error'))
          .enabled(this.canClear)
          .onClick((): void => { this.clearCoreLogs(); })
      }
    }
    .font(HEADER_MENU_FONT)
    .width(HEADER_MENU_WIDTH)
    .radius(HEADER_MENU_RADIUS)
    .subMenuExpandingMode(HEADER_MENU_SUB_MODE)
  }

  @Builder
  Actions() {
    Row({ space: HEADER_GAP }) {
      HeaderMoreButton({
        menu: (): void => this.MoreMenu(),
        label: $r('app.string.diagnostics_more'),
        inspectorId: 'logs-more',
        motionEnabled: !this.reduceMotion
      })
    }
    .height('100%')
    .alignItems(VerticalAlign.Center)
    .padding({ right: PAGE_GUTTER })
  }

  @Builder
  DetailSheet() {
    if (this.selected !== undefined) {
      LogRecordDetails({
        row: this.selected,
        onCopy: (): void => { this.copySelected(); },
        onCopyValue: (text: string): void => { this.copyText(text); },
        onShowRun: (run: string): void => { this.showRun(run); }
      })
    }
  }

  @Builder
  ActionSheetContent() {
    if (this.actionRow !== undefined) {
      ObjectActionSheet({
        header: this.logActionHeader(this.actionRow),
        actions: this.logActionItems(this.actionRow),
        onAction: (key: string): void => { this.handleLogAction(key); }
      })
    }
  }

  @Builder
  ExportSheetContent() {
    DiagnosticExportSheet({
      onSelect: (redact: boolean): void => {
        this.pendingExportRedact = redact;
        this.exportShown = false;
      }
    })
  }

  @Builder
  LogControls() {
    Column({ space: 6 }) {
      Row() {
        CapsuleSeg({
          options: this.segmentOptions(),
          selectedIndex: this.segmentIndex(),
          reduceMotion: this.reduceMotion,
          onSelect: (index: number): void => { this.selectSegment(index); }
        })
      }
      .width('100%')
      .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 4, bottom: 6 })

      if (this.logView === 'core' && this.settings.saved.captureLogs && this.recordCount > 0 &&
        (!this.conn.coreReady || this.streamState === 'failed' || this.streamState === 'retrying')) {
        Row({ space: 8 }) {
          Text($r('app.string.logs_disconnected'))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(13)
            .fontColor($r('sys.color.font_secondary'))
            .layoutWeight(1)
          if (this.conn.coreReady && (this.streamState === 'failed' || this.streamState === 'closed')) {
            Button($r('app.string.action_retry'))
              .fontFamily(this.appStyle.fontFamily)
              .buttonStyle(ButtonStyleMode.NORMAL)
              .onClick((): void => { this.stop(); this.sync(); })
          }
        }
        .width('100%')
        .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 2, bottom: 4 })
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  build() {
    ScrollDestination({
      heading: (): void => this.SearchHeading(),
      actions: (): void => this.Actions(),
      handleBack: (): boolean => this.closeSearchOnBack(),
      pageShown: (_reason: VisibilityChangeReason): void => { this.shown = true; this.sync(); },
      pageHidden: (_reason: VisibilityChangeReason): void => { this.shown = false; this.sync(); }
    }) {
      ScrollControls({ controls: (): void => this.LogControls() }) {
        Stack({ alignContent: Alignment.Bottom }) {
          List({ scroller: this.viewport.scroller, space: 8 }) {
            LazyForEach(this.rows, (row: LogListRow) => {
              ListItem() {
                LogRecordItem({
                  row: row,
                  active: this.active,
                  expanded: this.expandedKeys.includes(row.key),
                  reduceMotion: this.reduceMotion,
                  onOpen: (): void => this.toggleExpandRow(row),
                  onActions: (): void => this.openRowActions(row),
                  onFilterLevel: (level: string): void => this.toggleLevelFilter(level)
                })
              }
              .width('100%')
              .transition(this.animatedBatch === row.batch && !this.reduceMotion ?
                this.arrivalTransition : TransitionEffect.IDENTITY)
            }, (row: LogListRow): string => row.key)
          }
          .height('100%')
          .width('100%')
          .cachedCount(3, true)
          .contentStartOffset(8)
          .contentEndOffset(16)
          .clipContent(ContentClipMode.SAFE_AREA)
          .edgeEffect(EdgeEffect.Spring)
          .scrollBar(BarState.Auto)
          .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER })
          .maintainVisibleContentPosition(this.paused)
          .onAppear((): void => { this.viewport.bind(this.active); })
          .onDisAppear((): void => this.viewport.release())
          .onScrollIndex((first: number, last: number): void => {
            this.viewport.capture<LogListRow>(this.rows, first, last,
              (key: string): void => { this.currentHistory().window.anchor = key; });
          })
          .onDidScroll((): void => {
            this.viewport.captureCurrent<LogListRow>(this.rows,
              (key: string): void => { this.currentHistory().window.anchor = key; });
          })
          .onWillScroll((offset: number, _state: ScrollState, source: ScrollSource): void => {
            if (this.viewport.isUserAway(offset, source) && !this.paused) {
              this.viewport.pauseForUser();
              this.setPaused(true);
            }
          })

          if (this.shownCount === 0 && (this.logView === 'core' || this.eventsLoaded)) {
            Scroll() {
              EmptyState({
                icon: $r('sys.symbol.doc_text'),
                title: this.emptyTitle(),
                hint: this.emptyHint(),
                actionLabel: this.emptyAction(),
                onAction: (): void => this.handleEmptyAction()
              })
            }
            .width('100%')
            .height('100%')
            .clipContent(ContentClipMode.SAFE_AREA)
            .transition(this.reduceMotion ? TransitionEffect.IDENTITY : this.emptyTransition)
          }

          LatestPill({
            shown: this.paused && this.recordCount > 0,
            label: this.pending > 0 ? $r('app.string.logs_view_new', this.pending) : $r('app.string.logs_latest'),
            inspectorId: 'logs-follow',
            reduceMotion: this.reduceMotion,
            onPress: (): void => this.backToLatest()
          })
        }
        .layoutWeight(1)
        .width('100%')

        RecordActionMenu({ menuState: this.menuState })
        Column().bindSheet($$this.exportShown, this.ExportSheetContent, {
          scrollSizeMode: ScrollSizeMode.CONTINUOUS,
          height: SheetSize.FIT_CONTENT,
          preferType: SheetType.BOTTOM,
          showClose: false,
          systemMaterial: this.appStyle.sheetMaterial(),
          backgroundColor: this.appStyle.palette.pageBackground,
          onWillAppear: (): void => { this.exportOpen = true; },
          onDisappear: (): void => { this.finishExportSheet(); }
        })
        Column().bindSheet($$this.actionsShown, this.ActionSheetContent, {
          scrollSizeMode: ScrollSizeMode.CONTINUOUS,
          height: SheetSize.FIT_CONTENT,
          preferType: SheetType.BOTTOM,
          systemMaterial: this.appStyle.sheetMaterial(),
          showClose: false,
          onWillAppear: (): void => { this.actionOpen = true; },
          onDisappear: (): void => { this.actionOpen = false; this.actionRow = undefined; }
        })
        Column().bindSheet($$this.detailsShown, this.DetailSheet, {
          title: { title: $r('app.string.logs_detail') },
          detents: [SheetSize.MEDIUM, SheetSize.LARGE], scrollSizeMode: ScrollSizeMode.CONTINUOUS,
          systemMaterial: this.appStyle.sheetMaterial(), showClose: true,
          onWillAppear: (): void => { this.detailOpen = true; },
          onDisappear: (): void => this.closeDetails()
        })
      }
    }
  }
}
