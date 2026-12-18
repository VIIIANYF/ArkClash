import { adaptiveSheet } from '../../components/WindowInsets';
import { ScrollControls } from '../../components/ScrollControls';
import { common } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { checkProxyFilter } from '../../client/ProxyFilterValidation';
import { ObjectActionSheet, SheetActionItem, SheetObjectHeader } from '../../components/ActionSheet';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { DestinationTitle } from '../../components/DestinationTitle';
import { HeaderSearch } from '../../components/HeaderSearch';
import { ScrollDestination } from '../../components/ScrollDestination';
import { EmptyState } from '../../components/EmptyState';
import { PageLoad } from '../../components/PageLoad';
import { KeyedListSource } from '../../components/KeyedListSource';
import { PrimaryButton, SecondaryButton, SHEET_CARD_RADIUS, SheetTitleBar } from '../../components/SheetParts';
import { HEADER_ACTION, HEADER_GAP, HEADER_ICON_SIZE, PAGE_GUTTER } from '../../components/Theme';
import {
  commitProxyFilters, newProxyFilter, PROXY_FILTER_EXPRESSION_LIMIT, PROXY_FILTER_LABEL_LIMIT, proxyFilterProblem,
  ProxyFilterPreset, ProxyFilterSnapshot, readProxyFilters, searchProxyFilters
} from '../../shared/profiles/ProxyFilters';
import { SymbolIcon } from '../../components/SymbolIcon';

class ProxyFilterRowItem {
  readonly key: string;
  readonly preset: ProxyFilterPreset;

  constructor(preset: ProxyFilterPreset) {
    this.key = preset.id;
    this.preset = preset;
  }
}

let cachedProxyFilters: ProxyFilterSnapshot | undefined = undefined;

@ComponentV2
export struct ProxyFiltersPage {
  @Param foreground: boolean = true;
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private loading: boolean = cachedProxyFilters === undefined;
  @Local private loadFailed: boolean = false;
  @Local private saving: boolean = false;
  @Local private searchShown: boolean = false;
  @Local private query: string = '';
  @Local private managing: boolean = false;
  @Local private selectedIds: string[] = [];
  @Local private count: number = 0;
  @Local private visibleIds: string[] = [];
  @Local private firstId: string = '';
  @Local private lastId: string = '';
  @Local private sheetShown: boolean = false;
  @Local private deleting: boolean = false;
  @Local private discardRequested: boolean = false;
  @Local private editing: ProxyFilterPreset | undefined = undefined;
  @Local private labelDraft: string = '';
  @Local private expressionDraft: string = '';
  @Local private issue: ResourceStr = '';
  @Local private actionPreset?: ProxyFilterPreset;
  @Local private actionSheetShown: boolean = false;
  @Local private pageLoad: PageLoad = new PageLoad();

  private snapshot: ProxyFilterSnapshot = cachedProxyFilters ?? { revision: '', presets: [] };
  private shown: boolean = false;
  private rows: KeyedListSource<ProxyFilterRowItem> = new KeyedListSource<ProxyFilterRowItem>();

  aboutToAppear(): void {
    if (cachedProxyFilters !== undefined) {
      this.publish(cachedProxyFilters);
    } else {
      this.pageLoad.begin();
    }
  }

  aboutToDisappear(): void {
    this.pageLoad.dispose();
  }

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private async load(): Promise<void> {
    const silent = cachedProxyFilters !== undefined;
    if (!silent) {
      this.loading = true;
      this.pageLoad.begin();
    }
    try {
      this.publish(await readProxyFilters(this.context().filesDir));
      this.loadFailed = false;
    } catch (_error) {
      if (!silent) {
        this.loadFailed = true;
      }
    } finally {
      this.loading = false;
      this.pageLoad.end(!this.loadFailed && this.visibleIds.length > 0, this.foreground);
    }
  }

  private publish(snapshot: ProxyFilterSnapshot): void {
    cachedProxyFilters = snapshot;
    this.snapshot = snapshot;
    this.count = snapshot.presets.length;
    this.refreshRows();
  }

