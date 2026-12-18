import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { pasteboard } from '@kit.BasicServicesKit';
import { LengthMetrics } from '@kit.ArkUI';
import { AppearanceState, appAppearance } from './AppearanceState';
import { formatBytes } from './Format';
import { HeaderMoreButton, MenuSwitch } from './HeaderMenu';
import { INTERACTIVE_FRAME_RATE } from './Motion';
import { pressEffect, sectionTransition, SETTLE_SPRING, SHEET_CARD_RADIUS } from './SheetParts';
import { SymbolIcon } from './SymbolIcon';
import { TieredMenu, TieredOption, TieredRow } from './TieredMenu';
import { HEADER_ACTION, HEADER_GAP, PAGE_GUTTER } from './Theme';
import {
  activeSectionForLine, findYamlMatches, parseYamlSourceDocument, YamlSearchMatch, YamlSection, YamlSourceDocument,
  YamlSourceLine, YamlSourceMode
} from './YamlSourceModel';
import {
  SOURCE_DEFAULT_FONT_INDEX, SOURCE_FONT_SIZES, SOURCE_LINE_HEIGHTS, SOURCE_PREFS_NAME, YamlStyledRenderer
} from './YamlSourceStyle';

const COPY_RESET_MS = 1600;
const SEARCH_DEBOUNCE_MS = 140;
const SEARCH_MATCH_LIMIT = 5000;
const SCROLL_TOP_THRESHOLD = 40;
const JUMP_ANIMATION_LINES = 6;
const UNWRAPPED_MAX_WIDTH = 3600;
const UNWRAPPED_MAX_CHARS = 260;
const FONT_OPTIONS: TieredOption[] = [
  { key: '0', label: $r('app.string.script_font_standard') },
  { key: '1', label: $r('app.string.script_font_large') },
  { key: '2', label: $r('app.string.script_font_extra_large') }
];

interface SourceLineJump {
  near: number;
  target: number;
  align: ScrollAlign;
}

const SHEET_NESTED_SCROLL: NestedScrollOptions = {
  scrollForward: NestedScrollMode.PARENT_FIRST,
  scrollBackward: NestedScrollMode.SELF_FIRST
};

let sourceViewerSearchSeq = 0;

@ComponentV2
struct SourceCodeLineRow {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require line: YamlSourceLine;
  @Param @Require renderer: YamlStyledRenderer;
  @Param styleRevision: number = 0;
  @Param codeFontSize: number = SOURCE_FONT_SIZES[SOURCE_DEFAULT_FONT_INDEX];
  @Param codeLineHeight: number = SOURCE_LINE_HEIGHTS[SOURCE_DEFAULT_FONT_INDEX];
  @Param showLineNumbers: boolean = true;
  @Param gutterWidth: number = 42;
  @Param wrapLines: boolean = true;
  @Param searchQuery: string = '';
  @Param activeMatchOffset: number = -1;
  @Param selected: boolean = false;
  @Param fastScroll: boolean = false;
  @Event onSelectLine: (lineIndex: number) => void = (_lineIndex: number): void => {};
  @Event onCopyLine: (line: YamlSourceLine) => void = (_line: YamlSourceLine): void => {};

  private readonly textController: TextController = new TextController();
  private textMounted: boolean = false;
  private appliedSig: string = '';
  private longPressed: boolean = false;

  @Monitor('line', 'styleRevision', 'searchQuery', 'activeMatchOffset', 'fastScroll')
  onContentChanged(): void {
    this.applyStyledText();
  }

  private applyStyledText(): void {
    if (!this.textMounted) { return; }
    const sig = `${this.styleRevision}:${this.line.index}:${this.activeMatchOffset}:${this.searchQuery}`;
    if (sig === this.appliedSig) { return; }
    const defer = this.fastScroll && this.searchQuery === '';
    this.appliedSig = defer ? '' : sig;
    this.textController.setStyledString(this.renderer.styledLine(this.line, this.searchQuery, this.activeMatchOffset, defer));
  }

  private isHighlighted(): boolean {
    return this.selected || this.activeMatchOffset >= 0;
  }

