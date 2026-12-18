import { common, wantAgent, WantAgent } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { notificationManager } from '@kit.NotificationKit';
import { ControllerSocket } from '../shared/ControllerSocket';
import { logEvent } from '../shared/EventLog';
import { formatBytes, SpeedScreen } from '../shared/NotificationSpeed';

const SPEED_ID = 19002;
// 扩展被系统直接回收时没有撤销回调，给普通通知设置有效期。
const EXPIRY_MS = 30000;

interface RateSample {
  up: number;
  down: number;
}

export class SpeedNotification {
  private screen: SpeedScreen = new SpeedScreen();
  private socket?: ControllerSocket;
  private agent?: WantAgent;
  private work: Promise<void> = Promise.resolve();
  private pending: boolean = false;
  private posted: string = '';
  private postedAt: number = 0;
  private staleTimer: number = -1;

  start(context: common.VpnExtensionContext): void {
    this.screen.start((active: boolean): void => {
      if (!active) {
        this.pause();
        return;
      }
      if (this.socket !== undefined) { return; }
      const socket = new ControllerSocket('/traffic', (text: string): void => {
        this.receive(context, socket, text);
      });
      this.socket = socket;
      socket.start(context.filesDir);
    });
  }

  stop(): Promise<void> {
    this.screen.stop();
    this.pause();
    return this.work;
  }

  private pause(): void {
    this.socket?.stop();
    this.socket = undefined;
    clearTimeout(this.staleTimer);
    this.cancel();
  }

  private cancel(): void {
    // 已提交给系统的发布可能晚于断开返回，始终在它完成后撤销。
    this.work = this.work.then(async (): Promise<void> => {
      if (this.posted === '') { return; }
      await notificationManager.cancel(SPEED_ID);
      this.posted = '';
    }).catch((): void => { logEvent('warning', 'speed_cancel_failed'); });
  }

  private receive(context: common.VpnExtensionContext, socket: ControllerSocket, text: string): void {
    let rate: RateSample;
    try {
      rate = JSON.parse(text) as RateSample;
    } catch (_error) { return; }
    if (!rate || !Number.isFinite(rate.up) || !Number.isFinite(rate.down) || rate.up < 0 || rate.down < 0) { return; }
    clearTimeout(this.staleTimer);
    this.staleTimer = setTimeout((): void => this.cancel(), 3500);
    if (this.pending) { return; }
    this.pending = true;
    this.work = this.work.then(async (): Promise<void> => {
      if (this.socket !== socket) { return; }
      const label = context.resourceManager.getStringByNameSync('keep_notification_text', `${formatBytes(rate.up)}/s`,
        `${formatBytes(rate.down)}/s`);
      if (this.posted === label && Date.now() - this.postedAt < EXPIRY_MS / 2) { return; }
      if (this.agent === undefined) {
        this.agent = await wantAgent.getWantAgent({
          wants: [{ bundleName: context.applicationInfo.name, abilityName: 'EntryAbility' }],
          actionType: wantAgent.OperationType.START_ABILITY,
          requestCode: SPEED_ID,
          actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
        });
      }
      if (this.socket !== socket) { return; }
      const title = context.resourceManager.getStringByNameSync('keep_notification_title');
      await notificationManager.publish({
        id: SPEED_ID, notificationSlotType: notificationManager.SlotType.SERVICE_INFORMATION,
        isAlertOnce: true, tapDismissed: false, wantAgent: this.agent, autoDeletedTime: Date.now() + EXPIRY_MS,
        content: { notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
          normal: { title: title, text: label } }
      });
      this.posted = label;
      this.postedAt = Date.now();
    }).catch((error: BusinessError): void => {
      if (this.socket === socket) {
        this.stop();
        logEvent('warning', 'speed_publish_failed', { kv: { 'code': error.code } });
      }
    }).finally((): void => { this.pending = false; });
  }
}
