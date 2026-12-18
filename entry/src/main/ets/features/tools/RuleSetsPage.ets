import { adaptiveSheet } from '../../components/WindowInsets';
import { accessibility } from '@kit.AccessibilityKit';
import { common } from '@kit.AbilityKit';
import { url } from '@kit.ArkTS';
import {
  changeRuleSets, newRuleSet, readRuleSetPreview, readRuleSets, RULE_SET_EDITOR_LIMIT, RuleSetCatalog, RuleSetItem
} from '../../client/RuleSets';
import { ObjectActionSheet, SheetActionItem, SheetObjectHeader } from '../../components/ActionSheet';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { DestinationTitle } from '../../components/DestinationTitle';
import {
  HEADER_MENU_FONT, HEADER_MENU_RADIUS, HEADER_MENU_WIDTH, HeaderMenuActionButton, HeaderMoreButton, InlineMoreButton
} from '../../components/HeaderMenu';
import { HeaderSearch } from '../../components/HeaderSearch';
import { menuIcon } from '../../components/MenuIcon';
import { ScrollDestination } from '../../components/ScrollDestination';
import { SourceCodeEditor, SourceCodeEditorController, SourceCodeLanguage } from '../../components/SourceCodeEditor';
import { SourceCodeViewer } from '../../components/SourceCodeViewer';
import { EmptyState } from '../../components/EmptyState';
import { PageLoad } from '../../components/PageLoad';
import { formatBytes, formatUpdatedAgo } from '../../components/Format';
import { KeyedListSource } from '../../components/KeyedListSource';
import { PrimaryButton, SecondaryButton, SheetTitleBar } from '../../components/SheetParts';
import {
  COMPACT_TITLE_LINE_HEIGHT, COMPACT_TITLE_SIZE, HEADER_ACTION, HEADER_GAP, HEADER_ICON_SIZE, PAGE_GUTTER,
  SHEET_HEADER_HEIGHT
} from '../../components/Theme';
import { utf8ByteLength, YamlSourceMode } from '../../components/YamlSourceModel';
import { pickDocumentFile, documentFileName } from '../../client/DocumentPicker';
import { SymbolIcon } from '../../components/SymbolIcon';

type RuleSetSheet = 'new' | 'remote' | 'file' | 'edit' | 'options' | 'preview' | 'delete';

const RULE_SET_BEHAVIORS: string[] = ['auto', 'domain', 'ipcidr', 'classical'];
const RULE_SET_FORMATS: string[] = ['auto', 'yaml', 'text', 'mrs'];
const RULE_SET_BEHAVIOR_OPTIONS: SelectOption[] = [
  { value: $r('app.string.rule_set_auto') }, { value: 'domain' }, { value: 'ipcidr' }, { value: 'classical' }
];
const RULE_SET_FORMAT_OPTIONS: SelectOption[] = [
  { value: $r('app.string.rule_set_auto') }, { value: 'YAML' }, { value: 'Text' }, { value: 'MRS' }
];

class RuleSetRowItem {
  readonly key: string;
  readonly item: RuleSetItem;
  readonly updated: ResourceStr;

  constructor(item: RuleSetItem) {
    this.item = item;
    this.key = item.id;
    this.updated = formatUpdatedAgo(item.updatedAt, Date.now());
  }
}

let cachedRuleSetCatalog: RuleSetCatalog | undefined = undefined;

@ComponentV2
export struct RuleSetsPage {
  @Param foreground: boolean = true;
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private loading: boolean = cachedRuleSetCatalog === undefined;
  @Local private failed: boolean = false;
  @Local private busy: boolean = false;
  @Local private sheetShown: boolean = false;
  @Local private sheetMode: RuleSetSheet = 'new';
  @Local private selected: RuleSetItem = newRuleSet();
  @Local private nameText: string = '';
  @Local private urlText: string = '';
  @Local private sourceText: string = '';
  @Local private behavior: string = 'auto';
  @Local private format: string = 'auto';
  @Local private issue: ResourceStr = '';
  @Local private truncated: boolean = false;
  @Local private dirty: boolean = false;
  @Local private confirmDiscard: boolean = false;
  @Local private count: number = 0;
  @Local private visibleCount: number = 0;
  @Local private searchShown: boolean = false;
  @Local private query: string = '';
  @Local private sorting: boolean = false;
  @Local private first: string = '';
  @Local private last: string = '';
  @Local private actionItem?: RuleSetItem;
  private pendingDeleteItem: RuleSetItem | undefined = undefined;
  @Local private actionSheetShown: boolean = false;
  @Local private previewShown: boolean = false;
  @Local private sourceEditorShown: boolean = false;
  @Local private reduceMotion: boolean = false;
  @Local private pageLoad: PageLoad = new PageLoad();

