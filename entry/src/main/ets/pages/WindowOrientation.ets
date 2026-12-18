import { display, window } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0A11;
const TAG = 'WindowOrientation';

async function setRotation(win: window.Window, followSystem: boolean): Promise<void> {
  try {
    await win.setPreferredOrientation(followSystem ? window.Orientation.AUTO_ROTATION_UNSPECIFIED :
      window.Orientation.PORTRAIT);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'set orientation failed: %{public}s', JSON.stringify(e));
  }
}

export function observeWindowOrientation(win: window.Window): (() => void) | undefined {
  if (deviceInfo.deviceType === deviceInfo.DeviceTypes.TYPE_TABLET) {
    setRotation(win, true);
    return undefined;
  }
  if (deviceInfo.deviceType !== deviceInfo.DeviceTypes.TYPE_PHONE || !display.isFoldable()) {
    return undefined;
  }

  // 三折屏的双屏和三屏对应不同的折叠状态，不能只判断双折内屏的 FULL 显示模式。
  let following: boolean | undefined = undefined;
  const update = (status: display.FoldStatus): void => {
    if (status === display.FoldStatus.FOLD_STATUS_UNKNOWN) { return; }
    const expanded = status !== display.FoldStatus.FOLD_STATUS_FOLDED &&
      status !== display.FoldStatus.FOLD_STATUS_FOLDED_WITH_SECOND_HALF_FOLDED &&
      status !== display.FoldStatus.FOLD_STATUS_FOLDED_WITH_SECOND_EXPANDED;
    if (expanded === following) { return; }
    following = expanded;
    setRotation(win, expanded);
  };
  update(display.getFoldStatus());
  display.on('foldStatusChange', update);
  return (): void => {
    try {
      display.off('foldStatusChange', update);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'unsubscribe fold status failed: %{public}s', JSON.stringify(e));
    }
  };
}