  build() {
    Row() {
      if (this.showLineNumbers) {
        Text(this.line.numberText)
          .width(this.gutterWidth)
          .padding({ left: 8, right: 8, top: 1, bottom: 1 })
          .fontFamily('monospace')
          .fontSize(Math.max(10.5, this.codeFontSize - 2))
          .lineHeight(this.codeLineHeight)
          .fontWeight(this.isHighlighted() ? 600 : 400)
          .fontFeature('"tnum" on')
          .fontColor(this.isHighlighted() ? this.appStyle.palette.brand : $r('sys.color.font_tertiary'))
          .textAlign(TextAlign.End)
          .maxLines(1)
      }
      Text(undefined, { controller: this.textController })
        .layoutWeight(1)
        .padding({ left: this.showLineNumbers ? 10 : 14, right: 14, top: 1, bottom: 1 })
        .border({ width: { left: this.showLineNumbers ? 0.5 : 0 }, color: this.appStyle.palette.divider })
        .wordBreak(this.wrapLines ? WordBreak.BREAK_WORD : WordBreak.NORMAL)
        .maxLines(this.wrapLines ? 200 : 1)
        .textOverflow({ overflow: this.wrapLines ? TextOverflow.None : TextOverflow.Ellipsis })
        .onAppear((): void => {
          this.textMounted = true;
          this.appliedSig = '';
          this.applyStyledText();
        })
        .onDisAppear((): void => {
          this.textMounted = false;
          this.appliedSig = '';
        })
    }
    .width('100%')
    .constraintSize({ minHeight: this.codeLineHeight + 2 })
    .alignItems(VerticalAlign.Top)
    .backgroundColor(this.isHighlighted() ? this.appStyle.palette.selectionTonal : Color.Transparent)
    .onTouch((event: TouchEvent): void => {
      if (event.type === TouchType.Down) {
        this.longPressed = false;
      }
    })
    .onClick((): void => {
      if (!this.longPressed) {
        this.onSelectLine(this.line.index);
      }
    })
    .gesture(LongPressGesture({ repeat: false }).onAction((): void => {
      this.longPressed = true;
      this.onCopyLine(this.line);
    }))
  }
}

/** 通用原生虚拟化只读源码查看器，供配置源文件、运行时配置与规则集预览共用。 */
@ComponentV2
export struct SourceCodeViewer {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param titleText: ResourceStr = '';
  @Param subtitleText: ResourceStr = '';
  @Param @Require sourceText: string;
  @Param mode: YamlSourceMode = 'yaml';
  @Param showHeader: boolean = true;
  @Param noticeText: ResourceStr = '';
  @Param noticeTone: 'neutral' | 'warning' = 'neutral';
  @Param reduceMotion: boolean = false;
  @Event onClose: () => void = (): void => {};

  @Local private document: YamlSourceDocument = parseYamlSourceDocument('');
  @Local private fastScroll: boolean = false;
  private firstVisible: number = 0;
  private lastVisible: number = 0;
  private pendingJump?: SourceLineJump;
  @Local private viewportWidth: number = 0;
  @Local private activeSectionIndex: number = -1;
  @Local private selectedLine: number = -1;

  @Local private searchOpen: boolean = false;
  @Local private searchQuery: string = '';
  @Local private appliedQuery: string = '';
  @Local private matches: YamlSearchMatch[] = [];
  @Local private matchesTruncated: boolean = false;
  @Local private activeMatchIndex: number = -1;

  @Local private showLineNumbers: boolean = true;
  @Local private wrapLines: boolean = true;
  @Local private fontIndex: number = SOURCE_DEFAULT_FONT_INDEX;
  private readonly viewerMenu: MenuSwitch = new MenuSwitch();
  @Local private styleRevision: number = 0;
  @Local private copiedAll: boolean = false;
  @Local private copyTick: number = 0;
  @Local private showScrollTop: boolean = false;

  private readonly renderer: YamlStyledRenderer = new YamlStyledRenderer();
  private readonly listScroller: Scroller = new Scroller();
  private readonly hScroller: Scroller = new Scroller();
  private readonly outlineScroller: Scroller = new Scroller();
  private readonly context = this.getUIContext().getHostContext() as common.UIAbilityContext;
  private readonly searchInputId: string = `source_viewer_search_${++sourceViewerSearchSeq}`;
  private readonly copyEffect: ReplaceSymbolEffect = new ReplaceSymbolEffect(EffectScope.WHOLE);

  private settings: preferences.Preferences | undefined = undefined;
  private searchTimer: number = -1;
  private copyTimer: number = -1;
  private mounted: boolean = false;
  private listAppeared: boolean = false;
  private hScrollerAppeared: boolean = false;
  private outlineAppeared: boolean = false;

  aboutToAppear(): void {
    this.mounted = true;
    this.syncRendererConfig();
    this.parseDocument();
    this.loadPreferences();
  }

