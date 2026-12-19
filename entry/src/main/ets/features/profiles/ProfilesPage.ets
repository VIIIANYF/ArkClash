import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { common } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { HdsNavigationMenuItemOptions } from '@kit.UIDesignKit';
import { qrScanSupported, readProfileQrPhoto, scanProfileQr } from '../../client/ProfileQrScanner';
import { EmptyState } from '../../components/EmptyState';
import { uiResourceText } from '../../components/ResourceText';
import { ListSource } from '../../components/ListSource';
import { PageLoad } from '../../components/PageLoad';
import {
  PrimaryButton, SecondaryButton, SETTLE_SPRING, SheetOptionCard, SheetOptionItem, SheetTitleBar
} from '../../components/SheetParts';
import { TabPage } from '../../components/TabPage';
import { INTERACTIVE_FRAME_RATE } from '../../components/Motion';
import { FLOATING_BAR_INSET, PAGE_GUTTER, TAB_HEADER_HEIGHT } from '../../components/Theme';
import { adaptiveSheet, WindowInsets, windowInsets } from '../../components/WindowInsets';
import { errorString } from '../../shared/profiles/Errors';
import { confirmCustomDismiss, CustomProfileDraft } from './CustomProfileDraft';
import { CustomProfileEditor } from './CustomProfileEditor';
import { ProfileCard } from './ProfileCard';
import { ProfileDetails } from './ProfileDetails';
import { ProfileDraft } from './ProfileDraft';
import { confirmProfileEditorDismiss, ProfileEditor } from './ProfileEditor';
import { describeError } from './ProfileErrors';
import { ProfileImportSheet } from './ProfileImportSheet';
import { ProfileQrShare } from './ProfileQrShare';
import { ProfileBatchResult, ProfileItem, ProfileStore } from './Profiles';
import { ProfileResults } from './ProfileResults';
import { ProfileRuntimePreviewSheet } from './ProfileRuntimePreviewSheet';
import { ProfileSortSheet } from './ProfileSortSheet';
import { SymbolIcon } from '../../components/SymbolIcon';

type ProfileAddChoice = 'file' | 'link' | 'custom' | 'camera' | 'photo';

@ComponentV2
export struct ProfilesPage {
  @Local private pageLoad: PageLoad = new PageLoad();
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private insets: WindowInsets = windowInsets();
  @Param @Require store: ProfileStore;
  @Param @Require scroller: Scroller;
  @Event onExtension: (profile: string) => void = (_profile: string): void => {};
  @Event onScrollDirection: (down: boolean) => void = (): void => {};
  @Param topInset: number = 0;
  @Param visible: boolean = true;
  @Param reduceMotion: boolean = false;
  @Local detailShown: boolean = false;
  @Local detailItem: ProfileItem | undefined = undefined;
  @Local addShown: boolean = false;
  @Local addMenuShown: boolean = false;
  @Local adding: boolean = false;
  @Local private scanningQr: boolean = false;
  @Local private addSource: string = '';
  @Local private qrShareShown: boolean = false;
  @Local private qrShareSource: string = '';
  @Local editShown: boolean = false;
  @Local draft: ProfileDraft | undefined = undefined;
  @Local customDraft: CustomProfileDraft | undefined = undefined;
  @Local sortShown: boolean = false;
  @Local private sortDirty: boolean = false;
  @Local private sortSaving: boolean = false;
  @Local private sortDiscardRequested: boolean = false;
  @Local resultShown: boolean = false;
  @Local result: ProfileBatchResult | undefined = undefined;
  @Local removeShown: boolean = false;
  @Local removeItem: ProfileItem | undefined = undefined;
  @Local removing: boolean = false;
  @Local private previewShown: boolean = false;
  @Local private previewItem: ProfileItem | undefined = undefined;
  @Local currentTime: number = Date.now();
  private rows: ListSource<ProfileItem> = new ListSource<ProfileItem>();
  private clockTimer: number = -1;
  private clockInView: boolean = false;
  private activeActions: number = 0;
  private reportedApplyError: string = '';
  private pendingResult: boolean = false;
  private pendingResultError: string = '';
  private addChoice: ProfileAddChoice | undefined = undefined;
  private pendingQr: string = '';
  private pendingQrError: string = '';
  private mounted: boolean = false;
  private readonly canScanQr: boolean = qrScanSupported();