  private refreshRows(): void {
    const visible = searchProxyFilters(this.snapshot.presets, this.query);
    this.visibleIds = visible.map((preset: ProxyFilterPreset): string => preset.id);
    this.firstId = this.visibleIds[0] ?? '';
    this.lastId = this.visibleIds[this.visibleIds.length - 1] ?? '';
    const available = new Set<string>(this.snapshot.presets.map((preset: ProxyFilterPreset): string => preset.id));
    this.selectedIds = this.selectedIds.filter((id: string): boolean => available.has(id));
    this.rows.replace(visible.map((preset: ProxyFilterPreset): ProxyFilterRowItem => new ProxyFilterRowItem(preset)));
  }

  private toast(message: ResourceStr): void {
    if (this.shown && this.foreground) {
      this.getUIContext().getPromptAction().showToast({ message: message });
    }
  }

  private errorText(reason: string): Resource {
    switch (reason) {
      case 'proxy_filter_label': return $r('app.string.proxy_filter_label_invalid');
      case 'proxy_filter_duplicate': return $r('app.string.proxy_filter_duplicate');
      case 'proxy_filter_expression': return $r('app.string.proxy_filter_expression_invalid');
      case 'proxy_filter_core': return $r('app.string.added_rules_unavailable');
      case 'proxy_filter_conflict': return $r('app.string.added_rules_conflict');
      default: return $r('app.string.proxy_filter_error');
    }
  }

  private toggleSearch(): void {
    this.searchShown = !this.searchShown;
    if (!this.searchShown) {
      this.query = '';
      this.refreshRows();
    }
  }

  private openEditor(preset?: ProxyFilterPreset): void {
    this.editing = preset;
    this.labelDraft = preset?.label ?? '';
    this.expressionDraft = preset?.expression ?? '';
    this.deleting = false;
    this.issue = '';
    this.discardRequested = false;
    this.sheetShown = true;
  }

  private closeSheet(dismiss: () => void): void {
    if (this.saving) { return; }
    if (!this.deleting && (this.labelDraft !== (this.editing?.label ?? '') ||
      this.expressionDraft !== (this.editing?.expression ?? ''))) {
      this.discardRequested = !this.discardRequested;
      return;
    }
    dismiss();
  }

  private async saveEditor(): Promise<void> {
    if (this.saving) { return; }
    const original = this.editing;
    const preset = newProxyFilter(this.labelDraft, this.expressionDraft, original?.id);
    const problem = proxyFilterProblem(preset, this.snapshot.presets);
    if (problem !== '') {
      this.issue = this.errorText(problem);
      return;
    }
    const next = this.snapshot.presets.slice();
    if (original === undefined) {
      next.push(preset);
    } else {
      const index = next.findIndex((stored: ProxyFilterPreset): boolean => stored.id === original.id);
      if (index < 0 || next[index].label !== original.label || next[index].expression !== original.expression) {
        this.issue = this.errorText('proxy_filter_conflict');
        return;
      }
      next[index] = preset;
    }
    this.saving = true;
    try {
      if (preset.expression !== original?.expression) {
        const invalidPart = await checkProxyFilter(this.context(), preset.expression);
        if (invalidPart > 0) {
          this.issue = $r('app.string.proxy_filter_regex_error', invalidPart);
          return;
        }
      }
      this.publish(await commitProxyFilters(this.context().filesDir, this.snapshot.revision, next));
      this.sheetShown = false;
      this.toast($r('app.string.proxy_filter_saved'));
    } catch (error) {
      const reason = (error as Error).message;
      if (reason === 'proxy_filter_conflict') { await this.load(); }
      this.issue = this.errorText(reason);
    } finally {
      this.saving = false;
    }
  }

  private visibleSelection(): string[] {
    const ids = new Set<string>(this.visibleIds);
    return this.selectedIds.filter((id: string): boolean => ids.has(id));
  }

