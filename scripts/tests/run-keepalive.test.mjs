import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import vm from 'node:vm';
import test from 'node:test';

const require = createRequire(import.meta.url);
const ts = require(process.env.ARKCLASH_TYPESCRIPT);

function loadModule(relative, bindings, extras = {}) {
  const file = new URL(relative, import.meta.url);
  const source = readFileSync(file, 'utf8')
    .replace(/^\s*@ObservedV2\s*$/gm, '')
    .replace(/@Trace\s+/g, '')
    .replace(/^\s*import\s+lazy\s+/gm, 'import ');
  const code = ts.transpileModule(source, {
    fileName: file.pathname.split('/').at(-1),
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 }
  }).outputText;
  const mod = { exports: {} };
  const context = {
    Date, Promise, Error, JSON, Number, Math, Set, Map, String, ArrayBuffer, Uint8Array,
    setTimeout, clearTimeout, setInterval, clearInterval,
    canIUse: () => true,
    ...extras,
    require(name) {
      if (name === '@kit.PerformanceAnalysisKit') {
        return { hilog: { info() {}, warn() {}, error() {} } };
      }
      if (name in bindings) {
        return bindings[name];
      }
      assert.fail(`unexpected module ${name}`);
    },
    module: mod,
    exports: mod.exports
  };
  vm.runInNewContext(code, context);
  return mod.exports;
}

async function flushQueue() {
  for (let i = 0; i < 12; ++i) {
    await new Promise(resolve => setImmediate(resolve));
  }
}

