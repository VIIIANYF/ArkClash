// 后台保活（ADR-0038、ADR-0046、ADR-0051、ADR-0059）。用户开启后，连接期间由界面进程按所选方式维持活跃：
// - notice（默认）：支持 taskKeeping 的设备可在「计算任务」与「下载实况窗（dataTransfer）」间切换（默认计算任务），其余使用 dataTransfer；
// - audio：audioPlayback 长时任务 + AVSession + 静音混音 AudioRenderer；
// - location：location 长时任务 + 低功耗定位订阅（丢弃坐标）；
// - pip：PiPWindow 画中画小窗（退到后台自动开启，由 pages/ 层注入宿主，避免 client/ 依赖 UI 节点）。
import { AbilityConstant, common, wantAgent, WantAgent } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { http, statistics } from '@kit.NetworkKit';
import { call } from '../shared/ControllerRequest';
import { formatBytes, SpeedRequest, SpeedScreen } from '../shared/NotificationSpeed';
import { notificationManager } from '@kit.NotificationKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { traffic } from './Traffic';
import { AudioKeepDriver, isAudioKeepSupported } from './BackgroundKeepAudio';
import { isLocationKeepSupported, LocationKeepDriver, LocationKeepStatus } from './BackgroundKeepLocation';

const DOMAIN = 0x0A11;
const TAG = 'BackgroundKeep';
const PREF_KEEP = 'backgroundKeep';
const PREF_SPEED = 'notificationSpeed';
const PREF_KEEP_MODE = 'backgroundKeepMode';
const PREF_KEEP_NOTICE_CHANNEL = 'backgroundKeepNoticeChannel';
const TUN_NAME = 'vpn-tun';
// 数据传输长时任务必须在 10 分钟内更新实况窗进度，否则系统取消任务。
const PROGRESS_INTERVAL_MS = 5 * 60 * 1000;
// 画中画小窗可见期间的流量刷新周期，兼顾可读性与省电；小窗关闭后立即停止。
const PIP_TRAFFIC_INTERVAL_MS = 10 * 1000;
// 进度条按隧道累计流量循环，每 64 MiB 一圈。
const PROGRESS_WINDOW_BYTES = 64 * 1024 * 1024;
// 刚收到严重内存压力时推迟恢复，避免新宿主启动峰值再次触发回收。
const PRESSURE_DELAY_MS = 30000;
const PRESSURE_LEVELS: AbilityConstant.MemoryLevel[] = [
  AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL, AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_CRITICAL
];

// off：未开启；idle：已开启但未连接；active：运行或待机就绪中；suspended：系统暂停；
// stopped：系统取消，回到前台重新申请；removed：用户手动移除通知/暂停音频/关闭小窗，下次连接时恢复；
// failed：待授权、能力不支持、系统定位未开或申请被拒。
export type BackgroundKeepState = 'off' | 'idle' | 'active' | 'suspended' | 'stopped' | 'removed' | 'failed';
export type BackgroundKeepChannel = 'taskKeeping' | 'dataTransfer';
export type BackgroundKeepMode = 'notice' | 'audio' | 'location' | 'pip';
export type KeepPipEvent = 'started' | 'restored' | 'closed' | 'error';

export const BACKGROUND_KEEP_MODES: BackgroundKeepMode[] = ['notice', 'audio', 'location', 'pip'];
export const BACKGROUND_NOTICE_CHANNELS: BackgroundKeepChannel[] = ['taskKeeping', 'dataTransfer'];

export interface KeepPipHost {
  isSupported(): boolean;
  arm(onEvent: (event: KeepPipEvent) => void): Promise<boolean>;
  startNow(): Promise<boolean>;
  stopWindow(): Promise<void>;
  disarm(): Promise<void>;
  updateTraffic(text: string): void;
}

export function parseKeepMode(raw: string): BackgroundKeepMode {
  if (raw === 'audio' || raw === 'location' || raw === 'pip') {
    return raw;
  }
  return 'notice';
}

export function parseNoticeChannel(raw: string): BackgroundKeepChannel | '' {
  if (raw === 'taskKeeping' || raw === 'dataTransfer') {
    return raw;
  }
  return '';
}

