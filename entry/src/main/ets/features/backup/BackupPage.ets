import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { CloudBackupState, cloudBackupState } from '../../client/CloudBackup';
import { appAppearance, AppearanceState } from '../../components/AppearanceState';
import { CapsuleSeg, CapsuleSegOption } from '../../components/CapsuleSeg';
import { DestinationTitle } from '../../components/DestinationTitle';
import { formatBytes, formatDateTime, formatUpdatedAgo } from '../../components/Format';
import { ExpandChevron, InlineExpand } from '../../components/InlineExpand';
import { ScrollDestination } from '../../components/ScrollDestination';
import { ListRow } from '../../components/ListRow';
import {
  NoteCard, PrimaryButton, SecondaryButton, SHEET_CARD_RADIUS, SheetOptionCard, SheetOptionItem, SheetTitleBar
} from '../../components/SheetParts';
import { CARD_RADIUS, PAGE_GUTTER } from '../../components/Theme';
import { adaptiveSheet } from '../../components/WindowInsets';
import {
  backupDateName, BackupDav, BackupDestination, BackupPhase, BackupPlan, BackupPolicy, BackupScope, BackupSettings,
  emptyBackupDav
} from '../../shared/backup/BackupModel';
import {
  applySavedBackup, BackupControl, chooseBackupFile, chooseBackupTarget, exportBackup, probeBackupDav,
  readBackupSettings, restoreBackup, validBackupDav, writeBackupSettings
} from '../../client/BackupService';
import { AppIcon } from '../../components/AppIcon';
import { SymbolIcon } from '../../components/SymbolIcon';
import { backupErrorText, backupPhaseText, cloudSyncErrorText, extractCloudSyncError } from './BackupLabels';

const POLICY_OPTIONS: CapsuleSegOption[] = [
  { key: 'merge', label: $r('app.string.backup_merge') },
  { key: 'replace', label: $r('app.string.backup_replace') }
];

type BackupPrompt = 'account' | 'export' | 'restore' | 'overwrite' | 'unbind' | 'cloudOverwrite';
type BackupLinkState = 'idle' | 'checking' | 'ready' | 'failed';

let cachedBackupSettings: BackupSettings | undefined = undefined;

@ComponentV2
export struct BackupPage {
  @Param foreground: boolean = true;
  @Param reduceMotion: boolean = false;
  @Event onChanged: () => void = (): void => {};
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private cloud: CloudBackupState = cloudBackupState;
  @Local private davExpanded: boolean = false;
  @Local private settings: BackupSettings = cachedBackupSettings ?? { policy: 'merge' };
  @Local private configReady: boolean = cachedBackupSettings !== undefined;
  @Local private draft: BackupDav = emptyBackupDav();
  @Local private busy: boolean = false;
  @Local private restoring: boolean = false;
  @Local private canceled: boolean = false;
  @Local private operationPhase: BackupPhase = 'idle';
  @Local private linkState: BackupLinkState = 'idle';
  @Local private linkError: string = '';
  @Local private pendingApply: boolean = false;
  @Local private sheetVisible: boolean = false;
  @Local private prompt: BackupPrompt = 'account';
  @Local private target: BackupDestination = 'local';
  @Local private removed: number = 0;
  @Local private removedNames: string = '';
  private probeGeneration: number = 0;
  private visible: boolean = false;
  private afterSheet?: () => void;
  private answerOverwrite?: (choice: boolean) => void;

  aboutToDisappear(): void {
    this.visible = false;
    this.cloud.watch(this.context(), false);
  }

  @Monitor('foreground')
  onForegroundChanged(): void {
    if (!this.visible) {
      return;
    }
    if (this.foreground) {
      const ctx = this.context();
      this.cloud.watch(ctx, true);
      // 从华为云空间开启同步开关切回本页时立即重新核验云端目录。
      this.cloud.checkCloud(ctx, this.cloud.lastError === 'switch_off').catch((): void => {});
    } else {
      this.cloud.watch(this.context(), false);
    }
  }

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private notify(label: ResourceStr): void {
    if (!this.visible) { return; }
    try {
      this.getUIContext().getPromptAction().showToast({ message: label });
    } catch (_error) {}
  }

