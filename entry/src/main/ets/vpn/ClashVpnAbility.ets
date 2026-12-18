// VPN 扩展持有内核与 TUN；系统销毁扩展后不承诺继续运行。
import { refreshDueScripts } from './ScriptUpdates';
import { AbilityConstant, Want } from '@kit.AbilityKit';
import { process } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { connection as networkConnection, vpnExtension, VpnExtensionAbility } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import core from 'libarkclash.so';
import { flushEventLog, initEventLog, logEvent } from '../shared/EventLog';
import { hasFile } from '../shared/Files';
import { hasTrafficAppPermission } from '../shared/TrafficAppPermission';
import { newId, ProfileRecord, readList, readListAsync, validProfileId, withProfileStorage,
  yamlPath } from '../shared/profiles/Store';
import { UpdateEnv, UpdateScheduler } from '../shared/profiles/Updater';
import { rpc } from '@kit.IPCKit';
import { beginRuntimeInstance, clearCoreStartupStage, CONTROLLER_ADDRESS, HOST_BINDING_PARAM, readRuntime,
  RuntimeConfig, writeCoreError, writeCoreStartupStage, writeRuntime, writeRuntimeStopped } from '../shared/Runtime';
import {
  normalizeVpnNetworkSettings, TUN_IPV4, TUN_IPV4_DNS, TUN_IPV6, TUN_IPV6_DNS, VpnNetworkSettings, VpnRoutePrefix,
  vpnRoutePrefixes
} from '../shared/VpnNetwork';
import { serveCommands, VpnCommandError } from './Commands';
import { installGeoData } from './GeoData';
import { KernelDownloader } from './KernelDownloader';
import { emitUpdated } from './ProfileCommands';
import { ProxyHealthAlert, ProxyHealthSignal } from './ProxyHealthAlert';
import { SpeedRequest } from '../shared/NotificationSpeed';
import { SpeedNotification } from './SpeedNotification';
import { readTunnelState, TunnelMonitor } from './TunnelMonitor';

const DOMAIN = 0x0A11;
const TAG = 'ClashVpnAbility';

const FAMILY_IPV4 = 1;
const FAMILY_IPV6 = 2;
// 鸿蒙 NetworkVpnService 错误码（@ohos.net.vpnExtension.d.ts）：2203002 为已有激活 VPN，2200002 在非创建者 destroy 时返回。
const VPN_ERROR_OPERATION_FAILED = 2200002;
const VPN_ERROR_ALREADY_EXISTS = 2203002;
const TUN_RECOVERY_COOLDOWN_MS = 60 * 1000;
// 内核就绪后再补齐其他配置的 rule-provider，不和启动抢资源。
const PREFETCH_DELAY_MS = 10000;
// UI 发出停止后最多等 5 秒确认宿主退出（CoreClient.stopRuntimeResources）。清理超过这个时间多半卡在
// 内核调用上：Go 的 Start 持有生命周期锁时 core.stop 也会一直等，只能结束进程让系统回收 fd、端口和 VPN。
const DESTROY_WATCHDOG_MS = 3000;
// 退出前留给事件日志写盘的时间。
const EXIT_FLUSH_MS = 300;
const LOW_MEMORY_LEVELS: AbilityConstant.MemoryLevel[] = [
  AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW, AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL,
  AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_LOW, AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_CRITICAL
];

// 和 core/internal/config/options.go 的 StartOptions 一致。
interface CoreOptions {
  homeDir: string;
  configPath: string;
  controller: string;
  secret: string;
  profile: string;
  mode: string;
  allowLan?: boolean;
  trafficAppAttribution: boolean;
  trace: string; // 诊断关联号，内核只写进落盘事件日志
}

interface VpnOperationRequest {
  bootId: string;
  operationId: string;
  profile?: string;
  configRevision?: number;
}

interface VpnNativeStatus {
  startedAt: number;
  running: boolean;
  bootId: string;
  profile: string;
  configRevision: number;
  intent: string;
  forward: string;
  tunAttached: boolean;
  listenersOpen: boolean;
  vpnCreated: boolean;
}

interface TunFault {
  bootId: string;
  startedAt: number;
  reason: 'read' | 'write' | 'unavailable';
}

interface VpnQueuedOperation {
  name: string;
  request: VpnOperationRequest;
  generation: number;
  pending?: Promise<Object>;
}

type VpnIntent = 'started' | 'stopped';

class HostBinding extends rpc.RemoteObject {
  constructor() {
    super('arkclash.vpn.host');
  }
}

interface VpnCleanupResult {
  errors: string[];
  canceled?: VpnCommandError;
}

class PlatformVpnError extends Error {
  readonly code: number;
  readonly commandError: VpnCommandError;

  constructor(message: string, code: number, commandError: VpnCommandError) {
    super(message);
    this.code = code;
    this.commandError = commandError;
  }
}

