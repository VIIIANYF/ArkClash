import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BackupControl, restoreBackup } from '../../client/BackupService';
import { CloudBackupState } from '../../client/CloudBackup';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { CapsuleSeg, CapsuleSegOption } from '../../components/CapsuleSeg';
import { formatBytes, formatDateTime } from '../../components/Format';
import {
  ENTER_OFFSET, PrimaryButton, SecondaryButton, SHEET_CARD_RADIUS, SHEET_TEXT_INSET, SHEET_TILE_SIZE,
  SheetHeader, enterMotion
} from '../../components/SheetParts';
import { SymbolIcon } from '../../components/SymbolIcon';
import { PAGE_GUTTER } from '../../components/Theme';
import { BackupPhase, BackupPlan, BackupScope } from '../../shared/backup/BackupModel';
import { backupErrorText, backupPhaseText, extractCloudSyncError } from './BackupLabels';

const SCOPE_OPTIONS: CapsuleSegOption[] = [
  { key: 'all', label: $r('app.string.backup_all') },
  { key: 'profiles', label: $r('app.string.backup_profiles') }
];

/** 重装或空态启动时发现华为云空间备份后呈现的原生底部抽屉，支持一键按选定范围恢复。 */
@ComponentV2
export struct CloudRestoreSheet {
  @Param @Require cloud: CloudBackupState;
  @Param reduceMotion: boolean = false;
  @Event onBusy: (busy: boolean) => void = (_busy: boolean): void => {};
  @Event onRestored: (pendingApply: boolean) => void = (_pendingApply: boolean): void => {};
  @Event onDismiss: () => void = (): void => {};
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private scope: BackupScope = 'all';
  @Local private restoring: boolean = false;
  @Local private operationPhase: BackupPhase = 'idle';
  @Local private entered: boolean = false;
  private mounted: boolean = false;

  aboutToAppear(): void {
    this.mounted = true;
    this.entered = this.reduceMotion;
  }

  aboutToDisappear(): void {
    this.mounted = false;
  }

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private motion(): boolean {
    return !this.reduceMotion;
  }

  private busyLabel(): ResourceStr {
    const label = backupPhaseText(this.operationPhase, true);
    return label === '' ? $r('app.string.backup_cloud_restoring') : label;
  }

  private archiveSubtitle(): ResourceStr {
    if (this.cloud.archiveUpdatedAt > 0) {
      return $r('app.string.backup_cloud_archive_updated', formatDateTime(this.cloud.archiveUpdatedAt));
    }
    return $r('app.string.backup_cloud_huawei');
  }

  private locationBadge(): ResourceStr {
    return this.cloud.archiveCloudOnly ?
      $r('app.string.backup_cloud_location_cloud') : $r('app.string.backup_cloud_location_cached');
  }

  private scopeHint(): ResourceStr {
    return this.scope === 'all' ? $r('app.string.backup_all_hint') : $r('app.string.backup_profiles_hint');
  }

  private notify(message: ResourceStr): void {
    if (!this.mounted) {
      return;
    }
    try {
      this.getUIContext().getPromptAction().showToast({ message: message });
    } catch (_error) {}
  }

  private async runRestore(): Promise<void> {
    if (this.restoring) {
      return;
    }
    const ctx = this.context();
    this.restoring = true;
    this.operationPhase = 'transfer';
    this.onBusy(true);
    const control: BackupControl = {
      phase: (current: BackupPhase): void => {
        if (this.mounted) {
          this.operationPhase = current;
        }
      },
      canceled: (): boolean => false
    };
    try {
      const file = await this.cloud.prepareRestoreFile(ctx);
      const outcome = await restoreBackup(ctx, 'local', this.scope, 'merge', file, undefined, control,
        (_plan: BackupPlan): Promise<boolean> => Promise.resolve(true));
      if (outcome.canceled) {
        return;
      }
      if (!outcome.plan?.changes && !outcome.plan?.settings) {
        this.notify($r('app.string.backup_empty'));
        return;
      }
      await this.cloud.markRestoredFromCloud(ctx);
      this.onRestored(outcome.pendingApply);
    } catch (error) {
      const message = (error as Error).message;
      hilog.warn(0xD000, 'ArkClashBackup', '引导恢复阶段 %{public}s 未完成 %{public}d',
        this.operationPhase, (error as BusinessError).code ?? 0);
      this.notify(backupErrorText(message));
      if (this.mounted && extractCloudSyncError(message) === 'switch_off') {
        this.cloud.openCloudSettings(ctx).catch((): void => {});
      }
    } finally {
      this.restoring = false;
      this.operationPhase = 'idle';
      this.onBusy(false);
    }
  }