  private async load(test: boolean): Promise<void> {
    try {
      const loaded = await readBackupSettings(this.context().filesDir);
      cachedBackupSettings = loaded;
      this.settings = loaded;
      this.configReady = true;
      if (test) { this.probe(); }
    } catch (_error) {
      if (cachedBackupSettings === undefined) {
        this.notify($r('app.string.backup_error_io'));
      }
    }
  }

  private async probe(): Promise<void> {
    const connection = this.settings.dav;
    const generation = ++this.probeGeneration;
    this.linkError = '';
    if (connection === undefined || !this.visible) {
      this.linkState = 'idle';
      return;
    }
    this.linkState = 'checking';
    try {
      await probeBackupDav(this.context(), connection);
      if (generation === this.probeGeneration) { this.linkState = 'ready'; }
    } catch (error) {
      if (generation === this.probeGeneration) {
        this.linkError = (error as Error).message;
        this.linkState = 'failed';
      }
    }
  }

  private async saveSettings(next: BackupSettings, retest: boolean = false): Promise<void> {
    this.busy = true;
    try {
      await writeBackupSettings(this.context().filesDir, next);
      cachedBackupSettings = next;
      this.settings = next;
      if (retest) { this.probe(); }
    } catch (error) {
      this.notify(backupErrorText((error as Error).message));
    } finally { this.busy = false; }
  }

  private editAccount(): void {
    const saved = this.settings.dav;
    this.draft = saved === undefined ? emptyBackupDav() :
      { address: saved.address, username: saved.username, password: saved.password, fileName: saved.fileName };
    this.show('account');
  }

  private storeAccount(): void {
    const account: BackupDav = {
      address: this.draft.address.trim(), username: this.draft.username.trim(),
      password: this.draft.password, fileName: this.draft.fileName.trim()
    };
    if (!validBackupDav(account)) {
      this.notify($r('app.string.backup_error_dav_settings'));
      return;
    }
    const before = this.settings.dav;
    const retest = before?.address !== account.address || before.username !== account.username ||
      before.password !== account.password;
    this.dismiss((): void => { this.saveSettings({ dav: account, policy: this.settings.policy }, retest); });
  }

  private show(prompt: BackupPrompt): void {
    this.prompt = prompt;
    this.sheetVisible = true;
  }

  private dismiss(next: () => void): void {
    this.afterSheet = next;
    this.sheetVisible = false;
  }

  private sheetClosed(): void {
    const next = this.afterSheet;
    this.afterSheet = undefined;
    if (next !== undefined) { next(); }
    else { this.finishOverwrite(false); }
  }

  private finishOverwrite(choice: boolean): void {
    const answer = this.answerOverwrite;
    this.answerOverwrite = undefined;
    answer?.(choice);
  }

  private confirmOverwrite(plan: BackupPlan): Promise<boolean> {
    if (this.canceled || !this.visible) { return Promise.resolve(false); }
    return new Promise<boolean>((resolve: (choice: boolean) => void): void => {
      this.answerOverwrite = resolve;
      this.removed = plan.removed;
      this.removedNames = (plan.removedNames ?? []).join('、');
      this.show('overwrite');
    });
  }

  private operate(destination: BackupDestination, restoring: boolean): void {
    this.target = destination;
    this.show(restoring ? 'restore' : 'export');
  }