export default class ClashVpnAbility extends VpnExtensionAbility {
  private connection?: vpnExtension.VpnConnection;
  private scheduler?: UpdateScheduler;
  private prefetchTimer: number = -1;
  private stopped: boolean = false;
  private generation: number = 1;
  private startup?: Promise<void>;
  private cleanupPending?: Promise<void>;
  private operationQueue: Promise<void> = Promise.resolve();
  private latestOperation?: VpnQueuedOperation;
  private coreTouched: boolean = false;
  private nativeInitialized: boolean = false;
  private vpnCreated: boolean = false;
  private tunnelMonitor?: TunnelMonitor;
  private proxyAlert: ProxyHealthAlert = new ProxyHealthAlert();
  private speed: SpeedNotification = new SpeedNotification();
  private showSpeed: boolean = false;
  private nextTunnelRecoveryAt: number = 0;
  private tunnelStartedAt: number = 0;
  // create 拒绝也必须尝试 destroy，不能把没有 fd 当作平台已释放的证据。
  private platformNeedsCleanup: boolean = false;
  private runtimeSecret: string = '';
  private runtimeInstance: string = newId('vpn.');
  private bootId: string = '';
  private environmentCallbackId?: number;
  private reclaimingMemory: boolean = false;
  private createdAt: number = Date.now();
  private run: string = '';
  private stage: string = 'created';
  private cleanupStep: string = '';
  private exiting: boolean = false;
  private startupSettled: boolean = false;

  onCreate(want: Want): void {
    initEventLog(this.context.filesDir, 'vpn');
    const binding = want.parameters?.[HOST_BINDING_PARAM] === true;
    logEvent('info', 'vpn_create', { kv: { 'binding': binding } });
    if (binding) {
      // 绑定只用于已在运行的宿主；宿主恰好退出时系统可能借绑定重新拉起扩展，这里直接退出，不写实例和回执。
      hilog.warn(DOMAIN, TAG, 'created by host binding, stopping');
      this.invalidateHost();
      vpnExtension.stopVpnExtensionAbility({
        bundleName: this.context.applicationInfo.name, abilityName: 'ClashVpnAbility'
      }).catch((): void => {
        hilog.error(DOMAIN, TAG, 'binding-created host stop failed');
      });
      return;
    }
    const generation = this.generation;
    this.startup = this.start(generation);
    this.startup.then((): void => {
      this.startupSettled = true;
    }, (): void => {
      this.startupSettled = true;
    });
    this.startup.catch((error: Error): void => {
      if (this.stopped) {
        return;
      }
      hilog.error(DOMAIN, TAG, 'start failed');
      logEvent('error', 'vpn_start_failed', { run: this.run, ms: Date.now() - this.createdAt,
        msg: error.message, kv: { 'stage': this.stage } });
      writeCoreError(this.context.filesDir, error.message);
      this.invalidateHost();
      this.cleanup().then(async (): Promise<void> => {
        await vpnExtension.stopVpnExtensionAbility({
          bundleName: this.context.applicationInfo.name, abilityName: 'ClashVpnAbility'
        });
      }).catch((cleanupError: Error): void => {
        hilog.error(DOMAIN, TAG, 'startup cleanup failed');
        // 没有停止回执的残留进程会让界面一直无法确认宿主状态，只能退出进程交给系统回收。
        this.exitProcess('startup_cleanup_failed', cleanupError.message);
      });
    });
  }

  // 系统按绑定方中最好的回收优先级加 100 计算本进程的优先级，没有绑定时固定为 500，
  // 先于普通后台应用被回收。绑定不承载业务调用，业务仍走 controller（ADR-0038）。
  onConnect(_want: Want): rpc.RemoteObject {
    this.tunnelMonitor?.check();
    return new HostBinding();
  }

  onDisconnect(_want: Want): void {}

  onDestroy(): void {
    const startupPending = this.startup !== undefined && !this.startupSettled;
    this.invalidateHost();
    logEvent('info', 'vpn_destroy', { run: this.run, kv: { 'stage': this.stage, 'startupPending': startupPending } });
    const begin = Date.now();
    const watchdog = setTimeout((): void => {
      this.exitProcess('cleanup_timeout', '');
    }, DESTROY_WATCHDOG_MS);
    this.cleanup().then((): void => {
      clearTimeout(watchdog);
      logEvent('info', 'vpn_cleanup_done', { run: this.run, ms: Date.now() - begin,
        kv: { 'receipt': this.runtimeSecret !== '' } });
    }, (error: Error): void => {
      clearTimeout(watchdog);
      hilog.error(DOMAIN, TAG, 'resource cleanup incomplete');
      this.exitProcess('cleanup_failed', error.message);
    });
  }

  /**
   * 扩展已销毁但资源释放不了：不写停止回执，直接结束本进程。系统随进程回收 TUN fd、controller 端口和 VPN，
   * 界面凭「除自己外没有本应用进程」确认已停止（ADR-0013），不会一直停在无法确认的状态。
   */
  private exitProcess(reason: string, message: string): void {
    if (this.exiting) {
      return;
    }
    this.exiting = true;
    hilog.error(DOMAIN, TAG, 'exiting host process: %{public}s', reason);
    logEvent('error', 'vpn_exit', { run: this.run, msg: message,
      kv: { 'reason': reason, 'stage': this.stage, 'step': this.cleanupStep } });
    const exit = (): void => {
      new process.ProcessManager().exit(0);
    };
    const timer = setTimeout(exit, EXIT_FLUSH_MS);
    Promise.all<void>([this.clearDestroyIntent(), flushEventLog()]).then((): void => {
      clearTimeout(timer);
      exit();
    }, (): void => {
      clearTimeout(timer);
      exit();
    });
  }

