// UI-side control of the core: starts and stops ClashVpnAbility and talks to
// mihomo's external controller. The UI never loads libclash.so itself.
import { common, Want } from '@kit.AbilityKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { http, vpnExtension } from '@kit.NetworkKit';
import { EventValue, logEvent, newEventRun } from '../shared/EventLog';
import {
  clearCoreStartupStage, CONTROLLER_ADDRESS, HostEvidence, readCoreStartupStage, readHostEvidence, readRuntime,
  readRuntimeInstance, runtimeMayBeActive, RuntimeConfig, takeCoreError, wasRuntimeStopped, writeRuntime
} from '../shared/Runtime';
import { RuntimeStatus } from './Controller';
import { readVpnNetworkSettings } from './VpnNetworkSettings';
import { withProfileStorage } from '../shared/profiles/Store';
import { vpnHostBinding } from './VpnHostBinding';

// Generous until Geo data is bundled: the first start may download it.
const READY_TIMEOUT_MS = 30000;
const READY_POLL_MS = 200;
// startVpnExtensionAbility / stopVpnExtensionAbility 是纯本地 IPC（不经过网络），
// 但模拟器或异常固件可能让 Promise 永不返回；自动预热给 15s，手动连接给 30s，避免锁死 readyPending / recheck。
const AUTO_EXTENSION_START_TIMEOUT_MS = 15000;
const MANUAL_EXTENSION_START_TIMEOUT_MS = READY_TIMEOUT_MS;
const STOP_TIMEOUT_MS = 5000;

let pendingStart: Promise<CoreStart> | undefined = undefined;
let hostGeneration: number = 0;

function vpnWant(context: common.UIAbilityContext): Want {
  return { bundleName: context.applicationInfo.name, abilityName: 'ClashVpnAbility' };
}

function randomSecret(): string {
  const bytes = cryptoFramework.createRandom().generateRandomSync(16).data;
  let hex = '';
  bytes.forEach((b: number) => {
    hex += b.toString(16).padStart(2, '0');
  });
  return hex;
}

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve) => setTimeout(resolve, ms));
}

async function fetchStatus(secret: string, timeoutMs: number): Promise<RuntimeStatus | undefined> {
  const request = http.createHttp();
  try {
    const header: Record<string, string> = { 'Authorization': `Bearer ${secret}` };
    const response = await request.request(`http://${CONTROLLER_ADDRESS}/arkclash/status`, {
      method: http.RequestMethod.GET,
      header: header,
      connectTimeout: timeoutMs,
      readTimeout: timeoutMs,
      expectDataType: http.HttpDataType.STRING
    });
    if (response.responseCode !== 200) {
      return undefined;
    }
    const status = JSON.parse(response.result as string) as RuntimeStatus;
    if (typeof status.running !== 'boolean' || typeof status.tunAttached !== 'boolean' ||
      typeof status.vpnCreated !== 'boolean' ||
      typeof status.listenersOpen !== 'boolean' || typeof status.profile !== 'string' ||
      typeof status.bootId !== 'string' || status.bootId === '' ||
      !Number.isInteger(status.revision) || !Number.isInteger(status.configRevision)) {
      return undefined;
    }
    return status;
  } catch (e) {
    return undefined;
  } finally {
    request.destroy();
  }
}

/** 只读取核心提交后的运行事实，controller 可达不等于转发已就绪。 */
export async function probeCore(context: common.Context): Promise<RuntimeStatus | undefined> {
  const runtime = await readRuntime(context.filesDir);
  return runtime === undefined ? undefined : fetchCurrentStatus(context.filesDir, runtime.secret, 1000);
}

async function fetchCurrentStatus(filesDir: string, secret: string,
  timeoutMs: number): Promise<RuntimeStatus | undefined> {
  const generation = hostGeneration;
  const instance = await readRuntimeInstance(filesDir);
  const runtime = await readRuntime(filesDir);
  if (runtime?.secret !== secret || instance === undefined || instance.secret !== secret) {
    return undefined;
  }
  const status = await fetchStatus(secret, timeoutMs);
  const current = await readRuntimeInstance(filesDir);
  const latest = await readRuntime(filesDir);
  if (generation !== hostGeneration || secret !== latest?.secret ||
    instance?.secret !== current?.secret || instance?.instance !== current?.instance ||
    (current !== undefined && current.secret !== secret)) {
    return undefined;
  }
  return status;
}