  private clockVisible(visible: boolean): void {
    this.clockInView = visible;
    if (this.clockTimer !== -1) { clearInterval(this.clockTimer); this.clockTimer = -1; }
    if (visible && this.visible) {
      this.currentTime = Date.now();
      this.clockTimer = setInterval((): void => { this.currentTime = Date.now(); }, 60000);
      this.showQrResult();
    }
    this.consumeApplyError();
  }

  aboutToDisappear(): void { this.mounted = false; this.clockVisible(false); this.pageLoad.dispose(); }

  @Monitor('visible')
  onVisibilityChange(): void { this.clockVisible(this.clockInView); }

  aboutToAppear(): void {
    this.mounted = true;
    this.rows.replace(this.store.items);
    if (!this.store.loaded) {
      this.pageLoad.begin();
    }
  }

  @Monitor('store.loaded')
  onLoadedChanged(): void {
    if (!this.store.loaded) {
      this.pageLoad.begin();
    } else {
      this.pageLoad.end(this.store.loadError === '' && this.store.items.length > 0, !this.reduceMotion && this.visible);
    }
  }

  @Monitor('store.items')
  onItemsChanged(): void { this.rows.replace(this.store.items); }

  @Monitor('store.applyError')
  onApplyErrorChanged(): void {
    if (this.store.applyError === '') { this.reportedApplyError = ''; }
    this.consumeApplyError();
  }

  private consumeApplyError(): void {
    if (this.consumeBatchResult()) { return; }
    if (this.draft?.saving === true || (this.editShown && this.draft?.error === this.store.applyError)) {
      this.reportedApplyError = this.store.applyError;
      return;
    }
    if (this.activeActions === 0) { this.reportResult(undefined); }
  }

  private consumeBatchResult(): boolean {
    const result = this.result;
    if (!this.pendingResult || result === undefined) { return false; }
    if (!this.visible || !this.clockInView) { return true; }
    this.pendingResult = false;
    this.reportedApplyError = this.pendingResultError;
    if (result.failures.length === 1) {
      const failure = result.failures[0];
      this.toast($r('app.string.profile_update_failed', failure.name,
        uiResourceText(this.getUIContext(), describeError(failure.error))));
    } else {
      this.resultShown = true;
    }
    return true;
  }

  private reportResult(failure: string | undefined, success?: ResourceStr, errorMessage?: ResourceStr): void {
    if (!this.visible || !this.clockInView) { return; }
    const applyError = this.store.applyError;
    const error = failure ?? (applyError !== '' && applyError !== this.reportedApplyError ? applyError : undefined);
    if (error !== undefined) {
      // 手动结果与状态监听共用消费记录，避免同次失败弹出两次提示。
      this.reportedApplyError = applyError;
      this.toast(failure !== undefined && errorMessage !== undefined ? errorMessage : describeError(error));
    } else if (success !== undefined) {
      this.toast(success);
    }
  }

  private toast(message: ResourceStr): void {
    if (this.visible && this.clockInView) { this.getUIContext().getPromptAction().showToast({ message: message }); }
  }
  private openAdd(source: string = ''): void {
    this.addSource = source;
    this.addShown = true;
  }
  private openEdit(item: ProfileItem): void {
    if (item.type === 'custom') { this.customDraft = new CustomProfileDraft(item); }
    else { this.draft = new ProfileDraft(item); }
    this.editShown = true;
  }