@ObservedV2
export class BackgroundKeep {
  @Trace enabled: boolean = true;
  @Trace mode: BackgroundKeepMode = 'notice';
  @Trace state: BackgroundKeepState = 'off';
  @Trace taskKeepingSupported: boolean = false;
  @Trace noticeChannel: BackgroundKeepChannel = 'dataTransfer';
  @Trace channel: BackgroundKeepChannel = 'dataTransfer';
  @Trace notificationAllowed: boolean = false;
  @Trace speedEnabled: boolean = false;
  @Trace audioSupported: boolean = true;
  @Trace locationSupported: boolean = false;
  @Trace locationAllowed: boolean = false;
  @Trace backgroundLocationAllowed: boolean = false;
  @Trace locationServiceEnabled: boolean = true;
  @Trace pipSupported: boolean = false;
  @Trace pipWindowVisible: boolean = false;
  @Trace suspendReason: number = 0;
  @Trace lastTrafficText: string = '';
  @Trace lastProgress: number = 0;
  private context?: common.UIAbilityContext;
  private prefs?: preferences.Preferences;
  private wanted: boolean = false;
  private tunnelConnected: boolean = false;
  private speedScreen: SpeedScreen = new SpeedScreen();
  private speedBoot: string = '';
  private speedStart: number = 0;
  private normalSpeed: boolean = false;
  private watchingSpeed: boolean = false;
  private speedText: string = '';
  private speedPending: boolean = false;
  private removedByUser: boolean = false;
  private task?: backgroundTaskManager.ContinuousTaskNotification;
  private activeChannel?: BackgroundKeepChannel;
  private activeMode?: BackgroundKeepMode;
  private pipArmed: boolean = false;
  private pipHost?: KeepPipHost;
  private agent?: WantAgent;
  private timer: number = -1;
  private pipTimer: number = -1;
  private work: Promise<void> = Promise.resolve();
  private configSeq: number = 0;
  private listening: boolean = false;
  private pressureUntil: number = 0;
  private readonly audioDriver: AudioKeepDriver = new AudioKeepDriver();
  private readonly locationDriver: LocationKeepDriver = new LocationKeepDriver();

  /** 界面在后台时回调能否及时执行：长时任务被暂停、或画中画小窗未展开时界面仍会被挂起。 */
  get running(): boolean {
    if (this.activeMode === 'pip') {
      return this.state === 'active' && this.pipArmed && this.pipWindowVisible;
    }
    return this.state === 'active' && this.task !== undefined;
  }

  /** 当前保活方式是否依赖系统通知权限与实况窗。 */
  get needsNotification(): boolean {
    return this.mode === 'notice' && this.channel === 'dataTransfer';
  }

  /** 当前保活方式是否依赖前后台定位权限。 */
  get needsLocation(): boolean {
    return this.mode === 'location';
  }

  /** 已开启保活但缺少当前方式所需的运行时权限，需在「运行」页就地授权。 */
  get permissionMissing(): boolean {
    if (!this.enabled) {
      return false;
    }
    if (this.mode === 'notice') {
      return this.channel === 'dataTransfer' && !this.notificationAllowed;
    }
    if (this.mode === 'location') {
      return this.locationSupported && (!this.locationAllowed || !this.backgroundLocationAllowed);
    }
    return false;
  }

  private get hasActiveRuntime(): boolean {
    return this.task !== undefined || this.pipArmed;
  }

  /** 由主页面挂载或卸载时注册画中画宿主，使 client/ 不直接依赖 ArkUI 节点构建。 */
  setPipHost(host: KeepPipHost | undefined): void {
    const previous = this.pipHost;
    this.pipHost = host;
    this.pipSupported = host !== undefined ? host.isSupported() : false;
    if (previous !== undefined && previous !== host && this.pipArmed) {
      this.stopPipTrafficTimer();
      this.pipArmed = false;
      this.pipWindowVisible = false;
      if (this.activeMode === 'pip') {
        this.activeMode = undefined;
      }
      previous.disarm().catch((): void => {});
    }
    if (this.enabled && this.mode === 'pip') {
      this.reconcile();
    }
  }

  restore(context: common.UIAbilityContext): void {
    this.context = context;
    this.taskKeepingSupported = this.detectTaskKeepingSupport();
    this.audioSupported = isAudioKeepSupported();
    this.locationSupported = isLocationKeepSupported();
    this.pipSupported = this.pipHost !== undefined ? this.pipHost.isSupported() : false;
    this.prefs = preferences.getPreferencesSync(context, { name: 'settings' });
    this.enabled = this.prefs.getSync(PREF_KEEP, true) as boolean;
    this.speedEnabled = this.prefs.getSync(PREF_SPEED, false) as boolean;
    this.mode = parseKeepMode(this.prefs.getSync(PREF_KEEP_MODE, 'notice') as string);
    const savedNotice = parseNoticeChannel(this.prefs.getSync(PREF_KEEP_NOTICE_CHANNEL, '') as string);
    this.noticeChannel = this.resolveNoticeChannel(savedNotice);
    this.channel = this.noticeChannel;
    this.listen(context);
    this.refreshNotificationStatus().then((): void => { this.reconcile(); }).catch((): void => {});
    if (this.locationSupported) {
      this.refreshLocationStatus().then((): void => { this.reconcile(); }).catch((): void => {});
    }
    this.reconcile();
  }

  private clearTransientIssue(): void {
    if (this.state === 'failed' || this.state === 'removed' || this.state === 'stopped' || this.state === 'suspended') {
      this.state = this.enabled ? 'idle' : 'off';
    }
  }

  private promptPermissionForCurrentMode(context: common.UIAbilityContext, seq: number): void {
    const run = async (): Promise<void> => {
      if (this.needsNotification) {
        await this.notificationsAllowed(context);
      } else if (this.mode === 'location' && this.locationSupported) {
        const status = await this.refreshLocationStatus();
        if (seq !== this.configSeq || !this.enabled || this.mode !== 'location') {
          return;
        }
        if (!status.foreground || !status.background) {
          this.applyLocationStatus(await this.locationDriver.requestPermission(context));
        }
      }
      if (seq !== this.configSeq) {
        return;
      }
      this.reconcile();
    };
    run().catch((): void => {});
  }

