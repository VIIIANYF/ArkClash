// 华为云空间端云文件协同封装：复用 BackupService 将原子 ZIP 归档写入 context.cloudFileDir
// （/data/storage/el2/cloud/arkclash-backup.zip），通过 cloudSync.FileSync 触发并跟踪真实同步进度；
// 仅在云空间目录中确实存在归档且同步完成（或系统确认已上云）时才标记 synced，不伪造同步成功。
import { common, Want } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import { cloudSync, fileIo as fs, fileUri } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BackupScope } from '../shared/backup/BackupModel';
import { readListAsync } from '../shared/profiles/Store';
import { readAddedRules } from './AddedRules';
import { BackupControl, exportBackupToFile } from './BackupService';

export type CloudBackupStatus = 'synced' | 'pending' | 'disabled' | 'unavailable';
export type CloudSyncErrorKey =
  '' | 'network' | 'wifi' | 'battery' | 'storage_full' | 'local_full' | 'overheat' | 'server' | 'switch_off' | 'io';
export type CloudSyncOutcome = 'synced' | 'pending' | 'cloud_exists' | 'canceled' | 'failed';

export const CLOUD_SYNC_ERROR_PREFIX = 'backup_cloud_sync_';

interface CloudSyncRunResult {
  completed: boolean;
  errorKey: CloudSyncErrorKey;
}

const DOMAIN = 0xD000;
const TAG = 'CloudBackup';
const PREF_CLOUD_ENABLED = 'cloudSyncUserEnabled';
const PREF_CLOUD_SYNCED_AT = 'cloudLastSyncedAt';
const PREF_CLOUD_DISMISSED = 'cloudRestoreDismissedStamp';
const CLOUD_ARCHIVE_NAME = 'arkclash-backup.zip';
// 华为云空间（com.huawei.hmos.clouddrive）MainAbility 声明的 DeepLink；
// 系统设置 com.huawei.hmos.settings 无 cloud_space_settings 子页，传无效 uri 会显示空白页。
const CLOUD_DRIVE_LINK = 'hicloud://cloudDrive/getInfo?path=MainActivity';
const SYNC_WAIT_TIMEOUT_MS = 15000;
// 注册 progress 后若 SA 5204 未在窗口内进入 UPLOADING/DOWNLOADING（例如回放旧态或系统延后调度），及时回退核验文件真实上云位。
const NO_ACTIVITY_SETTLE_MS = 2500;
// 重装或换机拉取远端元数据时，给 SA 5204 稍宽裕的建连窗口。
const PULL_NO_ACTIVITY_SETTLE_MS = 4000;
// 进页自动只读拉取的冷却窗口，避免频繁进出备份页触发端云限流。
const AUTO_PULL_COOLDOWN_MS = 15000;
// 空态启动探测延后到首帧之后，不占用冷启动预算。
const STARTUP_PROBE_DELAY_MS = 1200;
const DOWNLOAD_TIMEOUT_MS = 60000;
const ERR_CLOUD_NOT_READY = 22400001;
const ERR_CLOUD_NO_NETWORK = 22400002;
const ERR_CLOUD_LOW_BATTERY = 22400003;
const ERR_FS_PERM = 13900001;
const ERR_FS_NOENT = 13900002;
const ERR_FS_ACCES = 13900012;
// 对应 @ohos.file.fs 顶层环境枚举 LocationType（未挂载在 fileIo 命名空间下）。
const FILE_LOCATION_LOCAL = 1;
const FILE_LOCATION_CLOUD = 2;

const IDLE_CONTROL: BackupControl = {
  phase: (): void => {},
  canceled: (): boolean => false
};

export function mapCloudErrorType(error: cloudSync.ErrorType): CloudSyncErrorKey {
  switch (error) {
    case cloudSync.ErrorType.NO_ERROR: return '';
    case cloudSync.ErrorType.NETWORK_UNAVAILABLE: return 'network';
    case cloudSync.ErrorType.WIFI_UNAVAILABLE: return 'wifi';
    case cloudSync.ErrorType.BATTERY_LEVEL_LOW:
    case cloudSync.ErrorType.BATTERY_LEVEL_WARNING: return 'battery';
    case cloudSync.ErrorType.CLOUD_STORAGE_FULL: return 'storage_full';
    case cloudSync.ErrorType.LOCAL_STORAGE_FULL: return 'local_full';
    case cloudSync.ErrorType.DEVICE_TEMPERATURE_TOO_HIGH: return 'overheat';
    case cloudSync.ErrorType.REMOTE_SERVER_ABNORMAL: return 'server';
    default: return 'io';
  }
}

