import { common, Want } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError, pasteboard } from '@kit.BasicServicesKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { i18n } from '@kit.LocalizationKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LengthMetrics } from '@kit.ArkUI';
import { readText, writeTextAsync } from '../shared/Files';
import {
  cleanupSourceEditorSession, createSourceEditorSession, isEmbeddedSourceEditorSupported,
  SOURCE_EDITOR_ABILITY_NAME, SOURCE_EDITOR_PARAM_DIR, SOURCE_EDITOR_PARAM_SESSION, SOURCE_EDITOR_PARAM_SOCKET,
  SOURCE_EDITOR_PARAM_TOKEN, SourceEditorAppearance, SourceEditorCommandAction, SourceEditorIpcServer,
  SourceEditorLanguage, SourceEditorSearchSummary, SourceEditorSessionFiles, SourceEditorWorkerMessage,
  sweepStaleSourceEditorSessions
} from '../shared/SourceEditorBridge';
import { appearanceHex } from './AppearancePalette';
import { AppearanceState, appAppearance } from './AppearanceState';
import { AppGlyph } from './AppGlyph';
import { formatBytes } from './Format';
import { MenuSwitch, headerMenuOptions } from './HeaderMenu';
import { pressEffect, sectionTransition, SETTLE_SPRING, SHEET_CARD_RADIUS } from './SheetParts';
import { SourceCodeWebView, SourceCodeWebViewController } from './SourceCodeWebView';
import { SymbolIcon } from './SymbolIcon';
import { TieredMenu, TieredOption, TieredRow } from './TieredMenu';
import { PAGE_GUTTER } from './Theme';
import { activeSectionForLine, extractYamlSections, utf8ByteLength, YamlSection } from './YamlSourceModel';
import {
  SOURCE_DEFAULT_FONT_INDEX, SOURCE_FONT_SIZES, SOURCE_LINE_HEIGHTS, SOURCE_PREFS_NAME
} from './YamlSourceStyle';

export type SourceCodeLanguage = SourceEditorLanguage;

const DOMAIN = 0x0A11;
const TAG = 'SourceCodeEditor';
const SEARCH_DEBOUNCE_MS = 140;

let editorSearchSeq = 0;

interface EditorToolbarBtn {
  icon: Resource;
  label: Resource;
  available: boolean;
  active?: boolean;
  invoke: () => void;
}

interface SourceCodeEditorHost {
  readText: () => Promise<string>;
  replaceText: (text: string) => Promise<boolean>;
  reloadText: (text: string) => Promise<boolean>;
}

function appearanceRgba(color: number): string {
  const alpha = ((color >>> 24) & 0xFF) / 255;
  const red = (color >>> 16) & 0xFF;
  const green = (color >>> 8) & 0xFF;
  const blue = color & 0xFF;
  return `rgba(${red}, ${green}, ${blue}, ${alpha.toFixed(3)})`;
}

/** 供父容器按需读写或重载源码编辑器内容，避免大文本同步回调阻塞主线程。 */
export class SourceCodeEditorController {
  private host: SourceCodeEditorHost | undefined = undefined;
  private fallbackText: string = '';

  attach(host: SourceCodeEditorHost | undefined, initial: string): void {
    this.host = host;
    this.fallbackText = initial;
  }

  setFallback(text: string): void {
    this.fallbackText = text;
  }

  async readText(): Promise<string> {
    if (this.host === undefined) { return this.fallbackText; }
    return await this.host.readText();
  }

  async replaceText(text: string): Promise<boolean> {
    this.fallbackText = text;
    if (this.host === undefined) { return false; }
    return await this.host.replaceText(text);
  }

  async reloadText(text: string): Promise<boolean> {
    this.fallbackText = text;
    if (this.host === undefined) { return false; }
    return await this.host.reloadText(text);
  }
}

/** 统一的可编辑源码组件：支持多进程嵌入时将 ArkWeb 隔离至独立子进程，关闭即回收；其余设备回退同进程并主动释放。 */
@ComponentV2
export struct SourceCodeEditor {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param initialText: string = '';
  @Param language: SourceCodeLanguage = 'yaml';
  @Param editorEnabled: boolean = true;
  @Param foreground: boolean = true;
  @Param reduceMotion: boolean = false;
  @Param controller: SourceCodeEditorController | undefined = undefined;
  @Event onDirtyChange: (dirty: boolean) => void = (_dirty: boolean): void => {};
  @Event onReadyChange: (ready: boolean) => void = (_ready: boolean): void => {};

  @Local private useEmbedded: boolean = false;
  @Local private embeddedWant: Want | undefined = undefined;
  @Local private inlineInstanceKey: number = 0;
  @Local private ready: boolean = false;
  @Local private webPainted: boolean = false;
  @Local private loadFailed: boolean = false;
  @Local private undoEnabled: boolean = false;
  @Local private redoEnabled: boolean = false;
  @Local private lineCount: number = 0;
  @Local private byteSize: number = 0;
  @Local private sections: YamlSection[] = [];
  @Local private activeSectionIndex: number = -1;

  @Local private fontIndex: number = SOURCE_DEFAULT_FONT_INDEX;
  @Local private wrapLines: boolean = true;
  @Local private showLineNumbers: boolean = true;