  // onDestroy 代表系统或用户正式停止扩展（含系统设置断开、其他 VPN 接管），
  // 即使后续资源释放报错或超时不能写停止回执，也须清除本实例的 started 意图，避免存活 UI 误判为崩溃重连。
  private async clearDestroyIntent(): Promise<void> {
    if (this.runtimeSecret === '') {
      return;
    }
    const filesDir = this.context.filesDir;
    const secret = this.runtimeSecret;
    try {
      await withProfileStorage<void>(filesDir, async (): Promise<void> => {
        const runtime = await readRuntime(filesDir);
        if (runtime === undefined || runtime.secret !== secret || runtime.vpnIntent === 'stopped') {
          return;
        }
        runtime.vpnIntent = 'stopped';
        runtime.vpnOperation = newId('vpn.');
        await writeRuntime(filesDir, runtime);
      });
    } catch (_error) {
      // 销毁阶段写盘失败不阻塞资源回收或看门狗退出。
    }
  }

  private invalidateHost(): void {
    this.stopped = true;
    this.proxyAlert.stop();
    this.stopTunnelMonitor();
    ++this.generation;
    clearTimeout(this.prefetchTimer);
    this.scheduler?.stop(true);
  }

  private checkGeneration(generation: number): void {
    if (this.stopped || generation !== this.generation) {
      throw new VpnCommandError(409, 'canceled');
    }
  }

  private cleanup(): Promise<void> {
    if (this.cleanupPending === undefined) {
      const pending = this.releaseResources();
      this.cleanupPending = pending;
      pending.catch((): void => {
        if (this.cleanupPending === pending) {
          this.cleanupPending = undefined;
        }
      });
    }
    return this.cleanupPending;
  }

  private async releaseResources(): Promise<void> {
    this.cleanupStep = 'memory_listener';
    if (this.environmentCallbackId !== undefined) {
      try {
        await this.context.getApplicationContext().off('environment', this.environmentCallbackId);
      } catch (_error) {
        hilog.warn(DOMAIN, TAG, 'memory pressure listener removal failed');
      }
      this.environmentCallbackId = undefined;
    }
    this.cleanupStep = 'await_startup';
    await this.startup?.catch((): void => {});
    this.cleanupStep = 'await_operation';
    await this.operationQueue;
    clearTimeout(this.prefetchTimer);
    this.scheduler?.stop(true);
    this.cleanupStep = 'forwarding';
    const result = await this.cleanupForwarding(undefined, true);
    this.cleanupStep = 'core_stop';
    if (this.coreTouched) {
      try {
        const stopping: Promise<void> = core.stop();
        await stopping;
        this.coreTouched = false;
      } catch (_error) {
        result.errors.push('core_stop_failed');
      }
    }
    this.cleanupStep = 'verify';
    if (this.nativeInitialized) {
      try {
        const status = await this.nativeStatus();
        if (status.running || status.tunAttached || status.listenersOpen || status.vpnCreated) {
          result.errors.push('vpn_cleanup_incomplete');
        }
      } catch (_error) {
        result.errors.push('vpn_state_failed');
      }
    }
    if (this.vpnCreated || this.platformNeedsCleanup) {
      result.errors.push('vpn_cleanup_incomplete');
    }
    if (result.errors.length !== 0) {
      throw new VpnCommandError(500, result.errors.join(';'));
    }
    this.connection = undefined;
    this.cleanupStep = 'receipt';
    if (this.runtimeSecret !== '') {
      await writeRuntimeStopped(this.context.filesDir, this.runtimeSecret, this.runtimeInstance);
    }
    this.cleanupStep = 'done';
  }

  private watchMemoryPressure(): void {
    try {
      this.environmentCallbackId = this.context.getApplicationContext().on('environment', {
        onConfigurationUpdated: (): void => {},
        onMemoryLevel: (level: AbilityConstant.MemoryLevel): void => {
          if (LOW_MEMORY_LEVELS.includes(level)) {
            this.reclaimMemory(level);
          }
        }
      });
    } catch (_error) {
      hilog.warn(DOMAIN, TAG, 'memory pressure listener unavailable');
    }
  }

  private async reclaimMemory(level?: AbilityConstant.MemoryLevel): Promise<void> {
    if (this.stopped || this.reclaimingMemory) {
      return;
    }
    this.reclaimingMemory = true;
    try {
      const reclaim: Promise<boolean> = core.reclaimMemory();
      if (await reclaim) {
        if (level === undefined) {
          hilog.info(DOMAIN, TAG, 'reclaimed idle heap after warmup');
        } else {
          hilog.info(DOMAIN, TAG, 'handled memory pressure level %{public}d', level);
          logEvent('warning', 'vpn_memory_pressure', { run: this.run, kv: { 'level': level as number } });
        }
      }
    } catch (_error) {
      hilog.warn(DOMAIN, TAG, 'heap reclaim failed');
    } finally {
      this.reclaimingMemory = false;
    }
  }