  /** 开启时若当前方式缺权限则引导授权；未授权时保留开启态并在运行页显示「待授权」与授权入口。 */
  async setEnabled(context: common.UIAbilityContext, enabled: boolean): Promise<void> {
    if (enabled === this.enabled) {
      return;
    }
    const previous = this.enabled;
    const seq = ++this.configSeq;
    this.context = context;
    this.enabled = enabled;
    this.removedByUser = false;
    this.suspendReason = 0;
    this.clearTransientIssue();
    if (enabled && this.mode === 'pip') {
      this.pipSupported = this.pipHost !== undefined ? this.pipHost.isSupported() : false;
    }
    try {
      this.prefs?.putSync(PREF_KEEP, enabled);
      await this.prefs?.flush();
    } catch (error) {
      if (seq === this.configSeq) {
        this.enabled = previous;
        this.prefs?.putSync(PREF_KEEP, previous);
        this.reconcile();
      }
      throw error instanceof Error ? error : new Error(String(error));
    }
    if (seq !== this.configSeq) {
      return;
    }
    // 权限弹窗异步触发且不阻塞开关状态返回，避免用户等待或系统弹窗未回调时无法关闭开关。
    if (enabled && (this.needsNotification || (this.mode === 'location' && this.locationSupported))) {
      this.promptPermissionForCurrentMode(context, seq);
      return;
    }
    this.reconcile();
  }

  /** 切换保活方式：仅刷新权限与能力状态，不在浏览分段时强跳系统设置；已连接时无缝重启到新方式。 */
  async setMode(context: common.UIAbilityContext, mode: BackgroundKeepMode): Promise<void> {
    if (mode === this.mode) {
      return;
    }
    const previous = this.mode;
    const seq = ++this.configSeq;
    this.context = context;
    this.mode = mode;
    this.removedByUser = false;
    this.suspendReason = 0;
    this.clearTransientIssue();
    try {
      this.prefs?.putSync(PREF_KEEP_MODE, mode);
      await this.prefs?.flush();
    } catch (error) {
      if (seq === this.configSeq) {
        this.mode = previous;
        this.prefs?.putSync(PREF_KEEP_MODE, previous);
        this.reconcile();
      }
      throw error instanceof Error ? error : new Error(String(error));
    }
    if (seq !== this.configSeq) {
      return;
    }
    if (mode === 'notice') {
      await this.refreshNotificationStatus();
    } else if (mode === 'audio') {
      this.audioSupported = isAudioKeepSupported();
    } else if (mode === 'location') {
      await this.refreshLocationStatus();
    } else if (mode === 'pip') {
      this.pipSupported = this.pipHost !== undefined ? this.pipHost.isSupported() : false;
    }
    if (seq !== this.configSeq) {
      return;
    }
    this.reconcile();
  }

  /** 切换通知保活子方式（计算任务 / 下载实况窗）：仅刷新权限状态，已连接且处于通知模式时无缝切换底层任务。 */
  async setNoticeChannel(context: common.UIAbilityContext, next: BackgroundKeepChannel): Promise<void> {
    const resolved = this.resolveNoticeChannel(next);
    if (resolved === this.noticeChannel && resolved === this.channel) {
      return;
    }
    const previousNotice = this.noticeChannel;
    const previousChannel = this.channel;
    const seq = ++this.configSeq;
    this.context = context;
    this.noticeChannel = resolved;
    this.channel = resolved;
    this.removedByUser = false;
    this.suspendReason = 0;
    this.clearTransientIssue();
    try {
      this.prefs?.putSync(PREF_KEEP_NOTICE_CHANNEL, resolved);
      await this.prefs?.flush();
    } catch (error) {
      if (seq === this.configSeq) {
        this.noticeChannel = previousNotice;
        this.channel = previousChannel;
        this.prefs?.putSync(PREF_KEEP_NOTICE_CHANNEL, previousNotice);
        this.reconcile();
      }
      throw error instanceof Error ? error : new Error(String(error));
    }
    if (seq !== this.configSeq) {
      return;
    }
    if (this.mode === 'notice' && resolved === 'dataTransfer') {
      await this.refreshNotificationStatus();
    }
    if (seq !== this.configSeq) {
      return;
    }
    this.reconcile();
  }

  async setSpeedEnabled(enabled: boolean): Promise<void> {
    const prefs = this.prefs;
    if (prefs === undefined || this.speedEnabled === enabled) { return; }
    prefs.putSync(PREF_SPEED, enabled);
    try {
      await prefs.flush();
    } catch (error) {
      prefs.putSync(PREF_SPEED, this.speedEnabled);
      throw error as Error;
    }
    this.speedEnabled = enabled;
    this.syncSpeed();
  }

