import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import vm from 'node:vm';
import test, { beforeEach } from 'node:test';
import './vpn-lifecycle-cases.mjs';

const require = createRequire(import.meta.url);
const ts = require(process.env.ARKCLASH_TYPESCRIPT);
const source = readFileSync(new URL('../../entry/src/main/ets/client/CoreClient.ets', import.meta.url), 'utf8');
const compiled = ts.transpileModule(source, {
  fileName: 'CoreClient.ts',
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 }
}).outputText;
const state = {};
class Clock extends Date { static now() { return state.now; } }
const context = { filesDir: '/isolated-fixture', applicationInfo: { name: 'fixture.application' } };
const ready = {
  profile: 'fixture', running: true, intent: 'started', forward: 'running', sessionMode: 'tun',
  tunAttached: true, vpnCreated: true, listenersOpen: true, startedAt: 1, bootId: 'fixture.boot', revision: 1, configRevision: 1,
  mode: 'rule', version: 'fixture'
};
// 绑定宿主只记录每个宿主的首次绑定，与真实模块一致；断开回调由测试直接触发。
const hostBinding = { binds: [], releases: 0, listener: undefined,
  setListener(listener) { this.listener = listener; }, bind(_context, bootId) { if (this.binds.at(-1) !== bootId) this.binds.push(bootId); },
  async release() { this.releases++; } };
// 后台保持只暴露是否持有长时任务；任务申请由真机验证。
const keep = { running: false, wanted: false, restore() {}, foreground() {}, pressureDelayMs() { return 0; },
  setTunnelConnected(connected) { this.connected = connected; },
  syncs: [], sync(wanted) { this.wanted = wanted; this.syncs.push(wanted); } };
// 落盘事件日志的替身：只记录调用，断言关键事件是否写出。
const eventLog = { events: [], initEventLog() {}, async flushEventLog() {}, newEventRun: () => 'run.fixture',
  logEvent(level, name, detail = {}) { eventLog.events.push({ level, name, ...detail }); } };
const kits = {
  '@kit.AbilityKit': {}, '@kit.BasicServicesKit': {}, '../shared/EventLog': eventLog,
  '@kit.CryptoArchitectureKit': { cryptoFramework: {
    createRandom: () => ({ generateRandomSync: () => ({ data: new Uint8Array(16).fill(++state.random) }) })
  } },
  '@kit.NetworkKit': {
    http: {
      RequestMethod: { GET: 'GET', POST: 'POST' }, HttpDataType: { STRING: 0 },
      createHttp: () => ({
        async request(url, options) {
          if (options.method === 'POST') {
            state.commands.push({ url, body: JSON.parse(options.extraData) });
            await state.commandGate;
            if (state.commandReply) return state.commandReply;
            if (state.commandError) throw state.commandError;
            state.status = url.endsWith('/disconnect') ? {
              ...state.status, intent: 'stopped', forward: 'stopped', vpnCreated: false,
              tunAttached: false, listenersOpen: false, startedAt: 0, revision: state.status.revision + 1
            } : { ...state.status, ...ready, bootId: state.status.bootId, listenersOpen: !state.noListeners,
              configRevision: state.status.configRevision, revision: state.status.revision + 1 };
            if (state.commandTimeout) throw new Error('HTTP timeout');
            return { responseCode: 200, result: JSON.stringify(state.status) };
          }
          const status = state.status;
          state.requestingStatus = true;
          await state.statusGate;
          if (status === undefined) { throw new Error('controller unavailable'); }
          return { responseCode: 200, result: JSON.stringify(status) };
        },
        destroy() {}
      })
    },
    vpnExtension: {
      async startVpnExtensionAbility() {
        state.started++;
        await state.startGate;
        if (state.denyAuthorization) { throw undefined; }
        if (state.startError) { throw state.startError; }
        state.active = true;
        state.instance = { secret: state.runtime.secret, instance: `instance.${state.started}` };
      },
      async stopVpnExtensionAbility() {
        state.stopped++;
        if (state.stopError) { throw state.stopError; }
        if (state.stopCleans) { state.receipt = state.runtime.secret; state.active = false; }
      }
    }
  },
  '../shared/Runtime': {
    CONTROLLER_ADDRESS: '127.0.0.1:19090',
    clearCoreStartupStage: async () => { state.startupStage = undefined; },
    readCoreStartupStage: async (_filesDir, secret) =>
      state.startupStage?.secret === secret ? state.startupStage.stage : undefined,
    readRuntime: async () => state.runtime,
    readRuntimeInstance: async () => state.instance,
    wasRuntimeStopped: async (_filesDir, secret) => state.receipt !== undefined && state.receipt === secret,
    takeCoreError: async () => undefined,
    readHostEvidence: async () => ({ others: state.active ? 1 : 0, instance: true, receipt: state.receipt !== undefined }),
    writeRuntime: async (_filesDir, runtime) => {
      state.runtime = runtime;
      state.writingRuntime = true;
      await state.runtimeWriteGate;
    },
    runtimeMayBeActive: async () => state.active && state.receipt !== state.runtime.secret
  },
  '../shared/profiles/Store': {
    async withProfileStorage(_filesDir, operation) { await state.storageGate; return operation(); }
  },
  './VpnNetworkSettings': { async readVpnNetworkSettings() { return state.networkSettings; } },
  './VpnHostBinding': { vpnHostBinding: hostBinding }, './BackgroundKeep': { backgroundKeep: keep },
  './Controller': {}
};
let nextRealmTimer = 1;
const realmTimeouts = new Map();
function fireRealmTimeouts() {
  const entries = [...realmTimeouts.entries()];
  realmTimeouts.clear();
  for (const [, entry] of entries) {
    state.now += entry.milliseconds;
    entry.callback();
  }
}
const module = { exports: {} };
const realm = vm.createContext({
  Date: Clock, Uint8Array, Promise, Error, JSON, Number, Math,
  setTimeout(callback, milliseconds) {
    const id = nextRealmTimer++;
    if (milliseconds >= 5000) {
      realmTimeouts.set(id, { callback, milliseconds });
      return id;
    }
    state.now += milliseconds;
    queueMicrotask(callback);
    return id;
  },
  clearTimeout(id) { realmTimeouts.delete(id); },
  require(name) { assert.ok(name in kits, `unexpected module ${name}`); return kits[name]; },
  module, exports: module.exports
});
vm.runInContext(compiled, realm);
const core = module.exports;

function loadConsumer(relative, bindings, modules = new Map()) {
  const file = new URL(relative, import.meta.url);
  if (modules.has(file.href)) { return modules.get(file.href).exports; }
  const consumer = { exports: {} };
  modules.set(file.href, consumer);
  const source = readFileSync(file, 'utf8')
    .replace(/^\s*@ObservedV2\s*$/gm, '').replace(/@Trace\s+/g, '');
  const code = ts.transpileModule(source, {
    fileName: 'consumer.ts', compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 }
  }).outputText;
  vm.runInNewContext(code, {
    Date: Clock, Promise, Error, JSON, Number, Math, Set, Map,
    canIUse: () => false,
    $r: key => key,
    setTimeout(callback, milliseconds) {
      const id = nextRealmTimer++;
      if (milliseconds >= 5000 && relative.endsWith('CoreClient.ets')) {
        realmTimeouts.set(id, { callback, milliseconds });
        return id;
      }
      state.now += milliseconds;
      queueMicrotask(callback);
      return id;
    },
    clearTimeout(id) { realmTimeouts.delete(id); },
    require(name) {
      if (name in bindings) { return bindings[name]; }
      if (name === '@kit.PerformanceAnalysisKit') { return { hilog: { info() {}, warn() {}, error() {} } }; }
      if (name === '@kit.ConnectivityKit') { return { wifiManager: {} }; }
      assert.ok(name.startsWith('.'), `unexpected consumer module ${name}`);
      return loadConsumer(new URL(`${name}.ets`, file), bindings, modules);
    },
    module: consumer, exports: consumer.exports
  });
  return consumer.exports;
}

const prefs = {
  getSync(key, fallback) { return state.saved[key] ?? fallback; }, hasSync(key) { return key in state.saved; },
  putSync(key, value) { state.saved[key] = value; },
  async flush() { if (state.flushError) { throw new Error('fixture preference storage failure'); } }
};

// 使用真实设置队列和原子写辅助函数，仅在平台写调用处控制提交完成。
const geoSettings = loadConsumer('../../entry/src/main/ets/shared/GeoResources.ets', {
  '@kit.BasicServicesKit': {},
  '@kit.ArkTS': { url: { URL: { parseURL: source => new URL(source) } } },
  '@kit.CoreFileKit': { fileIo: {
    OpenMode: { CREATE: 1, WRITE_ONLY: 2, TRUNC: 4, READ_WRITE: 8 },
    async access() { return false; },
    async readText() {
      if (state.geoText === undefined) throw Object.assign(new Error('missing'), { code: 13900002 });
      return state.geoText;
    },
    async open() { return { fd: 1, async lock() {} }; },
    async write(_fd, text) {
      state.geoWriting = true;
      await state.geoSaveGate;
      if (state.geoSaveError) throw new Error('disk failure');
      state.geoTemporary = text;
      return Buffer.byteLength(text);
    },
    async close() {},
    async rename() { state.geoText = state.geoTemporary; }
  } }
});
const connectionBindings = {
  '@kit.AbilityKit': {}, '@kit.BasicServicesKit': {}, '@kit.NetworkKit': {}, '../shared/EventLog': eventLog,
  '@kit.ArkData': { preferences: { getPreferencesSync: () => prefs } },
  './Controller': {}, './VpnHostBinding': { vpnHostBinding: hostBinding }, './BackgroundKeep': { backgroundKeep: keep },
  './CoreClient': core, './Proxies': { flushProxySelections: async () => {} },
  './Traffic': { traffic: { reset() {} } }, '../shared/Runtime': {
    CONTROLLER_ADDRESS: '127.0.0.1:19090', readRuntime: async () => state.runtime,
    runtimeMayBeActive: async () => state.active
  },
  '../shared/GeoResources': geoSettings
};
const { Connection } = loadConsumer('../../entry/src/main/ets/client/Connection.ets', {
  ...connectionBindings, '../shared/ControllerSocket': { ControllerSocket: class { start() {} stop() {} } }
});
const runControls = loadConsumer('../../entry/src/main/ets/features/home/HomeRunControls.ets', {});

beforeEach(() => {
  realmTimeouts.clear();
  eventLog.events.length = 0;
  Object.assign(state, { now: 1000, started: 0, stopped: 0, status: undefined,
    runtime: { secret: 'fixture-session', stack: 'gvisor', mode: 'rule' },
    receipt: undefined, startError: undefined, stopError: undefined, stopCleans: false,
    active: false, flushError: false, saved: {}, writingRuntime: false,
    instance: { secret: 'fixture-session', instance: 'fixture.instance' },
    random: 0, commands: [], commandGate: Promise.resolve(), commandTimeout: false, commandError: undefined,
    commandReply: undefined,
    noListeners: false,
    denyAuthorization: false, networkSettings: undefined,
    requestingStatus: false, statusGate: Promise.resolve(), startGate: Promise.resolve(),
    runtimeWriteGate: Promise.resolve(), storageGate: Promise.resolve(),
    geoText: undefined, geoTemporary: undefined, geoWriting: false, geoSaveError: false, geoSaveGate: Promise.resolve() });
});

