import { AbilityConstant, Configuration, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppStorageV2, window } from '@kit.ArkUI';
import { AppearanceLifecycle } from '../pages/AppearanceLifecycle';
import { AppFaultLifecycle, startAppEventLog } from '../pages/AppEventLog';
import { ProfileInstallInbox } from '../pages/ProfileInstallInbox';
import { proxyAlertLink } from '../pages/ProxyAlertLink';
import { observeWindowInsets } from '../pages/WindowInsets';

const DOMAIN = 0x0A11;
const TAG = 'EntryAbility';

export default class EntryAbility extends UIAbility {
  private appearance: AppearanceLifecycle = new AppearanceLifecycle();
  private crashReporting?: AppFaultLifecycle;
  private activeStage?: window.WindowStage;
  private detachInsets?: () => void;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, TAG, 'onCreate');
    this.crashReporting = startAppEventLog(this.context, launchParam);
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
    this.crashReporting?.foreground();
  }

  onBackground(): void {
    this.crashReporting?.background();
  }

  onDestroy(): void {
    this.crashReporting?.background();
    this.appearance.destroy();
  }

  onWindowStageDestroy(): void {
    this.activeStage = undefined;
    this.detachInsets?.();
    this.detachInsets = undefined;
    this.appearance.detach();
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    this.activeStage = windowStage;
    // 沉浸式与避让区在首帧前同步取好，自由多窗下自动关闭全屏布局并随模式切换更新。
    const win = windowStage.getMainWindowSync();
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