  setTunnelConnected(connected: boolean, bootId: string = '', startedAt: number = 0): void {
    if (connected && (this.speedBoot !== bootId || this.speedStart !== startedAt)) {
      this.speedBoot = bootId;
      this.speedStart = startedAt;
      this.normalSpeed = false;
    } else if (this.tunnelConnected === connected) {
      return;
    }
    this.tunnelConnected = connected;
    this.syncSpeed();
  }

  /** 用户希望保持连接时持有任务；宿主恢复期间保持不变。 */
  sync(wanted: boolean): void {
    if (wanted && !this.wanted) {
      this.removedByUser = false;
      this.suspendReason = 0;
    }
    this.wanted = wanted;
    if (!wanted) { this.setTunnelConnected(false); }
    this.reconcile();
  }

  /** 系统取消、申请失败或从系统设置改完权限/开关回到前台后，重新同步状态。 */
  foreground(): void {
    this.refreshNotificationStatus().then(async (): Promise<void> => {
      if (this.mode === 'location' && this.locationSupported) {
        await this.refreshLocationStatus();
      } else if (this.mode === 'pip') {
        this.pipSupported = this.pipHost !== undefined ? this.pipHost.isSupported() : false;
      }
      if (this.enabled && (this.state === 'stopped' || this.state === 'failed' || this.permissionMissing)) {
        this.reconcile();
      }
    }).catch((): void => {});
  }

  /** 允许用户在「运行」页手动重试被暂停、停止、关闭或拒绝的保活任务。 */
  retry(): void {
    if (!this.enabled || !this.wanted) {
      return;
    }
    this.removedByUser = false;
    this.suspendReason = 0;
    this.work = this.work.then(async (): Promise<void> => {
      const context = this.context;
      if (context === undefined) {
        return;
      }
      if (this.mode === 'location') {
        await this.refreshLocationStatus();
      } else if (this.mode === 'pip') {
        this.pipSupported = this.pipHost !== undefined ? this.pipHost.isSupported() : false;
      }
      if (this.hasActiveRuntime && (this.state === 'suspended' || this.runtimeMismatch())) {
        await this.stop(context);
      }
      await this.apply();
      this.syncSpeed();
    }).catch((): void => {});
  }

  /** 画中画模式下手动立即弹出小窗，便于用户确认效果或提前悬停。 */
  async startPipNow(): Promise<boolean> {
    let started = false;
    this.work = this.work.then(async (): Promise<void> => {
      const context = this.context;
      const host = this.pipHost;
      if (context === undefined || host === undefined || !this.enabled || !this.wanted || this.mode !== 'pip') {
        return;
      }
      this.removedByUser = false;
      this.suspendReason = 0;
      if (!this.pipArmed || this.activeMode !== 'pip') {
        if (this.hasActiveRuntime) {
          await this.stop(context);
        }
        await this.startPip(context);
      }
      if (!this.pipArmed) {
        return;
      }
      await this.refreshPipTraffic();
      started = await host.startNow();
      if (!started) {
        this.state = 'failed';
      }
    }).catch((): void => {});
    await this.work;
    return started;
  }

  /** 仅收起当前画中画小窗，保留退到后台自动开启的就绪态。 */
  async stopPipWindow(): Promise<void> {
    this.work = this.work.then(async (): Promise<void> => {
      const host = this.pipHost;
      if (host === undefined || !this.pipWindowVisible) {
        return;
      }
      this.stopPipTrafficTimer();
      this.pipWindowVisible = false;
      await host.stopWindow();
    }).catch((): void => {});
    await this.work;
  }

  async refreshNotificationStatus(): Promise<boolean> {
    try {
      const allowed = await notificationManager.isNotificationEnabled();
      this.notificationAllowed = allowed;
      this.syncSpeed();
      return allowed;
    } catch (_error) {
      return this.notificationAllowed;
    }
  }

  async refreshLocationStatus(): Promise<LocationKeepStatus> {
    const status = await this.locationDriver.checkStatus();
    this.applyLocationStatus(status);
    return status;
  }

  async requestLocationPermission(context: common.UIAbilityContext): Promise<boolean> {
    const status = await this.locationDriver.requestPermission(context);
    this.applyLocationStatus(status);
    const granted = status.supported && status.foreground && status.background;
    if (granted) {
      this.retryAfterPermission();
    }
    return granted;
  }

  /** 首次弹系统授权框；此前拒绝过则直接打开应用通知设置页，返回后刷新状态。 */
  async requestNotificationPermission(context: common.UIAbilityContext): Promise<boolean> {
    if (await this.refreshNotificationStatus()) {
      return true;
    }
    try {
      await notificationManager.requestEnableNotification(context);
    } catch (_error) {
      // 用户此前拒绝过授权时 requestEnableNotification 不会再次弹窗，改由通知设置页兜底。
    }
    if (await this.refreshNotificationStatus()) {
      this.retryAfterPermission();
      return true;
    }
    try {
      await notificationManager.openNotificationSettingsWithResult(context);
    } catch (_error) {
      try {
        await notificationManager.openNotificationSettings(context);
      } catch (_fallbackError) {
        // 设备未提供通知设置半模态时保持当前状态，由页面提示用户到系统设置开启。
      }
    }
    const allowed = await this.refreshNotificationStatus();
    if (allowed) {
      this.retryAfterPermission();
    }
    return allowed;
  }