test('DNS 覆写离线按版本提交，在线超时只凭落盘版本确认', async () => {
  let disk;
  let active = false;
  let request;
  let timeoutAfterCommit = true;
  const dns = loadConsumer('../../entry/src/main/ets/client/DnsOverrides.ets', {
    '@kit.AbilityKit': {}, '@kit.BasicServicesKit': {},
    '@kit.ArkTS': { url: { URL: { parseURL: value => new URL(value) } },
      util: { TextEncoder: class { encodeInto(value) { return Buffer.from(value); } } } },
    '@kit.NetworkKit': { http: { RequestMethod: { POST: 'POST' } } },
    '@kit.CoreFileKit': { fileIo: { async readText() {
      if (disk === undefined) throw Object.assign(new Error('missing'), { code: 13900002 });
      return disk;
    } } },
    '../shared/Files': { async writeTextAsync(_path, value) { disk = value; } },
    '../shared/Runtime': { async runtimeMayBeActive() { return active; } },
    '../shared/profiles/Store': { newId: prefix => prefix + ++state.random, withProfileStorage: (_dir, op) => op(),
      async profileDataPath(dir, name) { return dir + '/' + name; } },
    './CoreClient': { async readCoreHostStatus() {
      return active ? { state: 'running', status: { bootId: 'dns.boot' } } : { state: 'stopped' };
    } },
    './Controller': { async call(_dir, _method, route, body) {
      assert.equal(route, '/arkclash/dns/settings');
      request = JSON.parse(body);
      if (timeoutAfterCommit) disk = JSON.stringify(request.settings);
      throw new Error('timeout');
    } }
  });
  const initial = await dns.readDnsOverrides(context.filesDir);
  await assert.rejects(dns.saveDnsOverrides(context, initial.revision, { nameserver: [] }), /dns_override_invalid/);
  await assert.rejects(dns.saveDnsOverrides(context, initial.revision, { 'fake-ip-range6': '198.18.0.1/16' }),
    /dns_override_invalid/);
  await assert.rejects(dns.saveDnsOverrides(context, initial.revision, { listen: '0.0.0.0:53' }), /dns_override_invalid/);
  await assert.rejects(dns.saveDnsOverrides(context, initial.revision, { listen: 'router.lan:1053' }),
    /dns_override_invalid/);
  const policy = dns.parseDnsPolicyText('+.example.test = 1.1.1.1\n+.other.test = 9.9.9.9\n' +
    '+.example.test = https://dns.example.test/dns-query?flag=1');
  assert.throws(() => dns.parseDnsPolicyText('+.example.test'), /dns_override_invalid/);
  assert.deepEqual(JSON.parse(JSON.stringify(policy)), [
    { pattern: '+.example.test', servers: ['1.1.1.1', 'https://dns.example.test/dns-query?flag=1'] },
    { pattern: '+.other.test', servers: ['9.9.9.9'] }
  ]);
  assert.equal(dns.dnsPolicyText(policy),
    '+.example.test = 1.1.1.1\n+.example.test = https://dns.example.test/dns-query?flag=1\n+.other.test = 9.9.9.9');
  const entries = { ipv6: false, 'default-nameserver': ['2001:4860:4860::8888'], fallback: [],
    'nameserver-policy': policy, 'cache-max-size': 0, 'fake-ip-range6': 'fd00::1/64', 'fallback-filter.geoip': false };
  const saved = await dns.saveDnsOverrides(context, initial.revision, entries);
  assert.deepEqual(JSON.parse(disk).entries, JSON.parse(JSON.stringify(entries)));
  await assert.rejects(dns.saveDnsOverrides(context, initial.revision, {}), /dns_override_conflict/);
  active = true;
  const removed = await dns.saveDnsOverrides(context, saved.revision, {});
  assert.equal(request.bootId, 'dns.boot');
  assert.equal(request.expectedRevision, saved.revision);
  assert.deepEqual(JSON.parse(disk), { revision: removed.revision, entries: {} });
  timeoutAfterCommit = false;
  await assert.rejects(dns.saveDnsOverrides(context, removed.revision, { 'prefer-h3': true }), /timeout/);
});

test('连接等待已进入提交的离线配置，取消不会启动扩展', async () => {
  let release;
  let current = true;
  state.storageGate = new Promise(resolve => { release = resolve; });
  const pending = core.startCore(context, 'rule', undefined, () => current);
  await Promise.resolve();
  assert.equal(state.started, 0);
  current = false;
  release();
  await assert.rejects(pending, /启动已取消/);
  assert.equal(state.started, 0);
  assert.equal(state.runtime.secret, 'fixture-session');
});

test('Connection等待真实Geo设置提交后才能启动', async () => {
  let release;
  state.geoSaveGate = new Promise(resolve => { release = resolve; });
  const saving = geoSettings.saveGeoSettings(context.filesDir, geoSettings.defaultGeoSettings());
  const connection = new Connection();
  connection.restore(context);
  state.status = ready;
  const connecting = connection.connect(context);
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(state.geoWriting, true);
  assert.equal(state.started, 0);
  release();
  await saving;
  await connecting;
  assert.equal(state.started, 1);
  assert.equal(JSON.parse(state.geoText).revision, (await geoSettings.readGeoSettings(context.filesDir)).revision);
});

test('Geo保存等待期间断开仅取消转发，预热核心继续就绪', async () => {
  let release;
  state.status = warm;
  state.geoSaveGate = new Promise(resolve => { release = resolve; });
  const saving = geoSettings.saveGeoSettings(context.filesDir, geoSettings.defaultGeoSettings());
  const connection = new Connection();
  connection.restore(context);
  const connecting = connection.connect(context);
  await new Promise(resolve => setImmediate(resolve));
  const stopping = connection.disconnect(context);
  release();
  await Promise.all([saving, connecting, stopping]);
  assert.equal(state.started, 1);
  assert.equal(state.stopped, 0);
  assert.equal(connection.coreReady, true);
  assert.equal(connection.connected, false);
  assert.equal(state.commands.some(command => command.url.endsWith('/connect')), false);
});

test('Geo保存失败阻止连接，显式恢复后屏障可再次使用', async () => {
  state.geoSaveError = true;
  await assert.rejects(geoSettings.saveGeoSettings(context.filesDir, geoSettings.defaultGeoSettings()), /geo_io/);
  const connection = new Connection();
  connection.restore(context);
  await assert.rejects(connection.connect(context), /geo_io/);
  assert.equal(state.started, 0);
  state.geoSaveError = false;
  await geoSettings.resetGeoSettings(context.filesDir);
  await geoSettings.flushGeoSettings();
});

test('只有controller可达且没有TUN时不能宣称连接成功', async () => {
  state.status = { ...ready, tunAttached: false, forward: 'stopped', running: false };
  state.stopCleans = true;
  await assert.rejects(core.startCore(context, 'rule', undefined, () => true), /启动超时/);
});

test('TUN和内核同时就绪才返回成功', async () => {
  state.status = ready;
  const { status: result } = await core.startCore(context, 'rule', undefined, () => true);
  assert.equal(result.bootId, ready.bootId);
  assert.equal(result.tunAttached, true);
});

test('controller失联且没有清理回执时停止失败', async () => {
  state.active = true;
  await assert.rejects(core.stopCore(context), /尚未确认代理已停止/);
});

test('同会话清理完成允许确认controller关闭后的停止', async () => {
  state.receipt = state.runtime.secret;
  await core.stopCore(context);
});

test('旧会话回执不能把当前会话误判为已停止', async () => {
  state.active = true;
  state.receipt = 'previous-session';
  await assert.rejects(core.stopCore(context), /尚未确认代理已停止/);
});

test('系统停止失败且内核仍运行时传播错误', async () => {
  state.active = true;
  state.status = ready;
  state.stopError = new Error('fixture system stop rejected');
  await assert.rejects(core.stopCore(context), /fixture system stop rejected/);
});

test('启动初始空快照不能证明系统VPN已销毁', async () => {
  state.active = true;
  state.status = { ...ready, running: false, tunAttached: false, listenersOpen: false, bootId: '', revision: 0 };
  await assert.rejects(core.stopCore(context), /尚未确认代理已停止/);
});

test('扩展启动前失败后，下一次按钮动作可直接连接', async () => {
  const connection = new Connection();
  connection.restore(context);
  state.startError = new Error('fixture extension start rejected');
  await assert.rejects(connection.connect(context), /fixture extension start rejected/);
  assert.equal(runControls.homeShouldStopRuntime(connection.intent, connection.forward,
    connection.listenersOpen, connection.tunAttached, connection.vpnCreated, connection.hostState), false);
  state.startError = undefined;
  state.status = ready;
  await connection.connect(context);
  assert.equal(connection.connected, true);
  assert.equal(state.started, 2);
  assert.equal(state.stopped, 0);
});

test('配置没有入站端口时，TUN 和系统 VPN 就绪即确认连接', async () => {
  const connection = new Connection();
  connection.restore(context);
  state.status = { ...ready, intent: 'stopped', forward: 'stopped', tunAttached: false, vpnCreated: false,
    listenersOpen: false, startedAt: 0 };
  state.active = true;
  state.noListeners = true;
  await connection.connect(context);
  assert.equal(connection.listenersOpen, false);
  assert.equal(connection.connected, true);
  assert.equal(connection.error, '');
});

test('连接耗时保存失败不会撤销已确认的转发事实', async () => {
  const connection = new Connection();
  connection.restore(context);
  state.status = ready;
  state.flushError = true;
  await connection.connect(context);
  assert.equal(connection.connected, true);
  assert.equal(connection.tunAttached, true);
  assert.equal(connection.forward, 'running');
  assert.equal(connection.intent, 'started');
});

test('controller失联但宿主未清理时不能退回离线配置写入', async () => {
  const connection = new Connection();
  connection.restore(context);
  state.status = ready;
  await connection.connect(context);
  state.active = true;
  state.status = undefined;
  await assert.rejects(connection.recheck(context), /尚未确认代理状态/);
  assert.equal(connection.tunAttached, true);
  assert.equal(connection.hostState, 'unknown');
  assert.equal(connection.offlineWritable, false);
  state.active = false;
  assert.equal(await connection.recheck(context), false);
  assert.equal(connection.intent, 'stopped');
  assert.equal(connection.tunAttached, false);
  assert.equal(connection.hostState, 'stopped');
  assert.equal(connection.offlineWritable, true);
});

test('真实核心已运行但尚未附加TUN时配置操作仍交给核心', async () => {
  const connection = new Connection();
  connection.restore(context);
  state.status = { ...ready, tunAttached: false };
  state.active = true;
  assert.equal(await connection.recheck(context), true);
  assert.equal(connection.connected, false);
});

test('系统复用secret重建扩展后，旧实例及迟到清理回执都不算新实例停止', async () => {
  const { fixture, runtime } = runtimeFixture();
  fixture.processes = [{ pid: 41 }, { pid: 87 }];
  await runtime.writeRuntime('/fixture', { secret: 'same-secret', stack: 'gvisor', mode: 'rule' });
  await runtime.beginRuntimeInstance('/fixture', 'same-secret', 'instance.one');
  assert.equal(await runtime.runtimeMayBeActive('/fixture'), true);
  await runtime.writeRuntimeStopped('/fixture', 'same-secret', 'instance.one');
  assert.equal(await runtime.wasRuntimeStopped('/fixture', 'same-secret'), true);
  assert.equal(await runtime.runtimeMayBeActive('/fixture'), false);
  await runtime.beginRuntimeInstance('/fixture', 'same-secret', 'instance.two');
  assert.equal(await runtime.wasRuntimeStopped('/fixture', 'same-secret'), false);
  assert.equal(await runtime.runtimeMayBeActive('/fixture'), true);
  await runtime.writeRuntimeStopped('/fixture', 'same-secret', 'instance.one');
  assert.equal(await runtime.wasRuntimeStopped('/fixture', 'same-secret'), false);
  await runtime.writeRuntimeStopped('/fixture', 'same-secret', 'instance.two');
  assert.equal(await runtime.wasRuntimeStopped('/fixture', 'same-secret'), true);
  assert.equal(await runtime.wasRuntimeStopped('/fixture', 'different-secret'), false);
});

test('订阅在异步读盘期间停止后不会打开迟到WebSocket', async () => {
  let release;
  const storage = new Promise(resolve => { release = resolve; });
  let opened = 0;
  const { ControllerSocket } = loadConsumer('../../entry/src/main/ets/shared/ControllerSocket.ets', {
    '@kit.NetworkKit': { webSocket: { createWebSocket() { opened++; return {}; } } },
    './Runtime': { readRuntime: async () => { await storage; return state.runtime; } }
  });
  const socket = new ControllerSocket('/traffic', () => {});
  socket.start(context.filesDir);
  socket.stop();
  release();
  for (let index = 0; index < 5; index++) await Promise.resolve();
  assert.equal(opened, 0);
  assert.equal(socket.active, false);
});