  @Computed
  get headerMenus(): HdsNavigationMenuItemOptions[] {
    const menus: HdsNavigationMenuItemOptions[] = [];
    if (this.store.items.some((item: ProfileItem): boolean => item.isSubscription)) {
      menus.push({ content: { label: $r('app.string.action_update_all'), icon: $r('sys.symbol.arrow_clockwise'),
        isEnabled: !this.store.updatingAll, action: (): void => { this.updateAll(); } } });
    }
    if (this.store.items.length > 1) {
      menus.push({ content: { label: $r('app.string.profile_sort'), icon: $r('sys.symbol.sort'),
        action: (): void => {
          this.sortDirty = false;
          this.sortSaving = false;
          this.sortDiscardRequested = false;
          this.sortShown = true;
        } } });
    }
    menus.push({ content: { label: $r('app.string.action_add'), icon: $r('sys.symbol.plus'),
      isEnabled: this.store.loaded && this.store.loadError === '' && !this.scanningQr,
      action: (): void => this.showAddMenu() } });
    return menus;
  }

  private showAddMenu(): void {
    this.addChoice = undefined;
    this.addMenuShown = true;
  }

  private finishAddMenu(): void {
    const choice = this.addChoice;
    this.addChoice = undefined;
    if (!this.visible) { return; }
    if (choice === 'file') { this.importLocal(); }
    else if (choice === 'link') { this.openAdd(); }
    else if (choice === 'custom') { this.customDraft = new CustomProfileDraft(); this.editShown = true; }
    else if (choice === 'camera' || choice === 'photo') { this.importQr(choice === 'camera'); }
  }

