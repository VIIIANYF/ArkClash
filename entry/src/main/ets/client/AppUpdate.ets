import { bundleManager, common } from '@kit.AbilityKit';
import { updateManager } from '@kit.AppGalleryKit';
import { request as transfer } from '@kit.BasicServicesKit';
import { fileIo as fs, hash, picker } from '@kit.CoreFileKit';
import { http } from '@kit.NetworkKit';
import { preferences } from '@kit.ArkData';
import { removeFile } from '../shared/Files';
import { isTabletPcBundle } from './BundleVariant';

const RELEASES = 'https://github.com/VOD-Studio/ArkClash/releases';
const LATEST_RELEASE = 'https://api.github.com/repos/VOD-Studio/ArkClash/releases/latest';
const ALL_RELEASES = 'https://api.github.com/repos/VOD-Studio/ArkClash/releases?per_page=10';
const VERSION = /^v?(0|[1-9]\d{0,8})\.(0|[1-9]\d{0,8})\.(0|[1-9]\d{0,8})(?:-([0-9A-Za-z.-]+))?$/;
const BETA_BUNDLE_VERSION = /^((?:0|[1-9]\d?)\.(?:0|[1-9]\d?)\.(?:0|[1-9]\d{0,2}))\.([1-9]|[1-8]\d|9[0-8])$/;
const SHA256 = /^sha256:[a-f0-9]{64}$/;
const MAX_PACKAGE_BYTES = 256 * 1024 * 1024;
const AUTO_CHECK_DELAY_MS = 1500;
const DOWNLOAD_TIMEOUT_MS = 5 * 60 * 1000;
const AUTO_CHECK = 'autoCheck';
const UPDATE_CHANNEL = 'updateChannel';
const UPDATE_CACHE = 'arkclash-update.hap';

export type AppUpdateChannel = 'stable' | 'prerelease';

interface AppReleaseResponse {
  tag_name: string;
  draft?: boolean;
  prerelease?: boolean;
  assets: AppReleaseResponseAsset[];
}

interface AppReleaseResponseAsset {
  name: string;
  size: number;
  digest?: string;
}

export interface AppReleaseAsset {
  name: string;
  size: number;
  digest: string;
  url: string;
}

export interface AppReleaseStatus {
  installed: string;
  available: string;
  galleryUpdate: boolean;
  assets: AppReleaseAsset[];
}

type AppUpdatePhase = 'idle' | 'downloading' | 'verifying' | 'ready' | 'saving' | 'installing';

export function appReleaseUrl(tag: string): string {
  return `${RELEASES}/tag/${encodeURIComponent(tag)}`;
}

const NUMERIC_ID = /^\d+$/;

function compareNumericIdentifier(before: string, after: string): number {
  const left = before.replace(/^0+/, '') || '0';
  const right = after.replace(/^0+/, '') || '0';
  if (right.length !== left.length) {
    return right.length - left.length;
  }
  if (right === left) { return 0; }
  return right > left ? 1 : -1;
}

// 按 SemVer 2.0.0 §11.4 逐段比较预发布标识：纯数字按数值比较且优先级低于非数字，前缀相同时段数多者更大。
function comparePrerelease(before: string, after: string): number {
  const beforeParts = before.split('.');
  const afterParts = after.split('.');
  const limit = Math.min(beforeParts.length, afterParts.length);
  for (let i = 0; i < limit; i++) {
    const left = beforeParts[i];
    const right = afterParts[i];
    if (left === right) { continue; }
    const leftNumeric = NUMERIC_ID.test(left);
    const rightNumeric = NUMERIC_ID.test(right);
    if (leftNumeric && rightNumeric) {
      return compareNumericIdentifier(left, right);
    }
    if (leftNumeric !== rightNumeric) {
      return rightNumeric ? -1 : 1;
    }
    return right > left ? 1 : -1;
  }
  return afterParts.length - beforeParts.length;
}

// HarmonyOS 包内版本名只允许纯数字，四段 x.y.z.N 在界面展示和比较时还原为 x.y.z-beta.N。
export function formatDisplayVersion(versionName: string): string {
  const beta = BETA_BUNDLE_VERSION.exec(versionName);
  return beta === null ? versionName : `${beta[1]}-beta.${beta[2]}`;
}

export function isNewerRelease(installed: string, release: string): boolean {
  const before = VERSION.exec(formatDisplayVersion(installed));
  const after = VERSION.exec(release);
  if (before === null || after === null) { throw new Error('app_update_version'); }
  for (let index = 1; index <= 3; index++) {
    const delta = Number(after[index]) - Number(before[index]);
    if (delta !== 0) { return delta > 0; }
  }
  const beforePre = before[4] ?? '';
  const afterPre = after[4] ?? '';
  if (beforePre === '' && afterPre === '') { return false; }
  if (beforePre !== '' && afterPre === '') { return true; }
  if (beforePre === '' && afterPre !== '') { return false; }
  return comparePrerelease(beforePre, afterPre) > 0;
}