test('探测在异步读盘期间取消后不创建网络请求', { timeout: 5000 }, async () => {
  let release;
  const storage = new Promise(resolve => { release = resolve; });
  let entered;
  const reading = new Promise(resolve => { entered = resolve; });
  let opened = 0;
  const { RoutedProbeRequest } = loadConsumer('../../entry/src/main/ets/client/RoutedProbe.ets', {
    '@kit.BasicServicesKit': {}, '@kit.ArkTS': {},
    '@kit.NetworkKit': { http: { createHttp() { opened++; return {}; } } },
    '../shared/Runtime': {
      CONTROLLER_ADDRESS: '127.0.0.1:19090',
      readRuntime: async () => { entered(); await storage; return state.runtime; }
    }
  });
  const request = new RoutedProbeRequest();
  const pending = request.run(context.filesDir,
    { url: 'https://example.invalid/', method: 'GET', bodyMode: 'none' }, 1000, true);
  await reading;
  assert.equal(opened, 0);
  request.cancel();
  release();
  await assert.rejects(pending, error => error.reason === 'cancelled');
  assert.equal(opened, 0);
});

test('运行配置异步写入期间取消后不会启动扩展', async () => {
  let release;
  let current = true;
  state.runtimeWriteGate = new Promise(resolve => { release = resolve; });
  const pending = core.startCore(context, 'rule', undefined, () => current);
  while (!state.writingRuntime) await Promise.resolve();
  current = false;
  release();
  await assert.rejects(pending, /启动已取消/);
  assert.equal(state.started, 0);
});

test('未知宿主拒绝运行偏好写入，确认停止后恢复', async () => {
  const connection = new Connection();
  connection.restore(context);
  state.status = ready;
  await connection.connect(context);
  const saved = { ...state.saved };
  state.status = undefined;
  await assert.rejects(connection.recheck(context), /尚未确认代理状态/);
  await assert.rejects(connection.changeMode('global'), /尚未确认代理状态/);
  await assert.rejects(connection.changeAllowLan(true), /尚未确认代理状态/);
  assert.deepEqual(state.saved, saved);
  state.active = false;
  assert.equal(await connection.recheck(context), false);
  await connection.changeMode('global');
  assert.equal(state.saved.outboundMode, 'global');
});

function runtimeFixture() {
  const files = new Map();
  const fixture = { processes: [{ pid: 41 }], processError: undefined, duringQuery: undefined };
  const runtime = loadConsumer('../../entry/src/main/ets/shared/Runtime.ets', {
    '@kit.AbilityKit': { appManager: { async getRunningProcessInformation() {
      if (fixture.processError) throw fixture.processError;
      await fixture.duringQuery?.();
      return fixture.processes;
    } } },
    '@kit.ArkTS': { process: { pid: 41 } },
    '@kit.CoreFileKit': { fileIo: { access: async path => files.has(path) } },
    './Files': {
      writeTextAsync: async (path, text) => { files.set(path, text); },
      readText: async path => files.get(path)
    }
  });
  return { files, fixture, runtime };
}

test('桌面卡片进程必须同时匹配名称和 PID，额外进程仍需保守判定', async () => {
  const { files, fixture, runtime } = runtimeFixture();
  const ui = { pid: 41, processName: 'fixture' };
  const form = { pid: 87, processName: 'fixture:form' };
  const marker = '/fixture/desktop-form-process.json';
  await runtime.beginRuntimeInstance('/fixture', 'old', 'old.instance');
  fixture.processes = [ui, form];
  for (const text of [undefined, '{', 'null', '{}', JSON.stringify({ pid: 87, name: '' })]) {
    if (text === undefined) files.delete(marker);
    else files.set(marker, text);
    assert.equal(await runtime.runtimeMayBeActive('/fixture'), true);
  }
  files.set(marker, JSON.stringify({ pid: form.pid, name: form.processName }));
  assert.equal(await runtime.runtimeMayBeActive('/fixture'), false);
  for (const processes of [
    [ui, { ...form, pid: 88 }], [ui, { ...form, processName: 'fixture:vpn' }],
    [ui, form, { pid: 89, processName: 'fixture:vpn' }], [form]
  ]) {
    fixture.processes = processes;
    assert.equal(await runtime.runtimeMayBeActive('/fixture'), true, JSON.stringify(processes));
  }
  fixture.processes = [ui, form];
  fixture.duringQuery = () => runtime.beginRuntimeInstance('/fixture', 'new', 'new.instance');
  assert.equal(await runtime.runtimeMayBeActive('/fixture'), true);
});

test('独立源码编辑器子进程与桌面卡片进程可同时识别，仍保守拦截未知进程', async () => {
  const { files, fixture, runtime } = runtimeFixture();
  const ui = { pid: 41, processName: 'fixture' };
  const form = { pid: 87, processName: 'fixture:form' };
  const editor = { pid: 93, processName: 'fixture:embeddedUI' };
  const formMarker = '/fixture/desktop-form-process.json';
  const editorMarker = '/fixture/source-editor-process.json';
  await runtime.beginRuntimeInstance('/fixture', 'old', 'old.instance');

  files.set(editorMarker, JSON.stringify({ pid: editor.pid, name: editor.processName }));
  fixture.processes = [ui, editor];
  assert.equal(await runtime.runtimeMayBeActive('/fixture'), false);

  files.set(formMarker, JSON.stringify({ pid: form.pid, name: form.processName }));
  fixture.processes = [ui, form, editor];
  assert.equal(await runtime.runtimeMayBeActive('/fixture'), false);

  fixture.processes = [ui, form, editor, { pid: 99, processName: 'fixture:vpn' }];
  assert.equal(await runtime.runtimeMayBeActive('/fixture'), true);

  files.set(editorMarker, '{');
  fixture.processes = [ui, editor];
  assert.equal(await runtime.runtimeMayBeActive('/fixture'), true);
});

test('异常死亡及设备重启留下的实例由系统进程证据恢复，不删除运行文件', async () => {
  const { files, fixture, runtime } = runtimeFixture();
  await runtime.beginRuntimeInstance('/fixture', 'old-secret', 'old-instance');
  fixture.processes = [{ pid: 41 }, { pid: 87 }];
  assert.equal(await runtime.runtimeMayBeActive('/fixture'), true);
  fixture.processes = [{ pid: 41 }];
  assert.equal(await runtime.runtimeMayBeActive('/fixture'), false);
  assert.equal(files.has('/fixture/runtime-instance.json'), true);
  assert.equal(files.has('/fixture/runtime-stopped.json'), false);
  assert.equal(await runtime.wasRuntimeStopped('/fixture', 'old-secret'), false);
});

test('活宿主失联、PID复用、系统查询失败或未包含调用方均不能证明停止', async () => {
  const { fixture, runtime } = runtimeFixture();
  await runtime.beginRuntimeInstance('/fixture', 'session', 'instance');
  fixture.processes = [{ pid: 41 }, { pid: 87 }];
  assert.equal(await runtime.runtimeMayBeActive('/fixture'), true);
  fixture.processError = new Error('system process query unavailable');
  assert.equal(await runtime.runtimeMayBeActive('/fixture'), true);
  fixture.processError = undefined;
  fixture.processes = [];
  assert.equal(await runtime.runtimeMayBeActive('/fixture'), true);
});

test('系统查询期间扩展换代时旧进程缺席不能证明新实例停止', async () => {
  const { fixture, runtime } = runtimeFixture();
  await runtime.beginRuntimeInstance('/fixture', 'session', 'instance.one');
  fixture.duringQuery = async () => runtime.beginRuntimeInstance('/fixture', 'session', 'instance.two');
  assert.equal(await runtime.runtimeMayBeActive('/fixture'), true);
});

test('首次进入未知状态不会自行生成启动意图，死宿主恢复后直接启动', async () => {
  const connection = new Connection();
  connection.restore(context);
  state.active = true;
  await assert.rejects(connection.recheck(context), /尚未确认代理状态/);
  assert.equal(connection.intent, 'stopped');
  assert.equal(connection.offlineWritable, false);
  assert.equal(runControls.homeRuntimeAppearsStarted(connection.intent, connection.forward,
    connection.listenersOpen, connection.tunAttached, connection.vpnCreated, connection.hostState), false);
  assert.equal(runControls.homeShouldStopRuntime(connection.intent, connection.forward,
    connection.listenersOpen, connection.tunAttached, connection.vpnCreated, connection.hostState), true);
  assert.equal(runControls.homeRunActionLabel(connection.intent, connection.forward,
    connection.listenersOpen, connection.tunAttached, connection.vpnCreated, connection.hostState), 'app.string.dash_runtime_stop_confirm');
  state.active = false;
  assert.equal(await connection.recheck(context), false);
  state.status = ready;
  await connection.connect(context);
  assert.equal(connection.connected, true);
});

test('停止已异常死亡的宿主不用等待永远不会出现的清理回执', async () => {
  state.active = false;
  await core.stopCore(context);
  assert.equal(state.now, 1000);
});

test('runtime写入和系统启动回调等待期间，所有消费者都保留未知宿主', async () => {
  let releaseWrite;
  let releaseStart;
  state.runtimeWriteGate = new Promise(resolve => { releaseWrite = resolve; });
  state.startGate = new Promise(resolve => { releaseStart = resolve; });
  state.status = ready;
  const pending = core.startCore(context, 'rule', undefined, () => true);
  while (!state.writingRuntime) await Promise.resolve();
  assert.equal((await core.readCoreHostStatus(context)).state, 'unknown');
  const observer = new Connection();
  observer.restore(context);
  await assert.rejects(observer.recheck(context), /尚未确认代理状态/);
  assert.equal(observer.offlineWritable, false);
  releaseWrite();
  while (state.started === 0) await Promise.resolve();
  assert.equal(state.active, false);
  assert.equal((await core.readCoreHostStatus(context)).state, 'unknown');
  releaseStart();
  await pending;
  assert.equal((await core.readCoreHostStatus(context)).state, 'running');
});

test('停止早于系统创建VPN进程时等待晚到启动收尾，不接受迟到成功', async () => {
  let releaseStart;
  state.startGate = new Promise(resolve => { releaseStart = resolve; });
  state.status = ready;
  state.stopCleans = true;
  const starting = core.startCore(context, 'rule', undefined, () => true);
  const rejected = assert.rejects(starting, /启动已取消/);
  while (state.started === 0) await Promise.resolve();
  let stopped = false;
  const stopping = core.stopCore(context).then(() => { stopped = true; });
  for (let turn = 0; turn < 10; turn++) await Promise.resolve();
  assert.equal(stopped, false);
  assert.equal((await core.readCoreHostStatus(context)).state, 'unknown');
  releaseStart();
  await Promise.all([rejected, stopping]);
  assert.equal(state.active, false);
  assert.equal((await core.readCoreHostStatus(context)).state, 'stopped');
});

test('晚到HTTP运行快照不能越过secret或实例换代', async () => {
  for (const change of ['secret', 'instance']) {
    let releaseStatus;
    state.requestingStatus = false;
    state.statusGate = new Promise(resolve => { releaseStatus = resolve; });
    state.status = ready;
    state.instance = { secret: state.runtime.secret, instance: 'instance.one' };
    const pending = core.probeCore(context);
    while (!state.requestingStatus) await Promise.resolve();
    if (change === 'secret') state.runtime = { ...state.runtime, secret: 'new-secret' };
    else state.instance = { secret: state.runtime.secret, instance: 'instance.two' };
    releaseStatus();
    assert.equal(await pending, undefined);
  }
});

test('已发出的就绪请求在取消后返回成功也不能成为连接成功', async () => {
  let releaseStatus;
  let current = true;
  state.statusGate = new Promise(resolve => { releaseStatus = resolve; });
  state.status = ready;
  state.stopCleans = true;
  const pending = core.startCore(context, 'rule', undefined, () => current);
  const rejected = assert.rejects(pending, /启动已取消/);
  while (!state.requestingStatus) await Promise.resolve();
  current = false;
  releaseStatus();
  await rejected;
  assert.equal(state.active, false);
});

test('系统查询期间runtime会话改变会丢弃旧的停止证据', async () => {
  const { fixture, runtime } = runtimeFixture();
  await runtime.writeRuntime('/fixture', { secret: 'old-secret', stack: 'gvisor', mode: 'rule' });
  await runtime.beginRuntimeInstance('/fixture', 'old-secret', 'old-instance');
  fixture.duringQuery = async () => runtime.writeRuntime('/fixture', {
    secret: 'new-secret', stack: 'gvisor', mode: 'rule'
  });
  assert.equal(await runtime.runtimeMayBeActive('/fixture'), true);
});

