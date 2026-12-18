import { common, Configuration, ConfigurationConstant } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { CustomTheme, uiAppearance, uiMaterial } from '@kit.ArkUI';
import { resourceManager } from '@kit.LocalizationKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppearanceColorStyle, AppearancePalette, appearancePalette, DEFAULT_APPEARANCE_SEED } from './AppearancePalette';

export type AppearanceMode = 'system' | 'light' | 'dark';
export type AppearanceMotion = 'slide' | 'fade';
export type AppearanceGlass = 'none' | 'standard' | 'ultra';

export const APPEARANCE_SWATCHES: number[] = [
  DEFAULT_APPEARANCE_SEED, 0xFFCB30E0, 0xFFFF2D55, 0xFFFF383C, 0xFFFF8D28, 0xFFFFCC00, 0xFF34C759, 0xFF8E8E93
];
export const TEXT_SCALE_MIN = 0.8;
export const TEXT_SCALE_MAX = 1.4;
export const TEXT_SCALE_STEP = 0.05;

export class AppearanceSettings {
  mode: AppearanceMode = 'system';
  pureBlack: boolean = false;
  seed: number = DEFAULT_APPEARANCE_SEED;
  swatches: number[];
  style: AppearanceColorStyle = 'vivid';
  floating: boolean = true;
  // 悬浮页签栏旁的连接按钮（迷你栏）。默认关闭，关闭后只在首页眼罩上连接和断开。
  runButton: boolean = false;
  motion: AppearanceMotion = 'slide';
  glass: AppearanceGlass = 'standard';
  font: string = '';
  // 图标集：line 细线 / solid 圆润实心 / glass 通透玻璃 / bold 粗线圆润 / flow 流光描边 / sticker 手绘贴纸。
  iconSet: string = 'bold';
  customScale: boolean = false;
  scale: number = 1;

  constructor(swatches: number[] = APPEARANCE_SWATCHES.slice()) {
    this.swatches = swatches;
  }

  clone(): AppearanceSettings {
    const copy = new AppearanceSettings(this.swatches.slice());
    copy.mode = this.mode;
    copy.pureBlack = this.pureBlack;
    copy.seed = this.seed;
    copy.style = this.style;
    copy.floating = this.floating;
    copy.runButton = this.runButton;
    copy.motion = this.motion;
    copy.glass = this.glass;
    copy.font = this.font;
    copy.iconSet = this.iconSet;
    copy.customScale = this.customScale;
    copy.scale = this.scale;
    return copy;
  }
}

function validSeed(value: number): boolean {
  return Number.isInteger(value) && value >= 0xFF000000 && value <= 0xFFFFFFFF;
}

function decodeAppearance(text: string): AppearanceSettings {
  const raw = JSON.parse(text) as Record<string, Object>;
  if (raw === null || typeof raw !== 'object' || Array.isArray(raw)) {
    throw new Error('invalid appearance settings');
  }
  const config = new AppearanceSettings();
  const mode = raw['mode'];
  if (mode === 'light' || mode === 'dark') { config.mode = mode as AppearanceMode; }
  const style = raw['style'];
  if (style === 'soft' || style === 'monochrome' || style === 'tinted') { config.style = style as AppearanceColorStyle; }
  if (Array.isArray(raw['swatches'])) {
    const entries = raw['swatches'] as number[];
    config.swatches = Array.from(new Set<number>(entries.filter((color: number) => validSeed(color))));
  }
  const seed = raw['seed'];
  if (typeof seed === 'number') {
    config.seed = seed === 0 || validSeed(seed) ? seed : 0;
  }
  config.pureBlack = raw['pureBlack'] === true;
  config.floating = raw['floating'] !== false;
  config.runButton = raw['runButton'] === true;
  config.motion = raw['motion'] === 'fade' ? 'fade' : 'slide';
  const glass = raw['glass'];
  if (glass === 'none' || glass === 'ultra') { config.glass = glass as AppearanceGlass; }
  if (typeof raw['font'] === 'string') { config.font = raw['font'] as string; }
  const iconSet = raw['iconSet'];
  if (iconSet === 'line' || iconSet === 'solid' || iconSet === 'glass' || iconSet === 'flow' || iconSet === 'sticker') { config.iconSet = iconSet as string; }
  config.customScale = raw['customScale'] === true;
  const scale = raw['scale'];
  if (typeof scale === 'number' && Number.isFinite(scale) && scale >= TEXT_SCALE_MIN && scale <= TEXT_SCALE_MAX) {
    config.scale = scale;
  }
  return config;
}