function collectReleaseAssets(release: AppReleaseResponse, variants: string[]): AppReleaseAsset[] {
  const version = release.tag_name.replace(/^v/, '');
  const assets: AppReleaseAsset[] = [];
  for (const variant of variants) {
    const name = `ArkClash-${version}-${variant}.hap`;
    const entry = release.assets.find((item: AppReleaseResponseAsset): boolean => item?.name === name);
    if (entry === undefined || typeof entry.digest !== 'string' || !SHA256.test(entry.digest) ||
      !Number.isSafeInteger(entry.size) || entry.size <= 0 || entry.size > MAX_PACKAGE_BYTES) { continue; }
    assets.push({ name: name, size: entry.size, digest: entry.digest.slice(7),
      url: `${RELEASES}/download/${encodeURIComponent(release.tag_name)}/${name}` });
  }
  return assets;
}

function releaseAssets(release: AppReleaseResponse, tabletPc: boolean): AppReleaseAsset[] {
  if (tabletPc) {
    const dedicated = collectReleaseAssets(release, [
      'ohos-tablet-2in1-arm64-unsigned', 'tablet-pc-unsigned', 'tablet-pc-debug-signed'
    ]);
    if (dedicated.length > 0) {
      return dedicated;
    }
  }
  return collectReleaseAssets(release, ['ohos-arm64-unsigned', 'unsigned', 'debug-signed']);
}

// 预发布通道从所有非草稿发布中按 SemVer 选最高版本：避免旧分支稳定热修晚发布时掩盖更高的预发布版，
// 同时保证正式版发布后预发布通道用户仍能升级到正式版。
function selectLatestRelease(list: AppReleaseResponse[]): AppReleaseResponse | undefined {
  let latest: AppReleaseResponse | undefined = undefined;
  for (const item of list) {
    if (item === null || item === undefined || item.draft === true ||
      typeof item.tag_name !== 'string' || !VERSION.test(item.tag_name) || !Array.isArray(item.assets)) {
      continue;
    }
    if (latest === undefined || isNewerRelease(latest.tag_name, item.tag_name)) {
      latest = item;
    }
  }
  return latest;
}

async function checkAppRelease(context: common.UIAbilityContext, channel: AppUpdateChannel): Promise<AppReleaseStatus> {
  const bundle = await bundleManager.getBundleInfoForSelf(
    bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION |
      bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_HAP_MODULE);
  const installed = bundle.versionName;
  if (bundle.appInfo.appDistributionType === 'app_gallery') {
    const result = await updateManager.checkAppUpdate(context);
    return { installed: installed, available: '', assets: [],
      galleryUpdate: result.updateAvailable === updateManager.UpdateAvailableCode.LATER_VERSION_EXIST };
  }
  const tabletPc = isTabletPcBundle(bundle);
  const endpoint = channel === 'prerelease' ? ALL_RELEASES : LATEST_RELEASE;
  const request = http.createHttp();
  try {
    const response = await request.request(endpoint, {
      method: http.RequestMethod.GET, expectDataType: http.HttpDataType.STRING, maxLimit: 512 * 1024,
      connectTimeout: 5000, readTimeout: 10000, usingCache: false,
      header: { 'Accept': 'application/vnd.github+json', 'User-Agent': 'ArkClash' }
    });
    if (response.responseCode !== 200 || typeof response.result !== 'string') { throw new Error('app_update_request'); }
    let release: AppReleaseResponse | undefined = undefined;
    if (channel === 'prerelease') {
      const list = JSON.parse(response.result) as AppReleaseResponse[];
      if (Array.isArray(list)) {
        release = selectLatestRelease(list);
      }
    } else {
      release = JSON.parse(response.result) as AppReleaseResponse;
    }
    if (release === undefined || typeof release?.tag_name !== 'string' || !Array.isArray(release.assets)) {
      throw new Error('app_update_version');
    }
    const available = isNewerRelease(installed, release.tag_name) ? release.tag_name : '';
    return { installed: installed, available: available, galleryUpdate: false,
      assets: available === '' ? [] : releaseAssets(release, tabletPc) };
  } finally {
    request.destroy();
  }
}