function runtimeConsumers() {
  const { files, fixture, runtime } = runtimeFixture();
  const localContext = { ...context, filesDir: '/fixture' };
  Object.assign(fixture, { starts: 0, stops: 0, stopCleans: true, stopError: undefined });
  const network = { ...kits['@kit.NetworkKit'], vpnExtension: {
    async startVpnExtensionAbility() {
      fixture.starts++;
      fixture.processes = [{ pid: 41 }, { pid: 87 }];
      const config = await runtime.readRuntime('/fixture');
      await runtime.beginRuntimeInstance('/fixture', config.secret, `instance.${fixture.starts}`);
    },
    async stopVpnExtensionAbility() {
      fixture.stops++;
      if (fixture.stopError) throw fixture.stopError;
      if (fixture.stopCleans) {
        const instance = await runtime.readRuntimeInstance('/fixture');
        if (instance) await runtime.writeRuntimeStopped('/fixture', instance.secret, instance.instance);
        fixture.processes = [{ pid: 41 }];
      }
    }
  } };
  const client = loadConsumer('../../entry/src/main/ets/client/CoreClient.ets', {
    ...kits, '@kit.NetworkKit': network, '../shared/Runtime': runtime
  });
  const { Connection: ConsumerConnection } = loadConsumer('../../entry/src/main/ets/client/Connection.ets', {
    '@kit.AbilityKit': {}, '@kit.BasicServicesKit': {}, '@kit.NetworkKit': {}, '../shared/EventLog': eventLog,
    '@kit.ArkData': { preferences: { getPreferencesSync: () => prefs } },
    './Controller': {}, '../shared/ControllerSocket': { ControllerSocket: class { start() {} stop() {} } },
    './CoreClient': client, './Proxies': { flushProxySelections: async () => {} },
    './Traffic': { traffic: { reset() {} } }, '../shared/Runtime': runtime,
    './VpnHostBinding': { vpnHostBinding: hostBinding }, './BackgroundKeep': { backgroundKeep: keep },
    '../shared/GeoResources': geoSettings
  });
  const connection = new ConsumerConnection();
  connection.restore(localContext);
  return { files, fixture, runtime, client, connection, context: localContext };
}

test('真实Connection和CoreClient恢复异常死亡实例后可启停，重进页面不自动启动', async () => {
  const { files, fixture, runtime, client, connection, context: localContext } = runtimeConsumers();
  await runtime.writeRuntime('/fixture', { secret: 'old-secret', stack: 'gvisor', mode: 'rule' });
  await runtime.beginRuntimeInstance('/fixture', 'old-secret', 'dead-instance');
  assert.equal(await connection.recheck(localContext), false);
  assert.equal(connection.intent, 'stopped');
  assert.equal(connection.offlineWritable, true);
  assert.equal(fixture.starts, 0);
  assert.equal(files.has('/fixture/runtime-instance.json'), true);
  state.status = ready;
  await connection.connect(localContext);
  assert.equal(connection.connected, true);
  state.status = undefined;
  await assert.rejects(connection.recheck(localContext), /尚未确认代理状态/);
  assert.equal(connection.offlineWritable, false);
  assert.equal(connection.intent, 'started');
  await connection.disconnect(localContext);
  assert.equal(connection.intent, 'stopped');
  assert.equal(connection.offlineWritable, true);
  assert.equal((await client.readCoreHostStatus(localContext)).state, 'stopped');
});

test('真实消费者遇到复用secret的新活实例时拒绝旧清理回执，保留停止入口', async () => {
  const { fixture, runtime, connection, context: localContext } = runtimeConsumers();
  await runtime.writeRuntime('/fixture', { secret: 'same-secret', stack: 'gvisor', mode: 'rule' });
  await runtime.beginRuntimeInstance('/fixture', 'same-secret', 'instance.one');
  await runtime.writeRuntimeStopped('/fixture', 'same-secret', 'instance.one');
  await runtime.beginRuntimeInstance('/fixture', 'same-secret', 'instance.two');
  fixture.processes = [{ pid: 41 }, { pid: 87 }];
  fixture.stopError = new Error('system refused stop');
  await assert.rejects(connection.recheck(localContext), /尚未确认代理状态/);
  assert.equal(connection.intent, 'stopped');
  assert.equal(connection.offlineWritable, false);
  assert.equal(runControls.homeShouldStopRuntime(connection.intent, connection.forward,
    connection.listenersOpen, connection.tunAttached, connection.vpnCreated, connection.hostState), true);
  await assert.rejects(connection.disconnect(localContext), /system refused stop/);
  assert.equal(connection.hostState, 'unknown');
  fixture.stopError = undefined;
  await connection.disconnect(localContext);
  assert.equal(connection.offlineWritable, true);
});

test('真实Connection不发布跨扩展实例晚到的旧boot，重查后只采用新boot', async () => {
  const { fixture, runtime, connection, context: localContext } = runtimeConsumers();
  await runtime.writeRuntime('/fixture', { secret: 'same-secret', stack: 'gvisor', mode: 'rule' });
  await runtime.beginRuntimeInstance('/fixture', 'same-secret', 'instance.one');
  fixture.processes = [{ pid: 41 }, { pid: 87 }];
  let releaseStatus;
  state.status = { ...ready, bootId: 'old.boot' };
  state.statusGate = new Promise(resolve => { releaseStatus = resolve; });
  const pending = connection.recheck(localContext);
  const rejected = assert.rejects(pending, /尚未确认代理状态/);
  while (!state.requestingStatus) await Promise.resolve();
  await runtime.beginRuntimeInstance('/fixture', 'same-secret', 'instance.two');
  releaseStatus();
  await rejected;
  assert.equal(connection.bootId, '');
  assert.equal(connection.offlineWritable, false);
  state.status = { ...ready, bootId: 'new.boot' };
  state.statusGate = Promise.resolve();
  assert.equal(await connection.recheck(localContext), true);
  assert.equal(connection.bootId, 'new.boot');
});

test('缺少本UI的非空列表和不带secret的伪回执都保持未知', async () => {
  const { files, fixture, runtime } = runtimeFixture();
  fixture.processes = [{ pid: 87 }];
  files.set('/fixture/runtime-instance.json', JSON.stringify({ instance: 'invalid' }));
  files.set('/fixture/runtime-stopped.json', JSON.stringify({ instance: 'invalid' }));
  assert.equal(await runtime.wasRuntimeStopped('/fixture', undefined), false);
  assert.equal(await runtime.runtimeMayBeActive('/fixture'), true);
});

test('旧安装只有runtime及新扩展尚未写实例时，有其它本应用进程仍为未知', async () => {
  const { fixture, runtime, client, connection, context: localContext } = runtimeConsumers();
  await runtime.writeRuntime('/fixture', { secret: 'legacy-secret', stack: 'gvisor', mode: 'rule' });
  fixture.processes = [{ pid: 41 }, { pid: 87 }];
  assert.equal((await client.readCoreHostStatus(localContext)).state, 'unknown');
  await assert.rejects(connection.recheck(localContext), /尚未确认代理状态/);
  assert.equal(connection.offlineWritable, false);
  assert.equal(connection.intent, 'stopped');
  fixture.processes = [{ pid: 41 }];
  assert.equal(await connection.recheck(localContext), false);
  assert.equal(connection.offlineWritable, true);
});

test('诊断配置身份不随普通运行revision变化，旧快照不得回退身份', () => {
  const connection = new Connection();
  connection.applyStatus({ ...ready, revision: 10, configRevision: 4 });
  const route = connection.routeRevision;
  connection.applyStatus({ ...ready, revision: 11, configRevision: 4 });
  assert.notEqual(connection.routeRevision, route);
  assert.equal(connection.configRevision, 4);
  connection.applyStatus({ ...ready, revision: 9, configRevision: 99 });
  assert.equal(connection.configRevision, 4);
  connection.applyStatus({ ...ready, bootId: 'new.diagnostics.boot', revision: 1, configRevision: 1 });
  assert.equal(connection.bootId, 'new.diagnostics.boot');
  assert.equal(connection.configRevision, 1);
  connection.applyStopped();
  assert.equal(connection.configRevision, 0);
});

const warmStatus = (bootId) => ({ ...ready, bootId, intent: 'stopped', forward: 'stopped',
  vpnCreated: false, tunAttached: false, listenersOpen: false, startedAt: 0 });

async function settle(done) {
  for (let i = 0; i < 2000 && !done(); ++i) {
    await new Promise(resolve => setImmediate(resolve));
  }
}

// 系统直接结束宿主进程：只剩界面进程，不写停止回执；下一次启动换新的 bootId。
function reclaimHost(fixture, bootId) {
  fixture.processes = [{ pid: 41 }];
  state.status = warmStatus(bootId);
}

async function connectedConsumers() {
  const consumers = runtimeConsumers();
  hostBinding.binds = [];
  state.status = warmStatus('boot.1');
  consumers.connection.foreground = true;
  await consumers.connection.connect(consumers.context);
  assert.equal(consumers.connection.connected, true);
  return consumers;
}

test('绑定断开且宿主没有停止回执时，前台立即恢复连接并重新绑定新宿主', async () => {
  const { fixture, connection } = await connectedConsumers();
  assert.deepEqual(hostBinding.binds, ['boot.1']);
  reclaimHost(fixture, 'boot.2');
  hostBinding.listener('boot.1');
  await settle(() => connection.connected && connection.bootId === 'boot.2');
  assert.equal(fixture.starts, 2);
  assert.equal(connection.connected, true);
  assert.deepEqual(hostBinding.binds, ['boot.1', 'boot.2']);
});

test('宿主留下停止回执、用户已断开或界面在后台时，绑定断开不重新拉起宿主', async () => {
  const receipt = await connectedConsumers();
  const instance = await receipt.runtime.readRuntimeInstance('/fixture');
  await receipt.runtime.writeRuntimeStopped('/fixture', instance.secret, instance.instance);
  receipt.fixture.processes = [{ pid: 41 }];
  hostBinding.listener('boot.1');
  await settle(() => !receipt.connection.connected);
  assert.equal(receipt.fixture.starts, 1);
  assert.equal(receipt.connection.intent, 'stopped');

  const disconnected = await connectedConsumers();
  await disconnected.connection.disconnect(disconnected.context);
  reclaimHost(disconnected.fixture, 'boot.2');
  hostBinding.listener('boot.1');
  await settle(() => disconnected.connection.hostState === 'stopped');
  assert.equal(disconnected.fixture.starts, 1);

  const background = await connectedConsumers();
  background.connection.foreground = false;
  reclaimHost(background.fixture, 'boot.2');
  hostBinding.listener('boot.1');
  await settle(() => false);
  assert.equal(background.fixture.starts, 1);
});

test('连接途中的中间状态不释放后台保持，连接失败时释放', async () => {
  keep.syncs = [];
  const { connection, context: localContext } = await connectedConsumers();
  assert.deepEqual(keep.syncs.filter((wanted, i) => i === 0 || wanted !== keep.syncs[i - 1]), [true]);
  await connection.disconnect(localContext);
  state.commandError = new Error('fixture platform refused');
  await assert.rejects(connection.connect(localContext));
  assert.equal(keep.wanted, false);
});

test('后台保持持有长时任务时，界面在后台也立即恢复连接，用户断开后释放任务', async () => {
  const { fixture, connection, context: localContext } = await connectedConsumers();
  assert.equal(keep.wanted, true);
  connection.foreground = false;
  keep.running = true;
  try {
    reclaimHost(fixture, 'boot.2');
    hostBinding.listener('boot.1');
    await settle(() => connection.connected && connection.bootId === 'boot.2');
    assert.equal(fixture.starts, 2);
    assert.equal(keep.wanted, true);
    await connection.disconnect(localContext);
    assert.equal(keep.wanted, false);
  } finally {
    keep.running = false;
  }
});

test('30 分钟内宿主反复退出时最多恢复 4 次，间隔逐次拉长', async () => {
  const { fixture, connection } = await connectedConsumers();
  const begin = state.now;
  for (let i = 2; i <= 6; ++i) {
    const lost = connection.bootId;
    reclaimHost(fixture, `boot.${i}`);
    hostBinding.listener(lost);
    await settle(() => connection.bootId === `boot.${i}` && connection.connected);
  }
  assert.equal(fixture.starts, 5);
  assert.ok(state.now - begin >= 2000 + 15000 + 60000 + 300000);
  assert.equal(connection.bootId, 'boot.5');
});