  pressureDelayMs(): number {
    return Math.max(0, this.pressureUntil - Date.now());
  }

  private applyLocationStatus(status: LocationKeepStatus): void {
    this.locationSupported = status.supported;
    this.locationAllowed = status.foreground;
    this.backgroundLocationAllowed = status.background;
    this.locationServiceEnabled = status.serviceEnabled;
  }

  private retryAfterPermission(): void {
    if (this.enabled) {
      this.removedByUser = false;
      this.suspendReason = 0;
      this.reconcile();
    }
  }

  private detectTaskKeepingSupport(): boolean {
    try {
      const request = new backgroundTaskManager.ContinuousTaskRequest();
      request.backgroundTaskModes = [backgroundTaskManager.BackgroundTaskMode.MODE_TASK_KEEPING];
      request.backgroundTaskSubmodes = [backgroundTaskManager.BackgroundTaskSubmode.SUBMODE_NORMAL_NOTIFICATION];
      const supported = request.isModeSupported();
      hilog.info(DOMAIN, TAG, 'taskKeeping mode supported %{public}s', supported ? 'true' : 'false');
      return supported;
    } catch (error) {
      // 未具备计算任务 ACL 且非 2in1 设备时回退到 dataTransfer。
      hilog.warn(DOMAIN, TAG, 'taskKeeping probe failed %{public}d', (error as BusinessError).code ?? -1);
      return false;
    }
  }

  private resolveNoticeChannel(preferred: BackgroundKeepChannel | ''): BackgroundKeepChannel {
    if (!this.taskKeepingSupported) {
      return 'dataTransfer';
    }
    return preferred === 'dataTransfer' ? 'dataTransfer' : 'taskKeeping';
  }

  private runtimeMismatch(): boolean {
    return this.activeMode !== this.mode || (this.mode === 'notice' && this.activeChannel !== this.channel);
  }

  private async notificationsAllowed(context: common.UIAbilityContext): Promise<boolean> {
    if (await this.refreshNotificationStatus()) {
      return true;
    }
    try {
      await notificationManager.requestEnableNotification(context);
    } catch (_error) {
      // 忽略拒绝异常，通过下方查询返回真实授权状态。
    }
    return await this.refreshNotificationStatus();
  }

  private reconcile(): void {
    this.work = this.work.then((): Promise<void> => this.apply()).catch((): void => {}).then((): void => {
      this.syncSpeed();
    });
  }

  private desired(): boolean {
    return this.enabled && this.wanted && !this.removedByUser;
  }

  private async apply(): Promise<void> {
    const context = this.context;
    if (context === undefined) {
      return;
    }
    if (!this.enabled) {
      if (this.hasActiveRuntime) {
        await this.stop(context);
      }
      this.suspendReason = 0;
      this.state = 'off';
      return;
    }
    if (this.hasActiveRuntime && this.runtimeMismatch()) {
      await this.stop(context);
    }
    if (this.permissionMissing) {
      if (this.hasActiveRuntime) {
        await this.stop(context);
      }
      this.suspendReason = 0;
      this.state = 'failed';
      return;
    }
    if (this.desired() && !this.hasActiveRuntime) {
      await this.start(context);
    } else if (!this.desired() && this.hasActiveRuntime) {
      await this.stop(context);
    }
    if (this.permissionMissing) {
      this.state = 'failed';
    } else if (!this.hasActiveRuntime && !this.wanted) {
      this.state = 'idle';
    } else if (!this.hasActiveRuntime && (this.state === 'active' || this.state === 'suspended')) {
      this.state = this.removedByUser ? 'removed' : 'idle';
    }
  }