export type CoreHostState = 'unknown' | 'stopped' | 'running';

export interface CoreHostSnapshot {
  state: CoreHostState;
  status?: RuntimeStatus;
}

/** 启动交接期间没有进程不等于停止，查询途中发生的启停也使旧证据失效。 */
export async function readCoreHostStatus(context: common.UIAbilityContext): Promise<CoreHostSnapshot> {
  const generation = hostGeneration;
  if (pendingStart !== undefined) {
    return { state: 'unknown' };
  }
  const active = await runtimeMayBeActive(context.filesDir);
  if (generation !== hostGeneration || pendingStart !== undefined) {
    return { state: 'unknown' };
  }
  if (!active) {
    return { state: 'stopped' };
  }
  const status = await probeCore(context);
  if (generation !== hostGeneration || pendingStart !== undefined) {
    return { state: 'unknown' };
  }
  return status?.running === true ? { state: 'running', status: status } : { state: 'unknown' };
}

export interface CoreStart {
  status: RuntimeStatus;
  // 上一个宿主在已连接时被系统回收或崩溃，本次启动可在前台恢复一次连接。
  resumeVpn: boolean;
}

/** 最近一个宿主在持有连接意图时退出且没有留下停止回执：它被系统回收或崩溃，而不是被用户、系统设置或其他 VPN 正常停止。 */
export async function hostInterrupted(filesDir: string): Promise<boolean> {
  try {
    const runtime = await readRuntime(filesDir);
    return runtime?.vpnIntent === 'started' && !await wasRuntimeStopped(filesDir, runtime.secret);
  } catch (_error) {
    return false;
  }
}

/** 宿主已退出或失联时由 UI 断开路径调用，防止磁盘残留 started 意图被误判为异常中断。 */
export async function clearRuntimeIntent(filesDir: string): Promise<void> {
  await withProfileStorage<void>(filesDir, async (): Promise<void> => {
    const runtime = await readRuntime(filesDir);
    if (runtime === undefined || runtime.vpnIntent === 'stopped') {
      return;
    }
    runtime.vpnIntent = 'stopped';
    runtime.vpnOperation = randomSecret();
    await writeRuntime(filesDir, runtime);
  });
}

export class CoreStartError extends Error {
  extensionStarted: boolean;

  constructor(message: string, extensionStarted: boolean) {
    super(message);
    this.extensionStarted = extensionStarted;
  }
}

/**
 * 一次有界启动；取消代次不会将晚到的成功交给界面。
 * recoverUnconfirmed 只给用户主动发起的启动：宿主可能存活却连不上 controller 时，先停掉残留宿主再重新启动，
 * 自动预热不这样做，避免打断仍在转发、只是一时没响应的内核。
 */
export function startCore(context: common.UIAbilityContext, mode: string,
  allowLan: boolean | undefined, isCurrent: () => boolean, recoverUnconfirmed: boolean = false): Promise<CoreStart> {
  if (pendingStart !== undefined) {
    return pendingStart.then((start: CoreStart): CoreStart => {
      if (!isCurrent()) {
        throw new CoreStartError('启动已取消', true);
      }
      // 恢复只交给发起启动的调用方，避免并发调用各自重连。
      return { status: start.status, resumeVpn: false };
    });
  }
  const generation = hostGeneration;
  const pending = performStartCore(context, mode, allowLan,
    (): boolean => generation === hostGeneration && isCurrent(), recoverUnconfirmed);
  pendingStart = pending;
  return pending.finally((): void => {
    if (pendingStart === pending) {
      pendingStart = undefined;
    }
  });
}

function evidenceValues(evidence: HostEvidence): Record<string, EventValue> {
  return { 'others': evidence.others, 'instance': evidence.instance, 'receipt': evidence.receipt };
}