test('旧运行文件不恢复历史连接意图', async () => {
  const { files, runtime } = runtimeFixture();
  files.set('/fixture/runtime.json', JSON.stringify({
    secret: 'legacy-secret', stack: 'gvisor', mode: 'rule', vpnIntent: 'started'
  }));
  const config = await runtime.readRuntime('/fixture');
  assert.equal(config.vpnIntent, 'stopped');
  assert.equal(config.vpnOperation, '');
});

test('偏好短提交保留后来写入的断开操作 token 和网络快照', async () => {
  let release;
  state.storageGate = new Promise(resolve => { release = resolve; });
  state.runtime = { secret: 'session', stack: 'gvisor', mode: 'rule',
    vpnIntent: 'started', vpnOperation: 'connect-operation' };
  const saving = core.updateRuntimeOptions(context.filesDir, 'global', true);
  state.runtime = { ...state.runtime, vpnIntent: 'stopped', vpnOperation: 'disconnect-operation',
    network: { stack: 'mixed', mtu: 1400 } };
  release();
  await saving;
  assert.equal(state.runtime.vpnIntent, 'stopped');
  assert.equal(state.runtime.vpnOperation, 'disconnect-operation');
  assert.equal(state.runtime.mode, 'global');
  assert.equal(state.runtime.allowLan, true);
  assert.deepEqual(state.runtime.network, { stack: 'mixed', mtu: 1400 });
});

const warm = { ...ready, intent: 'stopped', forward: 'stopped', tunAttached: false,
  vpnCreated: false, listenersOpen: false, startedAt: 0 };

test('预热允许空配置，不连接VPN且复用同一认证实例', async () => {
  const connection = new Connection();
  connection.restore(context);
  state.status = { ...warm, profile: '' };
  await connection.ensureReady(context);
  assert.equal(connection.coreReady, true);
  assert.equal(connection.connected, false);
  assert.equal(connection.coreStarting, false);
  assert.equal(connection.state, 0);
  assert.equal(state.commands.length, 0);
  const secret = state.runtime.secret;
  await connection.ensureReady(context);
  assert.equal(state.started, 1);
  assert.equal(state.runtime.secret, secret);
});

test('诊断捕获绑定已挂载的UI接收端和认证boot，不随前后台、普通断开或配置切换停止', async () => {
  const captures = [];
  const { Connection: CaptureConnection } = loadConsumer('../../entry/src/main/ets/client/Connection.ets', {
    ...connectionBindings,
    './Runtime': connectionBindings['../shared/Runtime'],
    '@kit.NetworkKit': {
      connection: { createNetConnection: () => ({ on() {}, register(done) { done(); }, unregister() {} }) },
      webSocket: { createWebSocket() {
        const handlers = new Map();
        return {
          closed: false,
          on(name, listener) { handlers.set(name, listener); },
          off(name) { handlers.delete(name); },
          async connect(address, options) {
            const url = new URL(address);
            if (url.pathname === '/arkclash/diagnostics/capture') {
              assert.equal(options.header.Authorization, 'Bearer fixture-session');
              assert.deepEqual([...url.searchParams.keys()], ['expectedBootId']);
              captures.push({ boot: url.searchParams.get('expectedBootId'), socket: this });
              handlers.get('message')(undefined, 'ready');
            }
            handlers.get('open')(undefined);
            return true;
          },
          async close() { this.closed = true; }
        };
      } }
    }
  });
  const connection = new CaptureConnection();
  const settle = () => new Promise(resolve => setImmediate(resolve));
  const bootId = 'fixture+boot&query';
  connection.restore(context);
  state.active = true;
  connection.setDiagnosticsReceiverMounted(true);
  await settle();
  assert.equal(captures.length, 0);

  state.status = { ...warm, bootId };
  await connection.recheck(context);
  await settle();
  assert.equal(captures.length, 1);
  assert.equal(captures[0].boot, bootId);
  assert.equal(connection.connected, false);
  connection.observe(context, true);
  await settle();
  connection.observe(context, false);
  state.status = undefined;
  await assert.rejects(connection.recheck(context), /尚未确认代理状态/);
  assert.equal(connection.hostState, 'unknown');
  assert.equal(captures[0].socket.closed, false);

  state.status = { ...ready, bootId, configRevision: 2, revision: 2 };
  await connection.recheck(context);
  await connection.disconnect(context);
  assert.equal(connection.connected, false);
  assert.equal(connection.configRevision, 2);
  assert.equal(captures.length, 1);
  assert.equal(captures[0].socket.closed, false);

  connection.diagnosticsCapture.fail('fixture');
  assert.equal(captures[0].socket.closed, true);
  connection.observe(context, true);
  await settle();
  assert.equal(captures.length, 2, 'authenticated foreground recheck re-arms inactive transport');

  state.status = { ...warm, bootId: 'new.boot' };
  await connection.recheck(context);
  await settle();
  assert.equal(captures.length, 3);
  assert.equal(captures[1].socket.closed, true);
  assert.equal(captures[2].boot, 'new.boot');
  connection.setDiagnosticsReceiverMounted(false);
  assert.equal(captures[2].socket.closed, true);
  await connection.recheck(context);
  assert.equal(captures.length, 3);

  connection.setDiagnosticsReceiverMounted(true);
  await settle();
  assert.equal(captures.length, 4);
  state.status = undefined;
  state.active = false;
  assert.equal(await connection.recheck(context), false);
  assert.equal(captures[3].socket.closed, true);
  connection.observe(context, false);
  connection.setDiagnosticsReceiverMounted(false);
});

test('预热单飞，连接和普通断开保持同一核心', async () => {
  state.status = warm;
  const results = await Promise.all([
    core.startCore(context, 'rule', undefined, () => true),
    core.startCore(context, 'rule', undefined, () => true)
  ]);
  assert.equal(results[0].bootId, results[1].bootId);
  assert.equal(state.started, 1);
  const connection = new Connection();
  connection.restore(context);
  await connection.connect(context);
  assert.equal(connection.connected, true);
  await connection.disconnect(context);
  assert.equal(connection.connected, false);
  assert.equal(connection.coreReady, true);
  assert.equal(connection.offlineWritable, false);
  assert.equal(state.stopped, 0);
  assert.equal(state.started, 1);
  assert.equal(connection.bootId, warm.bootId);
  assert.equal(connection.configRevision, warm.configRevision);
  assert.deepEqual(state.commands.map(command => command.url.split('/').at(-1)), ['connect', 'disconnect']);
});

test('系统 Promise 拒绝授权后立即结束启动，不等待 controller 或销毁不存在的 VPN', async () => {
  let deny;
  state.startGate = new Promise((_resolve, reject) => { deny = reject; });
  const pending = core.startCore(context, 'rule', undefined, () => true);
  while (state.started === 0) await Promise.resolve();
  assert.equal((await core.readCoreHostStatus(context)).state, 'unknown');
  deny();
  await assert.rejects(pending, /vpn_authorization_denied/);
  assert.equal((await core.readCoreHostStatus(context)).state, 'stopped');
  assert.equal(state.stopped, 0);
  assert.equal(state.now, 1000);
});

test('自动预热拒绝本会话不重弹，显式动作可重试', async () => {
  const connection = new Connection();
  connection.restore(context);
  connection.foreground = true;
  state.denyAuthorization = true;
  await assert.rejects(connection.ensureReady(context, true), /vpn_authorization_denied/);
  await connection.ensureReady(context, true);
  assert.equal(state.started, 1);
  state.denyAuthorization = false;
  state.status = warm;
  await connection.ensureReady(context);
  assert.equal(connection.coreReady, true);
  assert.equal(state.started, 2);
  assert.equal(state.commands.length, 0);
});

test('HTTP超时但服务端已完成时仅凭认证回读成功', async () => {
  state.status = warm;
  const { status } = await core.startCore(context, 'rule', undefined, () => true);
  state.commandTimeout = true;
  const connected = await core.connectVpn(context, status, () => true);
  assert.equal(connected.forward, 'running');
  const stopped = await core.disconnectVpn(context, connected, () => true);
  assert.equal(stopped.forward, 'stopped');
  assert.equal(state.stopped, 0);
});

test('迟到连接响应不能越过新操作token或实例', async () => {
  for (const change of ['token', 'instance']) {
    state.status = warm;
    const status = await core.startCore(context, 'rule', undefined, () => true);
    let release;
    state.commandGate = new Promise(resolve => { release = resolve; });
    const previous = state.commands.length;
    const pending = core.connectVpn(context, status, () => true);
    const rejected = assert.rejects(pending, /尚未确认/);
    while (state.commands.length === previous) await Promise.resolve();
    if (change === 'token') state.runtime = { ...state.runtime, vpnOperation: 'new-operation', vpnIntent: 'stopped' };
    else state.instance = { ...state.instance, instance: 'new-instance' };
    release();
    await rejected;
  }
});

test('宿主未知时预热不覆盖secret、不拉起扩展', async () => {
  state.active = true;
  const secret = state.runtime.secret;
  await assert.rejects(core.startCore(context, 'rule', undefined, () => true), /尚未确认/);
  assert.equal(state.runtime.secret, secret);
  assert.equal(state.started, 0);
});

test('自动预热等待本地设置时进入后台不启动、不进入Connecting', async () => {
  let release;
  const connection = new Connection();
  connection.restore(context);
  connection.foreground = true;
  connection.settingsPending = new Promise(resolve => { release = resolve; });
  const pending = connection.ensureReady(context, true);
  assert.equal(connection.coreStarting, true);
  assert.equal(connection.state, 0);
  connection.foreground = false;
  release();
  await pending;
  assert.equal(state.started, 0);
  assert.equal(connection.coreStarting, false);
});

test('HTTP失败且事实未完成不能冒充连接成功', async () => {
  state.status = warm;
  const { status } = await core.startCore(context, 'rule', undefined, () => true);
  state.commandError = new Error('transport failure');
  await assert.rejects(core.connectVpn(context, status, () => true), /尚未确认/);
  assert.equal(state.status.tunAttached, false);
});

test('自动预热途中显式连接复用启动，真实attach后才连接', async () => {
  let release;
  state.startGate = new Promise(resolve => { release = resolve; });
  state.status = warm;
  const connection = new Connection();
  connection.restore(context);
  connection.foreground = true;
  const warming = connection.ensureReady(context, true);
  while (state.started === 0) await Promise.resolve();
  const connecting = connection.connect(context);
  assert.equal(connection.connected, false);
  assert.equal(state.commands.length, 0);
  release();
  await Promise.all([warming, connecting]);
  assert.equal(state.started, 1);
  assert.equal(state.commands.length, 1);
  assert.equal(connection.connected, true);
});

test('自动预热系统启动等待期间断开不销毁核心或自动attach', async () => {
  let release;
  state.startGate = new Promise(resolve => { release = resolve; });
  state.status = warm;
  const connection = new Connection();
  connection.restore(context);
  connection.foreground = true;
  const warming = connection.ensureReady(context, true);
  while (state.started === 0) await Promise.resolve();
  const stopping = connection.disconnect(context);
  release();
  await Promise.all([warming, stopping]);
  assert.equal(state.started, 1);
  assert.equal(state.stopped, 0);
  assert.equal(connection.coreReady, true);
  assert.equal(connection.connected, false);
  assert.equal(connection.offlineWritable, false);
  assert.equal(state.commands.some(command => command.url.endsWith('/connect')), false);
});