  @Local private searchOpen: boolean = false;
  @Local private editorMenuOpen: boolean = false;
  private readonly editorMenu: MenuSwitch = new MenuSwitch();
  @Local private replaceOpen: boolean = false;
  @Local private searchQuery: string = '';
  @Local private appliedQuery: string = '';
  @Local private replaceQuery: string = '';
  @Local private matchTotal: number = 0;
  @Local private matchCurrent: number = -1;
  @Local private matchTruncated: boolean = false;

  private readonly context = this.getUIContext().getHostContext() as common.UIAbilityContext;
  private readonly outlineScroller: Scroller = new Scroller();
  private readonly searchInputId: string = `source_editor_search_${++editorSearchSeq}`;
  private readonly inlineWebController: SourceCodeWebViewController = new SourceCodeWebViewController();

  private settings: preferences.Preferences | undefined = undefined;
  private searchTimer: number = -1;
  private mounted: boolean = false;
  private outlineAppeared: boolean = false;
  private sessionGeneration: number = 0;
  private fileOpSeq: number = 0;
  private pendingText: string = '';
  private ipcServer?: SourceEditorIpcServer;
  private sessionFiles?: SourceEditorSessionFiles;

  aboutToAppear(): void {
    this.mounted = true;
    this.pendingText = this.initialText;
    this.seedInitialMeta(this.initialText);
    this.attachController();
    this.loadPreferences();
    const embedded = isEmbeddedSourceEditorSupported();
    hilog.info(DOMAIN, TAG, 'editor mode embedded=%{public}s', embedded ? 'true' : 'false');
    if (embedded) {
      this.useEmbedded = true;
      this.startEmbeddedSession().catch((): void => {});
    } else {
      this.useEmbedded = false;
    }
  }

  aboutToDisappear(): void {
    this.mounted = false;
    this.outlineAppeared = false;
    this.clearSearchTimer();
    ++this.sessionGeneration;
    this.teardownEmbeddedSession(true);
    this.controller?.attach(undefined, this.pendingText);
  }

  private seedInitialMeta(text: string): void {
    this.byteSize = utf8ByteLength(text);
    this.lineCount = text === '' ? 0 : text.split('\n').length;
    if (this.language === 'yaml') {
      this.sections = extractYamlSections(text);
      this.activeSectionIndex = this.sections.length > 0 && this.sections[0].lineIndex === 0 ? 0 : -1;
    } else {
      if (this.sections.length > 0) { this.sections = []; }
      this.activeSectionIndex = -1;
    }
  }

  private clearSearchTimer(): void {
    if (this.searchTimer !== -1) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
  }

  private currentFontSize(): number {
    return SOURCE_FONT_SIZES[this.fontIndex] ?? SOURCE_FONT_SIZES[SOURCE_DEFAULT_FONT_INDEX];
  }

  private currentLineHeight(): number {
    return SOURCE_LINE_HEIGHTS[this.fontIndex] ?? SOURCE_LINE_HEIGHTS[SOURCE_DEFAULT_FONT_INDEX];
  }

  private attachController(): void {
    const host: SourceCodeEditorHost = {
      readText: (): Promise<string> => this.readDocument(),
      replaceText: (text: string): Promise<boolean> => this.replaceDocument(text),
      reloadText: (text: string): Promise<boolean> => this.reloadDocument(text)
    };
    this.controller?.attach(host, this.pendingText);
  }

  private async loadPreferences(): Promise<void> {
    try {
      this.settings = await preferences.getPreferences(this.context, { name: SOURCE_PREFS_NAME });
      const font = await this.settings.get('font', SOURCE_DEFAULT_FONT_INDEX) as number;
      const wrap = await this.settings.get('wrap', true) as boolean;
      const lineNums = await this.settings.get('lineNumbers', true) as boolean;
      if (!this.mounted) { return; }
      this.fontIndex = SOURCE_FONT_SIZES[font] !== undefined ? font : SOURCE_DEFAULT_FONT_INDEX;
      this.wrapLines = wrap;
      this.showLineNumbers = lineNums;
      this.updateAppearance();
    } catch (_error) {
      this.settings = undefined;
    }
  }

  private async savePreferences(): Promise<void> {
    try {
      await this.settings?.put('font', this.fontIndex);
      await this.settings?.put('wrap', this.wrapLines);
      await this.settings?.put('lineNumbers', this.showLineNumbers);
      await this.settings?.flush();
    } catch (_error) {
      this.toast($r('app.string.script_err_store'));
    }
  }

  private editorAppearance(): SourceEditorAppearance {
    return {
      dark: this.appStyle.isDark,
      surface: appearanceHex(this.appStyle.palette.cardBackground),
      accent: appearanceHex(this.appStyle.palette.brand),
      divider: appearanceRgba(this.appStyle.palette.divider),
      selectionTonal: appearanceRgba(this.appStyle.palette.selectionTonal),
      font: this.currentFontSize(),
      lineHeight: this.currentLineHeight(),
      wrap: this.wrapLines,
      lineNumbers: this.showLineNumbers,
      chinese: i18n.System.getSystemLanguage().startsWith('zh'),
      language: this.language,
      readOnly: false
    };
  }

