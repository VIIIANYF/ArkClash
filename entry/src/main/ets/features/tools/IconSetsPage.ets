import { adaptiveSheet } from '../../components/WindowInsets';
import { ScrollControls } from '../../components/ScrollControls';
import { common } from '@kit.AbilityKit';
import { documentFileName, pickDocumentFile } from '../../client/DocumentPicker';
import { fetchIconSet } from '../../client/IconSetDownloads';
import { ObjectActionSheet, SheetActionItem, SheetObjectHeader } from '../../components/ActionSheet';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { DestinationTitle } from '../../components/DestinationTitle';
import {
  HEADER_MENU_FONT, HEADER_MENU_RADIUS, HEADER_MENU_WIDTH, HeaderMenuActionButton, HeaderMoreButton, InlineMoreButton
} from '../../components/HeaderMenu';
import { HeaderSearch } from '../../components/HeaderSearch';
import { menuIcon } from '../../components/MenuIcon';
import { ScrollDestination } from '../../components/ScrollDestination';
import { EmptyState } from '../../components/EmptyState';
import { PageLoad } from '../../components/PageLoad';
import { IconSetGrid, IconSetThumbnail } from '../../components/IconSetGrid';
import { KeyedListSource } from '../../components/KeyedListSource';
import { PrimaryButton, SecondaryButton, SHEET_CARD_RADIUS, SheetTitleBar } from '../../components/SheetParts';
import { HEADER_ACTION, HEADER_GAP, HEADER_ICON_SIZE, PAGE_GUTTER } from '../../components/Theme';
import { IconSetSnapshot, ProfileIconSet } from '../../shared/profiles/IconSetModel';
import { commitIconSets, emptyIconSets, importIconSetFile, readIconSets } from '../../shared/profiles/IconSets';
import { SymbolIcon } from '../../components/SymbolIcon';

class IconSetRowItem {
  readonly key: string;
  readonly set: ProfileIconSet;

  constructor(set: ProfileIconSet) {
    this.key = set.id;
    this.set = set;
  }
}

let cachedIconSets: IconSetSnapshot | undefined = undefined;

@ComponentV2
export struct IconSetsPage {
  @Param foreground: boolean = true;
  @Event onPreview: (id: string) => void = (_id: string): void => {};
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private snapshot: IconSetSnapshot = cachedIconSets ?? emptyIconSets();
  @Local private loading: boolean = cachedIconSets === undefined;
  @Local private loadFailed: boolean = false;
  @Local private pageLoad: PageLoad = new PageLoad();
  @Local private busy: boolean = false;
  @Local private sorting: boolean = false;
  @Local private searchShown: boolean = false;
  @Local private query: string = '';
  @Local private visibleCount: number = 0;
  @Local private firstId: string = '';
  @Local private lastId: string = '';
  @Local private actionSet?: ProfileIconSet;
  @Local private actionSheetShown: boolean = false;
  @Local private sheetShown: boolean = false;
  @Local private deleting: boolean = false;
  @Local private current?: ProfileIconSet;
  @Local private labelDraft: string = '';
  @Local private urlDraft: string = '';
  @Local private issue: ResourceStr = '';
  @Local private discard: boolean = false;
  private shown: boolean = false;
  private rows: KeyedListSource<IconSetRowItem> = new KeyedListSource<IconSetRowItem>();