function mapStartExceptionCode(code: number): CloudSyncErrorKey {
  if (code === ERR_CLOUD_NOT_READY || code === ERR_FS_PERM || code === ERR_FS_NOENT || code === ERR_FS_ACCES) {
    return 'switch_off';
  }
  if (code === ERR_CLOUD_NO_NETWORK) {
    return 'network';
  }
  if (code === ERR_CLOUD_LOW_BATTERY) {
    return 'battery';
  }
  return 'io';
}

function resolveCloudDir(context: common.UIAbilityContext): string {
  const dir = context.cloudFileDir ?? '';
  return dir.endsWith('/') ? dir.slice(0, -1) : dir;
}

@ObservedV2
export class CloudBackupState {
  @Trace status: CloudBackupStatus = 'disabled';
  @Trace lastSyncedAt: number = 0;
  @Trace localEnabled: boolean = false;
  @Trace archiveExists: boolean = false;
  @Trace archiveSize: number = 0;
  @Trace archiveUpdatedAt: number = 0;
  @Trace archiveCloudOnly: boolean = false;
  @Trace archiveInCloud: boolean = false;
  private archiveUploaded: boolean = false;
  @Trace profilesCount: number = 0;
  @Trace rulesCount: number = 0;
  @Trace busy: boolean = false;
  @Trace checking: boolean = false;
  @Trace lastError: CloudSyncErrorKey = '';
  @Trace restoreOfferPending: boolean = false;
  private prefs?: preferences.Preferences;
  private dismissedStamp: string = '';
  private lastPullAt: number = 0;
  private cloudMetadataChecked: boolean = false;
  private pullInFlight?: Promise<boolean>;
  private watchSync?: cloudSync.FileSync;
  private watchHandler?: (progress: cloudSync.SyncProgress) => void;
  private watchContext?: common.UIAbilityContext;
  private startupProbeTimer: number = -1;
  private startupProbed: boolean = false;

  private supported(): boolean {
    return canIUse('SystemCapability.FileManagement.DistributedFileService.CloudSync.Core');
  }

  archivePath(context: common.UIAbilityContext): string {
    const dir = resolveCloudDir(context);
    return dir === '' ? '' : `${dir}/${CLOUD_ARCHIVE_NAME}`;
  }

  private archiveStamp(): string {
    return this.archiveExists ? `${this.archiveUpdatedAt}:${this.archiveSize}` : '';
  }

  private applyStatus(enabled: boolean): void {
    if (!this.archiveExists) {
      // 旧版本未写入实际归档文件就保存了 enabled；没有真实文件时不再显示「已同步」。
      this.status = 'disabled';
      return;
    }
    if (!enabled) {
      // 换机/重装后云端已下发归档目录项：保持 disabled 提示「发现云端备份」，允许直接恢复。
      this.status = 'disabled';
      return;
    }
    if (this.archiveUploaded) {
      this.status = 'synced';
      this.lastError = '';
    } else {
      this.status = 'pending';
    }
  }

  private syncRestoreOffer(): void {
    if (this.status === 'unavailable' || this.localEnabled || !this.archiveExists ||
      this.profilesCount > 0 || this.rulesCount > 0 || this.dismissedStamp === this.archiveStamp()) {
      this.restoreOfferPending = false;
    }
  }

