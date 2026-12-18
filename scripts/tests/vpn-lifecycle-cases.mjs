import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import test from 'node:test';
import vm from 'node:vm';

const require = createRequire(import.meta.url);
const ts = require(process.env.ARKCLASH_TYPESCRIPT);
const compiled = new Map();
const root = new URL('../../entry/src/main/ets/', import.meta.url);
const filesDir = '/vpn-lifecycle-fixture';
const runtimePath = `${filesDir}/runtime.json`;
const instancePath = `${filesDir}/runtime-instance.json`;
const stoppedPath = `${filesDir}/runtime-stopped.json`;

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
  return { promise, resolve, reject };
}

function fixture(t, { empty = false, historicalIntent = 'stopped' } = {}) {
  const files = new Map();
  const calls = [];
  const failures = new Map();
  const holds = new Map();
  const gates = [];
  const pendingReplies = new Map();
  const timers = new Map();
  let nextFd = 100;
  let nextTimer = 1;
  let nextCommand = 1;
  let now = 1000;
  let commandCallback;
  let environmentCallback;
  let registrations = 0;
  let platformCreated = false;
  let activeTun = false;
  let listenersOpen = false;
  let running = false;
  let randomSequence = 0;
  let status = { profile: '', bootId: 'fixture.boot', configRevision: 1, revision: 0,
    intent: 'stopped', forward: 'stopped', vpnCreated: false, startedAt: 0, mode: 'rule' };
  const schedulers = [];
  const json = (path, value) => files.set(path, JSON.stringify(value));
  json(runtimePath, { secret: 'fixture.secret', stack: 'gvisor', mode: 'rule',
    vpnIntent: historicalIntent, vpnOperation: 'historical-operation' });
  json(`${filesDir}/profiles/list.json`, { version: 1, current: empty ? '' : 'fixture', subscriptions: [],
    profiles: empty ? [] : [{ id: 'fixture', name: 'Fixture', nameEdited: false, subscription: '' }] });
  if (!empty) files.set(`${filesDir}/profiles/fixture.yaml`, 'proxies: []');

  async function invoke(name, args = []) {
    calls.push({ name, args });
    const gate = holds.get(name);
    if (gate !== undefined) {
      holds.delete(name);
      gate.entered.resolve(args);
      await gate.release.promise;
    }
    const queue = failures.get(name);
    if (queue?.length) throw queue.shift();
  }
  const snapshot = () => ({ ...status, running, tunAttached: activeTun, listenersOpen,
    sessionMode: 'tun', version: 'fixture' });
  const native = {
    async start(options) {
      await invoke('start', [JSON.parse(options)]);
      running = true;
      status = { ...status, profile: JSON.parse(options).profile, revision: status.revision + 1 };
    },
    async stop() {
      await invoke('stop');
      running = false;
      activeTun = false;
      listenersOpen = false;
    },
    async reclaimMemory() { await invoke('reclaimMemory'); return true; },
    async attachTun(fd, optionsJson, bootId, profile, configRevision) {
      await invoke('attachTun', [fd, JSON.parse(optionsJson), bootId, profile, configRevision]);
      if (bootId !== status.bootId || profile !== status.profile || configRevision !== status.configRevision) {
        throw new Error('stale_attach_identity');
      }
      assert.ok(platformCreated, 'native attachment must follow successful platform creation');
      assert.equal(fd, 73);
      activeTun = true;
      listenersOpen = true;
    },
    async detachTun() {
      await invoke('detachTun');
      activeTun = false;
      listenersOpen = false;
    },
    async updateVpnState(intent, forward, vpnCreated) {
      await invoke('updateVpnState', [intent, forward, vpnCreated]);
      status = { ...status, intent, forward, vpnCreated, revision: status.revision + 1,
        startedAt: forward === 'running' ? now : 0 };
    },
    async runtimeStatus() { await invoke('runtimeStatus'); return JSON.stringify(snapshot()); },
    runningProfile() { return running ? status.profile : ''; },
    async reload(path, profile, expectedProfile) {
      await invoke('reload', [path, profile, expectedProfile]);
      status = { ...status, profile, configRevision: status.configRevision + 1 };
    },
    async prefetch(path) { await invoke('prefetch', [path]); return 'ready'; },
    onCommand(callback) { registrations++; commandCallback = callback; },
    reply(id, code, body) {
      const result = { status: code, body: JSON.parse(body) };
      calls.push({ name: 'reply', args: [id, code] });
      pendingReplies.get(id)?.resolve(result);
      pendingReplies.delete(id);
    },
    emit(body) { calls.push({ name: 'emit', args: [JSON.parse(body)] }); }
  };
  const vpnNet = { netId: 42, bearer: 4, address: '172.19.0.1' };
  const network = {
    NetBearType: { BEARER_VPN: 4 },
    nets: [vpnNet],
    observers: [],
    async getAllNets() {
      const snapshot = this.nets;
      await invoke('getAllNets');
      return snapshot;
    },
    async getNetCapabilities(net) { return { bearerTypes: [net.bearer] }; },
    async getConnectionProperties(net) {
      await invoke('getConnectionProperties');
      return { interfaceName: 'vpn-tun', linkAddresses: [{ address: { address: net.address }, prefixLength: 30 }] };
    },
    createNetConnection() {
      const handlers = new Map();
      const observer = {
        on(name, listener) { handlers.set(name, listener); },
        register(done) { invoke('register').then(() => done(), done); },
        unregister(done) { this.closed = true; done(); },
        emit(name) { handlers.get(name)(); }
      };
      this.observers.push(observer);
      return observer;
    }
  };
  const connection = {
    async protectProcessNet() { await invoke('protectProcessNet'); },
    async create(config) {
      await invoke('create', [config]);
      assert.equal(platformCreated, false, 'a second platform VPN must not be created');
      platformCreated = true;
      return 73;
    },
    async destroy() { await invoke('destroy'); platformCreated = false; }
  };
  class Scheduler {
    constructor(env, updated) { this.env = env; this.updated = updated; this.generation = 0; this.running = false;
      this.reschedules = 0; schedulers.push(this); }
    start() { calls.push({ name: 'scheduler.start', args: [] }); this.running = true; }
    stop(abort) { calls.push({ name: 'scheduler.stop', args: [abort] }); this.running = false;
      if (abort) this.generation++; }
    operationGeneration() { return this.generation; }
    acceptsGeneration(generation) { return generation === this.generation; }
    reschedule() { this.reschedules++; }
    async update(subscription, url) {
      await invoke('scheduler.update', [subscription, url]);
      return { subscription, ok: true, state: { updatedAt: 1, failures: 0 } };
    }
  }

  const openFiles = new Map();
  const missing = () => Object.assign(new Error('fixture file missing'), { code: 13900002 });
  const read = path => { if (!files.has(path)) throw missing(); return files.get(path); };
  const appendFds = new Set();
  const open = (path, mode = 0) => {
    const file = { fd: nextFd++, async lock() {}, tryLock() {} };
    openFiles.set(file.fd, path);
    if (mode & 16) appendFds.add(file.fd);
    if (!files.has(path)) files.set(path, '');
    return file;
  };
  const write = (fd, text) => {
    const value = typeof text === 'string' ? text : Buffer.from(text).toString('utf8');
    assert.ok(openFiles.has(fd), 'write requires an open fixture file');
    const path = openFiles.get(fd);
    files.set(path, appendFds.has(fd) ? files.get(path) + value : value);
    return Buffer.byteLength(value);
  };
  const rename = (from, to) => { files.set(to, read(from)); files.delete(from); };
  const fs = {
    OpenMode: { CREATE: 1, WRITE_ONLY: 2, TRUNC: 4, READ_WRITE: 8, APPEND: 16 },
    accessSync: path => files.has(path), async access(path) { return files.has(path); },
    readTextSync: read, async readText(path) { return read(path); },
    async stat(path) { return { size: Buffer.byteLength(read(path)) }; },
    openSync: open, async open(path, mode) { return open(path, mode); },
    writeSync: write, async write(fd, text) { return write(fd, text); },
    closeSync: file => openFiles.delete(file.fd),
    async close(file) { openFiles.delete(file.fd); appendFds.delete(file.fd); },
    renameSync: rename, async rename(from, to) { rename(from, to); },
    async unlink(path) { if (!files.delete(path)) throw missing(); },
    mkdirSync() {}, async mkdir() {}, async fsync() {}
  };
  const applicationContext = {
    on(type, callback) {
      assert.equal(type, 'environment');
      environmentCallback = callback;
      return 0;
    },
    async off(type, id) {
      assert.equal(type, 'environment');
      assert.equal(id, 0);
      environmentCallback = undefined;
    }
  };
  const context = { filesDir, applicationInfo: { name: 'fixture.application' },
    resourceManager: { getStringByNameSync: name => name },
    getApplicationContext: () => applicationContext };
  const bindings = new Map([
    ['@kit.AbilityKit', { appManager: {}, wantAgent: {
      OperationType: { START_ABILITY: 1 }, WantAgentFlags: { UPDATE_PRESENT_FLAG: 1 },
      async getWantAgent(options) { return options; }
    }, AbilityConstant: { MemoryLevel: {
      MEMORY_LEVEL_LOW: 1, MEMORY_LEVEL_CRITICAL: 2, MEMORY_LEVEL_BACKGROUND_LOW: 5, MEMORY_LEVEL_BACKGROUND_CRITICAL: 6
    } } }],
    ['@kit.NotificationKit', { notificationManager: {
      SlotType: { SERVICE_INFORMATION: 2 }, ContentType: { NOTIFICATION_CONTENT_BASIC_TEXT: 0 },
      async isNotificationEnabled() { return true; },
      async publish(request) { await invoke('notification.publish', [request]); },
      async cancel(id) { await invoke('notification.cancel', [id]); }
    } }],
    ['@kit.BasicServicesKit', {}],
    ['@kit.IPCKit', { rpc: { RemoteObject: class { constructor(descriptor) { this.descriptor = descriptor; } } } }],
    ['@kit.ArkTS', { process: { pid: 20, ProcessManager: class { exit(code) { calls.push({ name: 'exit', args: [code] }); } } },
      util: { TextEncoder: class { encodeInto(value) { return new TextEncoder().encode(value); } } }, url: { URL },
      taskpool: { execute: async (operation, ...args) => operation(...args) } }],
    ['@kit.CoreFileKit', { fileIo: fs }],
    ['@kit.PerformanceAnalysisKit', { hilog: { info() {}, error() {}, warn() {} } }],
    ['@kit.NetworkKit', { connection: network, VpnExtensionAbility: class { constructor() { this.context = context; } },
      vpnExtension: {
        createVpnConnection() { calls.push({ name: 'createVpnConnection', args: [] }); return connection; },
        async stopVpnExtensionAbility() { await invoke('stopVpnExtensionAbility'); }
      } }],
    ['libarkclash.so', { default: native }],
    ['BuildProfile', { default: { MIHOMO_VERSION: '1.19.34' }, MIHOMO_VERSION: '1.19.34' }],
    [new URL('shared/profiles/Updater.ets', root).href, { UpdateScheduler: Scheduler,
      async downloadNewSubscription() { throw new Error('unexpected subscription download'); } }],
    [new URL('vpn/GeoData.ets', root).href, { async installGeoData() { await invoke('installGeoData'); } }],
    [new URL('vpn/KernelDownloader.ets', root).href, { KernelDownloader: class {
      async download(source, path, identity) {
        await invoke('downloadIconSet', [source, identity.maxBytes]);
        json(path, { name: 'Fixture icons', icons: [{ url: 'https://example.test/Proxy.svg' }] });
      }
    } }]
  ]);
  const modules = new Map();
  class Clock extends Date { static now() { return now; } }
  const deterministicMath = Object.create(Math);
  deterministicMath.random = () => ++randomSequence / 100000;
  const globals = {
    Promise, Error, JSON, Number, Math: deterministicMath, Set, Map, Date: Clock, Uint8Array, TextEncoder,
    setTimeout(callback, milliseconds) { const id = nextTimer++; timers.set(id, { callback, milliseconds }); return id; },
    clearTimeout(id) { timers.delete(id); }
  };
  function load(file) {
    if (bindings.has(file.href)) return bindings.get(file.href);
    if (modules.has(file.href)) return modules.get(file.href).exports;
    if (!compiled.has(file.href)) {
      compiled.set(file.href, ts.transpileModule(readFileSync(file, 'utf8'), {
        fileName: file.pathname.replace(/\.ets$/, '.ts'),
        compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 }
      }).outputText);
    }
    const module = { exports: {} };
    modules.set(file.href, module);
    vm.runInNewContext(compiled.get(file.href), { ...globals, module, exports: module.exports,
      require(name) {
        if (bindings.has(name)) return bindings.get(name);
        assert.ok(name.startsWith('.'), `unexpected extension dependency ${name}`);
        return load(new URL(`${name}.ets`, file));
      }
    }, { filename: file.pathname });
    return module.exports;
  }
  const Ability = load(new URL('vpn/ClashVpnAbility.ets', root)).default;
  const instance = new Ability();
  const runtime = () => JSON.parse(read(runtimePath));
  const api = {
    instance, calls, files, native, schedulers, snapshot, network, vpnNet,
    advance(milliseconds) { now += milliseconds; },
    get environmentCallback() { return environmentCallback; },
    count: name => calls.filter(call => call.name === name).length,
    get registrations() { return registrations; },
    get platformCreated() { return platformCreated; },
    runtime,
    intent(intent, operationId) { json(runtimePath, { ...runtime(), vpnIntent: intent, vpnOperation: operationId }); },
    fail(name, message = `fixture ${name} failure`, code = undefined) {
      if (!failures.has(name)) failures.set(name, []);
      const error = new Error(message);
      if (code !== undefined) error.code = code;
      failures.get(name).push(error);
    },
    hold(name) {
      assert.equal(holds.has(name), false, `duplicate fixture gate ${name}`);
      const gate = { entered: deferred(), release: deferred() };
      gates.push(gate);
      holds.set(name, gate);
      return { entered: gate.entered.promise, release: () => gate.release.resolve() };
    },
    mutateStatus(change) { status = { ...status, ...change }; },
    replaceRuntime(change) { json(runtimePath, { ...runtime(), ...change }); },
    replaceInstance(value) { json(instancePath, value); },
    receipt() { return files.has(stoppedPath) ? JSON.parse(read(stoppedPath)) : undefined; },
    activeInstance() { return JSON.parse(read(instancePath)); },
    async warm() { instance.onCreate({}); await instance.startup; },
    fireTimers(milliseconds) {
      for (const [id, timer] of [...timers]) {
        if (timer.milliseconds === milliseconds) { timers.delete(id); timer.callback(); }
      }
    },
    events() {
      const text = files.get(`${filesDir}/logs/vpn.jsonl`) ?? '';
      return text.split('\n').filter(line => line !== '').map(line => JSON.parse(line));
    },
    finishWarmupDelay() {
      const timer = timers.get(instance.prefetchTimer);
      assert.ok(timer);
      timers.delete(instance.prefetchTimer);
      timer.callback();
    },
    async shutdown() { instance.onDestroy(); assert.ok(instance.cleanupPending); await instance.cleanupPending; },
    command(name, body) {
      assert.equal(typeof commandCallback, 'function', 'extension must install its native command handler');
      const id = nextCommand++;
      const result = deferred();
      pendingReplies.set(id, result);
      commandCallback(id, name, JSON.stringify(body));
      return { id, result: result.promise, detach() { pendingReplies.delete(id); } };
    },
    request(kind, operationId, overrides = {}, writeIntent = true) {
      if (writeIntent) api.intent(kind === 'connect' ? 'started' : 'stopped', operationId);
      const current = snapshot();
      return api.command(`vpn/${kind}`, { bootId: current.bootId, operationId,
        ...(kind === 'connect' ? { profile: current.profile, configRevision: current.configRevision } : {}), ...overrides });
    }
  };
  t.after(async () => {
    failures.clear();
    for (const gate of gates) gate.release.resolve();
    instance.onDestroy();
    await instance.cleanupPending;
  });
  return api;
}