  private catalog: RuleSetCatalog = cachedRuleSetCatalog ?? { revision: 'default', items: [] };
  private shown: boolean = false;
  private rows: KeyedListSource<RuleSetRowItem> = new KeyedListSource<RuleSetRowItem>();
  private fileUri: string = '';
  private readonly sourceController: SourceCodeEditorController = new SourceCodeEditorController();
  private readonly reductionListener = (enabled: boolean): void => {
    this.reduceMotion = enabled;
  };

  aboutToAppear(): void {
    this.reduceMotion = accessibility.isAnimationReduceEnabledSync();
    accessibility.onAnimationReduceStateChange(this.reductionListener);
    if (cachedRuleSetCatalog !== undefined) {
      this.publish(cachedRuleSetCatalog);
    } else {
      this.pageLoad.begin();
    }
  }

  aboutToDisappear(): void {
    accessibility.offAnimationReduceStateChange(this.reductionListener);
    this.pageLoad.dispose();
  }

  @Computed
  get behaviorIndex(): number {
    return Math.max(0, RULE_SET_BEHAVIORS.indexOf(this.behavior));
  }

  @Computed
  get formatIndex(): number {
    return Math.max(0, RULE_SET_FORMATS.indexOf(this.format));
  }

  private motion(): boolean {
    return !this.reduceMotion && this.foreground;
  }

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private publish(catalog: RuleSetCatalog): void {
    cachedRuleSetCatalog = catalog;
    this.catalog = catalog;
    this.count = catalog.items.length;
    this.refreshRows();
  }

  private refreshRows(): void {
    const keyword = this.query.trim().toLowerCase();
    const filtered = keyword === '' ? this.catalog.items : this.catalog.items.filter((item: RuleSetItem): boolean =>
      item.name.toLowerCase().includes(keyword) || item.behavior.toLowerCase().includes(keyword) ||
      item.url.toLowerCase().includes(keyword));
    this.visibleCount = filtered.length;
    this.first = filtered[0]?.id ?? '';
    this.last = filtered[filtered.length - 1]?.id ?? '';
    this.rows.replace(filtered.map((item: RuleSetItem): RuleSetRowItem => new RuleSetRowItem(item)));
  }

  private async syncAllRemote(): Promise<void> {
    if (this.busy) { return; }
    const remotes = this.catalog.items.filter((item: RuleSetItem): boolean => item.url !== '');
    if (remotes.length === 0) {
      this.toast($r('app.string.ext_no_remote_to_sync'));
      return;
    }
    this.busy = true;
    let synced = 0;
    try {
      for (const item of remotes) {
        const latest = this.catalog.items.find((entry: RuleSetItem): boolean => entry.id === item.id);
        if (latest === undefined || latest.url === '') { continue; }
        this.publish(await changeRuleSets(this.context(), this.catalog, 'sync', latest));
        synced++;
      }
      if (synced > 0) {
        this.toast($r('app.string.rule_set_synced'));
      }
    } catch (error) {
      if ((error as Error).message === 'profile_settings_conflict') { await this.load(); }
      this.toast(this.errorText(error as Error));
    } finally {
      this.busy = false;
    }
  }

  private openRowActions(item: RuleSetItem): void {
    if (this.sorting || this.busy) { return; }
    this.actionItem = item;
    this.actionSheetShown = true;
  }

  private handleRowAction(key: string): void {
    const item = this.actionItem;
    this.actionSheetShown = false;
    if (item === undefined) { return; }
    if (key === 'open') {
      this.openItem(item);
    } else if (key === 'sync') {
      this.run('sync', item);
    } else if (key === 'options') {
      this.open('options', item);
    } else if (key === 'delete') {
      this.open('delete', item);
    }
  }

  private async load(): Promise<void> {
    const silent = cachedRuleSetCatalog !== undefined;
    if (!silent) {
      this.loading = true;
      this.pageLoad.begin();
    }
    try {
      this.publish(await readRuleSets(this.context().filesDir));
      this.failed = false;
    } catch (_error) {
      if (!silent) {
        this.failed = true;
      }
    } finally {
      this.loading = false;
      this.pageLoad.end(!this.failed && this.visibleCount > 0, this.motion());
    }
  }

  private toast(message: ResourceStr): void {
    if (this.shown && this.foreground) {
      this.getUIContext().getPromptAction().showToast({ message: message });
    }
  }