  private selectVisible(): void {
    const selected = new Set<string>(this.selectedIds);
    const all = this.visibleIds.every((id: string): boolean => selected.has(id));
    for (const id of this.visibleIds) {
      if (all) { selected.delete(id); } else { selected.add(id); }
    }
    this.selectedIds = Array.from(selected);
  }

  private onRow(preset: ProxyFilterPreset): void {
    if (!this.managing) {
      this.openEditor(preset);
      return;
    }
    this.selectedIds = this.selectedIds.includes(preset.id) ?
      this.selectedIds.filter((id: string): boolean => id !== preset.id) : this.selectedIds.concat(preset.id);
  }

  private async commitList(presets: ProxyFilterPreset[]): Promise<void> {
    if (this.saving) { return; }
    this.saving = true;
    try {
      this.publish(await commitProxyFilters(this.context().filesDir, this.snapshot.revision, presets));
      this.sheetShown = false;
      if (this.count === 0) { this.managing = false; }
    } catch (error) {
      this.refreshRows();
      const reason = (error as Error).message;
      if (reason === 'proxy_filter_conflict') { await this.load(); }
      this.toast(this.errorText(reason));
    } finally {
      this.saving = false;
    }
  }

  private move(from: number, to: number): void {
    if (from === to || from < 0 || to < 0 || from >= this.count || to >= this.count) { return; }
    const next = this.snapshot.presets.slice();
    const moved = next.splice(from, 1)[0];
    next.splice(to, 0, moved);
    this.commitList(next);
  }

  private deleteSelected(): void {
    const selected = new Set<string>(this.visibleSelection());
    this.commitList(this.snapshot.presets.filter((item: ProxyFilterPreset): boolean => !selected.has(item.id)));
  }

  private back(): boolean {
    if (this.sheetShown) {
      this.closeSheet((): void => { this.sheetShown = false; });
      return true;
    }
    if (this.managing) {
      this.managing = false;
      this.selectedIds = [];
      return true;
    }
    if (this.searchShown) {
      this.toggleSearch();
      return true;
    }
    return false;
  }

  @Builder
  HeaderTitle() {
    DestinationTitle({ titleText: $r('app.string.proxy_filters_title') })
  }

  @Builder
  SearchHeading() {
    // 搜索圆键原地向左伸展到返回键旁，盖住标题；标题栏高度和列表都不动。
    HeaderSearch({
      title: (): void => this.HeaderTitle(),
      open: this.searchShown,
      query: this.query,
      placeholder: $r('app.string.proxy_filter_search'),
      searchLabel: $r('app.string.diagnostics_search'),
      clearLabel: $r('app.string.header_search_clear'),
      closeLabel: $r('app.string.header_search_close'),
      leadingGap: HEADER_GAP,
      trailingGap: HEADER_GAP,
      available: !this.loadFailed && !this.loading,
      motionEnabled: true,
      onOpen: (): void => { this.searchShown = true; },
      onClose: (): void => { if (this.searchShown) { this.toggleSearch(); } },
      onQuery: (text: string): void => { this.query = text; this.refreshRows(); }
    })
  }

  @Builder
  HeaderMenus() {
    Row({ space: HEADER_GAP }) {
      if (this.managing) {
        ProxyFilterHeaderButton({ icon: $r('sys.symbol.checkmark'), label: $r('app.string.dash_done'),
          available: !this.saving, onPress: (): void => { this.managing = false; this.selectedIds = []; } })
        ProxyFilterHeaderButton({ icon: $r('sys.symbol.checkmark_circle'), label: $r('app.string.added_rules_select_all'),
          available: this.visibleIds.length > 0 && !this.saving, onPress: (): void => this.selectVisible() })
        ProxyFilterHeaderButton({ icon: $r('sys.symbol.trash'), label: $r('app.string.action_delete'),
          available: this.visibleSelection().length > 0 && !this.saving, onPress: (): void => {
            this.deleting = true;
            this.sheetShown = true;
          } })
      } else {
        if (this.count > 0) {
          ProxyFilterHeaderButton({ icon: $r('sys.symbol.square_and_pencil'), label: $r('app.string.action_edit'),
            available: !this.saving, onPress: (): void => { this.managing = true; } })
        }
        ProxyFilterHeaderButton({ icon: $r('sys.symbol.plus'), label: $r('app.string.action_add'),
          available: !this.loadFailed && !this.loading && !this.saving, onPress: (): void => this.openEditor() })
      }
    }.height('100%').alignItems(VerticalAlign.Center).padding({ right: PAGE_GUTTER })
  }