function assertWarm(f) {
  const status = f.snapshot();
  assert.equal(status.running, true);
  assert.equal(status.intent, 'stopped');
  assert.equal(status.forward, 'stopped');
  assert.equal(status.vpnCreated, false);
  assert.equal(status.tunAttached, false);
  assert.equal(status.listenersOpen, false);
  assert.equal(f.platformCreated, false);
}

function assertConnected(f) {
  const status = f.snapshot();
  assert.equal(status.running, true);
  assert.equal(status.intent, 'started');
  assert.equal(status.forward, 'running');
  assert.equal(status.vpnCreated, true);
  assert.equal(status.tunAttached, true);
  assert.equal(f.platformCreated, true);
}

async function connect(f, operation = 'connect-1') {
  const reply = await f.request('connect', operation).result;
  assert.equal(reply.status, 200);
  assertConnected(f);
  assert.equal(reply.body.bootId, f.snapshot().bootId);
  assert.equal(reply.body.configRevision, f.snapshot().configRevision);
  assert.equal(reply.body.vpnCreated, true);
  assert.equal(reply.body.tunAttached, true);
  return reply;
}

// 每个用例独立装载真实扩展和命令模块；平台资源与原生事实由受控边界提供。
test('VPN宿主预热不创建系统VPN，历史连接意图也不自动接管', async t => {
  const f = fixture(t, { historicalIntent: 'started' });
  await f.warm();
  assertWarm(f);
  assert.equal(f.count('create'), 0);
  assert.equal(f.count('attachTun'), 0);
  assert.equal(f.count('start'), 1);
  assert.equal(f.count('protectProcessNet'), 1);
  assert.equal(f.schedulers[0].running, true);
  assert.equal(f.receipt(), undefined);
  const options = f.calls.find(call => call.name === 'start').args[0];
  assert.equal(options.profile, 'fixture');
  assert.equal('tunFd' in options, false);
});