  private async start(generation: number): Promise<void> {
    const filesDir = this.context.filesDir;
    const runtime = await withProfileStorage<RuntimeConfig>(filesDir, async (): Promise<RuntimeConfig> => {
      const saved = await readRuntime(filesDir);
      this.checkGeneration(generation);
      if (saved === undefined || typeof saved.secret !== 'string' || saved.secret === '') {
        throw new Error('runtime.json missing, start the core from the app');
      }
      this.run = saved.attempt ?? '';
      this.runtimeSecret = saved.secret;
      await beginRuntimeInstance(filesDir, this.runtimeSecret, this.runtimeInstance);
      this.checkGeneration(generation);
      saved.vpnIntent = 'stopped';
      saved.vpnOperation = newId('vpn.');
      await writeRuntime(filesDir, saved);
      this.checkGeneration(generation);
      return saved;
    });
    this.checkGeneration(generation);
    await this.enterStage('profile_check');
    this.checkGeneration(generation);
    // 用哪份配置以列表为准，空选择只预热内核；损坏的已选配置不能降级为空配置。
    const profile = (await readListAsync(filesDir)).current;
    this.checkGeneration(generation);
    if (profile !== '' && !hasFile(yamlPath(filesDir, profile))) {
      throw new Error('selected profile is missing');
    }
    await this.enterStage('geo_install');
    this.checkGeneration(generation);
    await installGeoData(this.context, filesDir);
    this.checkGeneration(generation);

    await this.enterStage('protect_net');
    this.checkGeneration(generation);
    const connection = vpnExtension.createVpnConnection(this.context);
    this.connection = connection;
    // ArkTS/libc 的出站用进程保护；Go 的 socket 在 core/socket.go 单独绑定物理网络。
    await connection.protectProcessNet();
    this.checkGeneration(generation);

    const trafficAppAttribution = await hasTrafficAppPermission();
    this.checkGeneration(generation);
    const options: CoreOptions = {
      homeDir: filesDir,
      configPath: profile === '' ? '' : yamlPath(filesDir, profile),
      controller: CONTROLLER_ADDRESS,
      secret: runtime.secret,
      profile: profile,
      mode: runtime.mode,
      allowLan: runtime.allowLan,
      trafficAppAttribution: trafficAppAttribution,
      trace: this.run
    };
    const env: UpdateEnv = {
      filesDir: filesDir,
      eligible: (): boolean => !this.stopped && generation === this.generation,
      downloader: new KernelDownloader(filesDir),
      running: () => core.runningProfile(),
      reload: (path: string, id: string, expectedProfile?: string): Promise<void> => {
        return core.reload(path, id, expectedProfile);
      },
      updateResources: (eligible: () => boolean): Promise<void> => refreshDueScripts(filesDir, eligible),
      prefetch: (path: string) => {
        this.prefetch(path).catch(() => {});
      }
    };
    const scheduler = new UpdateScheduler(env, emitUpdated);
    this.scheduler = scheduler;
    serveCommands(scheduler, env, (name: string, body: string): Promise<Object> => {
      return this.handleVpnCommand(name, body);
    });
    this.checkGeneration(generation);
    this.coreTouched = true;
    this.nativeInitialized = true;
    this.watchMemoryPressure();
    await this.enterStage('core_start');
    this.checkGeneration(generation);
    const starting: Promise<void> = core.start(JSON.stringify(options));
    await starting;
    this.checkGeneration(generation);
    await this.enterStage('core_status');
    this.checkGeneration(generation);
    const status = await this.nativeStatus();
    this.checkGeneration(generation);
    if (!status.running || status.bootId === '' || status.tunAttached || status.listenersOpen || status.vpnCreated) {
      throw new Error('core warmup failed');
    }
    this.bootId = status.bootId;
    this.stage = 'ready';
    clearCoreStartupStage(filesDir).catch((): void => {});
    logEvent('info', 'vpn_core_ready', { run: this.run, ms: Date.now() - this.createdAt,
      kv: { 'boot': status.bootId.slice(0, 8), 'profile': status.profile !== '' } });
    hilog.info(DOMAIN, TAG, 'core started without VPN');
    scheduler.start();
    this.prefetchTimer = setTimeout(() => {
      this.prefetchOthers(filesDir).catch(() => {});
    }, PREFETCH_DELAY_MS);
  }

  /** 阶段文件供界面在启动超时时报出卡在哪一步；事件日志保留每一步的耗时。 */
  private async enterStage(stage: string): Promise<void> {
    this.stage = stage;
    logEvent('info', 'vpn_stage', { run: this.run, ms: Date.now() - this.createdAt, kv: { 'stage': stage } });
    await writeCoreStartupStage(this.context.filesDir, this.runtimeSecret, stage);
  }

  private nativeStatus(): Promise<VpnNativeStatus> {
    return core.runtimeStatus().then((body: string): VpnNativeStatus => JSON.parse(body) as VpnNativeStatus);
  }