@ObservedV2
export class AppUpdateState {
  @Trace release?: AppReleaseStatus;
  @Trace checking: boolean = false;
  @Trace checkFailed: boolean = false;
  @Trace automatic: boolean = true;
  @Trace channel: AppUpdateChannel = 'stable';
  @Trace preferenceReady: boolean = false;
  @Trace preferenceSaving: boolean = false;
  @Trace phase: AppUpdatePhase = 'idle';
  @Trace asset?: AppReleaseAsset;
  @Trace received: number = 0;

  private prefs?: preferences.Preferences;
  private preferenceLoad?: Promise<void>;
  private foreground: boolean = false;
  private autoChecked: boolean = false;
  private autoTimer: number = -1;
  private checkGeneration: number = 0;
  private canceled: boolean = false;
  private cancelTransfer?: () => void;
  private cachePath: string = '';

  private loadPreference(context: common.UIAbilityContext): Promise<void> {
    if (this.preferenceLoad === undefined) {
      this.preferenceLoad = this.readPreference(context);
    }
    return this.preferenceLoad;
  }

  private async readPreference(context: common.UIAbilityContext): Promise<void> {
    try {
      this.prefs = await preferences.getPreferences(context, { name: 'app-update' });
      this.automatic = await this.prefs.get(AUTO_CHECK, true) !== false;
      const storedChannel = await this.prefs.get(UPDATE_CHANNEL, 'stable') as string;
      this.channel = storedChannel === 'prerelease' ? 'prerelease' : 'stable';
      this.preferenceReady = true;
    } catch (_error) {
      this.preferenceLoad = undefined;
    }
  }

  async setChannel(context: common.UIAbilityContext, channel: AppUpdateChannel): Promise<void> {
    await this.loadPreference(context);
    const prefs = this.prefs;
    if (prefs === undefined || !this.preferenceReady) { throw new Error('app_update_preference'); }
    if (this.preferenceSaving || this.channel === channel) { return; }
    this.preferenceSaving = true;
    try {
      await prefs.put(UPDATE_CHANNEL, channel);
      await prefs.flush();
      this.channel = channel;
      // 切换通道后失效旧通道的缓存结果与在途检查，避免点击检查更新仍打开旧通道版本。
      this.checkGeneration++;
      this.checking = false;
      this.checkFailed = false;
      if (this.phase === 'idle') {
        this.release = undefined;
      }
    } catch (_error) {
      await prefs.put(UPDATE_CHANNEL, this.channel).catch((): void => {});
      throw new Error('app_update_preference');
    } finally {
      this.preferenceSaving = false;
    }
  }

  async setForeground(context: common.UIAbilityContext, foreground: boolean): Promise<void> {
    this.foreground = foreground;
    if (!foreground) {
      this.clearAutoTimer();
      return;
    }
    await this.loadPreference(context);
    this.scheduleAutoCheck(context);
  }

  async setAutomatic(context: common.UIAbilityContext, enabled: boolean): Promise<void> {
    await this.loadPreference(context);
    const prefs = this.prefs;
    if (prefs === undefined || !this.preferenceReady) { throw new Error('app_update_preference'); }
    if (this.preferenceSaving || this.automatic === enabled) { return; }
    this.preferenceSaving = true;
    this.clearAutoTimer();
    try {
      await prefs.put(AUTO_CHECK, enabled);
      await prefs.flush();
      this.automatic = enabled;
    } catch (_error) {
      await prefs.put(AUTO_CHECK, this.automatic).catch((): void => {});
      throw new Error('app_update_preference');
    } finally {
      this.preferenceSaving = false;
      this.scheduleAutoCheck(context);
    }
  }

  private clearAutoTimer(): void {
    if (this.autoTimer === -1) { return; }
    clearTimeout(this.autoTimer);
    this.autoTimer = -1;
  }

  private scheduleAutoCheck(context: common.UIAbilityContext): void {
    if (!this.foreground || !this.preferenceReady || !this.automatic || this.preferenceSaving ||
      this.autoChecked || this.autoTimer !== -1) { return; }
    this.autoTimer = setTimeout((): void => {
      this.autoTimer = -1;
      this.check(context, true);
    }, AUTO_CHECK_DELAY_MS);
  }

  async check(context: common.UIAbilityContext, automatic: boolean = false): Promise<void> {
    if (this.checking || this.phase !== 'idle') { return; }
    const channel = this.channel;
    const generation = ++this.checkGeneration;
    this.autoChecked = true;
    this.clearAutoTimer();
    this.checking = true;
    this.checkFailed = false;
    try {
      const result = await checkAppRelease(context, channel);
      if (generation === this.checkGeneration && this.channel === channel) {
        this.release = result;
      }
    } catch (_error) {
      if (generation === this.checkGeneration && this.channel === channel) {
        this.checkFailed = !automatic;
      }
    } finally {
      if (generation === this.checkGeneration) {
        this.checking = false;
      }
    }
  }