const drainNetwork = () => new Promise(resolve => setImmediate(resolve));

test('普通网速通知命令只接受当前隧道，断开后拒绝迟到请求', async t => {
  const f = fixture(t);
  await f.warm();
  await connect(f);
  const { bootId, startedAt } = f.snapshot();
  const speed = change => f.command('vpn/speed', { bootId, startedAt, enabled: false, ...change }).result;
  assert.equal((await speed({ bootId: 'old' })).status, 409);
  assert.equal((await speed({ startedAt: startedAt - 1 })).status, 409);
  assert.equal((await speed({})).status, 200);
  assert.equal((await f.request('disconnect', 'speed-stop').result).status, 200);
  assert.equal((await speed({ enabled: true })).status, 409);
});

test('节点异常提醒丢弃旧宿主和乱序消息，发布期间恢复只撤回本条通知', async t => {
  const f = fixture(t);
  await f.warm();
  await connect(f);
  const notify = (sequence, unavailable, bootId = f.snapshot().bootId) =>
    f.command('vpn/proxy-health', { bootId, sequence, unavailable }).result;
  await notify(8, true, 'old');
  await notify(2, false);
  await notify(1, true);
  await drainNetwork();
  assert.equal(f.count('notification.publish'), 0);
  const gate = f.hold('notification.publish');
  assert.equal((await notify(3, true)).status, 200);
  const [request] = await gate.entered;
  assert.equal(request.content.normal.title, 'proxy_alert_title');
  assert.equal(request.content.normal.text, 'proxy_alert_text');
  assert.equal(request.wantAgent.wants[0].action, 'arkclash.action.VIEW_PROXIES');
  await notify(3, true);
  await notify(4, false);
  assert.equal(f.count('notification.cancel'), 0);
  gate.release();
  await drainNetwork();
  assert.equal(f.count('notification.publish'), 1);
  assert.equal(f.count('notification.cancel'), 1);
  assert.equal(f.calls.find(call => call.name === 'notification.cancel').args[0], request.id);
  assertConnected(f);
});

async function loseTunnel(f) {
  await drainNetwork();
  f.network.nets = [];
  f.network.observers.at(-1).emit('netLost');
  await drainNetwork();
  f.fireTimers(1500);
  await drainNetwork();
}

test('网卡仍在但转发停滞时只重建当前会话，旧告警、监测不可用与正常空闲均不重连', async t => {
  for (const reason of ['read', 'write']) {
    const f = fixture(t);
    await f.warm();
    await connect(f);
    await drainNetwork();
    const { bootId, startedAt } = f.snapshot();
    const notify = change => f.command('vpn/stalled', { bootId, startedAt, reason, ...change }).result;
    await notify({ bootId: 'old' });
    await notify({ reason: 'unavailable' });
    await drainNetwork();
    assert.equal(f.count('destroy'), 0);
    f.advance(8000);
    const release = f.hold('destroy');
    assert.equal((await notify()).status, 200);
    await release.entered;
    f.network.nets = [];
    release.release();
    await drainNetwork();
    assertConnected(f);
    assert.equal(f.count('create'), 2);
    assert.equal(f.count('start'), 1);
    assert.equal(f.events().find(event => event.ev === 'vpn_forward_stalled').kv.direction, reason);
    f.network.nets = [f.vpnNet];
    f.advance(60000);
    await notify();
    await drainNetwork();
    assertConnected(f);
    assert.equal(f.count('create'), 2);
  }
});

test('转发故障遇到其他 VPN、网络未知和用户主动停止时不抢占', async t => {
  for (const reason of ['other', 'unknown', 'stop']) {
    const f = fixture(t);
    await f.warm();
    await connect(f);
    await drainNetwork();
    if (reason === 'other') f.network.nets = [{ ...f.vpnNet, address: '10.0.0.1' }];
    if (reason === 'unknown') f.fail('getAllNets');
    if (reason === 'stop') f.intent('stopped', 'stop');
    const { bootId, startedAt } = f.snapshot();
    await f.command('vpn/stalled', { bootId, startedAt, reason: 'read' }).result;
    await drainNetwork();
    assert.equal(f.count('create'), 1);
    assert.equal(f.count('destroy'), 0);
    assert.equal(f.snapshot().forward, 'interrupted');
    assert.equal((await f.request('disconnect', 'stop').result).status, 200);
    assertWarm(f);
  }
});

