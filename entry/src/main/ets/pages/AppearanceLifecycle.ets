import { common, Configuration, ConfigurationConstant, systemConfiguration } from '@kit.AbilityKit';
import { accessibility } from '@kit.AccessibilityKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppearanceColorStyle } from '../components/AppearancePalette';
import { appAppearance } from '../components/AppearanceState';
import { appLauncherIcon } from '../components/AppLauncherIcon';

export class AppearanceLifecycle {
  private loading?: Promise<void>;
  private win?: window.Window;
  private barDark?: boolean;
  private appContext?: common.ApplicationContext;
  private readonly transitionColors = (apply: () => void): void => {
    const win = this.win;
    if (win === undefined || !win.isWindowShowing() || accessibility.isAnimationReduceEnabledSync()) {
      apply();
      this.updateBars();
      return;
    }
    win.getUIContext().animateTo({ duration: 260, curve: Curve.EaseInOut }, apply);
    this.updateBars(true);
  };
  private readonly systemListener: systemConfiguration.UpdatedCallback = {
    onColorModeUpdated: (colorMode: ConfigurationConstant.ColorMode): void => {
      appAppearance.updateSystemColorMode(colorMode);
      // 强制深/浅色模式下系统切换睡眠或深色模式可能改写状态栏前景色，需重新校准。
      if (appAppearance.config.mode !== 'system') {
        this.updateBars(false, true);
      }
    },
    onFontSizeScaleUpdated: (scale: number): void => appAppearance.updateSystemFontScale(scale)
  };

  load(context: common.UIAbilityContext): void {
    appAppearance.onThemeChanged = (seed: number, dark: boolean, pureBlack: boolean,
      style: AppearanceColorStyle): void => {
      appLauncherIcon.syncWithTheme({ seed: seed, dark: dark, pureBlack: pureBlack, style: style }).catch((): void => {});
    };
    this.loading = appAppearance.load(context).then((): void => {
      appLauncherIcon.syncWithTheme({
        seed: appAppearance.seed,
        dark: appAppearance.isDark,
        pureBlack: appAppearance.isDark && appAppearance.config.pureBlack,
        style: appAppearance.config.style
      }).catch((): void => {});
    });
    appLauncherIcon.attach(context);
    try {
      const appContext = context.getApplicationContext();
      appContext.onSystemConfigurationUpdated(this.systemListener);
      this.appContext = appContext;
    } catch (e) {
      hilog.warn(0x0A11, 'Appearance', 'Cannot observe system font scale: %{public}s', (e as Error).message);
    }
  }

  async ready(): Promise<void> { await this.loading; }

  attach(win: window.Window): void {
    this.win = win;
    appAppearance.colorModeTransition = this.transitionColors;
    this.updateBars();
  }

  detach(): void {
    if (appAppearance.colorModeTransition === this.transitionColors) { appAppearance.colorModeTransition = undefined; }
    this.win = undefined;
    this.barDark = undefined;
  }

  destroy(): void {
    appAppearance.onThemeChanged = undefined;
    appLauncherIcon.detach();
    this.appContext?.offSystemConfigurationUpdated(this.systemListener);
    this.appContext = undefined;
  }

  configurationChanged(config: Configuration, forceBars: boolean = false): void {
    const previousBarDark = this.barDark;
    appAppearance.updateSystem(config);
    // 若 transitionColors 已带动画更新过状态栏则不重复覆盖，否则在颜色变更或回前台时重新校准。
    if (this.barDark === previousBarDark) {
      this.updateBars(false, forceBars || config.colorMode !== undefined);
    }
  }

  private updateBars(animate: boolean = false, force: boolean = false): void {
    const win = this.win;
    if (win === undefined || (!force && appAppearance.isDark === this.barDark)) { return; }
    this.barDark = appAppearance.isDark;
    const ink = this.barDark ? '#FFFFFF' : '#000000';
    win.setWindowSystemBarProperties({ statusBarContentColor: ink, navigationBarContentColor: ink,
      enableStatusBarAnimation: animate, enableNavigationBarAnimation: animate }).catch((e: Error) => {
      hilog.warn(0x0A11, 'Appearance', 'Cannot set system bar contrast: %{public}s', e.message);
    });
  }
}