const PREF_KEY = 'appearance';
const DOMAIN = 0x0A11;
const TAG = 'Appearance';
const DARK = ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
const LIGHT = ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT;
const SYSTEM = ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET;
const STANDARD_HEADER = new uiMaterial.ImmersiveMaterial({
  style: uiMaterial.ImmersiveStyle.THIN, interactive: true, lightEffect: {}
});
const ULTRA_HEADER = new uiMaterial.ImmersiveMaterial({
  style: uiMaterial.ImmersiveStyle.ULTRA_THIN, interactive: true, lightEffect: {}
});
const STANDARD_SHEET = new uiMaterial.ImmersiveMaterial({ style: uiMaterial.ImmersiveStyle.THICK });
const ULTRA_SHEET = new uiMaterial.ImmersiveMaterial({ style: uiMaterial.ImmersiveStyle.THIN });
const STANDARD_REGULAR = new uiMaterial.ImmersiveMaterial({ style: uiMaterial.ImmersiveStyle.REGULAR });

function explicitColorModeDark(colorMode: ConfigurationConstant.ColorMode | undefined): boolean | undefined {
  if (colorMode === DARK) { return true; }
  if (colorMode === LIGHT) { return false; }
  return undefined;
}

function systemDarkMode(fallback: boolean): boolean {
  try {
    return uiAppearance.getDarkMode() === uiAppearance.DarkMode.ALWAYS_DARK;
  } catch (_) {
    return fallback;
  }
}

function resolvesDark(mode: AppearanceMode, systemDark: boolean): boolean {
  return mode === 'system' ? systemDark : mode === 'dark';
}

@ObservedV2
export class AppearanceState {
  @Trace config: AppearanceSettings = new AppearanceSettings();
  @Trace palette: AppearancePalette = appearancePalette(DEFAULT_APPEARANCE_SEED, false, false, 'vivid');
  @Trace dark: boolean = false;
  @Trace fontFamily: string = '';
  @Trace floating: boolean = true;
  @Trace runButton: boolean = false;
  @Trace motion: AppearanceMotion = 'slide';
  @Trace glass: AppearanceGlass = 'standard';
  @Trace systemSeed: number = DEFAULT_APPEARANCE_SEED;
  @Trace systemScale: number = 1;
  // 有效深浅色或系统语言在系统配置生效后变化时自增。ComponentContent / BuilderNode 自建的节点收不到系统配置变化，
  // 持有方监听它调用 updateConfiguration()，否则 sys.color、字符串等随配置变化的资源停在旧值。
  @Trace configEpoch: number = 0;
  colorModeTransition?: (apply: () => void) => void;
  onThemeChanged?: (seed: number, dark: boolean, pureBlack: boolean, style: AppearanceColorStyle) => void;
  private updates: Promise<void> = Promise.resolve();
  private prefs?: preferences.Preferences;
  private context?: common.UIAbilityContext;
  private lastSeed: number = DEFAULT_APPEARANCE_SEED;
  private lastDark: boolean = false;
  private lastPure: boolean = false;
  private lastStyle: AppearanceColorStyle = 'vivid';
  private overridesFontScale: boolean = false;
  // 强制深/浅色期间若已收到系统原始颜色回调，切回跟随系统时直接复用，避免读到滞后的 uiAppearance.getDarkMode()。
  private systemColorTrackedWhileForced: boolean = false;
  private configuredDark: boolean = false;
  private configuredLanguage: string = '';