  private async importQr(camera: boolean): Promise<void> {
    if (this.scanningQr) { return; }
    this.scanningQr = true;
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const source = camera ? await scanProfileQr(context) : await readProfileQrPhoto();
      if (this.mounted) { this.pendingQr = source ?? ''; }
    } catch (error) {
      if (this.mounted) { this.pendingQrError = errorString(error as Object); }
    } finally {
      this.scanningQr = false;
      this.showQrResult();
    }
  }

  private showQrResult(): void {
    if (!this.mounted || !this.visible || !this.clockInView) { return; }
    const source = this.pendingQr;
    const failure = this.pendingQrError;
    this.pendingQr = '';
    this.pendingQrError = '';
    if (source !== '') { this.openAdd(source); }
    if (failure !== '') { this.toast(describeError(failure)); }
  }

  private async importLocal(): Promise<void> {
    this.activeActions++;
    try {
      const failure = await this.store.importLocal();
      this.reportResult(failure, undefined,
        failure === undefined ? undefined : $r('app.string.import_failed',
          uiResourceText(this.getUIContext(), describeError(failure))));
    } finally { this.activeActions--; this.consumeApplyError(); }
  }
  private async select(item: ProfileItem): Promise<void> {
    this.activeActions++;
    try {
      const failure = await this.store.select(item.id);
      this.reportResult(failure, undefined,
        failure === undefined ? undefined : $r('app.string.profile_switch_failed',
          uiResourceText(this.getUIContext(), describeError(failure))));
    } finally { this.activeActions--; this.consumeApplyError(); }
  }
  private async update(item: ProfileItem): Promise<void> {
    this.activeActions++;
    try {
      const failure = await this.store.update(item.id);
      this.reportResult(failure, $r('app.string.profile_updated_toast'),
        failure === undefined ? undefined : $r('app.string.download_failed',
          uiResourceText(this.getUIContext(), describeError(failure))));
    } finally { this.activeActions--; this.consumeApplyError(); }
  }
  private async updateAll(): Promise<void> {
    this.activeActions++;
    try {
      const result: ProfileBatchResult = await this.store.updateAll();
      this.result = result;
      this.pendingResult = result.failures.length > 0;
      this.pendingResultError = this.store.applyError;
    } finally { this.activeActions--; this.consumeApplyError(); }
  }
  private async export(item: ProfileItem): Promise<void> {
    const failure = await this.store.export(item.id);
    if (failure !== undefined) { this.toast(describeError(failure)); }
  }
  private async copyLink(source: string): Promise<void> {
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, source);
      await pasteboard.getSystemPasteboard().setData(data);
      this.toast($r('app.string.copied'));
    } catch (e) { this.toast(describeError('io')); }
  }
  private confirmRemove(item: ProfileItem): void {
    if (this.removing) { return; }
    this.removeItem = item;
    this.removeShown = true;
  }

  private async remove(): Promise<void> {
    const item = this.removeItem;
    if (item === undefined || this.removing) { return; }
    this.removing = true;
    this.activeActions++;
    try {
      const failure = await this.store.remove(item.id);
      this.reportResult(failure);
      this.removeShown = false;
    } finally {
      this.removing = false;
      this.activeActions--;
      this.consumeApplyError();
    }
  }

  @Builder
  RemoveSheet() {
    if (this.removeItem !== undefined) {
      Column({ space: 14 }) {
        SheetTitleBar({
          heading: $r('app.string.delete_confirm_title', this.removeItem.name),
          subheading: $r('app.string.delete_confirm_message'),
          closable: !this.removing,
          onClose: (): void => { this.removeShown = false; }
        })
        Row({ space: 10 }) {
          SecondaryButton({
            label: $r('app.string.action_cancel'),
            available: !this.removing,
            onPress: (): void => { this.removeShown = false; }
          }).layoutWeight(1)
          PrimaryButton({
            label: $r('app.string.action_delete'),
            busyLabel: $r('app.string.action_delete'),
            danger: true,
            busy: this.removing,
            available: this.store.canRemove(this.removeItem.id),
            onPress: (): void => { this.remove(); }
          }).layoutWeight(1)
        }
        .width('100%')
        .margin({ top: 4 })
      }
      .width('100%')
      .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 20, bottom: 24 })
    }
  }

  private profileColumns(): number {
    if (!this.listScrollable()) { return 1; }
    return this.insets.large ? 3 : this.insets.wide ? 2 : 1;
  }

  private listScrollable(): boolean {
    return this.store.loaded && this.store.loadError === '' && this.store.items.length > 0;
  }

  private emptyBottomInset(): number {
    return this.appStyle.floating ? FLOATING_BAR_INSET : 16;
  }

  private compactSort(): boolean {
    return !this.insets.wide && this.store.items.length <= 6;
  }

  @Builder
  Content() {
    TabPage({ title: $r('app.string.tab_profiles'), topInset: this.topInset, scroller: this.scroller,
      listMode: true, listSpacing: 8, listLanes: this.profileColumns(), listGutter: 8,
      scrollable: this.listScrollable(),
      gutter: this.insets.wide ? 24 : PAGE_GUTTER,
      menus: this.headerMenus, onScrollDirection: (down: boolean): void => this.onScrollDirection(down),
      content: (): void => this.ProfileList() })
  }

  @Builder
  ProfileList() {
      // 整页加载和空列表在同一个分支：读完没有配置时同一只浣熊原地扒住文件夹，「添加」随后浮现。
      if (this.pageLoad.holding || (this.store.loaded && this.store.loadError === '' && this.store.items.length === 0)) {
        ListItem() {
          Column() {
            EmptyState({ kind: this.pageLoad.holding ? this.pageLoad.kind : 'empty',
              motion: !this.reduceMotion && this.visible,
              title: $r('app.string.home_no_profile'),
              hint: $r('app.string.home_no_profile_hint'), actionLabel: $r('app.string.action_add'),
              actionIcon: $r('sys.symbol.plus'),
              onAction: (): void => this.showAddMenu() })
          }
          .width('100%')
          .height('100%')
          .padding({ top: this.topInset + TAB_HEADER_HEIGHT, bottom: this.emptyBottomInset() })
        }
      } else if (this.store.loadError !== '') {
        ListItem() {
          Column({ space: 12 }) {
            Text($r('app.string.profile_load_error',
              uiResourceText(this.getUIContext(), describeError(this.store.loadError))))
              .fontFamily(this.appStyle.fontFamily)
              .fontColor($r('app.color.status_error'))
            Button($r('app.string.action_update')).fontFamily(this.appStyle.fontFamily).onClick((): void => this.store.retryLoad())
          }
          .width('100%')
          .height('100%')
          .justifyContent(FlexAlign.Center)
          .padding({ left: 16, right: 16, top: this.topInset + TAB_HEADER_HEIGHT, bottom: this.emptyBottomInset() })
        }
      } else {
        LazyForEach(this.rows, (item: ProfileItem) => {
          ListItem() {
            ProfileCard({ item: item, selected: this.store.selectedId() === item.id, currentTime: this.currentTime,
              motion: !this.reduceMotion,
              applying: this.store.pending === item.id, running: this.store.coreReady && this.store.running === item.id,
              removable: this.store.canRemove(item.id), onSelect: (): void => { this.select(item); },
              onEdit: (): void => this.openEdit(item), onRemove: (): void => this.confirmRemove(item),
              onCopy: (): void => { this.copyLink(item.url); }, onExport: (): void => { this.export(item); },
              onShare: (): void => { this.qrShareSource = item.url; this.qrShareShown = true; },
              onUpdate: (): void => { this.update(item); },
              extensionAvailable: item.type !== 'custom',
              onExtension: (): void => this.onExtension(item.id),
              onRuntimePreview: (): void => { this.previewItem = item; this.previewShown = true; },
              onDetails: (): void => { this.detailItem = item; this.detailShown = true; } })
          }
        }, (item: ProfileItem): string => item.id)
      }
    }

  @Builder
  EditSheet() {
    if (this.customDraft !== undefined) {
      CustomProfileEditor({ store: this.store, draft: this.customDraft,
        onClose: (): void => { this.editShown = false; } })
    } else if (this.draft !== undefined) {
      ProfileEditor({ store: this.store, draft: this.draft, visible: this.visible && this.editShown, onSaved: (): void => {
        if (this.draft !== undefined) { this.draft.saving = false; }
        this.editShown = false;
      }, onClose: (): void => confirmProfileEditorDismiss(this.getUIContext(), this.draft,
        (): void => { this.editShown = false; }) })
    }
  }

  private addOptions(): SheetOptionItem[] {
    const items: SheetOptionItem[] = [
      { key: 'file', title: $r('app.string.profile_import_file'), icon: $r('sys.symbol.doc_text') },
      { key: 'link', title: $r('app.string.profile_import_link'), icon: $r('sys.symbol.link') }
    ];
    if (this.canScanQr) {
      items.push(
        { key: 'camera', title: $r('app.string.profile_qr_scan'), icon: $r('sys.symbol.qrcode') },
        { key: 'photo', title: $r('app.string.profile_qr_photo'), icon: $r('sys.symbol.picture') }
      );
    }
    items.push({ key: 'custom', title: $r('app.string.custom_create'), icon: $r('sys.symbol.plus') });
    return items;
  }

  @Builder
  AddMenu() {
    Column({ space: 14 }) {
      SheetTitleBar({
        heading: $r('app.string.action_add'),
        onClose: (): void => { this.addMenuShown = false; }
      })
      SheetOptionCard({
        options: this.addOptions(),
        onSelect: (key: string): void => {
          this.addChoice = key as ProfileAddChoice;
          this.addMenuShown = false;
        }
      })
    }
    .width('100%')
    .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 20, bottom: 24 })
  }

  @Builder
  AddSheet() {
    ProfileImportSheet({ store: this.store, initialSource: this.addSource, onDone: (): void => {
      this.adding = false; this.addShown = false;
    }, onBusy: (busy: boolean): void => { this.adding = busy; },
      onClose: (): void => { if (!this.adding) { this.addShown = false; } } })
  }
  private settleSort(apply: () => void): void {
    if (!this.reduceMotion) {
      this.getUIContext().animateTo({
        curve: SETTLE_SPRING, expectedFrameRateRange: INTERACTIVE_FRAME_RATE
      }, apply);
    } else {
      apply();
    }
  }

  private requestSortDismiss(dismiss: () => void): void {
    if (this.sortSaving) {
      return;
    }
    if (this.sortDirty) {
      if (!this.sortDiscardRequested) {
        this.settleSort((): void => { this.sortDiscardRequested = true; });
      }
      return;
    }
    dismiss();
  }

  @Builder
  SortSheet() {
    ProfileSortSheet({
      store: this.store,
      motion: !this.reduceMotion,
      compact: this.compactSort(),
      discardRequested: this.sortDiscardRequested,
      onDirtyChange: (dirty: boolean): void => { this.sortDirty = dirty; },
      onSavingChange: (saving: boolean): void => { this.sortSaving = saving; },
      onResume: (): void => {
        if (this.sortDiscardRequested) {
          this.settleSort((): void => { this.sortDiscardRequested = false; });
        }
      },
      onDiscard: (): void => {
        this.sortDirty = false;
        this.sortDiscardRequested = false;
        this.sortShown = false;
      },
      onSaved: (): void => {
        this.sortDirty = false;
        this.sortSaving = false;
        this.sortDiscardRequested = false;
        this.sortShown = false;
      },
      onCancel: (): void => this.requestSortDismiss((): void => { this.sortShown = false; })
    })
  }
  @Builder
  ResultSheet() {
    Column() { if (this.result !== undefined) { ProfileResults({ result: this.result }) } }
      .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 8, bottom: 24 })
  }

  @Builder
  DetailSheet() {
    if (this.detailItem !== undefined) {
      ProfileDetails({ store: this.store, item: this.detailItem,
        onEdit: (): void => {
          const item = this.detailItem;
          this.detailShown = false;
          if (item !== undefined) { this.openEdit(item); }
        } })
    }
  }

  @Builder
  RuntimePreview() {
    if (this.previewItem !== undefined) {
      ProfileRuntimePreviewSheet({ profileId: this.previewItem.id, profileName: this.previewItem.name,
        onClose: (): void => { this.previewShown = false; } })
    }
  }

  @Builder
  ShareSheet() {
    ProfileQrShare({ source: this.qrShareSource, onCopy: (): void => { this.copyLink(this.qrShareSource); } })
  }

  @Builder
  PageSheets() {
    Column() {
      Column() {
        Column() {
          Column() {
          Column() { this.Content() }
            .width('100%').height('100%')
            .bindSheet($$this.editShown, this.EditSheet(), adaptiveSheet({
              scrollSizeMode: ScrollSizeMode.CONTINUOUS,
              height: SheetSize.LARGE, systemMaterial: this.appStyle.sheetMaterial(), showClose: false,
              keyboardAvoidMode: SheetKeyboardAvoidMode.TRANSLATE_AND_RESIZE,
              onWillDismiss: (action: DismissSheetAction): void => {
                if (this.customDraft !== undefined) {
                  confirmCustomDismiss(this.getUIContext(), this.customDraft, (): void => action.dismiss());
                } else { confirmProfileEditorDismiss(this.getUIContext(), this.draft, (): void => action.dismiss()); }
              },
              onDisappear: (): void => { this.draft = undefined; this.customDraft = undefined; } }))
          }
          .width('100%').height('100%')
          .bindSheet($$this.detailShown, this.DetailSheet(), adaptiveSheet({ scrollSizeMode: ScrollSizeMode.CONTINUOUS, title: { title: $r('app.string.profile_details_title') },
            height: SheetSize.LARGE, systemMaterial: this.appStyle.sheetMaterial(), showClose: true }, false))
        }
        .width('100%').height('100%')
        .bindSheet($$this.sortShown, this.SortSheet(), adaptiveSheet({
          scrollSizeMode: ScrollSizeMode.CONTINUOUS,
          height: this.compactSort() ? SheetSize.FIT_CONTENT : SheetSize.LARGE,
          systemMaterial: this.appStyle.sheetMaterial(), showClose: false,
          onWillDismiss: (action: DismissSheetAction): void => this.requestSortDismiss((): void => action.dismiss()),
          onDisappear: (): void => {
            this.sortDirty = false;
            this.sortSaving = false;
            this.sortDiscardRequested = false;
          }
        }, true))
      }
      .width('100%').height('100%')
      .bindSheet($$this.resultShown, this.ResultSheet(), adaptiveSheet({ scrollSizeMode: ScrollSizeMode.CONTINUOUS, title: { title: $r('app.string.action_update_all') },
        height: SheetSize.FIT_CONTENT, systemMaterial: this.appStyle.sheetMaterial(), showClose: true }))
    }
    .width('100%').height('100%')
    .onVisibleAreaChange([0.0, 1.0], (visible: boolean, ratio: number): void => this.clockVisible(visible && ratio > 0))
    .bindSheet($$this.addShown, this.AddSheet(), adaptiveSheet({
      scrollSizeMode: ScrollSizeMode.CONTINUOUS,
      height: SheetSize.LARGE, systemMaterial: this.appStyle.sheetMaterial(), showClose: false,
      onDisappear: (): void => { this.addSource = ''; },
      onWillDismiss: (action: DismissSheetAction): void => { if (!this.adding) { action.dismiss(); } } }, false))
  }

  build() {
    Column() {
      Stack() {
        Column() { this.PageSheets() }
          .width('100%').height('100%')
          .bindSheet($$this.qrShareShown, this.ShareSheet(), adaptiveSheet({
            scrollSizeMode: ScrollSizeMode.CONTINUOUS,
            title: { title: $r('app.string.profile_qr_share') }, height: SheetSize.FIT_CONTENT,
            systemMaterial: this.appStyle.sheetMaterial(), showClose: true,
            onDisappear: (): void => { this.qrShareSource = ''; }
          }))
        Column().bindSheet($$this.previewShown, this.RuntimePreview(), adaptiveSheet({
          scrollSizeMode: ScrollSizeMode.CONTINUOUS,
          height: SheetSize.LARGE, systemMaterial: this.appStyle.sheetMaterial(), showClose: false,
          keyboardAvoidMode: SheetKeyboardAvoidMode.TRANSLATE_AND_RESIZE,
          onDisappear: (): void => { this.previewItem = undefined; }
        }))
      }
      .width('100%').height('100%')
      .bindSheet($$this.addMenuShown, this.AddMenu(), adaptiveSheet({
        scrollSizeMode: ScrollSizeMode.CONTINUOUS,
        height: SheetSize.FIT_CONTENT,
        systemMaterial: this.appStyle.sheetMaterial(), showClose: false,
        onDisappear: (): void => this.finishAddMenu()
      }))
    }
    .width('100%').height('100%')
    .bindSheet($$this.removeShown, this.RemoveSheet(), adaptiveSheet({
      scrollSizeMode: ScrollSizeMode.CONTINUOUS,
      height: SheetSize.FIT_CONTENT,
      systemMaterial: this.appStyle.sheetMaterial(), showClose: false, enableOutsideInteractive: false,
      onWillDismiss: (action: DismissSheetAction): void => { if (!this.removing) { action.dismiss(); } },
      onDisappear: (): void => { if (!this.removeShown) { this.removeItem = undefined; } }
    }))
  }
}
