import { AbilityConstant, Configuration, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppStorageV2, window } from '@kit.ArkUI';
import { AppearanceLifecycle } from '../pages/AppearanceLifecycle';
import { startAppEventLog } from '../pages/AppEventLog';
import { ProfileInstallInbox } from '../pages/ProfileInstallInbox';
import { proxyAlertLink } from '../pages/ProxyAlertLink';
import { observeWindowInsets } from '../pages/WindowInsets';
import { observeWindowOrientation } from '../pages/WindowOrientation';

const DOMAIN = 0x0A11;
const TAG = 'EntryAbility';

export default class EntryAbility extends UIAbility {
  private appearance: AppearanceLifecycle = new AppearanceLifecycle();
  private activeStage?: window.WindowStage;
  private detachInsets?: () => void;
  private detachOrientation?: () => void;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, TAG, 'onCreate');
    startAppEventLog(this.context, launchParam);
    this.appearance.load(this.context);
    this.acceptWant(want);
  }

  onNewWant(want: Want): void { this.acceptWant(want); }

  private acceptWant(want: Want): void {
    proxyAlertLink.accept(want.action);
    if (want.action !== 'ohos.want.action.viewData' || want.uri === undefined) { return; }
    AppStorageV2.connect(ProfileInstallInbox, () => new ProfileInstallInbox())?.offer(want.uri);
  }

  onConfigurationUpdate(config: Configuration): void {
    this.appearance.configurationChanged(config);
  }

  onForeground(): void {
    this.appearance.configurationChanged(this.context.config, true);
  }

  onDestroy(): void {
    this.appearance.destroy();
  }

  onWindowStageDestroy(): void {
    this.activeStage = undefined;
    this.detachInsets?.();
    this.detachInsets = undefined;
    this.detachOrientation?.();
    this.detachOrientation = undefined;
    this.appearance.detach();
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    this.activeStage = windowStage;
    // 沉浸式与避让区在首帧前同步取好，自由多窗下自动关闭全屏布局并随模式切换更新。
    const win = windowStage.getMainWindowSync();
    this.detachOrientation?.();
    try {
      this.detachOrientation = observeWindowOrientation(win);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'orientation unavailable: %{public}s', JSON.stringify(e));
    }
    this.detachInsets?.();
    try {
      this.detachInsets = observeWindowInsets(win);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'avoid area unavailable: %{public}s', JSON.stringify(e));
    }
    this.appearance.ready().then((): void => {
      if (this.activeStage !== windowStage) { return; }
      this.appearance.attach(win);
      windowStage.loadContent('pages/Index', (err) => {
        if (err.code) {
          hilog.error(DOMAIN, TAG, 'loadContent failed: %{public}s', JSON.stringify(err));
        }
      });
    });
  }
}