test('隧道意外消失时复用宿主、当前配置和原始网络设置，短时间再次丢失不反复重建', async t => {
  const f = fixture(t);
  await f.warm();
  f.replaceRuntime({ network: { stack: 'mips', mtu: 1400 } });
  await connect(f);
  f.mutateStatus({ profile: 'switched', configRevision: 7 });
  f.advance(4 * 3600000);
  await loseTunnel(f);
  assertConnected(f);
  assert.equal(f.count('start'), 1);
  assert.equal(f.count('create'), 2);
  assert.equal(f.count('destroy'), 1);
  assert.equal(f.count('detachTun'), 1);
  assert.equal(f.calls.filter(call => call.name === 'create').at(-1).args[0].mtu, 1400);
  const attached = f.calls.filter(call => call.name === 'attachTun').at(-1).args;
  assert.deepEqual(attached.slice(2), ['fixture.boot', 'switched', 7]);
  assert.equal(attached[1].stack, 'mips');
  assert.ok(f.events().some(event => event.ev === 'recover_done'));
  f.network.nets = [f.vpnNet];
  f.network.observers.at(-1).emit('netAvailable');
  await loseTunnel(f);
  assert.equal(f.count('create'), 2);
  assert.equal(f.snapshot().forward, 'interrupted');
  assert.ok(f.events().some(event => event.ev === 'recover_limited'));
  await f.request('disconnect', 'manual-stop').result;
  assertWarm(f);
  f.network.nets = [f.vpnNet];
  await connect(f, 'manual-connect');
  f.advance(60000);
  await loseTunnel(f);
  assert.equal(f.count('create'), 4);
  assertConnected(f);
});

test('恢复前已有停止意图或清理途中主动断开，不重新创建 VPN', async t => {
  for (const before of [true, false]) {
    const f = fixture(t);
    await f.warm();
    await connect(f);
    const release = before ? undefined : f.hold('destroy');
    if (before) f.intent('stopped', 'stop');
    await loseTunnel(f);
    if (release) await release.entered;
    const stop = f.request('disconnect', 'stop');
    release?.release();
    assert.equal((await stop.result).status, 200);
    assertWarm(f);
    assert.equal(f.count('create'), 1);
    assert.equal(f.runtime().vpnIntent, 'stopped');
  }
});

test('系统销毁扩展会取消尚未完成的重连，旧资源清理失败也不能创建第二条隧道', async t => {
  for (const reason of ['shutdown', 'destroy', 'detachTun']) {
    const f = fixture(t);
    await f.warm();
    await connect(f);
    if (reason === 'shutdown') {
      const release = f.hold('destroy');
      await loseTunnel(f);
      await release.entered;
      const shutdown = f.shutdown();
      release.release();
      await shutdown;
      assert.equal(f.snapshot().running, false);
      assert.equal(f.runtime().vpnIntent, 'stopped');
    } else {
      f.fail(reason);
      await loseTunnel(f);
      assert.equal(f.snapshot().forward, 'failed');
      assert.equal((await f.request('disconnect', 'retry-stop').result).status, 200);
      assertWarm(f);
    }
    assert.equal(f.count('create'), 1);
    assert.equal(f.events().some(event => event.ev === 'recover_done'), false);
  }
});

test('自动重连遇到其他 VPN、状态未知或创建冲突时不抢占、不循环重试', async t => {
  for (const reason of ['other', 'unknown', 'conflict', 'attach']) {
    const f = fixture(t);
    await f.warm();
    await connect(f);
    const release = f.hold('destroy');
    await loseTunnel(f);
    await release.entered;
    if (reason === 'other') f.network.nets = [{ ...f.vpnNet, address: '10.0.0.1' }];
    if (reason === 'unknown') f.fail('getAllNets');
    if (reason === 'conflict') f.fail('create', 'conflict', 2203002);
    if (reason === 'attach') f.fail('attachTun');
    release.release();
    await drainNetwork();
    f.fireTimers(1500);
    await drainNetwork();
    assertWarm(f);
    assert.equal(f.count('create'), ['other', 'unknown'].includes(reason) ? 1 : 2);
    assert.equal(f.count('destroy'), reason === 'attach' ? 2 : 1);
    assert.equal(f.runtime().vpnIntent, 'stopped');
    assert.ok(f.events().some(event => event.ev === 'recover_failed'));
  }
});

test('隧道空闲不轮询，其他 VPN 接管后保留停止入口而不自动重连', async t => {
  const f = fixture(t);
  await f.warm();
  assert.equal(f.network.observers.length, 0);
  await connect(f);
  await drainNetwork();
  const observer = f.network.observers[0];
  const reads = f.count('getAllNets');
  f.fireTimers(1500);
  await drainNetwork();
  assert.equal(f.count('getAllNets'), reads);
  assertConnected(f);

  f.network.nets = [{ ...f.vpnNet, bearer: 1 }, { ...f.vpnNet, address: '10.0.0.1' }];
  observer.emit('netLost');
  await drainNetwork();
  assertConnected(f);
  f.fireTimers(1500);
  await drainNetwork();
  assert.equal(f.snapshot().forward, 'interrupted');
  assert.equal(f.snapshot().startedAt, 0);
  assert.equal(f.snapshot().tunAttached, true);
  assert.equal(f.count('destroy'), 0);
  assert.equal(f.count('create'), 1);
  assert.equal(observer.closed, true);
  assert.equal(f.events().filter(event => event.ev === 'vpn_tunnel_lost').length, 1);
  assert.equal((await f.request('disconnect', 'stop-lost').result).status, 200);
  assertWarm(f);
  f.network.nets = [f.vpnNet];
  await connect(f, 'restart');
  await drainNetwork();
  assertConnected(f);
});

test('系统起初不可见、切网短暂缺失和属性查询失败不误报隧道丢失', async t => {
  const f = fixture(t);
  f.network.nets = [];
  await f.warm();
  await connect(f);
  await drainNetwork();
  const observer = f.network.observers[0];
  const confirm = async () => { await drainNetwork(); f.fireTimers(1500); await drainNetwork(); };
  await confirm();
  observer.emit('netLost');
  await confirm();
  assertConnected(f);
  assert.equal(f.events().filter(event => event.ev === 'vpn_tunnel_unobserved').length, 1);

  f.network.nets = [f.vpnNet];
  observer.emit('netAvailable');
  await drainNetwork();
  assert.ok(f.events().some(event => event.ev === 'vpn_tunnel_visible'));
  f.network.nets = [];
  observer.emit('netLost');
  await drainNetwork();
  f.network.nets = [f.vpnNet];
  await confirm();
  assertConnected(f);
  f.network.nets = [];
  observer.emit('netConnectionPropertiesChange');
  await drainNetwork();
  f.network.nets = [f.vpnNet];
  f.fail('getConnectionProperties');
  await confirm();
  assertConnected(f);
  f.fail('getAllNets');
  observer.emit('netLost');
  await confirm();
  assertConnected(f);
  assert.equal(f.events().some(event => event.ev === 'vpn_tunnel_lost'), false);
});

test('系统拒绝事件订阅时不影响连接，界面重新绑定宿主仍能复核隧道', async t => {
  const f = fixture(t);
  await f.warm();
  f.fail('register');
  await connect(f);
  await drainNetwork();
  assert.ok(f.events().some(event => event.ev === 'vpn_tunnel_unobserved'));
  assertConnected(f);
  f.network.nets = [];
  f.instance.onConnect({});
  await drainNetwork();
  f.fireTimers(1500);
  await drainNetwork();
  assertConnected(f);
  assert.equal(f.count('create'), 2);
});