test('回前台且网络与核心未变化时不刷新路由版本，多网并发与自动预热不误清，真实切换网络才失效', async () => {
  const netObservers = [];
  let defaultNet = { netId: 100, bearerTypes: [1] };
  const { Connection: NetConnection } = loadConsumer('../../entry/src/main/ets/client/Connection.ets', {
    ...connectionBindings,
    '@kit.NetworkKit': {
      connection: {
        NetBearType: { BEARER_CELLULAR: 0, BEARER_WIFI: 1, BEARER_BLUETOOTH: 2, BEARER_ETHERNET: 3, BEARER_VPN: 4 },
        async getDefaultNet() { return { netId: defaultNet.netId }; },
        async getNetCapabilities(handle) {
          return { bearerTypes: handle.netId === defaultNet.netId ? defaultNet.bearerTypes : [] };
        },
        createNetConnection() {
          const handlers = new Map();
          const observer = {
            unregistered: false,
            on(name, listener) { handlers.set(name, listener); },
            register(done) { done(); },
            unregister(done) { this.unregistered = true; done?.(); },
            emit(name, payload) { handlers.get(name)?.(payload); }
          };
          netObservers.push(observer);
          return observer;
        }
      }
    },
    '../shared/ControllerSocket': { ControllerSocket: class { start() {} stop() {} } }
  });
  const connection = new NetConnection();
  const settle = async () => {
    for (let i = 0; i < 6; ++i) { await new Promise(resolve => setImmediate(resolve)); }
  };
  connection.restore(context);
  state.active = true;
  state.status = { ...ready, bootId: 'boot.resume', revision: 7, configRevision: 2 };
  await connection.recheck(context);
  const initialRoute = connection.routeRevision;

  connection.observe(context, true);
  await settle();
  const firstNet = netObservers.at(-1);
  firstNet.emit('netAvailable', { netId: 100 });
  firstNet.emit('netCapabilitiesChange', { netHandle: { netId: 100 }, netCap: { bearerTypes: [1] } });
  firstNet.emit('netAvailable', { netId: 101 });
  firstNet.emit('netCapabilitiesChange', { netHandle: { netId: 101 }, netCap: { bearerTypes: [0] } });
  firstNet.emit('netAvailable', { netId: 102 });
  firstNet.emit('netCapabilitiesChange', { netHandle: { netId: 102 }, netCap: { bearerTypes: [4] } });
  await settle();
  assert.equal(connection.routeRevision, initialRoute, '首次监听并发上报 Wi-Fi/5G/VPN 不误清路由');
  firstNet.emit('netCapabilitiesChange', {
    netHandle: { netId: 100 }, netCap: { bearerTypes: [1], linkDownBandwidthKbps: 12000 }
  });
  await settle();
  assert.equal(connection.routeRevision, initialRoute, '带宽抖动不误清路由');
  // VPN 建立瞬间默认网络若短暂返回 BEARER_VPN，不得误判为底层物理网络切换。
  defaultNet = { netId: 102, bearerTypes: [4] };
  firstNet.emit('netAvailable', { netId: 102 });
  await settle();
  assert.equal(connection.routeRevision, initialRoute, '默认网络短暂返回 VPN 不误清路由');
  defaultNet = { netId: 100, bearerTypes: [1] };
  firstNet.emit('netAvailable', { netId: 100 });
  await settle();
  assert.equal(connection.routeRevision, initialRoute, '恢复原物理网络后仍不误清路由');

  // 模拟 Index.ets onPageShow 同步连续触发 observe(true) + ensureReady(true)（含多网回调重放）。
  connection.observe(context, false);
  assert.equal(firstNet.unregistered, true);
  connection.observe(context, true);
  const warmPending = connection.ensureReady(context, true);
  const secondNet = netObservers.at(-1);
  secondNet.emit('netAvailable', { netId: 100 });
  secondNet.emit('netCapabilitiesChange', { netHandle: { netId: 100 }, netCap: { bearerTypes: [1] } });
  secondNet.emit('netAvailable', { netId: 102 });
  secondNet.emit('netCapabilitiesChange', { netHandle: { netId: 102 }, netCap: { bearerTypes: [4] } });
  await warmPending;
  await settle();
  assert.equal(connection.hostState, 'running', '回前台并发 observe + ensureReady 不应误标 unknown');
  assert.equal(connection.coreReady, true, '回前台 coreReady 不得闪断');
  assert.equal(connection.connected, true, '回前台 connected 不得闪断');
  assert.equal(connection.routeRevision, initialRoute, '同网络回前台且内核未变时不误清路由');
  assert.equal(state.started, 0, '内核已就绪时自动预热不得重复拉起扩展');

  // 后台切到 5G 后回前台，即使还没等到 netAvailable 也应由默认网络校验发现并失效路由。
  connection.observe(context, false);
  defaultNet = { netId: 101, bearerTypes: [0] };
  connection.observe(context, true);
  await settle();
  const switchedRoute = connection.routeRevision;
  assert.notEqual(switchedRoute, initialRoute, '后台切换到底层新网络后回前台必须失效路由');
  const thirdNet = netObservers.at(-1);
  thirdNet.emit('netAvailable', { netId: 101 });
  thirdNet.emit('netCapabilitiesChange', { netHandle: { netId: 101 }, netCap: { bearerTypes: [0] } });
  thirdNet.emit('netLost', { netId: 100 });
  await settle();
  assert.equal(connection.routeRevision, switchedRoute, '同一新网络的后续回调与旧网络离线不重复失效');
  defaultNet = { netId: 0, bearerTypes: [] };
  thirdNet.emit('netLost', { netId: 101 });
  await settle();
  assert.notEqual(connection.routeRevision, switchedRoute, '当前默认网络断开必须失效路由');

  // 确认停止后，再次回前台若仍处于已停止且同网络，也不反复失效路由。
  state.active = false;
  state.status = undefined;
  assert.equal(await connection.recheck(context), false);
  const stoppedRoute = connection.routeRevision;
  connection.observe(context, false);
  connection.observe(context, true);
  await settle();
  assert.equal(connection.routeRevision, stoppedRoute, '保持已停止状态回前台不重复失效路由');
  connection.observe(context, false);
});

test('打开应用时连接：冷启动预热后自动连接一次，断开或二次 restore 不再重复触发', async () => {
  state.saved.autoConnect = true;
  state.status = warm;
  const connection = new Connection();
  connection.restore(context);
  assert.equal(connection.autoConnect, true);
  connection.foreground = true;
  await connection.ensureReady(context, true);
  await settle(() => connection.connected);
  assert.equal(connection.connected, true);
  assert.equal(state.commands.filter(command => command.url.endsWith('/connect')).length, 1);

  await connection.disconnect(context);
  assert.equal(connection.connected, false);
  connection.restore(context);
  await connection.ensureReady(context, true);
  await settle(() => false);
  assert.equal(connection.connected, false);
  assert.equal(state.commands.filter(command => command.url.endsWith('/connect')).length, 1);
});

test('打开应用时连接：空配置时跳过自动连接，不影响预热就绪', async () => {
  state.saved.autoConnect = true;
  state.status = { ...warm, profile: '' };
  const emptyProfile = new Connection();
  emptyProfile.restore(context);
  emptyProfile.foreground = true;
  await emptyProfile.ensureReady(context, true);
  await settle(() => false);
  assert.equal(emptyProfile.coreReady, true);
  assert.equal(emptyProfile.connected, false);
  assert.equal(state.commands.length, 0);
});

test('打开应用时连接：预热期间用户主动断开时取消自动连接，开关可正常持久化', async () => {
  state.saved.autoConnect = true;
  let release;
  state.startGate = new Promise(resolve => { release = resolve; });
  state.status = warm;
  const interrupted = new Connection();
  interrupted.restore(context);
  interrupted.foreground = true;
  const warming = interrupted.ensureReady(context, true);
  while (state.started === 0) await Promise.resolve();
  const stopping = interrupted.disconnect(context);
  release();
  await Promise.all([warming, stopping]);
  await settle(() => false);
  assert.equal(interrupted.connected, false);
  assert.equal(state.commands.some(command => command.url.endsWith('/connect')), false);

  await interrupted.setAutoConnect(false);
  assert.equal(interrupted.autoConnect, false);
  assert.equal(state.saved.autoConnect, false);
  await interrupted.setAutoConnect(true);
  assert.equal(interrupted.autoConnect, true);
  assert.equal(state.saved.autoConnect, true);
});

test('未开启打开应用时连接：划掉应用或重启留下的历史连接意图在冷启动时不自动连接，仅同会话后台回收才恢复', async () => {
  state.saved.autoConnect = false;
  // 首次会话连接后进程直接被系统或用户划卡结束：留下 vpnIntent=started 且无停止回执。
  const firstSession = await connectedConsumers();
  const prevRuntime = await firstSession.runtime.readRuntime('/fixture');
  assert.equal(prevRuntime.vpnIntent, 'started');
  assert.equal(await firstSession.runtime.wasRuntimeStopped('/fixture', prevRuntime.secret), false);

  // 新一次冷启动打开应用（复用同一沙箱文件，旧 VPN 进程已退出），autoConnect 为 false。
  firstSession.fixture.processes = [{ pid: 41 }];
  state.commands.length = 0;
  state.status = warmStatus('boot.cold');
  const { Connection: ColdConnection } = loadConsumer('../../entry/src/main/ets/client/Connection.ets', {
    '@kit.AbilityKit': {}, '@kit.BasicServicesKit': {},
    '@kit.NetworkKit': { connection: {
      NetBearType: { BEARER_VPN: 4 },
      async getDefaultNet() { return { netId: 1 }; },
      async getNetCapabilities() { return { bearerTypes: [1] }; },
      createNetConnection: () => ({ on() {}, register(done) { done(); }, unregister() {} })
    } },
    '../shared/EventLog': eventLog,
    '@kit.ArkData': { preferences: { getPreferencesSync: () => prefs } },
    './Controller': {}, '../shared/ControllerSocket': { ControllerSocket: class { start() {} stop() {} } },
    './CoreClient': firstSession.client, './Proxies': { flushProxySelections: async () => {} },
    './Traffic': { traffic: { reset() {} } }, '../shared/Runtime': firstSession.runtime,
    './VpnHostBinding': { vpnHostBinding: hostBinding }, './BackgroundKeep': { backgroundKeep: keep },
    '../shared/GeoResources': geoSettings
  });
  const cold = new ColdConnection();
  cold.restore(firstSession.context);
  assert.equal(cold.autoConnect, false);
  cold.observe(firstSession.context, true);
  await cold.ensureReady(firstSession.context, true);
  await settle(() => false);
  assert.equal(cold.coreReady, true);
  assert.equal(cold.connected, false, '未开启「打开应用时连接」时冷启动不得自动连接');
  assert.equal(state.commands.some(command => command.url.endsWith('/connect')), false);

  // 同一存活 UI 会话内用户主动连接后退后台（未开后台保活），VPN 进程被系统低内存回收，切回前台应恢复该会话连接。
  await cold.connect(firstSession.context);
  assert.equal(cold.connected, true);
  cold.observe(firstSession.context, false);
  reclaimHost(firstSession.fixture, 'boot.resumed');
  hostBinding.listener('boot.cold');
  state.commands.length = 0;
  cold.observe(firstSession.context, true);
  await cold.ensureReady(firstSession.context, true);
  await settle(() => cold.connected && cold.bootId === 'boot.resumed');
  assert.equal(cold.connected, true, '同一存活会话后台 VPN 被回收后回前台应恢复连接');
  assert.equal(keep.wanted, true);

  // 同一存活会话退后台期间若用户在系统设置断开 VPN（留下停止回执或复位了 vpnIntent），切回前台不得重连并应释放保活意图。
  cold.observe(firstSession.context, false);
  const activeInst = await firstSession.runtime.readRuntimeInstance('/fixture');
  await firstSession.runtime.writeRuntimeStopped('/fixture', activeInst.secret, activeInst.instance);
  firstSession.fixture.processes = [{ pid: 41 }];
  state.commands.length = 0;
  state.status = warmStatus('boot.after-system-stop');
  cold.observe(firstSession.context, true);
  await cold.ensureReady(firstSession.context, true);
  await settle(() => false);
  assert.equal(cold.connected, false, '系统设置断开后回前台不得自动重连');
  assert.equal(keep.wanted, false, '系统设置断开后回前台应释放保活期望');
  assert.equal(state.commands.some(command => command.url.endsWith('/connect')), false);
  cold.observe(firstSession.context, false);
});