  build() {
    Scroll() {
      Column({ space: 14 }) {
        Column() {
          SheetHeader({
            icon: $r('sys.symbol.cloud_and_arrow_down'),
            heading: $r('app.string.backup_cloud_prompt_title'),
            subheading: $r('app.string.backup_cloud_prompt_subtitle'),
            closable: !this.restoring,
            onClose: (): void => {
              if (!this.restoring) {
                this.onDismiss();
              }
            }
          })
        }
        .width('100%')
        .opacity(this.entered ? 1 : 0)
        .translate({ y: this.entered ? 0 : ENTER_OFFSET })
        .animation(enterMotion(this.motion(), 0))

        Column() {
          Row({ space: 12 }) {
            Stack() {
              SymbolIcon({
                symbol: $r('sys.symbol.cloud'),
                iconSize: 20,
                iconColor: this.appStyle.palette.brand
              })
            }
            .width(SHEET_TILE_SIZE)
            .height(SHEET_TILE_SIZE)
            .borderRadius(SHEET_TILE_SIZE / 2)
            .backgroundColor(this.appStyle.palette.brandSoft)
            .flexShrink(0)

            Column({ space: 3 }) {
              Row({ space: 6 }) {
                Text($r('app.string.backup_cloud_archive_label'))
                  .fontFamily(this.appStyle.fontFamily)
                  .fontSize(16)
                  .lineHeight(22)
                  .fontWeight(600)
                  .fontColor($r('sys.color.font_primary'))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)
                Text(formatBytes(this.cloud.archiveSize))
                  .fontFamily(this.appStyle.fontFamily)
                  .fontSize(11)
                  .fontWeight(600)
                  .fontFeature('"tnum" on')
                  .fontColor(this.appStyle.palette.brand)
                  .height(20)
                  .padding({ left: 7, right: 7 })
                  .borderRadius(10)
                  .backgroundColor(this.appStyle.palette.brandSoft)
                  .textAlign(TextAlign.Center)
                  .flexShrink(0)
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)

              Row({ space: 6 }) {
                Text(this.archiveSubtitle())
                  .fontFamily(this.appStyle.fontFamily)
                  .fontSize(13)
                  .lineHeight(18)
                  .fontFeature('"tnum" on')
                  .fontColor($r('sys.color.font_secondary'))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                Text('·')
                  .fontFamily(this.appStyle.fontFamily)
                  .fontSize(13)
                  .fontColor($r('sys.color.font_tertiary'))
                Text(this.locationBadge())
                  .fontFamily(this.appStyle.fontFamily)
                  .fontSize(13)
                  .lineHeight(18)
                  .fontColor($r('sys.color.font_secondary'))
                  .maxLines(1)
              }
              .alignItems(VerticalAlign.Center)
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .alignItems(VerticalAlign.Center)

          Divider()
            .color(this.appStyle.palette.divider)
            .margin({ left: SHEET_TEXT_INSET, right: 16 })

          Column({ space: 10 }) {
            CapsuleSeg({
              options: SCOPE_OPTIONS,
              selectedIndex: this.scope === 'profiles' ? 1 : 0,
              reduceMotion: this.reduceMotion,
              onSelect: (index: number): void => {
                this.scope = index === 1 ? 'profiles' : 'all';
              }
            })
            Text(this.scopeHint())
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(12.5)
              .lineHeight(18)
              .fontColor($r('sys.color.font_secondary'))
              .width('100%')
              .padding({ left: 2, right: 2 })
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 12, bottom: 14 })
          .enabled(!this.restoring)
        }
        .width('100%')
        .backgroundColor(this.appStyle.palette.cardBackground)
        .borderRadius(SHEET_CARD_RADIUS)
        .clip(true)
        .opacity(this.entered ? 1 : 0)
        .translate({ y: this.entered ? 0 : ENTER_OFFSET })
        .animation(enterMotion(this.motion(), 1))

        Column({ space: 10 }) {
          PrimaryButton({
            label: $r('app.string.backup_cloud_restore_now'),
            busyLabel: this.busyLabel(),
            busy: this.restoring,
            onPress: (): void => { this.runRestore(); }
          })
          SecondaryButton({
            label: $r('app.string.backup_cloud_prompt_later'),
            available: !this.restoring,
            onPress: (): void => {
              if (!this.restoring) {
                this.onDismiss();
              }
            }
          })
        }
        .width('100%')
        .margin({ top: 4 })
        .opacity(this.entered ? 1 : 0)
        .translate({ y: this.entered ? 0 : ENTER_OFFSET })
        .animation(enterMotion(this.motion(), 2))
      }
      .width('100%')
      .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 20, bottom: 24 })
    }
    .width('100%')
    .scrollBar(BarState.Off)
    .onAppear((): void => { this.entered = true; })
  }
}