  private async checkRequest(request: VpnOperationRequest, intent: VpnIntent,
    generation: number): Promise<RuntimeConfig> {
    this.checkGeneration(generation);
    let runtime: RuntimeConfig | undefined = undefined;
    try {
      runtime = await readRuntime(this.context.filesDir);
    } catch (_error) {
      this.checkGeneration(generation);
      throw new VpnCommandError(409, 'conflict');
    }
    this.checkGeneration(generation);
    if (runtime === undefined || runtime.secret !== this.runtimeSecret || request.bootId !== this.bootId ||
      runtime.vpnOperation !== request.operationId || runtime.vpnIntent !== intent) {
      throw new VpnCommandError(409, 'conflict');
    }
    return runtime;
  }

  private async checkOperation(operation: VpnQueuedOperation,
    intent: VpnIntent = operation.name === 'connect' ? 'started' : 'stopped'): Promise<RuntimeConfig> {
    if (this.latestOperation !== operation) {
      throw new VpnCommandError(409, 'conflict');
    }
    const runtime = await this.checkRequest(operation.request, intent, operation.generation);
    if (this.latestOperation !== operation) {
      throw new VpnCommandError(409, 'conflict');
    }
    return runtime;
  }

  private async handleVpnCommand(name: string, body: string): Promise<Object> {
    if (name === 'speed') {
      const request = JSON.parse(body) as SpeedRequest;
      if (this.stopped || this.tunnelMonitor === undefined || request.bootId !== this.bootId ||
        request.startedAt !== this.tunnelStartedAt || typeof request.enabled !== 'boolean') {
        throw new VpnCommandError(409, 'conflict');
      }
      this.showSpeed = request.enabled;
      if (request.enabled) { this.speed.start(this.context); } else { await this.speed.stop(); }
      const reply: Record<string, boolean> = {};
      return reply;
    }
    if (name === 'proxy-health') {
      const signal = JSON.parse(body) as ProxyHealthSignal;
      if (!this.stopped && signal.bootId === this.bootId) {
        this.proxyAlert.update(this.context, signal);
      }
      const reply: Record<string, boolean> = {};
      return reply;
    }
    if (name === 'stalled') {
      // 仅由当前内核的内部命令桥发送。立即应答，不能让内核等着自己被拆除。
      const fault = JSON.parse(body) as TunFault;
      const monitor = this.tunnelMonitor;
      const reply: Record<string, boolean> = {};
      if (fault.bootId !== this.bootId || this.stopped) { return reply; }
      if (fault.reason === 'unavailable') {
        logEvent('warning', 'vpn_read_watch_unavailable', { run: this.run });
      } else if (monitor !== undefined && fault.startedAt === this.tunnelStartedAt &&
        (fault.reason === 'read' || fault.reason === 'write')) {
        this.tunnelLost(monitor, true, fault.reason);
      }
      return reply;
    }
    if (name !== 'connect' && name !== 'disconnect') {
      throw new VpnCommandError(400, 'unsupported_input');
    }
    const request = JSON.parse(body) as VpnOperationRequest;
    if (typeof request.bootId !== 'string' || request.bootId === '' ||
      typeof request.operationId !== 'string' || request.operationId === '' ||
      name === 'connect' && (typeof request.profile !== 'string' || !validProfileId(request.profile) ||
        typeof request.configRevision !== 'number' || !Number.isSafeInteger(request.configRevision) ||
        request.configRevision <= 0)) {
      throw new VpnCommandError(400, 'unsupported_input');
    }
    const generation = this.generation;
    await this.startup;
    await this.checkRequest(request, name === 'connect' ? 'started' : 'stopped', generation);
    const previous = this.latestOperation;
    if (previous !== undefined && previous.request.operationId === request.operationId) {
      if (previous.name !== name || previous.request.bootId !== request.bootId ||
        previous.request.profile !== request.profile || previous.request.configRevision !== request.configRevision) {
        throw new VpnCommandError(409, 'conflict');
      }
      const pending = previous.pending;
      if (pending !== undefined) {
        return pending;
      }
    }
    const operation: VpnQueuedOperation = { name: name, request: request, generation: generation };
    // 接受新意图就作废旧 connect；清理仍留在同一队列，不能销毁下一次连接。
    this.latestOperation = operation;
    const pending: Promise<Object> = this.operationQueue.then((): Promise<Object> => {
      return name === 'connect' ? this.connect(operation) : this.disconnect(operation);
    });
    operation.pending = pending;
    this.operationQueue = pending.then((): void => {}, (): void => {});
    const begin = Date.now();
    pending.then((): void => {
      logEvent('info', `vpn_${name}_done`, { run: this.run, ms: Date.now() - begin });
    }, (error: Error): void => {
      logEvent('warning', `vpn_${name}_failed`, { run: this.run, ms: Date.now() - begin, msg: error.message });
    });
    return pending;
  }