test('旧会话延迟返回的丢失确认和注册回调不影响下一次连接', async t => {
  const f = fixture(t);
  await f.warm();
  await connect(f);
  await drainNetwork();
  f.network.nets = [];
  const first = f.network.observers[0];
  first.emit('netLost');
  await drainNetwork();
  const query = f.hold('getAllNets');
  f.fireTimers(1500);
  await query.entered;
  await f.request('disconnect', 'disconnect-1').result;
  const registration = f.hold('register');
  await connect(f, 'connect-2');
  await registration.entered;
  await f.request('disconnect', 'disconnect-2').result;
  f.network.nets = [f.vpnNet];
  await connect(f, 'connect-3');
  registration.release();
  query.release();
  first.emit('netLost');
  await drainNetwork();
  assert.equal(first.closed, true);
  assert.equal(f.network.observers[1].closed, true);
  assertConnected(f);
  assert.equal(f.events().some(event => event.ev === 'vpn_tunnel_lost'), false);
});

test('空配置可以预热，但不能创建系统VPN', async t => {
  const f = fixture(t, { empty: true });
  await f.warm();
  assertWarm(f);
  assert.equal(f.snapshot().profile, '');
  assert.equal(f.calls.find(call => call.name === 'start').args[0].configPath, '');
  f.finishWarmupDelay();
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(f.count('reclaimMemory'), 0);
  const reply = await f.request('connect', 'empty-connect').result;
  assert.notEqual(reply.status, 200);
  assert.equal(f.count('create'), 0);
  assert.equal(f.count('attachTun'), 0);
});

test('VPN 宿主响应低内存通知，合并并发回收并在销毁时退订', async t => {
  const f = fixture(t);
  await f.warm();
  await connect(f);
  const callback = f.environmentCallback;
  for (const level of [0, 3, 4]) callback.onMemoryLevel(level);
  assert.equal(f.count('reclaimMemory'), 0);
  const work = f.hold('reclaimMemory');
  callback.onMemoryLevel(5);
  await work.entered;
  callback.onMemoryLevel(6);
  assert.equal(f.count('reclaimMemory'), 1);
  work.release();
  await new Promise(resolve => setImmediate(resolve));
  f.fail('reclaimMemory');
  for (const level of [1, 2, 6]) {
    callback.onMemoryLevel(level);
    await new Promise(resolve => setImmediate(resolve));
  }
  assert.equal(f.count('reclaimMemory'), 4);
  assertConnected(f);
  await f.shutdown();
  assert.equal(f.environmentCallback, undefined);
  callback.onMemoryLevel(2);
  assert.equal(f.count('reclaimMemory'), 4);
});

test('只有当前配置时预热收尾也回收一次，并合并同时到达的系统压力', async t => {
  const f = fixture(t);
  await f.warm();
  assert.equal(f.count('reclaimMemory'), 0);
  const work = f.hold('reclaimMemory');
  f.finishWarmupDelay();
  await work.entered;
  f.environmentCallback.onMemoryLevel(2);
  assert.equal(f.count('reclaimMemory'), 1);
  work.release();
});

test('预取失败也归还闲置页，预取期间销毁宿主则跳过', async t => {
  for (const destroy of [false, true]) {
    const f = fixture(t);
    const path = `${filesDir}/profiles/list.json`;
    const list = JSON.parse(f.files.get(path));
    list.profiles.push({ ...list.profiles[0], id: 'other' });
    f.files.set(path, JSON.stringify(list));
    await f.warm();
    const prefetch = f.hold('prefetch');
    f.fail('prefetch');
    f.finishWarmupDelay();
    await prefetch.entered;
    if (destroy) await f.shutdown();
    prefetch.release();
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(f.count('reclaimMemory'), destroy ? 0 : 1);
  }
});

test('VPN 将同一份网络设置用于系统接口和内核，旧配置保留原有默认值', async t => {
  const f = fixture(t);
  await f.warm();
  await connect(f);
  const initial = f.calls.find(call => call.name === 'create').args[0];
  assert.equal(initial.mtu, 1500);
  assert.equal(initial.isIPv6Accepted, false);
  assert.equal(initial.routes.length, 1);
  assert.equal(initial.routes[0].destination.address.address, '0.0.0.0');
  assert.deepEqual(Array.from(initial.blockedApplications), ['fixture.application']);
  assert.equal(f.calls.find(call => call.name === 'attachTun').args[1].dnsHijacking, true);
  assert.equal((await f.request('disconnect', 'disconnect-advanced').result).status, 200);

  f.replaceRuntime({ network: {
    stack: 'mips', mtu: 1400, ipv6: true, dnsHijacking: false, congestionController: 'bbr',
    bypassPrivateRoute: true, routeAddress: ['192.0.2.0/24', '2001:db8::/32'],
    routeExcludeAddress: ['192.0.2.0/25', '2001:db8::/33'],
    excludedApplications: ['com.example.direct', 'fixture.application', 'com.example.direct', 'com.example.reader']
  } });
  assert.equal((await f.request('connect', 'connect-advanced').result).status, 200);
  const config = f.calls.filter(call => call.name === 'create').at(-1).args[0];
  const core = f.calls.filter(call => call.name === 'attachTun').at(-1).args[1];
  assert.equal(config.isIPv6Accepted, true);
  assert.equal(config.addresses[1].address.family, 2);
  assert.ok(config.dnsAddresses.includes('fdfe:dcba:9876::2'));
  assert.deepEqual(Array.from(config.blockedApplications),
    ['fixture.application', 'com.example.direct', 'com.example.reader']);
  assert.equal(config.mtu, 1400);
  assert.equal(core.mtu, config.mtu);
  assert.equal(core.ipv6, config.isIPv6Accepted);
  assert.equal(core.stack, 'mips');
  assert.equal(core.congestionController, 'bbr');
  assert.equal(core.dnsHijacking, false);
  assert.deepEqual(Array.from(config.routes, route => [
    route.destination.address.address, route.destination.prefixLength
  ]), [
    ['192.0.2.128', 25], ['172.19.0.2', 32], ['2001:db8:8000:0:0:0:0:0', 33],
    ['fdfe:dcba:9876:0:0:0:0:2', 128]
  ]);
});

test('VPN 分应用访问控制在关闭、黑名单与白名单模式下严格互斥并保护自身包名', async t => {
  const f = fixture(t);
  await f.warm();

  // 关闭模式：保留两份名单数据，但只向系统下发自身排除，不带 trustedApplications。
  f.replaceRuntime({ network: {
    stack: 'gvisor', mtu: 1500, ipv6: false, dnsHijacking: true,
    appAccessMode: 'off',
    excludedApplications: ['com.example.direct'],
    trustedApplications: ['com.example.browser']
  } });
  assert.equal((await f.request('connect', 'connect-off').result).status, 200);
  const offConfig = f.calls.filter(call => call.name === 'create').at(-1).args[0];
  assert.deepEqual(Array.from(offConfig.blockedApplications), ['fixture.application']);
  assert.equal(offConfig.trustedApplications, undefined);
  assert.equal((await f.request('disconnect', 'disconnect-off').result).status, 200);

  // 白名单模式：仅下发 trustedApplications（剔除自身、不传 blockedApplications），上限 256 项。
  const maxTrusted = Array.from({ length: 256 }, (_unused, index) => `com.example.app${index}`);
  f.replaceRuntime({ network: {
    stack: 'gvisor', mtu: 1500, ipv6: false, dnsHijacking: true,
    appAccessMode: 'trusted',
    excludedApplications: ['com.example.direct'],
    trustedApplications: ['fixture.application', ...maxTrusted, 'com.example.app0']
  } });
  assert.equal((await f.request('connect', 'connect-trusted-max').result).status, 200);
  const trustedConfig = f.calls.filter(call => call.name === 'create').at(-1).args[0];
  assert.equal(trustedConfig.blockedApplications, undefined);
  assert.equal(trustedConfig.trustedApplications.length, 256);
  assert.ok(!trustedConfig.trustedApplications.includes('fixture.application'));
  assert.equal((await f.request('disconnect', 'disconnect-trusted-max').result).status, 200);

  // 空白名单（或仅含自身包名）不得创建系统 VPN，防止空数组被系统按全局代理处理。
  const createdBeforeReject = f.count('create');
  f.replaceRuntime({ network: {
    stack: 'gvisor', mtu: 1500, ipv6: false, dnsHijacking: true,
    appAccessMode: 'trusted',
    trustedApplications: ['fixture.application']
  } });
  assert.equal((await f.request('connect', 'connect-trusted-empty').result).status, 500);
  assert.equal(f.count('create'), createdBeforeReject);

  // 白名单超过 256 项或黑名单超过 255 项直接拒绝，不静默截断。
  f.replaceRuntime({ network: {
    stack: 'gvisor', mtu: 1500, ipv6: false, dnsHijacking: true,
    appAccessMode: 'trusted',
    trustedApplications: [...maxTrusted, 'com.example.overflow']
  } });
  assert.equal((await f.request('connect', 'connect-trusted-overflow').result).status, 500);
  assert.equal(f.count('create'), createdBeforeReject);

  const overflowBlocked = Array.from({ length: 256 }, (_unused, index) => `com.example.block${index}`);
  f.replaceRuntime({ network: {
    stack: 'gvisor', mtu: 1500, ipv6: false, dnsHijacking: true,
    appAccessMode: 'blocked',
    excludedApplications: overflowBlocked
  } });
  assert.equal((await f.request('connect', 'connect-blocked-overflow').result).status, 500);
  assert.equal(f.count('create'), createdBeforeReject);
});