  private async ensureMainAgent(context: common.UIAbilityContext): Promise<WantAgent> {
    if (this.agent === undefined) {
      this.agent = await wantAgent.getWantAgent({
        wants: [{ bundleName: context.applicationInfo.name, abilityName: 'EntryAbility' }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      });
    }
    return this.agent;
  }

  private async start(context: common.UIAbilityContext): Promise<void> {
    this.suspendReason = 0;
    if (this.mode === 'audio') {
      await this.startAudio(context);
      return;
    }
    if (this.mode === 'location') {
      await this.startLocation(context);
      return;
    }
    if (this.mode === 'pip') {
      await this.startPip(context);
      return;
    }
    await this.startNotice(context);
  }

  private async startNotice(context: common.UIAbilityContext): Promise<void> {
    const agent = await this.ensureMainAgent(context);
    if (this.channel === 'taskKeeping') {
      try {
        // API 21+ 手机/平板通过 KEEP_BACKGROUND_RUNNING_SYSTEM 申请计算任务需走 ContinuousTaskRequest 重载。
        const request = new backgroundTaskManager.ContinuousTaskRequest();
        request.backgroundTaskModes = [backgroundTaskManager.BackgroundTaskMode.MODE_TASK_KEEPING];
        request.backgroundTaskSubmodes = [backgroundTaskManager.BackgroundTaskSubmode.SUBMODE_NORMAL_NOTIFICATION];
        request.wantAgent = agent;
        const task = await backgroundTaskManager.startBackgroundRunning(context, request);
        this.task = task;
        this.activeChannel = 'taskKeeping';
        this.activeMode = 'notice';
        this.state = 'active';
        hilog.info(DOMAIN, TAG, 'continuous task started (taskKeeping)');
        return;
      } catch (error) {
        hilog.warn(DOMAIN, TAG, 'taskKeeping refused %{public}d, checking fallback', (error as BusinessError).code ?? -1);
        this.taskKeepingSupported = false;
        this.noticeChannel = 'dataTransfer';
        this.channel = 'dataTransfer';
        if (!await this.refreshNotificationStatus()) {
          this.state = 'failed';
          return;
        }
      }
    }
    await this.startDataTransfer(context, agent);
  }

  private async startDataTransfer(context: common.UIAbilityContext, agent: WantAgent): Promise<void> {
    try {
      const task = await backgroundTaskManager.startBackgroundRunning(context, ['dataTransfer'], agent);
      this.task = task;
      this.activeChannel = 'dataTransfer';
      this.activeMode = 'notice';
      this.state = 'active';
      hilog.info(DOMAIN, TAG, 'continuous task started (dataTransfer)');
      await this.routeNormalSpeed(false);
      await this.publish();
      clearInterval(this.timer);
      this.timer = setInterval((): void => {
        this.work = this.work.then((): Promise<void> => this.publish());
      }, PROGRESS_INTERVAL_MS);
    } catch (error) {
      this.state = 'failed';
      hilog.warn(DOMAIN, TAG, 'continuous task refused %{public}d', (error as BusinessError).code ?? -1);
    }
  }

  private async startAudio(context: common.UIAbilityContext): Promise<void> {
    this.audioSupported = isAudioKeepSupported();
    if (!this.audioSupported) {
      this.state = 'failed';
      return;
    }
    const agent = await this.ensureMainAgent(context);
    const title = context.resourceManager.getStringByNameSync('keep_notification_title');
    // 先拉起 AVSession 与静音流，再申请 audioPlayback，避免刚启动就触发系统一致性校验暂停。
    const ready = await this.audioDriver.start(context, agent, title, (): void => {
      this.handleAudioPausedByUser();
    });
    if (!ready) {
      this.state = 'failed';
      return;
    }
    try {
      const task = await backgroundTaskManager.startBackgroundRunning(context, ['audioPlayback'], agent);
      this.task = task;
      this.activeChannel = undefined;
      this.activeMode = 'audio';
      this.state = 'active';
      hilog.info(DOMAIN, TAG, 'continuous task started (audioPlayback)');
    } catch (error) {
      await this.audioDriver.stop();
      this.state = 'failed';
      hilog.warn(DOMAIN, TAG, 'audioPlayback refused %{public}d', (error as BusinessError).code ?? -1);
    }
  }

  private async startLocation(context: common.UIAbilityContext): Promise<void> {
    const status = await this.refreshLocationStatus();
    if (!status.supported || !status.foreground || !status.background || !status.serviceEnabled) {
      this.state = 'failed';
      return;
    }
    const agent = await this.ensureMainAgent(context);
    if (!this.locationDriver.start()) {
      this.state = 'failed';
      return;
    }
    try {
      const task = await backgroundTaskManager.startBackgroundRunning(context, ['location'], agent);
      this.task = task;
      this.activeChannel = undefined;
      this.activeMode = 'location';
      this.state = 'active';
      hilog.info(DOMAIN, TAG, 'continuous task started (location)');
    } catch (error) {
      this.locationDriver.stop();
      this.state = 'failed';
      hilog.warn(DOMAIN, TAG, 'location task refused %{public}d', (error as BusinessError).code ?? -1);
    }
  }

  private async startPip(context: common.UIAbilityContext): Promise<void> {
    const host = this.pipHost;
    this.pipSupported = host !== undefined ? host.isSupported() : false;
    if (host === undefined || !this.pipSupported) {
      this.state = 'failed';
      return;
    }
    const armed = await host.arm((event: KeepPipEvent): void => {
      this.handlePipEvent(event);
    });
    if (!armed) {
      this.state = 'failed';
      return;
    }
    this.pipArmed = true;
    this.activeChannel = undefined;
    this.activeMode = 'pip';
    this.state = 'active';
    hilog.info(DOMAIN, TAG, 'pip keep-alive armed');
    await this.refreshPipTraffic(context);
  }

  private handleAudioPausedByUser(): void {
    this.work = this.work.then(async (): Promise<void> => {
      const context = this.context;
      if (context === undefined || this.activeMode !== 'audio') {
        return;
      }
      this.removedByUser = true;
      await this.stop(context);
      this.state = 'removed';
      hilog.info(DOMAIN, TAG, 'audio keep-alive stopped by media control');
    }).catch((): void => {});
  }

  private handlePipEvent(event: KeepPipEvent): void {
    if (this.activeMode !== 'pip') {
      return;
    }
    if (event === 'started') {
      this.pipWindowVisible = true;
      this.state = 'active';
      this.startPipTrafficTimer();
      return;
    }
    this.pipWindowVisible = false;
    this.stopPipTrafficTimer();
    if (event === 'restored') {
      return;
    }
    if (event === 'closed') {
      if (this.pipArmed) {
        this.removedByUser = true;
        this.state = 'removed';
        this.reconcile();
      }
      return;
    }
    this.state = 'failed';
  }

  private startPipTrafficTimer(): void {
    clearInterval(this.pipTimer);
    this.refreshPipTraffic().catch((): void => {});
    this.pipTimer = setInterval((): void => {
      this.refreshPipTraffic().catch((): void => {});
    }, PIP_TRAFFIC_INTERVAL_MS);
  }

  private stopPipTrafficTimer(): void {
    clearInterval(this.pipTimer);
    this.pipTimer = -1;
  }

  private async stop(context: common.UIAbilityContext): Promise<void> {
    clearInterval(this.timer);
    this.timer = -1;
    this.stopPipTrafficTimer();
    const hadTask = this.task !== undefined;
    const hadPip = this.pipArmed;
    this.task = undefined;
    this.pipArmed = false;
    this.pipWindowVisible = false;
    this.activeChannel = undefined;
    this.activeMode = undefined;
    this.lastTrafficText = '';
    this.lastProgress = 0;
    this.speedText = '';
    this.suspendReason = 0;
    await this.audioDriver.stop();
    this.locationDriver.stop();
    if (hadPip && this.pipHost !== undefined) {
      await this.pipHost.disarm();
      hilog.info(DOMAIN, TAG, 'pip keep-alive disarmed');
    }
    if (hadTask) {
      try {
        await backgroundTaskManager.stopBackgroundRunning(context);
        hilog.info(DOMAIN, TAG, 'continuous task stopped');
      } catch (error) {
        hilog.warn(DOMAIN, TAG, 'continuous task stop failed %{public}d', (error as BusinessError).code ?? -1);
      }
    }
  }

  private async sampleTraffic(context: common.UIAbilityContext): Promise<string> {
    let received = 0;
    let sent = 0;
    try {
      received = await statistics.getIfaceRxBytes(TUN_NAME);
      sent = await statistics.getIfaceTxBytes(TUN_NAME);
    } catch (_error) {
      // 隧道正在重建时读不到计数，照常更新展示。
    }
    const text = context.resourceManager.getStringByNameSync('keep_notification_text', formatBytes(sent),
      formatBytes(received));
    this.lastTrafficText = text;
    this.lastProgress = Math.floor(((received + sent) % PROGRESS_WINDOW_BYTES) * 100 / PROGRESS_WINDOW_BYTES);
    return text;
  }

  private async refreshPipTraffic(explicitContext?: common.UIAbilityContext): Promise<void> {
    const context = explicitContext ?? this.context;
    const host = this.pipHost;
    if (context === undefined || host === undefined || !this.pipArmed || this.activeMode !== 'pip') {
      return;
    }
    const text = await this.sampleTraffic(context);
    if (this.pipArmed && this.activeMode === 'pip') {
      host.updateTraffic(text);
    }
  }

  private syncSpeed(): void {
    const enabled = this.speedEnabled && this.notificationAllowed && this.tunnelConnected && !this.removedByUser;
    const live = this.activeChannel === 'dataTransfer';
    if (enabled && live && this.state !== 'suspended') {
      this.speedScreen.start((active: boolean): void => this.watchLiveSpeed(active));
    } else {
      this.speedScreen.stop();
      this.watchLiveSpeed(false);
    }
    if (this.tunnelConnected) {
      this.work = this.work.then((): Promise<void> => this.routeNormalSpeed(this.speedEnabled &&
        this.notificationAllowed && !this.removedByUser && this.activeChannel !== 'dataTransfer'));
    }
  }

  private async routeNormalSpeed(enabled: boolean): Promise<void> {
    const context = this.context;
    if (!this.tunnelConnected || context === undefined || this.normalSpeed === enabled) { return; }
    const request: SpeedRequest = { bootId: this.speedBoot, startedAt: this.speedStart, enabled: enabled };
    try {
      await call(context.filesDir, http.RequestMethod.POST, '/arkclash/vpn/speed', JSON.stringify(request));
      if (this.speedBoot === request.bootId && this.speedStart === request.startedAt) { this.normalSpeed = enabled; }
    } catch (_error) {
      hilog.warn(DOMAIN, TAG, 'speed notification command failed');
    }
  }

  private watchLiveSpeed(active: boolean): void {
    const context = this.context;
    if (this.watchingSpeed === active || context === undefined) { return; }
    this.watchingSpeed = active;
    if (!active) {
      traffic.unwatchSpeed();
      this.clearSpeed();
      return;
    }
    traffic.watchSpeed(context.filesDir, (up: number, down: number, available: boolean): void => {
      if (available) { this.queueSpeed(up, down); } else { this.clearSpeed(); }
    });
  }

  private clearSpeed(): void {
    this.work = this.work.then(async (): Promise<void> => {
      this.speedText = '';
      if (this.tunnelConnected && this.activeChannel === 'dataTransfer') { await this.publish(); }
    });
  }

  private queueSpeed(up: number, down: number): void {
    if (this.speedPending) { return; }
    this.speedPending = true;
    this.work = this.work.then(async (): Promise<void> => {
      const context = this.context;
      if (!this.watchingSpeed || context === undefined) { return; }
      const text = context.resourceManager.getStringByNameSync('keep_notification_text', `${formatBytes(up)}/s`,
        `${formatBytes(down)}/s`);
      if (this.speedText === text) { return; }
      await this.publishLive(context, text);
      if (this.watchingSpeed) { this.speedText = text; }
    }).catch((error: BusinessError): void => {
      hilog.warn(DOMAIN, TAG, 'speed update failed %{public}d', error.code);
      if (error.code === 1600004) { this.notificationAllowed = false; this.syncSpeed(); }
    }).finally((): void => { this.speedPending = false; });
  }

  // 速率可能长时间不变，下载任务仍需独立按隧道累计流量更新进度。
  private async publish(): Promise<void> {
    const task = this.task;
    const context = this.context;
    if (task === undefined || context === undefined || this.activeChannel !== 'dataTransfer') {
      return;
    }
    try {
      const text = await this.sampleTraffic(context);
      if (this.task !== task) { return; }
      await this.publishLive(context, this.speedText || text);
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'progress update failed %{public}d', (error as BusinessError).code ?? -1);
    }
  }