  private async run(scope: BackupScope, restore: boolean): Promise<void> {
    this.canceled = false;
    this.busy = true;
    this.restoring = restore;
    this.operationPhase = 'idle';
    const target = this.target;
    const dav = this.settings.dav;
    const policy = this.settings.policy;
    const context = this.context();
    const control: BackupControl = {
      phase: (current: BackupPhase): void => { this.operationPhase = current; },
      canceled: (): boolean => this.canceled
    };
    try {
      if (restore) {
        let file: string | undefined = '';
        if (target === 'local') {
          file = await chooseBackupFile(context);
        } else if (target === 'cloud') {
          this.operationPhase = 'transfer';
          file = await this.cloud.prepareRestoreFile(context);
        }
        if (file === undefined) { return; }
        const restoreTarget: BackupDestination = target === 'cloud' ? 'local' : target;
        const outcome = await restoreBackup(context, restoreTarget, scope, policy, file, dav, control,
          (plan: BackupPlan): Promise<boolean> => this.confirmOverwrite(plan));
        if (outcome.canceled) { return; }
        if (!outcome.plan?.changes && !outcome.plan?.settings) {
          this.notify($r('app.string.backup_empty'));
          return;
        }
        this.pendingApply = outcome.pendingApply;
        this.onChanged();
        await this.load(true);
        if (target === 'cloud') {
          await this.cloud.markRestoredFromCloud(context);
        } else {
          await this.cloud.refresh(context);
        }
        this.notify(this.pendingApply ? $r('app.string.backup_restore_pending') : $r('app.string.backup_restored'));
      } else {
        const saved = await exportBackup(context, target, scope, dav, control,
          (): Promise<string | undefined> => chooseBackupTarget(context, backupDateName(new Date())));
        if (saved) { this.notify($r('app.string.backup_exported')); }
      }
    } catch (error) {
      const message = (error as Error).message;
      if (message !== 'backup_canceled') {
        hilog.warn(0xD000, 'ArkClashBackup', '备份阶段 %{public}s 未完成 %{public}d',
          this.operationPhase, (error as BusinessError).code ?? 0);
        this.notify(backupErrorText(message));
        if (extractCloudSyncError(message) === 'switch_off') {
          await this.openCloudSpace();
        }
      }
    } finally {
      this.busy = false;
      this.operationPhase = 'idle';
      this.restoring = false;
    }
  }

  private async retryApply(): Promise<void> {
    this.busy = true;
    try {
      await applySavedBackup(this.context());
      this.pendingApply = false;
      this.onChanged();
      this.notify($r('app.string.backup_restored'));
    } catch (_error) {
      this.notify($r('app.string.backup_restore_pending'));
    } finally { this.busy = false; }
  }

  private statusText(): ResourceStr {
    switch (this.linkState) {
      case 'checking': return $r('app.string.backup_checking');
      case 'ready': return $r('app.string.backup_connected');
      case 'failed': return backupErrorText(this.linkError);
      default: return '';
    }
  }

  private sheetTitle(): ResourceStr {
    switch (this.prompt) {
      case 'account': return $r('app.string.backup_remote');
      case 'export': return $r('app.string.backup_export');
      case 'restore': return $r('app.string.backup_restore');
      case 'overwrite': return $r('app.string.backup_replace');
      case 'unbind': return $r('app.string.backup_unbind');
      case 'cloudOverwrite': return $r('app.string.backup_cloud_overwrite_title');
    }
  }

  private cloudFoundUnrestored(): boolean {
    return this.cloud.status !== 'unavailable' && this.cloud.archiveExists && !this.cloud.localEnabled;
  }

  private localEmpty(): boolean {
    return this.cloud.profilesCount === 0 && this.cloud.rulesCount === 0;
  }

  private cloudBusy(): boolean {
    return this.cloud.busy || this.cloud.checking;
  }

  private cloudIcon(): Resource {
    if (this.cloud.status === 'synced') {
      return $r('sys.symbol.checkmark_circle_fill');
    }
    if (this.cloudFoundUnrestored() && this.cloud.lastError === '') {
      return $r('sys.symbol.cloud_and_arrow_down');
    }
    return $r('sys.symbol.cloud');
  }

  private cloudIconColor(): ResourceColor {
    if (this.cloud.status === 'synced') {
      return $r('app.color.success_foreground');
    }
    if (this.cloud.lastError !== '') {
      return $r('app.color.warning');
    }
    return this.appStyle.palette.brand;
  }

  private cloudTitle(): ResourceStr {
    if (this.cloud.status === 'synced') {
      return $r('app.string.backup_cloud_synced');
    }
    if (this.cloud.status === 'pending') {
      return $r('app.string.backup_cloud_pending');
    }
    if (this.cloudFoundUnrestored()) {
      return $r('app.string.backup_cloud_found_title');
    }
    return $r('app.string.backup_cloud_title');
  }