  async install(context: common.UIAbilityContext): Promise<void> {
    if (!this.release?.galleryUpdate || this.phase !== 'idle' || this.checking) { return; }
    this.phase = 'installing';
    try {
      const result = await updateManager.showUpdateDialog(context);
      if (result !== updateManager.ShowUpdateResultCode.SHOW_DIALOG_SUCCESS) { throw new Error('app_update_install'); }
    } finally {
      this.phase = 'idle';
    }
  }

  async download(context: common.UIAbilityContext, name: string): Promise<void> {
    if (this.phase !== 'idle' || this.checking) { return; }
    const asset = this.release?.assets.find((item: AppReleaseAsset): boolean => item.name === name);
    if (asset === undefined) { return; }
    this.phase = 'downloading';
    this.asset = asset;
    this.received = 0;
    this.canceled = false;
    this.cachePath = `${context.cacheDir}/${UPDATE_CACHE}`;
    try {
      await removeFile(this.cachePath);
      if (this.canceled) { return; }
      const task = await transfer.agent.create(context, {
        action: transfer.agent.Action.DOWNLOAD, mode: transfer.agent.Mode.FOREGROUND,
        url: asset.url, saveas: this.cachePath, title: asset.name, metered: true, retry: false
      });
      try {
        if (this.canceled || !(await this.waitForDownload(task, asset.size))) { return; }
      } finally {
        await transfer.agent.remove(task.tid).catch((): void => {});
      }
      if (this.canceled) { return; }
      this.phase = 'verifying';
      if ((await fs.stat(this.cachePath)).size !== asset.size ||
        (await hash.hash(this.cachePath, 'sha256')).toLowerCase() !== asset.digest) {
        throw new Error('app_update_checksum');
      }
      if (!this.canceled) { this.phase = 'ready'; }
    } catch (error) {
      if (!this.canceled) {
        throw new Error((error as Error).message === 'app_update_checksum' ? 'app_update_checksum' : 'app_update_download');
      }
    } finally {
      if (this.phase !== 'ready') { await this.clearPackage(); }
    }
  }

  private async waitForDownload(task: transfer.agent.Task, size: number): Promise<boolean> {
    let timer = -1;
    let lastProgress = 0;
    try {
      return await new Promise<boolean>((resolve, reject) => {
        this.cancelTransfer = (): void => resolve(false);
        timer = setTimeout((): void => reject(new Error('app_update_download')), DOWNLOAD_TIMEOUT_MS);
        task.on('failed', (): void => reject(new Error('app_update_download')));
        task.on('remove', (): void => reject(new Error('app_update_download')));
        task.on('completed', (): void => resolve(true));
        task.on('progress', (progress: transfer.agent.Progress): void => {
          if (progress.processed > size) {
            reject(new Error('app_update_checksum'));
          } else if (Date.now() - lastProgress >= 250) {
            lastProgress = Date.now();
            this.received = progress.processed;
          }
        });
        task.start().catch((): void => reject(new Error('app_update_download')));
      });
    } finally {
      clearTimeout(timer);
      this.cancelTransfer = undefined;
    }
  }

  async cancel(): Promise<void> {
    if (this.phase === 'ready') {
      this.phase = 'saving';
      await this.clearPackage();
    } else if (this.phase === 'downloading' || this.phase === 'verifying') {
      this.canceled = true;
      this.cancelTransfer?.();
    }
  }

  async save(context: common.UIAbilityContext): Promise<boolean> {
    const asset = this.asset;
    if (this.phase !== 'ready' || asset === undefined) { return false; }
    this.phase = 'saving';
    try {
      const options = new picker.DocumentSaveOptions();
      options.newFileNames = [asset.name];
      options.fileSuffixChoices = ['HAP|.hap'];
      const targets = await new picker.DocumentViewPicker(context).save(options);
      if (targets.length === 0) { return false; }
      const source = await fs.open(this.cachePath, fs.OpenMode.READ_ONLY);
      try {
        const target = await fs.open(targets[0], fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
        try { await fs.copyFile(source.fd, target.fd); }
        finally { await fs.close(target); }
      } finally {
        await fs.close(source);
      }
      await this.clearPackage();
      return true;
    } finally {
      if (this.phase === 'saving') { this.phase = 'ready'; }
    }
  }

  private async clearPackage(): Promise<void> {
    await removeFile(this.cachePath);
    this.asset = undefined;
    this.received = 0;
    this.phase = 'idle';
  }
}

export const appUpdateState: AppUpdateState = new AppUpdateState();
