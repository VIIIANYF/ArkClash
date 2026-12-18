import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import { connection as networkConnection } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { OutboundMode, RuntimeStatus, setAllowLan, setMode } from './Controller';
import { ControllerSocket } from '../shared/ControllerSocket';
import {
  CoreHostState, clearRuntimeIntent, connectVpn, disconnectVpn, hostInterrupted, readCoreHostStatus, startCore,
  stopCore, updateRuntimeOptions
} from './CoreClient';
import { backgroundKeep } from './BackgroundKeep';
import { trustedWifiState } from './TrustedWifi';
import { flushProxySelections } from './Proxies';
import { traffic } from './Traffic';
import { vpnHostBinding } from './VpnHostBinding';
import { logEvent } from '../shared/EventLog';
import { runtimeMayBeActive } from '../shared/Runtime';
import { flushGeoSettings } from '../shared/GeoResources';

const PREF_CONNECT_DURATION = 'lastConnectDuration';
const PREF_MODE = 'outboundMode';
const PREF_ALLOW_LAN = 'allowLan';
const PREF_AUTO_CONNECT = 'autoConnect';
// 宿主退出后的恢复间隔。内存不足时刚拉起的宿主可能再次被回收，按次数逐步拉长，
// 30 分钟内最多恢复 4 次，之后等用户回到前台（ADR-0037）。
const RECOVERY_DELAYS_MS: number[] = [2000, 15000, 60000, 300000];
const RECOVERY_WINDOW_MS = 30 * 60 * 1000;
// 系统登记进程退出需要一点时间，宿主状态未确认前不改写 runtime。
const HOST_EXIT_CHECKS = 10;
const HOST_EXIT_CHECK_MS = 300;

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve) => setTimeout(resolve, ms));
}

export enum ConnectionState {
  Disconnected,
  Connecting,
  Connected,
  Disconnecting
}

interface RuntimeEvent {
  type: string;
  status?: RuntimeStatus;
}

@ObservedV2
export class Connection {
  @Trace state: ConnectionState = ConnectionState.Disconnected;
  @Trace coreVersion: string = '';
  @Trace error: string = '';
  @Trace connectedAt: number = 0;
  @Trace connectDuration: number = 0;
  @Trace mode: OutboundMode | '' = '';
  @Trace allowLan: boolean | undefined = undefined;
  @Trace intent: 'started' | 'stopped' = 'stopped';
  @Trace forward: 'stopped' | 'preparing' | 'running' | 'paused' | 'interrupted' | 'failed' = 'stopped';
  @Trace panelOpen: boolean = false;
  @Trace panelAddress: string = '';
  @Trace panelAddressFromProfile: boolean = false;
  @Trace panelSecretFromProfile: boolean = false;
  @Trace sessionMode: 'tun' | 'proxyOnly' = 'tun';
  @Trace listenersOpen: boolean = false;
  @Trace skippedMixedPort: number = 0;
  @Trace tunAttached: boolean = false;
  @Trace vpnCreated: boolean = false;
  @Trace coreReady: boolean = false;
  @Trace coreStarting: boolean = false;
  @Trace autoConnect: boolean = false;
  private autoConnectPending: boolean = false;
  private activeCoreProfile: string = '';
  private automaticFailed: boolean = false;
  private resumeVpn: boolean = false;
  private context?: common.UIAbilityContext;
  // 用户希望保持连接：连接时置位，断开时清除。宿主退出后据此决定是否恢复。
  private wantConnected: boolean = false;
  private recovering: boolean = false;
  private recoveryTimes: number[] = [];
  private readyPending?: Promise<void>;
  private recheckPending?: Promise<boolean>;
  @Trace modePending: boolean = false;
  // 最近一次连接尝试失败；connectFailureId 触发面罩短暂轻晃，backgroundConnectFailureId 触发非交互失败的轻提示。
  @Trace connectFailed: boolean = false;
  @Trace connectFailureId: number = 0;
  @Trace backgroundConnectFailureId: number = 0;
  @Trace modeError: string = '';
  @Trace routeRevision: string = '';
  private coreGeneration: number = 0;
  @Trace hostState: CoreHostState = 'unknown';
  private prefs?: preferences.Preferences;
  private filesDir: string = '';
  private generation: number = 0;
  private modeGeneration: number = 0;
  private startPending?: Promise<void>;
  private settingsPending: Promise<void> = Promise.resolve();
  private foreground: boolean = false;
  private diagnosticsReceiverMounted: boolean = false;
  private diagnosticsCapture?: ControllerSocket;
  private diagnosticsBootId: string = '';
  @Trace bootId: string = '';
  @Trace configRevision: number = 0;
  private revision: number = -1;
  private routeEpoch: number = 0;
  private defaultNetId: number = -1;
  private defaultNetBearers: string = '';
  private netCheckRunning: boolean = false;
  private netCheckQueued: boolean = false;
  private netCheckGeneration: number = 0;
  private network?: networkConnection.NetConnection;
  private networkRegistered: boolean = false;
  private events: ControllerSocket = new ControllerSocket('/arkclash/events', (text: string): void => {
    try {
      const event = JSON.parse(text) as RuntimeEvent;
      if (event.type === 'runtime' && event.status !== undefined && !this.busy) {
        this.receiveStatus(event.status).catch((): void => { this.invalidateRoute(); });
      }
    } catch (_error) {
      this.invalidateRoute();
    }
  });