  private cloudSubtitle(): ResourceStr {
    if (this.cloud.checking) {
      return $r('app.string.backup_cloud_checking');
    }
    if (this.cloud.status === 'synced') {
      const stamp = Math.max(this.cloud.lastSyncedAt, this.cloud.archiveUpdatedAt);
      return stamp > 0 ?
        formatUpdatedAgo(stamp, Date.now()) : $r('app.string.backup_cloud_huawei');
    }
    if (this.cloud.status === 'pending') {
      return this.cloud.lastError !== '' ?
        cloudSyncErrorText(this.cloud.lastError) : $r('app.string.backup_cloud_waiting');
    }
    if (this.cloud.status === 'unavailable') {
      return $r('app.string.backup_cloud_unavailable');
    }
    if (this.cloud.lastError !== '') {
      return cloudSyncErrorText(this.cloud.lastError);
    }
    if (this.cloudFoundUnrestored()) {
      return this.cloud.archiveUpdatedAt > 0 ?
        $r('app.string.backup_cloud_archive_updated', formatDateTime(this.cloud.archiveUpdatedAt)) :
        $r('app.string.backup_cloud_found');
    }
    return $r('app.string.backup_cloud_off');
  }

  private cloudActionProminent(): boolean {
    return this.cloud.status === 'disabled';
  }

  private cloudActionLabel(): ResourceStr {
    if (this.cloud.lastError === 'switch_off') {
      return $r('app.string.backup_cloud_enable');
    }
    if (this.cloudFoundUnrestored() && this.localEmpty()) {
      return $r('app.string.backup_cloud_restore_now');
    }
    if (!this.cloud.archiveExists && !this.cloud.localEnabled && this.localEmpty()) {
      return $r('app.string.backup_cloud_check');
    }
    return $r('app.string.backup_cloud_sync_now');
  }

  private cloudArchiveNote(): ResourceStr {
    const size = formatBytes(this.cloud.archiveSize);
    if (this.cloud.archiveUpdatedAt > 0) {
      return $r('app.string.backup_cloud_overwrite_detail', formatDateTime(this.cloud.archiveUpdatedAt), size);
    }
    return size;
  }

  private async openCloudSpace(): Promise<void> {
    const opened = await this.cloud.openCloudSettings(this.context());
    if (!opened) {
      this.notify($r('app.string.backup_cloud_open_failed'));
    }
  }

  private async checkCloudNow(): Promise<void> {
    if (this.busy || this.cloudBusy()) {
      return;
    }
    const found = await this.cloud.checkCloud(this.context(), true);
    if (found) {
      this.notify($r('app.string.backup_cloud_found'));
    } else if (this.cloud.lastError === 'switch_off') {
      this.notify($r('app.string.backup_cloud_err_switch_off'));
      await this.openCloudSpace();
    } else if (this.cloud.lastError !== '') {
      this.notify(cloudSyncErrorText(this.cloud.lastError));
    } else {
      this.notify($r('app.string.backup_cloud_err_empty'));
    }
  }

  private async startCloudRestore(): Promise<void> {
    if (this.busy || this.cloudBusy()) {
      return;
    }
    if (this.cloud.archiveExists) {
      this.operate('cloud', true);
      return;
    }
    const found = await this.cloud.checkCloud(this.context(), true);
    if (found) {
      this.operate('cloud', true);
    } else if (this.cloud.lastError === 'switch_off') {
      this.notify($r('app.string.backup_cloud_err_switch_off'));
      await this.openCloudSpace();
    } else if (this.cloud.lastError !== '') {
      this.notify(cloudSyncErrorText(this.cloud.lastError));
    } else {
      this.notify($r('app.string.backup_cloud_err_empty'));
    }
  }

  private handleCloudPrimaryAction(): void {
    if (this.busy || this.cloudBusy()) {
      return;
    }
    if (this.cloud.lastError === 'switch_off') {
      this.openCloudSpace();
      return;
    }
    if (this.cloudFoundUnrestored() && this.localEmpty()) {
      this.operate('cloud', true);
      return;
    }
    if (!this.cloud.archiveExists && !this.cloud.localEnabled && this.localEmpty()) {
      this.checkCloudNow();
      return;
    }
    this.triggerCloudSync(false);
  }