  @Builder
  FilterList() {
    List() {
      LazyForEach(this.rows, (item: ProxyFilterRowItem) => {
        ListItem() {
          ProxyFilterRow({ preset: item.preset, first: item.key === this.firstId, last: item.key === this.lastId,
            managing: this.managing, selected: this.selectedIds.includes(item.key),
            sortable: this.query.trim() === '', onTap: (): void => this.onRow(item.preset),
            onLongPress: (): void => {
              if (!this.managing && !this.saving) {
                this.actionPreset = item.preset;
                this.actionSheetShown = true;
              }
            } })
        }
      }, (item: ProxyFilterRowItem): string => item.key)
        .onMove(this.managing && !this.saving && this.query.trim() === '' ?
          (from: number, to: number): void => this.move(from, to) : undefined)
    }
    .width('100%').layoutWeight(1).scrollBar(BarState.Off).cachedCount(2, true)
    .clipContent(ContentClipMode.SAFE_AREA)
    .contentStartOffset(12).contentEndOffset(24).padding({ left: PAGE_GUTTER, right: PAGE_GUTTER })
  }

  @Builder
  FilterControls() {
  }

  @Builder
  Content() {
    ScrollControls({ controls: (): void => this.FilterControls() }) {
      // 整页加载和空列表在同一个分支：读完为空时同一只浣熊原地换成空状态。
      if (this.pageLoad.holding || (!this.loadFailed && this.visibleIds.length === 0)) {
        EmptyState({ kind: this.pageLoad.holding ? this.pageLoad.kind : this.query.trim() !== '' ? 'noMatch' : 'empty',
          motion: this.foreground,
          title: this.query.trim() !== '' ? $r('app.string.diagnostics_no_matches') : $r('app.string.proxy_filter_empty')
        }).layoutWeight(1)
      } else if (this.loadFailed) {
        EmptyState({ kind: 'failed', motion: this.foreground, title: $r('app.string.proxy_filter_error'),
          actionLabel: $r('app.string.dns_override_retry'), onAction: (): void => { this.load(); } }).layoutWeight(1)
      } else {
        this.FilterList()
      }
    }
  }