function createKeepFixture(options = {}) {
  const env = {
    taskKeepingSupported: options.taskKeepingSupported ?? false,
    taskKeepingRefused: options.taskKeepingRefused ?? false,
    refusedModes: new Set(options.refusedModes ?? []),
    notificationEnabled: options.notificationEnabled ?? true,
    grantOnRequest: options.grantOnRequest ?? false,
    grantOnSettings: options.grantOnSettings ?? false,
    audioSysCap: options.audioSysCap ?? true,
    locationSysCap: options.locationSysCap ?? true,
    locationForeground: options.locationForeground ?? false,
    locationBackground: options.locationBackground ?? false,
    locationServiceEnabled: options.locationServiceEnabled ?? true,
    grantLocationFgOnPrompt: options.grantLocationFgOnPrompt ?? false,
    grantLocationBgOnSetting: options.grantLocationBgOnSetting ?? false,
    pipSupported: options.pipSupported ?? true,
    pipArmOk: options.pipArmOk ?? true,
    pipStartOk: options.pipStartOk ?? true,
    saved: { ...(options.saved ?? {}) },
    startedModes: [],
    startedRequests: [],
    stopCount: 0,
    wantAgents: [],
    published: [],
    cancelled: [],
    screenOn: true,
    settingsOpened: 0,
    intervals: [],
    clearedIntervals: [],
    listeners: new Map(),
    nextTaskId: 10,
    audioEvents: [],
    audioSessionCallbacks: new Map(),
    audioWriteCallback: null,
    audioSilentMix: null,
    audioRendererOptions: null,
    locationSubscriptions: [],
    locationOffCount: 0,
    locationPromptCalls: [],
    locationSettingCalls: [],
    pipEvents: [],
    pipCallback: null,
    pipTrafficUpdates: [],
    deferNotificationRequest: null,
    flushResolvers: [],
    deferFlush: false
  };
  let nextTimer = 1;
  const prefs = {
    getSync(key, fallback) { return key in env.saved ? env.saved[key] : fallback; },
    putSync(key, value) { env.saved[key] = value; },
    async flush() {
      if (env.deferFlush) {
        await new Promise(resolve => env.flushResolvers.push(resolve));
      }
    }
  };
  const abilityContext = {
    applicationInfo: { name: 'com.vodstudio.arkclash' },
    resourceManager: {
      getStringByNameSync(name, ...args) {
        if (name === 'keep_notification_title') return 'ArkClash 已连接';
        if (name === 'keep_notification_text') return `↑ ${args[0]}  ↓ ${args[1]}`;
        return name;
      }
    },
    getApplicationContext() {
      return { on() {} };
    }
  };
  const canIUse = (cap) => {
    if (cap === 'SystemCapability.Multimedia.Audio.Core' ||
      cap === 'SystemCapability.Multimedia.Audio.Renderer' ||
      cap === 'SystemCapability.Multimedia.AVSession.Core') {
      return env.audioSysCap;
    }
    if (cap === 'SystemCapability.Location.Location.Core') {
      return env.locationSysCap;
    }
    return true;
  };
  const abilityKit = {
    AbilityConstant: { MemoryLevel: { MEMORY_LEVEL_CRITICAL: 1, MEMORY_LEVEL_BACKGROUND_CRITICAL: 2 } },
    bundleManager: {
      BundleFlag: { GET_BUNDLE_INFO_WITH_APPLICATION: 1 },
      async getBundleInfoForSelf() { return { appInfo: { accessTokenId: 42 } }; }
    },
    abilityAccessCtrl: {
      GrantStatus: { PERMISSION_DENIED: -1, PERMISSION_GRANTED: 0 },
      createAtManager() {
        return {
          checkAccessTokenSync(_token, perm) {
            if (perm === 'ohos.permission.APPROXIMATELY_LOCATION') {
              return env.locationForeground ? 0 : -1;
            }
            if (perm === 'ohos.permission.LOCATION_IN_BACKGROUND') {
              return env.locationBackground ? 0 : -1;
            }
            return -1;
          },
          async requestPermissionsFromUser(_ctx, perms) {
            env.locationPromptCalls.push([...perms]);
            if (perms.includes('ohos.permission.APPROXIMATELY_LOCATION') && env.grantLocationFgOnPrompt) {
              env.locationForeground = true;
            }
            return { authResults: perms.map(() => (env.locationForeground ? 0 : -1)) };
          },
          async requestPermissionOnSetting(_ctx, perms) {
            env.locationSettingCalls.push([...perms]);
            if (perms.includes('ohos.permission.LOCATION_IN_BACKGROUND') && env.grantLocationBgOnSetting) {
              env.locationBackground = true;
            }
            return perms.map(() => (env.locationBackground ? 0 : -1));
          }
        };
      }
    },
    wantAgent: {
      OperationType: { START_ABILITY: 2 },
      WantAgentFlags: { UPDATE_PRESENT_FLAG: 1 },
      async getWantAgent(info) {
        env.wantAgents.push(info);
        return { info };
      }
    }
  };
  const audioKit = {
    audio: {
      AudioSamplingRate: { SAMPLE_RATE_16000: 16000 },
      AudioChannel: { CHANNEL_1: 1 },
      AudioSampleFormat: { SAMPLE_FORMAT_S16LE: 1 },
      AudioEncodingType: { ENCODING_TYPE_RAW: 0 },
      StreamUsage: { STREAM_USAGE_MUSIC: 1 },
      AudioDataCallbackResult: { INVALID: -1, VALID: 0 },
      async createAudioRenderer(opts) {
        env.audioRendererOptions = opts;
        env.audioEvents.push('renderer:create');
        return {
          setSilentModeAndMixWithOthers(on) {
            env.audioSilentMix = on;
            env.audioEvents.push(`renderer:silent:${on}`);
          },
          on(type, cb) {
            if (type === 'writeData') env.audioWriteCallback = cb;
          },
          off(type) {
            if (type === 'writeData') env.audioWriteCallback = null;
          },
          async start() { env.audioEvents.push('renderer:start'); },
          async stop() { env.audioEvents.push('renderer:stop'); },
          async release() { env.audioEvents.push('renderer:release'); }
        };
      }
    }
  };
  const avSessionKit = {
    avSession: {
      PlaybackState: { PLAYBACK_STATE_PLAY: 2 },
      async createAVSession(_ctx, tag, type) {
        env.audioEvents.push(`session:create:${tag}:${type}`);
        return {
          async setLaunchAbility() { env.audioEvents.push('session:launch'); },
          async setAVMetadata(meta) { env.audioEvents.push(`session:meta:${meta.title}`); },
          async setAVPlaybackState(state) { env.audioEvents.push(`session:state:${state.state}`); },
          async activate() { env.audioEvents.push('session:activate'); },
          async deactivate() { env.audioEvents.push('session:deactivate'); },
          async destroy() { env.audioEvents.push('session:destroy'); },
          on(type, cb) { env.audioSessionCallbacks.set(type, cb); },
          off(type) { env.audioSessionCallbacks.delete(type); }
        };
      }
    }
  };
  const locationKit = {
    geoLocationManager: {
      PowerConsumptionScenario: { LOW_POWER_CONSUMPTION: 0x602 },
      isLocationEnabled() { return env.locationServiceEnabled; },
      on(type, request, cb) {
        assert.equal(type, 'locationChange');
        env.locationSubscriptions.push({ request, cb });
      },
      off(type) {
        assert.equal(type, 'locationChange');
        env.locationOffCount++;
      }
    }
  };
  const audioMod = loadModule('../../entry/src/main/ets/client/BackgroundKeepAudio.ets', {
    '@kit.AbilityKit': abilityKit,
    '@kit.AudioKit': audioKit,
    '@kit.AVSessionKit': avSessionKit,
    '@kit.BasicServicesKit': {}
  }, { canIUse });
  const locationMod = loadModule('../../entry/src/main/ets/client/BackgroundKeepLocation.ets', {
    '@kit.AbilityKit': abilityKit,
    '@kit.BasicServicesKit': {},
    '@kit.LocationKit': locationKit
  }, { canIUse });

  class ContinuousTaskRequest {
    constructor() {
      this.backgroundTaskModes = [];
      this.backgroundTaskSubmodes = [];
    }
    isModeSupported() {
      return env.taskKeepingSupported && this.backgroundTaskModes.includes(9);
    }
  }
  const bindings = {
    '@kit.AbilityKit': abilityKit,
    '@kit.ArkData': { preferences: { getPreferencesSync: () => prefs } },
    '@kit.BasicServicesKit': {
      power: { isActive: () => env.screenOn },
      commonEventManager: {
        Support: { COMMON_EVENT_SCREEN_ON: 'on', COMMON_EVENT_SCREEN_OFF: 'off' },
        createSubscriberSync: () => ({}),
        subscribe(_sub, cb) { env.screen = on => { env.screenOn = on; cb(null, { event: on ? 'on' : 'off' }); }; },
        unsubscribe() { env.screen = undefined; }
      }
    },
    './Traffic': { traffic: {
      watchSpeed(_dir, cb) { env.rate = (up, down, available = true) => cb(up, down, available); },
      unwatchSpeed() { env.rate = undefined; }
    } },
    './BackgroundKeepAudio': audioMod,
    './BackgroundKeepLocation': locationMod,
    '@kit.BackgroundTasksKit': {
      backgroundTaskManager: {
        ContinuousTaskRequest,
        BackgroundTaskMode: { MODE_TASK_KEEPING: 9 },
        BackgroundTaskSubmode: { SUBMODE_NORMAL_NOTIFICATION: 2 },
        ContinuousTaskCancelReason: { USER_CANCEL: 1, USER_CANCEL_REMOVE_NOTIFICATION: 2, SYSTEM_CANCEL: 3 },
        async startBackgroundRunning(_ctx, modesOrRequest) {
          let modes;
          if (modesOrRequest instanceof ContinuousTaskRequest) {
            env.startedRequests.push({
              modes: Array.from(modesOrRequest.backgroundTaskModes),
              submodes: Array.from(modesOrRequest.backgroundTaskSubmodes),
              hasWantAgent: modesOrRequest.wantAgent !== undefined
            });
            modes = Array.from(modesOrRequest.backgroundTaskModes, (m) => (m === 9 ? 'taskKeeping' : String(m)));
          } else {
            modes = Array.from(modesOrRequest);
          }
          env.startedModes.push(modes);
          env.audioEvents.push(`bg:start:${modes.join(',')}`);
          if ((modes.includes('taskKeeping') && env.taskKeepingRefused) ||
            modes.some(m => env.refusedModes.has(m))) {
            throw Object.assign(new Error('refused'), { code: 9800005 });
          }
          const id = ++env.nextTaskId;
          return { notificationId: id + 100, continuousTaskId: id };
        },
        async stopBackgroundRunning() {
          env.stopCount++;
          env.audioEvents.push('bg:stop');
        },
        on(name, callback) {
          env.listeners.set(name, callback);
        }
      }
    },
    '@kit.NetworkKit': {
      http: { RequestMethod: { POST: 'POST' } },
      statistics: {
        async getIfaceRxBytes() { return 2048; },
        async getIfaceTxBytes() { return 1024; }
      }
    },
    '@kit.NotificationKit': {
      notificationManager: {
        SlotType: { LIVE_VIEW: 5, SERVICE_INFORMATION: 2 },
        ContentType: { NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW: 5, NOTIFICATION_CONTENT_BASIC_TEXT: 0 },
        async cancel(id) { env.cancelled.push(id); },
        async isNotificationEnabled() { return env.notificationEnabled; },
        async requestEnableNotification() {
          if (env.deferNotificationRequest) {
            await env.deferNotificationRequest;
          }
          if (env.grantOnRequest) {
            env.notificationEnabled = true;
            return;
          }
          throw Object.assign(new Error('denied'), { code: 1600004 });
        },
        async openNotificationSettingsWithResult() {
          env.settingsOpened++;
          if (env.grantOnSettings) {
            env.notificationEnabled = true;
          }
          return {};
        },
        async openNotificationSettings() {
          env.settingsOpened++;
        },
        async publish(request) {
          if (env.publishGate) await env.publishGate;
          env.published.push(request);
        }
      }
    }
  };
  bindings['../shared/NotificationSpeed'] = loadModule('../../entry/src/main/ets/shared/NotificationSpeed.ets', bindings);
  bindings['../shared/EventLog'] = { logEvent() {} };
  bindings['../shared/ControllerSocket'] = { ControllerSocket: class {
    constructor(path, receive) { this.receive = receive; }
    start() { env.rate = (up, down) => this.receive(JSON.stringify({ up, down })); }
    stop() { env.rate = undefined; }
  } };
  const { SpeedNotification } = loadModule('../../entry/src/main/ets/vpn/SpeedNotification.ets', bindings, {
    setTimeout(fn) { env.expire = fn; return 1; }, clearTimeout() { env.expire = undefined; }
  });
  const speed = new SpeedNotification();
  env.stopTunnel = () => speed.stop();
  bindings['../shared/ControllerRequest'] = { async call(_dir, _method, _path, body) {
    if (JSON.parse(body).enabled) speed.start(abilityContext);
    else await speed.stop();
  } };
  const mod = loadModule('../../entry/src/main/ets/client/BackgroundKeep.ets', bindings, {
    canIUse,
    setInterval(fn, ms) {
      const id = nextTimer++;
      env.intervals.push({ id, fn, ms });
      return id;
    },
    clearInterval(id) {
      env.clearedIntervals.push(id);
    }
  });
  const pipHost = {
    isSupported() { return env.pipSupported; },
    async arm(cb) {
      env.pipEvents.push('arm');
      if (!env.pipArmOk) return false;
      env.pipCallback = cb;
      return true;
    },
    async startNow() {
      env.pipEvents.push('startNow');
      if (!env.pipStartOk) return false;
      env.pipCallback?.('started');
      return true;
    },
    async stopWindow() {
      env.pipEvents.push('stopWindow');
    },
    async disarm() {
      env.pipEvents.push('disarm');
      env.pipCallback = null;
    },
    updateTraffic(text) {
      env.pipTrafficUpdates.push(text);
    }
  };
  const keep = new mod.BackgroundKeep();
  if (options.attachPipHost !== false) {
    keep.setPipHost(pipHost);
  }
  keep.restore(abilityContext);
  return { env, keep, context: abilityContext, pipHost, mod };
}