  private async startEmbeddedSession(): Promise<void> {
    const generation = ++this.sessionGeneration;
    this.teardownEmbeddedSession(true);
    sweepStaleSourceEditorSessions(this.context.cacheDir).catch((): void => {});
    try {
      const files = await createSourceEditorSession(this.context.cacheDir, this.pendingText, {
        appearance: this.editorAppearance(),
        enabled: this.editorEnabled
      });
      if (!this.mounted || generation !== this.sessionGeneration) {
        cleanupSourceEditorSession(files).catch((): void => {});
        return;
      }
      const server = new SourceEditorIpcServer(
        files.socketPath,
        files.token,
        (message: SourceEditorWorkerMessage): void => {
          if (this.mounted && generation === this.sessionGeneration) {
            this.handleWorkerEvent(message);
          }
        },
        (): void => {
          if (this.mounted && generation === this.sessionGeneration) {
            this.handleEmbeddedFault('ipc_disconnected');
          }
        }
      );
      await server.start();
      if (!this.mounted || generation !== this.sessionGeneration) {
        server.close();
        cleanupSourceEditorSession(files).catch((): void => {});
        return;
      }
      this.sessionFiles = files;
      this.ipcServer = server;
      const params: Record<string, Object> = {};
      params[SOURCE_EDITOR_PARAM_SESSION] = files.sessionId;
      params[SOURCE_EDITOR_PARAM_SOCKET] = files.socketPath;
      params[SOURCE_EDITOR_PARAM_DIR] = files.sessionDir;
      params[SOURCE_EDITOR_PARAM_TOKEN] = files.token;
      this.embeddedWant = {
        bundleName: this.context.applicationInfo.name,
        abilityName: SOURCE_EDITOR_ABILITY_NAME,
        parameters: params
      };
    } catch (_error) {
      if (this.mounted && generation === this.sessionGeneration) {
        this.fallbackToInline('session_prepare_failed');
      }
    }
  }

  private teardownEmbeddedSession(notifyWorker: boolean): void {
    const server = this.ipcServer;
    this.ipcServer = undefined;
    if (server !== undefined) {
      if (notifyWorker) {
        server.send({ kind: 'close' });
      }
      server.close();
    }
    const files = this.sessionFiles;
    this.sessionFiles = undefined;
    if (files !== undefined) {
      cleanupSourceEditorSession(files).catch((): void => {});
    }
    this.embeddedWant = undefined;
  }

  private fallbackToInline(reason: string): void {
    hilog.warn(DOMAIN, TAG, 'embedded editor fallback reason=%{public}s', reason);
    this.teardownEmbeddedSession(false);
    this.useEmbedded = false;
    this.ready = false;
    this.webPainted = false;
    this.loadFailed = false;
    this.inlineInstanceKey++;
  }

  private handleEmbeddedFault(reason: string): void {
    if (!this.ready) {
      this.fallbackToInline(reason);
      return;
    }
    hilog.error(DOMAIN, TAG, 'embedded editor fault after ready reason=%{public}s', reason);
    this.teardownEmbeddedSession(false);
    this.ready = false;
    this.loadFailed = true;
    this.onReadyChange(false);
  }

  private handleWorkerEvent(message: SourceEditorWorkerMessage): void {
    if (message.kind === 'ready') {
      const next = Boolean(message.ready);
      this.ready = next;
      this.onReadyChange(next);
      return;
    }
    if (message.kind === 'painted') {
      this.webPainted = true;
      return;
    }
    if (message.kind === 'failed') {
      this.ready = false;
      this.loadFailed = true;
      this.onReadyChange(false);
      return;
    }
    if (message.kind === 'changed') {
      this.handleEditorChanged(Boolean(message.dirty), Boolean(message.undo), Boolean(message.redo));
      return;
    }
    if (message.kind === 'meta') {
      this.handleEditorMeta(message.lines ?? 0, message.bytes ?? 0, message.sectionsJson ?? '[]');
      return;
    }
    if (message.kind === 'scrollLine' && message.lineIndex !== undefined) {
      this.handleEditorScrollLine(message.lineIndex);
    }
  }

  private handleEditorChanged(dirty: boolean, undo: boolean, redo: boolean): void {
    if (!this.mounted) { return; }
    this.undoEnabled = undo;
    this.redoEnabled = redo;
    this.onDirtyChange(dirty);
  }

  private handleEditorMeta(lines: number, bytes: number, sectionsJson: string): void {
    if (!this.mounted) { return; }
    this.lineCount = lines;
    this.byteSize = bytes;
    if (this.language === 'yaml') {
      try {
        const parsed = JSON.parse(sectionsJson) as YamlSection[];
        if (Array.isArray(parsed)) {
          this.sections = parsed;
          if (this.activeSectionIndex >= parsed.length) {
            this.activeSectionIndex = parsed.length - 1;
          }
        }
      } catch (_error) {
        // 保持已有大纲。
      }
    }
  }

  private handleEditorScrollLine(lineIndex: number): void {
    if (!this.mounted || this.sections.length === 0) { return; }
    const next = activeSectionForLine(this.sections, lineIndex);
    if (next !== this.activeSectionIndex) {
      this.activeSectionIndex = next;
      if (next >= 0 && this.outlineAppeared) {
        this.outlineScroller.scrollToIndex(next, !this.reduceMotion, ScrollAlign.AUTO);
      }
    }
  }