  get busy(): boolean {
    return this.state === ConnectionState.Connecting || this.state === ConnectionState.Disconnecting;
  }

  // 与内核、VPN 进程的转发判定一致，不看 listenersOpen：配置没有入站端口和 dns.listen 时它一直是 false（#131）。
  get connected(): boolean {
    return this.coreReady && this.state === ConnectionState.Connected && this.forward === 'running' &&
      this.vpnCreated && this.tunAttached;
  }

  get offlineWritable(): boolean {
    return this.hostState === 'stopped' && !this.busy;
  }

  restore(context: common.UIAbilityContext): void {
    const initial = this.prefs === undefined;
    this.context = context;
    vpnHostBinding.setListener((bootId: string): void => { this.hostLost(bootId); });
    backgroundKeep.restore(context);
    trustedWifiState.restore(context, (): void => {
      if (this.connected && !this.busy && this.context !== undefined) {
        this.disconnect(this.context).catch((): void => {});
      }
    });
    this.filesDir = context.filesDir;
    this.prefs = preferences.getPreferencesSync(context, { name: 'settings' });
    const saved = this.prefs.getSync(PREF_MODE, '') as string;
    this.mode = saved === 'rule' || saved === 'global' || saved === 'direct' ? saved : '';
    this.connectDuration = this.prefs.getSync(PREF_CONNECT_DURATION, 0) as number;
    this.allowLan = this.prefs.hasSync(PREF_ALLOW_LAN) ? this.prefs.getSync(PREF_ALLOW_LAN, false) as boolean : undefined;
    this.autoConnect = this.prefs.getSync(PREF_AUTO_CONNECT, false) as boolean;
    if (initial) {
      this.autoConnectPending = this.autoConnect;
    }
    // 历史连接标记不能证明当前隧道存在；首帧只恢复用户偏好。
  }

  restoreForWidget(context: common.UIAbilityContext): void {
    if (this.prefs === undefined) {
      this.restore(context);
    }
  }

  async setAutoConnect(enabled: boolean): Promise<void> {
    this.prefs?.putSync(PREF_AUTO_CONNECT, enabled);
    await this.prefs?.flush();
    this.autoConnect = enabled;
    if (!enabled) {
      this.autoConnectPending = false;
    }
  }

  setDiagnosticsReceiverMounted(mounted: boolean): void {
    this.diagnosticsReceiverMounted = mounted;
    this.syncDiagnosticsCapture();
  }

  observe(context: common.UIAbilityContext, visible: boolean): void {
    if (this.foreground === visible) {
      this.syncEvents();
      return;
    }
    this.foreground = visible;
    this.syncEvents();
    if (visible) {
      // 回前台不无条件失效路由；状态或底层网络真有变化时由 recheck 和 watchNetwork 刷新。
      this.watchNetwork();
      this.recheck(context).catch((): void => {});
      backgroundKeep.foreground();
    } else {
      ++this.netCheckGeneration;
      this.netCheckRunning = false;
      this.netCheckQueued = false;
      const observer = this.network;
      this.network = undefined;
      if (observer !== undefined && this.networkRegistered) {
        observer.unregister((): void => {});
      }
      this.networkRegistered = false;
    }
  }

