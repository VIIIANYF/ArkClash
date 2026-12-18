import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { join, relative } from 'node:path';
import test from 'node:test';
import vm from 'node:vm';

const ts = createRequire(import.meta.url)(process.env.ARKCLASH_TYPESCRIPT);
const main = new URL('../../entry/src/main/', import.meta.url);
const context = { filesDir: '/fixture', applicationInfo: { name: 'fixture' } };
const running = {
  running: true, intent: 'started', forward: 'running', sessionMode: 'tun', listenersOpen: true,
  tunAttached: true, vpnCreated: true, profile: 'active', bootId: 'boot', revision: 1, configRevision: 1
};
const tick = () => new Promise(resolve => setImmediate(resolve));
const compiled = new Map();

function load(path, bindings, globals = {}) {
  if (!compiled.has(path)) {
    const source = readFileSync(new URL(`ets/${path}.ets`, main), 'utf8');
    compiled.set(path, ts.transpileModule(source, {
      fileName: `${path}.ts`, compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 }
    }).outputText);
  }
  const module = { exports: {} };
  vm.runInNewContext(compiled.get(path), {
    module, exports: module.exports, ...globals,
    require(name) {
      assert.ok(Object.hasOwn(bindings, name), `unexpected dependency in ${path}: ${name}`);
      return bindings[name];
    }
  }, { filename: path });
  return module.exports;
}

const controls = load('features/home/HomeRunControls', {});
const format = load('components/Format', {});
const profiles = {
  async withProfileDataLock(_dir, operation) { return operation(); },
  async readListAsync() { return { current: 'selected', profiles: [
    { id: 'selected', name: 'Selected' }, { id: 'active', name: 'Active' }
  ] }; },
  findProfile(list, id) { return list.profiles.find(profile => profile.id === id); }
};

function dataFixture(formKit = {}) {
  const state = {
    instance: { secret: 'fixture', instance: 'one' }, status: { ...running }, receipt: false,
    allow: false, preference: true, port: 7890, address: '192.0.2.10', bearer: 'wifi',
    sockets: [], timers: new Map(), lanReads: 0, revisionsRead: [], hostPresent: true, processQueries: 0
  };
  const runtime = {
    async runtimeMayBeActive(dir) {
      assert.equal(dir, context.filesDir);
      state.processQueries++;
      return state.hostPresent && !state.receipt;
    },
    async readRuntime() { return state.config ?? (state.instance && { secret: state.instance.secret }); },
    async readRuntimeInstance() { return state.instance; },
    async wasRuntimeStopped(_dir, secret) { return state.receipt && secret === state.instance?.secret; }
  };
  const core = load('client/CoreClient', {
    '@kit.CryptoArchitectureKit': {}, '../shared/EventLog': {}, '../shared/Runtime': runtime,
    './VpnNetworkSettings': {}, '../shared/profiles/Store': profiles, './VpnHostBinding': {},
    '@kit.NetworkKit': { http: { RequestMethod: { GET: 'GET' }, HttpDataType: { STRING: 0 },
      createHttp: () => ({
        async request() {
          const result = JSON.stringify(state.status);
          state.revisionsRead.push(state.status?.revision);
          await state.statusGate;
          return { responseCode: result ? 200 : 503, result };
        },
        destroy() {}
      })
    } }
  });
  const controller = {
    async getAllowLan() { state.lanReads++; return state.allow; },
    async getProxyPort() { return state.port; }
  };
  class ControllerSocket {
    constructor(path, receive) { this.path = path; this.receive = receive; this.stops = 0; }
    start(dir) { assert.equal(dir, context.filesDir); state.sockets.push(this); }
    stop() { this.stops++; }
  }
  const data = load('pages/DesktopWidgetData', {
    '@kit.FormKit': formKit,
    '@kit.ArkData': { preferences: { async getPreferences() {
      return { get: async () => { await state.preferenceGate; return state.preference; } };
    } } },
    '../client/Controller': controller, '../client/CoreClient': core, '../shared/ControllerSocket': { ControllerSocket },
    '../components/Format': format, '../features/home/HomeRunControls': controls,
    '../client/LanAddress': { async lanNetwork() { return { address: state.address, bearer: state.bearer }; } },
    '../shared/profiles/Store': { ...profiles, async readListAsync() {
      await state.profileReadGate;
      return profiles.readListAsync();
    } }, '../shared/Runtime': runtime
  }, {
    setTimeout(callback, ms) { state.timers.set(callback, ms); return callback; },
    clearTimeout(id) { state.timers.delete(id); }
  });
  return { state, widgetSnapshot: data.widgetSnapshot, publishWidget: data.publishWidget,
    snapshot: (lan = false, traffic = false) => data.widgetSnapshot(context, lan, traffic) };
}

