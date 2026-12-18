// 仅在宿主执行真实数据层源码；系统接口替身用于故障注入，不进入 HAP。
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import { readFileSync, existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createRequire } from 'node:module';
import { createHash } from 'node:crypto';
import { EventEmitter, once } from 'node:events';
import vm from 'node:vm';

const require = createRequire(import.meta.url);
const compiler = process.argv[2] ?? process.env.ARKCLASH_TYPESCRIPT ??
  '/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript/lib/typescript.js';
assert.ok(existsSync(compiler), '请将 TypeScript 编译器路径作为第一个参数传入');
const ts = require(compiler);
const ets = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../entry/src/main/ets');
const homeSource = path.join(ets, 'features/home');
const sandbox = await fs.mkdtemp(path.join(tmpdir(), 'arkclash-dashboard-host-'));
const clock = { now: 100000 };
const timers = new Map();
const sockets = [];
const requests = [];
const handles = new Map();
let timerId = 0;
let legacyPreferences = {};
let failRename = false;
let updatePreference = true;
let updateDistribution = 'none';
let updateDeviceTypes = ['phone', 'tablet', '2in1'];
let galleryUpdates = 0;
let saveTarget = '';
const transfers = new Map();
const transferEvents = new EventEmitter();
const packageBytes = Buffer.from('synthetic HAP');
const appGallery = {
  UpdateAvailableCode: { LATER_VERSION_EXIST: 1 }, ShowUpdateResultCode: { SHOW_DIALOG_SUCCESS: 0 },
  checkAppUpdate: async () => ({ updateAvailable: 1 }),
  showUpdateDialog: async () => { galleryUpdates++; return 0; }
};
const transfer = { agent: {
  Action: { DOWNLOAD: 1 }, Mode: { FOREGROUND: 1 },
  create: async (_context, options) => {
    const events = new Map();
    const task = { tid: String(transfers.size + 1), options,
      on: (event, callback) => events.set(event, callback),
      start: async () => { transferEvents.emit('started', task); },
      emit: (event, value) => events.get(event)?.(value)
    };
    transfers.set(task.tid, task);
    return task;
  },
  remove: async (id) => { transfers.delete(id); }
} };
class FixtureDate extends Date { static now() { return clock.now; } }
class FixtureSocket {
  constructor(route, receive) { this.route = route; this.receive = receive; this.active = false; sockets.push(this); }
  start() { this.active = true; }
  stop() { this.active = false; }
  emit(payload) { this.receive(JSON.stringify(payload)); }
}
const io = {
  OpenMode: { CREATE: 1, WRITE_ONLY: 2, TRUNC: 4, READ_ONLY: 8, READ_WRITE: 16 },
  access: async (file) => { try { await fs.access(file); return true; } catch (error) {
    if (error.code === 'ENOENT') { return false; } throw error;
  } },
  readText: (file) => fs.readFile(file, 'utf8'),
  open: async (file, mode) => {
    const handle = await fs.open(file, mode === io.OpenMode.READ_ONLY ? 'r' : 'w');
    handles.set(handle.fd, handle);
    handle.lock = async () => {};
    return handle;
  },
  stat: (file) => fs.stat(file),
  copyFile: async (source, target) => { await handles.get(target).writeFile(await handles.get(source).readFile()); },
  write: (fd, text) => handles.get(fd).write(text),
  close: async (handle) => { handles.delete(handle.fd); await handle.close(); },
  rename: async (from, to) => { if (failRename) { throw new Error('injected rename failure'); } await fs.rename(from, to); },
  unlink: (file) => fs.unlink(file)
};
const http = {
  RequestMethod: { GET: 'GET', HEAD: 'HEAD', POST: 'POST' }, HttpDataType: { STRING: 0 },
  createHttp: () => {
    const request = {
      destroyed: false, settled: false,
      streaming: false, listeners: new Map(),
      on(name, callback) { this.listeners.set(name, callback); },
      off(name) { this.listeners.delete(name); },
      emit(name, value) { this.listeners.get(name)?.(value); },
      requestInStream(url, options) { this.streaming = true; return this.request(url, options); },
      request(url, options) {
        this.url = url; this.options = options;
        return new Promise((resolve, reject) => { this.resolve = resolve; this.reject = reject; });
      },
      destroy() { this.destroyed = true; }
    };
    requests.push(request); return request;
  }
};
const probeToken = 'probe-unit-fixture';
const runtimeFixture = { CONTROLLER_ADDRESS: '127.0.0.1:19090', readRuntime: async () => ({ secret: probeToken }) };
const modules = new Map();
const context = vm.createContext({
  console, Date: FixtureDate, Set, Map, JSON, Math, Number, String, Array, Object, Error, Uint8Array, ArrayBuffer,
  RegExp, encodeURIComponent, decodeURIComponent,
  Curve: { EaseOut: 'EaseOut', Linear: 'Linear' },
  PlayMode: { Alternate: 'Alternate', Normal: 'Normal' },
  $r: (key) => key,
  setInterval: (callback) => { timers.set(++timerId, callback); return timerId; },
  clearInterval: (id) => timers.delete(id),
  setTimeout: (callback) => { timers.set(++timerId, callback); return timerId; },
  clearTimeout: (id) => timers.delete(id)
});
let uiFlushes = 0;
const arkUiFixture = {
  curves: {
    cubicBezierCurve: (x1, y1, x2, y2) => ({ kind: 'bezier', x1, y1, x2, y2 }),
    springCurve: (v, m, s, d) => ({ kind: 'springCurve', v, m, s, d }),
    springMotion: (r, d) => ({ kind: 'springMotion', r, d })
  },
  UIUtils: { flushUIUpdates: () => { uiFlushes++; } }
};
function load(file) {
  const absolute = path.resolve(file);
  if (modules.has(absolute)) { return modules.get(absolute).exports; }
  const record = { exports: {} }; modules.set(absolute, record);
  const source = readFileSync(absolute, 'utf8').replace(/^\s*@ObservedV2\s*$/gm, '').replace(/@Trace\s+/g, '');
  const compiled = ts.transpileModule(source, {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }, fileName: absolute + '.ts'
  }).outputText;
  const scopedRequire = (name) => {
    if (name === '@kit.AbilityKit') { return { bundleManager: {
      BundleFlag: { GET_BUNDLE_INFO_WITH_APPLICATION: 1, GET_BUNDLE_INFO_WITH_HAP_MODULE: 2 },
      getBundleInfoForSelf: async () => ({
        versionName: '0.5.1',
        appInfo: { appDistributionType: updateDistribution },
        hapModulesInfo: [{ name: 'entry', deviceTypes: updateDeviceTypes }]
      })
    } }; }
    if (name === '@kit.AppGalleryKit') { return { updateManager: appGallery }; }
    if (name === '@kit.BasicServicesKit') { return { request: transfer }; }
    if (name === '@kit.CoreFileKit') { return { fileIo: io,
      hash: { hash: async (file) => createHash('sha256').update(await fs.readFile(file)).digest('hex') },
      picker: { DocumentSaveOptions: class {}, DocumentViewPicker: class {
        async save() { return saveTarget === '' ? [] : [saveTarget]; }
      } }
    }; }
    if (name === '@kit.ArkData') { return { preferences: {
      getPreferences: async (_context, options) => options.name === 'app-update' ? {
        get: async () => updatePreference, put: async (_key, value) => { updatePreference = value; }, flush: async () => {}
      } : { getAll: async () => structuredClone(legacyPreferences) }
    } }; }
    if (name === '@kit.NetworkKit') { return { http }; }
    if (name === '@kit.ArkTS') { return {
      url: { URL: { parseURL: (address, base) => new URL(address, base) } },
      util: { TextDecoder: { create: () => {
        const decoder = new TextDecoder();
        return { decodeToString: (bytes, options) => decoder.decode(bytes, options) };
      } } }
    }; }
    if (name === '@kit.ArkUI') { return arkUiFixture; }
    if (name === '@kit.PerformanceAnalysisKit') { return { hilog: { info: () => {}, warn: () => {}, error: () => {} }, hidebug: {
      getAppNativeMemInfoAsync: async () => ({ pss: 11n, rss: 17n })
    } }; }
    if (name.endsWith('/Runtime')) { return runtimeFixture; }
    if (name.endsWith('/Controller') || name === './Controller') { throw new Error('探测不得查询代理端口'); }
    if (name.endsWith('/ControllerSocket') || name === './ControllerSocket') { return { ControllerSocket: FixtureSocket }; }
    return load(path.resolve(path.dirname(absolute), name + '.ets'));
  };
  new vm.Script(`(function(require,module,exports){${compiled}\n})`, { filename: absolute })
    .runInContext(context)(scopedRequire, record, record.exports);
  return record.exports;
}
const plain = (subject) => JSON.parse(JSON.stringify(subject));
const flush = () => new Promise((resolve) => setImmediate(resolve));
async function startUpdateDownload(updates, context, name) {
  const started = once(transferEvents, 'started');
  const finished = updates.download(context, name);
  const startArgs = await Promise.race([started, finished]);
  assert.ok(startArgs, '预期文件下载已开始');
  const [task] = startArgs;
  return { task, finished };
}
function respond(request, payload, code = 200) {
  assert.ok(request && !request.settled, '预期存在一个待返回的请求');
  request.settled = true;
  if (request.streaming) {
    request.emit('headersReceive', { 'status-line': `HTTP/1.1 ${code} Result` });
    if (!request.destroyed) {
      request.emit('dataReceive', new TextEncoder().encode(typeof payload === 'string' ? payload : JSON.stringify(payload)).buffer);
      request.emit('dataEnd');
    }
    request.resolve(code);
  } else {
    request.resolve({ responseCode: code, result: JSON.stringify(payload) });
  }
}
function respondProbe(request, payload = {}, status = 200, revision = 7, bootId = 'host-boot') {
  const command = JSON.parse(request.options.extraData);
  respond(request, { status,
    body: command.bodyMode === 'none' ? '' : typeof payload === 'string' ? payload : JSON.stringify(payload),
    url: command.url, location: '', delay: 37, bootId, revision });
}
function assertCoreRequest(request, target, method, timeout = 5000) {
  const address = new URL(request.url);
  assert.equal(address.origin, 'http://127.0.0.1:19090');
  assert.equal(address.pathname, '/arkclash/probe');
  assert.equal(address.search, '');
  const command = JSON.parse(request.options.extraData);
  assert.equal(command.url, target);
  assert.equal(command.method, method);
  assert.equal(command.timeout, timeout);
  assert.equal(request.options.method, 'POST');
  assert.equal(request.options.usingProxy, false);
  assert.equal(request.options.header.Authorization, `Bearer ${probeToken}`);
  assert.equal(request.options.maxRedirects, 0);
  assert.equal(request.url.includes(probeToken), false);
}
async function makeContext(name) { const filesDir = path.join(sandbox, name); await fs.mkdir(filesDir); return { filesDir }; }