  private async triggerCloudSync(allowOverwrite: boolean): Promise<void> {
    if (this.busy || this.cloudBusy()) {
      return;
    }
    this.canceled = false;
    this.busy = true;
    this.restoring = false;
    this.operationPhase = 'idle';
    const control: BackupControl = {
      phase: (current: BackupPhase): void => { this.operationPhase = current; },
      canceled: (): boolean => this.canceled
    };
    try {
      const outcome = await this.cloud.syncNow(this.context(), 'all', control, allowOverwrite);
      if (outcome === 'synced') {
        this.notify($r('app.string.backup_cloud_synced'));
      } else if (outcome === 'pending') {
        this.notify($r('app.string.backup_cloud_waiting'));
      } else if (outcome === 'cloud_exists') {
        this.show('cloudOverwrite');
      } else if (outcome === 'failed' && !this.canceled) {
        if (this.cloud.lastError === 'switch_off') {
          this.notify($r('app.string.backup_cloud_err_switch_off'));
          await this.openCloudSpace();
        } else if (this.cloud.lastError !== '') {
          this.notify(cloudSyncErrorText(this.cloud.lastError));
        }
      }
    } finally {
      this.busy = false;
      this.operationPhase = 'idle';
    }
  }

  @Builder
  Header() { DestinationTitle({ titleText: $r('app.string.backup_title') }) }

  @Builder
  Heading(title: ResourceStr) {
    Text(title).fontFamily(this.appStyle.fontFamily).fontSize(13).fontWeight(600).fontColor($r('sys.color.font_secondary'))
      .width('100%').textAlign(TextAlign.Start).padding({ left: 4, right: 4 })
  }

  @Builder
  Rule() {
    Divider().color(this.appStyle.palette.divider).margin({ left: 16, right: 16 })
  }

  @Builder
  CloudCard() {
    Column() {
      Row({ space: 12 }) {
        Stack() {
          SymbolIcon({
            symbol: this.cloudIcon(),
            iconSize: 26,
            iconColor: this.cloudIconColor()
          })
        }
        .width(42)
        .height(42)
        .flexShrink(0)

        Column({ space: 2 }) {
          Text(this.cloudTitle())
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(16)
            .fontWeight(600)
            .fontColor($r('sys.color.font_primary'))
            .maxLines(1)
          Text(this.cloudSubtitle())
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(13)
            .fontColor($r('sys.color.font_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        if (this.cloud.status !== 'unavailable') {
          Button({ type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.NORMAL }) {
            if (this.cloudBusy()) {
              LoadingProgress().width(16).height(16).color(
                this.cloudActionProminent() ? this.appStyle.palette.onBrand : this.appStyle.palette.brand)
            } else {
              Text(this.cloudActionLabel())
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(13)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.cloudActionProminent() ?
                  this.appStyle.palette.onBrand : this.appStyle.palette.brand)
            }
          }
          .height(32)
          .padding({ left: 14, right: 14 })
          .backgroundColor(this.cloudActionProminent() ?
            this.appStyle.palette.brand : this.appStyle.palette.surfaceBlock)
          .enabled(!this.busy && !this.cloudBusy())
          .onClick((): void => { this.handleCloudPrimaryAction(); })
        }
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 14, bottom: 14 })
      .alignItems(VerticalAlign.Center)

      if (this.cloud.status !== 'unavailable') {
        this.Rule()
        ListRow({
          title: $r('app.string.backup_cloud_restore'),
          value: this.cloud.archiveExists ? formatBytes(this.cloud.archiveSize) : '',
          onTap: (): void => { this.startCloudRestore(); }
        }).enabled(!this.busy && !this.cloudBusy())

        this.Rule()
        ListRow({
          title: $r('app.string.backup_cloud_manage'),
          onTap: (): void => { this.openCloudSpace(); }
        })
      }
    }
    .width('100%')
    .borderRadius(CARD_RADIUS)
    .clip(true)
    .backgroundColor(this.appStyle.palette.cardBackground)
  }