  private enqueue(operation: () => Promise<void>): Promise<void> {
    const result = this.updates.then(operation);
    this.updates = result.catch((): void => {});
    return result;
  }

  load(context: common.UIAbilityContext): Promise<void> {
    return this.enqueue(() => this.read(context));
  }

  private async read(context: common.UIAbilityContext): Promise<void> {
    this.context = context;
    this.overridesFontScale = false;
    this.systemScale = context.config.fontSizeScale || 1;
    this.configuredLanguage = context.config.language ?? '';
    try {
      this.systemScale = uiAppearance.getFontScale();
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'System font scale unavailable: %{public}s', (e as Error).message);
    }
    const initialDark = explicitColorModeDark(context.config.colorMode);
    this.applySystemColors(initialDark ?? systemDarkMode(this.dark));
    try {
      this.prefs = await preferences.getPreferences(context, { name: 'appearance' });
      const raw = await this.prefs.get(PREF_KEY, '');
      if (typeof raw === 'string' && raw !== '') {
        this.apply(decodeAppearance(raw));
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'Could not load appearance: %{public}s', (e as Error).message);
    }
  }

  updateSystem(config: Configuration): void {
    // 跟随系统时以 Ability 实际生效的 config.colorMode 为唯一真源，避免睡眠模式等切换瞬间
    // uiAppearance.getDarkMode() 返回旧值导致 palette 与 sys.color / dark 资源反色；
    // 手动强制深/浅色时 config.colorMode 是应用覆盖值，保留由 onColorModeUpdated 维护的系统值。
    let systemDark = this.dark;
    if (this.config.mode === 'system') {
      const reported = explicitColorModeDark(config.colorMode);
      if (reported !== undefined) { systemDark = reported; }
    }
    this.applySystemColors(systemDark);
    // onConfigurationUpdate 到达时资源已按新配置解析，此时再通知自建节点刷新。
    const language = config.language ?? this.configuredLanguage;
    if (this.isDark !== this.configuredDark || language !== this.configuredLanguage) {
      this.configuredDark = this.isDark;
      this.configuredLanguage = language;
      this.configEpoch++;
    }
  }

  updateSystemColorMode(colorMode: ConfigurationConstant.ColorMode): void {
    const systemDark = explicitColorModeDark(colorMode);
    if (systemDark === undefined || this.config.mode === 'system') { return; }
    // 应用覆盖深浅色后，onConfigurationUpdate 不再反映系统值，由系统配置监听静默跟踪。
    this.systemColorTrackedWhileForced = true;
    this.dark = systemDark;
  }

  private applySystemColors(systemDark: boolean): void {
    try {
      const color = resourceManager.getSysResourceManager().getColorByNameSync('ohos_id_color_emphasize');
      this.systemSeed = (color | 0xFF000000) >>> 0;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'System accent unavailable: %{public}s', (e as Error).message);
    }
    this.apply(this.config, systemDark);
  }

  updateSystemFontScale(scale: number): void {
    if (!Number.isFinite(scale) || scale <= 0 || scale === this.systemScale) { return; }
    this.systemScale = scale;
    // 应用覆盖过字号后，框架不再自动跟随系统；系统配置监听仍提供原始值。
    if (this.overridesFontScale && !this.config.customScale) {
      this.context?.getApplicationContext().setFontSizeScale(scale);
    }
  }

  save(update: (config: AppearanceSettings) => void): Promise<void> {
    return this.enqueue(() => this.persist(update));
  }

  private async persist(update: (config: AppearanceSettings) => void): Promise<void> {
    const context = this.context;
    if (context === undefined) { throw new Error('appearance context unavailable'); }
    const next = this.config.clone();
    update(next);
    const previous = JSON.stringify(this.config);
    const encoded = JSON.stringify(next);
    if (encoded === previous) { return; }
    const prefs = this.prefs ?? await preferences.getPreferences(context, { name: 'appearance' });
    this.prefs = prefs;
    await prefs.put(PREF_KEY, encoded);
    try {
      await prefs.flush();
    } catch (e) {
      await prefs.put(PREF_KEY, previous);
      throw e as Error;
    }
    this.apply(next);
  }

  get seed(): number { return this.config.seed || this.systemSeed; }

  get componentTheme(): CustomTheme {
    const palette = this.palette;
    return { colors: {
      brand: palette.brand, fontOnPrimary: palette.onBrand, compBackgroundEmphasize: palette.brand,
      interactiveActive: palette.brand, iconEmphasize: palette.brand, fontEmphasize: palette.brand,
      // 原生菜单的正文和辅助文字跟随系统深浅色。
      fontPrimary: $r('sys.color.font_primary'), fontSecondary: $r('sys.color.font_secondary')
    } };
  }

  get isDark(): boolean {
    return resolvesDark(this.config.mode, this.dark);
  }

  headerMaterial(): uiMaterial.Material {
    if (this.glass === 'none') { return uiMaterial.Material.empty; }
    return this.glass === 'ultra' ? ULTRA_HEADER : STANDARD_HEADER;
  }

  sheetMaterial(): uiMaterial.Material {
    if (this.glass === 'none') { return uiMaterial.Material.empty; }
    return this.glass === 'ultra' ? ULTRA_SHEET : STANDARD_SHEET;
  }

  regularMaterial(): uiMaterial.Material {
    if (this.glass === 'none') { return uiMaterial.Material.empty; }
    return this.glass === 'ultra' ? ULTRA_SHEET : STANDARD_REGULAR;
  }

  private apply(next: AppearanceSettings, systemDark: boolean = this.dark): void {
    const followsSystem = next.mode === 'system' && this.config.mode !== 'system';
    const currentSystemDark = followsSystem && !this.systemColorTrackedWhileForced ?
      systemDarkMode(systemDark) : systemDark;
    if (this.colorModeTransition !== undefined && this.isDark !== resolvesDark(next.mode, currentSystemDark)) {
      this.colorModeTransition((): void => this.applySettings(next, currentSystemDark));
    } else {
      this.applySettings(next, currentSystemDark);
    }
  }

  private applySettings(next: AppearanceSettings, systemDark: boolean): void {
    const previous = this.config;
    this.dark = systemDark;
    this.config = next;
    this.fontFamily = next.font;
    this.floating = next.floating;
    this.runButton = next.runButton;
    this.motion = next.motion;
    this.glass = next.glass;
    if (previous.mode !== next.mode) {
      this.systemColorTrackedWhileForced = false;
      this.context?.setColorMode(next.mode === 'system' ? SYSTEM : next.mode === 'dark' ? DARK : LIGHT);
    }
    if (previous.customScale !== next.customScale || (next.customScale && previous.scale !== next.scale)) {
      this.overridesFontScale = true;
      this.context?.getApplicationContext().setFontSizeScale(next.customScale ? next.scale : this.systemScale);
    }
    this.updatePalette();
  }

  private updatePalette(): void {
    const config = this.config;
    const seed = this.seed;
    const dark = this.isDark;
    const pure = dark && config.pureBlack;
    if (seed === this.lastSeed && dark === this.lastDark && pure === this.lastPure && config.style === this.lastStyle) {
      return;
    }
    this.lastSeed = seed;
    this.lastDark = dark;
    this.lastPure = pure;
    this.lastStyle = config.style;
    this.palette = appearancePalette(seed, dark, pure, config.style);
    this.onThemeChanged?.(seed, dark, pure, config.style);
  }
}

export const appAppearance: AppearanceState = new AppearanceState();