  async ensureReady(context: common.UIAbilityContext, automatic: boolean = false): Promise<void> {
    if (automatic && (!this.foreground || this.automaticFailed)) {
      return;
    }
    if (this.readyPending !== undefined) {
      return this.readyPending;
    }
    // 等正在进行的回前台校验结束再决定是否预热，避免 startCore 的 pendingStart 把 recheck 挤成 unknown。
    if (this.recheckPending !== undefined) {
      await this.recheckPending.catch((): boolean => false);
      if (automatic && (!this.foreground || this.automaticFailed)) {
        return;
      }
      if (this.readyPending !== undefined) {
        return this.readyPending;
      }
    }
    if (automatic && this.coreReady && this.hostState === 'running') {
      this.triggerAutoConnect(context);
      return;
    }
    const generation = this.coreGeneration;
    this.coreStarting = true;
    const pending = this.prepareCore(context, generation, automatic);
    this.readyPending = pending;
    try {
      await pending;
    } catch (error) {
      if (automatic) {
        this.automaticFailed = true;
      }
      throw error as Error;
    } finally {
      if (this.readyPending === pending) {
        this.readyPending = undefined;
        this.coreStarting = false;
      }
    }
    this.resumeInterrupted(context);
    if (automatic) {
      this.triggerAutoConnect(context);
    }
  }

  // 打开应用时自动连接：冷启动核心就绪后触发一次，不进入首帧路径；无当前配置或用户已介入则跳过。
  private triggerAutoConnect(context: common.UIAbilityContext): void {
    if (!this.autoConnectPending) {
      return;
    }
    this.autoConnectPending = false;
    if (!this.foreground || this.busy || this.connected || !this.coreReady || this.hostState !== 'running' ||
      this.activeCoreProfile === '') {
      return;
    }
    hilog.info(0x0A11, 'ArkClashBench', 'vpn_auto_connect');
    const generation = this.generation + 1;
    this.connect(context, true).catch((): void => {
      if (generation === this.generation && !this.busy) {
        this.error = '';
      }
    });
  }

  // 系统只在后台回收 VPN 进程，不会自己重新拉起；回到前台、内核就绪后恢复一次，失败后等用户手动连接。
  private resumeInterrupted(context: common.UIAbilityContext): void {
    if (!this.resumeVpn) {
      return;
    }
    this.resumeVpn = false;
    if (!this.foreground || this.busy || this.connected || !this.coreReady || this.hostState !== 'running') {
      return;
    }
    hilog.info(0x0A11, 'ArkClashBench', 'vpn_resume_interrupted');
    const generation = this.generation + 1;
    this.connect(context, true).catch((): void => {
      // 常见原因是系统里已有其他 VPN（2203002）。不提示错误，界面保持断开。
      if (generation === this.generation && !this.busy) {
        this.error = '';
      }
    });
  }

  // 后台是否允许恢复。界面进程在后台会被冻结，只有持有长时任务时回调才能及时执行。
  private backgroundRecovery(): boolean {
    return backgroundKeep.running;
  }

  // 用户希望保持连接时由后台保持持有长时任务，宿主恢复期间不释放。
  private setWantConnected(wanted: boolean): void {
    this.wantConnected = wanted;
    backgroundKeep.sync(wanted);
  }

  // 绑定断开即宿主进程已退出（ADR-0038）。用户希望保持连接时立即恢复，不必等回到前台。
  private hostLost(bootId: string): void {
    const context = this.context;
    if (context === undefined || bootId !== this.bootId) {
      return;
    }
    hilog.info(0x0A11, 'ArkClashBench', 'vpn_host_lost');
    backgroundKeep.setTunnelConnected(false);
    logEvent('warning', 'host_lost', { kv: { 'foreground': this.foreground, 'wantConnected': this.wantConnected } });
    if (!this.foreground && !this.backgroundRecovery()) {
      return;
    }
    if (!this.wantConnected) {
      if (this.foreground) {
        this.recheck(context).catch((): void => {});
      }
      return;
    }
    this.recoverHost(context).catch((): void => {});
  }