async function performStartCore(context: common.UIAbilityContext, mode: string,
  allowLan: boolean | undefined, isCurrent: () => boolean, recoverUnconfirmed: boolean): Promise<CoreStart> {
  let extensionStarted = false;
  let resumeVpn = false;
  const run = newEventRun();
  const begin = Date.now();
  let reported = false;
  logEvent('info', 'core_start_request', { run: run, kv: { 'manual': recoverUnconfirmed } });
  try {
    const filesDir = context.filesDir;
    if (!isCurrent()) {
      throw new Error('启动已取消');
    }
    const generation = hostGeneration;
    if (await runtimeMayBeActive(filesDir)) {
      const existing = await probeCore(context);
      if (generation !== hostGeneration || !isCurrent()) {
        throw new Error('启动已取消');
      }
      if (existing?.running === true) {
        logEvent('info', 'core_start_reused', { run: run, ms: Date.now() - begin });
        return { status: existing, resumeVpn: false };
      }
      const evidence = await readHostEvidence(filesDir);
      if (!recoverUnconfirmed) {
        reported = true;
        logEvent('warning', 'core_start_blocked', { run: run, kv: evidenceValues(evidence) });
        throw new Error('尚未确认代理状态，请先确认停止');
      }
      // 宿主进程还在但 controller 不应答：多半是上一次启动卡住。停掉它，确认停止后照常启动。
      logEvent('warning', 'host_recover_stop', { run: run, kv: evidenceValues(evidence) });
      await stopRuntimeResources(context, 'recover');
      if (generation !== hostGeneration || !isCurrent()) {
        throw new Error('启动已取消');
      }
    }
    if (generation !== hostGeneration || !isCurrent()) {
      throw new Error('启动已取消');
    }
    const secret = randomSecret();
    await withProfileStorage<void>(filesDir, async (): Promise<void> => {
      if (!isCurrent()) {
        throw new Error('启动已取消');
      }
      if (await runtimeMayBeActive(filesDir)) {
        throw new Error('代理宿主已变化，请重试');
      }
      if (!isCurrent()) {
        throw new Error('启动已取消');
      }
      resumeVpn = await hostInterrupted(filesDir);
      await takeCoreError(filesDir);
      await clearCoreStartupStage(filesDir);
      await writeRuntime(filesDir, { secret: secret, stack: 'gvisor', mode: mode, allowLan: allowLan,
        vpnIntent: 'stopped', vpnOperation: randomSecret(), attempt: run });
    });
    if (resumeVpn) {
      logEvent('warning', 'host_interrupted', { run: run });
    }

    if (!isCurrent()) {
      throw new Error('启动已取消');
    }
    // 系统 Promise 已报告授权结果；部分固件回收 VpnObserver 时会使 UI 进程崩溃。
    const startTimeoutMs = recoverUnconfirmed ? MANUAL_EXTENSION_START_TIMEOUT_MS : AUTO_EXTENSION_START_TIMEOUT_MS;
    const startPromise = vpnExtension.startVpnExtensionAbility(vpnWant(context));
    let startTimedOut = false;
    let startTimer = -1;
    try {
      await Promise.race<void>([
        startPromise,
        new Promise<void>((_resolve: () => void, reject: (error: Error) => void): void => {
          startTimer = setTimeout((): void => {
            startTimedOut = true;
            reject(new Error('extension_start_timeout'));
          }, startTimeoutMs);
        })
      ]);
    } catch (error) {
      if (startTimedOut) {
        startPromise.then((): void => {
          // 仅清理仍属于本次超时代次的晚到扩展，避免误停后续新启动的宿主。
          readRuntime(filesDir).then((latest: RuntimeConfig | undefined): Promise<void> | undefined => {
            if (latest?.secret === secret) {
              return stopRuntimeResources(context, 'timeout');
            }
            return undefined;
          }).catch((): void => {});
        }).catch((): void => {});
        reported = true;
        logEvent('error', 'extension_start_failed', { run: run, ms: Date.now() - begin,
          msg: 'extension_start_timeout', kv: { 'code': -1, 'timeout': true, 'manual': recoverUnconfirmed } });
        throw new Error('代理启动超时，请重试');
      }
      const code = error === undefined ? -1 : (error as BusinessError).code;
      reported = true;
      logEvent('error', 'extension_start_failed', { run: run, ms: Date.now() - begin,
        msg: error === undefined ? 'vpn_authorization_denied' : (error as Error).message,
        kv: { 'code': typeof code === 'number' ? code : -1 } });
      if (error === undefined) {
        throw new Error('vpn_authorization_denied');
      }
      throw error as Error;
    } finally {
      if (startTimer !== -1) {
        clearTimeout(startTimer);
      }
    }
    extensionStarted = true;
    logEvent('info', 'extension_started', { run: run, ms: Date.now() - begin });
    if (!isCurrent()) {
      if ((await readRuntime(filesDir))?.secret === secret) {
        await stopRuntimeResources(context, 'canceled');
      }
      throw new Error('启动已取消');
    }

    const deadline = Date.now() + READY_TIMEOUT_MS;
    while (Date.now() < deadline) {
      if (!isCurrent()) {
        await stopRuntimeResources(context, 'canceled');
        throw new Error('启动已取消');
      }
      const error = await takeCoreError(filesDir);
      if (error !== undefined) {
        reported = true;
        logEvent('error', 'core_start_failed', { run: run, ms: Date.now() - begin, msg: error });
        throw new Error(error);
      }
      const status = await fetchCurrentStatus(filesDir, secret, READY_POLL_MS);
      if (!isCurrent()) {
        await stopRuntimeResources(context, 'canceled');
        throw new Error('启动已取消');
      }
      if (status?.running === true) {
        logEvent('info', 'core_ready', { run: run, ms: Date.now() - begin,
          kv: { 'boot': status.bootId.slice(0, 8), 'profile': status.profile !== '' } });
        return { status: status, resumeVpn: resumeVpn };
      }
      await sleep(READY_POLL_MS);
    }
    const stage = await readCoreStartupStage(filesDir, secret);
    reported = true;
    logEvent('error', 'core_start_timeout', { run: run, ms: Date.now() - begin,
      kv: { 'stage': stage ?? 'host_not_started' } });
    await stopRuntimeResources(context, 'timeout');
    throw new Error('代理启动超时，请重试');
  } catch (error) {
    if (!reported && (error as Error).message !== '启动已取消') {
      logEvent('warning', 'core_start_aborted', { run: run, ms: Date.now() - begin, msg: (error as Error).message,
        kv: { 'extensionStarted': extensionStarted } });
    }
    throw new CoreStartError((error as Error).message, extensionStarted);
  }
}