  private async connect(operation: VpnQueuedOperation, recovering: boolean = false): Promise<Object> {
    await this.checkOperation(operation);
    const status = await this.nativeStatus();
    const runtime = await this.checkOperation(operation);
    const request = operation.request;
    // 连接后可能已热切配置。恢复使用当前快照，挂载时仍由内核原子核对配置代次。
    if (!status.running || status.bootId !== request.bootId || status.profile === '' ||
      (!recovering && (status.profile !== request.profile || status.configRevision !== request.configRevision))) {
      throw new VpnCommandError(409, 'conflict');
    }
    const active = status.forward === 'running' && status.intent === 'started' && status.tunAttached && status.vpnCreated;
    if (recovering) {
      if (!active) { throw new VpnCommandError(409, 'conflict'); }
      this.nextTunnelRecoveryAt = Date.now() + TUN_RECOVERY_COOLDOWN_MS;
      logEvent('info', 'recover_start', { run: this.run });
      const preparing: Promise<void> = core.updateVpnState('started', 'preparing', true);
      await preparing;
      const released = await this.releaseForwarding(operation);
      if (released.errors.length > 0) { throw new VpnCommandError(500, released.errors.join(';')); }
      if (released.canceled !== undefined) { throw released.canceled; }
    } else if (active) {
      return status;
    } else if (status.tunAttached || status.listenersOpen || status.vpnCreated || this.platformNeedsCleanup) {
      throw new VpnCommandError(409, 'conflict');
    }
    const connection = this.connection;
    if (connection === undefined) {
      throw new VpnCommandError(409, 'canceled');
    }
    let phase = 'vpn_state_failed';
    try {
      const preparing: Promise<void> = core.updateVpnState('started', 'preparing', false);
      await preparing;
      await this.checkOperation(operation);
      const defaults = new VpnNetworkSettings();
      defaults.stack = runtime.stack || defaults.stack;
      const network = normalizeVpnNetworkSettings(runtime.network ?? defaults, this.context.applicationInfo.name, true);
      const config = this.vpnConfig(network);
      phase = 'vpn_create_failed';
      if (recovering) {
        // 释放旧资源期间用户可能已切换 VPN，查询失败也不主动接管。
        if (await readTunnelState() !== 'absent') { throw new VpnCommandError(409, 'conflict'); }
        await this.checkOperation(operation);
      }
      const tunFd = await this.createPlatformVpn(connection, config, operation, recovering);
      this.vpnCreated = true;
      await this.checkOperation(operation);
      phase = 'vpn_state_failed';
      const registered: Promise<void> = core.updateVpnState('started', 'preparing', true);
      await registered;
      await this.checkOperation(operation);
      phase = 'vpn_attach_failed';
      const attaching: Promise<void> = core.attachTun(tunFd, JSON.stringify(network), status.bootId, status.profile,
        status.configRevision);
      await attaching;
      await this.checkOperation(operation);
      phase = 'vpn_state_failed';
      const forwarding: Promise<void> = core.updateVpnState('started', 'running', true);
      await forwarding;
      await this.checkOperation(operation);
      const ready = await this.nativeStatus();
      await this.checkOperation(operation);
      if (!ready.running || ready.forward !== 'running' || !ready.tunAttached || !ready.vpnCreated) {
        throw new VpnCommandError(500, 'vpn_state_failed');
      }
      this.tunnelStartedAt = ready.startedAt;
      this.tunnelMonitor = new TunnelMonitor((monitor: TunnelMonitor, canRecover: boolean): void => {
        this.tunnelLost(monitor, canRecover);
      });
      this.tunnelMonitor.start();
      if (!recovering) { this.showSpeed = false; }
      if (this.showSpeed) { this.speed.start(this.context); }
      return ready;
    } catch (error) {
      const platformError = error instanceof PlatformVpnError ? error : undefined;
      const message = (error as Error).message;
      const code = platformError !== undefined ? platformError.code : (error as BusinessError).code;
      logEvent('warning', 'vpn_tun_failed', { run: this.run, msg: message,
        kv: { 'phase': phase, 'code': typeof code === 'number' ? code : -1 } });
      const nativeConflict = phase === 'vpn_attach_failed' &&
        (message === 'conflict' || message === 'stale_attach_identity');
      const failure = platformError !== undefined ? platformError.commandError :
        (error instanceof VpnCommandError ? error :
          new VpnCommandError(nativeConflict ? 409 : 500, nativeConflict ? 'conflict' : phase));
      const cleanup = await this.cleanupForwarding(operation);
      if (cleanup.errors.length !== 0) {
        throw new VpnCommandError(500, `${failure.message};${cleanup.errors.join(';')}`);
      }
      throw cleanup.canceled ?? failure;
    }
  }

  private stopTunnelMonitor(): void {
    if (this.showSpeed) { this.speed.stop(); }
    this.tunnelMonitor?.stop();
    this.tunnelMonitor = undefined;
  }