  private async recoverHost(context: common.UIAbilityContext): Promise<void> {
    if (this.recovering) {
      return;
    }
    const now = Date.now();
    this.recoveryTimes = this.recoveryTimes.filter((at: number): boolean => now - at < RECOVERY_WINDOW_MS);
    if (this.recoveryTimes.length >= RECOVERY_DELAYS_MS.length) {
      hilog.info(0x0A11, 'ArkClashBench', 'vpn_recover_limited');
      logEvent('warning', 'recover_limited');
      return;
    }
    const delay = Math.max(RECOVERY_DELAYS_MS[this.recoveryTimes.length], backgroundKeep.pressureDelayMs());
    this.recoveryTimes.push(now);
    this.recovering = true;
    const generation = this.generation;
    const current = (): boolean => generation === this.generation && this.wantConnected &&
      (this.foreground || this.backgroundRecovery());
    let attempt = -1;
    try {
      await sleep(delay);
      let host = await readCoreHostStatus(context);
      for (let i = 0; i < HOST_EXIT_CHECKS && host.state === 'unknown' && current(); ++i) {
        await sleep(HOST_EXIT_CHECK_MS);
        host = await readCoreHostStatus(context);
      }
      if (!current() || this.busy) {
        return;
      }
      if (host.state === 'running' && host.status !== undefined) {
        // 其他路径已经拉起了新宿主。
        this.applyStatus(host.status);
        if (this.connected) {
          return;
        }
      } else if (host.state !== 'stopped') {
        return;
      } else {
        const interrupted = await hostInterrupted(context.filesDir);
        if (!current() || this.busy) {
          return;
        }
        if (!interrupted) {
          // 留下了停止回执：用户在系统设置里断开，或被其他 VPN 接管。
          this.setWantConnected(false);
          this.applyStopped();
          return;
        }
        this.applyStopped();
      }
      hilog.info(0x0A11, 'ArkClashBench', 'vpn_recover_start');
      logEvent('info', 'recover_start');
      await this.ensureReady(context);
      if (!current() || this.busy || this.connected) {
        return;
      }
      attempt = this.generation + 1;
      await this.connect(context);
      if (this.connected) {
        hilog.info(0x0A11, 'ArkClashBench', 'vpn_recover_done');
        logEvent('info', 'recover_done');
      }
    } catch (error) {
      hilog.info(0x0A11, 'ArkClashBench', 'vpn_recover_failed');
      logEvent('warning', 'recover_failed', { msg: (error as Error).message });
      if (attempt === this.generation && !this.busy) {
        // 与回前台恢复一致：失败时不提示，用户手动连接时照常显示原因。
        this.error = '';
      }
    } finally {
      this.recovering = false;
    }
  }

  private async prepareCore(context: common.UIAbilityContext, generation: number, automatic: boolean): Promise<void> {
    try {
      await this.settingsPending;
      await flushGeoSettings();
      await flushProxySelections(this.filesDir);
      if (generation !== this.coreGeneration || (automatic && !this.foreground)) {
        return;
      }
      const wantResume = this.wantConnected;
      const start = await startCore(context, this.userMode(), this.allowLan,
        (): boolean => generation === this.coreGeneration && (!automatic || this.foreground), !automatic);
      if (generation === this.coreGeneration) {
        // 冷启动打开应用时 wantConnected 为 false，自动连接只认 autoConnect 偏好；
        // 仅当前存活 UI 会话内本就处于连接态、后台扩展被回收时才恢复。
        const shouldResume = !this.recovering && wantResume && this.wantConnected && start.resumeVpn;
        this.applyStatus(start.status, true);
        this.resumeVpn = shouldResume;
        if (shouldResume) {
          this.setWantConnected(true);
        }
      }
    } catch (error) {
      if (generation === this.coreGeneration) {
        const host = await readCoreHostStatus(context);
        if (generation === this.coreGeneration) {
          if (host.state === 'stopped') {
            this.applyStopped();
          } else if (host.status !== undefined) {
            this.applyStatus(host.status);
          } else {
            this.markUnknown((error as Error).message);
          }
          this.error = (error as Error).message;
        }
      }
      throw error as Error;
    }
  }
  async connect(context: common.UIAbilityContext, silent: boolean = false): Promise<void> {
    this.autoConnectPending = false;
    this.resumeVpn = false;
    if (this.busy || this.connected) {
      return;
    }
    if (this.readyPending !== undefined) {
      const waitingGeneration = this.generation;
      await this.readyPending.catch((): void => {});
      if (waitingGeneration !== this.generation || this.busy || this.connected) {
        return;
      }
    }
    const generation = ++this.generation;
    this.setWantConnected(true);
    this.intent = 'started';
    this.error = '';
    this.connectFailed = false;
    this.forward = 'preparing';
    this.state = ConnectionState.Connecting;
    this.events.stop();
    const begin = Date.now();
    const pending = this.performConnect(context, generation, begin, silent);
    this.startPending = pending;
    try {
      await pending;
    } finally {
      if (this.startPending === pending) {
        this.startPending = undefined;
      }
    }
  }

