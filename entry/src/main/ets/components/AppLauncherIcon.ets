import { bundleManager, common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { DrawableDescriptor } from '@kit.ArkUI';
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

export type AppLauncherIconSwitchResult = 'ok' | 'noop' | 'unsupported' | 'theme_conflict' | 'failed';
export type AppIconBgGroup = 'classic' | 'mist' | 'night';

export interface AppLauncherIconSpec {
  /** 样式标识：default 表示仓库默认主图标样式，其余与 AppScope/app.json5 前缀对应。 */
  id: string;
  label: Resource;
  description: Resource;
  /** 256×256 原配合成圆角图（含毛毡/剪纸/珐琅的专属纹理背景）。 */
  preview: Resource;
  /** 256×256 透明前景图，用于在应用内与 24 色板底色实时双层合成。 */
  foreground: Resource;
  /** 原配状态下的柔和氛围光晕色（#RRGGBB）。 */
  glowHex: string;
  /** 原配状态下的柔和投影底色（#AARRGGBB）。 */
  shadowArgb: string;
}

export interface AppIconBgSpec {
  /** 背景色标识，对应 AppScope/resources/base/media/bg_<id>.png。 */
  id: string;
  group: AppIconBgGroup;
  hex: string;
  label: Resource;
}

export interface AppIconBgGroupOption {
  id: AppIconBgGroup;
  label: Resource;
}

export interface AppIconSelection {
  styleId: string;
  /** 空串表示使用样式自身的原配背景。 */
  bgId: string;
}

export const APP_LAUNCHER_ICONS: AppLauncherIconSpec[] = [
  {
    id: 'default',
    label: $r('app.string.theme_app_icon_default'),
    description: $r('app.string.theme_app_icon_default_desc'),
    preview: $r('app.media.startIcon'),
    foreground: $r('app.media.icon_fg_preview_default'),
    glowHex: '#1A6BFF',
    shadowArgb: '#3D0A4ED6'
  },
  {
    id: 'felt',
    label: $r('app.string.theme_app_icon_felt'),
    description: $r('app.string.theme_app_icon_felt_desc'),
    preview: $r('app.media.icon_preview_felt'),
    foreground: $r('app.media.icon_fg_preview_felt'),
    glowHex: '#008C8E',
    shadowArgb: '#3D006669'
  },
  {
    id: 'paper',
    label: $r('app.string.theme_app_icon_paper'),
    description: $r('app.string.theme_app_icon_paper_desc'),
    preview: $r('app.media.icon_preview_paper'),
    foreground: $r('app.media.icon_fg_preview_paper'),
    glowHex: '#2536A3',
    shadowArgb: '#4018247A'
  },
  {
    id: 'enamel',
    label: $r('app.string.theme_app_icon_enamel'),
    description: $r('app.string.theme_app_icon_enamel_desc'),
    preview: $r('app.media.icon_preview_enamel'),
    foreground: $r('app.media.icon_fg_preview_enamel'),
    glowHex: '#C99B3B',
    shadowArgb: '#45052B42'
  },
  {
    id: 'flat',
    label: $r('app.string.theme_app_icon_flat'),
    description: $r('app.string.theme_app_icon_flat_desc'),
    preview: $r('app.media.icon_preview_flat'),
    foreground: $r('app.media.icon_fg_preview_flat'),
    glowHex: '#0F62FF',
    shadowArgb: '#3D0844C7'
  },
  {
    id: 'pixel',
    label: $r('app.string.theme_app_icon_pixel'),
    description: $r('app.string.theme_app_icon_pixel_desc'),
    preview: $r('app.media.icon_preview_pixel'),
    foreground: $r('app.media.icon_fg_preview_pixel'),
    glowHex: '#3B369E',
    shadowArgb: '#4514125C'
  },
  {
    id: 'goofy',
    label: $r('app.string.theme_app_icon_goofy'),
    description: $r('app.string.theme_app_icon_goofy_desc'),
    preview: $r('app.media.icon_preview_goofy'),
    foreground: $r('app.media.icon_fg_preview_goofy'),
    glowHex: '#2474FF',
    shadowArgb: '#3D0A4ED6'
  }
];

export const APP_ICON_BG_GROUPS: AppIconBgGroupOption[] = [
  { id: 'classic', label: $r('app.string.theme_app_icon_group_classic') },
  { id: 'mist', label: $r('app.string.theme_app_icon_group_mist') },
  { id: 'night', label: $r('app.string.theme_app_icon_group_night') }
];

export const APP_ICON_BACKGROUNDS: AppIconBgSpec[] = [
  { id: 'classic_01', group: 'classic', hex: '#0A59F7', label: $r('app.string.theme_app_icon_bg_classic_01') },
  { id: 'classic_02', group: 'classic', hex: '#009B99', label: $r('app.string.theme_app_icon_bg_classic_02') },
  { id: 'classic_03', group: 'classic', hex: '#129469', label: $r('app.string.theme_app_icon_bg_classic_03') },
  { id: 'classic_04', group: 'classic', hex: '#7254DB', label: $r('app.string.theme_app_icon_bg_classic_04') },
  { id: 'classic_05', group: 'classic', hex: '#DB497C', label: $r('app.string.theme_app_icon_bg_classic_05') },
  { id: 'classic_06', group: 'classic', hex: '#EB5546', label: $r('app.string.theme_app_icon_bg_classic_06') },
  { id: 'classic_07', group: 'classic', hex: '#F5AE29', label: $r('app.string.theme_app_icon_bg_classic_07') },
  { id: 'classic_08', group: 'classic', hex: '#242936', label: $r('app.string.theme_app_icon_bg_classic_08') },
  { id: 'mist_01', group: 'mist', hex: '#78ACEB', label: $r('app.string.theme_app_icon_bg_mist_01') },
  { id: 'mist_02', group: 'mist', hex: '#70C9C2', label: $r('app.string.theme_app_icon_bg_mist_02') },
  { id: 'mist_03', group: 'mist', hex: '#91B28D', label: $r('app.string.theme_app_icon_bg_mist_03') },
  { id: 'mist_04', group: 'mist', hex: '#A697DE', label: $r('app.string.theme_app_icon_bg_mist_04') },
  { id: 'mist_05', group: 'mist', hex: '#E993B1', label: $r('app.string.theme_app_icon_bg_mist_05') },
  { id: 'mist_06', group: 'mist', hex: '#F39B78', label: $r('app.string.theme_app_icon_bg_mist_06') },
  { id: 'mist_07', group: 'mist', hex: '#EFCA72', label: $r('app.string.theme_app_icon_bg_mist_07') },
  { id: 'mist_08', group: 'mist', hex: '#889BB5', label: $r('app.string.theme_app_icon_bg_mist_08') },
  { id: 'night_01', group: 'night', hex: '#12346C', label: $r('app.string.theme_app_icon_bg_night_01') },
  { id: 'night_02', group: 'night', hex: '#064759', label: $r('app.string.theme_app_icon_bg_night_02') },
  { id: 'night_03', group: 'night', hex: '#114B40', label: $r('app.string.theme_app_icon_bg_night_03') },
  { id: 'night_04', group: 'night', hex: '#42296C', label: $r('app.string.theme_app_icon_bg_night_04') },
  { id: 'night_05', group: 'night', hex: '#682F57', label: $r('app.string.theme_app_icon_bg_night_05') },
  { id: 'night_06', group: 'night', hex: '#842F40', label: $r('app.string.theme_app_icon_bg_night_06') },
  { id: 'night_07', group: 'night', hex: '#71432F', label: $r('app.string.theme_app_icon_bg_night_07') },
  { id: 'night_08', group: 'night', hex: '#10131C', label: $r('app.string.theme_app_icon_bg_night_08') }
];

export function appIconBackgroundsInGroup(group: AppIconBgGroup): AppIconBgSpec[] {
  return APP_ICON_BACKGROUNDS.filter((item: AppIconBgSpec): boolean => item.group === group);
}

export function appLauncherIconSpec(styleId: string): AppLauncherIconSpec {
  const found = APP_LAUNCHER_ICONS.find((item: AppLauncherIconSpec): boolean => item.id === styleId);
  return found ?? APP_LAUNCHER_ICONS[0];
}

export function appIconBgSpec(bgId: string): AppIconBgSpec | undefined {
  if (bgId === '') {
    return undefined;
  }
  return APP_ICON_BACKGROUNDS.find((item: AppIconBgSpec): boolean => item.id === bgId);
}

export function composeAlternateIconName(styleId: string, bgId: string): string {
  const validStyle = appLauncherIconSpec(styleId).id;
  if (bgId === '') {
    return validStyle === 'default' ? '' : validStyle;
  }
  const bg = appIconBgSpec(bgId);
  if (bg === undefined) {
    return validStyle === 'default' ? '' : validStyle;
  }
  return `${validStyle}_${bg.id}`;
}

export function parseAlternateIconName(alternateName: string): AppIconSelection {
  if (alternateName === '') {
    return { styleId: 'default', bgId: '' };
  }
  const direct = APP_LAUNCHER_ICONS.find((item: AppLauncherIconSpec): boolean =>
    item.id !== 'default' && item.id === alternateName);
  if (direct !== undefined) {
    return { styleId: direct.id, bgId: '' };
  }
  const sep = alternateName.indexOf('_');
  if (sep > 0) {
    const stylePart = alternateName.slice(0, sep);
    const bgPart = alternateName.slice(sep + 1);
    const matchedStyle = APP_LAUNCHER_ICONS.find((item: AppLauncherIconSpec): boolean => item.id === stylePart);
    const matchedBg = appIconBgSpec(bgPart);
    if (matchedStyle !== undefined && matchedBg !== undefined) {
      return { styleId: matchedStyle.id, bgId: matchedBg.id };
    }
  }
  return { styleId: 'default', bgId: '' };
}

export function isKnownAlternateIconName(alternateName: string): boolean {
  if (alternateName === '') {
    return true;
  }
  const parsed = parseAlternateIconName(alternateName);
  return composeAlternateIconName(parsed.styleId, parsed.bgId) === alternateName;
}

export function appIconGlowHex(styleId: string, bgId: string): string {
  const bg = appIconBgSpec(bgId);
  return bg !== undefined ? bg.hex : appLauncherIconSpec(styleId).glowHex;
}

export function appIconShadowArgb(styleId: string, bgId: string): string {
  const bg = appIconBgSpec(bgId);
  if (bg !== undefined) {
    return `#40${bg.hex.slice(1)}`;
  }
  return appLauncherIconSpec(styleId).shadowArgb;
}

function errorCodeOf(error: Object): number {
  const err = error as BusinessError;
  return typeof err.code === 'number' ? err.code : -1;
}

@ObservedV2
export class AppLauncherIconState {
  /** 当前生效的 alternateIconName（空串表示仓库默认主图标）。 */
  @Trace currentId: string = '';
  @Trace switching: boolean = false;
  @Trace supported: boolean = true;
  private context?: common.UIAbilityContext;
  private prefs?: preferences.Preferences;
  private refreshing?: Promise<void>;
  private iconIds: Map<string, number> = new Map<string, number>();
  private inFlight?: Promise<AppLauncherIconSwitchResult>;
  private queuedTarget?: string;
  private queuedWaiters: Array<(result: AppLauncherIconSwitchResult) => void> = [];

  @Computed
  get selection(): AppIconSelection {
    return parseAlternateIconName(this.currentId);
  }

  @Computed
  get styleId(): string {
    return this.selection.styleId;
  }

  @Computed
  get bgId(): string {
    return this.selection.bgId;
  }

  @Computed
  get currentSpec(): AppLauncherIconSpec {
    return appLauncherIconSpec(this.styleId);
  }

  @Computed
  get currentBg(): AppIconBgSpec | undefined {
    return appIconBgSpec(this.bgId);
  }

  @Computed
  get currentBgHex(): string {
    return this.currentBg?.hex ?? '';
  }

  @Computed
  get currentPreview(): Resource {
    return this.currentSpec.preview;
  }

  @Computed
  get currentForeground(): Resource {
    return this.currentSpec.foreground;
  }

  @Computed
  get currentShadowArgb(): string {
    return appIconShadowArgb(this.styleId, this.bgId);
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
      if (typeof saved === 'string' && isKnownAlternateIconName(saved) && !this.switching) {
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
      const nextIds = new Map<string, number>();
      let activeId = '';
      for (const item of list) {
        nextIds.set(item.iconName, item.iconId);
        if (item.enabled && isKnownAlternateIconName(item.iconName)) {
          activeId = item.iconName;
        }
      }
      this.iconIds = nextIds;
      if (!this.switching) {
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

  /** 切换指定样式与背景色组合；连点时按最新意图合并排队，避免丢弃最后一次选择。 */
  selectCombination(styleId: string, bgId: string): Promise<AppLauncherIconSwitchResult> {
    return this.select(composeAlternateIconName(styleId, bgId));
  }

  select(targetId: string): Promise<AppLauncherIconSwitchResult> {
    if (!isKnownAlternateIconName(targetId)) {
      return Promise.resolve('failed');
    }
    if (!canIUse('SystemCapability.BundleManager.BundleFramework.Core')) {
      this.supported = false;
      return Promise.resolve('unsupported');
    }
    if (this.inFlight !== undefined) {
      this.queuedTarget = targetId;
      return new Promise<AppLauncherIconSwitchResult>((resolve: (r: AppLauncherIconSwitchResult) => void): void => {
        this.queuedWaiters.push(resolve);
      });
    }
    if (targetId === this.currentId) {
      return Promise.resolve('noop');
    }
    const run = this.applyLoop(targetId);
    this.inFlight = run;
    return run;
  }

  private async applyLoop(initialTarget: string): Promise<AppLauncherIconSwitchResult> {
    this.switching = true;
    let firstResult: AppLauncherIconSwitchResult = 'noop';
    let target: string | undefined = initialTarget;
    let firstPass = true;
    try {
      while (target !== undefined) {
        const currentTarget = target;
        const waiters = firstPass ? [] : this.queuedWaiters.splice(0, this.queuedWaiters.length);
        const result = currentTarget === this.currentId ? 'noop' : await this.applyOnce(currentTarget);
        if (firstPass) {
          firstResult = result;
          firstPass = false;
        } else {
          for (const resolve of waiters) {
            resolve(result);
          }
        }
        if (this.queuedTarget !== undefined) {
          target = this.queuedTarget;
          this.queuedTarget = undefined;
        } else {
          target = undefined;
        }
      }
      return firstResult;
    } finally {
      this.switching = false;
      this.inFlight = undefined;
      if (this.queuedWaiters.length > 0) {
        const remaining = this.queuedWaiters.splice(0, this.queuedWaiters.length);
        for (const resolve of remaining) {
          resolve(firstResult);
        }
      }
    }
  }

  private async applyOnce(targetId: string): Promise<AppLauncherIconSwitchResult> {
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

  // PC / 2in1 同步窗口与任务栏图标，直接取系统分层资源描述符避免为全部色板组合另存位图。
  private async syncPcWindowIcon(alternateName: string): Promise<void> {
    if (deviceInfo.deviceType !== '2in1') {
      return;
    }
    const context = this.context;
    if (context === undefined) {
      return;
    }
    let pixelMap: image.PixelMap | undefined = undefined;
    try {
      let descriptor: DrawableDescriptor | undefined = undefined;
      if (alternateName !== '') {
        const resId = this.iconIds.get(alternateName);
        if (resId !== undefined) {
          descriptor = context.resourceManager.getDrawableDescriptor(resId);
        }
      } else {
        descriptor = context.resourceManager.getDrawableDescriptor($r('app.media.startIcon').id);
      }
      if (descriptor === undefined) {
        return;
      }
      pixelMap = descriptor.getPixelMap();
      await context.setMissionWindowIcon(pixelMap);
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'setMissionWindowIcon skipped: %{public}d', errorCodeOf(error as Object));
    } finally {
      pixelMap?.release().catch((): void => {});
    }
  }
}

export const appLauncherIcon: AppLauncherIconState = new AppLauncherIconState();