  private errorText(error: Error): Resource {
    switch (error.message) {
      case 'rule_set_input': return $r('app.string.rule_set_invalid');
      case 'rule_set_content': return $r('app.string.rule_set_bad_content');
      case 'rule_set_download': return $r('app.string.rule_set_download_error');
      case 'rule_set_in_use': return $r('app.string.rule_set_in_use');
      case 'rule_set_core': return $r('app.string.added_rules_unavailable');
      case 'profile_settings_conflict': return $r('app.string.added_rules_conflict');
      default: return $r('app.string.rule_set_failed');
    }
  }

  private open(mode: RuleSetSheet, item: RuleSetItem = newRuleSet(), source: string = '',
    uri: string = '', truncated: boolean = false): void {
    this.sheetMode = mode;
    this.selected = item;
    this.nameText = item.name;
    this.urlText = item.url;
    this.behavior = item.behavior;
    this.format = item.format;
    this.sourceText = source;
    this.fileUri = uri;
    this.truncated = truncated;
    this.dirty = false;
    this.confirmDiscard = false;
    this.issue = '';
    if (mode === 'preview') {
      this.sheetShown = false;
      this.previewShown = true;
    } else {
      this.previewShown = false;
      this.sheetShown = true;
    }
  }

  private ruleSetSourceMode(): YamlSourceMode {
    if (this.format === 'yaml') { return 'yaml'; }
    if (this.format === 'text') { return 'rules'; }
    return /^\s*payload\s*:/m.test(this.sourceText) ? 'yaml' : 'rules';
  }

  private ruleSetEditLanguage(): SourceCodeLanguage {
    return this.ruleSetSourceMode() === 'yaml' ? 'yaml' : 'rules';
  }

  private sourceSummaryText(): ResourceStr {
    if (this.sourceText.trim() === '') {
      return $r('app.string.rule_set_content_empty');
    }
    const lines = this.sourceText.split('\n').length;
    return $r('app.string.source_viewer_meta', `${lines}`, formatBytes(utf8ByteLength(this.sourceText)));
  }

  private openSourceEditor(): void {
    this.sourceController.setFallback(this.sourceText);
    this.sourceEditorShown = true;
  }

  private async confirmSourceEditor(): Promise<void> {
    try {
      const text = await this.sourceController.readText();
      if (text !== this.sourceText) {
        this.sourceText = text;
        this.markChanged();
      }
    } catch (_error) {
      // 读取失败保留已有内容。
    }
    this.sourceEditorShown = false;
  }

  private async openItem(item: RuleSetItem): Promise<void> {
    if (this.busy) { return; }
    this.busy = true;
    try {
      const page = await readRuleSetPreview(this.context().filesDir, item);
      if (this.shown) {
        const editable = item.url === '' && item.format !== 'mrs' && !page.truncated;
        this.open(editable ? 'edit' : 'preview', item, page.text, '', page.truncated);
      }
    } catch (error) {
      this.toast(this.errorText(error as Error));
    } finally {
      this.busy = false;
    }
  }

  private markChanged(): void {
    this.dirty = true;
    this.issue = '';
  }

  private closeSheet(dismiss: () => void): void {
    if (this.busy) { return; }
    if (this.dirty && this.sheetMode !== 'preview') {
      this.confirmDiscard = !this.confirmDiscard;
      return;
    }
    dismiss();
  }

  private uniqueName(name: string): string {
    const base = name.trim().slice(0, 70) || 'Rule Set';
    let candidate = base;
    let suffix = 2;
    while (this.catalog.items.some((item: RuleSetItem): boolean => item.name === candidate)) {
      candidate = `${base} (${suffix++})`;
    }
    return candidate;
  }

  private async importFile(): Promise<void> {
    if (this.busy) { return; }
    this.busy = true;
    try {
      const uri = await pickDocumentFile(this.context());
      if (uri !== undefined && this.shown) {
        const name = this.uniqueName(documentFileName(uri).replace(/\.[^.]+$/, ''));
        this.open('file', newRuleSet(name), '', uri);
      }
    } catch (error) {
      this.toast(this.errorText(error as Error));
    } finally {
      this.busy = false;
    }
  }

  private itemForSave(): RuleSetItem {
    const item = this.selected;
    return { id: item.id, name: this.nameText.trim(), url: this.urlText.trim(), behavior: this.behavior,
      format: this.format, content: item.content, count: item.count, updatedAt: item.updatedAt };
  }

  private urlName(source: string): string {
    const target = url.URL.parseURL(source);
    return this.uniqueName(documentFileName(target.pathname).replace(/\.[^.]+$/, '') || target.hostname);
  }