  aboutToDisappear(): void {
    this.mounted = false;
    this.listAppeared = false;
    this.hScrollerAppeared = false;
    this.outlineAppeared = false;
    this.clearSearchTimer();
    this.clearCopyTimer();
    this.renderer.clearCache();
  }

  @Monitor('sourceText', 'mode')
  onSourceChanged(): void {
    if (!this.mounted) { return; }
    this.parseDocument();
    this.runSearchNow();
  }

  @Monitor('appStyle.isDark', 'fontIndex')
  onVisualConfigChanged(): void {
    this.syncRendererConfig();
  }

  private clearSearchTimer(): void {
    if (this.searchTimer !== -1) {
      clearTimeout(this.searchTimer);
      this.searchTimer = -1;
    }
  }

  private clearCopyTimer(): void {
    if (this.copyTimer !== -1) {
      clearTimeout(this.copyTimer);
      this.copyTimer = -1;
    }
  }

  private currentFontSize(): number {
    return SOURCE_FONT_SIZES[this.fontIndex] ?? SOURCE_FONT_SIZES[SOURCE_DEFAULT_FONT_INDEX];
  }

  private currentLineHeight(): number {
    return SOURCE_LINE_HEIGHTS[this.fontIndex] ?? SOURCE_LINE_HEIGHTS[SOURCE_DEFAULT_FONT_INDEX];
  }

  private syncRendererConfig(): void {
    if (this.renderer.configure(this.appStyle.isDark, this.currentFontSize(), this.currentLineHeight())) {
      this.styleRevision++;
    }
  }

  private parseDocument(): void {
    const doc = parseYamlSourceDocument(this.sourceText, this.mode);
    this.pendingJump = undefined;
    this.fastScroll = false;
    this.firstVisible = 0;
    this.lastVisible = 0;
    this.document = doc;
    this.selectedLine = -1;
    this.activeSectionIndex = doc.sections.length > 0 && doc.sections[0].lineIndex === 0 ? 0 : -1;
    this.showScrollTop = false;
    this.renderer.clearCache();
    this.styleRevision++;
  }

  private async loadPreferences(): Promise<void> {
    try {
      this.settings = await preferences.getPreferences(this.context, { name: SOURCE_PREFS_NAME });
      const wrap = await this.settings.get('wrap', true) as boolean;
      const lineNums = await this.settings.get('lineNumbers', true) as boolean;
      const font = await this.settings.get('font', SOURCE_DEFAULT_FONT_INDEX) as number;
      if (!this.mounted) { return; }
      this.wrapLines = wrap;
      this.showLineNumbers = lineNums;
      this.fontIndex = SOURCE_FONT_SIZES[font] !== undefined ? font : SOURCE_DEFAULT_FONT_INDEX;
      this.syncRendererConfig();
    } catch (_error) {
      this.settings = undefined;
    }
  }

  private async savePreferences(): Promise<void> {
    try {
      await this.settings?.put('wrap', this.wrapLines);
      await this.settings?.put('lineNumbers', this.showLineNumbers);
      await this.settings?.put('font', this.fontIndex);
      await this.settings?.flush();
    } catch (_error) {
      // 偏好落盘失败不影响当前阅读会话。
    }
  }

  private toast(message: ResourceStr): void {
    if (this.mounted) {
      this.getUIContext().getPromptAction().showToast({ message: message });
    }
  }

  private gutterWidth(): number {
    const charWidth = Math.max(7, (this.currentFontSize() - 2) * 0.65);
    return Math.round(this.document.digitCount * charWidth + 20);
  }

  private unwrappedListWidth(): number {
    const base = this.viewportWidth > 0 ? this.viewportWidth : 320;
    const gutter = this.showLineNumbers ? this.gutterWidth() : 0;
    const estimated = gutter + Math.min(this.document.maxLineLength, UNWRAPPED_MAX_CHARS) * this.currentFontSize() * 0.64 + 36;
    return Math.max(base, Math.min(UNWRAPPED_MAX_WIDTH, Math.ceil(estimated)));
  }

  private scheduleSearch(): void {
    this.clearSearchTimer();
    const raw = this.searchQuery.trim();
    if (raw === '') {
      this.applySearchResult('');
      return;
    }
    this.searchTimer = setTimeout((): void => {
      this.searchTimer = -1;
      if (this.mounted) {
        this.applySearchResult(this.searchQuery.trim());
      }
    }, SEARCH_DEBOUNCE_MS);
  }