test('宿主已退出或失联时用户主动断开也会落盘清除 vpnIntent，不残留启动意图', async () => {
  const deadHost = await connectedConsumers();
  reclaimHost(deadHost.fixture, 'boot.after-dead-disconnect');
  await deadHost.connection.disconnect(deadHost.context);
  assert.equal((await deadHost.runtime.readRuntime('/fixture')).vpnIntent, 'stopped');
  assert.equal(await deadHost.client.hostInterrupted('/fixture'), false);

  const unknownHost = await connectedConsumers();
  unknownHost.fixture.stopCleans = false;
  state.status = undefined;
  assert.equal((await unknownHost.client.readCoreHostStatus(unknownHost.context)).state, 'unknown');
  // 模拟 stopVpnExtensionAbility 期间扩展由看门狗直接退出进程（进程消失但未写 runtime-stopped.json）
  let checks = 0;
  const origProcesses = unknownHost.fixture.processes;
  unknownHost.fixture.duringQuery = async () => {
    if (++checks >= 2) {
      unknownHost.fixture.processes = [{ pid: 41 }];
    }
  };
  await unknownHost.connection.disconnect(unknownHost.context);
  assert.equal(origProcesses.length, 2);
  assert.equal(unknownHost.fixture.stops, 1);
  assert.equal((await unknownHost.runtime.readRuntime('/fixture')).vpnIntent, 'stopped');
  assert.equal(await unknownHost.client.hostInterrupted('/fixture'), false);
});

test('recheck 等待 hostInterrupted 期间并发重连时，过期复核结果不会覆盖已连接状态', async () => {
  const session = await connectedConsumers();
  let notifyEntered;
  let releaseInterrupted;
  let gateNext = false;
  const enteredInterrupted = new Promise(resolve => { notifyEntered = resolve; });
  const interruptedGate = new Promise(resolve => { releaseInterrupted = resolve; });
  const gatedClient = {
    ...session.client,
    async hostInterrupted(filesDir) {
      if (gateNext) {
        gateNext = false;
        const result = await session.client.hostInterrupted(filesDir);
        notifyEntered(result);
        await interruptedGate;
        return result;
      }
      return session.client.hostInterrupted(filesDir);
    }
  };
  const { Connection: GatedConnection } = loadConsumer('../../entry/src/main/ets/client/Connection.ets', {
    '@kit.AbilityKit': {}, '@kit.BasicServicesKit': {},
    '@kit.NetworkKit': { connection: {
      NetBearType: { BEARER_VPN: 4 },
      async getDefaultNet() { return { netId: 1 }; },
      async getNetCapabilities() { return { bearerTypes: [1] }; },
      createNetConnection: () => ({ on() {}, register(done) { done(); }, unregister() {} })
    } },
    '../shared/EventLog': eventLog,
    '@kit.ArkData': { preferences: { getPreferencesSync: () => prefs } },
    './Controller': {}, '../shared/ControllerSocket': { ControllerSocket: class { start() {} stop() {} } },
    './CoreClient': gatedClient, './Proxies': { flushProxySelections: async () => {} },
    './Traffic': { traffic: { reset() {} } }, '../shared/Runtime': session.runtime,
    './VpnHostBinding': { vpnHostBinding: hostBinding }, './BackgroundKeep': { backgroundKeep: keep },
    '../shared/GeoResources': geoSettings
  });
  let releaseStatusRead;
  let gateStatusRead = false;
  gatedClient.readCoreHostStatus = async (ctx) => {
    if (gateStatusRead) {
      gateStatusRead = false;
      await new Promise(resolve => { releaseStatusRead = resolve; });
    }
    return session.client.readCoreHostStatus(ctx);
  };
  const conn = new GatedConnection();
  conn.restore(session.context);
  await conn.connect(session.context);
  assert.equal(conn.connected, true);

  // 场景 1：WebSocket 已先感知断开（保留 wantConnected=true），recheck 挂起在 hostInterrupted=true 期间用户点击重连。
  reclaimHost(session.fixture, 'boot.race-reconnect');
  conn.applyStopped();
  assert.equal(conn.connected, false);
  gateNext = true;
  const staleRecheckOnConnect = conn.recheck(session.context);
  assert.equal(await enteredInterrupted, true);

  const connecting = conn.connect(session.context);
  assert.equal(conn.busy, true);
  assert.equal(conn.intent, 'started');
  let stateRightAfterRecheck;
  const checkConnectRecheck = staleRecheckOnConnect.then(
    () => { stateRightAfterRecheck = conn.intent; },
    (err) => { stateRightAfterRecheck = `${conn.intent}:${conn.busy}`; throw err; }
  );
  releaseInterrupted();
  await assert.rejects(checkConnectRecheck, /代理状态已变化/);
  assert.equal(stateRightAfterRecheck, 'started:true', '过期 recheck 不得在 Connecting 期间调用 applyStopped 篡改状态');
  await connecting;
  assert.equal(conn.connected, true);
  assert.equal(conn.bootId, 'boot.race-reconnect');

  // 场景 2：已连接态下宿主意外退出，recheck 挂起在 hostInterrupted=true 期间用户点击断开（处于 Disconnecting）。
  let notifyEntered2;
  let releaseInterrupted2;
  const entered2 = new Promise(resolve => { notifyEntered2 = resolve; });
  const gate2 = new Promise(resolve => { releaseInterrupted2 = resolve; });
  notifyEntered = notifyEntered2;
  gatedClient.hostInterrupted = async (filesDir) => {
    if (gateNext) {
      gateNext = false;
      const result = await session.client.hostInterrupted(filesDir);
      notifyEntered2(result);
      await gate2;
      return result;
    }
    return session.client.hostInterrupted(filesDir);
  };
  reclaimHost(session.fixture, 'boot.race-disconnect');
  gateNext = true;
  const staleRecheckOnDisconnect = conn.recheck(session.context);
  assert.equal(await entered2, true);

  gateStatusRead = true;
  const disconnecting = conn.disconnect(session.context);
  assert.equal(conn.busy, true);
  releaseInterrupted2();
  await assert.rejects(staleRecheckOnDisconnect, /代理状态已变化/);
  assert.equal(conn.busy, true, '过期 recheck 不得在 Disconnecting 完成前提前调用 applyStopped 释放 busy 锁');
  releaseStatusRead();
  await disconnecting;
  assert.equal(conn.connected, false);
  assert.equal(keep.wanted, false);
});

test('内核锁存 vpn_detach_failed 或处于 failed 清理态时，disconnect 升级停止扩展进程以解除死锁', async () => {
  const connection = new Connection();
  connection.restore(context);
  state.active = true;
  state.stopCleans = true;
  state.status = {
    ...ready, intent: 'stopped', forward: 'failed', tunAttached: false, vpnCreated: false, listenersOpen: false
  };
  await connection.recheck(context);
  assert.equal(connection.hostState, 'running');
  assert.equal(connection.forward, 'failed');
  assert.equal(runControls.homeHasPendingCleanup(connection.forward, connection.listenersOpen,
    connection.tunAttached, connection.vpnCreated, connection.hostState), true);

  state.commandReply = { responseCode: 500, result: JSON.stringify({ message: 'vpn_detach_failed' }) };
  await connection.disconnect(context);
  assert.equal(state.stopped, 1);
  assert.equal(connection.hostState, 'stopped');
  assert.equal(connection.forward, 'stopped');
  assert.equal(connection.offlineWritable, true);
  assert.equal(runControls.homeHasPendingCleanup(connection.forward, connection.listenersOpen,
    connection.tunAttached, connection.vpnCreated, connection.hostState), false);

  state.commandReply = undefined;
  state.status = ready;
  await connection.connect(context);
  assert.equal(connection.connected, true);
});

test('转发中断态不提示清理未确认，清除旧错误并正常经宿主断开而不强杀扩展', async () => {
  const connection = new Connection();
  connection.restore(context);
  state.active = true;
  state.status = {
    ...ready, intent: 'started', forward: 'running', tunAttached: true, vpnCreated: true, listenersOpen: true
  };
  await connection.recheck(context);
  assert.equal(connection.connected, true);
  connection.error = '旧提示';
  const prevFailureId = connection.backgroundConnectFailureId;

  state.status = {
    ...ready, revision: ready.revision + 1, intent: 'started', forward: 'interrupted',
    tunAttached: true, vpnCreated: true, listenersOpen: true, startedAt: 0
  };
  await connection.recheck(context);
  assert.equal(connection.forward, 'interrupted');
  assert.equal(connection.connected, false);
  assert.equal(connection.error, '');
  assert.equal(connection.backgroundConnectFailureId, prevFailureId + 1);
  assert.equal(runControls.homeForwardInterrupted(connection.forward, connection.hostState), true);
  assert.equal(runControls.homeHasPendingCleanup(connection.forward, connection.listenersOpen,
    connection.tunAttached, connection.vpnCreated, connection.hostState), false);
  assert.equal(runControls.homeRunFailureMessage(connection.error, false, 'app.string.dash_vpn_connect_failed', true),
    'app.string.dash_vpn_interrupted');

  await connection.disconnect(context);
  assert.equal(state.stopped, 0);
  assert.equal(connection.hostState, 'running');
  assert.equal(connection.forward, 'stopped');
});

test('启动阶段标记只对同一 secret 有效，清除后读不到', async () => {
  const files = new Map();
  const runtimeMod = loadConsumer('../../entry/src/main/ets/shared/Runtime.ets', {
    '@kit.AbilityKit': { appManager: {} },
    '@kit.ArkTS': { process: { pid: 1 } },
    '@kit.CoreFileKit': { fileIo: { async unlink(file) { files.delete(file); }, async access(file) { return files.has(file); } } },
    './Files': {
      async readText(file) { return files.get(file); },
      writeText(file, text) { files.set(file, text); },
      async writeTextAsync(file, text) { files.set(file, text); }
    },
    './VpnNetwork': {}
  });
  const dir = '/data/storage/el2/base/haps/entry/files';
  runtimeMod.writeCoreError(dir, 'parse failed');
  assert.equal(await runtimeMod.takeCoreError(dir), 'parse failed');
  assert.equal(await runtimeMod.takeCoreError(dir), undefined);
  await runtimeMod.writeCoreStartupStage(dir, 'secret-1', 'core_start');
  assert.equal(await runtimeMod.readCoreStartupStage(dir, 'secret-1'), 'core_start');
  assert.equal(await runtimeMod.readCoreStartupStage(dir, 'secret-2'), undefined);
  await runtimeMod.clearCoreStartupStage(dir);
  assert.equal(await runtimeMod.readCoreStartupStage(dir, 'secret-1'), undefined);
});