  /** 读取本地数量与云空间目录内真实归档状态，不在每次进页时无条件触发 FileSync.start() 避免高频调用。 */
  async refresh(context: common.UIAbilityContext): Promise<void> {
    let enabled = false;
    try {
      this.prefs = await preferences.getPreferences(context, { name: 'settings' });
      enabled = await this.prefs.get(PREF_CLOUD_ENABLED, false) as boolean;
      this.lastSyncedAt = await this.prefs.get(PREF_CLOUD_SYNCED_AT, 0) as number;
      this.dismissedStamp = await this.prefs.get(PREF_CLOUD_DISMISSED, '') as string;
    } catch (_error) {}
    this.localEnabled = enabled;

    const counts: Promise<void>[] = [
      readListAsync(context.filesDir).then((list): void => {
        this.profilesCount = list.profiles.length;
      }).catch((): void => {}),
      readAddedRules(context.filesDir).then((rules): void => {
        this.rulesCount = rules.rules.length;
      }).catch((): void => {})
    ];
    await Promise.all(counts);

    const dir = resolveCloudDir(context);
    if (!this.supported() || dir === '') {
      this.clearArchiveState();
      this.status = 'unavailable';
      this.restoreOfferPending = false;
      return;
    }

    const dirAccessible = await fs.access(dir).catch((): boolean => false);
    if (!dirAccessible) {
      this.clearArchiveState();
      this.status = 'disabled';
      this.restoreOfferPending = false;
      hilog.info(DOMAIN, TAG, 'refresh cloud dir missing');
      return;
    }

    await this.inspectArchive(`${dir}/${CLOUD_ARCHIVE_NAME}`);
    if (this.archiveExists && this.lastError === 'switch_off') {
      this.lastError = '';
    }
    this.applyStatus(enabled);
    this.syncRestoreOffer();
  }

  /** 只读拉取云端元数据目录并核验归档：不写入本地文件，用于重装/换机发现已有备份或用户手动检查。 */
  async checkCloud(context: common.UIAbilityContext, force: boolean = false): Promise<boolean> {
    await this.refresh(context);
    if (this.status === 'unavailable') {
      return false;
    }
    if (this.archiveExists && !force) {
      return true;
    }
    if (this.pullInFlight !== undefined) {
      return await this.pullInFlight;
    }
    if (!force && (this.busy || (this.lastPullAt > 0 && Date.now() - this.lastPullAt < AUTO_PULL_COOLDOWN_MS &&
      this.lastError !== 'switch_off'))) {
      return this.archiveExists;
    }

    const dir = resolveCloudDir(context);
    const targetPath = `${dir}/${CLOUD_ARCHIVE_NAME}`;
    const task = (async (): Promise<boolean> => {
      this.checking = true;
      this.lastPullAt = Date.now();
      try {
        const result = await this.runFileSync(PULL_NO_ACTIVITY_SETTLE_MS);
        await this.inspectArchive(targetPath);
        if (result.errorKey !== '') {
          this.cloudMetadataChecked = false;
          this.lastError = result.errorKey;
        } else {
          this.cloudMetadataChecked = true;
          this.lastError = '';
        }
        this.applyStatus(this.localEnabled);
        this.syncRestoreOffer();
        hilog.info(DOMAIN, TAG, 'checkCloud exists=%{public}d size=%{public}d err=%{public}s',
          this.archiveExists ? 1 : 0, this.archiveSize, this.lastError);
        return this.archiveExists;
      } finally {
        this.checking = false;
        this.pullInFlight = undefined;
      }
    })();
    this.pullInFlight = task;
    return await task;
  }