  private async performConnect(context: common.UIAbilityContext, generation: number, begin: number,
    silent: boolean): Promise<void> {
    try {
      await this.ensureReady(context);
      if (generation !== this.generation) {
        return;
      }
      this.state = ConnectionState.Connecting;
      this.intent = 'started';
      this.forward = 'preparing';
      this.events.stop();
      const host = await readCoreHostStatus(context);
      if (host.status === undefined || host.state !== 'running') {
        throw new Error('内核未就绪，请重试');
      }
      const status = await connectVpn(context, host.status,
        (): boolean => generation === this.generation);
      if (generation !== this.generation) {
        return;
      }
      if (status.tunAttached && status.vpnCreated && status.forward === 'running') {
        hilog.info(0x0A11, 'ArkClashBench', 'vpn_tun_confirmed');
      }
      this.applyStatus(status);
      this.connectDuration = Math.max(0, Date.now() - begin);
      logEvent('info', 'connect_done', { ms: this.connectDuration });
    } catch (error) {
      if (generation !== this.generation) {
        return;
      }
      logEvent('warning', 'connect_failed', { ms: Date.now() - begin, msg: (error as Error).message });
      this.setWantConnected(false);
      const host = await readCoreHostStatus(context).catch((): undefined => undefined);
      if (generation !== this.generation) {
        return;
      }
      if (host?.state === 'running' && host.status !== undefined) {
        this.applyStatus(host.status);
      } else if (host?.state === 'stopped') {
        this.applyStopped();
      } else {
        this.markUnknown((error as Error).message);
      }
      this.error = (error as Error).message;
      if (!silent) {
        this.connectFailed = true;
        this.connectFailureId++;
      }
      throw error as Error;
    }
    try {
      this.prefs?.putSync(PREF_CONNECT_DURATION, this.connectDuration);
      await this.prefs?.flush();
    } catch (_error) {
      this.error = '代理已连接，但连接耗时未能保存';
    }
  }

  async disconnect(context: common.UIAbilityContext): Promise<void> {
    this.autoConnectPending = false;
    this.resumeVpn = false;
    if (this.state === ConnectionState.Disconnecting) {
      throw new Error('代理正在停止，请稍后重试');
    }
    const generation = ++this.generation;
    this.setWantConnected(false);
    this.intent = 'stopped';
    this.error = '';
    this.connectFailed = false;
    this.state = ConnectionState.Disconnecting;
    this.events.stop();
    const pending = this.startPending;
    let failure: Error | undefined = undefined;
    try {
      await this.readyPending?.catch((): void => {});
      const host = await readCoreHostStatus(context);
      if (generation !== this.generation) {
        return;
      }
      if (host.state === 'running' && host.status !== undefined) {
        try {
          const status = await disconnectVpn(context, host.status,
            (): boolean => generation === this.generation);
          if (generation === this.generation) {
            this.applyStatus(status);
          }
        } catch (error) {
          const message = (error as Error).message;
          // Go 内核的 cleanupFailure / tunCloseAttempted 在本进程生命周期内永久锁存，
          // 同宿主重试 vpn/disconnect 永远返回 vpn_detach_failed；已处于 failed 清理态再次失败同理，
          // 唯一可靠恢复路径是升级停止扩展进程，让系统回收全部句柄。
          const unrecoverable = generation === this.generation &&
            (host.status.forward === 'failed' || message.includes('vpn_detach_failed') ||
              message.includes('vpn_destroy_failed'));
          if (!unrecoverable) {
            throw error as Error;
          }
          hilog.warn(0x0A11, 'ArkClashBench', 'vpn_disconnect_escalate_stop %{public}s', message);
          logEvent('warning', 'disconnect_escalate_stop', { msg: message });
          ++this.coreGeneration;
          await clearRuntimeIntent(context.filesDir).catch((): void => {});
          await stopCore(context);
        }
      } else if (host.state === 'unknown') {
        ++this.coreGeneration;
        await clearRuntimeIntent(context.filesDir).catch((): void => {});
        await stopCore(context);
      } else {
        await clearRuntimeIntent(context.filesDir).catch((): void => {});
      }
    } catch (error) {
      failure = error as Error;
    }
    // 取消期间系统可能晚于第一次 stop 才创建扩展，必须等启动代次收尾后重新取证。
    await pending?.catch((): void => {});
    const host = await readCoreHostStatus(context).catch((): undefined => undefined);
    if (generation !== this.generation) {
      return;
    }
    if (failure === undefined && host?.state === 'running' && host.status !== undefined &&
      host.status.forward === 'stopped' && !host.status.vpnCreated &&
      !host.status.tunAttached && !host.status.listenersOpen) {
      this.applyStatus(host.status);
      return;
    }
    if (host?.state === 'stopped') {
      this.applyStopped();
      return;
    }
    const error = failure ?? new Error('尚未确认代理已停止，请重试');
    if (host?.state === 'running' && host.status !== undefined) {
      this.applyStatus(host.status);
      this.error = error.message;
    } else {
      this.markUnknown(error.message);
    }
    throw error;
  }

