import { common, wantAgent } from '@kit.AbilityKit';
import { notificationManager } from '@kit.NotificationKit';
import { logEvent } from '../shared/EventLog';
import { PROXY_ALERT_ACTION } from '../shared/Runtime';

// 独立于后台保活的实况窗，恢复时只撤销这一条通知。
const ALERT_ID = 19001;
const ALERT_EXPIRY_MS = 15 * 60 * 1000;

export interface ProxyHealthSignal {
  bootId: string;
  sequence: number;
  unavailable: boolean;
}

export class ProxyHealthAlert {
  private sequence: number = 0;
  private work: Promise<void> = Promise.resolve();
  private posted: boolean = false;

  update(context: common.VpnExtensionContext, signal: ProxyHealthSignal): void {
    if (signal.sequence <= this.sequence) { return; }
    this.sequence = signal.sequence;
    // 系统通知异步完成，撤销要排在已发起的发布之后，不能阻塞 VPN 操作队列。
    this.work = this.work.then(async (): Promise<void> => {
      if (!signal.unavailable) {
        await this.cancel();
        return;
      }
      if (signal.sequence !== this.sequence || !await notificationManager.isNotificationEnabled()) { return; }
      const agent = await wantAgent.getWantAgent({
        wants: [{ bundleName: context.applicationInfo.name, abilityName: 'EntryAbility', action: PROXY_ALERT_ACTION }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: ALERT_ID,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      });
      if (signal.sequence !== this.sequence) { return; }
      await notificationManager.publish({
        id: ALERT_ID,
        notificationSlotType: notificationManager.SlotType.SERVICE_INFORMATION,
        wantAgent: agent,
        tapDismissed: true,
        isAlertOnce: true,
        autoDeletedTime: Date.now() + ALERT_EXPIRY_MS,
        content: {
          notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
          normal: {
            title: context.resourceManager.getStringByNameSync('proxy_alert_title'),
            text: context.resourceManager.getStringByNameSync('proxy_alert_text')
          }
        }
      });
      this.posted = true;
    }).catch((): void => { logEvent('warning', 'proxy_alert_publish_failed'); });
  }

  stop(): void {
    ++this.sequence;
    this.work = this.work.then((): Promise<void> => this.cancel());
  }

  private async cancel(): Promise<void> {
    if (!this.posted) { return; }
    try {
      await notificationManager.cancel(ALERT_ID);
      this.posted = false;
    } catch (_error) {
      logEvent('warning', 'proxy_alert_cancel_failed');
    }
  }
}
