import { common } from '@kit.AbilityKit';
import { formBindingData, formProvider } from '@kit.FormKit';
import { preferences } from '@kit.ArkData';
import { getAllowLan, getProxyPort, RuntimeStatus } from '../client/Controller';
import { probeCore } from '../client/CoreClient';
import { ControllerSocket } from '../shared/ControllerSocket';
import { lanNetwork } from '../client/LanAddress';
import { formatBytes, formatDateTime } from '../components/Format';
import { homeRuntimeAppearsStarted } from '../features/home/HomeRunControls';
import { findProfile, readListAsync, withProfileDataLock } from '../shared/profiles/Store';
import { readRuntime, readRuntimeInstance, runtimeMayBeActive, wasRuntimeStopped } from '../shared/Runtime';

export class WidgetSnapshot {
  state: string = 'unknown';
  vpnAction: string = 'refresh';
  canShare: string = 'no';
  lan: string = 'unknown';
  endpoint: string = '';
  profile: string = '';
  uploaded: string = '';
  downloaded: string = '';
  total: string = '';
  stamp: string = '';
  problem: string = '';
}

export function describeRuntime(snapshot: WidgetSnapshot, status: RuntimeStatus | undefined,
  stopped: boolean, previouslyStarted: boolean): void {
  if (!status && !stopped) { return; }
  const active = status !== undefined && homeRuntimeAppearsStarted(status.intent, status.forward,
    status.listenersOpen, status.tunAttached, status.vpnCreated, 'running');
  snapshot.state = 'off';
  if (active && status !== undefined) {
    snapshot.vpnAction = 'stop';
    if (status.forward === 'running') {
      snapshot.state = status.tunAttached && status.vpnCreated ? 'on' :
        (status.sessionMode === 'proxyOnly' ? 'proxy' : 'failed');
    } else {
      snapshot.state = status.forward === 'paused' ? 'paused' : 'failed';
      if (status.forward === 'preparing') { snapshot.state = 'busy'; }
    }
  } else {
    snapshot.vpnAction = snapshot.profile && previouslyStarted ? 'start' : 'open';
  }
}

interface WidgetTraffic {
  upTotal: number;
  downTotal: number;
}

// 仅在用户请求或系统刷新流量卡时取一帧；桌面无需维持 WebSocket。
function sampleOnce(filesDir: string): Promise<WidgetTraffic | undefined> {
  return new Promise<WidgetTraffic | undefined>((resolve): void => {
    const stream = new ControllerSocket('/traffic', (text: string): void => {
      clearTimeout(timeout);
      stream.stop();
      try {
        const sample = JSON.parse(text) as WidgetTraffic;
        resolve(Number.isFinite(sample.upTotal) && Number.isFinite(sample.downTotal) &&
          sample.upTotal >= 0 && sample.downTotal >= 0 && Number.isFinite(sample.upTotal + sample.downTotal) ? sample : undefined);
      } catch (_error) { resolve(undefined); }
    });
    const timeout = setTimeout((): void => {
      stream.stop();
      resolve(undefined);
    }, 2500);
    stream.start(filesDir);
  });
}

async function readSharing(context: common.Context, data: WidgetSnapshot, status?: RuntimeStatus): Promise<void> {
  if (data.state === 'unknown') { return; }
  const prefs = await preferences.getPreferences(context, { name: 'settings' });
  const allow = status ? await getAllowLan(context.filesDir) : await prefs.get('allowLan', false) === true;
  data.lan = allow ? 'waiting' : 'off';
  data.canShare = 'yes';
  if (allow && status?.listenersOpen && status.forward === 'running') {
    const port = await getProxyPort(context.filesDir);
    const network = port > 0 ? await lanNetwork() : undefined;
    if (network && (network.bearer === 'wifi' || network.bearer === 'ethernet') && network.address) {
      data.endpoint = `${network.address}:${port}`;
      data.lan = 'on';
    }
  }
}

export async function widgetSnapshot(context: common.Context, withLan: boolean, withTraffic: boolean,
  fromUiProcess: boolean = false): Promise<WidgetSnapshot> {
  const data = new WidgetSnapshot();
  const filesDir = context.filesDir;
  const list = await readListAsync(filesDir);
  const instance = await readRuntimeInstance(filesDir);
  const status = instance ? await probeCore(context) : undefined;
  const live = status?.running ? status : undefined;
  data.profile = findProfile(list, live?.profile ?? list.current)?.name ?? '';
  const stopped = !live && (fromUiProcess ? !await runtimeMayBeActive(filesDir) :
    (instance ? await wasRuntimeStopped(filesDir, instance.secret) : !await readRuntime(filesDir)));
  describeRuntime(data, live, stopped, !!instance);
  if (withLan) {
    await readSharing(context, data, live).catch((): void => { data.canShare = 'no'; data.lan = 'unknown'; });
  }
  if (withTraffic && (data.state === 'on' || data.state === 'proxy')) {
    const sample = await sampleOnce(filesDir);
    if (sample) {
      data.uploaded = formatBytes(sample.upTotal);
      data.downloaded = formatBytes(sample.downTotal);
      data.total = formatBytes(sample.upTotal + sample.downTotal);
      data.stamp = formatDateTime(Date.now());
    }
  }
  if (live && (withLan || withTraffic)) {
    const current = await probeCore(context);
    if (!current || current.bootId !== live.bootId || current.revision !== live.revision) {
      return new WidgetSnapshot();
    }
  }
  if (stopped && !fromUiProcess) {
    // 扩展启动时先写新配置，再接替旧实例。停止回执只能证明它所属的那次运行。
    const confirmed = await withProfileDataLock<boolean>(filesDir, async (): Promise<boolean> => {
      const current = await readRuntimeInstance(filesDir);
      const config = await readRuntime(filesDir);
      if (!instance) { return !current && !config; }
      return current?.instance === instance.instance && config?.secret === instance.secret &&
        await wasRuntimeStopped(filesDir, instance.secret);
    });
    if (!confirmed) { return new WidgetSnapshot(); }
  }
  return data;
}

class WidgetBinding extends WidgetSnapshot {
  formId: string = '';
}

export function publishWidget(formId: string, data: WidgetSnapshot): Promise<void> {
  const fields: WidgetBinding = {
    formId: formId, state: data.state, vpnAction: data.vpnAction, canShare: data.canShare,
    lan: data.lan, endpoint: data.endpoint, profile: data.profile, uploaded: data.uploaded,
    downloaded: data.downloaded, total: data.total, stamp: data.stamp, problem: data.problem
  };
  return formProvider.updateForm(formId, formBindingData.createFormBindingData(fields));
}