test('重复连接和断开幂等，保留同一个核心、配置与更新调度器', async t => {
  const f = fixture(t);
  await f.warm();
  const identity = f.snapshot();
  await connect(f);
  assert.equal((await f.request('connect', 'connect-1').result).status, 200);
  assert.equal((await f.request('connect', 'connect-2').result).status, 200);
  assert.equal(f.count('create'), 1);
  assert.equal(f.count('attachTun'), 1);
  assert.equal((await f.request('disconnect', 'disconnect-1').result).status, 200);
  const detached = { detach: f.count('detachTun'), destroy: f.count('destroy') };
  assert.equal((await f.request('disconnect', 'disconnect-1').result).status, 200);
  assert.equal((await f.request('disconnect', 'disconnect-2').result).status, 200);
  assert.equal(f.count('detachTun'), detached.detach);
  assert.equal(f.count('destroy'), detached.destroy);
  assertWarm(f);
  assert.equal(f.snapshot().bootId, identity.bootId);
  assert.equal(f.snapshot().configRevision, identity.configRevision);
  assert.equal(f.count('start'), 1);
  assert.equal(f.count('stop'), 0);
  assert.equal(f.count('scheduler.stop'), 0);
  assert.equal(f.schedulers[0].running, true);
  assert.equal(f.receipt(), undefined);
  await connect(f, 'reconnect');
  assert.equal(f.count('createVpnConnection'), 1);
  assert.equal(f.snapshot().bootId, identity.bootId);
});

test('平台create拒绝且清理成功后撤销启动意图，可直接重试', async t => {
  const f = fixture(t);
  await f.warm();
  f.fail('create');
  const reply = await f.request('connect', 'failed-create').result;
  assert.equal(reply.status, 500);
  assert.equal(reply.body.message, 'vpn_create_failed');
  assert.equal(f.count('attachTun'), 0);
  assert.equal(f.platformCreated, false);
  assertWarm(f);
  assert.equal(f.runtime().vpnIntent, 'stopped');
  assert.equal(f.runtime().vpnOperation, 'failed-create');
  assert.equal(f.count('stop'), 0);
  assert.equal(f.receipt(), undefined);
  await connect(f, 'retry-create');
});

test('create和destroy失败时保留重试停止，直到平台确认清理', async t => {
  const f = fixture(t);
  await f.warm();
  f.fail('create');
  f.fail('destroy');
  const reply = await f.request('connect', 'failed-create-and-cleanup').result;
  assert.equal(reply.status, 500);
  assert.equal(reply.body.message, 'vpn_create_failed;vpn_destroy_failed');
  assert.equal(f.runtime().vpnIntent, 'started');
  assert.equal(f.snapshot().forward, 'failed');
  assert.equal(f.snapshot().vpnCreated, false);
  assert.equal((await f.request('disconnect', 'retry-cleanup').result).status, 200);
  assertWarm(f);
  await connect(f, 'retry-create');
});

test('连接失败回滚不覆盖清理期间写入的新启动意图', async t => {
  const f = fixture(t);
  await f.warm();
  f.fail('create');
  const cleanup = f.hold('destroy');
  const failing = f.request('connect', 'old-connect');
  await cleanup.entered;
  const retry = f.request('connect', 'new-connect');
  cleanup.release();
  assert.equal((await failing.result).status, 409);
  assert.equal((await retry.result).status, 200);
  assertConnected(f);
  assert.equal(f.runtime().vpnIntent, 'started');
  assert.equal(f.runtime().vpnOperation, 'new-connect');
});

for (const cleanupFailure of [undefined, 'detachTun', 'destroy']) {
  test(`attach失败独立尝试两条清理路径${cleanupFailure ? `，${cleanupFailure}失败可重试` : ''}`, async t => {
    const f = fixture(t);
    await f.warm();
    f.fail('attachTun');
    if (cleanupFailure) f.fail(cleanupFailure);
    assert.notEqual((await f.request('connect', 'failed-attach').result).status, 200);
    assert.ok(f.count('detachTun') >= 1);
    assert.equal(f.count('destroy'), 1);
    assert.equal(f.snapshot().running, true);
    assert.equal(f.snapshot().tunAttached, false);
    assert.notEqual(f.snapshot().forward, 'running');
    assert.equal(f.snapshot().vpnCreated, cleanupFailure === 'destroy');
    assert.equal(f.runtime().vpnIntent, cleanupFailure === undefined ? 'stopped' : 'started');
    assert.equal(f.platformCreated, cleanupFailure === 'destroy');
    assert.equal(f.count('stop'), 0);
    assert.equal(f.receipt(), undefined);
    assert.equal((await f.request('disconnect', 'retry-cleanup').result).status, 200);
    assertWarm(f);
  });
}

test('断开detach失败仍销毁平台VPN，残留TUN只有重试成功才清零', async t => {
  const f = fixture(t);
  await f.warm();
  await connect(f);
  f.fail('detachTun');
  assert.notEqual((await f.request('disconnect', 'failed-detach').result).status, 200);
  assert.equal(f.count('destroy'), 1);
  assert.equal(f.platformCreated, false);
  assert.equal(f.snapshot().vpnCreated, false);
  assert.equal(f.snapshot().tunAttached, true);
  assert.notEqual(f.snapshot().forward, 'stopped');
  assert.equal(f.receipt(), undefined);
  assert.equal((await f.request('disconnect', 'retry-detach').result).status, 200);
  assertWarm(f);
  assert.equal(f.count('stop'), 0);
});

test('断开destroy失败保留系统VPN事实，重试后才报告停止', async t => {
  const f = fixture(t);
  await f.warm();
  await connect(f);
  f.fail('destroy');
  assert.notEqual((await f.request('disconnect', 'disconnect-failed').result).status, 200);
  assert.equal(f.snapshot().tunAttached, false);
  assert.equal(f.snapshot().vpnCreated, true);
  assert.equal(f.platformCreated, true);
  assert.notEqual(f.snapshot().forward, 'stopped');
  assert.equal(f.receipt(), undefined);
  assert.equal((await f.request('disconnect', 'disconnect-retry').result).status, 200);
  assertWarm(f);
  assert.equal(f.count('destroy'), 2);
  assert.equal(f.count('stop'), 0);
});