  private async importUrls(): Promise<void> {
    const urls = Array.from(new Set<string>(this.urlText.trim().split(/\s+/).filter((line: string): boolean => line !== '')));
    if (urls.length === 0 || urls.length > 20) {
      throw new Error('rule_set_input');
    }
    const failed: string[] = [];
    for (let index = 0; index < urls.length; index++) {
      const source = urls[index];
      try {
        const generated = this.urlName(source);
        const name = urls.length === 1 && this.nameText.trim() !== '' ? this.nameText.trim() : generated;
        const item = newRuleSet(name, source);
        item.behavior = this.behavior;
        item.format = this.format;
        this.publish(await changeRuleSets(this.context(), this.catalog, 'save', item));
      } catch (error) {
        if (urls.length === 1 || (error as Error).message === 'profile_settings_conflict') { throw error as Error; }
        failed.push(String(index + 1));
      }
    }
    if (failed.length > 0) {
      this.urlText = failed.map((index: string): string => urls[Number(index) - 1]).join('\n');
      this.issue = $r('app.string.rule_set_batch_failed', failed.join(', '));
      return;
    }
    this.sheetShown = false;
    this.toast($r('app.string.rule_set_saved'));
  }

  private async save(): Promise<void> {
    if (this.busy) { return; }
    if (!this.dirty && (this.sheetMode === 'edit' || this.sheetMode === 'options')) {
      this.sheetShown = false;
      return;
    }
    this.busy = true;
    this.issue = '';
    try {
      if (this.sheetMode === 'remote') {
        await this.importUrls();
        return;
      }
      const item = this.itemForSave();
      const editing = this.sheetMode === 'new' || this.sheetMode === 'edit';
      const text = editing ? this.sourceText : undefined;
      if (item.name === '' || (this.selected.url !== '' && item.url === '') || (editing && (this.sourceText.trim() === '' ||
        this.sourceText.length > RULE_SET_EDITOR_LIMIT))) {
        throw new Error('rule_set_invalid_form');
      }
      this.publish(await changeRuleSets(this.context(), this.catalog, 'save', item, text,
        this.fileUri === '' ? undefined : this.fileUri));
      this.sheetShown = false;
      this.toast($r('app.string.rule_set_saved'));
    } catch (error) {
      const message = (error as Error).message;
      if (message === 'profile_settings_conflict') { await this.load(); }
      this.issue = message === 'rule_set_invalid_form' ?
        $r('app.string.rule_set_invalid') : this.errorText(error as Error);
    } finally {
      this.busy = false;
    }
  }

  private async run(action: string, item?: RuleSetItem, order?: string[]): Promise<void> {
    if (this.busy) { return; }
    this.busy = true;
    try {
      this.publish(await changeRuleSets(this.context(), this.catalog, action, item, undefined, undefined, order));
      this.sheetShown = false;
      this.toast(action === 'sync' ? $r('app.string.rule_set_synced') : $r('app.string.rule_set_saved'));
    } catch (error) {
      if ((error as Error).message === 'profile_settings_conflict') { await this.load(); }
      this.publish(this.catalog);
      const message = this.errorText(error as Error);
      if (this.sheetShown) { this.issue = message; } else { this.toast(message); }
    } finally {
      this.busy = false;
    }
  }

  private move(from: number, to: number): void {
    if (from === to || from < 0 || to < 0 || from >= this.count || to >= this.count) { return; }
    const ids = this.catalog.items.map((item: RuleSetItem): string => item.id);
    const moved = ids.splice(from, 1)[0];
    ids.splice(to, 0, moved);
    this.run('reorder', undefined, ids);
  }

  private sheetTitle(): ResourceStr {
    switch (this.sheetMode) {
      case 'new': return $r('app.string.rule_set_new');
      case 'file': return $r('app.string.action_import_file');
      case 'remote': return $r('app.string.script_import_url');
      case 'options': return $r('app.string.network_options');
      case 'delete': return $r('app.string.action_delete');
      default: return this.selected.name;
    }
  }

  @Builder
  AddMenu() {
    Menu() {
      MenuItem({ content: $r('app.string.rule_set_new') })
        .onClick((): void => this.open('new'))
      MenuItem({ content: $r('app.string.script_import_url') }).onClick((): void => { this.open('remote'); })
      MenuItem({ content: $r('app.string.action_import_file') }).onClick((): void => { this.importFile(); })
    }
    .font(HEADER_MENU_FONT)
    .width(HEADER_MENU_WIDTH)
    .radius(HEADER_MENU_RADIUS)
  }

  @Builder
  RowMenu(item: RuleSetItem) {
    Menu() {
      if (item.url !== '') {
        MenuItem({ content: $r('app.string.rule_set_sync'), startIcon: menuIcon($r('sys.symbol.arrow_clockwise')) })
          .onClick((): void => { this.run('sync', item); })
      }
      MenuItem({ content: $r('app.string.network_options'), startIcon: menuIcon($r('sys.symbol.slider_horizontal_2')) })
        .onClick((): void => this.open('options', item))
      MenuItemGroup() {
        MenuItem({ content: $r('app.string.action_delete'), startIcon: menuIcon($r('sys.symbol.trash'), true) })
          .contentFontColor($r('app.color.status_error'))
          .onClick((): void => { this.pendingDeleteItem = item; })
      }
    }
    .font(HEADER_MENU_FONT)
    .width(HEADER_MENU_WIDTH)
    .radius(HEADER_MENU_RADIUS)
  }