  private runSearchNow(): void {
    this.clearSearchTimer();
    this.applySearchResult(this.searchQuery.trim());
  }

  private applySearchResult(query: string): void {
    const lower = query.toLowerCase();
    this.appliedQuery = lower;
    if (lower === '') {
      if (this.matches.length > 0) { this.matches = []; }
      this.matchesTruncated = false;
      this.activeMatchIndex = -1;
      return;
    }
    const result = findYamlMatches(this.document.lines, lower, SEARCH_MATCH_LIMIT);
    this.matches = result.matches;
    this.matchesTruncated = result.truncated;
    if (result.matches.length > 0) {
      this.activeMatchIndex = 0;
      this.scrollToLine(result.matches[0].lineIndex, ScrollAlign.CENTER);
    } else {
      this.activeMatchIndex = -1;
    }
  }

  private stepMatch(delta: number): void {
    this.clearSearchFocus();
    if (this.matches.length === 0) { return; }
    const next = (this.activeMatchIndex + delta + this.matches.length) % this.matches.length;
    this.activeMatchIndex = next;
    this.scrollToLine(this.matches[next].lineIndex, ScrollAlign.CENTER);
  }

  private scrollToLine(lineIndex: number, align: ScrollAlign): void {
    if (!this.listAppeared || lineIndex < 0 || lineIndex >= this.document.lines.length) { return; }
    this.pendingJump = undefined;
    this.fastScroll = false;
    // 平滑滚动会排版沿途所有行。远跳先直接定位，目标附近进入视口后只动画最后几行。
    const edge = Math.max(this.firstVisible, Math.min(this.lastVisible, lineIndex));
    if (!this.reduceMotion && Math.abs(lineIndex - edge) > JUMP_ANIMATION_LINES) {
      const near = lineIndex + (lineIndex < edge ? JUMP_ANIMATION_LINES : -JUMP_ANIMATION_LINES);
      this.pendingJump = { near: near, target: lineIndex, align: align };
      this.listScroller.scrollToIndex(near, false, align);
      return;
    }
    this.listScroller.scrollToIndex(lineIndex, !this.reduceMotion, align);
  }

  private jumpToSection(sectionIndex: number): void {
    if (sectionIndex < 0 || sectionIndex >= this.document.sections.length) { return; }
    const target = this.document.sections[sectionIndex];
    this.activeSectionIndex = sectionIndex;
    this.selectedLine = target.lineIndex;
    this.scrollToLine(target.lineIndex, ScrollAlign.START);
  }

  private toggleSearch(): void {
    const opening = !this.searchOpen;
    if (this.reduceMotion) {
      this.searchOpen = opening;
    } else {
      this.getUIContext().animateTo({ curve: SETTLE_SPRING }, (): void => {
        this.searchOpen = opening;
      });
    }
    if (!opening) {
      this.clearSearchTimer();
      this.searchQuery = '';
      this.applySearchResult('');
      this.clearSearchFocus();
    }
  }

  private focusSearchInput(): void {
    try {
      this.getUIContext().getFocusController().requestFocus(this.searchInputId);
    } catch (_error) {
      // 视图已离开时忽略焦点请求失败。
    }
  }

  private clearSearchFocus(): void {
    try {
      this.getUIContext().getFocusController().clearFocus();
    } catch (_error) {
      // 视图无焦点时忽略。
    }
  }

  private toggleWrapLines(): void {
    const next = !this.wrapLines;
    this.wrapLines = next;
    if (next && this.hScrollerAppeared) {
      this.hScroller.scrollTo({ xOffset: 0, yOffset: 0 });
    }
    this.savePreferences();
  }