test('onDestroy等待迟到create并释放资源，不附加TUN或提前写停止回执', async t => {
  const f = fixture(t);
  await f.warm();
  const gate = f.hold('create');
  const request = f.request('connect', 'connect-during-destroy');
  await gate.entered;
  f.instance.onDestroy();
  const cleanup = f.instance.cleanupPending;
  assert.ok(cleanup);
  assert.equal(f.receipt(), undefined);
  gate.release();
  assert.notEqual((await request.result).status, 200);
  await cleanup;
  assert.equal(f.count('attachTun'), 0);
  assert.equal(f.platformCreated, false);
  assert.equal(f.snapshot().running, false);
  assert.equal(f.snapshot().tunAttached, false);
  assert.deepEqual(f.receipt(), f.activeInstance());
  assert.equal(f.count('stop'), 1);
});

test('迟到connect不能越过已经写盘并完成的disconnect操作token', async t => {
  const f = fixture(t);
  await f.warm();
  f.intent('started', 'old-connect');
  assert.equal((await f.request('disconnect', 'new-disconnect').result).status, 200);
  const reply = await f.request('connect', 'old-connect', {}, false).result;
  assert.equal(reply.status, 409);
  assert.equal(f.count('create'), 0);
  assertWarm(f);
});

test('create等待期间token变更使旧连接回滚，串行断开完成后才能再次连接', async t => {
  const f = fixture(t);
  await f.warm();
  const gate = f.hold('create');
  const connecting = f.request('connect', 'old-connect');
  await gate.entered;
  const disconnecting = f.request('disconnect', 'new-disconnect');
  gate.release();
  assert.equal((await connecting.result).status, 409);
  assert.equal((await disconnecting.result).status, 200);
  assert.equal(f.count('attachTun'), 0);
  assert.equal(f.count('destroy'), 1);
  assertWarm(f);
  await connect(f, 'latest-connect');
  assert.equal(f.count('create'), 2);
});

test('attach等待期间token变更也会卸载迟到TUN并释放系统VPN', async t => {
  const f = fixture(t);
  await f.warm();
  const gate = f.hold('attachTun');
  const connecting = f.request('connect', 'old-connect');
  await gate.entered;
  const disconnecting = f.request('disconnect', 'new-disconnect');
  gate.release();
  assert.equal((await connecting.result).status, 409);
  assert.equal((await disconnecting.result).status, 200);
  assertWarm(f);
  assert.equal(f.count('attachTun'), 1);
  assert.ok(f.count('detachTun') >= 1);
  assert.equal(f.count('destroy'), 1);
});

test('陈旧boot不能断开当前VPN，当前boot断开不依赖旧配置revision', async t => {
  const f = fixture(t);
  await f.warm();
  await connect(f);
  const before = { detach: f.count('detachTun'), destroy: f.count('destroy') };
  assert.equal((await f.request('disconnect', 'stale-disconnect', { bootId: 'old.boot' }).result).status, 409);
  assertConnected(f);
  assert.equal(f.count('detachTun'), before.detach);
  assert.equal(f.count('destroy'), before.destroy);
  f.mutateStatus({ configRevision: 2 });
  assert.equal((await f.request('disconnect', 'latest-disconnect', { configRevision: 1 }).result).status, 200);
  assertWarm(f);
  assert.equal(f.snapshot().configRevision, 2);
});

for (const stale of [{ bootId: 'old.boot' }, { profile: 'old-profile' }, { configRevision: 2 }]) {
  test(`陈旧连接身份${Object.keys(stale)[0]}返回409且不触碰平台资源`, async t => {
    const f = fixture(t);
    await f.warm();
    assert.equal((await f.request('connect', 'stale-connect', stale).result).status, 409);
    assert.equal(f.count('create'), 0);
    assert.equal(f.count('attachTun'), 0);
    assertWarm(f);
  });
}

test('创建期间配置换代由原子attach校验拒绝，并清理已创建系统VPN', async t => {
  const f = fixture(t);
  await f.warm();
  const gate = f.hold('create');
  const request = f.request('connect', 'stale-during-create');
  await gate.entered;
  f.mutateStatus({ configRevision: 2 });
  gate.release();
  assert.equal((await request.result).status, 409);
  assert.equal(f.snapshot().tunAttached, false);
  assert.equal(f.snapshot().vpnCreated, false);
  assert.equal(f.platformCreated, false);
  assert.equal(f.snapshot().configRevision, 2);
});

test('HTTP请求者超时离开不取消已经入队的转发操作', async t => {
  const f = fixture(t);
  await f.warm();
  const gate = f.hold('create');
  const request = f.request('connect', 'abandoned-http');
  await gate.entered;
  request.detach();
  const reported = f.hold('updateVpnState');
  gate.release();
  await reported.entered;
  reported.release();
  // 同一操作的重发只等待串行队列，不再次创建VPN。
  assert.equal((await f.request('connect', 'abandoned-http').result).status, 200);
  assertConnected(f);
  assert.equal(f.count('create'), 1);
  assert.equal(f.count('attachTun'), 1);
});

for (const failure of ['stop', 'destroy']) {
  test(`完整停止${failure}失败不写回执，重试保留实例代次`, async t => {
    const f = fixture(t);
    await f.warm();
    await connect(f);
    const active = f.activeInstance();
    f.fail(failure);
    f.instance.onDestroy();
    await assert.rejects(f.instance.cleanupPending);
    assert.equal(f.receipt(), undefined);
    assert.equal(f.runtime().vpnIntent, 'stopped', '系统销毁扩展时即使清理报错也应复位磁盘连接意图，避免误当崩溃重连');
    assert.ok(f.count('stop') >= 1);
    assert.ok(f.count('destroy') >= 1);
    await f.shutdown();
    assert.equal(f.snapshot().running, false);
    assert.equal(f.snapshot().tunAttached, false);
    assert.equal(f.platformCreated, false);
    assert.deepEqual(f.receipt(), active);
  });
}

test('create等待期间secret换代拒绝旧宿主继续连接并释放迟到资源', async t => {
  const f = fixture(t);
  await f.warm();
  const gate = f.hold('create');
  const request = f.request('connect', 'old-secret-connect');
  await gate.entered;
  f.replaceRuntime({ secret: 'new.fixture.secret' });
  gate.release();
  assert.equal((await request.result).status, 409);
  assert.equal(f.count('attachTun'), 0);
  assert.equal(f.platformCreated, false);
  assert.equal(f.snapshot().vpnCreated, false);
  assert.equal(f.snapshot().tunAttached, false);
});

test('完整退出等平台destroy完成后才写实例停止回执', async t => {
  const f = fixture(t);
  await f.warm();
  await connect(f);
  const gate = f.hold('destroy');
  f.instance.onDestroy();
  const cleanup = f.instance.cleanupPending;
  await gate.entered;
  assert.equal(f.receipt(), undefined);
  assert.equal(f.platformCreated, true);
  gate.release();
  await cleanup;
  assert.equal(f.platformCreated, false);
  assert.equal(f.snapshot().running, false);
  assert.equal(f.snapshot().tunAttached, false);
  assert.deepEqual(f.receipt(), f.activeInstance());
});