  aboutToAppear(): void {
    if (cachedIconSets !== undefined) {
      this.publish(cachedIconSets);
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

  private publish(snapshot: IconSetSnapshot): void {
    cachedIconSets = snapshot;
    this.snapshot = snapshot;
    this.refreshRows();
    if (snapshot.sets.length < 2) { this.sorting = false; }
  }

  private refreshRows(): void {
    const keyword = this.query.trim().toLowerCase();
    const filtered = keyword === '' ? this.snapshot.sets : this.snapshot.sets.filter((set: ProfileIconSet): boolean =>
      set.name.toLowerCase().includes(keyword) || set.url.toLowerCase().includes(keyword));
    this.visibleCount = filtered.length;
    this.firstId = filtered[0]?.id ?? '';
    this.lastId = filtered[filtered.length - 1]?.id ?? '';
    this.rows.replace(filtered.map((set: ProfileIconSet): IconSetRowItem => new IconSetRowItem(set)));
  }

  private async syncAllRemote(): Promise<void> {
    if (this.busy) { return; }
    const remotes = this.snapshot.sets.filter((set: ProfileIconSet): boolean => set.url !== '');
    if (remotes.length === 0) {
      this.toast($r('app.string.ext_no_remote_to_sync'));
      return;
    }
    this.busy = true;
    try {
      for (const set of remotes) {
        const latest = this.snapshot.sets.find((entry: ProfileIconSet): boolean => entry.id === set.id);
        if (latest === undefined || latest.url === '') { continue; }
        this.publish(await fetchIconSet(this.context(), this.snapshot, latest.url, latest.name, latest.id));
      }
      this.toast($r('app.string.rule_set_synced'));
    } catch (error) {
      this.toast(this.errorText(error as Error));
    } finally {
      this.busy = false;
    }
  }

  private openRowActions(set: ProfileIconSet): void {
    if (this.sorting || this.busy) { return; }
    this.actionSet = set;
    this.actionSheetShown = true;
  }

  private handleRowAction(key: string): void {
    const set = this.actionSet;
    this.actionSheetShown = false;
    if (set === undefined) { return; }
    if (key === 'preview') {
      this.onPreview(set.id);
    } else if (key === 'sync') {
      this.sync(set);
    } else if (key === 'options') {
      this.open(set);
    } else if (key === 'delete') {
      this.open(set, true);
    }
  }

  private async load(): Promise<void> {
    if (this.busy) { return; }
    const silent = cachedIconSets !== undefined;
    if (!silent) {
      this.loading = true;
      this.pageLoad.begin();
    }
    try {
      this.publish(await readIconSets(this.context().filesDir));
      this.loadFailed = false;
    } catch (_error) {
      if (!silent) { this.loadFailed = true; }
    } finally {
      this.loading = false;
      this.pageLoad.end(!this.loadFailed && this.visibleCount > 0, this.foreground);
    }
  }

  private toast(message: ResourceStr): void {
    if (this.shown && this.foreground) { this.getUIContext().getPromptAction().showToast({ message: message }); }
  }

  private errorText(error: Error): Resource {
    switch (error.message) {
      case 'icon_set_input': return $r('app.string.icon_set_input');
      case 'icon_set_invalid': return $r('app.string.icon_set_invalid');
      case 'icon_set_size': return $r('app.string.icon_set_size');
      case 'icon_set_download':
      case 'timeout': return $r('app.string.icon_set_download_error');
      case 'icon_set_conflict': return $r('app.string.icon_set_conflict');
      default: return $r('app.string.icon_set_error');
    }
  }

  private async change(operation: () => Promise<IconSetSnapshot | undefined>, message: Resource): Promise<void> {
    if (this.busy) { return; }
    this.busy = true;
    this.issue = '';
    let refresh = false;
    try {
      const updated = await operation();
      if (updated === undefined) { return; }
      this.publish(updated);
      this.sheetShown = false;
      this.toast(message);
    } catch (error) {
      const failure = error as Error;
      refresh = failure.message === 'icon_set_conflict';
      if (this.sheetShown) { this.issue = this.errorText(failure); } else { this.toast(this.errorText(failure)); }
      this.publish(this.snapshot);
    } finally {
      this.busy = false;
      if (refresh) { await this.load(); }
    }
  }

  private importFile(): void {
    this.change(async (): Promise<IconSetSnapshot | undefined> => {
      const uri = await pickDocumentFile(this.context());
      if (uri === undefined) { return undefined; }
      return importIconSetFile(this.context().filesDir, this.snapshot, uri, documentFileName(uri));
    }, $r('app.string.icon_set_saved'));
  }

  private open(item?: ProfileIconSet, deleting: boolean = false): void {
    this.current = item;
    this.labelDraft = item?.name ?? '';
    this.urlDraft = item?.url ?? '';
    this.deleting = deleting;
    this.issue = '';
    this.discard = false;
    this.sheetShown = true;
  }

  private close(dismiss: () => void): void {
    if (this.busy) { return; }
    if (!this.deleting && (this.labelDraft !== (this.current?.name ?? '') ||
      this.urlDraft !== (this.current?.url ?? ''))) {
      this.discard = !this.discard;
      return;
    }
    dismiss();
  }

  private save(): void {
    if (this.busy) { return; }
    const item = this.current;
    const name = this.labelDraft.trim();
    const source = this.urlDraft.trim();
    const latest = this.snapshot.sets.find((entry: ProfileIconSet): boolean => entry.id === item?.id);
    if (item !== undefined && (latest === undefined || latest.name !== item.name || latest.url !== item.url)) {
      this.issue = $r('app.string.icon_set_conflict');
      return;
    }
    if (item === undefined || source !== item.url) {
      this.change((): Promise<IconSetSnapshot> =>
        fetchIconSet(this.context(), this.snapshot, source, name, item?.id), $r('app.string.icon_set_saved'));
      return;
    }
    if (name === '') {
      this.issue = $r('app.string.icon_set_input');
      return;
    }
    const result = this.snapshot.sets.map((entry: ProfileIconSet): ProfileIconSet => entry.id !== item.id ? entry :
      ({ id: entry.id, name: name, url: entry.url, updatedAt: entry.updatedAt, icons: entry.icons }));
    this.change((): Promise<IconSetSnapshot> => commitIconSets(this.context().filesDir, this.snapshot.revision, result),
      $r('app.string.icon_set_saved'));
  }

  private remove(): void {
    const id = this.current?.id ?? '';
    const items = this.snapshot.sets.filter((item: ProfileIconSet): boolean => item.id !== id);
    this.change((): Promise<IconSetSnapshot> => commitIconSets(this.context().filesDir, this.snapshot.revision, items),
      $r('app.string.icon_set_saved'));
  }

  private sync(item: ProfileIconSet): void {
    this.change((): Promise<IconSetSnapshot> =>
      fetchIconSet(this.context(), this.snapshot, item.url, '', item.id), $r('app.string.icon_set_synced'));
  }

  private move(from: number, to: number): void {
    const items = this.snapshot.sets.slice();
    if (from === to || from < 0 || to < 0 || from >= items.length || to >= items.length) { return; }
    items.splice(to, 0, items.splice(from, 1)[0]);
    this.change((): Promise<IconSetSnapshot> => commitIconSets(this.context().filesDir, this.snapshot.revision, items),
      $r('app.string.icon_set_saved'));
  }

  private back(): boolean {
    if (this.sheetShown) {
      this.close((): void => { this.sheetShown = false; });
      return true;
    }
    if (this.sorting) { this.sorting = false; return true; }
    return false;
  }

  @Builder
  HeaderTitle() {
    DestinationTitle({ titleText: $r('app.string.icon_sets_title') })
  }

  @Builder
  AddMenu() {
    Menu() {
      MenuItem({ content: $r('app.string.script_import_url') }).onClick((): void => this.open())
      MenuItem({ content: $r('app.string.action_import_file') }).onClick((): void => this.importFile())
    }
    .font(HEADER_MENU_FONT)
    .width(HEADER_MENU_WIDTH)
    .radius(HEADER_MENU_RADIUS)
  }

  private hasMoreActions(): boolean {
    return this.snapshot.sets.some((set: ProfileIconSet): boolean => set.url !== '') ||
      (this.snapshot.sets.length > 1 && this.query.trim() === '');
  }

  @Builder
  MoreMenu() {
    Menu() {
      if (this.snapshot.sets.some((set: ProfileIconSet): boolean => set.url !== '')) {
        MenuItem({ content: $r('app.string.ext_sync_all'), startIcon: menuIcon($r('sys.symbol.arrow_2_circlepath')) })
          .onClick((): void => { this.syncAllRemote(); })
      }
      if (this.snapshot.sets.length > 1 && this.query.trim() === '') {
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
      available: !this.loading && !this.loadFailed && !this.sorting,
      onOpen: (): void => { this.searchShown = true; },
      onClose: (): void => { this.searchShown = false; this.query = ''; this.refreshRows(); },
      onQuery: (text: string): void => { this.query = text; this.refreshRows(); }
    })
  }

  @Builder
  HeaderMenus() {
    Row({ space: HEADER_GAP }) {
      if (this.sorting) {
        Button({ type: ButtonType.Circle }) {
          SymbolIcon({ symbol: $r('sys.symbol.checkmark'), iconSize: HEADER_ICON_SIZE, iconColor: $r('sys.color.font_primary') })
        }
        .attributeModifier(HEADER_ACTION).systemMaterial(this.appStyle.headerMaterial())
        .enabled(!this.busy && !this.loading && !this.loadFailed)
        .accessibilityText($r('app.string.action_done')).onClick((): void => { this.sorting = false; })
      } else {
        HeaderMenuActionButton({
          menu: (): void => this.AddMenu(),
          icon: $r('sys.symbol.plus'),
          label: $r('app.string.action_add'),
          available: !this.busy && !this.loading && !this.loadFailed,
          busy: this.busy && !this.sheetShown,
          busySize: 22
        })
        if (this.hasMoreActions()) {
          HeaderMoreButton({
            menu: (): void => this.MoreMenu(),
            available: !this.busy && !this.loading && !this.loadFailed
          })
        }
      }
    }.height('100%').alignItems(VerticalAlign.Center).padding({ right: PAGE_GUTTER })
  }

  @Builder
  RowActionSheet() {
    if (this.actionSet !== undefined) {
      ObjectActionSheet({
        header: {
          badgeIcon: $r('sys.symbol.picture'),
          badgeTint: this.actionSet.url !== '' ? 'brand' : 'neutral',
          title: this.actionSet.name,
          subtitle: `${this.actionSet.icons.length}`
        } as SheetObjectHeader,
        actions: this.actionSet.url !== '' ? [
          { key: 'preview', label: $r('app.string.icon_sets_title'), icon: $r('sys.symbol.picture') },
          { key: 'sync', label: $r('app.string.rule_set_sync'), icon: $r('sys.symbol.arrow_2_circlepath') },
          { key: 'options', label: $r('app.string.network_options'), icon: $r('sys.symbol.slider_horizontal_2') }
        ] as SheetActionItem[] : [
          { key: 'preview', label: $r('app.string.icon_sets_title'), icon: $r('sys.symbol.picture') },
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
  SetList() {
    List({ space: 1 }) {
      LazyForEach(this.rows, (row: IconSetRowItem) => {
        ListItem() {
          IconSetRow({ item: row.set, first: this.firstId === row.key,
            last: this.lastId === row.key, sorting: this.sorting,
            onPreview: (): void => this.onPreview(row.key), onOptions: (): void => this.open(row.set),
            onDelete: (): void => this.open(row.set, true), onSync: (): void => this.sync(row.set),
            onLongPress: (): void => this.openRowActions(row.set) })
        }
      }, (row: IconSetRowItem): string => row.key)
        .onMove(this.sorting && !this.busy && this.query.trim() === '' ? (from: number, to: number): void => this.move(from, to) : undefined)
    }.width('100%').height('100%').scrollBar(BarState.Off)
      .cachedCount(2, true).contentStartOffset(12).contentEndOffset(24)
      .clipContent(ContentClipMode.SAFE_AREA)
      .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER })
  }

  @Builder
  Sheet() {
    Column({ space: 14 }) {
      SheetTitleBar({
        heading: this.deleting ? $r('app.string.action_delete') : this.current !== undefined ?
          $r('app.string.network_options') : $r('app.string.script_import_url'),
        subheading: this.deleting ? $r('app.string.icon_set_delete', this.current?.name ?? '') : '',
        closable: !this.busy,
        onClose: (): void => this.close((): void => { this.sheetShown = false; })
      })
      if (!this.deleting) {
        Column() {
          TextInput({ text: this.labelDraft, placeholder: this.current === undefined ?
            $r('app.string.icon_set_name_optional') : $r('app.string.field_name') })
            .width('100%').height(48).padding({ left: 16, right: 16 }).maxLength(80)
            .backgroundColor(Color.Transparent).caretColor(this.appStyle.palette.brand)
            .onChange((text: string): void => { this.labelDraft = text; this.issue = ''; })
          if (this.current === undefined || this.current.url !== '') {
            Divider().color(this.appStyle.palette.divider).margin({ left: 16, right: 16 })
            TextInput({ text: this.urlDraft, placeholder: 'https://' }).type(InputType.URL)
              .width('100%').height(48).padding({ left: 16, right: 16 }).maxLength(2048)
              .backgroundColor(Color.Transparent).caretColor(this.appStyle.palette.brand)
              .onChange((text: string): void => { this.urlDraft = text; this.issue = ''; })
          }
        }
        .width('100%')
        .backgroundColor(this.appStyle.palette.cardBackground)
        .borderRadius(SHEET_CARD_RADIUS)
        .clip(true)
      }
      if (this.issue !== '') { Text(this.issue).fontSize(14).fontColor($r('app.color.status_error')).width('100%') }
      if (this.discard) {
        Text($r('app.string.added_rules_unsaved'))
          .fontSize(14).fontColor($r('sys.color.font_secondary')).width('100%')
        Row({ space: 10 }) {
          SecondaryButton({
            label: $r('app.string.added_rules_resume'),
            onPress: (): void => { this.discard = false; }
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
            available: !this.busy,
            onPress: (): void => this.close((): void => { this.sheetShown = false; })
          }).layoutWeight(1)
          if (this.deleting) {
            PrimaryButton({
              label: $r('app.string.action_delete'),
              busyLabel: $r('app.string.action_delete'),
              danger: true,
              busy: this.busy,
              onPress: (): void => { this.remove(); }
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
    .width('100%')
    .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 20, bottom: 24 })
  }

  build() {
    ScrollDestination({
      heading: (): void => this.SearchHeading(),
      actions: (): void => this.HeaderMenus(),
      pageShown: (): void => { this.shown = true; this.load(); },
      pageHidden: (): void => { this.shown = false; },
      handleBack: (): boolean => {
        if (this.searchShown) {
          this.searchShown = false;
          this.query = '';
          this.refreshRows();
          return true;
        }
        return this.back();
      }
    }) {
      Stack() {
        // 整页加载和空列表在同一个分支：读完为空时同一只浣熊原地换成空状态。
        if (this.pageLoad.holding || (!this.loadFailed && this.visibleCount === 0)) {
          EmptyState({ kind: this.pageLoad.holding ? this.pageLoad.kind : this.query.trim() !== '' ? 'noMatch' : 'empty',
            motion: this.foreground,
            title: this.query.trim() !== '' ? $r('app.string.diagnostics_no_matches') : $r('app.string.icon_sets_empty') })
        } else if (this.loadFailed) {
          EmptyState({ kind: 'failed', motion: this.foreground, title: $r('app.string.icon_set_error'),
            actionLabel: $r('app.string.action_retry'), onAction: (): void => { this.load(); } })
        } else {
          this.SetList()
        }
        Column().bindSheet($$this.sheetShown, this.Sheet, adaptiveSheet({
          scrollSizeMode: ScrollSizeMode.CONTINUOUS,
          height: SheetSize.FIT_CONTENT, showClose: false,
          keyboardAvoidMode: SheetKeyboardAvoidMode.TRANSLATE_AND_RESIZE,
          systemMaterial: this.appStyle.sheetMaterial(),
          onWillDismiss: (action: DismissSheetAction): void => this.close((): void => action.dismiss())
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

@ComponentV2
@ReusableV2
struct IconSetRow {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require item: ProfileIconSet;
  @Param first: boolean = false;
  @Param last: boolean = false;
  @Param sorting: boolean = false;
  @Event onPreview: () => void = () => {};
  @Event onOptions: () => void = () => {};
  @Event onDelete: () => void = () => {};
  @Event onSync: () => void = () => {};
  @Event onLongPress: () => void = () => {};
  private pendingDelete: boolean = false;

  aboutToRecycle(): void {
    this.pendingDelete = false;
  }

  @Builder
  RowMenu() {
    Menu() {
      if (this.item.url !== '') {
        MenuItem({ content: $r('app.string.rule_set_sync'), startIcon: menuIcon($r('sys.symbol.arrow_clockwise')) })
          .onClick((): void => this.onSync())
      }
      MenuItem({ content: $r('app.string.network_options'), startIcon: menuIcon($r('sys.symbol.slider_horizontal_2')) })
        .onClick((): void => this.onOptions())
      MenuItemGroup() {
        MenuItem({ content: $r('app.string.action_delete'), startIcon: menuIcon($r('sys.symbol.trash'), true) })
          .contentFontColor($r('app.color.status_error'))
          .onClick((): void => { this.pendingDelete = true; })
      }
    }
    .font(HEADER_MENU_FONT)
    .width(HEADER_MENU_WIDTH)
    .radius(HEADER_MENU_RADIUS)
  }

  @Builder
  Label() {
    Row({ space: 12 }) {
      IconSetThumbnail({ source: this.item.icons[0]?.url ?? '', edge: 32 })
      Column({ space: 4 }) {
        Row({ space: 8 }) {
          Text(this.item.name).fontSize(16).fontFamily(this.appStyle.fontFamily).maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis }).constraintSize({ maxWidth: '75%' })
          Text(this.item.icons.length.toString()).fontSize(11).fontColor(this.appStyle.palette.brand)
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .backgroundColor(this.appStyle.palette.selectionTonal).borderRadius(6)
        }.width('100%')
        Text(this.item.url === '' ? $r('app.string.rule_set_local') : $r('app.string.rule_set_remote'))
          .fontSize(13).fontColor($r('sys.color.font_secondary'))
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
    }.width('100%')
  }

  build() {
    Row({ space: 4 }) {
      if (this.sorting) {
        Row() { this.Label() }.layoutWeight(1)
        SymbolIcon({ symbol: $r('sys.symbol.line_3_horizontal'), iconSize: 20, iconColor: $r('sys.color.font_secondary') })
      } else {
        Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
          this.Label()
        }.height(62).layoutWeight(1).padding(0).backgroundColor(Color.Transparent)
          .onClick((): void => this.onPreview())
        InlineMoreButton({
          menu: (): void => this.RowMenu(),
          onMenuDisappear: (): void => {
            if (this.pendingDelete) {
              this.pendingDelete = false;
              this.onDelete();
            }
          }
        })
      }
    }.width('100%').height(64).padding({ left: 16, right: 8 })
      .backgroundColor(this.appStyle.palette.cardBackground)
      .borderRadius({ topLeft: this.first ? 20 : 0, topRight: this.first ? 20 : 0,
        bottomLeft: this.last ? 20 : 0, bottomRight: this.last ? 20 : 0 })
      .gesture(LongPressGesture().onAction((): void => { this.onLongPress(); }))
  }
}

@ComponentV2
export struct IconSetPreviewPage {
  @Param setId: string = '';
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private set?: ProfileIconSet;
  @Local private loading: boolean = cachedIconSets === undefined;
  @Local private query: string = '';

  aboutToAppear(): void {
    if (cachedIconSets !== undefined) {
      this.set = cachedIconSets.sets.find((item: ProfileIconSet): boolean => item.id === this.setId);
      this.loading = false;
    }
  }

  private async load(): Promise<void> {
    const silent = this.set !== undefined;
    if (!silent) { this.loading = true; }
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const snapshot = await readIconSets(context.filesDir);
      cachedIconSets = snapshot;
      this.set = snapshot.sets.find((item: ProfileIconSet): boolean => item.id === this.setId);
    } catch (_error) {
      if (!silent) { this.set = undefined; }
    } finally { this.loading = false; }
  }

  @Builder
  HeaderTitle() {
    DestinationTitle({ titleText: this.set?.name ?? $r('app.string.icon_sets_title') })
  }

  @Builder
  SearchControl() {
    if (!this.loading && this.set !== undefined) {
      TextInput({ text: this.query, placeholder: $r('app.string.icon_set_search') })
        .height(40).margin({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 12 })
        .onChange((text: string): void => { this.query = text; })
    }
  }

  build() {
    ScrollDestination({
      heading: (): void => this.HeaderTitle(),
      pageShown: (): void => { this.load(); }
    }) {
      ScrollControls({ controls: (): void => this.SearchControl() }) {
        if (this.loading) {
          Column() { LoadingProgress().width(30).height(30).color(this.appStyle.palette.brand) }
            .layoutWeight(1).width('100%').justifyContent(FlexAlign.Center)
        } else if (this.set === undefined) {
          EmptyState({ kind: 'failed', title: $r('app.string.icon_set_error'),
            actionLabel: $r('app.string.action_retry'), onAction: (): void => { this.load(); } }).layoutWeight(1)
        } else {
          IconSetGrid({ icons: this.set.icons, query: this.query }).layoutWeight(1)
        }
      }
    }
  }
}