test('没有保存过网速偏好时，即使已授权通知且隧道连通也不订阅', async () => {
  const { env, keep } = createKeepFixture({ taskKeepingSupported: true });
  keep.sync(true);
  keep.setTunnelConnected(true, 'boot', 100);
  await flushQueue();
  assert.equal(keep.speedEnabled, false);
  assert.equal(env.rate, undefined);
  assert.equal(env.screen, undefined);
  assert.deepEqual(env.published, []);
});

test('普通网速通知只跟随真实隧道，熄屏停推、亮屏恢复，断开排在在途发布之后撤销', async () => {
  const { env, keep } = createKeepFixture({ saved: { backgroundKeep: false } });
  await flushQueue();
  await keep.setSpeedEnabled(true);
  keep.sync(true);
  await flushQueue();
  assert.equal(env.rate, undefined);
  keep.setTunnelConnected(true);
  await flushQueue();
  env.rate(1024, 2048);
  await flushQueue();
  const first = env.published[0];
  assert.equal(first.content.normal.text, '↑ 1.0 KB/s  ↓ 2.0 KB/s');
  assert.equal(first.isAlertOnce, true);
  assert.equal(env.startedModes.length, 0);
  env.rate(1024, 2048);
  await flushQueue();
  assert.equal(env.published.length, 1);
  env.screen(false);
  await flushQueue();
  assert.equal(env.rate, undefined);
  assert.deepEqual(env.cancelled, [first.id]);
  env.screen(true);
  let finish;
  env.publishGate = new Promise(resolve => { finish = resolve; });
  env.rate(0, 8192);
  await flushQueue();
  keep.sync(false);
  env.stopTunnel();
  finish();
  await flushQueue();
  assert.equal(env.published.at(-1).content.normal.text, '↑ 0 B/s  ↓ 8.0 KB/s');
  assert.deepEqual(env.cancelled, [first.id, first.id]);
  assert.equal(env.rate, undefined);
  assert.equal(env.screen, undefined);
});