  private hasMoreActions(): boolean {
    return this.catalog.items.some((item: RuleSetItem): boolean => item.url !== '') ||
      (this.count > 1 && this.query.trim() === '');
  }

  @Builder
  MoreMenu() {
    Menu() {
      if (this.catalog.items.some((item: RuleSetItem): boolean => item.url !== '')) {
        MenuItem({ content: $r('app.string.ext_sync_all'), startIcon: menuIcon($r('sys.symbol.arrow_2_circlepath')) })
          .onClick((): void => { this.syncAllRemote(); })
      }
      if (this.count > 1 && this.query.trim() === '') {
        MenuItem({
          content: this.sorting ? $r('app.string.action_done') : $r('app.string.profile_sort'),
          startIcon: menuIcon(this.sorting ? $r('sys.symbol.checkmark') : $r('sys.symbol.sort'))
        })
          .onClick((): void => { this.sorting = !this.sorting; })
      }
    }
    .font(HEADER_MENU_FONT)
    .width(HEADER_MENU_WIDTH)
    .radius(HEADER_MENU_RADIUS)
  }

  @Builder
  SearchHeading() {
    HeaderSearch({
      title: (): void => this.HeaderTitle(),
      open: this.searchShown,
      query: this.query,
      placeholder: $r('app.string.ext_search_hint'),
      searchLabel: $r('app.string.diagnostics_search'),
      clearLabel: $r('app.string.header_search_clear'),
      closeLabel: $r('app.string.header_search_close'),
      leadingGap: HEADER_GAP,
      trailingGap: HEADER_GAP,
      available: !this.loading && !this.failed && !this.sorting,
      onOpen: (): void => { this.searchShown = true; },
      onClose: (): void => { this.searchShown = false; this.query = ''; this.refreshRows(); },
      onQuery: (text: string): void => { this.query = text; this.refreshRows(); }
    })
  }

  @Builder
  HeaderTitle() {
    DestinationTitle({ titleText: $r('app.string.rule_set_title') })
  }

  @Builder
  HeaderMenus() {
    Row({ space: HEADER_GAP }) {
      if (this.busy) {
        LoadingProgress().width(24).height(24).color(this.appStyle.palette.brand)
      }
      if (this.sorting) {
        Button({ type: ButtonType.Circle }) {
          SymbolIcon({ symbol: $r('sys.symbol.checkmark'), iconSize: HEADER_ICON_SIZE, iconColor: $r('sys.color.font_primary') })
        }
        .attributeModifier(HEADER_ACTION).systemMaterial(this.appStyle.headerMaterial())
        .accessibilityText($r('app.string.action_done'))
        .enabled(!this.busy)
        .onClick((): void => { this.sorting = false; })
      } else {
        HeaderMenuActionButton({
          menu: (): void => this.AddMenu(),
          icon: $r('sys.symbol.plus'),
          label: $r('app.string.action_add'),
          available: !this.busy && !this.loading && !this.failed
        })
        if (this.hasMoreActions()) {
          HeaderMoreButton({
            menu: (): void => this.MoreMenu(),
            available: !this.busy && !this.loading && !this.failed
          })
        }
      }
    }
    .height('100%').alignItems(VerticalAlign.Center).padding({ right: PAGE_GUTTER })
  }