  private tunnelLost(monitor: TunnelMonitor, canRecover: boolean, stalled?: 'read' | 'write'): void {
    // 复用本次连接的意图和串行队列，停止命令可在每个异步边界取消恢复。
    this.operationQueue = this.operationQueue.then(async (): Promise<void> => {
      if (this.tunnelMonitor !== monitor) { return; }
      if (stalled !== undefined) {
        logEvent('warning', 'vpn_forward_stalled', { run: this.run, kv: { 'direction': stalled } });
        canRecover = await readTunnelState() === 'present';
        if (this.tunnelMonitor !== monitor) { return; }
      } else {
        logEvent('warning', 'vpn_tunnel_lost', { run: this.run });
      }
      this.stopTunnelMonitor();
      const operation = this.latestOperation;
      if (operation?.name === 'connect') {
        operation.pending = undefined;
        if (canRecover && Date.now() >= this.nextTunnelRecoveryAt) {
          try {
            operation.pending = this.connect(operation, true);
            await operation.pending;
            logEvent('info', 'recover_done', { run: this.run });
            return;
          } catch (error) {
            logEvent('warning', 'recover_failed', { run: this.run, msg: (error as Error).message });
          }
        } else if (canRecover) {
          logEvent('warning', 'recover_limited', { run: this.run });
        }
      }
      // 创建失败可能已完整回滚到 stopped；只有残留的运行态和准备态需要纠正。
      if (this.stopped) { return; }
      const status = await this.nativeStatus();
      if (status.forward === 'running' || status.forward === 'preparing') {
        // 仍在运行态且未经历清理失败时记为 interrupted，与清理未确认的 failed 区分。
        const nextForward = status.forward === 'running' && status.tunAttached && this.vpnCreated ?
          'interrupted' : 'failed';
        const published: Promise<void> = core.updateVpnState('started', nextForward, this.vpnCreated);
        await published;
      }
    }).catch((): void => {
      logEvent('error', 'vpn_tun_failed', { run: this.run, kv: { 'phase': 'vpn_state_failed' } });
    });
  }

  private async createPlatformVpn(connection: vpnExtension.VpnConnection, config: vpnExtension.VpnConfig,
    operation: VpnQueuedOperation, recovering: boolean): Promise<number> {
    this.platformNeedsCleanup = true;
    try {
      return await connection.create(config);
    } catch (error) {
      if ((error as BusinessError).code !== VPN_ERROR_ALREADY_EXISTS) {
        throw error as Error;
      }
      // 2203002 在系统创建新 TUN 前即被拦截：先尝试清理本应用可能残留的 VPN 并重试一次；
      // 仍报 2203002 或 destroy 因非本应用 VPN 返回 2200002 时确认他方占用，不滞留清理标志。
      const firstMessage = (error as Error).message;
      this.platformNeedsCleanup = false;
      if (recovering) {
        throw new PlatformVpnError(firstMessage, VPN_ERROR_ALREADY_EXISTS, new VpnCommandError(409, 'vpn_already_exists'));
      }
      await this.checkOperation(operation);
      try {
        await connection.destroy();
      } catch (destroyError) {
        if ((destroyError as BusinessError).code === VPN_ERROR_OPERATION_FAILED) {
          throw new PlatformVpnError(firstMessage, VPN_ERROR_ALREADY_EXISTS,
            new VpnCommandError(409, 'vpn_already_exists'));
        }
        this.platformNeedsCleanup = true;
        throw destroyError as Error;
      }
      await this.checkOperation(operation);
      this.platformNeedsCleanup = true;
      try {
        const recoveredFd = await connection.create(config);
        hilog.warn(DOMAIN, TAG, 'recovered residual VPN before create');
        return recoveredFd;
      } catch (retryError) {
        if ((retryError as BusinessError).code === VPN_ERROR_ALREADY_EXISTS) {
          this.platformNeedsCleanup = false;
          throw new PlatformVpnError((retryError as Error).message, VPN_ERROR_ALREADY_EXISTS,
            new VpnCommandError(409, 'vpn_already_exists'));
        }
        throw retryError as Error;
      }
    }
  }

  private vpnConfig(network: VpnNetworkSettings): vpnExtension.VpnConfig {
    const ownBundle = this.context.applicationInfo.name;
    const config: vpnExtension.VpnConfig = {
      // 地址、前缀长度和 DNS 地址须与 core/tun.go 一致。
      addresses: [{ address: { address: TUN_IPV4, family: FAMILY_IPV4 }, prefixLength: 30 }],
      routes: vpnRoutePrefixes(network).map((route: VpnRoutePrefix): networkConnection.RouteInfo => {
        const family = route.ipv6 ? FAMILY_IPV6 : FAMILY_IPV4;
        return {
          interface: 'vpn-tun',
          destination: { address: { address: route.address, family: family }, prefixLength: route.length },
          gateway: { address: route.ipv6 ? TUN_IPV6 : TUN_IPV4, family: family },
          hasGateway: false,
          isDefaultRoute: route.length === 0
        };
      }),
      dnsAddresses: [TUN_IPV4_DNS],
      isIPv6Accepted: network.ipv6,
      mtu: network.mtu
    };
    if (network.appAccessMode === 'trusted') {
      // 白名单不含本应用以保持界面直连，也不设 blockedApplications（两字段互斥）。
      config.trustedApplications = network.trustedApplications.slice();
    } else if (network.appAccessMode === 'blocked') {
      config.blockedApplications = [ownBundle].concat(network.excludedApplications);
    } else {
      // 界面进程保持直连；出口与服务探测经 controller 交给内核按当前规则拨号。
      config.blockedApplications = [ownBundle];
    }
    if (network.ipv6) {
      config.addresses.push({ address: { address: TUN_IPV6, family: FAMILY_IPV6 }, prefixLength: 126 });
      config.dnsAddresses?.push(TUN_IPV6_DNS);
    }
    return config;
  }