  @Builder
  CloudSummarySection() {
    Column({ space: 8 }) {
      this.Heading($r('app.string.backup_cloud_contents'))
      Column() {
        ListRow({
          icon: $r('sys.symbol.doc_text'),
          title: $r('app.string.backup_cloud_profiles'),
          value: $r('app.string.dns_override_count', this.cloud.profilesCount),
          chevron: false
        })
        this.Rule()
        ListRow({
          icon: $r('sys.symbol.list_bullet'),
          title: $r('app.string.backup_cloud_rules'),
          value: $r('app.string.tools_count_rules', this.cloud.rulesCount),
          chevron: false
        })
        this.Rule()
        ListRow({
          icon: $r('sys.symbol.slider_horizontal_2'),
          title: $r('app.string.backup_cloud_settings'),
          chevron: false
        })
      }
      .width('100%')
      .borderRadius(CARD_RADIUS)
      .clip(true)
      .backgroundColor(this.appStyle.palette.cardBackground)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  DavExpandedBody() {
    if (this.settings.dav === undefined) {
      this.Rule()
      ListRow({ title: $r('app.string.backup_bind'), onTap: (): void => this.editAccount() })
    } else {
      this.Rule()
      ListRow({ title: this.settings.dav.username, value: this.statusText(), onTap: (): void => this.editAccount() })
      this.Rule()
      ListRow({ title: $r('app.string.backup_filename'), value: this.settings.dav.fileName,
        onTap: (): void => this.editAccount() })
      this.Rule()
      ListRow({ title: $r('app.string.backup_export'), onTap: (): void => this.operate('dav', false) })
      this.Rule()
      ListRow({ title: $r('app.string.backup_restore'), onTap: (): void => this.operate('dav', true) })
      this.Rule()
      Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
        Row() {
          Text($r('app.string.backup_unbind'))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(16)
            .fontColor($r('app.color.status_error'))
            .layoutWeight(1)
            .textAlign(TextAlign.Start)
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
      .onClick((): void => this.show('unbind'))
    }
  }

  @Builder
  OtherMethodsSection() {
    Column({ space: 8 }) {
      this.Heading($r('app.string.backup_other_methods'))
      Column() {
        ListRow({
          icon: $r('sys.symbol.square_and_arrow_down'),
          title: $r('app.string.backup_export_file'),
          onTap: (): void => this.operate('local', false)
        })
        this.Rule()
        ListRow({
          icon: $r('sys.symbol.arrow_down'),
          title: $r('app.string.backup_restore_file'),
          onTap: (): void => this.operate('local', true)
        })
        this.Rule()
        Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
          Row({ space: 12 }) {
            AppIcon({ name: 'localNode', iconSize: 20, iconColor: $r('sys.color.icon_secondary') })
            Text('WebDAV')
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(16)
              .fontColor($r('sys.color.font_primary'))
              .layoutWeight(1)
            if (this.settings.dav !== undefined) {
              Text($r('app.string.backup_dav_bound'))
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(13)
                .fontColor($r('sys.color.font_secondary'))
            }
            ExpandChevron({ expanded: this.davExpanded, reduceMotion: this.reduceMotion })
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
        .onClick((): void => { this.davExpanded = !this.davExpanded; })

        InlineExpand({
          expanded: this.davExpanded,
          reduceMotion: this.reduceMotion,
          content: (): void => this.DavExpandedBody()
        })
      }
      .width('100%')
      .backgroundColor(this.appStyle.palette.cardBackground)
      .borderRadius(CARD_RADIUS)
      .clip(true)
      .enabled(this.configReady && !this.busy)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  Policy() {
    Column({ space: 8 }) {
      this.Heading($r('app.string.backup_policy'))
      Column() {
        CapsuleSeg({
          options: POLICY_OPTIONS,
          selectedIndex: this.settings.policy === 'replace' ? 1 : 0,
          reduceMotion: this.reduceMotion,
          onSelect: (index: number): void => {
            const policy: BackupPolicy = index === 1 ? 'replace' : 'merge';
            if (this.settings.policy !== policy) {
              this.saveSettings({ dav: this.settings.dav, policy: policy });
            }
          }
        })
      }
      .width('100%')
      .padding(14)
      .backgroundColor(this.appStyle.palette.cardBackground)
      .borderRadius(CARD_RADIUS)
      .enabled(this.configReady && !this.busy)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  private scopeOptions(): SheetOptionItem[] {
    return [
      {
        key: 'profiles',
        title: $r('app.string.backup_profiles'),
        subtitle: $r('app.string.backup_profiles_hint'),
        icon: $r('sys.symbol.doc_text')
      },
      {
        key: 'all',
        title: $r('app.string.backup_all'),
        subtitle: $r('app.string.backup_all_hint'),
        icon: $r('sys.symbol.layer')
      }
    ];
  }

  @Builder
  Field(label: ResourceStr, text: string, kind: InputType, max: number, changed: (text: string) => void,
    divider: boolean = false) {
    if (divider) {
      Divider().color(this.appStyle.palette.divider).margin({ left: 16, right: 16 })
    }
    Column({ space: 4 }) {
      Text(label)
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(12.5)
        .fontColor($r('sys.color.font_secondary'))
        .width('100%')
      TextInput({ text: text, placeholder: label })
        .type(kind)
        .maxLength(max)
        .width('100%')
        .height(30)
        .padding(0)
        .backgroundColor(Color.Transparent)
        .caretColor(this.appStyle.palette.brand)
        .fontSize(16)
        .onChange((current: string): void => changed(current))
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 10, bottom: 10 })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  AccountForm() {
    Column({ space: 14 }) {
      SheetTitleBar({
        heading: this.sheetTitle(),
        onClose: (): void => { this.sheetVisible = false; }
      })
      Column() {
        this.Field($r('app.string.backup_address'), this.draft.address, InputType.URL, 2048,
          (text: string): void => { this.draft.address = text; }, false)
        this.Field($r('app.string.backup_username'), this.draft.username, InputType.Normal, 128,
          (text: string): void => { this.draft.username = text; }, true)
        this.Field($r('app.string.backup_password'), this.draft.password, InputType.Password, 4096,
          (text: string): void => { this.draft.password = text; }, true)
        this.Field($r('app.string.backup_filename'), this.draft.fileName, InputType.Normal, 255,
          (text: string): void => { this.draft.fileName = text; }, true)
      }
      .width('100%')
      .backgroundColor(this.appStyle.palette.cardBackground)
      .borderRadius(SHEET_CARD_RADIUS)
      .clip(true)

      PrimaryButton({
        label: $r('app.string.backup_save'),
        onPress: (): void => this.storeAccount()
      })
    }
    .width('100%')
  }

  @Builder
  ScopePicker() {
    Column({ space: 14 }) {
      SheetTitleBar({
        heading: this.sheetTitle(),
        onClose: (): void => { this.sheetVisible = false; }
      })
      SheetOptionCard({
        options: this.scopeOptions(),
        onSelect: (key: string): void => this.selectScope(key === 'all' ? 'all' : 'profiles')
      })
      Text(this.prompt === 'restore' ? $r('app.string.backup_restore_hint') : $r('app.string.backup_sensitive'))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(12.5)
        .lineHeight(18)
        .fontColor($r('sys.color.font_secondary'))
        .width('100%')
        .padding({ left: 4, right: 4 })
    }
    .width('100%')
  }

  private selectScope(scope: BackupScope): void {
    const restore = this.prompt === 'restore';
    this.dismiss((): void => { this.run(scope, restore); });
  }

  private confirmationSubheading(): ResourceStr {
    if (this.prompt === 'overwrite') {
      return $r('app.string.backup_confirm_overwrite', this.removed);
    }
    if (this.prompt === 'cloudOverwrite') {
      return $r('app.string.backup_cloud_overwrite_hint');
    }
    return $r('app.string.backup_confirm_unbind');
  }

  private confirmationActionLabel(): ResourceStr {
    if (this.prompt === 'overwrite') {
      return $r('app.string.backup_replace');
    }
    if (this.prompt === 'cloudOverwrite') {
      return $r('app.string.backup_cloud_overwrite_confirm');
    }
    return $r('app.string.backup_unbind');
  }

  @Builder
  Confirmation() {
    Column({ space: 14 }) {
      SheetTitleBar({
        heading: this.sheetTitle(),
        subheading: this.confirmationSubheading(),
        onClose: (): void => { this.sheetVisible = false; }
      })
      if (this.prompt === 'overwrite' && this.removedNames !== '') {
        NoteCard({
          icon: $r('sys.symbol.exclamationmark_circle'),
          text: this.removedNames,
          error: true
        })
      }
      if (this.prompt === 'cloudOverwrite' && this.cloud.archiveExists) {
        NoteCard({
          icon: $r('sys.symbol.cloud'),
          text: this.cloudArchiveNote()
        })
      }
      Row({ space: 10 }) {
        SecondaryButton({
          label: $r('app.string.action_cancel'),
          onPress: (): void => { this.sheetVisible = false; }
        }).layoutWeight(1)
        PrimaryButton({
          label: this.confirmationActionLabel(),
          danger: true,
          onPress: (): void => {
            const current = this.prompt;
            this.dismiss((): void => {
              if (current === 'overwrite') { this.finishOverwrite(true); }
              else if (current === 'cloudOverwrite') { this.triggerCloudSync(true); }
              else { this.saveSettings({ policy: this.settings.policy }, true); }
            });
          }
        }).layoutWeight(1)
      }
      .width('100%')
      .margin({ top: 4 })
    }
    .width('100%')
  }

  @Builder
  Sheet() {
    Scroll() {
      Column() {
        if (this.prompt === 'account') { this.AccountForm() }
        else if (this.prompt === 'export' || this.prompt === 'restore') { this.ScopePicker() }
        else { this.Confirmation() }
      }
      .width('100%')
      .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 20, bottom: 24 })
    }
    .width('100%')
    .scrollBar(BarState.Off)
  }

  build() {
    ScrollDestination({
      heading: (): void => this.Header(),
      pageShown: (): void => {
        this.visible = true;
        this.load(true);
        const ctx = this.context();
        this.cloud.watch(ctx, true);
        this.cloud.checkCloud(ctx, false).catch((): void => {});
      },
      pageHidden: (): void => {
        this.visible = false;
        ++this.probeGeneration;
        this.cloud.watch(this.context(), false);
      }
    }) {
      Scroll() {
        Column({ space: 16 }) {
          this.CloudCard()
          if (this.cloud.archiveExists && (this.cloud.status === 'synced' || this.cloud.status === 'pending')) {
            this.CloudSummarySection()
          }
          this.OtherMethodsSection()
          this.Policy()
          if (this.operationPhase !== 'idle') {
            Row({ space: 8 }) {
              LoadingProgress().width(22).height(22)
              Text(backupPhaseText(this.operationPhase, this.restoring)).fontSize(15).layoutWeight(1)
              if (!this.canceled && (this.operationPhase === 'pack' || this.operationPhase === 'snapshot' ||
                this.restoring && this.operationPhase !== 'commit' && this.operationPhase !== 'apply')) {
                Button($r('app.string.action_cancel'), { buttonStyle: ButtonStyleMode.TEXTUAL })
                  .onClick((): void => { this.canceled = true; })
              }
            }.padding(12).width('100%')
          }
          if (this.pendingApply) {
            ListRow({ title: $r('app.string.backup_retry_apply'), onTap: (): void => { this.retryApply(); } }).enabled(!this.busy)
          }
          if (!this.configReady && !this.busy) {
            Button($r('app.string.action_retry')).onClick((): void => { this.load(true); })
          }
        }.width('100%').padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 16, bottom: 28 })
      }
      .width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Off)
      .clipContent(ContentClipMode.SAFE_AREA)
      .bindSheet($$this.sheetVisible, this.Sheet, adaptiveSheet({
        scrollSizeMode: ScrollSizeMode.CONTINUOUS,
        height: SheetSize.FIT_CONTENT,
        showClose: false,
        keyboardAvoidMode: this.prompt === 'account' ?
          SheetKeyboardAvoidMode.TRANSLATE_AND_RESIZE : SheetKeyboardAvoidMode.NONE,
        systemMaterial: this.appStyle.sheetMaterial(),
        onDisappear: (): void => this.sheetClosed()
      }, false))
    }
  }
}