  private async reloadDocument(text: string): Promise<boolean> {
    this.pendingText = text;
    this.seedInitialMeta(text);
    if (!this.mounted || !this.ready) { return false; }
    if (this.useEmbedded) {
      const files = this.sessionFiles;
      const server = this.ipcServer;
      if (files === undefined || server === undefined) { return false; }
      const transferFile = `${files.sessionDir}/reload_${++this.fileOpSeq}.txt`;
      try {
        await writeTextAsync(transferFile, text);
        const reply = await server.request({ kind: 'reloadText', file: transferFile });
        return Boolean(reply.ok);
      } catch (_error) {
        try { await fs.unlink(transferFile); } catch (_ignored) {}
        return false;
      }
    }
    return await this.inlineWebController.reloadText(text);
  }

  private async replaceDocument(text: string): Promise<boolean> {
    this.pendingText = text;
    this.seedInitialMeta(text);
    if (!this.mounted || !this.ready) { return false; }
    if (this.useEmbedded) {
      const files = this.sessionFiles;
      const server = this.ipcServer;
      if (files === undefined || server === undefined) { return false; }
      const transferFile = `${files.sessionDir}/replace_${++this.fileOpSeq}.txt`;
      try {
        await writeTextAsync(transferFile, text);
        const reply = await server.request({ kind: 'replaceText', file: transferFile });
        return Boolean(reply.ok);
      } catch (_error) {
        try { await fs.unlink(transferFile); } catch (_ignored) {}
        return false;
      }
    }
    return await this.inlineWebController.replaceText(text);
  }

  private async readDocument(): Promise<string> {
    if (!this.ready) { return this.pendingText; }
    if (this.useEmbedded) {
      const files = this.sessionFiles;
      const server = this.ipcServer;
      if (files === undefined || server === undefined) { return this.pendingText; }
      const transferFile = `${files.sessionDir}/read_${++this.fileOpSeq}.txt`;
      try {
        const reply = await server.request({ kind: 'readText', file: transferFile });
        if (!reply.ok) {
          throw new Error('io');
        }
        const full = await readText(transferFile) ?? '';
        this.pendingText = full;
        return full;
      } finally {
        try { await fs.unlink(transferFile); } catch (_ignored) {}
      }
    }
    const full = await this.inlineWebController.readText();
    this.pendingText = full;
    return full;
  }

  private async readSelection(): Promise<string> {
    if (!this.ready) { return ''; }
    if (this.useEmbedded) {
      const files = this.sessionFiles;
      const server = this.ipcServer;
      if (files === undefined || server === undefined) { return ''; }
      const transferFile = `${files.sessionDir}/sel_${++this.fileOpSeq}.txt`;
      try {
        const reply = await server.request({ kind: 'readSelection', file: transferFile });
        if (!reply.ok) { return ''; }
        return await readText(transferFile) ?? '';
      } finally {
        try { await fs.unlink(transferFile); } catch (_ignored) {}
      }
    }
    return await this.inlineWebController.readSelection();
  }

  @Monitor('appStyle.palette', 'appStyle.dark', 'fontIndex', 'wrapLines', 'showLineNumbers')
  updateAppearance(): void {
    const next = this.editorAppearance();
    if (this.useEmbedded) {
      this.ipcServer?.send({ kind: 'appearance', appearance: next });
      return;
    }
    if (this.ready) {
      this.inlineWebController.applyAppearance(next);
    }
  }

  @Monitor('editorEnabled')
  updateEnabled(): void {
    if (this.useEmbedded) {
      this.ipcServer?.send({ kind: 'enabled', enabled: this.editorEnabled });
    }
  }

  private toast(message: ResourceStr): void {
    if (this.mounted && this.foreground) {
      this.getUIContext().getPromptAction().showToast({ message: message });
    }
  }

  private command(action: SourceEditorCommandAction): void {
    if (!this.ready || !this.editorEnabled) { return; }
    if (this.useEmbedded) {
      this.ipcServer?.send({ kind: 'command', action: action });
      return;
    }
    this.inlineWebController.command(action);
  }

  private jumpToSection(index: number): void {
    if (!this.ready || index < 0 || index >= this.sections.length) { return; }
    this.activeSectionIndex = index;
    const lineIndex = this.sections[index].lineIndex;
    if (this.useEmbedded) {
      this.ipcServer?.send({ kind: 'scrollToLine', lineIndex: lineIndex });
      return;
    }
    this.inlineWebController.scrollToLine(lineIndex);
  }

  private applySearchSummary(summary: SourceEditorSearchSummary | undefined): void {
    if (summary === undefined) {
      this.matchTotal = 0;
      this.matchCurrent = -1;
      this.matchTruncated = false;
      return;
    }
    this.matchTotal = summary.total ?? 0;
    this.matchCurrent = summary.current ?? -1;
    this.matchTruncated = Boolean(summary.truncated);
  }

  private scheduleSearch(): void {
    this.clearSearchTimer();
    const trimmed = this.searchQuery.trim();
    if (trimmed === '') {
      this.executeFind('');
      return;
    }
    this.searchTimer = setTimeout((): void => {
      this.searchTimer = -1;
      if (this.mounted) {
        this.executeFind(this.searchQuery.trim());
      }
    }, SEARCH_DEBOUNCE_MS);
  }