interface VpnCommandBody {
  bootId: string;
  operationId: string;
  profile?: string;
  configRevision?: number;
}

export async function connectVpn(context: common.UIAbilityContext, status: RuntimeStatus,
  isCurrent: () => boolean): Promise<RuntimeStatus> {
  if (status.profile === '') {
    throw new Error('vpn_no_profile');
  }
  return changeVpn(context, status, true, isCurrent);
}

export async function disconnectVpn(context: common.UIAbilityContext, status: RuntimeStatus,
  isCurrent: () => boolean): Promise<RuntimeStatus> {
  return changeVpn(context, status, false, isCurrent);
}

async function changeVpn(context: common.UIAbilityContext, status: RuntimeStatus, connect: boolean,
  isCurrent: () => boolean): Promise<RuntimeStatus> {
  const generation = hostGeneration;
  const filesDir = context.filesDir;
  const instance = await readRuntimeInstance(filesDir);
  const runtime = await readRuntime(filesDir);
  if (runtime === undefined || instance === undefined || instance.secret !== runtime.secret || !isCurrent()) {
    throw new Error('代理实例已变化，请重试');
  }
  const network = connect ? await readVpnNetworkSettings(context) : undefined;
  const operation = randomSecret();
  const current = async (): Promise<boolean> => {
    const latest = await readRuntime(filesDir);
    const proof = await readRuntimeInstance(filesDir);
    return isCurrent() && generation === hostGeneration && latest?.secret === runtime.secret &&
      latest.vpnOperation === operation && proof?.secret === instance.secret &&
      proof?.instance === instance.instance;
  };
  await withProfileStorage<void>(filesDir, async (): Promise<void> => {
    const latest = await readRuntime(filesDir);
    const proof = await readRuntimeInstance(filesDir);
    if (!isCurrent() || generation !== hostGeneration || latest?.secret !== runtime.secret ||
      proof?.instance !== instance.instance || proof?.secret !== runtime.secret) {
      throw new Error('代理实例已变化，请重试');
    }
    latest.vpnIntent = connect ? 'started' : 'stopped';
    latest.vpnOperation = operation;
    if (network !== undefined) {
      latest.network = network;
    }
    await writeRuntime(filesDir, latest);
  });
  if (!await current()) {
    throw new Error('VPN 操作尚未确认，请重试');
  }
  const body: VpnCommandBody = { bootId: status.bootId, operationId: operation };
  if (connect) {
    body.profile = status.profile;
    body.configRevision = status.configRevision;
  }
  const request = http.createHttp();
  let failure = 'VPN 操作尚未确认，请重试';
  let rejected = false;
  try {
    const response = await request.request(
      `http://${CONTROLLER_ADDRESS}/arkclash/vpn/${connect ? 'connect' : 'disconnect'}`, {
        method: http.RequestMethod.POST,
        header: { 'Authorization': `Bearer ${runtime.secret}`, 'Content-Type': 'application/json' },
        extraData: JSON.stringify(body), connectTimeout: 3000, readTimeout: 3000,
        expectDataType: http.HttpDataType.STRING
      });
    if (response.responseCode !== 200) {
      rejected = true;
      const error = JSON.parse(response.result as string) as Record<string, string>;
      failure = error.message ?? failure;
    }
  } catch (_error) {
    // A transport timeout cannot cancel native work; authenticate bounded readback.
  } finally {
    request.destroy();
  }
  if (rejected) {
    throw new Error(failure);
  }
  const deadline = Date.now() + 5000;
  while (Date.now() < deadline && await current()) {
    const snapshot = await fetchCurrentStatus(filesDir, runtime.secret, READY_POLL_MS);
    if (!await current()) {
      break;
    }
    if (snapshot !== undefined && (snapshot.bootId !== status.bootId ||
      (connect && snapshot.configRevision !== status.configRevision))) {
      throw new Error('代理配置已变化，请重试');
    }
    // 连接只确认转发和 TUN；没有入站端口的配置 listenersOpen 恒为 false。断开仍要求入站全部关闭。
    if (snapshot?.running === true && (connect ?
      snapshot.intent === 'started' && snapshot.forward === 'running' &&
        snapshot.vpnCreated && snapshot.tunAttached :
      snapshot.intent === 'stopped' && snapshot.forward === 'stopped' &&
        !snapshot.vpnCreated && !snapshot.tunAttached && !snapshot.listenersOpen)) {
      return snapshot;
    }
    await sleep(READY_POLL_MS);
  }
  throw new Error(failure);
}