test('卡片只用运行事实显示 VPN、仅代理、暂停及待清理状态', async () => {
  const { state, snapshot } = dataFixture();
  for (const [changes, expected] of [
    [{}, 'on'], [{ listenersOpen: false }, 'on'],
    [{ sessionMode: 'proxyOnly', vpnCreated: false, tunAttached: false }, 'proxy'],
    [{ tunAttached: false }, 'failed'], [{ forward: 'preparing' }, 'busy'],
    [{ forward: 'paused' }, 'paused'], [{ forward: 'interrupted' }, 'failed'],
    [{ intent: 'stopped', forward: 'failed' }, 'failed']
  ]) {
    state.status = { ...running, ...changes };
    const data = await snapshot();
    assert.equal(data.state, expected, JSON.stringify(changes));
    assert.equal(data.profile, 'Active');
  }
  state.status = undefined;
  const uncertain = await snapshot(true, true);
  assert.deepEqual([uncertain.state, uncertain.vpnAction, uncertain.canShare], ['unknown', 'refresh', 'no']);
  state.receipt = true;
  const stopped = await snapshot();
  assert.deepEqual([stopped.state, stopped.vpnAction, stopped.profile], ['off', 'start', 'Selected']);
  state.instance = undefined;
  const first = await snapshot();
  assert.equal(first.vpnAction, 'open');
  state.config = { secret: 'starting' };
  const starting = await snapshot();
  assert.deepEqual([starting.state, starting.vpnAction], ['unknown', 'refresh']);
  assert.equal(state.lanReads, 0);
  assert.equal(state.sockets.length, 0);
});

test('控制器应答期间实例换代，旧应答不能证明新实例已连接', async () => {
  const { state, snapshot } = dataFixture();
  let release;
  state.statusGate = new Promise(resolve => { release = resolve; });
  const pending = snapshot();
  await tick();
  state.instance = { ...state.instance, instance: 'two' };
  state.status = undefined;
  release();
  const data = await pending;
  assert.equal(data.state, 'unknown');
  assert.equal(data.vpnAction, 'refresh');
});

test('新配置已写入但旧实例和停止回执仍在时，桌面卡片保留刷新入口', async () => {
  const { state, snapshot } = dataFixture();
  state.receipt = true;
  state.config = { secret: 'new-host' };
  const data = await snapshot(true);
  assert.deepEqual([data.state, data.vpnAction, data.canShare], ['unknown', 'refresh', 'no']);
});

test('读取局域网设置期间实例换代，即使沿用同一配置也要丢弃停止快照', async () => {
  const { state, snapshot } = dataFixture();
  state.status = undefined;
  state.receipt = true;
  let release;
  state.preferenceGate = new Promise(resolve => { release = resolve; });
  const pending = snapshot(true);
  await tick();
  state.instance = { ...state.instance, instance: 'two' };
  state.receipt = false;
  release();
  const data = await pending;
  assert.deepEqual([data.state, data.vpnAction, data.canShare], ['unknown', 'refresh', 'no']);
});