  @Builder
  SetRow(row: RuleSetRowItem) {
    Row({ space: 12 }) {
      Stack() {
        SymbolIcon({ symbol: $r('sys.symbol.list_bullet'), iconSize: 22, iconColor: row.item.url !== '' ? this.appStyle.palette.brand : $r('sys.color.icon_secondary') })
      }
      .width(40)
      .height(40)
      .flexShrink(0)

      Column({ space: 4 }) {
        Row({ space: 8 }) {
          Text(row.item.name).fontFamily(this.appStyle.fontFamily).fontSize(16).fontWeight(FontWeight.Medium).maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis }).constraintSize({ maxWidth: '68%' })
          Text(row.item.behavior).fontSize(11).fontColor(this.appStyle.palette.brand)
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .backgroundColor(this.appStyle.palette.selectionTonal).borderRadius(6)
        }.width('100%')
        Text(row.item.url === '' ? $r('app.string.rule_set_local') : $r('app.string.rule_set_remote'))
          .fontSize(13).fontColor($r('sys.color.font_secondary'))
      }
      .layoutWeight(1).alignItems(HorizontalAlign.Start).padding({ top: 10, bottom: 10 }).onClick((): void => {
        if (!this.sorting) { this.openItem(row.item); }
      })
      if (this.sorting) {
        SymbolIcon({ symbol: $r('sys.symbol.line_3_horizontal'), iconSize: 20, iconColor: $r('sys.color.font_secondary') })
          .accessibilityText($r('app.string.profile_sort'))
      } else {
        Text(row.updated).fontSize(12).fontColor($r('sys.color.font_secondary'))
        InlineMoreButton({
          menu: (): void => this.RowMenu(row.item),
          iconSize: 21,
          onMenuDisappear: (): void => {
            const target = this.pendingDeleteItem;
            this.pendingDeleteItem = undefined;
            if (target !== undefined) {
              this.open('delete', target);
            }
          }
        })
      }
    }
    .width('100%').constraintSize({ minHeight: 64 }).padding({ left: 14, right: 8 })
    .backgroundColor(this.appStyle.palette.cardBackground)
    .borderRadius({ topLeft: row.key === this.first ? 20 : 0, topRight: row.key === this.first ? 20 : 0,
      bottomLeft: row.key === this.last ? 20 : 0, bottomRight: row.key === this.last ? 20 : 0 })
    .gesture(LongPressGesture().onAction((): void => { this.openRowActions(row.item); }))
  }

  @Builder
  RowActionSheet() {
    if (this.actionItem !== undefined) {
      ObjectActionSheet({
        header: {
          badgeIcon: $r('sys.symbol.list_bullet'),
          badgeTint: this.actionItem.url !== '' ? 'brand' : 'neutral',
          title: this.actionItem.name,
          subtitle: this.actionItem.behavior
        } as SheetObjectHeader,
        actions: this.actionItem.url !== '' ? [
          { key: 'open', label: $r('app.string.action_edit'), icon: $r('sys.symbol.square_and_pencil') },
          { key: 'sync', label: $r('app.string.rule_set_sync'), icon: $r('sys.symbol.arrow_2_circlepath') },
          { key: 'options', label: $r('app.string.network_options'), icon: $r('sys.symbol.slider_horizontal_2') }
        ] as SheetActionItem[] : [
          { key: 'open', label: $r('app.string.action_edit'), icon: $r('sys.symbol.square_and_pencil') },
          { key: 'options', label: $r('app.string.network_options'), icon: $r('sys.symbol.slider_horizontal_2') }
        ] as SheetActionItem[],
        dangerActions: [
          { key: 'delete', label: $r('app.string.action_delete'), icon: $r('sys.symbol.trash'), danger: true }
        ] as SheetActionItem[],
        onAction: (key: string): void => this.handleRowAction(key)
      })
    }
  }

  @Builder
  FormFields() {
    if (this.sheetMode !== 'preview' && this.sheetMode !== 'delete') {
      TextInput({ text: this.nameText, placeholder: $r('app.string.rule_set_name') })
        .maxLength(80).height(48).onChange((input: string): void => { this.nameText = input; this.markChanged(); })
      if (this.sheetMode === 'remote') {
        TextArea({ text: this.urlText, placeholder: $r('app.string.rule_set_urls') })
          .height(128).maxLength(42000).onChange((input: string): void => { this.urlText = input; this.markChanged(); })
      } else if (this.sheetMode === 'options' && this.selected.url !== '') {
        TextInput({ text: this.urlText, placeholder: $r('app.string.script_url') })
          .type(InputType.URL).maxLength(2048).height(48)
          .onChange((input: string): void => { this.urlText = input; this.markChanged(); })
      }
      Row({ space: 12 }) {
        Text($r('app.string.rule_set_behavior')).layoutWeight(1)
        Select(RULE_SET_BEHAVIOR_OPTIONS).selected(this.behaviorIndex)
          .value(RULE_SET_BEHAVIOR_OPTIONS[this.behaviorIndex].value)
          .onSelect((index: number): void => {
            this.behavior = RULE_SET_BEHAVIORS[index] ?? 'auto';
            this.markChanged();
          })
      }.width('100%')
      Row({ space: 12 }) {
        Text($r('app.string.rule_set_format')).layoutWeight(1)
        Select(RULE_SET_FORMAT_OPTIONS).selected(this.formatIndex)
          .value(RULE_SET_FORMAT_OPTIONS[this.formatIndex].value)
          .onSelect((index: number): void => {
            this.format = RULE_SET_FORMATS[index] ?? 'auto';
            this.markChanged();
          })
      }.width('100%')
    }
    if (this.sheetMode === 'edit' || this.sheetMode === 'new') {
      Row({ space: 10 }) {
        Column({ space: 4 }) {
          Text($r('app.string.rule_set_edit_source'))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(16)
            .lineHeight(22)
            .fontColor($r('sys.color.font_primary'))
          Text(this.sourceSummaryText())
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(13)
            .lineHeight(18)
            .fontFeature('"tnum" on')
            .fontColor($r('sys.color.font_secondary'))
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        SymbolIcon({ symbol: $r('sys.symbol.chevron_right'), iconSize: 16, iconColor: $r('sys.color.font_secondary') })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 12, bottom: 12 })
      .constraintSize({ minHeight: 56 })
      .backgroundColor(this.appStyle.palette.cardBackground)
      .borderRadius(20)
      .onClick((): void => { this.openSourceEditor(); })
      .bindSheet($$this.sourceEditorShown, this.SourceEditorSheet(), adaptiveSheet({
        scrollSizeMode: ScrollSizeMode.CONTINUOUS,
        height: SheetSize.LARGE,
        systemMaterial: this.appStyle.sheetMaterial(),
        showClose: false,
        keyboardAvoidMode: SheetKeyboardAvoidMode.TRANSLATE_AND_RESIZE
      }))
    } else if (this.sheetMode === 'delete') {
      Text($r('app.string.rule_set_delete', this.selected.name)).fontColor($r('sys.color.font_secondary'))
    }
  }

  @Builder
  PreviewSheet() {
    SourceCodeViewer({
      titleText: this.selected.name,
      sourceText: this.sourceText,
      mode: this.ruleSetSourceMode(),
      showHeader: true,
      noticeText: this.truncated ? $r('app.string.rule_set_preview_partial') : '',
      noticeTone: 'warning',
      reduceMotion: this.reduceMotion,
      onClose: (): void => { this.previewShown = false; }
    })
  }

  @Builder
  SourceEditorSheet() {
    Column() {
      Row({ space: HEADER_GAP }) {
        Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.TEXTUAL, stateEffect: true }) {
          SymbolIcon({ symbol: $r('sys.symbol.xmark'), iconSize: HEADER_ICON_SIZE, iconColor: $r('sys.color.font_primary') })
        }
        .attributeModifier(HEADER_ACTION)
        .systemMaterial(this.appStyle.headerMaterial())
        .accessibilityText($r('app.string.action_cancel'))
        .onClick((): void => { this.sourceEditorShown = false; })
        Text(this.nameText.trim() !== '' ? this.nameText.trim() : $r('app.string.rule_set_edit_source'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(COMPACT_TITLE_SIZE)
          .lineHeight(COMPACT_TITLE_LINE_HEIGHT)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .textAlign(TextAlign.Center)
          .layoutWeight(1)
        Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.TEXTUAL, stateEffect: true }) {
          SymbolIcon({ symbol: $r('sys.symbol.checkmark'), iconSize: HEADER_ICON_SIZE, iconColor: this.appStyle.palette.brand })
        }
        .attributeModifier(HEADER_ACTION)
        .systemMaterial(this.appStyle.headerMaterial())
        .accessibilityText($r('app.string.action_done'))
        .onClick((): void => { this.confirmSourceEditor(); })
      }
      .width('100%')
      .height(SHEET_HEADER_HEIGHT)
      .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER })

      SourceCodeEditor({
        initialText: this.sourceText,
        language: this.ruleSetEditLanguage(),
        editorEnabled: !this.busy,
        foreground: this.foreground && this.sourceEditorShown,
        reduceMotion: this.reduceMotion,
        controller: this.sourceController
      })
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  SheetBody() {
    Scroll() {
      Column({ space: 14 }) {
        SheetTitleBar({
          heading: this.sheetTitle(),
          closable: !this.busy,
          onClose: (): void => this.closeSheet((): void => { this.sheetShown = false; })
        })
        this.FormFields()
        if (this.issue !== '') {
          Text(this.issue).fontSize(14).fontColor($r('app.color.status_error'))
        }
        if (this.confirmDiscard) {
          Text($r('app.string.added_rules_unsaved')).fontSize(14).fontColor($r('sys.color.font_secondary'))
          Row({ space: 10 }) {
            SecondaryButton({
              label: $r('app.string.added_rules_resume'),
              onPress: (): void => { this.confirmDiscard = false; }
            }).layoutWeight(1)
            PrimaryButton({
              label: $r('app.string.added_rules_discard'),
              danger: true,
              onPress: (): void => { this.sheetShown = false; }
            }).layoutWeight(1)
          }.width('100%')
        } else if (this.sheetMode !== 'preview') {
          Row({ space: 10 }) {
            SecondaryButton({
              label: $r('app.string.action_cancel'),
              available: !this.busy,
              onPress: (): void => this.closeSheet((): void => { this.sheetShown = false; })
            }).layoutWeight(1)
            if (this.sheetMode === 'delete') {
              PrimaryButton({
                label: $r('app.string.action_delete'),
                busyLabel: $r('app.string.action_delete'),
                danger: true,
                busy: this.busy,
                onPress: (): void => { this.run('delete', this.selected); }
              }).layoutWeight(1)
            } else {
              PrimaryButton({
                label: $r('app.string.action_save'),
                busy: this.busy,
                onPress: (): void => { this.save(); }
              }).layoutWeight(1)
            }
          }.width('100%')
        }
      }
      .width('100%').alignItems(HorizontalAlign.Start)
      .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 20, bottom: 24 })
    }
    .width('100%')
    .height(this.sheetMode === 'delete' ? 'auto' : '100%')
    .align(Alignment.Top)
    .nestedScroll({ scrollForward: NestedScrollMode.PARENT_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
  }

  build() {
    ScrollDestination({
      heading: (): void => this.SearchHeading(),
      actions: (): void => this.HeaderMenus(),
      pageShown: (): void => { this.shown = true; if (!this.busy) { this.load(); } },
      pageHidden: (): void => { this.shown = false; },
      handleBack: (): boolean => {
        if (this.sourceEditorShown) {
          this.sourceEditorShown = false;
          return true;
        }
        if (this.previewShown) {
          this.previewShown = false;
          return true;
        }
        if (this.sheetShown) {
          this.closeSheet((): void => { this.sheetShown = false; });
          return true;
        }
        if (this.sorting) {
          this.sorting = false;
          return true;
        }
        if (this.searchShown) {
          this.searchShown = false;
          this.query = '';
          this.refreshRows();
          return true;
        }
        return false;
      }
    }) {
      Stack() {
        // 整页加载和空列表在同一个分支：读完为空时同一只浣熊原地换成空状态。
        if (this.pageLoad.holding || (!this.failed && this.visibleCount === 0)) {
          EmptyState({
            kind: this.pageLoad.holding ? this.pageLoad.kind : this.query.trim() !== '' ? 'noMatch' : 'empty',
            motion: this.motion(),
            title: this.query.trim() !== '' ? $r('app.string.diagnostics_no_matches') : $r('app.string.rule_set_empty')
          })
        } else if (this.failed) {
          EmptyState({
            kind: 'failed', motion: this.motion(), title: $r('app.string.rule_set_failed'),
            actionLabel: $r('app.string.dns_override_retry'), onAction: (): void => { this.load(); }
          })
        } else {
          List({ space: 1 }) {
            LazyForEach(this.rows, (row: RuleSetRowItem) => {
              ListItem() { this.SetRow(row) }
            }, (row: RuleSetRowItem): string => row.key)
              .onMove(this.sorting && !this.busy && this.query.trim() === '' ? (from: number, to: number): void => this.move(from, to) : undefined)
          }
          .width('100%').height('100%')
          .scrollBar(BarState.Off).cachedCount(2, true).contentStartOffset(12).contentEndOffset(24)
          .clipContent(ContentClipMode.SAFE_AREA)
          .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER })
        }
        Column().bindSheet($$this.previewShown, this.PreviewSheet(), adaptiveSheet({
          scrollSizeMode: ScrollSizeMode.CONTINUOUS,
          height: SheetSize.LARGE,
          systemMaterial: this.appStyle.sheetMaterial(),
          showClose: false,
          keyboardAvoidMode: SheetKeyboardAvoidMode.TRANSLATE_AND_RESIZE,
          onDisappear: (): void => { this.sourceText = ''; }
        }))
        Column().bindSheet($$this.sheetShown, this.SheetBody, adaptiveSheet({
          scrollSizeMode: ScrollSizeMode.CONTINUOUS,
          height: this.sheetMode === 'delete' ? SheetSize.FIT_CONTENT : SheetSize.LARGE,
          showClose: false,
          keyboardAvoidMode: SheetKeyboardAvoidMode.TRANSLATE_AND_RESIZE,
          systemMaterial: this.appStyle.sheetMaterial(),
          onWillDismiss: (action: DismissSheetAction): void => this.closeSheet((): void => action.dismiss())
        }))
        Column().bindSheet($$this.actionSheetShown, this.RowActionSheet, adaptiveSheet({
          scrollSizeMode: ScrollSizeMode.CONTINUOUS,
          height: SheetSize.FIT_CONTENT,
          systemMaterial: this.appStyle.sheetMaterial(), showClose: false,
          backgroundColor: this.appStyle.palette.pageBackground
        }))
      }.width('100%').height('100%')
    }
  }
}