  @Builder
  SheetBody() {
    Column({ space: 14 }) {
      SheetTitleBar({
        heading: this.deleting ? $r('app.string.action_delete') :
          this.editing === undefined ? $r('app.string.action_add') : $r('app.string.action_edit'),
        subheading: this.deleting ? $r('app.string.proxy_filter_delete', this.visibleSelection().length) : '',
        closable: !this.saving,
        onClose: (): void => this.closeSheet((): void => { this.sheetShown = false; })
      })
      if (!this.deleting) {
        Column() {
          Row({ space: 12 }) {
            Text($r('app.string.proxy_filter_label')).fontSize(16)
            TextInput({ text: this.labelDraft, placeholder: $r('app.string.profile_field_required') })
              .layoutWeight(1).backgroundColor(Color.Transparent).textAlign(TextAlign.End)
              .maxLength(PROXY_FILTER_LABEL_LIMIT).height(52).enterKeyType(EnterKeyType.Next)
              .caretColor(this.appStyle.palette.brand)
              .onChange((text: string): void => { this.labelDraft = text; this.issue = ''; })
          }.width('100%').padding({ left: 16, right: 12 })
          Divider().margin({ left: 16, right: 16 }).color(this.appStyle.palette.divider)
          Row({ space: 12 }) {
            Text($r('app.string.proxy_filter_regex')).fontSize(16)
            TextInput({ text: this.expressionDraft, placeholder: '(?i)hk|hong\\s*kong' })
              .layoutWeight(1).backgroundColor(Color.Transparent).textAlign(TextAlign.End).fontFamily('monospace')
              .height(52).maxLength(PROXY_FILTER_EXPRESSION_LIMIT)
              .caretColor(this.appStyle.palette.brand)
              .onChange((text: string): void => { this.expressionDraft = text; this.issue = ''; })
              .onSubmit((): void => { this.saveEditor(); })
          }.width('100%').padding({ left: 16, right: 12 })
        }.width('100%').backgroundColor(this.appStyle.palette.cardBackground).borderRadius(SHEET_CARD_RADIUS).clip(true)
        if (this.issue !== '') {
          Text(this.issue).fontSize(14).fontColor($r('app.color.status_error')).width('100%')
        }
      }
      if (this.discardRequested && !this.deleting) {
        Text($r('app.string.added_rules_unsaved'))
          .fontSize(14).fontColor($r('sys.color.font_secondary')).width('100%')
        Row({ space: 10 }) {
          SecondaryButton({
            label: $r('app.string.added_rules_resume'),
            onPress: (): void => { this.discardRequested = false; }
          }).layoutWeight(1)
          PrimaryButton({
            label: $r('app.string.added_rules_discard'),
            danger: true,
            onPress: (): void => { this.sheetShown = false; }
          }).layoutWeight(1)
        }.width('100%')
      } else {
        Row({ space: 10 }) {
          SecondaryButton({
            label: $r('app.string.action_cancel'),
            onPress: (): void => { if (!this.saving) { this.closeSheet((): void => { this.sheetShown = false; }); } }
          }).layoutWeight(1)
          if (this.deleting) {
            PrimaryButton({
              label: $r('app.string.action_delete'),
              busyLabel: $r('app.string.action_delete'),
              danger: true,
              busy: this.saving,
              onPress: (): void => { this.deleteSelected(); }
            }).layoutWeight(1)
          } else {
            PrimaryButton({
              label: $r('app.string.action_save'),
              busy: this.saving,
              onPress: (): void => { this.saveEditor(); }
            }).layoutWeight(1)
          }
        }.width('100%')
      }
    }
    .width('100%')
    .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 20, bottom: 24 })
  }

  private async copyExpression(expression: string): Promise<void> {
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, expression);
      await pasteboard.getSystemPasteboard().setData(data);
      this.toast($r('app.string.added_rules_copied'));
    } catch (_error) {
      this.toast($r('app.string.dash_copy_failed'));
    }
  }

  private handlePresetAction(key: string): void {
    const preset = this.actionPreset;
    this.actionSheetShown = false;
    if (preset === undefined) { return; }
    if (key === 'edit') {
      this.openEditor(preset);
    } else if (key === 'copy') {
      this.copyExpression(preset.expression);
    } else if (key === 'delete') {
      this.selectedIds = [preset.id];
      this.deleting = true;
      this.issue = '';
      this.sheetShown = true;
    }
  }

  @Builder
  RowActionSheet() {
    if (this.actionPreset !== undefined) {
      ObjectActionSheet({
        header: {
          badgeIcon: $r('sys.symbol.line_3_horizontal'),
          badgeTint: 'brand',
          title: this.actionPreset.label,
          subtitle: this.actionPreset.expression
        } as SheetObjectHeader,
        actions: [
          { key: 'edit', label: $r('app.string.action_edit'), icon: $r('sys.symbol.square_and_pencil') },
          { key: 'copy', label: $r('app.string.ext_copy_expression'), icon: $r('sys.symbol.rectangle_on_rectangle') }
        ] as SheetActionItem[],
        dangerActions: [
          { key: 'delete', label: $r('app.string.action_delete'), icon: $r('sys.symbol.trash'), danger: true }
        ] as SheetActionItem[],
        onAction: (key: string): void => this.handlePresetAction(key)
      })
    }
  }

  build() {
    ScrollDestination({
      heading: (): void => this.SearchHeading(),
      actions: (): void => this.HeaderMenus(),
      pageShown: (): void => { this.shown = true; if (!this.saving) { this.load(); } },
      pageHidden: (): void => { this.shown = false; },
      handleBack: (): boolean => this.back()
    }) {
      Stack() {
        this.Content()
        Column().bindSheet($$this.actionSheetShown, this.RowActionSheet, adaptiveSheet({
          scrollSizeMode: ScrollSizeMode.CONTINUOUS,
          height: SheetSize.FIT_CONTENT,
          systemMaterial: this.appStyle.sheetMaterial(), showClose: false,
          backgroundColor: this.appStyle.palette.pageBackground
        }))
      }
        .width('100%').height('100%')
        .bindSheet($$this.sheetShown, this.SheetBody, adaptiveSheet({
          scrollSizeMode: ScrollSizeMode.CONTINUOUS,
          height: SheetSize.FIT_CONTENT, showClose: false,
          keyboardAvoidMode: SheetKeyboardAvoidMode.TRANSLATE_AND_RESIZE,
          systemMaterial: this.appStyle.sheetMaterial(),
          onWillDismiss: (action: DismissSheetAction): void => this.closeSheet((): void => action.dismiss())
        }))
    }
  }
}