test('计算任务切下载保活只保留一条速率实况窗，停更或关闭网速恢复累计流量', async () => {
  const { env, keep, context } = createKeepFixture({ taskKeepingSupported: true, saved: { notificationSpeed: true } });
  keep.sync(true);
  await flushQueue();
  keep.setTunnelConnected(true);
  await flushQueue();
  env.rate(23, 45);
  await flushQueue();
  const ordinary = env.published.at(-1);
  await keep.setNoticeChannel(context, 'dataTransfer');
  await flushQueue();
  assert.deepEqual(env.cancelled, [ordinary.id]);
  const liveId = env.published.at(-1).id;
  env.rate(50, 100);
  await flushQueue();
  env.intervals.at(-1).fn();
  await flushQueue();
  assert.equal(env.published.at(-1).template.data.fileName, '↑ 50 B/s  ↓ 100 B/s');
  env.rate(0, 0, false);
  await flushQueue();
  assert.equal(env.published.at(-1).content.systemLiveView.text, '↑ 1.0 KB  ↓ 2.0 KB');
  env.rate(50, 100);
  await flushQueue();
  assert.equal(env.published.at(-1).id, liveId);
  assert.equal(env.published.at(-1).content.systemLiveView.text, '↑ 50 B/s  ↓ 100 B/s');
  await keep.setSpeedEnabled(false);
  await flushQueue();
  assert.equal(env.published.at(-1).template.data.fileName, '↑ 1.0 KB  ↓ 2.0 KB');
  assert.equal(keep.running, true);
  assert.equal(env.rate, undefined);
  assert.ok(env.published.slice(1).every(request => request.id === liveId));
});

test('通知权限撤销立即停推，不影响计算任务', async () => {
  const { env, keep } = createKeepFixture({ taskKeepingSupported: true, saved: { notificationSpeed: true } });
  keep.sync(true);
  await flushQueue();
  keep.setTunnelConnected(true);
  await flushQueue();
  env.rate(90, 180);
  await flushQueue();
  env.notificationEnabled = false;
  await keep.refreshNotificationStatus();
  await flushQueue();
  assert.equal(env.rate, undefined);
  assert.deepEqual(env.cancelled, [env.published[0].id]);
  assert.equal(keep.running, true);
});

test('默认开启后台保活且支持 MODE_TASK_KEEPING 时直接走计算任务，无需通知权限也不起实况窗定时器', async () => {
  const { env, keep } = createKeepFixture({
    taskKeepingSupported: true,
    notificationEnabled: false
  });
  await flushQueue();
  assert.equal(keep.enabled, true);
  assert.equal(keep.mode, 'notice');
  assert.equal(keep.channel, 'taskKeeping');
  assert.equal(keep.needsNotification, false);

  keep.sync(true);
  await flushQueue();

  assert.deepEqual(env.startedModes, [['taskKeeping']]);
  assert.deepEqual(env.startedRequests, [{ modes: [9], submodes: [2], hasWantAgent: true }]);
  assert.equal(keep.taskKeepingSupported, true);
  assert.equal(keep.noticeChannel, 'taskKeeping');
  assert.equal(keep.state, 'active');
  assert.equal(keep.running, true);
  assert.equal(env.published.length, 0);
  assert.equal(env.intervals.length, 0);
});

test('用户显式关闭后台保活时保持关闭，不启动任何长时任务', async () => {
  const { env, keep } = createKeepFixture({
    taskKeepingSupported: true,
    saved: { backgroundKeep: false }
  });
  await flushQueue();
  assert.equal(keep.enabled, false);
  assert.equal(keep.state, 'off');

  keep.sync(true);
  await flushQueue();
  assert.equal(env.startedModes.length, 0);
  assert.equal(keep.state, 'off');
  assert.equal(keep.running, false);
});

test('支持计算任务时可在通知设置中手动切换计算任务与下载实况窗，持久化并无缝重建任务', async () => {
  const { env, keep, context } = createKeepFixture({
    taskKeepingSupported: true,
    notificationEnabled: true,
    saved: { backgroundKeep: true }
  });
  await flushQueue();
  keep.sync(true);
  await flushQueue();

  assert.equal(keep.channel, 'taskKeeping');
  assert.equal(keep.state, 'active');
  assert.deepEqual(env.startedModes, [['taskKeeping']]);

  // 切换到下载（dataTransfer）时先停计算任务，再启实况窗进度与 5 分钟定时器。
  await keep.setNoticeChannel(context, 'dataTransfer');
  await flushQueue();
  assert.equal(env.saved.backgroundKeepNoticeChannel, 'dataTransfer');
  assert.equal(keep.noticeChannel, 'dataTransfer');
  assert.equal(keep.channel, 'dataTransfer');
  assert.equal(keep.needsNotification, true);
  assert.equal(env.stopCount, 1);
  assert.deepEqual(env.startedModes, [['taskKeeping'], ['dataTransfer']]);
  assert.equal(env.published.length, 1);
  assert.equal(env.intervals.length, 1);
  assert.equal(keep.state, 'active');

  // 切回计算任务时停掉下载任务并清掉进度定时器。
  await keep.setNoticeChannel(context, 'taskKeeping');
  await flushQueue();
  assert.equal(env.saved.backgroundKeepNoticeChannel, 'taskKeeping');
  assert.equal(keep.channel, 'taskKeeping');
  assert.equal(keep.needsNotification, false);
  assert.equal(env.stopCount, 2);
  assert.deepEqual(env.startedModes, [['taskKeeping'], ['dataTransfer'], ['taskKeeping']]);
  assert.ok(env.clearedIntervals.includes(env.intervals[0].id));
  assert.equal(keep.state, 'active');
});