  private async executeFind(query: string): Promise<void> {
    this.appliedQuery = query;
    if (!this.ready) { return; }
    try {
      const summary = this.useEmbedded && this.ipcServer !== undefined ?
        (await this.ipcServer.request({ kind: 'find', query: query })).summary :
        await this.inlineWebController.find(query);
      if (this.mounted && this.appliedQuery === query) {
        this.applySearchSummary(summary);
      }
    } catch (_error) {}
  }

  private async stepMatch(delta: number): Promise<void> {
    this.clearInputFocus();
    if (!this.ready || this.matchTotal === 0) { return; }
    try {
      const summary = this.useEmbedded && this.ipcServer !== undefined ?
        (await this.ipcServer.request({ kind: 'stepMatch', delta: delta })).summary :
        await this.inlineWebController.stepMatch(delta);
      if (this.mounted) {
        this.applySearchSummary(summary);
      }
    } catch (_error) {}
  }

  private async replaceOne(): Promise<void> {
    if (!this.ready || !this.editorEnabled || this.matchTotal === 0) { return; }
    try {
      const summary = this.useEmbedded && this.ipcServer !== undefined ?
        (await this.ipcServer.request({ kind: 'replaceCurrent', value: this.replaceQuery })).summary :
        await this.inlineWebController.replaceCurrent(this.replaceQuery);
      if (this.mounted) {
        this.applySearchSummary(summary);
      }
    } catch (_error) {}
  }

  private async replaceAllMatches(): Promise<void> {
    if (!this.ready || !this.editorEnabled || this.matchTotal === 0) { return; }
    try {
      const count = this.useEmbedded && this.ipcServer !== undefined ?
        ((await this.ipcServer.request({ kind: 'replaceAll', value: this.replaceQuery })).count ?? 0) :
        await this.inlineWebController.replaceAll(this.replaceQuery);
      if (this.mounted && count > 0) {
        this.matchTotal = 0;
        this.matchCurrent = -1;
        this.matchTruncated = false;
        this.toast($r('app.string.source_editor_replaced', `${count}`));
      }
    } catch (_error) {}
  }

  private toggleSearch(): void {
    const opening = !this.searchOpen;
    if (this.reduceMotion) {
      this.searchOpen = opening;
      if (!opening) { this.replaceOpen = false; }
    } else {
      this.getUIContext().animateTo({ curve: SETTLE_SPRING }, (): void => {
        this.searchOpen = opening;
        if (!opening) { this.replaceOpen = false; }
      });
    }
    if (!opening) {
      this.clearSearchTimer();
      this.searchQuery = '';
      this.replaceQuery = '';
      this.executeFind('');
      this.clearInputFocus();
    }
  }

  private toggleReplace(): void {
    const opening = !this.replaceOpen;
    if (this.reduceMotion) {
      this.replaceOpen = opening;
    } else {
      this.getUIContext().animateTo({ curve: SETTLE_SPRING }, (): void => {
        this.replaceOpen = opening;
      });
    }
  }

  private focusSearchInput(): void {
    try {
      this.getUIContext().getFocusController().requestFocus(this.searchInputId);
    } catch (_error) {}
  }

  private clearInputFocus(): void {
    try {
      this.getUIContext().getFocusController().clearFocus();
    } catch (_error) {}
  }