  /** 订阅或退订端云同步进度通知：后台完成上云或下发元数据时原地刷新界面，避免依赖仅限公共目录的 registerChange。 */
  watch(context: common.UIAbilityContext, active: boolean): void {
    if (!active) {
      if (this.watchSync !== undefined && this.watchHandler !== undefined) {
        try {
          this.watchSync.off('progress', this.watchHandler);
        } catch (_error) {}
      }
      this.watchSync = undefined;
      this.watchHandler = undefined;
      this.watchContext = undefined;
      return;
    }
    if (!this.supported()) {
      return;
    }
    this.watchContext = context;
    if (this.watchSync !== undefined) {
      return;
    }
    try {
      const observer = new cloudSync.FileSync();
      // 忽略注册瞬间 SA 5204 回放的历史粘性态，只响应后续真实端云进度变化。
      let armed = false;
      const onProgress = (progress: cloudSync.SyncProgress): void => {
        if (!armed || this.busy || this.checking) {
          return;
        }
        const host = this.watchContext;
        if (host === undefined) {
          return;
        }
        if (progress.state === cloudSync.SyncState.COMPLETED ||
          progress.state === cloudSync.SyncState.UPLOAD_FAILED ||
          progress.state === cloudSync.SyncState.DOWNLOAD_FAILED ||
          progress.state === cloudSync.SyncState.STOPPED) {
          const errorKey = mapCloudErrorType(progress.error);
          if (errorKey !== '') {
            this.lastError = errorKey;
          } else if (progress.state === cloudSync.SyncState.COMPLETED) {
            this.lastError = '';
          }
          this.refresh(host).catch((): void => {});
        }
      };
      observer.on('progress', onProgress);
      armed = true;
      this.watchSync = observer;
      this.watchHandler = onProgress;
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'watch FileSync skipped %{public}d', (error as BusinessError).code ?? 0);
    }
  }

  /** 空态冷启动延后探测：仅当本机无配置且未启用过云同步时静默拉取一次元数据，发现归档才触发恢复引导。 */
  scheduleStartupProbe(context: common.UIAbilityContext): void {
    if (this.startupProbed || this.startupProbeTimer !== -1 || !this.supported()) {
      return;
    }
    this.startupProbeTimer = setTimeout((): void => {
      this.startupProbeTimer = -1;
      this.startupProbed = true;
      this.probeForRestore(context).catch((): void => {});
    }, STARTUP_PROBE_DELAY_MS);
  }

  cancelStartupProbe(): void {
    if (this.startupProbeTimer !== -1) {
      clearTimeout(this.startupProbeTimer);
      this.startupProbeTimer = -1;
    }
  }

  async probeForRestore(context: common.UIAbilityContext): Promise<boolean> {
    await this.refresh(context);
    if (this.status === 'unavailable' || this.localEnabled || this.profilesCount > 0 || this.rulesCount > 0) {
      this.restoreOfferPending = false;
      return false;
    }
    if (!this.archiveExists) {
      await this.checkCloud(context, true);
    }
    if (this.archiveExists && !this.localEnabled && this.profilesCount === 0 && this.rulesCount === 0 &&
      this.dismissedStamp !== this.archiveStamp()) {
      this.restoreOfferPending = true;
      return true;
    }
    this.restoreOfferPending = false;
    return false;
  }

  async dismissRestoreOffer(context: common.UIAbilityContext): Promise<void> {
    this.restoreOfferPending = false;
    const stamp = this.archiveStamp();
    if (stamp === '') {
      return;
    }
    this.dismissedStamp = stamp;
    try {
      this.prefs = this.prefs ?? await preferences.getPreferences(context, { name: 'settings' });
      this.prefs.putSync(PREF_CLOUD_DISMISSED, stamp);
      await this.prefs.flush();
    } catch (_error) {}
  }

  async markRestoredFromCloud(context: common.UIAbilityContext): Promise<void> {
    this.restoreOfferPending = false;
    this.localEnabled = true;
    this.lastError = '';
    const stamp = Math.max(this.archiveUpdatedAt, Date.now());
    this.lastSyncedAt = stamp;
    try {
      this.prefs = this.prefs ?? await preferences.getPreferences(context, { name: 'settings' });
      this.prefs.putSync(PREF_CLOUD_ENABLED, true);
      this.prefs.putSync(PREF_CLOUD_SYNCED_AT, stamp);
      await this.prefs.flush();
    } catch (_error) {}
    await this.refresh(context);
  }

  /**
   * 打包真实备份到 /data/storage/el2/cloud 并触发一次端云同步。
   * 首次在本机启用且未明确允许覆盖时，先做只读云端核验，避免重装后的空沙箱覆盖已有云端归档。
   */
  async syncNow(context: common.UIAbilityContext, scope: BackupScope = 'all',
    control: BackupControl = IDLE_CONTROL, allowOverwrite: boolean = false): Promise<CloudSyncOutcome> {
    if (this.busy) {
      return 'failed';
    }
    if (this.pullInFlight !== undefined) {
      await this.pullInFlight.catch((): boolean => false);
    }
    const dir = resolveCloudDir(context);
    if (!this.supported() || dir === '') {
      this.status = 'unavailable';
      return 'failed';
    }
    this.busy = true;
    this.lastError = '';
    try {
      this.prefs = this.prefs ?? await preferences.getPreferences(context, { name: 'settings' });
      const wasEnabled = await this.prefs.get(PREF_CLOUD_ENABLED, false) as boolean;
      this.localEnabled = wasEnabled;
      const targetPath = `${dir}/${CLOUD_ARCHIVE_NAME}`;

      if (!wasEnabled && !allowOverwrite) {
        await this.inspectArchive(targetPath);
        if (!this.archiveExists && !this.cloudMetadataChecked) {
          const preflight = await this.runFileSync(PULL_NO_ACTIVITY_SETTLE_MS);
          await this.inspectArchive(targetPath);
          if (preflight.errorKey !== '') {
            this.cloudMetadataChecked = false;
            this.lastError = preflight.errorKey;
            this.applyStatus(wasEnabled);
            return 'failed';
          }
          this.cloudMetadataChecked = true;
        }
        if (this.archiveExists) {
          this.applyStatus(wasEnabled);
          return 'cloud_exists';
        }
      }

      if (!(await fs.access(dir).catch((): boolean => false))) {
        await fs.mkdir(dir);
      }
      await exportBackupToFile(context, scope, targetPath, control);
      await this.inspectArchive(targetPath);
      const uploadedBeforeSync = this.archiveUploaded;

      const result = await this.runFileSync();
      await this.inspectArchive(targetPath);

      if (result.errorKey === 'switch_off') {
        this.cloudMetadataChecked = false;
        this.lastError = 'switch_off';
        this.status = wasEnabled ? 'pending' : 'disabled';
        return 'failed';
      }

      this.localEnabled = true;
      this.restoreOfferPending = false;
      this.prefs.putSync(PREF_CLOUD_ENABLED, true);
      if (result.errorKey !== '') {
        await this.prefs.flush();
        this.lastError = result.errorKey;
        this.status = 'pending';
        return 'failed';
      }

      this.cloudMetadataChecked = true;
      if (result.completed || (!uploadedBeforeSync && this.archiveUploaded)) {
        const now = Date.now();
        this.lastSyncedAt = now;
        this.prefs.putSync(PREF_CLOUD_SYNCED_AT, now);
        await this.prefs.flush();
        this.status = 'synced';
        this.lastError = '';
        return 'synced';
      }

      // FileSync.start 已接受任务但受系统策略延后上传：如实显示待系统同步。
      await this.prefs.flush();
      this.status = 'pending';
      this.lastError = '';
      return 'pending';
    } catch (error) {
      const message = (error as Error).message;
      if (message === 'backup_canceled') {
        return 'canceled';
      }
      const code = (error as BusinessError).code ?? 0;
      hilog.warn(DOMAIN, TAG, 'cloud backup sync failed %{public}d', code);
      this.lastError = code !== 0 ? mapStartExceptionCode(code) : 'io';
      this.status = this.archiveExists && this.localEnabled ? 'pending' : 'disabled';
      return 'failed';
    } finally {
      this.busy = false;
    }
  }

  /** 确保云空间归档已存在于本地缓存并返回路径，供 BackupService.restoreBackup 原子恢复。 */
  async prepareRestoreFile(context: common.UIAbilityContext): Promise<string> {
    const dir = resolveCloudDir(context);
    if (!this.supported() || dir === '') {
      throw new Error('backup_cloud_unavailable');
    }
    const path = `${dir}/${CLOUD_ARCHIVE_NAME}`;
    await this.inspectArchive(path);
    if (!this.archiveExists) {
      // 刚在新设备或重装后启用同步时，尝试拉取一次元数据目录，并透传真实同步错误而非吞成空备份。
      const result = await this.runFileSync(PULL_NO_ACTIVITY_SETTLE_MS);
      await this.inspectArchive(path);
      if (!this.archiveExists) {
        if (result.errorKey !== '') {
          this.cloudMetadataChecked = false;
          this.lastError = result.errorKey;
          throw new Error(`${CLOUD_SYNC_ERROR_PREFIX}${result.errorKey}`);
        }
        this.cloudMetadataChecked = true;
        throw new Error('backup_cloud_empty');
      }
    }
    if (this.archiveCloudOnly) {
      await this.downloadCloudFile(path);
      await this.inspectArchive(path);
      if (this.archiveCloudOnly) {
        throw new Error('backup_cloud_download');
      }
    }
    return path;
  }

  /** 优先通过官方 DeepLink 拉起华为云空间应用，失败时回退到系统设置首页（不传无效 uri）。 */
  async openCloudSettings(context: common.UIAbilityContext): Promise<boolean> {
    try {
      await context.openLink(CLOUD_DRIVE_LINK, { appLinkingOnly: false });
      return true;
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'openLink cloudDrive failed %{public}d', (error as BusinessError).code ?? -1);
    }
    try {
      const appWant: Want = {
        bundleName: 'com.huawei.hmos.clouddrive',
        abilityName: 'MainAbility'
      };
      await context.startAbility(appWant);
      return true;
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'startAbility clouddrive failed %{public}d', (error as BusinessError).code ?? -1);
    }
    try {
      const settingsWant: Want = {
        bundleName: 'com.huawei.hmos.settings',
        abilityName: 'com.huawei.hmos.settings.MainAbility'
      };
      await context.startAbility(settingsWant);
      return true;
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'startAbility settings failed %{public}d', (error as BusinessError).code ?? -1);
      return false;
    }
  }

  private clearArchiveState(): void {
    this.archiveExists = false;
    this.archiveSize = 0;
    this.archiveUpdatedAt = 0;
    this.archiveCloudOnly = false;
    this.archiveInCloud = false;
    this.archiveUploaded = false;
  }

  private readFileSyncState(path: string): number {
    try {
      return Number(cloudSync.getCoreFileSyncState(fileUri.getUriFromPath(path)));
    } catch (_error) {
      return -1;
    }
  }

  private async inspectArchive(path: string): Promise<void> {
    try {
      const info = await fs.stat(path);
      if (info.size <= 0) {
        this.clearArchiveState();
        return;
      }
      const loc = Number(info.location);
      const fileState = this.readFileSyncState(path);
      this.archiveExists = true;
      this.archiveSize = info.size;
      this.archiveUpdatedAt = info.mtime > 0 ? (info.mtime > 1e12 ? info.mtime : info.mtime * 1000) : 0;
      this.archiveInCloud = (loc & FILE_LOCATION_CLOUD) !== 0;
      this.archiveCloudOnly = this.archiveInCloud && (loc & FILE_LOCATION_LOCAL) === 0;
      if (fileState === cloudSync.FileState.UPLOAD_SUCCESS ||
        fileState === cloudSync.FileState.INITIAL_AFTER_DOWNLOAD) {
        this.archiveUploaded = true;
      } else if (fileState === cloudSync.FileState.UPLOADING ||
        fileState === cloudSync.FileState.TO_BE_UPLOADED ||
        fileState === cloudSync.FileState.STOPPED ||
        fileState === cloudSync.FileState.UPLOAD_FAILURE) {
        this.archiveUploaded = false;
      } else {
        this.archiveUploaded = this.archiveInCloud;
      }
      hilog.info(DOMAIN, TAG, 'inspect archive size=%{public}d loc=%{public}d state=%{public}d uploaded=%{public}d',
        info.size, loc, fileState, this.archiveUploaded ? 1 : 0);
    } catch (_error) {
      this.clearArchiveState();
    }
  }

  private async runFileSync(idleSettleMs: number = NO_ACTIVITY_SETTLE_MS): Promise<CloudSyncRunResult> {
    if (!canIUse('SystemCapability.FileManagement.DistributedFileService.CloudSync.Core')) {
      return { completed: false, errorKey: 'io' };
    }
    // 端云文件协同文档要求监听 progress 与 start 必须复用同一个 FileSync 实例。
    const sync = new cloudSync.FileSync();
    return await new Promise<CloudSyncRunResult>((resolve: (value: CloudSyncRunResult) => void): void => {
      let settled = false;
      let startInvoked = false;
      let startResolved = false;
      let sawActive = false;
      let pendingResult: CloudSyncRunResult | undefined = undefined;
      let timerId: number = -1;
      let settleTimerId: number = -1;
      const clearSettleTimer = (): void => {
        if (settleTimerId !== -1) {
          clearTimeout(settleTimerId);
          settleTimerId = -1;
        }
      };
      const finish = (result: CloudSyncRunResult): void => {
        if (settled) {
          return;
        }
        settled = true;
        clearSettleTimer();
        if (timerId !== -1) {
          clearTimeout(timerId);
          timerId = -1;
        }
        try {
          sync.off('progress', onProgress);
        } catch (_error) {}
        hilog.info(DOMAIN, TAG, 'FileSync finished completed=%{public}d active=%{public}d err=%{public}s',
          result.completed ? 1 : 0, sawActive ? 1 : 0, result.errorKey);
        resolve(result);
      };
      const armIdleSettle = (): void => {
        if (settled || sawActive || !startResolved || settleTimerId !== -1) {
          return;
        }
        settleTimerId = setTimeout((): void => {
          finish({ completed: false, errorKey: '' });
        }, idleSettleMs);
      };
      const deliver = (result: CloudSyncRunResult): void => {
        if (startResolved) {
          finish(result);
        } else {
          pendingResult = result;
        }
      };
      const onProgress = (progress: cloudSync.SyncProgress): void => {
        if (settled) {
          return;
        }
        hilog.info(DOMAIN, TAG, 'FileSync progress state=%{public}d err=%{public}d started=%{public}d',
          progress.state, progress.error, startInvoked ? 1 : 0);
        if (progress.state === cloudSync.SyncState.UPLOADING ||
          progress.state === cloudSync.SyncState.DOWNLOADING) {
          sawActive = true;
          clearSettleTimer();
          return;
        }
        // SA 5204 在 on('progress') 注册时会立即回放历史 COMPLETED/STOPPED 粘性态；
        // 忽略 start() 调用前的终态回调，避免提前解绑并吞掉 start() 异常。
        if (!startInvoked) {
          return;
        }
        if (progress.state === cloudSync.SyncState.UPLOAD_FAILED ||
          progress.state === cloudSync.SyncState.DOWNLOAD_FAILED) {
          const mapped = mapCloudErrorType(progress.error);
          deliver({ completed: false, errorKey: mapped !== '' ? mapped : 'io' });
          return;
        }
        if (progress.state === cloudSync.SyncState.COMPLETED) {
          const errorKey = mapCloudErrorType(progress.error);
          if (errorKey !== '') {
            deliver({ completed: false, errorKey: errorKey });
          } else if (sawActive) {
            deliver({ completed: true, errorKey: '' });
          } else {
            armIdleSettle();
          }
          return;
        }
        if (progress.state === cloudSync.SyncState.STOPPED) {
          const errorKey = mapCloudErrorType(progress.error);
          if (errorKey !== '' || sawActive) {
            deliver({ completed: false, errorKey: errorKey });
          } else {
            armIdleSettle();
          }
        }
      };
      try {
        sync.on('progress', onProgress);
      } catch (_error) {}
      timerId = setTimeout((): void => {
        finish({ completed: false, errorKey: '' });
      }, SYNC_WAIT_TIMEOUT_MS);
      startInvoked = true;
      sync.start().then((): void => {
        startResolved = true;
        if (pendingResult !== undefined) {
          finish(pendingResult);
        } else if (!sawActive) {
          armIdleSettle();
        }
      }).catch((error: BusinessError): void => {
        const code = error.code ?? 0;
        hilog.warn(DOMAIN, TAG, 'FileSync.start rejected %{public}d', code);
        finish({ completed: false, errorKey: mapStartExceptionCode(code) });
      });
    });
  }

  private async downloadCloudFile(path: string): Promise<void> {
    if (!canIUse('SystemCapability.FileManagement.DistributedFileService.CloudSync.Core')) {
      throw new Error('backup_cloud_unavailable');
    }
    const targetUri = fileUri.getUriFromPath(path);
    const cache = new cloudSync.CloudFileCache();
    await new Promise<void>((resolve: () => void, reject: (reason: Error) => void): void => {
      let settled = false;
      let timerId: number = -1;
      const cleanup = (): void => {
        if (timerId !== -1) {
          clearTimeout(timerId);
          timerId = -1;
        }
        try {
          cache.off('progress', onProgress);
        } catch (_error) {}
      };
      const onProgress = (progress: cloudSync.DownloadProgress): void => {
        if (settled || progress.uri !== targetUri) {
          return;
        }
        if (progress.state === cloudSync.State.COMPLETED) {
          settled = true;
          cleanup();
          resolve();
        } else if (progress.state === cloudSync.State.FAILED || progress.state === cloudSync.State.STOPPED) {
          settled = true;
          cleanup();
          reject(new Error('backup_cloud_download'));
        }
      };
      try {
        cache.on('progress', onProgress);
      } catch (_error) {}
      timerId = setTimeout((): void => {
        if (!settled) {
          settled = true;
          cleanup();
          reject(new Error('backup_cloud_download'));
        }
      }, DOWNLOAD_TIMEOUT_MS);
      cache.start(targetUri).catch((error: BusinessError): void => {
        if (!settled) {
          settled = true;
          cleanup();
          hilog.warn(DOMAIN, TAG, 'CloudFileCache.start rejected %{public}d', error.code ?? 0);
          reject(new Error('backup_cloud_download'));
        }
      });
    });
  }
}

export const cloudBackupState: CloudBackupState = new CloudBackupState();