  async recheck(context: common.UIAbilityContext): Promise<boolean> {
    if (this.busy) {
      throw new Error('代理状态正在切换，请稍后重试');
    }
    if (this.recheckPending !== undefined) {
      return this.recheckPending;
    }
    const pending = this.performRecheck(context);
    this.recheckPending = pending;
    try {
      return await pending;
    } finally {
      if (this.recheckPending === pending) {
        this.recheckPending = undefined;
      }
    }
  }

  private async performRecheck(context: common.UIAbilityContext): Promise<boolean> {
    const generation = this.generation;
    try {
      if (this.readyPending !== undefined) {
        await this.readyPending.catch((): void => {});
        if (generation !== this.generation || this.busy) {
          throw new Error('代理状态已变化，请重试');
        }
      }
      const host = await readCoreHostStatus(context);
      if (generation !== this.generation || this.busy) {
        throw new Error('代理状态已变化，请重试');
      }
      if (host.state === 'unknown') {
        throw new Error('尚未确认代理状态，请重试');
      }
      if (host.state === 'running' && host.status !== undefined) {
        this.applyStatus(host.status);
      } else {
        if (this.wantConnected) {
          const interrupted = await hostInterrupted(context.filesDir);
          if (generation !== this.generation || this.busy) {
            throw new Error('代理状态已变化，请重试');
          }
          if (!interrupted) {
            this.setWantConnected(false);
          }
        }
        this.applyStopped();
      }
      return this.hostState === 'running';
    } catch (error) {
      if (generation === this.generation && !this.busy) {
        this.markUnknown((error as Error).message);
      }
      throw error as Error;
    }
  }

  private async receiveStatus(status: RuntimeStatus): Promise<void> {
    const generation = this.generation;
    let unconfirmed = false;
    try {
      unconfirmed = !status.running && await runtimeMayBeActive(this.filesDir);
    } catch (_error) {
      unconfirmed = true;
    }
    if (generation !== this.generation || this.busy) {
      return;
    }
    if (unconfirmed) {
      this.markUnknown('尚未确认代理状态，请重试');
    } else if (status.running) {
      this.applyStatus(status);
    } else {
      this.applyStopped();
    }
  }

  // 宿主状态只在变化时记一条，回前台的重复校验不产生事件。
  private noteHostState(next: CoreHostState, reason: string): void {
    if (this.hostState === next) {
      return;
    }
    logEvent(next === 'unknown' ? 'warning' : 'info', 'host_state',
      { msg: reason, kv: { 'from': this.hostState, 'to': next } });
  }

  private markUnknown(message: string): void {
    this.noteHostState('unknown', message);
    this.hostState = 'unknown';
    this.coreReady = false;
    this.state = ConnectionState.Disconnected;
    this.forward = 'failed';
    this.error = message;
    this.invalidateRoute();
    this.syncEvents();
  }

  private applyStopped(): void {
    const wasStopped = this.hostState === 'stopped' && !this.coreReady && this.state === ConnectionState.Disconnected &&
      this.forward === 'stopped' && !this.listenersOpen && !this.tunAttached && !this.vpnCreated;
    this.noteHostState('stopped', '');
    this.hostState = 'stopped';
    this.coreReady = false;
    this.state = ConnectionState.Disconnected;
    this.intent = 'stopped';
    this.forward = 'stopped';
    this.connectedAt = 0;
    this.configRevision = 0;
    this.activeCoreProfile = '';
    this.listenersOpen = false;
    this.skippedMixedPort = 0;
    this.tunAttached = false;
    this.vpnCreated = false;
    this.error = '';
    if (!wasStopped || this.routeRevision === '') {
      traffic.reset();
      this.invalidateRoute();
    }
    this.syncEvents();
    this.syncDiagnosticsCapture();
  }