  private async copyText(all: boolean): Promise<void> {
    if (!this.ready || !this.editorEnabled) { return; }
    try {
      const text = all ? await this.readDocument() : await this.readSelection();
      if (text !== '') {
        await pasteboard.getSystemPasteboard().setData(
          pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text));
        this.toast($r('app.string.copied'));
      }
    } catch (_error) {
      this.toast($r('app.string.err_io'));
    }
  }

  private retryWeb(): void {
    this.ready = false;
    this.webPainted = false;
    this.loadFailed = false;
    if (isEmbeddedSourceEditorSupported()) {
      this.useEmbedded = true;
      this.startEmbeddedSession().catch((): void => {});
    } else {
      this.useEmbedded = false;
      this.inlineInstanceKey++;
    }
  }

  private matchCountSummary(): ResourceStr {
    if (this.matchTotal === 0) {
      return $r('app.string.source_viewer_no_matches');
    }
    const suffix = this.matchTruncated ? '+' : '';
    return `${this.matchCurrent + 1}/${this.matchTotal}${suffix}`;
  }

  @Builder
  ToolBtn($$: EditorToolbarBtn) {
    Button({ type: ButtonType.Circle }) {
      SymbolIcon({
        symbol: $$.icon,
        iconSize: 18,
        iconColor: $$.active === true ? this.appStyle.palette.brand : $r('sys.color.icon_primary')
      })
    }
    .width(36)
    .height(36)
    .padding(0)
    .borderRadius(18)
    .buttonStyle(ButtonStyleMode.NORMAL)
    .systemMaterial(this.appStyle.headerMaterial())
    .backgroundColor($$.active === true ?
      this.appStyle.palette.brandSoft : $r('sys.color.comp_background_tertiary'))
    .accessibilityText($$.label)
    .enabled($$.available)
    .onClick((): void => $$.invoke())
  }

  private editorFontOptions(): TieredOption[] {
    return [
      { key: '0', label: $r('app.string.script_font_standard') },
      { key: '1', label: $r('app.string.script_font_large') },
      { key: '2', label: $r('app.string.script_font_extra_large') }
    ];
  }

  private editorMenuRows(): TieredRow[] {
    const rows: TieredRow[] = [];
    if (this.language !== 'rules') {
      rows.push({ key: 'complete', label: $r('app.string.script_complete'), icon: $r('sys.symbol.list_bullet') });
    }
    const fontOptions = this.editorFontOptions();
    rows.push(
      { key: 'selectAll', label: $r('app.string.added_rules_select_all'), icon: $r('sys.symbol.checkmark_circle') },
      { key: 'copySel', label: $r('app.string.script_copy_selection'), icon: $r('sys.symbol.rectangle_on_rectangle') },
      { key: 'copyAll', label: $r('app.string.yaml_copy_all'), icon: $r('sys.symbol.rectangle_on_rectangle') },
      { key: 'wrap', label: $r('app.string.script_editor_wrap'), icon: $r('sys.symbol.doc_text'), checked: this.wrapLines },
      {
        key: 'numbers', label: $r('app.string.source_viewer_line_numbers'), icon: $r('sys.symbol.list_bullet'),
        checked: this.showLineNumbers
      },
      {
        key: 'font', label: $r('app.string.script_editor_font'), icon: $r('sys.symbol.textformat'),
        value: fontOptions[this.fontIndex]?.label ?? $r('app.string.script_font_standard'),
        selected: `${this.fontIndex}`, divider: true, options: fontOptions
      }
    );
    return rows;
  }

  private onEditorMenuRow(key: string): void {
    if (key === 'complete') {
      this.command('complete');
    } else if (key === 'selectAll') {
      this.command('selectAll');
    } else if (key === 'copySel') {
      this.copyText(false);
    } else if (key === 'copyAll') {
      this.copyText(true);
    } else if (key === 'wrap') {
      this.wrapLines = !this.wrapLines;
      this.savePreferences();
    } else if (key === 'numbers') {
      this.showLineNumbers = !this.showLineNumbers;
      this.savePreferences();
    }
  }

  private onEditorMenuOption(row: string, option: string): void {
    if (row !== 'font') { return; }
    const next = Number(option);
    if (Number.isInteger(next) && next >= 0 && next < 3 && next !== this.fontIndex) {
      this.fontIndex = next;
      this.savePreferences();
    }
  }

  @Builder
  EditorMenu() {
    TieredMenu({
      rows: this.editorMenuRows(),
      motionEnabled: !this.reduceMotion,
      onRow: (key: string): void => this.onEditorMenuRow(key),
      onOption: (row: string, option: string): void => this.onEditorMenuOption(row, option),
      onClose: (): void => this.editorMenu.close()
    })
  }

  @Builder
  ActionBar() {
    Row({ space: 6 }) {
      this.ToolBtn({
        icon: $r('sys.symbol.undo'),
        label: $r('app.string.script_undo'),
        available: this.ready && this.undoEnabled && this.editorEnabled,
        invoke: (): void => this.command('undo')
      })
      this.ToolBtn({
        icon: $r('sys.symbol.redo'),
        label: $r('app.string.script_redo'),
        available: this.ready && this.redoEnabled && this.editorEnabled,
        invoke: (): void => this.command('redo')
      })
      if (this.language !== 'rules') {
        this.ToolBtn({
          icon: $r('sys.symbol.list_bullet'),
          label: $r('app.string.script_complete'),
          available: this.ready && this.editorEnabled,
          invoke: (): void => this.command('complete')
        })
      }

      Text($r('app.string.source_viewer_meta', `${this.lineCount}`, formatBytes(this.byteSize)))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(12)
        .fontFeature('"tnum" on')
        .fontColor($r('sys.color.font_secondary'))
        .textAlign(TextAlign.Center)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)

      this.ToolBtn({
        icon: $r('sys.symbol.magnifyingglass'),
        label: $r('app.string.source_viewer_search_action'),
        available: this.ready && this.editorEnabled,
        active: this.searchOpen,
        invoke: (): void => this.toggleSearch()
      })

      Button({ type: ButtonType.Circle }) {
        Stack() {
          AppGlyph({ name: 'more', iconSize: 18 })
        }
        .width('100%')
        .height('100%')
        .backgroundColor(this.editorMenuOpen ? $r('sys.color.interactive_pressed') : Color.Transparent)
      }
      .width(36)
      .height(36)
      .padding(0)
      .borderRadius(18)
      .clip(true)
      .buttonStyle(ButtonStyleMode.NORMAL)
      .systemMaterial(this.appStyle.headerMaterial())
      .backgroundColor($r('sys.color.comp_background_tertiary'))
      .accessibilityText($r('app.string.action_more'))
      .enabled(this.ready && this.editorEnabled)
      .onClick((): void => { this.editorMenu.shown = true; })
      .bindMenu(this.editorMenu.shown, (): void => this.EditorMenu(), headerMenuOptions(!this.reduceMotion, {
        bare: true,
        onOpenChange: (open: boolean): void => { this.editorMenuOpen = open; },
        onDisappear: (): void => { this.editorMenu.shown = false; }
      }))
    }
    .width('100%')
    .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 4, bottom: 8 })
  }

  @Builder
  SearchAndReplaceBar() {
    Column({ space: 8 }) {
      Row({ space: 8 }) {
        Row({ space: 6 }) {
          SymbolIcon({
            symbol: $r('sys.symbol.magnifyingglass'),
            iconSize: 16,
            iconColor: $r('sys.color.font_tertiary')
          })
          TextInput({ text: this.searchQuery, placeholder: $r('app.string.source_viewer_search_hint') })
            .id(this.searchInputId)
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(14)
            .placeholderFont({ size: 14, family: this.appStyle.fontFamily })
            .placeholderColor($r('sys.color.font_tertiary'))
            .fontColor($r('sys.color.font_primary'))
            .caretColor(this.appStyle.palette.brand)
            .backgroundColor(Color.Transparent)
            .padding(0)
            .borderRadius(0)
            .height(40)
            .layoutWeight(1)
            .enterKeyType(EnterKeyType.Search)
            .onChange((text: string): void => {
              this.searchQuery = text;
              this.scheduleSearch();
            })
            .onSubmit((): void => {
              this.clearInputFocus();
              if (this.searchQuery.trim() !== this.appliedQuery) {
                this.executeFind(this.searchQuery.trim());
              } else {
                this.stepMatch(1);
              }
            })
            .onAppear((): void => {
              setTimeout((): void => { this.focusSearchInput(); }, 0);
            })

          if (this.appliedQuery !== '') {
            Text(this.matchCountSummary())
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(12)
              .fontWeight(500)
              .fontFeature('"tnum" on')
              .fontColor(this.matchTotal > 0 ? $r('sys.color.font_secondary') : $r('app.color.status_error'))
              .maxLines(1)
          }

          if (this.searchQuery !== '') {
            Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.TEXTUAL }) {
              SymbolIcon({ symbol: $r('sys.symbol.xmark'), iconSize: 13, iconColor: $r('sys.color.font_secondary') })
            }
            .width(26)
            .height(26)
            .padding(0)
            .backgroundColor(this.appStyle.palette.track)
            .accessibilityText($r('app.string.source_viewer_search_clear'))
            .onClick((): void => {
              this.clearSearchTimer();
              this.searchQuery = '';
              this.executeFind('');
              this.focusSearchInput();
            })
          }

          Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.TEXTUAL }) {
            SymbolIcon({
              symbol: $r('sys.symbol.pencil_line'),
              iconSize: 15,
              iconColor: this.replaceOpen ? this.appStyle.palette.brand : $r('sys.color.font_secondary')
            })
          }
          .width(28)
          .height(28)
          .padding(0)
          .backgroundColor(this.replaceOpen ? this.appStyle.palette.brandSoft : Color.Transparent)
          .accessibilityText($r('app.string.source_editor_toggle_replace'))
          .onClick((): void => { this.toggleReplace(); })
        }
        .layoutWeight(1)
        .height(40)
        .padding({ left: 12, right: 6 })
        .borderRadius(20)
        .backgroundColor(this.appStyle.palette.tileBackground)

        Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.NORMAL }) {
          SymbolIcon({ symbol: $r('sys.symbol.chevron_up'), iconSize: 16, iconColor: $r('sys.color.font_primary') })
        }
        .width(36)
        .height(36)
        .padding(0)
        .enabled(this.matchTotal > 0)
        .accessibilityText($r('app.string.source_viewer_search_prev'))
        .onClick((): void => { this.stepMatch(-1); })

        Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.NORMAL }) {
          SymbolIcon({ symbol: $r('sys.symbol.chevron_down'), iconSize: 16, iconColor: $r('sys.color.font_primary') })
        }
        .width(36)
        .height(36)
        .padding(0)
        .enabled(this.matchTotal > 0)
        .accessibilityText($r('app.string.source_viewer_search_next'))
        .onClick((): void => { this.stepMatch(1); })
      }
      .width('100%')

      if (this.replaceOpen) {
        Row({ space: 8 }) {
          TextInput({ text: this.replaceQuery, placeholder: $r('app.string.source_editor_replace_hint') })
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(14)
            .placeholderFont({ size: 14, family: this.appStyle.fontFamily })
            .placeholderColor($r('sys.color.font_tertiary'))
            .fontColor($r('sys.color.font_primary'))
            .caretColor(this.appStyle.palette.brand)
            .backgroundColor(this.appStyle.palette.tileBackground)
            .borderRadius(18)
            .padding({ left: 14, right: 14 })
            .height(36)
            .layoutWeight(1)
            .onChange((text: string): void => { this.replaceQuery = text; })

          Button({ type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.NORMAL }) {
            Text($r('app.string.source_editor_replace'))
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(13)
              .fontWeight(600)
              .fontColor($r('sys.color.font_primary'))
          }
          .height(36)
          .padding({ left: 12, right: 12 })
          .enabled(this.matchTotal > 0 && this.editorEnabled)
          .onClick((): void => { this.replaceOne(); })

          Button({ type: ButtonType.Capsule }) {
            Text($r('app.string.source_editor_replace_all'))
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(13)
              .fontWeight(600)
              .fontColor(this.appStyle.palette.onBrand)
          }
          .height(36)
          .padding({ left: 12, right: 12 })
          .backgroundColor(this.appStyle.palette.brand)
          .enabled(this.matchTotal > 0 && this.editorEnabled)
          .onClick((): void => { this.replaceAllMatches(); })
        }
        .width('100%')
        .transition(sectionTransition(!this.reduceMotion))
      }
    }
    .width('100%')
    .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, bottom: 10 })
  }

  @Builder
  OutlineBar() {
    List({ space: 6, scroller: this.outlineScroller }) {
      ForEach(this.sections, (section: YamlSection, index: number) => {
        ListItem() {
          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Text(section.key)
              .fontFamily('monospace')
              .fontSize(12)
              .fontWeight(600)
              .fontColor(this.activeSectionIndex === index ?
                this.appStyle.palette.onBrand : $r('sys.color.font_secondary'))
              .maxLines(1)
          }
          .height(30)
          .padding({ left: 11, right: 11 })
          .backgroundColor(this.activeSectionIndex === index ?
            this.appStyle.palette.brand : this.appStyle.palette.cardBackground)
          .clickEffect(pressEffect(!this.reduceMotion))
          .enabled(this.ready)
          .onClick((): void => { this.jumpToSection(index); })
        }
      }, (section: YamlSection, index: number): string => `${index}:${section.key}`)
    }
    .listDirection(Axis.Horizontal)
    .scrollBar(BarState.Off)
    .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(20) })
    .contentStartOffset(PAGE_GUTTER)
    .contentEndOffset(PAGE_GUTTER)
    .width('100%')
    .height(32)
    .margin({ bottom: 10 })
    .onAppear((): void => { this.outlineAppeared = true; })
    .onDisAppear((): void => { this.outlineAppeared = false; })
  }

  build() {
    Column() {
      if (!this.loadFailed) {
        this.ActionBar()

        if (this.searchOpen) {
          Column() {
            this.SearchAndReplaceBar()
          }
          .width('100%')
          .transition(sectionTransition(!this.reduceMotion))
        }

        if (this.language === 'yaml' && this.sections.length > 0) {
          this.OutlineBar()
        }

        Column() {
          Stack() {
            if (this.useEmbedded) {
              if (this.embeddedWant !== undefined) {
                EmbeddedComponent(this.embeddedWant, EmbeddedType.EMBEDDED_UI_EXTENSION)
                  .width('100%')
                  .height('100%')
                  .onError((error: BusinessError): void => {
                    this.handleEmbeddedFault(`embedded_err_${error.code}`);
                  })
                  .onTerminated((_info: TerminationInfo): void => {
                    if (this.mounted) {
                      this.handleEmbeddedFault('embedded_terminated');
                    }
                  })
              }
            } else {
              ForEach([this.inlineInstanceKey], (_key: number) => {
                SourceCodeWebView({
                  initialText: this.pendingText,
                  appearance: this.editorAppearance(),
                  editorEnabled: this.editorEnabled,
                  controller: this.inlineWebController,
                  onReadyChange: (ready: boolean): void => {
                    this.ready = ready;
                    this.onReadyChange(ready);
                  },
                  onPainted: (): void => {
                    this.webPainted = true;
                  },
                  onLoadFailed: (): void => {
                    this.loadFailed = true;
                    this.onReadyChange(false);
                  },
                  onChanged: (dirty: boolean, undo: boolean, redo: boolean): void => {
                    this.handleEditorChanged(dirty, undo, redo);
                  },
                  onMeta: (lines: number, bytes: number, sectionsJson: string): void => {
                    this.handleEditorMeta(lines, bytes, sectionsJson);
                  },
                  onScrollLine: (lineIndex: number): void => {
                    this.handleEditorScrollLine(lineIndex);
                  }
                })
              }, (key: number): string => `inline_${key}`)
            }

            // 遮蔽 ArkWeb 首次绘制前的默认底色，避免入场闪烁。
            if (!this.ready || !this.webPainted) {
              Column() {
                LoadingProgress().width(28).height(28).color(this.appStyle.palette.brand)
              }
              .width('100%')
              .height('100%')
              .justifyContent(FlexAlign.Center)
              .backgroundColor(this.appStyle.palette.cardBackground)
              .hitTestBehavior(HitTestMode.None)
            }
          }
          .width('100%')
          .height('100%')
          .borderRadius(SHEET_CARD_RADIUS)
          .backgroundColor(this.appStyle.palette.cardBackground)
          .border({ width: 0.5, color: this.appStyle.palette.divider })
          .clip(true)
        }
        .width('100%')
        .layoutWeight(1)
        .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, bottom: 16 })
      } else {
        Column({ space: 12 }) {
          Text(this.language === 'javascript' ?
            $r('app.string.script_editor_failed') : $r('app.string.yaml_editor_failed'))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(15)
            .fontColor($r('sys.color.font_secondary'))
          Button($r('app.string.action_retry'))
            .fontFamily(this.appStyle.fontFamily)
            .onClick((): void => this.retryWeb())
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .padding(PAGE_GUTTER)
      }
    }
    .width('100%')
    .layoutWeight(1)
  }
}