try {
  const { isNewerRelease, AppUpdateState } = load(path.join(ets, 'client/AppUpdate.ets'));
  assert.equal(isNewerRelease('0.9.9', 'v0.10.0'), true);
  assert.equal(isNewerRelease('0.10.0', 'v0.9.9'), false);
  assert.equal(isNewerRelease('0.5.1', 'v0.5.1'), false);
  assert.throws(() => isNewerRelease('0.5.1', 'latest'), /app_update_version/);
  const updateContext = { cacheDir: sandbox };
  const updates = new AppUpdateState();
  await updates.setForeground(updateContext, true);
  assert.equal(timers.size, 1);
  await updates.setForeground(updateContext, false);
  assert.equal(timers.size, 0);
  await updates.setForeground(updateContext, true);
  await updates.setAutomatic(updateContext, false);
  assert.equal(timers.size, 0);
  assert.equal(updatePreference, false);
  await updates.setAutomatic(updateContext, true);
  timers.values().next().value();
  await flush();
  const packageName = 'ArkClash-0.6.0-unsigned.hap';
  const digest = createHash('sha256').update(packageBytes).digest('hex');
  respond(requests.at(-1), { tag_name: 'v0.6.0', assets: [
    { name: packageName, digest: `sha256:${digest}`, size: packageBytes.length },
    { name: 'ArkClash-0.6.0-debug-signed.hap', digest: 'invalid', size: 1 },
    { name: '../other.hap', digest: `sha256:${digest}`, size: 1 }
  ] });
  await flush();
  assert.equal(updates.release.available, 'v0.6.0');
  assert.equal(updates.release.assets.length, 1);
  const asset = updates.release.assets[0];
  assert.equal(asset.url, `https://github.com/VOD-Studio/ArkClash/releases/download/v0.6.0/${packageName}`);
  const canceledDownload = await startUpdateDownload(updates, updateContext, asset.name);
  await updates.cancel();
  await canceledDownload.finished;
  assert.equal(updates.phase, 'idle');
  assert.equal(transfers.size, 0);
  const corruptDownload = await startUpdateDownload(updates, updateContext, asset.name);
  await fs.writeFile(corruptDownload.task.options.saveas, Buffer.alloc(packageBytes.length));
  corruptDownload.task.emit('completed');
  await assert.rejects(corruptDownload.finished, /app_update_checksum/);
  assert.equal(await io.access(corruptDownload.task.options.saveas), false);
  const validDownload = await startUpdateDownload(updates, updateContext, asset.name);
  await fs.writeFile(validDownload.task.options.saveas, packageBytes);
  validDownload.task.emit('completed');
  await validDownload.finished;
  assert.equal(updates.phase, 'ready');
  assert.equal(await updates.save(updateContext), false);
  assert.equal(updates.phase, 'ready');
  saveTarget = path.join(sandbox, packageName);
  assert.equal(await updates.save(updateContext), true);
  assert.deepEqual(await fs.readFile(saveTarget), packageBytes);
  assert.equal(await io.access(validDownload.task.options.saveas), false);
  updateDistribution = 'app_gallery';
  await updates.check(updateContext);
  assert.equal(updates.release.galleryUpdate, true);
  await updates.install(updateContext);
  assert.equal(galleryUpdates, 1);
  updateDistribution = 'none';
  // 平板/PC 专用包优先选择对应的 tablet-pc 发布资产，不回落到含 phone 声明的通用包。
  updateDeviceTypes = ['tablet', '2in1'];
  const tabletCheck = updates.check(updateContext);
  await flush();
  respond(requests.at(-1), { tag_name: 'v0.6.5', assets: [
    { name: 'ArkClash-0.6.5-unsigned.hap', digest: `sha256:${digest}`, size: packageBytes.length },
    { name: 'ArkClash-0.6.5-tablet-pc-unsigned.hap', digest: `sha256:${digest}`, size: packageBytes.length },
    { name: 'ArkClash-0.6.5-tablet-pc-debug-signed.hap', digest: `sha256:${digest}`, size: packageBytes.length }
  ] });
  await tabletCheck;
  assert.deepEqual(plain(updates.release.assets.map((item) => item.name)), [
    'ArkClash-0.6.5-tablet-pc-unsigned.hap',
    'ArkClash-0.6.5-tablet-pc-debug-signed.hap'
  ]);
  // 0.7.3 起跨平台命名（ohos-arm64-unsigned / ohos-tablet-2in1-arm64-unsigned）在两类安装包上均正确匹配。
  const modernTabletCheck = updates.check(updateContext);
  await flush();
  respond(requests.at(-1), { tag_name: 'v0.7.3', assets: [
    { name: 'ArkClash-0.7.3-ohos-arm64-unsigned.hap', digest: `sha256:${digest}`, size: packageBytes.length },
    { name: 'ArkClash-0.7.3-ohos-tablet-2in1-arm64-unsigned.hap', digest: `sha256:${digest}`, size: packageBytes.length }
  ] });
  await modernTabletCheck;
  assert.deepEqual(plain(updates.release.assets.map((item) => item.name)), [
    'ArkClash-0.7.3-ohos-tablet-2in1-arm64-unsigned.hap'
  ]);
  updateDeviceTypes = ['phone', 'tablet', '2in1'];
  const modernPhoneCheck = updates.check(updateContext);
  await flush();
  respond(requests.at(-1), { tag_name: 'v0.7.3', assets: [
    { name: 'ArkClash-0.7.3-ohos-arm64-unsigned.hap', digest: `sha256:${digest}`, size: packageBytes.length },
    { name: 'ArkClash-0.7.3-ohos-tablet-2in1-arm64-unsigned.hap', digest: `sha256:${digest}`, size: packageBytes.length }
  ] });
  await modernPhoneCheck;
  assert.deepEqual(plain(updates.release.assets.map((item) => item.name)), [
    'ArkClash-0.7.3-ohos-arm64-unsigned.hap'
  ]);
  requests.length = 0;
  timers.clear();
  const runControls = load(path.join(homeSource, 'HomeRunControls.ets'));
  assert.equal(runControls.homeShouldStopRuntime('started', 'preparing', false, false, false, 'running'), true);
  for (const resources of [[true, false, false], [false, true, false], [false, false, true]]) {
    for (const forward of ['failed', 'stopped']) {
      assert.equal(runControls.homeHasPendingCleanup(forward, ...resources, 'running'), true);
      assert.equal(runControls.homeShouldStopRuntime('stopped', forward, ...resources, 'running'), true);
      assert.equal(runControls.homeRunActionLabel('stopped', forward, ...resources, 'running'),
        'app.string.dash_stop_retry');
    }
  }
  for (const host of ['running', 'stopped']) {
    assert.equal(runControls.homeShouldStopRuntime('stopped', 'stopped', false, false, false, host), false);
    assert.equal(runControls.homeRuntimeAppearsStarted('stopped', 'stopped', false, false, false, host), false);
    assert.equal(runControls.homeRunActionLabel('stopped', 'stopped', false, false, false, host),
      'app.string.action_connect');
  }
  assert.equal(runControls.homeRuntimeAppearsStarted('started', 'preparing', false, false, false, 'running'), true);
  assert.equal(runControls.homeHasPendingCleanup('running', true, true, true, 'running'), false);
  assert.equal(runControls.homeForwardInterrupted('interrupted', 'running'), true);
  assert.equal(runControls.homeForwardInterrupted('failed', 'running'), false);
  assert.equal(runControls.homeHasPendingCleanup('interrupted', true, true, true, 'running'), false);
  assert.equal(runControls.homeShouldStopRuntime('started', 'interrupted', true, true, true, 'running'), true);
  assert.equal(runControls.homeRunActionLabel('started', 'interrupted', true, true, true, 'running'),
    'app.string.action_disconnect');
  assert.equal(runControls.homeRunActionLabel('started', 'running', true, true, true, 'running'),
    'app.string.action_disconnect');
  assert.equal(runControls.homeShouldStopRuntime('stopped', 'failed', false, false, false, 'unknown'), true);
  assert.equal(runControls.homeRunActionLabel('stopped', 'stopped', false, false, false, 'unknown'),
    'app.string.dash_runtime_stop_confirm');
  assert.equal(runControls.homeShouldStopRuntime('started', 'stopped', false, false, false, 'running'), false);
  assert.equal(runControls.homeRunActionLabel('started', 'stopped', false, false, false, 'running'),
    'app.string.action_connect');
  assert.equal(runControls.homeRunActionLabel('stopped', 'failed', false, false, false, 'running'),
    'app.string.dash_stop_retry');
  const fallback = 'app.string.dash_vpn_connect_failed';
  assert.equal(runControls.homeRunFailureMessage('vpn_no_profile', false, fallback), 'app.string.dash_vpn_no_profile');
  assert.equal(runControls.homeRunFailureMessage('vpn_authorization_denied', false, fallback),
    'app.string.dash_vpn_authorization_denied');
  assert.equal(runControls.homeRunFailureMessage('vpn_already_exists', false, fallback),
    'app.string.dash_vpn_already_exists');
  assert.equal(runControls.homeRunFailureMessage('vpn_already_exists', true, fallback),
    'app.string.dash_cleanup_required');
  assert.equal(runControls.homeRunFailureMessage('vpn_create_failed', false, fallback),
    'app.string.dash_vpn_create_failed');
  assert.equal(runControls.homeRunFailureMessage('vpn_attach_failed', false, fallback),
    'app.string.dash_vpn_attach_failed');
  assert.equal(runControls.homeRunFailureMessage('vpn_create_failed;vpn_destroy_failed', false, fallback),
    'app.string.dash_cleanup_required');
  assert.equal(runControls.homeRunFailureMessage('conflict', true, fallback), 'app.string.dash_cleanup_required');
  assert.equal(runControls.homeRunFailureMessage('', false, fallback, true), 'app.string.dash_vpn_interrupted');
  assert.equal(runControls.homeRunFailureMessage('unexpected error', false, fallback, true),
    'app.string.dash_vpn_interrupted');
  assert.equal(runControls.homeRunFailureMessage('conflict', true, fallback, true), 'app.string.dash_cleanup_required');
  assert.equal(runControls.homeRunFailureMessage('unexpected error', false, fallback), fallback);
  const layout = load(path.join(homeSource, 'DashboardLayout.ets'));
  const services = load(path.join(homeSource, 'Services.ets'));
  const { DashboardSettings } = load(path.join(homeSource, 'DashboardSettings.ets'));
  const freshContext = await makeContext('fresh');
  const fresh = new DashboardSettings(); await fresh.load(freshContext);
  assert.equal(fresh.ready, true);
  assert.deepEqual(plain(fresh.cards),
    ['mode', 'services', 'exit', 'lan', 'groups', 'profile', 'vpn', 'connections', 'memory']);
  assert.equal(layout.dashboardCardHalf('exit'), false);
  assert.equal(layout.dashboardCardHalf('lan'), false);
  assert.equal(layout.dashboardCardHalf('profile'), true);
  assert.equal(layout.dashboardCardHalf('vpn'), true);
  assert.equal(fresh.services.length, 13);
  assert.equal(fresh.services.filter((slot) => slot.visible).length, 13);
  assert.deepEqual(plain(fresh.services.slice(0, 2).map((slot) => slot.id)), ['google', 'github']);
  assert.equal(layout.DASHBOARD_CARDS.includes('lanp'), false);
  assert.deepEqual(plain(layout.dashboardCards(['lanp'])), ['lan']);
  assert.deepEqual(plain(layout.dashboardCards(['lan', 'lanp'])), ['lan']);
  // 旧的速率卡丢弃、状态卡改为出口卡，出站模式卡保留。
  await fresh.commit({ cards: ['speed', 'status', 'mode', 'groups'] }, fresh.revision);
  assert.deepEqual(plain(fresh.cards), ['exit', 'mode', 'groups']);
  assert.deepEqual(plain(layout.movedDashboardCards(fresh.cards, 0, 1)), ['mode', 'exit', 'groups']);
  // 拖动排序的落位推算：半宽卡并排取较高行高，被整行卡隔开时各占一行。
  const heights = new Map([['profile', 100], ['vpn', 80], ['groups', 200]]);
  const slots = layout.dashboardSlots(['profile', 'vpn', 'groups'], heights, 312, 12);
  assert.deepEqual(plain(slots.get('vpn')), { x: 162, y: 0, width: 150, height: 100 });
  assert.deepEqual(plain(slots.get('groups')), { x: 0, y: 112, width: 312, height: 200 });
  assert.equal(layout.dashboardSlots(['profile', 'groups', 'vpn'], heights, 312, 12).get('vpn').y, 324);
  function measuredGrid(cards, sizes, width, wide = false) {
    const grid = new layout.DashboardGridMetrics();
    grid.width = width;
    grid.columns = layout.dashboardColumns(wide, width);
    grid.heights = sizes;
    grid.slots = layout.dashboardSlots(cards, sizes, width, 12, grid.columns);
    return grid;
  }
  function dropped(cards, id, x, y, sizes) {
    const from = cards.indexOf(id);
    const targets = layout.dashboardDropTargets(cards, id, measuredGrid(cards, sizes, 312));
    return plain(layout.movedDashboardCards(cards, from, layout.dashboardDropIndex(targets, from, x, y, 6)));
  }
  const drop = (x, y) => dropped(['profile', 'vpn', 'groups'], 'groups', x, y, heights);
  assert.deepEqual(drop(156, 212), ['profile', 'vpn', 'groups']);
  assert.deepEqual(drop(156, 90), ['groups', 'profile', 'vpn']);
  assert.deepEqual(dropped(['profile', 'vpn'], 'profile', 237, 50, heights), ['vpn', 'profile']);
  // 整行卡越过落单的半宽卡：自身落位不变，按手偏移的方向换位。
  const lone = new Map([['profile', 100], ['services', 120], ['vpn', 100]]);
  const across = (y) => dropped(['profile', 'services', 'vpn'], 'services', 156, y, lone);
  assert.deepEqual(across(180), ['profile', 'services', 'vpn']);
  assert.deepEqual(across(215), ['profile', 'vpn', 'services']);

  // 600vp 窗口扣掉两边各 24vp，四列能并排两张整卡。固定窄条和左栏挤窄右栏时沿用手机宽度。
  const allCards = plain(layout.DEFAULT_DASHBOARD_CARDS);
  const cardSizes = new Map([['mode', 56], ['services', 120], ['exit', 138], ['lan', 175], ['groups', 220],
    ['profile', 138], ['vpn', 136], ['connections', 188], ['memory', 108]]);
  const wideSlots = measuredGrid(allCards, cardSizes, 552, true).slots;
  assert.deepEqual(plain(wideSlots.get('mode')), { x: 0, y: 0, width: 552, height: 56 });
  assert.deepEqual(plain(wideSlots.get('services')), { x: 0, y: 68, width: 270, height: 138 });
  assert.deepEqual(plain(wideSlots.get('exit')), { x: 282, y: 68, width: 270, height: 138 });
  assert.deepEqual(plain(wideSlots.get('groups')), { x: 282, y: 218, width: 270, height: 325 });
  assert.deepEqual(plain(wideSlots.get('vpn')), { x: 141, y: 405, width: 129, height: 138 });
  assert.equal(wideSlots.get('memory').y, 555);
  const narrowSlots = measuredGrid(allCards, cardSizes, 324, true).slots;
  assert.equal(narrowSlots.get('exit').width, 324);
  assert.equal(narrowSlots.get('exit').y, 200);
  assert.equal(measuredGrid(allCards, cardSizes, 560).slots.get('exit').width, 560);
  // 代理组可拖到第一列；不够放两列的位置顺延换行，后面的模式始终单占整行。
  const shifted = measuredGrid(['groups', 'lan', 'profile', 'vpn', 'mode'], cardSizes, 552, true).slots;
  assert.equal(shifted.get('profile').x, 282);
  assert.equal(shifted.get('vpn').x, 423);
  assert.equal(shifted.get('mode').y, 337);
  const middle = measuredGrid(['profile', 'groups', 'lan', 'mode'], cardSizes, 552, true).slots;
  assert.equal(middle.get('lan').y, 232);
  assert.equal(middle.get('mode').y, 419);
  assert.equal(measuredGrid(['groups', 'mode'], cardSizes, 552, true).slots.get('mode').y, 232);
  // 从整页滚动切到独立右栏，保留视野内卡片相对标题的偏移，首屏仍可见时从右栏顶部开始。
  const heroAnchor = new layout.DashboardScrollAnchor(112, 280, narrowSlots);
  assert.equal(heroAnchor.resolve(12, wideSlots), 0);
  assert.equal(heroAnchor.resolve(280, narrowSlots), 112);
  const exitAnchor = new layout.DashboardScrollAnchor(280 + 200 + 18, 280, narrowSlots);
  assert.equal(exitAnchor.resolve(12, wideSlots), 12 + 68 + 18);
  assert.equal(exitAnchor.resolve(280, narrowSlots), 280 + 200 + 18);
  assert.equal(new layout.DashboardScrollAnchor(12 + 405 + 8, 12, wideSlots).resolve(280, narrowSlots),
    280 + narrowSlots.get('profile').y + 8);

  // DashboardDrag 动画事务验证：同步置顶、控件独立短促显隐、定长落定与增量摆动。
  const { DashboardDrag } = load(path.join(homeSource, 'DashboardDrag.ets'));
  const dragEvents = [];
  const dragHeights = new Map([['groups', 200], ['vpn', 120], ['traffic', 130]]);
  const dragUi = {
    animateTo: (param, cb) => {
      const entry = { param, flushesBefore: uiFlushes };
      dragEvents.push(entry);
      cb();
      entry.flushesAfter = uiFlushes;
    }
  };
  let committed = [];
  const dragScroller = { currentOffset: () => ({ yOffset: 0 }), isAtEnd: () => false, scrollBy: () => {} };
  const drag = new DashboardDrag();
  drag.attach(dragUi, (order) => { committed = order.slice(); });
  const pickUp = (id, cards, x, y) => drag.pickUp(id, cards, x, y,
    measuredGrid(cards, dragHeights, 360), dragScroller, { top: 80, bottom: 720 }, true);
  // 进入编辑态：平滑从 0° 起摆（非 duration:0 硬跳），完成后衔接无限往返摆动。
  drag.jiggle(['groups', 'vpn', 'traffic'], true, true);
  assert.equal(dragEvents.length, 3);
  for (const ev of dragEvents) {
    assert.ok(ev.param.duration > 0 && ev.param.iterations === undefined);
  }
  dragEvents[0].param.onFinish();
  assert.equal(dragEvents.at(-1).param.iterations, -1);
  // 再次对同一组卡片调 jiggle，不应打断或重开已有摆动。
  const beforeRepeatJiggle = dragEvents.length;
  drag.jiggle(['groups', 'vpn', 'traffic'], true, true);
  assert.equal(dragEvents.length, beforeRepeatJiggle);
  // 抓起 traffic：raised 必须在进入任何 animateTo 之前同步置 true 并 flush，且控件隐藏与浮起弹簧分离。
  dragEvents.length = 0;
  const flushesPrePick = uiFlushes;
  let raisedBeforeFirstAnim = false;
  const origAnimateTo = dragUi.animateTo;
  dragUi.animateTo = (param, cb) => {
    if (dragEvents.length === 0) { raisedBeforeFirstAnim = drag.motion('traffic').raised && uiFlushes > flushesPrePick; }
    origAnimateTo(param, cb);
  };
  pickUp('traffic', ['groups', 'traffic', 'vpn'], 180, 360);
  dragUi.animateTo = origAnimateTo;
  assert.equal(raisedBeforeFirstAnim, true, 'zIndex 对应的 raised 必须在 animateTo 之前同步 flush');
  assert.equal(drag.activeId, 'traffic');
  assert.equal(drag.motion('traffic').tilt, 0);
  assert.equal(drag.motion('traffic').controlsHidden, true);
  assert.equal(drag.motion('traffic').lifted, true);
  // 3 段动画：0ms 停摆、短促隐藏控件、浮起弹簧；隐藏控件必须短于浮起且有界。
  assert.equal(dragEvents.length, 3);
  assert.equal(dragEvents[0].param.duration, 0);
  assert.ok(dragEvents[1].param.duration > 0 && dragEvents[1].param.duration <= 120);
  assert.equal(dragEvents[2].param.curve.kind, 'springMotion');
  // 向下拖过 vpn 换位，松手走定长弹簧回落，期间保持置顶，落定同帧清零并提交新顺序。
  drag.move(180, 480);
  dragEvents.length = 0;
  drag.drop();
  assert.equal(drag.isSettling(), true);
  assert.equal(drag.motion('traffic').raised, true, '回落动画期间保持置顶');
  assert.equal(drag.motion('traffic').controlsHidden, false);
  const dropAnim = dragEvents.find((ev) => typeof ev.param.onFinish === 'function');
  assert.ok(dropAnim && dropAnim.param.duration > 0 && dropAnim.param.curve.kind === 'springCurve');
  // 回落过程中如果提前 finish（连续拖动打断），旧 onFinish 必须被代次守卫忽略。
  drag.finish();
  assert.equal(drag.activeId, '');
  assert.equal(drag.isSettling(), false);
  assert.equal(drag.motion('traffic').raised, false);
  assert.deepEqual(committed, ['groups', 'vpn', 'traffic']);
  // 增量起摆：只恢复刚落定的 traffic，不打断 groups/vpn。
  dragEvents.length = 0;
  drag.jiggle(['groups', 'vpn', 'traffic'], true, true);
  assert.equal(dragEvents.length, 1);
  // 旧 drop 的 onFinish 晚到时不得误触发第二次提交或清除新状态。
  pickUp('vpn', ['groups', 'vpn', 'traffic'], 90, 360);
  dropAnim.param.onFinish();
  assert.equal(drag.activeId, 'vpn');
  // 退出编辑态：零时长终止全部摆动并失效尚未触发的起摆 onFinish。
  drag.reset();
  const pendingEnter = dragEvents[0].param.onFinish;
  dragEvents.length = 0;
  drag.jiggle([], false, false);
  assert.equal(dragEvents.length, 1);
  assert.equal(dragEvents[0].param.duration, 0);
  pendingEnter();
  assert.equal(dragEvents.length, 1, '退出编辑态后过期起摆回调不得重开无限动画');
  // 卸载清理（detach）：不触发 animateTo/flushUIUpdates，并失效挂起的起摆与落定回调。
  drag.jiggle(['groups', 'vpn'], true, true);
  const detachEnter = dragEvents.at(-1).param.onFinish;
  pickUp('groups', ['groups', 'vpn'], 90, 200);
  drag.drop();
  const detachDrop = dragEvents.findLast((ev) => typeof ev.param.onFinish === 'function').param.onFinish;
  dragEvents.length = 0;
  const flushesBeforeDetach = uiFlushes;
  drag.detach();
  assert.equal(dragEvents.length, 0, 'detach 不得触发 animateTo');
  assert.equal(uiFlushes, flushesBeforeDetach, 'detach 不得调用 flushUIUpdates');
  assert.equal(drag.activeId, '');
  assert.equal(drag.motion('groups').tilt, 0);
  assert.equal(drag.motion('vpn').tilt, 0);
  detachEnter();
  detachDrop();
  drag.jiggle(['groups'], true, true);
  assert.equal(dragEvents.length, 0, 'detach 后过期回调和后续 jiggle 均应被忽略');

  // 四列中的普通卡片允许横向拖动。减弱动态时直接落定，模式卡仍只跟随纵向位移。
  const wideDrag = new DashboardDrag();
  wideDrag.attach(dragUi, (order) => { committed = order.slice(); });
  const trio = ['mode', 'services', 'exit'];
  wideDrag.pickUp('services', trio, 135, 240, measuredGrid(trio, cardSizes, 552, true), dragScroller,
    { top: 80, bottom: 720 }, false);
  wideDrag.move(417, 240);
  assert.equal(wideDrag.motion('services').x, 282);
  assert.equal(wideDrag.motion('exit').x, -282);
  wideDrag.drop();
  assert.deepEqual(plain(committed), ['mode', 'exit', 'services']);
  wideDrag.pickUp('mode', trio, 135, 240, measuredGrid(trio, cardSizes, 552, true), dragScroller,
    { top: 80, bottom: 720 }, false);
  wideDrag.move(417, 260);
  assert.equal(wideDrag.motion('mode').x, 0);
  wideDrag.reset();
  // 把代理组前的内网卡拖走时，边上的小卡换行，同一张卡片应取目标行的高度。
  wideDrag.pickUp('lan', allCards, 135, 320, measuredGrid(allCards, cardSizes, 552, true), dragScroller,
    { top: 80, bottom: 720 }, false);
  wideDrag.move(135, 170);
  assert.equal(wideDrag.preview.get('services').height, 175);
  wideDrag.drop();
  assert.equal(wideDrag.preview, undefined);
  wideDrag.detach();

  // 静态契约：HomePage 的 @Monitor 回调与 aboutToDisappear 不得同步调用 flushUIUpdates 或 drag.jiggle。
  const homePageSource = await fs.readFile(path.join(homeSource, 'HomePage.ets'), 'utf8');
  const extractBody = (src, startIndex) => {
    const open = src.indexOf('{', startIndex);
    assert.ok(open !== -1);
    let depth = 0;
    for (let i = open; i < src.length; i++) {
      if (src[i] === '{') { depth++; }
      else if (src[i] === '}') {
        depth--;
        if (depth === 0) { return src.slice(open, i + 1); }
      }
    }
    throw new Error('unterminated block');
  };
  for (const match of homePageSource.matchAll(/@Monitor\([^)]*\)\s+[A-Za-z0-9_]+\s*\([^)]*\)[^{]*\{/g)) {
    const body = extractBody(homePageSource, match.index);
    assert.equal(/UIUtils\.flushUIUpdates\s*\(/.test(body), false, `@Monitor 禁止同步 flushUIUpdates: ${match[0]}`);
    assert.equal(/\.jiggle\s*\(/.test(body), false, `@Monitor 禁止直接调用 drag.jiggle: ${match[0]}`);
  }
  const disappearMatch = homePageSource.match(/aboutToDisappear\s*\(\s*\)[^{]*\{/);
  assert.ok(disappearMatch);
  assert.equal(/\.jiggle\s*\(/.test(extractBody(homePageSource, disappearMatch.index)), false,
    'aboutToDisappear 应通过 detach 无刷新清理，不调用 drag.jiggle');

  await fresh.commit({ cards: [] }, fresh.revision);
  assert.deepEqual(plain(fresh.cards), []);

  const legacyIds = ['google', 'youtube', 'github', 'telegram', 'x', 'instagram', 'netflix', 'spotify', 'wikipedia',
    'reddit', 'discord', 'tiktok', 'chatgpt', 'claude', 'gemini', 'perplexity', 'deepseek', 'poe', 'huggingface',
    'bilibili', 'baidu', 'netease', 'future-id'];
  const oldSlots = legacyIds.map((id, index) => ({ id, visible: index % 2 === 0, drawer: { custom: index } }));
  legacyPreferences = { serviceLayout: JSON.stringify(oldSlots), drawerOptions: { untouched: true }, hideIp: true };
  const legacyContext = await makeContext('legacy');
  const migrated = new DashboardSettings(); await migrated.load(legacyContext);
  assert.equal(migrated.ready, true);
  assert.deepEqual(plain(migrated.cards), ['mode', ...layout.LEGACY_DASHBOARD_CARDS]);
  assert.deepEqual(plain(migrated.services.slice(0, oldSlots.length).map((slot) => slot.id)), legacyIds);
  assert.equal(migrated.services.find((slot) => slot.id === 'youtube').visible, false);
  assert.equal(migrated.services.find((slot) => slot.id === 'future-id').legacy, true);
  const before = JSON.parse(await fs.readFile(path.join(legacyContext.filesDir, 'dashboard.json'), 'utf8'));
  assert.deepEqual(before.legacyPreferences, legacyPreferences);
  const reversed = migrated.services.slice().reverse();
  await migrated.commit({ services: reversed }, migrated.revision);
  assert.deepEqual(plain(services.encodeServiceSlots(migrated.services)).find((slot) => slot.id === 'future-id').drawer,
    { custom: 22 });
  const reopened = new DashboardSettings(); await reopened.load(legacyContext);
  assert.equal(reopened.services.length, migrated.services.length);
  assert.equal(reopened.hideIp, true);
  await assert.rejects(reopened.commit({ services: reopened.services.map((slot) => ({ ...slot, visible: false })) },
    reopened.revision));
  assert.ok(reopened.services.some((slot) => slot.visible));

  const documentPath = path.join(legacyContext.filesDir, 'dashboard.json');
  const external = JSON.parse(await fs.readFile(documentPath, 'utf8'));
  external.revision++; external.futureField = { keep: true };
  await fs.writeFile(documentPath, JSON.stringify(external));
  await assert.rejects(reopened.commit({ cards: ['exit', 'memory'] }, reopened.revision));
  assert.equal(reopened.failure, 'conflict'); assert.equal(reopened.hasDraft, true);
  await reopened.retryDraft();
  assert.deepEqual(plain(reopened.cards), ['exit', 'memory']);
  assert.deepEqual(JSON.parse(await fs.readFile(documentPath, 'utf8')).futureField, { keep: true });
  const stable = await fs.readFile(documentPath, 'utf8');
  failRename = true;
  await assert.rejects(reopened.commit({ cards: ['exit', 'services'] }, reopened.revision));
  assert.equal(await fs.readFile(documentPath, 'utf8'), stable);
  assert.deepEqual(plain(reopened.cards), ['exit', 'memory']);
  failRename = false; await reopened.retryDraft();
  assert.deepEqual(plain(reopened.cards), ['exit', 'services']);
  const retained = await fs.readFile(documentPath, 'utf8');
  failRename = true;
  const unsaved = reopened.commit({ hideIp: false }, reopened.revision);
  reopened.discardDraft();
  await assert.rejects(unsaved);
  assert.equal(reopened.hasDraft, true);
  assert.equal(reopened.hideIp, true);
  reopened.discardDraft();
  assert.equal(reopened.hasDraft, false);
  assert.equal(reopened.failure, '');
  failRename = false;
  await reopened.retryDraft();
  assert.equal(await fs.readFile(documentPath, 'utf8'), retained);
  legacyPreferences = { serviceLayout: '{broken' };
  const corruptContext = await makeContext('corrupt'); const corrupt = new DashboardSettings();
  await corrupt.load(corruptContext); assert.equal(corrupt.ready, false);
  assert.equal(await io.access(path.join(corruptContext.filesDir, 'dashboard.json')), false);
  assert.equal(legacyPreferences.serviceLayout, '{broken');
  corrupt.discardDraft();
  assert.equal(corrupt.failure, 'read');

  const { Traffic, appendTrafficSample, HISTORY_SIZE } = load(path.join(ets, 'client/Traffic.ets'));
  const traffic = new Traffic(); traffic.start('/unused', 'shell'); traffic.start('/unused', 'card');
  const socket = sockets.at(-1);
  for (let index = 0; index < 35; index++) {
    clock.now += 1000; socket.emit({ up: index, down: index * 2, upTotal: index * 10, downTotal: index * 20 });
    for (const callback of timers.values()) { callback(); }
  }
  assert.equal(traffic.samples.length, HISTORY_SIZE); assert.equal(HISTORY_SIZE, 30);
  traffic.stop('shell'); assert.equal(socket.active, true);
  clock.now += 5000; for (const callback of timers.values()) { callback(); }
  assert.equal(traffic.stale, true);
  socket.emit({ up: 7, down: 11 }); for (const callback of timers.values()) { callback(); }
  assert.ok(traffic.samples.some((sample) => !sample.available));
  const chart = load(path.join(homeSource, 'TrafficChart.ets'));
  assert.ok((chart.dashboardTrafficPath(traffic.samples, true, 290, 56).match(/M/g) ?? []).length >= 2);
  traffic.stop('card'); assert.equal(socket.active, false); assert.equal(timers.size, 0);
  assert.equal(traffic.stale, false, '退订但未断开连接时保留最后速率，避免回前台闪成过期');
  socket.emit({ up: 999, down: 999 }); assert.equal(traffic.up, 7);
  traffic.start('/unused', 'card');
  assert.equal(traffic.stale, false, '回前台重新订阅时保留已有速率');
  const resumedSocket = sockets.at(-1);
  clock.now += 200;
  resumedSocket.emit({ up: 42, down: 84, upTotal: 420, downTotal: 840 });
  assert.equal(traffic.up, 42, '重连后的首条速率推送立即发布，不等待 1 秒定时器');
  assert.equal(traffic.down, 84);
  clock.now += 5000; for (const callback of timers.values()) { callback(); }
  assert.equal(traffic.stale, true, '重连后长时间无推送仍应标记过期');
  traffic.stop('card');
  traffic.reset(); assert.equal(traffic.upTotal, 0); assert.equal(traffic.samples.length, 0); assert.equal(traffic.stale, true);

  const rates = [];
  traffic.start('/unused', 'card');
  const shared = sockets.at(-1);
  traffic.watchSpeed('/unused', (...args) => rates.push(args));
  shared.emit({ up: 13, down: 42 });
  traffic.stop('card');
  shared.emit({ up: 22, down: 31 });
  assert.equal(traffic.samples.length, 1, '后台通知不刷新不可见的图表');
  clock.now += 5000;
  for (const callback of timers.values()) { callback(); }
  assert.deepEqual(rates, [[13, 42, true], [22, 31, true], [0, 0, false]]);
  traffic.unwatchSpeed();
  assert.equal(shared.active, false);

  // 跨整秒边界抖动（如 10.995s -> 12.015s -> 12.990s -> 14.020s）不得被误判为断档或覆写丢点。
  const jitter = new Traffic();
  jitter.start('/unused', 'card');
  const jitterSocket = sockets.at(-1);
  for (const [at, up, down] of [[200995, 100, 200], [202015, 0, 0], [202990, 0, 0], [204020, 300, 400]]) {
    clock.now = at;
    jitterSocket.emit({ up, down });
  }
  assert.equal(jitter.samples.length, 4, '跨整秒抖动应保留全部 4 个连续采样点');
  assert.ok(jitter.samples.every((sample) => sample.available), '正常每秒推送抖动不得插入假断档');
  const jitterGraph = chart.dashboardTrafficGraph(jitter.samples, true, 290, 56);
  assert.equal((jitterGraph.line.match(/M/g) ?? []).length, 1, '连续采样只应绘制一条完整曲线');
  assert.ok(jitterGraph.area.length > 0, '连续曲线应绘制闭合面积填充');
  const firstY = Number(/M[0-9.-]+ ([0-9.-]+)/.exec(jitterGraph.line)?.[1] ?? 56);
  assert.ok(firstY < 56, '0 B/s 基线应保留在底边裁剪线内');
  const orphanGraph = chart.dashboardTrafficGraph([
    { timestamp: 1000, up: 10, down: 10, available: true },
    { timestamp: 2000, up: 0, down: 0, available: false },
    { timestamp: 3000, up: 20, down: 20, available: true }
  ], true, 290, 56);
  assert.equal(orphanGraph.area, '', '孤立单点不应生成零宽面积毛刺');
  jitter.stop('card');

  // 短暂离开首页（如切后台或切页签 8 秒）恢复订阅时无缝续接曲线，不插入中间断档；久离超过 1 分钟重新起画。
  const resumedTraffic = new Traffic();
  resumedTraffic.start('/unused', 'card');
  const resumedFirstSocket = sockets.at(-1);
  for (let index = 0; index < 5; index++) {
    clock.now += 1000;
    resumedFirstSocket.emit({ up: 100 + index * 20, down: 200 + index * 30 });
  }
  resumedTraffic.stop('card');
  clock.now += 8000;
  resumedTraffic.start('/unused', 'card');
  const resumedSecondSocket = sockets.at(-1);
  clock.now += 1000;
  resumedSecondSocket.emit({ up: 220, down: 350 });
  assert.equal(resumedTraffic.samples.length, 6, '短暂离开恢复订阅应无缝接续采样');
  assert.ok(resumedTraffic.samples.every((sample) => sample.available), '短暂离开恢复订阅不得插入空白断档');
  assert.equal((chart.dashboardTrafficGraph(resumedTraffic.samples, false, 290, 56).line.match(/M/g) ?? []).length, 1,
    '短暂离开恢复后曲线保持单段连续');
  resumedTraffic.stop('card');
  clock.now += 70000;
  resumedTraffic.start('/unused', 'card');
  const resumedThirdSocket = sockets.at(-1);
  clock.now += 1000;
  resumedThirdSocket.emit({ up: 50, down: 90 });
  assert.equal(resumedTraffic.samples.length, 1, '离开超过 1 分钟后应清空旧曲线重新起画');
  assert.equal(resumedTraffic.samples[0].available, true);
  resumedTraffic.stop('card');

  const duplicate = appendTrafficSample([{ timestamp: 1000, up: 2, down: 3, available: true }],
    { timestamp: 1900, up: 8, down: 9, available: true });
  assert.equal(duplicate.length, 1); assert.equal(duplicate[0].up, 8);

  const checks = load(path.join(ets, 'client/ServiceCheck.ets'));
  assert.equal(checks.serviceReachability(200), 'reachable');
  assert.equal(checks.serviceReachability(403), 'restricted');
  const task = new checks.ServiceCheckTask();
  const probeTarget = 'https://www.google.com/generate_204?first=one&second=two';
  const run = task.run('/unused', [{ id: 'legacy-test', url: probeTarget }], 'route-a', true);
  await flush(); assertCoreRequest(requests.at(-1), probeTarget, 'GET', 10000); respondProbe(requests.at(-1), {}, 403);
  const checked = await run;
  assert.equal(checked[0].reachability, 'restricted'); assert.equal(checked[0].availability, 'unknown');
  assert.equal(checked[0].bootId, 'host-boot'); assert.equal(checked[0].revision, 7);
  const methodRun = new checks.ServiceCheckTask().run('/unused', [{ id: 'legacy-test', url: probeTarget }], 'route-a', true);
  await flush(); respondProbe(requests.at(-1), {}, 405);
  const methodResult = (await methodRun)[0];
  assert.equal(methodResult.httpCode, 405); assert.equal(methodResult.reachability, 'restricted');
  assert.equal(methodResult.availability, 'unknown'); assert.equal(methodResult.failure, '');
  for (const code of [429, 504, 503, 403]) {
    const failedRun = new checks.ServiceCheckTask().run('/unused', [{ id: 'google', url: probeTarget }], 'route-a', true);
    await flush(); respond(requests.at(-1), { message: 'fixture-control-error' }, code);
    if (code === 504) {
      await flush();
      respond(requests.at(-1), { message: 'fixture-control-error' }, code);
    }
    const failed = (await failedRun)[0];
    assert.equal(failed.httpCode, 0);
    assert.equal(failed.controlStatus, code === 504 || code === 503 ? 0 : code);
    assert.equal(failed.availability, code === 504 ? 'timeout' : code === 503 ? 'failed' : 'unknown');
    assert.equal(failed.failure, code === 429 ? 'capacity' : code === 504 ? 'timeout' : code === 503 ? 'transport' : 'controller');
    if (code === 429) { assert.equal(failed.reachability, 'notChecked'); }
  }
  const changedRun = new checks.ServiceCheckTask().run('/unused', [{ id: 'google', url: probeTarget }], 'route-a', true);
  const changedFailure = assert.rejects(changedRun, (error) => error.reason === 'routeChanged');
  await flush(); respond(requests.at(-1), { message: 'route changed' }, 409); await changedFailure;
  const mixedRun = new checks.ServiceCheckTask().run('/unused', [
    { id: 'google', url: probeTarget }, { id: 'github', url: 'https://github.com/' }
  ], 'route-a', true);
  const mixedFailure = assert.rejects(mixedRun, (error) => error.reason === 'routeChanged');
  await flush(); respondProbe(requests.at(-2), {}, 200, 7); respondProbe(requests.at(-1), {}, 200, 8); await mixedFailure;
  const directRun = new checks.ServiceCheckTask().run('/unused', [{ id: 'legacy-test', url: probeTarget }], 'direct', false);
  await flush(); const directRequest = requests.at(-1);
  assert.equal(directRequest.url, probeTarget); assert.equal(directRequest.options.method, 'GET');
  assert.equal(directRequest.options.header.Authorization, undefined); assert.equal(directRequest.options.usingProxy, false);
  respond(directRequest, {}, 405); const directResult = (await directRun)[0];
  assert.equal(directResult.httpCode, 405); assert.equal(directResult.reachability, 'restricted');
  assert.equal(directResult.availability, 'unknown');
  assert.equal(directResult.routed, false); assert.equal(directResult.bootId, '');

  const claudeRun = new checks.ServiceCheckTask().run('/unused',
    [{ id: 'claude', url: 'https://claude.ai/' }], 'route-a', true);
  await flush();
  const claudeRequest = requests.at(-1);
  assertCoreRequest(claudeRequest, 'https://claude.ai/cdn-cgi/trace', 'GET', 10000);
  assert.match(JSON.parse(claudeRequest.options.extraData).headers['User-Agent'], /Chrome\/120/);
  respondProbe(claudeRequest, 'loc=JP\n');
  const claudeResult = (await claudeRun)[0];
  assert.equal(claudeResult.availability, 'available'); assert.equal(claudeResult.region, 'JP');
  assert.equal(claudeResult.reachability, 'reachable'); assert.equal(claudeResult.delay, 37);

  const chatRun = new checks.ServiceCheckTask().run('/unused',
    [{ id: 'chatgpt', url: 'https://chatgpt.com/' }], 'route-a', true);
  await flush(); respondProbe(requests.at(-1), 'Request is not allowed. Please try again later.', 403);
  await flush(); respondProbe(requests.at(-1), 'loc=JP\n');
  await flush(); respondProbe(requests.at(-1), '{}');
  const chatResult = (await chatRun)[0];
  assert.equal(chatResult.httpCode, 403); assert.equal(chatResult.availability, 'available');
  assert.equal(chatResult.reachability, 'reachable'); assert.equal(chatResult.region, 'JP');

  const changingChat = new checks.ServiceCheckTask().run('/unused',
    [{ id: 'chatgpt', url: 'https://chatgpt.com/' }], 'route-a', true);
  const changingChatRejected = assert.rejects(changingChat, (error) => error.reason === 'routeChanged');
  await flush(); respondProbe(requests.at(-1), 'Request is not allowed. Please try again later.', 403);
  await flush(); const traceBeforeChange = requests.at(-1);
  respondProbe(traceBeforeChange, 'loc=JP\n', 200, 8);
  await changingChatRejected; await flush();
  assert.equal(requests.at(-1), traceBeforeChange, '多步检测切换路由后不能继续或发布混合出口结果');

  const { DashboardServiceState } = load(path.join(homeSource, 'DashboardServiceState.ets'));
  const state = new DashboardServiceState(); state.observe('/unused', 'route-a', true, true, []);
  const oldRun = state.run(['google']); await flush(); const oldRequest = requests.at(-1);
  state.observe('/unused', 'route-b', true, true, []); assert.equal(oldRequest.destroyed, true);
  const newRun = state.run(['google']); await flush(); const newRequest = requests.at(-1);
  respondProbe(oldRequest); respondProbe(newRequest); await Promise.all([oldRun, newRun]);
  assert.equal(state.results.google.route, 'route-b');
  // 离页不中断已有的一次性检测，切页期间返回的响应正常落盘；仅在路由变更或断开时中止。
  const backgroundRun = state.run(['google']); await flush(); const backgroundRequest = requests.at(-1);
  state.observe('/unused', 'route-b', true, false, []);
  assert.equal(backgroundRequest.destroyed, false);
  respondProbe(backgroundRequest, {}, 500); await backgroundRun;
  assert.equal(state.results.google.httpCode, 500);
  state.observe('/unused', 'route-b', true, true, []);
  const obsoleteRun = state.run(['google']); await flush(); respond(requests.at(-1), { message: 'route changed' }, 409);
  await obsoleteRun; assert.equal(state.failed, true); assert.equal(Object.keys(state.results).length, 0);

  const automatic = new DashboardServiceState();
  const beforeAutomatic = requests.length;
  automatic.observe('/unused', 'auto-a', true, false, ['google']);
  await flush(); assert.equal(requests.length, beforeAutomatic);
  automatic.observe('/unused', 'auto-a', true, true, ['google']);
  await flush(); const automaticGoogle = requests.at(-1);
  assertCoreRequest(automaticGoogle, 'https://www.google.com/generate_204', 'GET', 10000);
  automatic.observe('/unused', 'auto-a', true, true, ['google', 'github']);
  await flush(); assert.equal(requests.at(-1), automaticGoogle);
  respondProbe(automaticGoogle, {}, 204); await flush();
  const automaticGithub = requests.at(-1);
  assertCoreRequest(automaticGithub, 'https://github.com/', 'GET', 10000);
  assert.equal(automatic.results.google.httpCode, 204);
  automatic.observe('/unused', 'auto-a', true, true, ['google']);
  assert.equal(automaticGithub.destroyed, true);
  respondProbe(automaticGithub, {}, 403); await flush();
  assert.equal(automatic.results.github, undefined);
  automatic.observe('/unused', 'auto-a', true, false, ['google']);
  automatic.observe('/unused', 'auto-a', true, true, ['google']);
  await flush(); assert.equal(requests.at(-1), automaticGithub);

  clock.now += 60001;
  automatic.observe('/unused', 'auto-a', true, true, ['google', 'github']);
  await flush();
  const expiredGoogle = requests.at(-2); const expiredGithub = requests.at(-1);
  assertCoreRequest(expiredGoogle, 'https://www.google.com/generate_204', 'GET', 10000);
  assertCoreRequest(expiredGithub, 'https://github.com/', 'GET', 10000);
  respondProbe(expiredGoogle, {}, 204); await flush();
  assert.equal(automatic.results.google.checkedAt, clock.now, '单项检测完成后立即更新结果，不等待同批次其他服务');
  assert.equal(automatic.busy, true);
  assert.deepEqual(plain(automatic.busyIds), ['github']);
  respond(expiredGithub, {}, 429); await flush();
  assert.equal(automatic.results.github.reachability, 'notChecked');
  assert.equal(automatic.results.github.failure, 'capacity');
  assert.equal(automatic.busy, false);
  assert.deepEqual(plain(automatic.busyIds), []);
  automatic.observe('/unused', 'auto-a', true, true, ['google', 'github']);
  await flush(); assert.equal(requests.at(-1), expiredGithub);
  automatic.observe('/unused', 'auto-a', true, true, ['google', 'github', 'youtube']);
  await flush(); const cancelledAutomatic = requests.at(-1);
  automatic.cancel();
  automatic.observe('/unused', 'auto-a', true, true, ['google', 'github']);
  automatic.observe('/unused', 'auto-a', true, true, ['google', 'github', 'youtube']);
  respondProbe(cancelledAutomatic); await flush();
  assert.equal(cancelledAutomatic.destroyed, true);
  assert.equal(automatic.results.youtube, undefined);
  assert.equal(requests.at(-1), cancelledAutomatic);

  automatic.observe('/unused', 'auto-b', true, true, ['google']);
  await flush(); const routeBRequest = requests.at(-1);
  automatic.observe('/unused', 'auto-c', true, true, ['google']);
  await flush(); const routeCRequest = requests.at(-1);
  respondProbe(routeBRequest, {}, 200); respondProbe(routeCRequest, {}, 403); await flush();
  assert.equal(routeBRequest.destroyed, true);
  assert.equal(automatic.results.google.route, 'auto-c');
  assert.equal(automatic.results.google.httpCode, 403);
  assert.equal(automatic.results.google.availability, 'restricted');
  automatic.observe('/unused', 'auto-d', true, true, ['google', 'github']);
  await flush(); const rejectedBatch = requests.slice(-2);
  respond(rejectedBatch[0], {}, 409); await flush();
  respondProbe(rejectedBatch[1]); await flush();
  assert.equal(automatic.failed, true);
  assert.deepEqual(plain(automatic.results), {});
  assert.equal(rejectedBatch[1].destroyed, true);
  assert.equal(requests.at(-1), rejectedBatch[1]);
  automatic.observe('/unused', 'auto-d', true, false, ['google']);

  const suspendedServices = new DashboardServiceState();
  suspendedServices.observe('/unused', 'suspend-a', true, true, ['google']);
  await flush(); respondProbe(requests.at(-1), {}, 204); await flush();
  assert.equal(suspendedServices.results.google.httpCode, 204);
  suspendedServices.suspend();
  suspendedServices.observe('/unused', 'suspend-a', true, true, ['google', 'github']);
  await flush();
  assert.equal(suspendedServices.results.google.httpCode, 204, '挂起再挂载保留同路由结果');
  const suspendedGithub = requests.at(-1);
  assertCoreRequest(suspendedGithub, 'https://github.com/', 'GET', 10000);
  respondProbe(suspendedGithub, {}, 200); await flush();
  assert.equal(suspendedServices.results.github.httpCode, 200, '挂起不锁死自动检测');
  suspendedServices.suspend();

  const exits = load(path.join(ets, 'client/ExitIp.ets'));
  assert.equal(exits.validExitAddress('2001:db8::1'), true); assert.equal(exits.validExitAddress(':::'), false);
  assert.equal(exits.validExitAddress('999.1.2.3'), false);
  const { parseExitIpQuality, exitIpQualityUrl } = load(path.join(ets, 'client/ExitIpQuality.ets'));
  assert.equal(exitIpQualityUrl('ident.me', '198.51.100.2'), 'https://4.ident.me/json');
  assert.equal(exitIpQualityUrl('ident.me', '2001:db8::1'), 'https://6.ident.me/json');
  assert.equal(exitIpQualityUrl('ipquery.io', '198.51.100.2'), 'https://api.ipquery.io/198.51.100.2');
  const ipQuality = (body, ip = '198.51.100.2') => parseExitIpQuality(JSON.stringify(body), ip, 'test');
  assert.equal(ipQuality({ ip: '198.51.100.3', type: 'isp' }), undefined);
  assert.equal(ipQuality({ ip: '198.51.100.2', is_proxy: false }), undefined);
  assert.equal(parseExitIpQuality('{', '198.51.100.2', 'test'), undefined);
  assert.equal(ipQuality({ ip: '198.51.100.2', type: 'isp', is_vpn: true }).level, 'good');
  assert.equal(ipQuality({ ip: '198.51.100.2', company: { type: 'hosting' } }).level, 'normal');
  assert.equal(ipQuality({ ip: '198.51.100.2', is_mobile: true }).type, 'mobile');
  assert.equal(ipQuality({ ip: '198.51.100.2', type: 'government' }).type, 'business');
  assert.equal(ipQuality({ ip: '198.51.100.2', type: 'Residential' }).type, 'residential');
  assert.equal(ipQuality({ ip: '198.51.100.2', type: 'mobile' }).type, 'mobile');
  assert.equal(ipQuality({ ip: '198.51.100.2', risk: { is_datacenter: false, is_mobile: false } }).type, 'residential');
  assert.equal(ipQuality({ ip: '198.51.100.2', risk: { is_datacenter: true, is_mobile: false } }).type, 'hosting');
  assert.equal(ipQuality({ ip: '198.51.100.2', type: 'isp', privacy: { is_abuser: true } }).level, 'risky');
  assert.equal(ipQuality({ ip: '2001:0db8:0:0:0:0:0:1', type: 'isp' }, '2001:db8::1').type, 'residential');
  assert.equal(ipQuality({ ip: '2001:db8::2', type: 'isp' }, '2001:db8::1'), undefined);
  // 离页取消了进行中的探测，同一路由回来要立即重测，不能停在加载骨架等满 60 秒。
  const leaving = new exits.ExitIpProbe(); leaving.observe('/unused', 'leave-a', true, true);
  await flush(); const leftRequest = requests.at(-1);
  leaving.observe('/unused', 'leave-a', true, false); await flush();
  assert.equal(leftRequest.destroyed, true); assert.equal(leaving.busy, false);
  // 取消的请求结束后才释放探测名额。
  respondProbe(leftRequest, {}, 500); await flush();
  leaving.observe('/unused', 'leave-a', true, true); await flush();
  assert.notEqual(requests.at(-1), leftRequest, '回到页面应重新探测'); assert.equal(leaving.busy, true);
  respondProbe(requests.at(-1), { ip: '192.0.2.9' }); await flush();
  assert.equal(leaving.result.ip, '192.0.2.9');
  const leavingQuality = requests.at(-1);
  leaving.cancel(); respondProbe(leavingQuality, {}, 500); await flush();

  const exit = new exits.ExitIpProbe(); exit.observe('/unused', 'route-a', true, true);
  await flush(); const oldExitRequest = requests.at(-1);
  exit.observe('/unused', 'route-b', true, true); await flush(); const newExitRequest = requests.at(-1);
  respondProbe(oldExitRequest, { ip: '192.0.2.1' });
  respondProbe(newExitRequest, { ip: '198.51.100.2', country_code: 'US' });
  await flush(); assert.equal(oldExitRequest.destroyed, true);
  assert.equal(exit.result.route, 'route-b'); assert.equal(exit.result.ip, '198.51.100.2');
  assertCoreRequest(newExitRequest, 'https://ipwho.is/', 'GET'); assert.equal(exit.result.bootId, 'host-boot');
  assert.equal(exit.qualityBusy, true); assert.equal(exit.quality, undefined);
  assertCoreRequest(requests.at(-1), 'https://api.ipquery.io/198.51.100.2', 'GET');
  respondProbe(requests.at(-1), { ip: '198.51.100.2', type: 'isp' }); await flush();
  assert.equal(exit.quality.type, 'residential'); assert.equal(exit.quality.level, 'good');
  assert.equal(exit.qualityBusy, false); assert.equal(exit.busy, false);
  // 已连接态下路由 revision 连续递增（如后台自动组测速完成）：保留已显示的 IP 与质量并标为 stale，不回退骨架屏。
  exit.observe('/unused', 'route-c', true, true); await flush();
  assert.equal(exit.result.ip, '198.51.100.2'); assert.equal(exit.quality.level, 'good');
  assert.equal(exit.stale, true); assert.equal(exit.busy, true);
  respond(requests.at(-1), { message: 'route changed' }, 409); await flush();
  assert.equal(exit.failure, 'routeChanged'); assert.equal(exit.result.ip, '198.51.100.2');
  assert.equal(exit.quality.level, 'good'); assert.equal(exit.stale, true);
  exit.observe('/unused', 'route-d', true, true); await flush();
  assert.equal(exit.result.ip, '198.51.100.2'); assert.equal(exit.quality.level, 'good');
  respondProbe(requests.at(-1), { ip: '198.51.100.2', country_code: 'US' }, 200, 8); await flush();
  assert.equal(exit.stale, false); assert.equal(exit.quality.level, 'good'); assert.equal(exit.busy, false);
  // 真实换到新出口 IP 时替换为新 IP 并重查质量，同 boot 下的后续 revision 不丢弃匹配 result.ip 的质量结果。
  exit.observe('/unused', 'route-e', true, true); await flush();
  assert.equal(exit.result.ip, '198.51.100.2'); assert.equal(exit.stale, true);
  respondProbe(requests.at(-1), { ip: '198.51.100.8', country_code: 'JP' }, 200, 9); await flush();
  assert.equal(exit.result.ip, '198.51.100.8'); assert.equal(exit.quality, undefined); assert.equal(exit.qualityBusy, true);
  respondProbe(requests.at(-1), { ip: '198.51.100.8', type: 'business' }, 200, 10); await flush();
  assert.equal(exit.quality.ip, '198.51.100.8'); assert.equal(exit.quality.type, 'business'); assert.equal(exit.busy, false);
  // 手动刷新继续保持严格 409 失效语义；先切回原测试 IP 供后续断言复用。
  exit.observe('/unused', 'route-b', true, true); await flush();
  respondProbe(requests.at(-1), { ip: '198.51.100.2', country_code: 'US' }, 200, 11); await flush();
  const retry = exit.refresh(); await flush(); respondProbe(requests.at(-1), {}, 500);
  await flush(); respondProbe(requests.at(-1), { success: false }); await retry;
  assert.equal(exit.failed, true); assert.equal(exit.stale, true); assert.equal(exit.result.ip, '198.51.100.2');
  const obsoleteExit = exit.refresh(); await flush(); respond(requests.at(-1), { message: 'route changed' }, 409);
  await obsoleteExit; assert.equal(exit.failure, 'routeChanged'); assert.equal(exit.result, undefined);
  exit.observe('/unused', 'direct', false, true); await flush(); const directExitRequest = requests.at(-1);
  assert.equal(directExitRequest.url, 'https://ipwho.is/');
  assert.equal(directExitRequest.options.header.Authorization, undefined); assert.equal(directExitRequest.options.usingProxy, false);
  respond(directExitRequest, { ip: '203.0.113.9' }); await flush();
  assert.equal(exit.result.ip, '203.0.113.9'); assert.equal(exit.result.routed, false);
  const directQualityRequest = requests.at(-1);
  assert.equal(directQualityRequest.options.header.Authorization, undefined);
  respond(directQualityRequest, { ip: '203.0.113.9', type: 'hosting' }); await flush();
  assert.equal(exit.quality.level, 'normal');
  exit.observe('/unused', 'direct-again', false, true); await flush();
  const cachedGeoRequest = requests.at(-1); respond(cachedGeoRequest, { ip: '203.0.113.9' }); await flush();
  assert.equal(exit.quality.level, 'normal'); assert.equal(exit.busy, false);
  assert.equal(requests.at(-1), cachedGeoRequest);
  const refreshQuality = exit.refresh(); await flush();
  respond(requests.at(-1), { ip: '203.0.113.9' }); await flush();
  respond(requests.at(-1), { ip: '203.0.113.9', type: 'hosting', is_tor: true }); await refreshQuality;
  assert.equal(exit.quality.level, 'risky');
  exit.observe('/unused', 'next-route', false, true); await flush();
  respond(requests.at(-1), { ip: '203.0.113.10' }); await flush();
  const obsoleteQualityRequest = requests.at(-1);
  exit.observe('/unused', 'last-route', false, true); await flush();
  assert.equal(obsoleteQualityRequest.destroyed, true);
  respond(requests.at(-1), { ip: '203.0.113.11' }); await flush();
  const lastQualityRequest = requests.at(-1);
  respond(obsoleteQualityRequest, { ip: '203.0.113.10', type: 'isp' }); await flush();
  assert.equal(exit.quality, undefined);
  respond(lastQualityRequest, { ip: '203.0.113.11' }); await flush();
  assert.equal(requests.at(-1).url, 'https://iplocate.io/api/lookup/203.0.113.11');
  respond(requests.at(-1), { ip: '203.0.113.11', company: { type: 'business' } }); await flush();
  assert.equal(exit.quality.ip, '203.0.113.11'); assert.equal(exit.quality.type, 'business');
  const cancelledQuality = exit.refresh(); await flush();
  respond(requests.at(-1), { ip: '203.0.113.11' }); await flush();
  const hiddenQualityRequest = requests.at(-1); exit.observe('/unused', 'last-route', false, false);
  respond(hiddenQualityRequest, { ip: '203.0.113.11', type: 'hosting' }); await cancelledQuality;
  assert.equal(hiddenQualityRequest.destroyed, true); assert.equal(exit.quality, undefined);
  // 质量源返回 429 后进入冷却，下一次自动探测直接跳过该源改用后备源。
  exit.observe('/unused', 'cooldown-a', false, true); await flush();
  respond(requests.at(-1), { ip: '203.0.113.20' }); await flush();
  assert.equal(requests.at(-1).url, 'https://api.ipquery.io/203.0.113.20');
  respond(requests.at(-1), {}, 429); await flush();
  assert.equal(requests.at(-1).url, 'https://iplocate.io/api/lookup/203.0.113.20');
  respond(requests.at(-1), { ip: '203.0.113.20', company: { type: 'isp' } }); await flush();
  assert.equal(exit.quality.type, 'residential');
  exit.observe('/unused', 'cooldown-b', false, true); await flush();
  respond(requests.at(-1), { ip: '203.0.113.21' }); await flush();
  assert.equal(requests.at(-1).url, 'https://iplocate.io/api/lookup/203.0.113.21');
  respond(requests.at(-1), { ip: '203.0.113.21', company: { type: 'isp' } }); await flush();

  const coordinatedServices = new DashboardServiceState();
  const coordinatedExit = new exits.ExitIpProbe();
  const coordinatedStart = requests.length;
  const coordinatedIds = ['google', 'github', 'youtube'];
  coordinatedServices.observe('/unused', 'before-switch', true, true, coordinatedIds);
  coordinatedExit.observe('/unused', 'before-switch', true, true);
  await flush();
  const retiringRequests = requests.slice(coordinatedStart);
  assert.equal(retiringRequests.length, 4);
  coordinatedServices.observe('/unused', 'discarded-switch', true, true, coordinatedIds);
  coordinatedExit.observe('/unused', 'after-switch', true, true);
  await flush();
  assert.equal(requests.length, coordinatedStart + 4, '取消尚未返回时不得抢占内核的执行名额');
  coordinatedServices.observe('/unused', 'discarded-switch', true, false, coordinatedIds);
  coordinatedServices.observe('/unused', 'after-switch', true, true, coordinatedIds);
  await flush();
  const bypass = new checks.ServiceCheckTask().run('/unused',
    [{ id: 'legacy-test', url: probeTarget }], 'stopped', false);
  await flush();
  const bypassRequest = requests.at(-1);
  assert.equal(bypassRequest.url, probeTarget);
  respond(bypassRequest, {}, 204);
  assert.equal((await bypass)[0].httpCode, 204, '停止后的直连不能被旧内核请求阻塞');
  for (const request of retiringRequests) {
    assert.equal(request.destroyed, true);
    respondProbe(request, { ip: '192.0.2.4' });
  }
  await flush();
  const admittedRequests = requests.slice(coordinatedStart + 5);
  assert.equal(admittedRequests.length, 4, '已取消的排队任务不得再次发送');
  for (const request of admittedRequests) {
    respondProbe(request, { ip: '198.51.100.7', country_code: 'US' });
  }
  await flush();
  respondProbe(requests.at(-1), { ip: '198.51.100.7', type: 'isp' });
  await flush();
  for (const id of coordinatedIds) {
    assert.equal(coordinatedServices.results[id].route, 'after-switch');
    assert.equal(coordinatedServices.results[id].reachability, 'reachable');
  }
  assert.equal(coordinatedExit.result.ip, '198.51.100.7');
  assert.equal(coordinatedExit.result.route, 'after-switch');
  assert.equal(coordinatedExit.quality.level, 'good');
  assert.equal(coordinatedExit.busy, false);
  coordinatedServices.observe('/unused', 'after-switch', true, false, coordinatedIds);
  coordinatedExit.observe('/unused', 'after-switch', true, false);

  const { MemoryStats, UiMemoryStats } = load(path.join(ets, 'client/Stats.ets'));
  const coreMemory = new MemoryStats();
  coreMemory.start('/unused', 'dashboard-memory');
  assert.equal(sockets.at(-1).route, '/arkclash/memory');
  sockets.at(-1).emit({ pssSwap: 48 * 1024 * 1024, rss: 64 * 1024 * 1024 });
  assert.equal(coreMemory.received, true);
  assert.equal(coreMemory.coreBytes, 64 * 1024 * 1024);
  assert.equal(coreMemory.corePssSwapBytes, 48 * 1024 * 1024);
  coreMemory.stop('dashboard-memory');
  assert.equal(coreMemory.received, true, '隐藏退订不清空核心内存缓存');
  coreMemory.reset();
  assert.equal(coreMemory.received, false); assert.equal(coreMemory.coreBytes, 0);
  assert.equal(coreMemory.corePssSwapBytes, 0);
  const memory = new UiMemoryStats(); await memory.refresh();
  assert.equal(memory.pssSwapBytes, 11 * 1024); assert.equal(memory.rssBytes, 17 * 1024);

  const maskPaths = load(path.join(homeSource, 'DashboardMaskPaths.ets'));
  assert.equal(maskPaths.MASK_WAVE_WIDTH, maskPaths.MASK_VIEW_WIDTH * 2);
  assert.equal(maskPaths.MASK_WAVE_HEIGHT, 152, '波浪轮廓须覆盖整块液身高度，避免与液身拼接');
  assert.ok(maskPaths.MASK_WAVE.startsWith(`M0 ${maskPaths.MASK_WAVE_HEIGHT} L0 8.0 `));
  assert.ok(maskPaths.MASK_WAVE.includes(` L${maskPaths.MASK_VIEW_WIDTH} 8.0 `));
  assert.ok(maskPaths.MASK_WAVE.endsWith(` L${maskPaths.MASK_WAVE_WIDTH} 8.0 L${maskPaths.MASK_WAVE_WIDTH} ${maskPaths.MASK_WAVE_HEIGHT}Z`));
  assert.equal(maskPaths.scalePath('M0 152 L656 152Z', 2), 'M0.00 304.00 L1312.00 304.00Z');
  console.log('dashboard host: defaults, lossless migration, atomic failure, conflict recovery, traffic gaps, cancellation and route isolation passed');
} finally {
  for (const handle of handles.values()) { await handle.close(); }
  await fs.rm(sandbox, { recursive: true, force: true });
}