  // holdSwitching：连接途中确认内核就绪时只更新运行事实，不能把「连接中」改回已断开，否则界面会闪一下未连接。
  private applyStatus(status: RuntimeStatus, holdSwitching: boolean = false): void {
    if (status.bootId === this.bootId && status.revision < this.revision) {
      return;
    }
    // 连接和断开途中的中间状态不代表用户意图；下面改写 state 前先记下。
    const switching = this.busy;
    const hold = holdSwitching && switching;
    this.bootId = status.bootId;
    this.revision = status.revision;
    this.configRevision = status.configRevision;
    this.activeCoreProfile = status.profile;
    this.coreVersion = status.version;
    this.noteHostState(status.running ? 'running' : 'stopped', '');
    this.hostState = status.running ? 'running' : 'stopped';
    this.coreReady = status.running;
    this.vpnCreated = status.vpnCreated;
    const prevForward = this.forward;
    if (!hold) {
      this.intent = status.intent;
      this.forward = status.forward;
      if (prevForward !== status.forward && (status.forward === 'failed' || status.forward === 'interrupted')) {
        if (status.forward === 'interrupted') {
          this.error = '';
        }
        this.connectFailureId++;
        this.backgroundConnectFailureId++;
      }
    }
    this.sessionMode = status.sessionMode;
    this.panelOpen = status.panelOpen === true;
    this.panelAddress = status.panelAddress ?? '';
    this.panelAddressFromProfile = status.panelAddressFromProfile === true;
    this.panelSecretFromProfile = status.panelSecretFromProfile === true;
    this.listenersOpen = status.listenersOpen;
    this.skippedMixedPort = status.skippedMixedPort ?? 0;
    this.tunAttached = status.tunAttached;
    this.connectedAt = status.startedAt;
    if (status.mode === 'rule' || status.mode === 'global' || status.mode === 'direct') {
      this.mode = status.mode;
    }
    if (!hold) {
      this.state = status.running && status.forward === 'running' && status.vpnCreated &&
        status.tunAttached ? ConnectionState.Connected : ConnectionState.Disconnected;
    }
    if (this.state === ConnectionState.Connected) {
      this.connectFailed = false;
    }
    this.routeRevision = `${this.bootId}/${this.revision}/${this.routeEpoch}`;
    if (status.running && !switching && !this.recovering) {
      this.setWantConnected(status.intent === 'started');
    }
    if (status.running && this.context !== undefined) {
      vpnHostBinding.bind(this.context, status.bootId);
    }
    this.syncEvents();
    this.syncDiagnosticsCapture();
  }

  private userMode(): string {
    return (this.prefs?.getSync(PREF_MODE, '') as string | undefined) ?? '';
  }

  private requireKnownHost(): void {
    if (this.hostState === 'unknown') {
      throw new Error('尚未确认代理状态，请重试');
    }
  }

  async changeMode(mode: OutboundMode): Promise<void> {
    if (mode === this.mode && !this.modePending) {
      return;
    }
    const generation = ++this.modeGeneration;
    this.modePending = true;
    this.modeError = '';
    const work = this.settingsPending.catch((): void => {}).then(async (): Promise<void> => {
      this.requireKnownHost();
      this.prefs?.putSync(PREF_MODE, mode);
      await this.prefs?.flush();
      this.requireKnownHost();
      if (this.hostState === 'running') {
        await updateRuntimeOptions(this.filesDir, mode, this.allowLan);
        await setMode(this.filesDir, mode);
      }
      if (generation === this.modeGeneration) {
        this.mode = mode;
        this.invalidateRoute();
      }
    });
    this.settingsPending = work;
    try {
      await work;
    } catch (error) {
      if (generation === this.modeGeneration) {
        this.modeError = '出站模式未能应用，请重试';
        this.error = this.modeError;
      }
      throw error as Error;
    } finally {
      if (generation === this.modeGeneration) {
        this.modePending = false;
      }
    }
  }

  async changeAllowLan(allow: boolean): Promise<void> {
    const work = this.settingsPending.catch((): void => {}).then(async (): Promise<void> => {
      this.requireKnownHost();
      this.prefs?.putSync(PREF_ALLOW_LAN, allow);
      await this.prefs?.flush();
      this.requireKnownHost();
      if (this.hostState === 'running') {
        await updateRuntimeOptions(this.filesDir, this.userMode(), allow);
        await setAllowLan(this.filesDir, allow);
      }
      this.allowLan = allow;
    });
    this.settingsPending = work;
    try {
      await work;
    } catch (error) {
      this.error = '局域网代理设置未能应用，请重试';
      throw error as Error;
    }
  }

  private syncEvents(): void {
    backgroundKeep.setTunnelConnected(this.connected, this.bootId, this.connectedAt);
    if (this.foreground && !this.busy && this.coreReady) {
      this.events.start(this.filesDir);
    } else {
      this.events.stop();
    }
  }