test('运行事件分写入方落盘：写盘只遮凭据，写满滚动，读取按时间合并并尊重清空时间点', async () => {
  const files = new Map();
  const dirs = new Set();
  const memfs = {
    OpenMode: { CREATE: 1, WRITE_ONLY: 2, APPEND: 4 },
    async access(path) { return files.has(path) || dirs.has(path); },
    async mkdir(path) { dirs.add(path); },
    async open(path) { if (!files.has(path)) files.set(path, ''); return { fd: path }; },
    async stat(path) { return { size: Buffer.byteLength(files.get(path) ?? '') }; },
    async write(fd, text) { files.set(fd, (files.get(fd) ?? '') + text); return Buffer.byteLength(text); },
    async close() {},
    async rename(from, to) { files.set(to, files.get(from)); files.delete(from); }
  };
  const log = loadConsumer('../../entry/src/main/ets/shared/EventLog.ets', {
    '@kit.ArkTS': { process: { pid: 7 } },
    '@kit.CoreFileKit': { fileIo: memfs },
    './Files': {
      async readText(path) { return files.get(path); },
      async writeTextAsync(path, text) { files.set(path, text); }
    }
  });
  const dir = '/data/storage/el2/base/haps/entry/files';
  log.logEvent('info', 'before_init');
  log.initEventLog(dir, 'ui');
  log.logEvent('error', 'core_start_failed', { run: 'r1', ms: 1500.4,
    msg: `parse ${dir}/profiles/p1.yaml fetch https://sub.example/x?token=abc password=hunter2\nnext`,
    kv: { stage: 'parse_config', ok: false } });
  await log.flushEventLog();
  const written = files.get(`${dir}/logs/ui.jsonl`).trim().split('\n').map(line => JSON.parse(line));
  assert.deepEqual(written.map(event => event.ev), ['before_init', 'core_start_failed']);
  assert.equal(written[0].src, 'ui');
  assert.equal(written[0].pid, 7, 'events buffered before init take the process id at init');
  assert.equal(written[1].ms, 1500);
  const message = written[1].msg;
  assert.ok(message.includes('~/profiles/p1.yaml') && message.includes('sub.example'), message);
  assert.ok(!message.includes('hunter2') && !message.includes('token=abc') && !message.includes('\n'), message);

  // 其他写入方的文件（含进程被杀留下的半行）一起按时间合并。
  files.set(`${dir}/logs/core.jsonl`,
    `${JSON.stringify({ t: 900, src: 'core', lv: 'info', ev: 'core_stage', kv: { stage: 'parse_config' } })}\n{"t":9`);
  files.set(`${dir}/logs/vpn.jsonl.1`, `${JSON.stringify({ t: 800, src: 'vpn', lv: 'info', ev: 'vpn_create' })}\n`);
  const merged = await log.readEventLog(dir);
  assert.deepEqual(Array.from(merged, event => event.ev), ['vpn_create', 'core_stage', 'before_init', 'core_start_failed']);
  const redacted = log.redactAppEvent(merged[3]);
  assert.ok(!redacted.msg.includes('sub.example') && redacted.kv.stage === 'parse_config', redacted.msg);
  const sanitized = log.sanitizeDiagnosticText(
    'dial tcp: lookup secret.node.example on 8.8.8.8:53 via 2001:db8::1 fe80::1%eth0 ::1 [2001:db8::2]:443 at 20:05:12 std::vector');
  assert.ok(!sanitized.includes('secret.node.example') && sanitized.includes('lookup …'), sanitized);
  assert.ok(!sanitized.includes('8.8.8.8') && !sanitized.includes('2001:db8') && !sanitized.includes('fe80::1'), sanitized);
  assert.ok(!sanitized.includes('::1') && sanitized.includes('20:05:12') && sanitized.includes('std::vector'), sanitized);
  const frames = log.sanitizeDiagnosticText('abort ← OHOS::AppExecFwk::EventQueueBase::GetEvent() ← Foo::create via fe80::1%eth0');
  assert.ok(frames.includes('OHOS::AppExecFwk::EventQueueBase::GetEvent()') && frames.includes('Foo::create'), frames);
  assert.ok(!frames.includes('fe80::1'), frames);

  state.now = 2000;
  await log.clearEventLog(dir);
  assert.equal((await log.readEventLog(dir)).length, 0);

  state.now = 3000;
  for (let round = 0; round < 4; round++) {
    for (let index = 0; index < 100; index++) log.logEvent('info', 'vpn_stage', { kv: { stage: 'x'.repeat(200) } });
    await log.flushEventLog();
  }
  assert.ok(files.has(`${dir}/logs/ui.jsonl.1`), 'a full file rotates to .1');
  assert.ok(Buffer.byteLength(files.get(`${dir}/logs/ui.jsonl`) ?? '') < 64 * 1024);
  assert.equal((await log.readEventLog(dir)).every(event => event.t > 2000), true);
});

test('内核崩溃原文在读取运行事件时现场转成事件：取 panic 行与出错协程的业务栈顶，归档文件同样读取', async () => {
  const dir = '/fixture-files';
  const files = new Map();
  const crashText = [
    'panic: arkclash crash test',
    '',
    'goroutine 57 gp=0x4000682a80 m=5 mp=0x4000100008 [running]:',
    'panic({0x7b8e40?, 0x9a1f30?})',
    '\t/go/src/runtime/panic.go:860 +0x13c',
    'github.com/VOD-Studio/ArkClash/core/internal/diagnostics.crashForTest({0x89a1b2, 0x5})',
    '\tgithub.com/VOD-Studio/ArkClash/core/internal/diagnostics/events.go:211 +0x5c',
    'created by github.com/VOD-Studio/ArkClash/core/internal/diagnostics.(*EventLog).armCrashTestLocked in goroutine 1',
    '',
    'goroutine 1 gp=0x40000021c0 m=nil [select]:'
  ].join('\n');
  files.set(`${dir}/logs/core-crash.txt`, crashText);
  files.set(`${dir}/logs/core-crash-1500.txt`, 'fatal error: concurrent map writes\n\ngoroutine 9 [running]:\nmain.write()\n');
  files.set(`${dir}/logs/core-crash-1600.txt`, '');
  const log = loadConsumer('../../entry/src/main/ets/shared/EventLog.ets', {
    '@kit.ArkTS': { process: { pid: 7 } },
    '@kit.CoreFileKit': { fileIo: {
      async listFile(path) {
        return [...files.keys()].filter(key => key.startsWith(`${path}/`)).map(key => key.slice(path.length + 1));
      },
      async readText(path, options) { return files.get(path).slice(0, options.length); },
      async stat() { return { mtime: 1700 } },
      async access() { return false; }
    } },
    './Files': { async readText(path) { return files.get(path); }, async writeTextAsync() {} }
  });
  const summary = log.parseCoreCrash(crashText);
  assert.equal(summary.message, 'panic: arkclash crash test');
  assert.equal(summary.frame, 'github.com/VOD-Studio/ArkClash/core/internal/diagnostics.crashForTest');
  const events = await log.readEventLog(dir);
  const crashes = Array.from(events).filter(event => event.ev === 'core_crash');
  assert.equal(crashes.length, 2, 'empty archives are not crashes');
  assert.equal(crashes[0].t, 1500);
  assert.equal(crashes[0].msg, 'fatal error: concurrent map writes');
  assert.equal(crashes[0].kv.frame, 'main.write');
  assert.equal(crashes[1].t, 1700 * 1000, 'the pending crash file is dated by its modification time');
  assert.equal(crashes[1].kv.file, 'core-crash.txt');
});

test('系统崩溃与冻屏事件按进程归属写成运行事件，时间用系统记录的发生时刻', async () => {
  const recorded = [];
  const appLog = loadConsumer('../../entry/src/main/ets/pages/AppEventLog.ets', {
    '@kit.AbilityKit': { AbilityConstant: { LastExitReason: {} } },
    '@kit.ArkTS': { process: { pid: 41 } },
    '@kit.CoreFileKit': { fileIo: { async unlink() {} } },
    '@kit.PerformanceAnalysisKit': { hiAppEvent: { event: { APP_CRASH: 'APP_CRASH', APP_FREEZE: 'APP_FREEZE' } } },
    '../shared/EventLog': { initEventLog() {}, logEvent(level, name, detail) { recorded.push({ level, name, ...detail }); } },
    '../shared/Files': { async removeFile() {} }
  });
  assert.equal(appLog.faultProcess({ process_name: 'com.vodstudio.arkclash:vpn', pid: 99 }, 41), 'vpn');
  assert.equal(appLog.faultProcess({ process_name: 'com.vodstudio.arkclash', pid: 99 }, 41), 'ui');
  assert.equal(appLog.faultProcess({ pid: 41 }, 41), 'ui');
  assert.equal(appLog.faultProcess({ pid: 50 }, 41), 'other');
  appLog.recordFault('APP_CRASH', { time: 1234, crash_type: 'NativeCrash', process_name: 'com.vodstudio.arkclash:vpn',
    pid: 99, foreground: false, process_life_time: 3, memory: { rss: 40960 },
    exception: { message: 'Failed to unwind stack, try to get unreliable call stack', thread_name: 'arkclash:vpn',
      signal: { signo: 6, code: -6 },
      frames: [{ file: '/system/lib64/libc.so', symbol: 'abort' }, { file: '/data/storage/el1/bundle/libs/arm64/libclash.so', pc: '00000000004a1b2c' }] } }, 41);
  appLog.recordFault('APP_FREEZE', { time: 2345, process_name: 'com.vodstudio.arkclash',
    exception: { name: 'THREAD_BLOCK_6S', message: 'App main thread is not response!' } }, 41);
  assert.equal(recorded[0].name, 'app_crash');
  assert.equal(recorded[0].level, 'error');
  assert.equal(recorded[0].at, 1234);
  assert.equal(recorded[0].msg, 'SIGABRT', 'the unwinder notice is not the crash reason');
  assert.deepEqual({ ...recorded[0].kv }, { process: 'vpn', type: 'NativeCrash', foreground: false, signal: 'SIGABRT(-6)',
    frame: 'abort ← libclash.so@00000000004a1b2c', thread: 'arkclash:vpn', uptime: 3, rss: 40960 });
  appLog.recordFault('APP_CRASH', { time: 3456, crash_type: 'NativeCrash', process_name: 'com.vodstudio.arkclash:vpn',
    bundle_version: '0.6.8', release_type: 'release',
    exception: { signal: { signo: 11, code: 2, address: '0x0000005e0cf2888c' }, frames: [
      { file: '/data/storage/el1/bundle/libs/arm64/libclash.so', symbol: '_cgo_x_Cfunc_watch', offset: 40,
        buildId: '2d0309726ca30062953f9d383ae33d37ae2b1886' },
      { file: '/data/storage/el1/bundle/libs/arm64/libclash.so', symbol: '_cgo_x_Cfunc_watch', offset: 20 }] } }, 41);
  assert.equal(recorded[2].kv.frame, '_cgo_x_Cfunc_watch+40 ← _cgo_x_Cfunc_watch+20');
  assert.equal(recorded[2].kv.build, '2d0309726ca30062953f9d383ae33d37ae2b1886');
  assert.equal(recorded[2].kv.version, '0.6.8');
  assert.equal(recorded[2].kv.release, 'release');
  assert.equal(recorded[2].kv.address, '0x0000005e0cf2888c');
  assert.equal(recorded[1].name, 'app_freeze');
  assert.equal(recorded[1].level, 'warning');
  assert.deepEqual({ ...recorded[1].kv }, { process: 'ui', type: 'THREAD_BLOCK_6S' });
});

test('用户主动启动遇到连不上的残留宿主时先停掉再启动，自动预热不停宿主', async () => {
  state.active = true;
  state.stopCleans = true;
  await assert.rejects(core.startCore(context, 'rule', undefined, () => true), /尚未确认/);
  assert.equal(state.stopped, 0);
  assert.ok(eventLog.events.some(event => event.name === 'core_start_blocked'));

  state.startGate = { then(resolve) { state.status = ready; resolve(); } };
  const start = await core.startCore(context, 'rule', undefined, () => true, true);
  assert.equal(start.status.running, true);
  assert.equal(state.stopped, 1);
  assert.equal(state.started, 1);
  const names = eventLog.events.map(event => event.name);
  assert.ok(names.indexOf('host_recover_stop') < names.indexOf('host_stopped'), names.join(','));
  assert.ok(names.includes('core_ready'), names.join(','));
  assert.equal(state.runtime.attempt, 'run.fixture', 'the attempt id must reach runtime.json for VPN and core');
});

test('系统启动回调挂起超时后释放等待，并仅清理同 secret 的晚到扩展实例', async () => {
  let releaseLate;
  state.startGate = new Promise(resolve => { releaseLate = resolve; });
  state.stopCleans = true;
  const connection = new Connection();
  connection.restore(context);
  connection.foreground = true;

  const warming = connection.ensureReady(context, true);
  while (state.started === 0) await Promise.resolve();
  assert.equal(realmTimeouts.size, 1);
  assert.equal([...realmTimeouts.values()][0].milliseconds, 15000);

  const rechecking = connection.recheck(context);
  fireRealmTimeouts();
  await assert.rejects(warming, /代理启动超时/);
  assert.equal(await rechecking, false);
  assert.equal(connection.hostState, 'stopped');
  assert.equal(connection.offlineWritable, true);
  assert.ok(eventLog.events.some(event => event.name === 'extension_start_failed' && event.kv?.timeout === true));

  // 晚到成功仍属于本次超时 secret：触发清理。
  releaseLate();
  for (let turn = 0; turn < 10; turn++) await Promise.resolve();
  assert.equal(state.stopped, 1);

  // 手动启动使用 30s 超时；若 secret 已换代，晚到成功不得误停新宿主。
  let releaseStale;
  state.startGate = new Promise(resolve => { releaseStale = resolve; });
  const manual = core.startCore(context, 'rule', undefined, () => true, true);
  while (state.started === 1) await Promise.resolve();
  assert.equal([...realmTimeouts.values()][0].milliseconds, 30000);
  fireRealmTimeouts();
  await assert.rejects(manual, /代理启动超时/);
  state.runtime = { secret: 'newer-session', stack: 'gvisor', mode: 'rule' };
  releaseStale();
  for (let turn = 0; turn < 10; turn++) await Promise.resolve();
  assert.equal(state.stopped, 1);
});