test('已保存通知偏好为下载时重启恢复遵循用户选择，缺通知权限时进入待授权且不支持计算任务的设备不能切到计算任务', async () => {
  const { env, keep, context } = createKeepFixture({
    taskKeepingSupported: true,
    notificationEnabled: false,
    grantOnSettings: true,
    saved: { backgroundKeep: true, backgroundKeepNoticeChannel: 'dataTransfer' }
  });
  await flushQueue();
  assert.equal(keep.taskKeepingSupported, true);
  assert.equal(keep.noticeChannel, 'dataTransfer');
  assert.equal(keep.channel, 'dataTransfer');
  assert.equal(keep.permissionMissing, true);
  assert.equal(keep.state, 'failed');

  keep.sync(true);
  await flushQueue();
  assert.equal(env.startedModes.length, 0);

  const granted = await keep.requestNotificationPermission(context);
  await flushQueue();
  assert.equal(granted, true);
  assert.equal(keep.state, 'active');
  assert.deepEqual(env.startedModes, [['dataTransfer']]);

  // 不支持计算任务的设备忽略切到 taskKeeping 的请求。
  const unsupported = createKeepFixture({
    taskKeepingSupported: false,
    notificationEnabled: true
  });
  await flushQueue();
  await unsupported.keep.setNoticeChannel(unsupported.context, 'taskKeeping');
  assert.equal(unsupported.keep.taskKeepingSupported, false);
  assert.equal(unsupported.keep.channel, 'dataTransfer');
});

test('taskKeeping 被拒时自动切回 dataTransfer，补齐通知权限后可就地重试成功', async () => {
  const { env, keep, context } = createKeepFixture({
    taskKeepingSupported: true,
    taskKeepingRefused: true,
    notificationEnabled: false,
    grantOnSettings: true
  });
  await flushQueue();
  await keep.setEnabled(context, true);
  keep.sync(true);
  await flushQueue();

  assert.equal(keep.channel, 'dataTransfer');
  assert.equal(keep.needsNotification, true);
  assert.equal(keep.permissionMissing, true);
  assert.equal(keep.state, 'failed');
  assert.deepEqual(env.startedModes, [['taskKeeping']]);

  const granted = await keep.requestNotificationPermission(context);
  await flushQueue();
  assert.equal(granted, true);
  assert.equal(env.settingsOpened, 1);
  assert.equal(keep.notificationAllowed, true);
  assert.equal(keep.permissionMissing, false);
  assert.deepEqual(env.startedModes, [['taskKeeping'], ['dataTransfer']]);
  assert.equal(keep.state, 'active');
  assert.equal(env.published.length, 1);
  assert.equal(env.published[0].tapDismissed, false);
  assert.equal('actionButtons' in env.published[0], false);
  assert.equal(keep.lastTrafficText, '↑ 1.0 KB  ↓ 2.0 KB');
  assert.equal(env.intervals.length, 1);
});

test('保活被系统暂停或通知被移除后，记录暂停原因且 retry 可显式恢复运行', async () => {
  const { env, keep, context } = createKeepFixture({
    taskKeepingSupported: false,
    notificationEnabled: true
  });
  await flushQueue();
  await keep.setEnabled(context, true);
  keep.sync(true);
  await flushQueue();

  const firstTaskId = env.nextTaskId;
  env.listeners.get('continuousTaskSuspend')({ continuousTaskId: firstTaskId, suspendReason: 4 });
  assert.equal(keep.state, 'suspended');
  assert.equal(keep.suspendReason, 4);
  assert.equal(keep.running, false);

  keep.retry();
  await flushQueue();
  assert.equal(env.stopCount, 1);
  assert.equal(keep.state, 'active');
  assert.equal(keep.suspendReason, 0);
  assert.equal(keep.running, true);

  const secondTaskId = env.nextTaskId;
  env.listeners.get('continuousTaskCancel')({ id: secondTaskId, reason: 2 });
  assert.equal(keep.state, 'removed');
  assert.equal(keep.running, false);

  keep.retry();
  await flushQueue();
  assert.equal(keep.state, 'active');
  assert.equal(keep.running, true);
});

test('dataTransfer 开启时若缺少通知权限则进入待授权态，就地授权后自动转为连接后启动或运行中', async () => {
  const { env, keep, context } = createKeepFixture({
    taskKeepingSupported: false,
    notificationEnabled: false,
    grantOnSettings: true
  });
  await flushQueue();

  await keep.setEnabled(context, true);
  await flushQueue();
  assert.equal(keep.enabled, true);
  assert.equal(keep.permissionMissing, true);
  assert.equal(keep.state, 'failed');
  assert.equal(env.startedModes.length, 0);

  const granted = await keep.requestNotificationPermission(context);
  await flushQueue();
  assert.equal(granted, true);
  assert.equal(keep.permissionMissing, false);
  assert.equal(keep.state, 'idle');

  keep.sync(true);
  await flushQueue();
  assert.equal(keep.state, 'active');
  assert.deepEqual(env.startedModes, [['dataTransfer']]);
});

