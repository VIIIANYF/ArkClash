import { bundleManager, common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { image } from '@kit.ImageKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0A11;
const TAG = 'AppLauncherIcon';
// 独立于 appearance preferences，避免便携备份把本机桌面图标状态带到不支持或版本不同的设备上。
const PREF_STORE = 'launcher_icon';
const PREF_KEY = 'activeIcon';

const ERR_CAPABILITY_NOT_SUPPORTED = 801;
const ERR_ICON_NOT_CONFIGURED = 17700308;
const ERR_NO_ALTERNATE_ENABLED = 17700309;
const ERR_SET_FAILED = 17700310;
const ERR_GET_FAILED = 17700311;

export type AppLauncherIconSwitchResult = 'ok' | 'noop' | 'busy' | 'unsupported' | 'theme_conflict' | 'failed';

export interface AppLauncherIconSpec {
  /** 空串表示默认图标，非空值须与 AppScope/app.json5 的 alternateIcons[].name 一致。 */
  id: string;
  label: Resource;
  description: Resource;
  preview: Resource;
  /** 预览舞台柔和氛围光晕色（#RRGGBB）。 */
  glowHex: string;
  /** 图标卡片投影底色（#AARRGGBB）。 */
  shadowArgb: string;
}

export const APP_LAUNCHER_ICONS: AppLauncherIconSpec[] = [
  {
    id: '',
    label: $r('app.string.theme_app_icon_default'),
    description: $r('app.string.theme_app_icon_default_desc'),
    preview: $r('app.media.startIcon'),
    glowHex: '#1A6BFF',
    shadowArgb: '#3D0A4ED6'
  },
  {
    id: 'felt',
    label: $r('app.string.theme_app_icon_felt'),
    description: $r('app.string.theme_app_icon_felt_desc'),
    preview: $r('app.media.icon_preview_felt'),
    glowHex: '#008C8E',
    shadowArgb: '#3D006669'
  },
  {
    id: 'paper',
    label: $r('app.string.theme_app_icon_paper'),
    description: $r('app.string.theme_app_icon_paper_desc'),
    preview: $r('app.media.icon_preview_paper'),
    glowHex: '#2536A3',
    shadowArgb: '#4018247A'
  },
  {
    id: 'enamel',
    label: $r('app.string.theme_app_icon_enamel'),
    description: $r('app.string.theme_app_icon_enamel_desc'),
    preview: $r('app.media.icon_preview_enamel'),
    glowHex: '#C99B3B',
    shadowArgb: '#45052B42'
  },
  {
    id: 'flat',
    label: $r('app.string.theme_app_icon_flat'),
    description: $r('app.string.theme_app_icon_flat_desc'),
    preview: $r('app.media.icon_preview_flat'),
    glowHex: '#0F62FF',
    shadowArgb: '#3D0844C7'
  },
  {
    id: 'pixel',
    label: $r('app.string.theme_app_icon_pixel'),
    description: $r('app.string.theme_app_icon_pixel_desc'),
    preview: $r('app.media.icon_preview_pixel'),
    glowHex: '#3B369E',
    shadowArgb: '#4514125C'
  },
  {
    id: 'goofy',
    label: $r('app.string.theme_app_icon_goofy'),
    description: $r('app.string.theme_app_icon_goofy_desc'),
    preview: $r('app.media.icon_preview_goofy'),
    glowHex: '#2474FF',
    shadowArgb: '#3D0A4ED6'
  }
];

export function appLauncherIconSpec(id: string): AppLauncherIconSpec {
  const found = APP_LAUNCHER_ICONS.find((item: AppLauncherIconSpec): boolean => item.id === id);
  return found ?? APP_LAUNCHER_ICONS[0];
}

function isKnownIconId(id: string): boolean {
  return APP_LAUNCHER_ICONS.some((item: AppLauncherIconSpec): boolean => item.id === id);
}

function errorCodeOf(error: Object): number {
  const err = error as BusinessError;
  return typeof err.code === 'number' ? err.code : -1;
}

@ObservedV2
export class AppLauncherIconState {
  @Trace currentId: string = '';
  @Trace switchingId: string = '';
  @Trace supported: boolean = true;
  private context?: common.UIAbilityContext;
  private prefs?: preferences.Preferences;
  private refreshing?: Promise<void>;

  @Computed
  get currentSpec(): AppLauncherIconSpec {
    return appLauncherIconSpec(this.currentId);
  }

  @Computed
  get currentPreview(): Resource {
    return this.currentSpec.preview;
  }

  /** 启动时异步绑定上下文并校准系统真实图标状态，不阻塞首帧渲染。 */
  attach(context: common.UIAbilityContext): void {
    this.context = context;
    this.loadCacheAndSync(context).catch((): void => {});
  }

  detach(): void {
    this.context = undefined;
  }

  private async loadCacheAndSync(context: common.UIAbilityContext): Promise<void> {
    try {
      const store = await preferences.getPreferences(context, { name: PREF_STORE });
      this.prefs = store;
      const saved = await store.get(PREF_KEY, '');
      if (typeof saved === 'string' && isKnownIconId(saved) && this.switchingId === '') {
        this.currentId = saved;
      }
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'Could not read cached icon: %{public}d', errorCodeOf(error as Object));
    }
    await this.refresh();
  }

  /** 以系统包管理返回的 enabled 状态为准刷新当前图标。 */
  refresh(): Promise<void> {
    if (this.refreshing !== undefined) {
      return this.refreshing;
    }
    const task = this.querySystem().finally((): void => {
      if (this.refreshing === task) {
        this.refreshing = undefined;
      }
    });
    this.refreshing = task;
    return task;
  }

  private async querySystem(): Promise<void> {
    if (!canIUse('SystemCapability.BundleManager.BundleFramework.Core')) {
      this.supported = false;
      return;
    }
    try {
      const list = await bundleManager.getAlternateIcons();
      this.supported = true;
      const active = list.find((item: bundleManager.AlternateIconInfo): boolean => item.enabled);
      const activeId = active !== undefined && isKnownIconId(active.iconName) ? active.iconName : '';
      if (this.switchingId === '') {
        this.currentId = activeId;
        await this.persist(activeId);
        this.syncPcWindowIcon(activeId).catch((): void => {});
      }
    } catch (error) {
      const code = errorCodeOf(error as Object);
      if (code === ERR_GET_FAILED || code === ERR_CAPABILITY_NOT_SUPPORTED) {
        this.supported = false;
      }
      hilog.warn(DOMAIN, TAG, 'getAlternateIcons failed: %{public}d', code);
    }
  }

  /** 切换桌面与应用内图标；传空串恢复默认图标。 */
  async select(targetId: string): Promise<AppLauncherIconSwitchResult> {
    if (!isKnownIconId(targetId)) {
      return 'failed';
    }
    if (this.switchingId !== '') {
      return 'busy';
    }
    if (targetId === this.currentId) {
      return 'noop';
    }
    if (!canIUse('SystemCapability.BundleManager.BundleFramework.Core')) {
      this.supported = false;
      return 'unsupported';
    }
    this.switchingId = targetId;
    try {
      await bundleManager.setAlternateIcon(targetId);
      this.supported = true;
      this.currentId = targetId;
      await this.persist(targetId);
      this.syncPcWindowIcon(targetId).catch((): void => {});
      return 'ok';
    } catch (error) {
      const code = errorCodeOf(error as Object);
      // 当前本就使用默认图标时再传空串会抛 17700309，视为已处于默认状态。
      if (targetId === '' && code === ERR_NO_ALTERNATE_ENABLED) {
        this.supported = true;
        this.currentId = '';
        await this.persist('');
        this.syncPcWindowIcon('').catch((): void => {});
        return 'ok';
      }
      hilog.warn(DOMAIN, TAG, 'setAlternateIcon(%{public}s) failed: %{public}d', targetId || 'default', code);
      if (code === ERR_SET_FAILED) {
        return 'theme_conflict';
      }
      if (code === ERR_CAPABILITY_NOT_SUPPORTED) {
        this.supported = false;
        return 'unsupported';
      }
      if (code === ERR_ICON_NOT_CONFIGURED) {
        return 'failed';
      }
      return 'failed';
    } finally {
      this.switchingId = '';
    }
  }

  private async persist(id: string): Promise<void> {
    const context = this.context;
    if (context === undefined) {
      return;
    }
    try {
      const store = this.prefs ?? await preferences.getPreferences(context, { name: PREF_STORE });
      this.prefs = store;
      await store.put(PREF_KEY, id);
      await store.flush();
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'Could not persist active icon: %{public}d', errorCodeOf(error as Object));
    }
  }

  // PC / 2in1 额外同步窗口与任务栏图标，手机和平板不调用以避免无意义的 801 报错。
  private async syncPcWindowIcon(id: string): Promise<void> {
    if (deviceInfo.deviceType !== '2in1') {
      return;
    }
    const context = this.context;
    if (context === undefined) {
      return;
    }
    const spec = appLauncherIconSpec(id);
    let source: image.ImageSource | undefined = undefined;
    let pixelMap: image.PixelMap | undefined = undefined;
    try {
      const bytes = await context.resourceManager.getMediaContent(spec.preview.id);
      source = image.createImageSource(bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength));
      pixelMap = await source.createPixelMap();
      await context.setMissionWindowIcon(pixelMap);
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'setMissionWindowIcon skipped: %{public}d', errorCodeOf(error as Object));
    } finally {
      pixelMap?.release().catch((): void => {});
      source?.release().catch((): void => {});
    }
  }
}

export const appLauncherIcon: AppLauncherIconState = new AppLauncherIconState();