test('局域网端点要求实时共享、开放的入站、有效端口和本地地址', async () => {
  const { state, snapshot } = dataFixture();
  const read = async () => {
    const data = await snapshot(true);
    return [data.lan, data.endpoint];
  };
  assert.deepEqual(await read(), ['off', '']);
  state.allow = true;
  assert.deepEqual(await read(), ['on', '192.0.2.10:7890']);
  state.status = { ...running, listenersOpen: false };
  assert.deepEqual(await read(), ['waiting', '']);
  state.status = running;
  state.port = 0;
  assert.deepEqual(await read(), ['waiting', '']);
  state.port = 7890;
  state.bearer = 'cellular';
  assert.deepEqual(await read(), ['waiting', '']);
  state.bearer = 'ethernet';
  assert.deepEqual(await read(), ['on', '192.0.2.10:7890']);
  state.address = '';
  assert.deepEqual(await read(), ['waiting', '']);
  assert.equal(state.sockets.length, 0);
});

test('流量只采一帧，零值、损坏帧和超时都释放订阅', async () => {
  const { state, snapshot } = dataFixture();
  for (const [frame, values] of [
    ['{"up":0,"down":1024,"upTotal":1024,"downTotal":2048}', ['1.00 KB', '2.00 KB', '3.00 KB']],
    ['{"upTotal":0,"downTotal":0}', ['0 B', '0 B', '0 B']],
    ['{"upTotal":-1,"downTotal":0}', ['', '', '']],
    ['{"upTotal":"1024","downTotal":0}', ['', '', '']],
    ['{"up":1,"down":8}', ['', '', '']], [undefined, ['', '', '']]
  ]) {
    const pending = snapshot(false, true);
    await tick();
    const socket = state.sockets.at(-1);
    assert.equal(socket.path, '/traffic');
    assert.equal(state.timers.size, 1);
    if (frame !== undefined) socket.receive(frame);
    else {
      const [[expire, ms]] = state.timers;
      assert.ok(ms > 0 && ms <= 5000);
      state.timers.delete(expire);
      expire();
    }
    const data = await pending;
    assert.deepEqual([data.uploaded, data.downloaded, data.total], values);
    assert.equal(Boolean(data.stamp), Boolean(data.total));
    assert.equal(socket.stops, 1);
    assert.equal(state.timers.size, 0);
  }
  assert.equal(state.sockets.length, 6);
  assert.equal(state.lanReads, 0);
});