@ComponentV2
struct ProxyFilterHeaderButton {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require icon: Resource;
  @Param @Require label: Resource;
  @Param available: boolean = true;
  @Event onPress: () => void = (): void => {};

  build() {
    Button({ type: ButtonType.Circle }) {
      SymbolIcon({ symbol: this.icon, iconSize: HEADER_ICON_SIZE, iconColor: $r('sys.color.font_primary') })
    }
    .attributeModifier(HEADER_ACTION).systemMaterial(this.appStyle.headerMaterial())
    .accessibilityText(this.label).enabled(this.available).onClick((): void => this.onPress())
  }
}

@ComponentV2
@ReusableV2
struct ProxyFilterRow {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require preset: ProxyFilterPreset;
  @Param first: boolean = false;
  @Param last: boolean = false;
  @Param managing: boolean = false;
  @Param selected: boolean = false;
  @Param sortable: boolean = false;
  @Event onTap: () => void = () => {};
  @Event onLongPress: () => void = () => {};

  build() {
    Column() {
      Row({ space: 12 }) {
        Stack() {
          SymbolIcon({ symbol: $r('sys.symbol.line_3_horizontal'), iconSize: 22, iconColor: this.appStyle.palette.brand })
        }
        .width(40)
        .height(40)
        .flexShrink(0)

        Column({ space: 3 }) {
          Text(this.preset.label).fontSize(16).fontFamily(this.appStyle.fontFamily)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).fontColor($r('sys.color.font_primary'))
          Text(this.preset.expression).fontSize(13).fontFamily('monospace').fontColor(this.appStyle.palette.brand)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        if (this.managing) {
          SymbolIcon({ symbol: this.selected ? $r('sys.symbol.checkmark_circle') : $r('sys.symbol.circle'), iconSize: 20, iconColor: this.selected ? this.appStyle.palette.brand : $r('sys.color.font_tertiary') })
          if (this.sortable) {
            SymbolIcon({ symbol: $r('sys.symbol.line_3_horizontal'), iconSize: 17, iconColor: $r('sys.color.font_tertiary') })
          }
        }
      }.width('100%').constraintSize({ minHeight: 58 }).padding({ left: 16, right: 16, top: 9, bottom: 9 })
      if (!this.last) {
        Divider().color(this.appStyle.palette.divider).margin({ left: 16, right: 16 })
      }
    }
    .width('100%')
    .backgroundColor(this.selected ? this.appStyle.palette.tileBackground : this.appStyle.palette.cardBackground)
    .borderRadius({ topLeft: this.first ? 22 : 0, topRight: this.first ? 22 : 0,
      bottomLeft: this.last ? 22 : 0, bottomRight: this.last ? 22 : 0 })
    .accessibilitySelected(this.selected).onClick((): void => this.onTap())
    .gesture(LongPressGesture().onAction((): void => { this.onLongPress(); }))
  }
}