test('保活方式默认回退为 notice，音频模式先启 AVSession 与静音混音流，播控暂停与取消时彻底释放', async () => {
  const { env, keep, context } = createKeepFixture({
    notificationEnabled: false,
    saved: { backgroundKeep: true, backgroundKeepMode: 'unknown_mode' }
  });
  await flushQueue();
  assert.equal(keep.mode, 'notice');

  await keep.setMode(context, 'audio');
  assert.equal(env.saved.backgroundKeepMode, 'audio');
  assert.equal(keep.permissionMissing, false);

  keep.sync(true);
  await flushQueue();

  assert.equal(keep.state, 'active');
  assert.equal(keep.running, true);
  assert.equal(env.audioSilentMix, true);
  assert.equal(env.audioRendererOptions.rendererInfo.usage, 1);
  // AVSession 与渲染器必须在 startBackgroundRunning(['audioPlayback']) 之前启动。
  const renderStartIdx = env.audioEvents.indexOf('renderer:start');
  const bgStartIdx = env.audioEvents.indexOf('bg:start:audioPlayback');
  assert.ok(renderStartIdx >= 0 && bgStartIdx > renderStartIdx);

  // 写入回调必须将缓冲区清零并返回 VALID (0)。
  const buf = new ArrayBuffer(8);
  new Uint8Array(buf).fill(0x55);
  assert.equal(env.audioWriteCallback(buf), 0);
  assert.deepEqual([...new Uint8Array(buf)], [0, 0, 0, 0, 0, 0, 0, 0]);

  // 记录 API 26 静音暂停原因，激活后清零。
  const taskId = env.nextTaskId;
  env.listeners.get('continuousTaskSuspend')({ continuousTaskId: taskId, suspendReason: 16 });
  assert.equal(keep.state, 'suspended');
  assert.equal(keep.suspendReason, 16);
  env.listeners.get('continuousTaskActive')({ id: taskId });
  assert.equal(keep.state, 'active');
  assert.equal(keep.suspendReason, 0);

  // 用户在播控中心点击暂停，释放音频并标记 removed。
  env.audioSessionCallbacks.get('pause')();
  await flushQueue();
  assert.equal(keep.state, 'removed');
  assert.equal(keep.running, false);
  assert.ok(env.audioEvents.includes('renderer:release'));
  assert.ok(env.audioEvents.includes('session:destroy'));
  assert.equal(env.stopCount, 1);
});

test('audioPlayback 被系统拒绝时回滚音频驱动并保持 failed 状态而非覆写为 idle', async () => {
  const { env, keep, context } = createKeepFixture({
    refusedModes: ['audioPlayback'],
    saved: { backgroundKeep: true, backgroundKeepMode: 'audio' }
  });
  await flushQueue();
  keep.sync(true);
  await flushQueue();

  assert.equal(keep.state, 'failed');
  assert.equal(keep.running, false);
  assert.ok(env.audioEvents.includes('renderer:release'));
  assert.ok(env.audioEvents.includes('session:destroy'));
});

test('定位模式先申请前台定位再引导后台始终允许，系统定位关闭时保持 failed，切换模式自动取消订阅', async () => {
  const { env, keep, context } = createKeepFixture({
    locationForeground: false,
    locationBackground: false,
    locationServiceEnabled: false,
    grantLocationFgOnPrompt: true,
    grantLocationBgOnSetting: true,
    saved: { backgroundKeep: true, backgroundKeepMode: 'location' }
  });
  await flushQueue();
  assert.equal(keep.permissionMissing, true);
  assert.equal(keep.state, 'failed');

  keep.sync(true);
  await flushQueue();
  assert.equal(env.startedModes.length, 0);

  const granted = await keep.requestLocationPermission(context);
  await flushQueue();
  assert.equal(granted, true);
  assert.deepEqual(env.locationPromptCalls, [['ohos.permission.APPROXIMATELY_LOCATION']]);
  assert.deepEqual(env.locationSettingCalls, [['ohos.permission.LOCATION_IN_BACKGROUND']]);
  assert.equal(keep.permissionMissing, false);
  // 权限已齐但系统定位开关仍关闭，保持 failed。
  assert.equal(keep.state, 'failed');
  assert.equal(env.locationSubscriptions.length, 0);

  env.locationServiceEnabled = true;
  keep.retry();
  await flushQueue();
  assert.equal(keep.state, 'active');
  assert.equal(keep.running, true);
  assert.deepEqual(env.startedModes, [['location']]);
  assert.equal(env.locationSubscriptions.length, 1);
  assert.equal(env.locationSubscriptions[0].request.interval, 60);
  assert.equal(env.locationSubscriptions[0].request.locationScenario, 0x602);

  // API 26 静止暂停原因透传。
  env.listeners.get('continuousTaskSuspend')({ continuousTaskId: env.nextTaskId, suspendReason: 15 });
  assert.equal(keep.state, 'suspended');
  assert.equal(keep.suspendReason, 15);

  // 切到画中画时先停掉定位订阅与长时任务。
  await keep.setMode(context, 'pip');
  await flushQueue();
  assert.equal(env.locationOffCount, 1);
  assert.equal(env.stopCount, 1);
  assert.equal(keep.state, 'active');
});

test('画中画模式不申请长时任务，准确区分展开、恢复与应用外关闭状态', async () => {
  const { env, keep, context } = createKeepFixture({
    saved: { backgroundKeep: true, backgroundKeepMode: 'pip' }
  });
  await flushQueue();
  keep.sync(true);
  await flushQueue();

  assert.equal(env.startedModes.length, 0);
  assert.equal(keep.state, 'active');
  // 仅就绪、小窗尚未展开时 running 为 false。
  assert.equal(keep.running, false);
  assert.deepEqual(env.pipEvents, ['arm']);
  assert.equal(env.pipTrafficUpdates.at(-1), '↑ 1.0 KB  ↓ 2.0 KB');

  const opened = await keep.startPipNow();
  assert.equal(opened, true);
  assert.equal(keep.pipWindowVisible, true);
  assert.equal(keep.running, true);

  // 手动收起小窗保留就绪态，不进入 removed。
  await keep.stopPipWindow();
  assert.equal(keep.pipWindowVisible, false);
  assert.equal(keep.state, 'active');

  // 退后台自动展开后点击恢复回应用，同样保持就绪态。
  env.pipCallback('started');
  assert.equal(keep.running, true);
  env.pipCallback('restored');
  assert.equal(keep.pipWindowVisible, false);
  assert.equal(keep.state, 'active');

  // 用户点掉小窗关闭按钮，进入 removed 并 disarm，不调用 stopBackgroundRunning。
  env.pipCallback('started');
  env.pipCallback('closed');
  await flushQueue();
  assert.equal(keep.state, 'removed');
  assert.equal(env.stopCount, 0);
  assert.ok(env.pipEvents.includes('disarm'));
});