function publicationDisk(t) {
  const dir = mkdtempSync(join(tmpdir(), 'arkclash-widget-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const local = path => join(dir, relative(context.filesDir, path));
  const files = {
    async readText(path) {
      try { return readFileSync(local(path), 'utf8'); }
      catch (error) { if (error.code !== 'ENOENT') throw error; }
    },
    async writeTextAsync(path, text) { writeFileSync(local(path), text); }
  };
  const locks = new Map();
  const fileIo = {
    OpenMode: { CREATE: 1, READ_WRITE: 2 },
    async open(path) {
      return {
        async lock(exclusive) {
          assert.equal(exclusive, true);
          const previous = locks.get(path);
          locks.set(path, new Promise(resolve => { this.release = resolve; }));
          await previous;
        }
      };
    },
    async close(file) { file.release?.(); }
  };
  return { files, loadPublication: () => load('pages/WidgetPublication', {
    '@kit.CoreFileKit': { fileIo }, '../shared/Files': files
  }) };
}

function formFixture(t) {
  const disk = publicationDisk(t);
  const forms = ['Quick', 'Lan', 'Traffic'].map((type, i) => ({ formId: String(i + 1), formName: type + 'Widget' }));
  const writes = [], commands = [];
  const displayed = new Map();
  const connection = {
    ...running, hostState: 'running', restoreForWidget() {}, async recheck() { return this.hostState === 'running'; },
    async disconnect() { commands.push('stop'); }, async connect() { commands.push('start'); },
    async changeAllowLan(allow) { commands.push(allow ? 'lanOn' : 'lanOff'); }
  };
  const provider = {
    async updateForm(id, binding) {
      if (!forms.some(form => form.formId === id)) throw new Error('form removed');
      const merged = { ...displayed.get(id), ...JSON.parse(binding.data) };
      displayed.set(id, merged);
      writes.push({ id, ...merged });
    },
    async getPublishedRunningFormInfos() { return forms; },
    async getPublishedRunningFormInfoById(id) {
      const form = forms.find(form => form.formId === id);
      if (!form) throw new Error('form removed');
      return form;
    }
  };
  const formKit = {
    formProvider: provider, formInfo: { FormParam: { IDENTITY_KEY: 'id', NAME_KEY: 'name' } },
    FormExtensionAbility: class {}, formBindingData: { createFormBindingData: data => ({ data: JSON.stringify(data) }) }
  };
  const kit = { UIAbility: class {}, appManager: { async getRunningProcessInformation() { return []; } } };
  const log = { hilog: { debug() {} } };
  const snapshots = {
    async widgetSnapshot() { return { state: 'on', vpnAction: 'stop', problem: '' }; },
    publishWidget: dataFixture(formKit).publishWidget
  };
  const loadWidgets = () => load('pages/DesktopWidgets', {
    '@kit.AbilityKit': kit, '@kit.ArkTS': { process: { pid: 87 } },
    '@kit.FormKit': formKit, '@kit.PerformanceAnalysisKit': log, '../client/Connection': { connection },
    '../client/Controller': { async getAllowLan() { return false; } }, '../shared/Files': disk.files,
    '../shared/profiles/Store': profiles, '../shared/Runtime': { async readRuntimeInstance() { return {}; } },
    '../features/home/HomeRunControls': controls, './DesktopWidgetData': snapshots,
    './WidgetPublication': disk.loadPublication()
  });
  const widgets = loadWidgets();
  const abilityBindings = {
    '@kit.AbilityKit': kit, '@kit.FormKit': formKit, '@kit.IPCKit': {}, '@kit.PerformanceAnalysisKit': log,
    '../pages/DesktopWidgets': widgets
  };
  const action = new (load('entryability/WidgetActionAbility', abilityBindings).default)();
  const callbacks = new Map();
  action.context = context;
  action.callee = { on: (key, cb) => callbacks.set(key, cb), off: key => callbacks.delete(key) };
  action.onCreate();
  const send = (formId, command) => callbacks.get('desktopWidget')({
    readString: () => JSON.stringify({ formId, command })
  });
  const extension = new (load('entryability/DesktopFormAbility', abilityBindings).default)();
  extension.context = context;
  return { widgets, loadWidgets, snapshots, action, send, writes, displayed, commands, connection, callbacks,
    extension, kit, forms, provider };
}

test('发布 IPC 未结束前其他进程不能推进代次，IPC 失败后锁会释放', async t => {
  const disk = publicationDisk(t);
  const form = disk.loadPublication(), ui = disk.loadPublication();
  const dir = context.filesDir;
  const epoch = await form.widgetEpoch(dir);
  let release, publishing = false;
  const gate = new Promise(resolve => { release = resolve; });
  const pending = form.publishIfCurrent(dir, epoch, async () => {
    publishing = true;
    await gate;
    throw new Error('IPC failed');
  });
  await tick();
  assert.equal(publishing, true);
  const update = ui.beginWidgetUpdate(dir);
  await tick();
  assert.equal(await ui.widgetEpoch(dir), epoch);
  release();
  await assert.rejects(pending, /IPC failed/);
  const next = await update;
  assert.notEqual(next, epoch);
  assert.equal(await form.widgetEpoch(dir), next);
});

test('私有调用入口按已安装卡片校验动作并在销毁时解除注册', async t => {
  const manifest = ts.parseConfigFileTextToJson('module.json5', readFileSync(new URL('module.json5', main), 'utf8'));
  assert.equal(manifest.error, undefined);
  const entry = manifest.config.module.abilities.find(ability => ability.name === 'WidgetActionAbility');
  assert.equal(entry.exported, false);
  const { send, action, callbacks, commands } = formFixture(t);
  for (const [id, command] of [['1', 'lanOn'], ['3', 'stop'], ['2', 'toggle'], ['404', 'stop']]) {
    send(id, command);
    await tick();
  }
  assert.deepEqual(commands, []);
  send('2', 'lanOn');
  await tick();
  send('1', 'stop');
  await tick();
  assert.deepEqual(commands, ['lanOn', 'stop']);
  action.onDestroy();
  assert.equal(callbacks.size, 0);
});

test('新卡片首次绑定身份后，即使进程查询失败也能读出初始状态', async t => {
  const { kit, extension, writes } = formFixture(t);
  kit.appManager.getRunningProcessInformation = async () => { throw new Error('unavailable'); };
  const initial = await extension.onAddForm({ parameters: { id: '1', name: 'QuickWidget' } });
  const data = JSON.parse(initial.data);
  assert.equal(data.formId, '1');
  await tick();
  assert.equal(writes.findLast(write => write.id === '1')?.state ?? data.state, 'on');
});

test('已校验的操作只锁定来源卡片，忙碌期间仍保留最近一次读数', async t => {
  const { displayed, send, connection, commands } = formFixture(t);
  const previous = { state: 'on', vpnAction: 'stop', canShare: 'yes', problem: '', profile: 'Active', uploaded: '2 KB' };
  displayed.set('1', { ...previous });
  displayed.set('2', { ...previous });
  let release;
  const gate = new Promise(resolve => { release = resolve; });
  connection.recheck = () => gate;
  send('1', 'stop');
  await tick();
  assert.deepEqual(displayed.get('1'), { ...previous, vpnAction: 'busy', canShare: 'no' });
  assert.deepEqual(displayed.get('2'), previous);
  assert.deepEqual(commands, []);
  release(true);
  await tick();
  assert.deepEqual(commands, ['stop']);
  assert.notEqual(displayed.get('1').vpnAction, 'busy');
});

test('断开已执行但结果快照读取失败时，卡片仍提供可用的重试入口', async t => {
  const { displayed, send, snapshots, commands } = formFixture(t);
  displayed.set('1', { formId: '1', state: 'on', vpnAction: 'stop', problem: '' });
  snapshots.widgetSnapshot = async () => { throw new Error('profile storage unavailable'); };
  send('1', 'stop');
  await tick();
  assert.deepEqual(commands, ['stop']);
  const card = displayed.get('1');
  assert.ok(card.vpnAction === 'refresh' || card.vpnAction === 'open' || card.problem === 'retry',
    JSON.stringify(card));
});

test('来源卡片仍在桌面时，一次结果 IPC 失败不应让断开按钮永久忙碌', async t => {
  const { provider, displayed, send, commands } = formFixture(t);
  const update = provider.updateForm.bind(provider);
  let failed = false;
  provider.updateForm = async (id, binding) => {
    if (id === '1' && !failed && JSON.parse(binding.data).vpnAction !== 'busy') {
      failed = true;
      throw new Error('transient IPC failure');
    }
    return update(id, binding);
  };
  send('1', 'stop');
  await tick();
  assert.equal(failed, true);
  assert.deepEqual(commands, ['stop']);
  assert.notEqual(displayed.get('1')?.vpnAction, 'busy');
});

test('发布卡片操作结果期间的多次状态变化会合并刷新，恢复可用按钮', async t => {
  const { provider, widgets, displayed, connection, send, writes } = formFixture(t);
  const update = provider.updateForm.bind(provider);
  let release;
  const publishing = new Promise(resolve => { release = resolve; });
  provider.updateForm = async (id, binding) => {
    if (id === '1' && JSON.parse(binding.data).state === 'busy') { await publishing; }
    return update(id, binding);
  };
  connection.busy = true;
  send('3', 'refresh');
  await tick();
  assert.equal(displayed.get('3')?.state, 'busy');
  connection.busy = false;
  widgets.syncDesktopWidgets(context);
  widgets.syncDesktopWidgets(context);
  release();
  await tick();
  assert.deepEqual(writes.filter(write => write.id === '1').map(write => write.vpnAction), ['busy', 'stop']);
});

test('来源卡片发布失败时，其他卡片的旧更新结束后才允许发布新状态', async t => {
  const { provider, snapshots, loadWidgets, displayed, send } = formFixture(t);
  const update = provider.updateForm.bind(provider);
  let release;
  const publishing = new Promise(resolve => { release = resolve; });
  provider.updateForm = async (id, binding) => {
    if (JSON.parse(binding.data).state === 'on') {
      if (id === '1') { throw new Error('source IPC failed'); }
      if (id === '2') { await publishing; }
    }
    return update(id, binding);
  };
  send('1', 'refresh');
  await tick();
  assert.equal(displayed.get('3')?.state, 'on');
  snapshots.widgetSnapshot = async () => ({ state: 'off', vpnAction: 'start' });
  const refresh = loadWidgets().refreshDesktopForm(context, '2', 'LanWidget');
  await tick();
  release();
  await refresh;
  await tick();
  assert.equal(displayed.get('1')?.problem, 'retry');
  assert.equal(displayed.get('2')?.state, 'off');
});

test('启动失败且补刷新仍确认停止时，保留打开应用的入口', async t => {
  const { widgets, displayed, connection, send, snapshots, writes } = formFixture(t);
  Object.assign(connection, {
    intent: 'stopped', forward: 'stopped', hostState: 'stopped',
    listenersOpen: false, tunAttached: false, vpnCreated: false
  });
  connection.connect = async () => {
    widgets.syncDesktopWidgets(context);
    throw new Error('VPN start requires foreground');
  };
  snapshots.widgetSnapshot = async () => ({ state: 'off', vpnAction: 'start' });
  send('1', 'start');
  await tick();
  assert.equal(writes.filter(write => write.id === '1').length, 3);
  assert.equal(displayed.get('1')?.vpnAction, 'open');
  assert.equal(displayed.get('1')?.problem, 'open');
});

test('应用已恢复连接时重放当前状态，来源卡片重放失败时仍能重试', async t => {
  for (const failReplay of [false, true]) {
    const { provider, widgets, displayed, connection, send, snapshots } = formFixture(t);
    const update = provider.updateForm.bind(provider);
    let release;
    const publishing = new Promise(resolve => { release = resolve; });
    let connected = false;
    snapshots.widgetSnapshot = async () => connected
      ? { state: 'on', vpnAction: 'stop' } : { state: 'off', vpnAction: 'start' };
    connection.recheck = async () => { throw new Error('connection busy'); };
    provider.updateForm = async (id, binding) => {
      const data = JSON.parse(binding.data);
      if (id === '2' && data.problem === 'open') { await publishing; }
      if (id === '1' && failReplay && data.vpnAction === 'stop') { throw new Error('source IPC failed'); }
      return update(id, binding);
    };
    send('1', 'start');
    await tick();
    assert.equal(displayed.get('1')?.vpnAction, 'open');
    connected = true;
    widgets.syncDesktopWidgets(context);
    release();
    await tick();
    assert.equal(displayed.get('1')?.vpnAction, failReplay ? 'refresh' : 'stop');
    assert.equal(displayed.get('1')?.problem, failReplay ? 'retry' : '');
    assert.equal(displayed.get('2')?.problem, '');
  }
});

test('状态变化后首批结果读取失败，其他卡片仍能补上断开状态', async t => {
  const { widgets, displayed, connection, send, snapshots } = formFixture(t);
  connection.disconnect = async () => widgets.syncDesktopWidgets(context);
  let samples = 0;
  snapshots.widgetSnapshot = async () => {
    if (++samples === 1) { throw new Error('profile storage unavailable'); }
    return { state: 'off', vpnAction: 'start' };
  };
  send('1', 'stop');
  await tick();
  assert.equal(samples, 2);
  assert.equal(displayed.get('2')?.state, 'off');
  assert.equal(displayed.get('2')?.problem, '');
});

test('操作执行期间应用已接管连接时，按最终状态清除旧错误', async t => {
  const { widgets, displayed, connection, send } = formFixture(t);
  connection.recheck = async () => {
    widgets.syncDesktopWidgets(context);
    throw new Error('host generation changed');
  };
  send('1', 'start');
  await tick();
  assert.equal(displayed.get('1')?.state, 'on');
  assert.equal(displayed.get('1')?.vpnAction, 'stop');
  assert.equal(displayed.get('1')?.problem, '');
});

test('补刷新期间再次变化时仍保留来源身份，单次发布失败后可重试', async t => {
  const { widgets, connection, snapshots, provider, displayed, send } = formFixture(t);
  const update = provider.updateForm.bind(provider);
  let samples = 0;
  snapshots.widgetSnapshot = async () => {
    if (++samples <= 2) { widgets.syncDesktopWidgets(context); }
    else { connection.busy = false; }
    return { state: 'on', vpnAction: 'stop' };
  };
  provider.updateForm = async (id, binding) => {
    if (id === '1' && samples === 3 && JSON.parse(binding.data).vpnAction === 'stop') {
      throw new Error('source IPC failed');
    }
    return update(id, binding);
  };
  connection.busy = true;
  send('1', 'refresh');
  await tick();
  assert.equal(samples, 3);
  assert.equal(displayed.get('1')?.vpnAction, 'refresh');
  assert.equal(displayed.get('2')?.vpnAction, 'stop');
});

test('删除卡片上的迟到命令不改变其他卡片的报错或控制按钮', async t => {
  const { send, writes, commands } = formFixture(t);
  send('404', 'start');
  await tick();
  assert.deepEqual(commands, []);
  assert.ok(writes.every(write => !write.problem && write.vpnAction === 'stop'));
});

test('卡片进程的旧刷新不能覆盖 UI 进程稍后发布的停止状态', async t => {
  const { loadWidgets, snapshots, widgets, writes, forms } = formFixture(t);
  forms.splice(1);
  const { state, widgetSnapshot } = dataFixture();
  snapshots.widgetSnapshot = widgetSnapshot;
  let release;
  state.profileReadGate = new Promise(resolve => { release = resolve; });
  const formProcess = loadWidgets();
  const pending = formProcess.refreshDesktopForm(context, '1', 'QuickWidget');
  await tick();
  state.status = undefined;
  state.receipt = true;
  state.profileReadGate = undefined;
  widgets.syncDesktopWidgets(context);
  await tick();
  assert.equal(writes.findLast(write => write.id === '1')?.state, 'off');
  release();
  await pending;
  assert.equal(writes.findLast(write => write.id === '1')?.state, 'off');
});

test('同一 VPN 宿主普通断开后，迟到的旧版本应答不能改写快捷卡', async t => {
  const { loadWidgets, snapshots, send, connection, writes, forms } = formFixture(t);
  forms.splice(1);
  const { state, widgetSnapshot } = dataFixture();
  snapshots.widgetSnapshot = widgetSnapshot;
  let release;
  state.statusGate = new Promise(resolve => { release = resolve; });
  const pending = loadWidgets().refreshDesktopForm(context, '1', 'QuickWidget');
  await tick();
  assert.deepEqual(state.revisionsRead, [1]);
  state.statusGate = undefined;
  connection.disconnect = async () => {
    state.status = { ...running, revision: 2, intent: 'stopped', forward: 'stopped',
      tunAttached: false, vpnCreated: false, listenersOpen: false };
  };
  send('1', 'stop');
  await tick();
  assert.equal(writes.at(-1)?.state, 'off');
  assert.ok(state.revisionsRead.includes(2));
  release();
  await pending;
  assert.equal(writes.at(-1)?.state, 'off');
});

test('主进程开始刷新后才采样的卡片，迟到的应答也不能回退已发布的版本', async t => {
  const { widgets, loadWidgets, forms, snapshots, displayed } = formFixture(t);
  forms.splice(1);
  const { state, widgetSnapshot } = dataFixture();
  snapshots.widgetSnapshot = widgetSnapshot;
  let releaseList, releaseStatus;
  state.profileReadGate = new Promise(resolve => { releaseList = resolve; });
  widgets.syncDesktopWidgets(context);
  await tick();
  state.profileReadGate = undefined;
  state.statusGate = new Promise(resolve => { releaseStatus = resolve; });
  const pending = loadWidgets().refreshDesktopForm(context, '1', 'QuickWidget');
  await tick();
  assert.deepEqual(state.revisionsRead, [1]);
  state.statusGate = undefined;
  state.status = { ...running, revision: 2, intent: 'stopped', forward: 'stopped',
    tunAttached: false, vpnCreated: false, listenersOpen: false };
  releaseList();
  await tick();
  assert.equal(displayed.get('1')?.state, 'off');
  releaseStatus();
  await pending;
  assert.equal(displayed.get('1')?.state, 'off');
});

test('已缓存停止状态后新宿主启动，控制器失联的 UI 刷新不能再次发布已停止', async t => {
  const { widgets, forms, snapshots, connection, writes } = formFixture(t);
  forms.splice(1);
  const { state, widgetSnapshot } = dataFixture();
  snapshots.widgetSnapshot = widgetSnapshot;
  connection.hostState = 'stopped';
  state.status = undefined;
  widgets.syncDesktopWidgets(context);
  await tick();
  const last = writes.findLast(write => write.id === '1');
  assert.deepEqual([last?.state, last?.vpnAction], ['unknown', 'refresh']);
  assert.equal(state.processQueries, 1);
});

test('宿主被回收后 UI 可凭系统进程证据确认停止，卡片进程只认停止回执', async t => {
  const { widgets, forms, loadWidgets, snapshots, displayed } = formFixture(t);
  forms.splice(1);
  const { state, widgetSnapshot } = dataFixture();
  state.status = undefined;
  state.hostPresent = false;
  snapshots.widgetSnapshot = widgetSnapshot;
  const form = loadWidgets();
  await form.refreshDesktopForm(context, '1', 'QuickWidget');
  assert.equal(displayed.get('1').state, 'unknown');
  assert.equal(state.processQueries, 0);
  widgets.syncDesktopWidgets(context);
  await tick();
  assert.equal(displayed.get('1').state, 'off');
  assert.equal(state.processQueries, 1);
  state.receipt = true;
  await form.refreshDesktopForm(context, '1', 'QuickWidget');
  assert.equal(displayed.get('1').state, 'off');
  assert.equal(state.processQueries, 1);
});

test('流量卡正在刷新时，快捷卡的断开动作仍会执行一次', async t => {
  const { send, commands, snapshots } = formFixture(t);
  let release;
  const gate = new Promise(resolve => { release = resolve; });
  let sampling = false;
  snapshots.widgetSnapshot = async () => {
    sampling = true;
    await gate;
    return { state: 'on', vpnAction: 'stop' };
  };
  send('3', 'refresh');
  await tick();
  assert.equal(sampling, true);
  send('1', 'stop');
  release();
  await tick();
  assert.deepEqual(commands, ['stop']);
});

test('各卡片的系统选择器名称、说明与操作文案在两种语言下都有资源', () => {
  const forms = JSON.parse(readFileSync(new URL('resources/base/profile/desktop_widgets.json', main))).forms;
  const keys = new Set(forms.flatMap(form => [form.displayName, form.description]).map(ref => {
    assert.match(ref, /^\$string:/);
    return ref.slice('$string:'.length);
  }));
  const pages = new URL('ets/pages/widgets/', main);
  for (const file of readdirSync(pages).filter(file => file.endsWith('.ets'))) {
    const source = readFileSync(new URL(file, pages), 'utf8');
    for (const [, name] of source.matchAll(/\$r\('app\.string\.(\w+)'/g)) keys.add(name);
  }
  for (const locale of ['base', 'zh_CN']) {
    const dir = new URL(`resources/${locale}/element/`, main);
    const strings = new Map();
    for (const file of readdirSync(dir).filter(file => file.endsWith('.json'))) {
      const entries = JSON.parse(readFileSync(new URL(file, dir))).string ?? [];
      for (const { name, value } of entries) strings.set(name, value);
    }
    for (const key of keys) assert.ok(strings.get(key)?.trim(), `${locale}: ${key}`);
  }
});
