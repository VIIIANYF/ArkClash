import { BusinessError, commonEventManager, power } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

export interface SpeedRequest {
  bootId: string;
  startedAt: number;
  enabled: boolean;
}

export function formatBytes(bytes: number): string {
  if (bytes < 1024) {
    return `${Math.max(0, Math.round(bytes))} B`;
  }
  const units = ['KB', 'MB', 'GB', 'TB'];
  let value = bytes / 1024;
  let unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    ++unit;
  }
  return `${value.toFixed(value < 10 ? 1 : 0)} ${units[unit]}`;
}

export class SpeedScreen {
  private subscriber?: commonEventManager.CommonEventSubscriber;

  start(onChange: (active: boolean) => void): void {
    if (this.subscriber !== undefined) { return; }
    try {
      const subscriber = commonEventManager.createSubscriberSync({ events: [
        commonEventManager.Support.COMMON_EVENT_SCREEN_ON, commonEventManager.Support.COMMON_EVENT_SCREEN_OFF
      ] });
      this.subscriber = subscriber;
      commonEventManager.subscribe(subscriber, (err: BusinessError, event: commonEventManager.CommonEventData): void => {
        if (this.subscriber !== subscriber) { return; }
        if (err?.code) {
          this.stop();
          onChange(false);
          return;
        }
        onChange(event.event === commonEventManager.Support.COMMON_EVENT_SCREEN_ON);
      });
      onChange(power.isActive());
    } catch (error) {
      this.stop();
      hilog.warn(0x0A11, 'SpeedScreen', 'screen subscription failed %{public}d', (error as BusinessError).code);
    }
  }

  stop(): void {
    const subscriber = this.subscriber;
    if (subscriber === undefined) { return; }
    this.subscriber = undefined;
    try {
      commonEventManager.unsubscribe(subscriber);
    } catch (error) {
      hilog.warn(0x0A11, 'SpeedScreen', 'screen unsubscribe failed %{public}d', (error as BusinessError).code);
    }
  }
}