  private syncDiagnosticsCapture(): void {
    if (!this.diagnosticsReceiverMounted || this.hostState === 'stopped' ||
      this.diagnosticsBootId !== this.bootId) {
      this.diagnosticsCapture?.stop();
      this.diagnosticsCapture = undefined;
      this.diagnosticsBootId = '';
    }
    // 失去状态查询不代表内核或已有租约已失效；只凭认证状态开始订阅。
    if (!this.diagnosticsReceiverMounted || !this.coreReady || this.hostState !== 'running' || this.bootId === '') {
      return;
    }
    if (this.diagnosticsCapture === undefined) {
      const path = `/arkclash/diagnostics/capture?expectedBootId=${encodeURIComponent(this.bootId)}`;
      this.diagnosticsCapture = new ControllerSocket(path, (): void => {}, undefined, 'ready');
      this.diagnosticsBootId = this.bootId;
    }
    this.diagnosticsCapture.start(this.filesDir);
  }

  private invalidateRoute(): void {
    ++this.routeEpoch;
    this.routeRevision = `${this.bootId}/${this.revision}/${this.routeEpoch}`;
  }

  private sortedBearers(bearers: number[] | undefined): string {
    return (bearers ?? []).slice().sort((a: number, b: number): number => a - b).join(',');
  }

  private scheduleNetworkCheck(): void {
    if (!this.foreground) {
      return;
    }
    if (this.netCheckRunning) {
      this.netCheckQueued = true;
      return;
    }
    this.checkDefaultNetwork(this.netCheckGeneration).catch((): void => {});
  }

  // 系统默认网络本身不含 VPN；多网并发（Wi-Fi + 双 5G + VPN）回前台重放回调时只比较默认外网是否真变化。
  private async checkDefaultNetwork(generation: number): Promise<void> {
    this.netCheckRunning = true;
    try {
      while (this.foreground && generation === this.netCheckGeneration) {
        this.netCheckQueued = false;
        let netId = 0;
        let bearers = '';
        let isVpn = false;
        try {
          const handle = await networkConnection.getDefaultNet();
          netId = handle?.netId ?? 0;
          if (netId > 0) {
            const cap = await networkConnection.getNetCapabilities(handle);
            const rawBearers = cap?.bearerTypes ?? [];
            isVpn = rawBearers.includes(networkConnection.NetBearType.BEARER_VPN);
            bearers = this.sortedBearers(rawBearers);
          }
        } catch (_error) {
          if (!this.netCheckQueued) {
            break;
          }
          continue;
        }
        if (!this.foreground || generation !== this.netCheckGeneration) {
          return;
        }
        // VPN 建立/回收瞬间默认网络回调可能短暂返回 BEARER_VPN，不视为底层物理网络切换。
        if (isVpn) {
          if (!this.netCheckQueued) {
            break;
          }
          continue;
        }
        if (this.defaultNetId === -1) {
          this.defaultNetId = netId;
          this.defaultNetBearers = bearers;
        } else if (netId !== this.defaultNetId || bearers !== this.defaultNetBearers) {
          this.defaultNetId = netId;
          this.defaultNetBearers = bearers;
          this.invalidateRoute();
        }
        if (!this.netCheckQueued) {
          break;
        }
      }
    } finally {
      if (generation === this.netCheckGeneration) {
        this.netCheckRunning = false;
      }
    }
  }

  private watchNetwork(): void {
    if (this.network !== undefined) {
      return;
    }
    this.scheduleNetworkCheck();
    const observer = networkConnection.createNetConnection();
    this.network = observer;
    const check = (): void => {
      if (this.foreground && this.network === observer) {
        this.scheduleNetworkCheck();
      }
    };
    observer.on('netAvailable', check);
    observer.on('netLost', check);
    observer.on('netUnavailable', check);
    observer.on('netCapabilitiesChange', (info: networkConnection.NetCapabilityInfo): void => {
      if (!this.foreground || this.network !== observer) {
        return;
      }
      const bearerTypes = info?.netCap?.bearerTypes ?? [];
      if (bearerTypes.includes(networkConnection.NetBearType.BEARER_VPN)) {
        return;
      }
      const netId = info?.netHandle?.netId ?? 0;
      const bearers = this.sortedBearers(bearerTypes);
      if (this.defaultNetId > 0 && netId === this.defaultNetId && bearers === this.defaultNetBearers) {
        return;
      }
      this.scheduleNetworkCheck();
    });
    observer.register((error: BusinessError): void => {
      if (error) {
        if (this.network === observer) {
          this.network = undefined;
        }
        return;
      }
      if (this.network !== observer || !this.foreground) {
        observer.unregister((): void => {});
      } else {
        this.networkRegistered = true;
      }
    });
  }
}

export const connection: Connection = new Connection();