  private async publishLive(context: common.UIAbilityContext, text: string): Promise<void> {
    const task = this.task;
    if (task === undefined || this.activeChannel !== 'dataTransfer') { return; }
    const title = context.resourceManager.getStringByNameSync('keep_notification_title');
    await notificationManager.publish({
      id: task.notificationId,
      notificationSlotType: notificationManager.SlotType.LIVE_VIEW,
      isAlertOnce: true,
      tapDismissed: false,
      wantAgent: this.agent,
      content: {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW,
        systemLiveView: { typeCode: 8, title: title, text: text }
      },
      template: { name: 'downloadTemplate', data: { title: title, fileName: text, progressValue: this.lastProgress } }
    });
    this.lastTrafficText = text;
  }

  private listen(context: common.UIAbilityContext): void {
    if (this.listening) {
      return;
    }
    this.listening = true;
    try {
      backgroundTaskManager.on('continuousTaskCancel', (info: backgroundTaskManager.ContinuousTaskCancelInfo): void => {
        if (this.task === undefined || info.id !== this.task.continuousTaskId) {
          return;
        }
        const cancelledMode = this.activeMode;
        clearInterval(this.timer);
        this.timer = -1;
        this.task = undefined;
        this.activeChannel = undefined;
        this.activeMode = undefined;
        this.lastTrafficText = '';
        this.lastProgress = 0;
        this.suspendReason = 0;
        if (cancelledMode === 'audio') {
          this.audioDriver.stop().catch((): void => {});
        } else if (cancelledMode === 'location') {
          this.locationDriver.stop();
        }
        const byUser = info.reason === backgroundTaskManager.ContinuousTaskCancelReason.USER_CANCEL ||
          info.reason === backgroundTaskManager.ContinuousTaskCancelReason.USER_CANCEL_REMOVE_NOTIFICATION;
        this.removedByUser = byUser;
        this.state = byUser ? 'removed' : 'stopped';
        this.speedText = '';
        this.syncSpeed();
        hilog.info(DOMAIN, TAG, 'continuous task cancelled %{public}d/%{public}d', info.reason,
          info.detailedReason ?? -1);
      });
      backgroundTaskManager.on('continuousTaskSuspend',
        (info: backgroundTaskManager.ContinuousTaskSuspendInfo): void => {
          if (this.task !== undefined && info.continuousTaskId === this.task.continuousTaskId) {
            this.suspendReason = info.suspendReason;
            this.state = 'suspended';
            this.syncSpeed();
            hilog.info(DOMAIN, TAG, 'continuous task suspended %{public}d', info.suspendReason);
          }
        });
      backgroundTaskManager.on('continuousTaskActive', (info: backgroundTaskManager.ContinuousTaskActiveInfo): void => {
        if (this.task !== undefined && info.id === this.task.continuousTaskId) {
          this.suspendReason = 0;
          this.state = 'active';
          this.syncSpeed();
          hilog.info(DOMAIN, TAG, 'continuous task active');
        }
      });
    } catch (_error) {
      hilog.warn(DOMAIN, TAG, 'continuous task listeners unavailable');
    }
    try {
      context.getApplicationContext().on('environment', {
        onConfigurationUpdated: (): void => {},
        onMemoryLevel: (level: AbilityConstant.MemoryLevel): void => {
          if (PRESSURE_LEVELS.includes(level)) {
            this.pressureUntil = Date.now() + PRESSURE_DELAY_MS;
          }
        }
      });
    } catch (_error) {
      hilog.warn(DOMAIN, TAG, 'memory pressure listener unavailable');
    }
  }
}

export const backgroundKeep: BackgroundKeep = new BackgroundKeep();