test('设备不支持画中画时连接后保持 failed', async () => {
  const { keep } = createKeepFixture({
    pipSupported: false,
    saved: { backgroundKeep: true, backgroundKeepMode: 'pip' }
  });
  await flushQueue();
  keep.sync(true);
  await flushQueue();

  assert.equal(keep.pipSupported, false);
  assert.equal(keep.state, 'failed');
  assert.equal(keep.running, false);
});

test('抽屉保留手机高度档位，宽窗让出导航区并区分操作表和长表单', () => {
  const SheetType = { BOTTOM: 0, CENTER: 1 };
  const SheetSize = { MEDIUM: 0, LARGE: 1, FIT_CONTENT: 2 };
  const Placement = { Left: 0, Right: 1 };
  const { WindowInsets, adaptiveSheet } = loadModule('../../entry/src/main/ets/components/WindowInsets.ets', {
    '@kit.ArkUI': { AppStorageV2: { connect: () => layout } }
  }, { SheetType, SheetSize, Placement });
  const layout = new WindowInsets();
  const menu = () => adaptiveSheet({ detents: [SheetSize.MEDIUM, SheetSize.LARGE] });
  layout.resize(599, 800);
  assert.deepEqual(menu(), { preferType: SheetType.BOTTOM, detents: [0, 1] });
  layout.resize(600, 800);
  assert.equal(menu().preferType, SheetType.CENTER);
  assert.equal(menu().width, 480);
  layout.resize(840, 800);
  layout.touchX = 420;
  assert.equal(menu().preferType, undefined);
  assert.equal(menu().placement, Placement.Right);
  assert.equal(menu().width, 372);
  layout.touchX = 810;
  assert.equal(menu().placement, Placement.Left);
  assert.equal(menu().width, 440);
  assert.equal(menu().height, 480);
  layout.resize(1100, 420);
  const editor = adaptiveSheet({ height: SheetSize.LARGE });
  assert.equal(editor.preferType, SheetType.CENTER);
  assert.equal(editor.width, 560);
  assert.ok(editor.height < 420);
  assert.equal(adaptiveSheet({ height: SheetSize.FIT_CONTENT }, true).height, SheetSize.FIT_CONTENT);
});

test('平板跟随系统旋转，普通手机与 PC 保持原方向策略', () => {
  for (const type of ['tablet', 'phone', '2in1']) {
    const device = rotationDevice(type);
    assert.deepEqual(device.changes, type === 'tablet' ? ['system'] : []);
  }
});

test('双折与三折展开后跟随系统旋转，折回单屏恢复竖屏，窗口销毁后不再改变方向', () => {
  const dual = rotationDevice('phone', 2);
  dual.fold(3);
  dual.fold(1);
  dual.fold(2);
  assert.deepEqual(dual.changes, ['portrait', 'system', 'portrait']);
  const triple = rotationDevice('phone', 11);
  triple.fold(1);
  triple.fold(2);
  triple.fold(1);
  triple.fold(11);
  triple.detach();
  triple.fold(2);
  assert.deepEqual(triple.changes, ['system', 'portrait', 'system']);
});

function rotationDevice(deviceType, initial) {
  const changes = [];
  const listeners = new Set();
  const display = {
    FoldStatus: { FOLD_STATUS_UNKNOWN: 0, FOLD_STATUS_FOLDED: 2, FOLD_STATUS_FOLDED_WITH_SECOND_HALF_FOLDED: 22,
      FOLD_STATUS_FOLDED_WITH_SECOND_EXPANDED: 12 },
    isFoldable: () => initial !== undefined,
    getFoldStatus: () => initial,
    on(event, listener) { if (event === 'foldStatusChange') listeners.add(listener); },
    off(event, listener) { if (event === 'foldStatusChange') listeners.delete(listener); }
  };
  const { observeWindowOrientation } = loadModule('../../entry/src/main/ets/pages/WindowOrientation.ets', {
    '@kit.ArkUI': { display, window: { Orientation: { AUTO_ROTATION_UNSPECIFIED: 'system', PORTRAIT: 'portrait' } } },
    '@kit.BasicServicesKit': { deviceInfo: { deviceType, DeviceTypes: { TYPE_PHONE: 'phone', TYPE_TABLET: 'tablet' } } }
  });
  const detach = observeWindowOrientation({ async setPreferredOrientation(value) { changes.push(value); } });
  return { changes, detach, fold(status) { for (const listener of listeners) listener(status); } };
}