/** 连接中改了模式或局域网代理时调用，VPN 进程被系统重新拉起时也能用上（secret 不变）。 */
export async function updateRuntimeOptions(filesDir: string, mode: string, allowLan: boolean | undefined): Promise<void> {
  await withProfileStorage<void>(filesDir, async (): Promise<void> => {
    const runtime = await readRuntime(filesDir);
    if (runtime === undefined) {
      return;
    }
    runtime.mode = mode;
    runtime.allowLan = allowLan;
    await writeRuntime(filesDir, runtime);
  });
}

export async function stopCore(context: common.UIAbilityContext): Promise<void> {
  ++hostGeneration;
  const pending = pendingStart;
  let failure: Error | undefined = undefined;
  try {
    await stopRuntimeResources(context, 'stop');
  } catch (error) {
    failure = error as Error;
  }
  await pending?.catch((): void => {});
  if (!await runtimeMayBeActive(context.filesDir)) {
    return;
  }
  throw failure ?? new Error('尚未确认代理已停止，请重试');
}

async function stopRuntimeResources(context: common.UIAbilityContext, reason: string): Promise<void> {
  let stopError: Error | undefined = undefined;
  const begin = Date.now();
  logEvent('info', 'host_stop_request', { kv: { 'reason': reason } });
  await vpnHostBinding.release();
  let stopTimer = -1;
  try {
    await Promise.race<void>([
      vpnExtension.stopVpnExtensionAbility(vpnWant(context)),
      new Promise<void>((_resolve: () => void, reject: (error: Error) => void): void => {
        stopTimer = setTimeout((): void => {
          reject(new Error('extension_stop_timeout'));
        }, STOP_TIMEOUT_MS);
      })
    ]);
  } catch (error) {
    stopError = error as Error;
  } finally {
    if (stopTimer !== -1) {
      clearTimeout(stopTimer);
    }
  }
  const deadline = Date.now() + 5000;
  while (Date.now() < deadline) {
    if (!await runtimeMayBeActive(context.filesDir)) {
      logEvent('info', 'host_stopped', { ms: Date.now() - begin, kv: { 'reason': reason } });
      return;
    }
    if (stopError !== undefined) {
      break;
    }
    await sleep(READY_POLL_MS);
  }
  const evidence = await readHostEvidence(context.filesDir).catch((): undefined => undefined);
  const values: Record<string, EventValue> = { 'reason': reason };
  if (evidence !== undefined) {
    values['others'] = evidence.others;
    values['instance'] = evidence.instance;
    values['receipt'] = evidence.receipt;
  }
  logEvent('error', 'host_stop_unconfirmed', { ms: Date.now() - begin, msg: stopError?.message ?? '', kv: values });
  throw stopError ?? new Error('尚未确认代理已停止，请重试');
}