test('停止回执只对应被清理的实例，不能伪装成后来实例的停止证据', async t => {
  const f = fixture(t);
  await f.warm();
  const original = f.activeInstance();
  const gate = f.hold('stop');
  f.instance.onDestroy();
  await gate.entered;
  const newer = { secret: original.secret, instance: 'newer.instance' };
  f.replaceInstance(newer);
  assert.equal(f.receipt(), undefined);
  gate.release();
  await f.instance.cleanupPending;
  assert.notDeepEqual(f.receipt(), newer);
  if (f.receipt() !== undefined) assert.deepEqual(f.receipt(), original);
});

test('单一原生命令注册仍路由真实profiles/changed处理器，普通断开后可继续更新', async t => {
  const f = fixture(t);
  await f.warm();
  assert.equal(f.registrations, 1);
  assert.equal((await f.command('profiles/changed', {}).result).status, 200);
  assert.equal(f.schedulers[0].reschedules, 1);
  assert.equal((await f.request('disconnect', 'already-stopped').result).status, 200);
  const reply = await f.command('profiles/changed', {}).result;
  assert.equal(reply.status, 200);
  assert.equal(reply.body.ok, true);
  assert.equal(f.schedulers[0].reschedules, 2);
  assert.equal(f.registrations, 1);
  assert.equal(f.schedulers[0].running, true);
});

test('在线图标集命令经 VPN 下载，成功提交后只返回回执', async t => {
  const f = fixture(t);
  await f.warm();
  await connect(f);
  const request = { expectedRevision: 'default', revision: 'icons.1', id: '', name: '',
    url: 'https://example.test/icons.json' };
  assert.deepEqual(await f.command('profiles/icon-set-download', request).result, { status: 200, body: { ok: true } });
  assert.equal(f.count('downloadIconSet'), 1);
  const catalog = JSON.parse(f.files.get(`${filesDir}/profiles/icon-sets.json`));
  assert.equal(catalog.revision, 'icons.1');
  assert.equal(catalog.sets[0].name, 'Fixture icons');
  assert.equal((await f.command('profiles/icon-set-download', request).result).status, 409);
  assert.equal(f.count('downloadIconSet'), 1);
});

// 启动卡在内核调用里时，core.stop 也会被生命周期锁挡住；看门狗必须让宿主退出，界面才能凭进程取证确认停止。
test('启动卡在内核调用时销毁宿主，看门狗记录事件并结束进程而不写停止回执', async t => {
  const f = fixture(t);
  const held = f.hold('start');
  f.instance.onCreate({});
  await held.entered;
  f.instance.onDestroy();
  for (let index = 0; index < 20; index++) await Promise.resolve();
  assert.equal(f.count('exit'), 0, 'cleanup must get its window before the watchdog fires');
  f.fireTimers(3000);
  for (let index = 0; index < 50 && f.count('exit') === 0; index++) await Promise.resolve();
  assert.equal(f.count('exit'), 1);
  assert.equal(f.receipt(), undefined);
  const exit = f.events().find(event => event.ev === 'vpn_exit');
  assert.ok(exit, 'exit reason must reach the event log before the process ends');
  assert.equal(exit.kv.reason, 'cleanup_timeout');
  assert.equal(exit.kv.stage, 'core_start');
  assert.equal(exit.kv.step, 'await_startup');
  held.release();
});

test('正常销毁在看门狗之前完成清理，写停止回执且不结束进程', async t => {
  const f = fixture(t);
  await f.warm();
  await f.shutdown();
  for (let index = 0; index < 50; index++) await Promise.resolve();
  f.fireTimers(3000);
  assert.equal(f.count('exit'), 0);
  assert.ok(f.receipt());
  const names = f.events().map(event => event.ev);
  assert.ok(names.includes('vpn_core_ready') && names.includes('vpn_cleanup_done'), names.join(','));
});

test('create报2203002且属于本应用残留时，自动销毁并重试一次可恢复连接', async t => {
  const f = fixture(t);
  await f.warm();
  f.fail('create', 'VPN exist already, please execute destroy first', 2203002);
  await connect(f, 'recover-residual');
  assert.equal(f.count('create'), 2);
  assert.equal(f.count('destroy'), 1);
  assert.equal(f.count('attachTun'), 1);
});

test('create报2203002且destroy后仍冲突时返回vpn_already_exists，不滞留清理态且后续可重连', async t => {
  const f = fixture(t);
  await f.warm();
  f.fail('create', 'VPN exist already, please execute destroy first', 2203002);
  f.fail('create', 'VPN exist already, please execute destroy first', 2203002);
  const reply = await f.request('connect', 'other-vpn-active').result;
  assert.equal(reply.status, 409);
  assert.equal(reply.body.message, 'vpn_already_exists');
  assert.equal(f.count('create'), 2);
  assert.equal(f.count('destroy'), 1);
  assert.equal(f.count('attachTun'), 0);
  assertWarm(f);
  assert.equal(f.runtime().vpnIntent, 'stopped');
  const tunFailed = f.events().find(event => event.ev === 'vpn_tun_failed');
  assert.ok(tunFailed);
  assert.equal(tunFailed.kv.phase, 'vpn_create_failed');
  assert.equal(tunFailed.kv.code, 2203002);
  await connect(f, 'after-other-vpn-stopped');
});

test('create报2203002且destroy返回2200002时确认为他方VPN占用，不锁死为待清理态', async t => {
  const f = fixture(t);
  await f.warm();
  f.fail('create', 'VPN exist already, please execute destroy first', 2203002);
  f.fail('destroy', 'Operation failed', 2200002);
  const reply = await f.request('connect', 'other-vpn-destroy-denied').result;
  assert.equal(reply.status, 409);
  assert.equal(reply.body.message, 'vpn_already_exists');
  assert.equal(f.count('create'), 1);
  assert.equal(f.count('destroy'), 1);
  assert.equal(f.count('attachTun'), 0);
  assertWarm(f);
  assert.equal(f.runtime().vpnIntent, 'stopped');
  const tunFailed = f.events().find(event => event.ev === 'vpn_tun_failed');
  assert.ok(tunFailed);
  assert.equal(tunFailed.kv.code, 2203002);
  await connect(f, 'retry-after-other-vpn');
});

test('create报2203002且destroy返回2200003内部错误时保留待清理态，重试停止后可恢复', async t => {
  const f = fixture(t);
  await f.warm();
  f.fail('create', 'VPN exist already, please execute destroy first', 2203002);
  f.fail('destroy', 'System internal error', 2200003);
  f.fail('destroy', 'System internal error', 2200003);
  const reply = await f.request('connect', 'residual-destroy-internal-error').result;
  assert.equal(reply.status, 500);
  assert.equal(reply.body.message, 'vpn_create_failed;vpn_destroy_failed');
  assert.equal(f.snapshot().forward, 'failed');
  assert.equal(f.runtime().vpnIntent, 'started');
  assert.equal((await f.request('disconnect', 'retry-stop-cleanup').result).status, 200);
  assertWarm(f);
  await connect(f, 'connect-after-cleanup');
});

test('2203002自恢复destroy期间收到新连接，旧请求返回409且不覆盖新连接意图', async t => {
  const f = fixture(t);
  await f.warm();
  f.fail('create', 'VPN exist already, please execute destroy first', 2203002);
  const cleanup = f.hold('destroy');
  const first = f.request('connect', 'old-2203002');
  await cleanup.entered;
  const second = f.request('connect', 'new-connect-during-2203002');
  cleanup.release();
  assert.equal((await first.result).status, 409);
  assert.equal((await second.result).status, 200);
  assertConnected(f);
  assert.equal(f.runtime().vpnIntent, 'started');
  assert.equal(f.runtime().vpnOperation, 'new-connect-during-2203002');
});