test('WindowInsets 在自由多窗与非自由多窗间切换沉浸式布局和避让区，销毁时注销监听', async () => {
  const { WindowInsets } = loadModule('../../entry/src/main/ets/components/WindowInsets.ets', { '@kit.ArkUI': {} });
  const insets = new WindowInsets();
  const areas = () => ({ top: insets.top, bottom: insets.bottom, keyboard: insets.keyboard });
  let density = 2;
  const rect = { width: 1199, height: 1600 };
  const handlers = new Map();
  const fullScreenCalls = [];
  const offCalls = [];
  let avoidTop = 120;
  let avoidBottom = 84;
  const fakeWindow = {
    isInFreeWindowMode() { return false; },
    getWindowProperties() { return { windowRect: rect }; },
    getWindowDensityInfo() { return { customDensity: 0, systemDensity: density }; },
    getUIContext() { throw new Error('loadContent 前没有 UIContext'); },
    getWindowAvoidArea(type) {
      return type === 0 ? { topRect: { height: avoidTop } } : { bottomRect: { height: avoidBottom } };
    },
    async setWindowLayoutFullScreen(value) { fullScreenCalls.push(value); },
    on(event, fn) { handlers.set(event, fn); },
    off(event) { offCalls.push(event); handlers.delete(event); }
  };
  const { observeWindowInsets } = loadModule('../../entry/src/main/ets/pages/WindowInsets.ets', {
    '@kit.ArkUI': { window: { AvoidAreaType: { TYPE_SYSTEM: 0, TYPE_NAVIGATION_INDICATOR: 4 } } },
    '../components/WindowInsets': { windowInsets: () => insets }
  });

  const detach = observeWindowInsets(fakeWindow);
  await flushQueue();
  assert.deepEqual(fullScreenCalls, [true]);
  assert.deepEqual(areas(), { top: 120, bottom: 84, keyboard: 0 });
  assert.deepEqual([insets.widthVp, insets.heightVp, insets.wide, insets.large], [599.5, 800, false, false]);
  const resize = handlers.get('windowSizeChange');
  const previous = [];
  insets.beforeReflow = () => previous.push(insets.widthVp);
  for (const [width, wide, large] of [[1200, true, false], [1679, true, false], [1680, true, true],
    [0, true, true], [1300, true, false], [1199, false, false]]) {
    rect.width = width;
    resize(rect);
    assert.deepEqual([insets.wide, insets.large], [wide, large]);
  }
  assert.deepEqual(previous, [599.5, 839.5, 840, 650]);
  density = 1;
  handlers.get('systemDensityChange')(density);
  assert.equal(insets.large, true);

  // 内外屏切换或窗口状态异常时 getWindowDensityInfo / getWindowProperties 抛错不得冲出回调。
  const origDensity = fakeWindow.getWindowDensityInfo;
  const origProps = fakeWindow.getWindowProperties;
  fakeWindow.getWindowDensityInfo = () => { throw new Error('1300002'); };
  assert.doesNotThrow(() => resize({ width: 800, height: 1200 }));
  assert.equal(insets.widthVp, 1199);
  fakeWindow.getWindowDensityInfo = origDensity;
  fakeWindow.getWindowProperties = () => { throw new Error('1300002'); };
  assert.doesNotThrow(() => handlers.get('systemDensityChange')(2));
  assert.equal(insets.widthVp, 1199);
  fakeWindow.getWindowProperties = origProps;

  handlers.get('keyboardHeightChange')(680);
  assert.equal(insets.keyboard, 680);

  handlers.get('freeWindowModeChange')(true);
  await flushQueue();
  assert.deepEqual(fullScreenCalls, [true, false]);
  assert.deepEqual(areas(), { top: 0, bottom: 0, keyboard: 680 });

  avoidTop = 96;
  handlers.get('avoidAreaChange')();
  assert.deepEqual(areas(), { top: 0, bottom: 0, keyboard: 680 });

  handlers.get('freeWindowModeChange')(false);
  await flushQueue();
  assert.deepEqual(fullScreenCalls, [true, false, true]);
  assert.deepEqual(areas(), { top: 96, bottom: 84, keyboard: 680 });

  detach();
  assert.equal(insets.keyboard, 0);
  resize({ width: 320, height: 700 });
  assert.equal(insets.widthVp, 1199);
  assert.deepEqual(offCalls, ['avoidAreaChange', 'freeWindowModeChange', 'windowStatusChange', 'keyboardHeightChange',
    'windowSizeChange', 'systemDensityChange']);
});

test('保活开关与模式切换即时更新且清除旧失败态，权限弹窗挂起期间仍可关闭且晚到回调不重启', async () => {
  const { env, keep, context } = createKeepFixture({
    taskKeepingSupported: false,
    notificationEnabled: false,
    grantOnRequest: true,
    saved: { backgroundKeep: false }
  });
  await flushQueue();
  keep.sync(true);
  await flushQueue();

  // 权限弹窗尚未返回时，setEnabled(true) 立即完成且允许用户立刻关闭。
  let resolvePrompt;
  env.deferNotificationRequest = new Promise(resolve => { resolvePrompt = resolve; });
  await keep.setEnabled(context, true);
  assert.equal(keep.enabled, true);

  await keep.setEnabled(context, false);
  assert.equal(keep.enabled, false);
  resolvePrompt();
  await flushQueue();
  assert.equal(keep.enabled, false);
  assert.equal(keep.state, 'off');
  assert.equal(env.startedModes.length, 0);

  // 从缺权限导致的 failed 切到音频时，立即清除旧 failed 状态并按最后一次选择生效。
  env.deferNotificationRequest = null;
  env.notificationEnabled = false;
  env.grantOnRequest = false;
  await keep.setEnabled(context, true);
  await flushQueue();
  assert.equal(keep.state, 'failed');

  env.deferFlush = true;
  const pAudio = keep.setMode(context, 'audio');
  assert.equal(keep.mode, 'audio');
  assert.equal(keep.state, 'idle');
  const pPip = keep.setMode(context, 'pip');
  assert.equal(keep.mode, 'pip');
  while (env.flushResolvers.length > 0) {
    env.flushResolvers.shift()();
  }
  await Promise.all([pAudio, pPip]);
  await flushQueue();
  assert.equal(keep.mode, 'pip');
  assert.equal(keep.state, 'active');
  assert.deepEqual(env.startedModes, []);
});