  private async disconnect(operation: VpnQueuedOperation): Promise<Object> {
    await this.checkOperation(operation);
    const status = await this.nativeStatus();
    await this.checkOperation(operation);
    if (!status.running || status.bootId !== operation.request.bootId) {
      throw new VpnCommandError(409, 'conflict');
    }
    if (status.intent === 'stopped' && status.forward === 'stopped' && !status.tunAttached && !status.listenersOpen &&
      !status.vpnCreated && !this.platformNeedsCleanup) {
      return status;
    }
    const result = await this.cleanupForwarding(operation);
    if (result.errors.length !== 0) {
      throw new VpnCommandError(500, result.errors.join(';'));
    }
    if (result.canceled !== undefined) {
      throw result.canceled;
    }
    const stopped = await this.nativeStatus();
    await this.checkOperation(operation);
    return stopped;
  }

  private async observeCleanup(operation: VpnQueuedOperation | undefined, result: VpnCleanupResult,
    intent?: VpnIntent): Promise<void> {
    if (operation !== undefined) {
      try {
        await this.checkOperation(operation, intent);
      } catch (error) {
        result.canceled = error as VpnCommandError;
      }
    }
  }

  private async resetFailedConnectIntent(operation: VpnQueuedOperation, result: VpnCleanupResult): Promise<boolean> {
    const filesDir = this.context.filesDir;
    try {
      await withProfileStorage<void>(filesDir, async (): Promise<void> => {
        const runtime = await this.checkOperation(operation);
        runtime.vpnIntent = 'stopped';
        await writeRuntime(filesDir, runtime);
      });
      return true;
    } catch (error) {
      if (error instanceof VpnCommandError) {
        result.canceled = error;
      } else {
        result.errors.push('vpn_state_failed');
      }
      return false;
    }
  }

  private async releaseForwarding(operation?: VpnQueuedOperation): Promise<VpnCleanupResult> {
    this.stopTunnelMonitor();
    const result: VpnCleanupResult = { errors: [] };
    if (this.coreTouched) {
      try {
        const detaching: Promise<void> = core.detachTun();
        await detaching;
      } catch (error) {
        hilog.warn(DOMAIN, TAG, 'cleanup detachTun failed: %{public}s', (error as Error).message);
        result.errors.push('vpn_detach_failed');
      }
      await this.observeCleanup(operation, result);
    }
    const connection = this.connection;
    if (connection !== undefined && (this.vpnCreated || this.platformNeedsCleanup)) {
      try {
        await connection.destroy();
        this.vpnCreated = false;
        this.platformNeedsCleanup = false;
      } catch (error) {
        hilog.warn(DOMAIN, TAG, 'cleanup destroy failed: %{public}d', (error as BusinessError).code ?? -1);
        result.errors.push('vpn_destroy_failed');
      }
      await this.observeCleanup(operation, result);
    }
    return result;
  }

  private async cleanupForwarding(operation?: VpnQueuedOperation, forceStopped: boolean = false): Promise<VpnCleanupResult> {
    const result = await this.releaseForwarding(operation);
    if (forceStopped) {
      await this.clearDestroyIntent();
    }
    if (this.nativeInitialized) {
      let intent: VpnIntent = 'stopped';
      let resetIntent = false;
      if (!forceStopped && !this.stopped && operation?.name === 'connect' &&
        result.errors.length === 0 && result.canceled === undefined) {
        resetIntent = await this.resetFailedConnectIntent(operation, result);
      }
      if (!forceStopped && !this.stopped && !resetIntent) {
        try {
          const runtime = await readRuntime(this.context.filesDir);
          if (runtime?.secret === this.runtimeSecret && runtime.vpnIntent === 'started') {
            intent = 'started';
          }
        } catch (_error) {
          result.canceled = new VpnCommandError(409, 'conflict');
        }
        await this.observeCleanup(operation, result);
      }
      try {
        const published: Promise<void> = core.updateVpnState(intent, result.errors.length === 0 ? 'stopped' : 'failed',
          this.vpnCreated);
        await published;
      } catch (_error) {
        result.errors.push('vpn_state_failed');
      }
      await this.observeCleanup(operation, result, resetIntent ? 'stopped' : undefined);
    }
    return result;
  }

  private async prefetch(path: string): Promise<void> {
    const pending: Promise<string> = core.prefetch(path);
    hilog.info(DOMAIN, TAG, 'prefetch: %{public}s', await pending);
  }

  private async prefetchOthers(filesDir: string): Promise<void> {
    const running = core.runningProfile();
    const profiles = readList(filesDir).profiles;
    if (running === '' && profiles.length === 0) {
      return;
    }
    try {
      for (const record of profiles.filter((p: ProfileRecord) => p.id !== running)) {
        if (this.stopped) {
          return;
        }
        await this.prefetch(yamlPath(filesDir, record.id));
      }
    } finally {
      await this.reclaimMemory();
    }
  }
}