  private async copyFullSource(): Promise<void> {
    if (this.sourceText === '') { return; }
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.sourceText);
      await pasteboard.getSystemPasteboard().setData(data);
    } catch (_error) {
      this.toast($r('app.string.err_io'));
      return;
    }
    if (!this.mounted) { return; }
    this.toast($r('app.string.copied'));
    if (!this.copiedAll) {
      this.copiedAll = true;
      if (!this.reduceMotion) { this.copyTick++; }
    }
    this.clearCopyTimer();
    this.copyTimer = setTimeout((): void => {
      this.copyTimer = -1;
      if (this.mounted && this.copiedAll) {
        this.copiedAll = false;
        if (!this.reduceMotion) { this.copyTick++; }
      }
    }, COPY_RESET_MS);
  }

  private async copySingleLine(line: YamlSourceLine): Promise<void> {
    if (line.text === '') { return; }
    this.selectedLine = line.index;
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, line.text);
      await pasteboard.getSystemPasteboard().setData(data);
      this.toast($r('app.string.source_viewer_copied_line', line.numberText));
    } catch (_error) {
      this.toast($r('app.string.err_io'));
    }
  }

  @Computed
  get activeMatch(): YamlSearchMatch | undefined {
    return this.activeMatchIndex < 0 ? undefined : this.matches[this.activeMatchIndex];
  }

  private matchCountSummary(): ResourceStr {
    if (this.matches.length === 0) {
      return $r('app.string.source_viewer_no_matches');
    }
    const suffix = this.matchesTruncated ? '+' : '';
    return `${this.activeMatchIndex + 1}/${this.matches.length}${suffix}`;
  }

  private handleScrollMotion(offset: number, source: ScrollSource): void {
    if (source === ScrollSource.DRAG || source === ScrollSource.SCROLL_BAR || source === ScrollSource.OTHER_USER_INPUT) {
      this.pendingJump = undefined;
    } else if (source !== ScrollSource.FLING && source !== ScrollSource.SCROLL_BAR_FLING) {
      return;
    }
    if (!this.fastScroll && this.pendingJump === undefined && Math.abs(offset) >= this.currentLineHeight() * 2) {
      this.fastScroll = true;
    }
  }

  private handleScrollIndex(firstIndex: number, lastIndex: number): void {
    if (!this.listAppeared) { return; }
    this.firstVisible = firstIndex;
    this.lastVisible = lastIndex;
    const jump = this.pendingJump;
    if (jump !== undefined && firstIndex <= jump.near && jump.near <= lastIndex) {
      this.pendingJump = undefined;
      this.listScroller.scrollToIndex(jump.target, !this.reduceMotion, jump.align);
    }
    const nextSection = activeSectionForLine(this.document.sections, firstIndex);
    if (nextSection !== this.activeSectionIndex) {
      const nearby = Math.abs(nextSection - this.activeSectionIndex) <= 1;
      this.activeSectionIndex = nextSection;
      if (nextSection >= 0 && this.outlineAppeared) {
        const smooth = nearby && !this.reduceMotion && !this.fastScroll && jump === undefined;
        this.outlineScroller.scrollToIndex(nextSection, smooth, ScrollAlign.AUTO);
      }
    }
    const needTopButton = firstIndex > SCROLL_TOP_THRESHOLD;
    if (needTopButton !== this.showScrollTop) {
      if (this.reduceMotion) {
        this.showScrollTop = needTopButton;
      } else {
        this.getUIContext().animateTo({
          duration: 150, curve: Curve.EaseOut, expectedFrameRateRange: INTERACTIVE_FRAME_RATE
        }, (): void => {
          this.showScrollTop = needTopButton;
        });
      }
    }
  }

  private viewerMenuRows(): TieredRow[] {
    return [
      {
        key: 'copy', label: $r('app.string.yaml_copy_all'), icon: $r('sys.symbol.rectangle_on_rectangle'),
        disabled: this.document.lines.length === 0
      },
      {
        key: 'wrap', label: $r('app.string.script_editor_wrap'), icon: $r('sys.symbol.doc_text'),
        checked: this.wrapLines
      },
      {
        key: 'numbers', label: $r('app.string.source_viewer_line_numbers'), icon: $r('sys.symbol.list_bullet'),
        checked: this.showLineNumbers
      },
      {
        key: 'font', label: $r('app.string.script_editor_font'), icon: $r('sys.symbol.textformat'),
        value: FONT_OPTIONS[this.fontIndex]?.label ?? $r('app.string.script_font_standard'),
        selected: `${this.fontIndex}`, divider: true, options: FONT_OPTIONS
      }
    ];
  }

  private onViewerMenuRow(key: string): void {
    if (key === 'copy') {
      this.copyFullSource();
    } else if (key === 'wrap') {
      this.toggleWrapLines();
    } else if (key === 'numbers') {
      this.showLineNumbers = !this.showLineNumbers;
      this.savePreferences();
    }
  }

  private onViewerMenuOption(row: string, option: string): void {
    if (row !== 'font') { return; }
    const next = Number(option);
    if (Number.isInteger(next) && next >= 0 && next < FONT_OPTIONS.length && next !== this.fontIndex) {
      this.fontIndex = next;
      this.savePreferences();
    }
  }

  @Builder
  ViewerMenu() {
    TieredMenu({
      rows: this.viewerMenuRows(),
      motionEnabled: !this.reduceMotion,
      onRow: (key: string): void => this.onViewerMenuRow(key),
      onOption: (row: string, option: string): void => this.onViewerMenuOption(row, option),
      onClose: (): void => this.viewerMenu.close()
    })
  }

  @Builder
  ViewerHeader() {
    Row({ space: 12 }) {
      Stack() {
        SymbolIcon({ symbol: $r('sys.symbol.doc_plaintext'), iconSize: 22, iconColor: this.appStyle.palette.brand })
      }
      .width(44)
      .height(44)
      .borderRadius(14)
      .backgroundColor(this.appStyle.palette.profileExpiryTonal)

      Column({ space: 2 }) {
        Text(this.titleText)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(18)
          .lineHeight(24)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text($r('app.string.source_viewer_meta', `${this.document.lines.length}`, formatBytes(this.document.byteSize)))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(12)
          .lineHeight(16)
          .fontFeature('"tnum" on')
          .fontColor($r('sys.color.font_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Row({ space: HEADER_GAP }) {
        Button({ type: ButtonType.Circle }) {
          SymbolIcon({
            symbol: $r('sys.symbol.magnifyingglass'),
            iconSize: 20,
            iconColor: this.searchOpen ? this.appStyle.palette.brand : $r('sys.color.icon_primary')
          })
        }
        .attributeModifier(HEADER_ACTION)
        .systemMaterial(this.appStyle.headerMaterial())
        .backgroundColor(this.searchOpen ?
          this.appStyle.palette.brandSoft : $r('sys.color.comp_background_tertiary'))
        .accessibilityText($r('app.string.source_viewer_search_action'))
        .enabled(this.document.lines.length > 0)
        .onClick((): void => { this.toggleSearch(); })

        HeaderMoreButton({
          menu: (): void => this.ViewerMenu(),
          motionEnabled: !this.reduceMotion,
          menuSwitch: this.viewerMenu,
          bareMenu: true
        })

        Button({ type: ButtonType.Circle }) {
          SymbolIcon({ symbol: $r('sys.symbol.xmark'), iconSize: 20, iconColor: $r('sys.color.icon_primary') })
        }
        .attributeModifier(HEADER_ACTION)
        .systemMaterial(this.appStyle.headerMaterial())
        .accessibilityText($r('app.string.action_close'))
        .onClick((): void => { this.onClose(); })
      }
    }
    .width('100%')
    .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 18, bottom: 10 })
  }

  @Builder
  EmbeddedHeader() {
    Row({ space: 12 }) {
      Column({ space: 2 }) {
        if (this.subtitleText !== '') {
          Text(this.subtitleText)
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(13)
            .lineHeight(18)
            .fontWeight(500)
            .fontColor($r('sys.color.font_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        Text($r('app.string.source_viewer_meta', `${this.document.lines.length}`, formatBytes(this.document.byteSize)))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(12)
          .lineHeight(16)
          .fontFeature('"tnum" on')
          .fontColor($r('sys.color.font_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Row({ space: HEADER_GAP }) {
        Button({ type: ButtonType.Circle }) {
          SymbolIcon({
            symbol: $r('sys.symbol.magnifyingglass'),
            iconSize: 20,
            iconColor: this.searchOpen ? this.appStyle.palette.brand : $r('sys.color.icon_primary')
          })
        }
        .attributeModifier(HEADER_ACTION)
        .systemMaterial(this.appStyle.headerMaterial())
        .backgroundColor(this.searchOpen ?
          this.appStyle.palette.brandSoft : $r('sys.color.comp_background_tertiary'))
        .accessibilityText($r('app.string.source_viewer_search_action'))
        .enabled(this.document.lines.length > 0)
        .onClick((): void => { this.toggleSearch(); })

        HeaderMoreButton({
          menu: (): void => this.ViewerMenu(),
          motionEnabled: !this.reduceMotion,
          menuSwitch: this.viewerMenu,
          bareMenu: true
        })
      }
    }
    .width('100%')
    .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 6, bottom: 10 })
  }

  @Builder
  NoticeBanner() {
    Row({ space: 8 }) {
      SymbolIcon({
        symbol: $r('sys.symbol.exclamationmark_triangle'),
        iconSize: 16,
        iconColor: this.noticeTone === 'warning' ? $r('app.color.warning') : $r('sys.color.font_secondary')
      })
      Text(this.noticeText)
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(12.5)
        .lineHeight(18)
        .fontColor(this.noticeTone === 'warning' ? $r('app.color.warning') : $r('sys.color.font_secondary'))
        .layoutWeight(1)
    }
    .width('100%')
    .alignItems(VerticalAlign.Top)
    .padding({ left: 12, right: 12, top: 8, bottom: 8 })
    .borderRadius(14)
    .backgroundColor(this.noticeTone === 'warning' ?
      $r('app.color.warning_soft') : this.appStyle.palette.cardBackground)
  }

  @Builder
  SearchBar() {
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
            this.clearSearchFocus();
            if (this.searchQuery.trim() !== this.appliedQuery) {
              this.runSearchNow();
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
            .fontColor(this.matches.length > 0 ? $r('sys.color.font_secondary') : $r('app.color.status_error'))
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
            this.applySearchResult('');
            this.focusSearchInput();
          })
        }
      }
      .layoutWeight(1)
      .height(40)
      .padding({ left: 12, right: 8 })
      .borderRadius(20)
      .backgroundColor(this.appStyle.palette.tileBackground)

      Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.NORMAL }) {
        SymbolIcon({ symbol: $r('sys.symbol.chevron_up'), iconSize: 16, iconColor: $r('sys.color.font_primary') })
      }
      .width(36)
      .height(36)
      .padding(0)
      .enabled(this.matches.length > 0)
      .accessibilityText($r('app.string.source_viewer_search_prev'))
      .onClick((): void => { this.stepMatch(-1); })

      Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.NORMAL }) {
        SymbolIcon({ symbol: $r('sys.symbol.chevron_down'), iconSize: 16, iconColor: $r('sys.color.font_primary') })
      }
      .width(36)
      .height(36)
      .padding(0)
      .enabled(this.matches.length > 0)
      .accessibilityText($r('app.string.source_viewer_search_next'))
      .onClick((): void => { this.stepMatch(1); })
    }
    .width('100%')
    .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, bottom: 10 })
  }

  @Builder
  OutlineAndCopyBar() {
    Row({ space: 8 }) {
      if (this.document.sections.length > 0) {
        List({ space: 6, scroller: this.outlineScroller }) {
          ForEach(this.document.sections, (section: YamlSection, index: number) => {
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
              .onClick((): void => { this.jumpToSection(index); })
            }
          }, (section: YamlSection, index: number): string => `${index}:${section.key}`)
        }
        .listDirection(Axis.Horizontal)
        .scrollBar(BarState.Off)
        .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(16) })
        .height(32)
        .layoutWeight(1)
        .onAppear((): void => { this.outlineAppeared = true; })
        .onDisAppear((): void => { this.outlineAppeared = false; })
      } else {
        Blank().layoutWeight(1)
      }

      Button({ type: ButtonType.Capsule, stateEffect: true }) {
        Row({ space: 5 }) {
          SymbolGlyph(this.copiedAll ? $r('sys.symbol.checkmark') : $r('sys.symbol.rectangle_on_rectangle'))
            .fontSize(14)
            .fontColor([this.copiedAll ? this.appStyle.palette.brand : $r('sys.color.font_primary')])
            .symbolEffect(this.copyEffect, this.copyTick)
          Text($r('app.string.source_viewer_copy_short'))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(12)
            .fontWeight(600)
            .fontColor(this.copiedAll ? this.appStyle.palette.brand : $r('sys.color.font_primary'))
            .maxLines(1)
        }
      }
      .height(30)
      .padding({ left: 12, right: 12 })
      .backgroundColor(this.copiedAll ?
        this.appStyle.palette.profileExpiryTonal : this.appStyle.palette.cardBackground)
      .clickEffect(pressEffect(!this.reduceMotion))
      .enabled(this.document.lines.length > 0)
      .accessibilityText($r('app.string.yaml_copy_all'))
      .onClick((): void => { this.copyFullSource(); })
    }
    .width('100%')
    .height(34)
    .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER })
    .margin({ bottom: 10 })
  }

  build() {
    Column() {
      if (this.showHeader) {
        this.ViewerHeader()
      } else {
        this.EmbeddedHeader()
      }

      if (this.noticeText !== '') {
        Column() {
          this.NoticeBanner()
        }
        .width('100%')
        .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, bottom: 10 })
      }

      if (this.searchOpen) {
        Column() {
          this.SearchBar()
        }
        .width('100%')
        .transition(sectionTransition(!this.reduceMotion))
      }

      this.OutlineAndCopyBar()

      Column() {
        Column() {
          if (this.document.lines.length === 0) {
            Column({ space: 12 }) {
              Stack() {
                SymbolIcon({
                  symbol: $r('sys.symbol.doc_plaintext'),
                  iconSize: 28,
                  iconColor: $r('sys.color.font_tertiary')
                })
              }
              .width(56)
              .height(56)
              .borderRadius(18)
              .backgroundColor(this.appStyle.palette.tileBackground)
              Text($r('app.string.source_viewer_empty'))
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(15)
                .fontColor($r('sys.color.font_secondary'))
            }
            .width('100%')
            .height('100%')
            .justifyContent(FlexAlign.Center)
          } else {
            Stack({ alignContent: Alignment.BottomEnd }) {
              Scroll(this.hScroller) {
                List({ scroller: this.listScroller }) {
                  Repeat<YamlSourceLine>(this.document.lines).each((item: RepeatItem<YamlSourceLine>) => {
                    ListItem() {
                      SourceCodeLineRow({
                        line: item.item,
                        renderer: this.renderer,
                        styleRevision: this.styleRevision,
                        codeFontSize: this.currentFontSize(),
                        codeLineHeight: this.currentLineHeight(),
                        showLineNumbers: this.showLineNumbers,
                        gutterWidth: this.gutterWidth(),
                        wrapLines: this.wrapLines,
                        searchQuery: this.appliedQuery,
                        activeMatchOffset: this.activeMatch?.lineIndex === item.item.index ? this.activeMatch.start : -1,
                        selected: this.selectedLine === item.item.index,
                        fastScroll: this.fastScroll,
                        onSelectLine: (idx: number): void => {
                          this.selectedLine = this.selectedLine === idx ? -1 : idx;
                        },
                        onCopyLine: (target: YamlSourceLine): void => {
                          this.copySingleLine(target);
                        }
                      })
                    }
                    .width('100%')
                  })
                    .key((line: YamlSourceLine): string => line.numberText)
                    .virtualScroll()
                }
                .width(this.wrapLines ? '100%' : this.unwrappedListWidth())
                .height('100%')
                .cachedCount(6)
                .contentStartOffset(6)
                .contentEndOffset(20)
                .scrollBar(BarState.Auto)
                .edgeEffect(EdgeEffect.Spring)
                .nestedScroll(SHEET_NESTED_SCROLL)
                .onAppear((): void => { this.listAppeared = true; })
                .onDisAppear((): void => {
                  this.listAppeared = false;
                  this.pendingJump = undefined;
                })
                .onWillScroll((offset: number, _state: ScrollState, source: ScrollSource): void => {
                  this.handleScrollMotion(offset, source);
                })
                .onScrollStop((): void => {
                  if (this.fastScroll) { this.fastScroll = false; }
                })
                .onScrollIndex((start: number, end: number): void => { this.handleScrollIndex(start, end); })
              }
              .width('100%')
              .height('100%')
              .align(Alignment.TopStart)
              .scrollable(this.wrapLines ? ScrollDirection.None : ScrollDirection.Horizontal)
              .scrollBar(BarState.Off)
              .onAppear((): void => { this.hScrollerAppeared = true; })
              .onDisAppear((): void => { this.hScrollerAppeared = false; })

              if (this.showScrollTop) {
                Button({ type: ButtonType.Circle }) {
                  SymbolIcon({ symbol: $r('sys.symbol.arrow_up'), iconSize: 18, iconColor: $r('sys.color.font_primary') })
                }
                .attributeModifier(HEADER_ACTION)
                .systemMaterial(this.appStyle.headerMaterial())
                .margin({ right: 12, bottom: 12 })
                .accessibilityText($r('app.string.source_viewer_scroll_top'))
                .transition(this.reduceMotion ? TransitionEffect.IDENTITY : TransitionEffect.OPACITY)
                .onClick((): void => { this.scrollToLine(0, ScrollAlign.START); })
              }
            }
            .width('100%')
            .height('100%')
          }
        }
        .width('100%')
        .height('100%')
        .borderRadius(SHEET_CARD_RADIUS)
        .backgroundColor(this.appStyle.palette.cardBackground)
        .border({ width: 0.5, color: this.appStyle.palette.divider })
        .clip(true)
        .onSizeChange((_previous: SizeOptions, next: SizeOptions): void => {
          const w = Number(next.width ?? 0);
          if (w > 0 && w !== this.viewportWidth) {
            this.viewportWidth = w;
          }
        })
      }
      .width('100%')
      .layoutWeight(1)
      .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, bottom: 16 })
    }
    .width('100%')
    .height('100%')
  }
}
