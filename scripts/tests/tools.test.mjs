// 只隔离平台传输、preferences、运行凭据文件和时钟；回归执行真实产品模块。
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import { execFileSync } from 'node:child_process';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import test from 'node:test';

const require = createRequire(import.meta.url);
const ts = require(process.env.ARKCLASH_TYPESCRIPT);
const etsDir = fileURLToPath(new URL('../../entry/src/main/ets/', import.meta.url));
const plain = data => JSON.parse(JSON.stringify(data));

export function createToolsHarness(extraKits = {}) {
  let now = Date.parse('2026-01-01T00:00:00Z');
  let nextTimer = 0;
  const timers = new Map();
  const modules = new Map();
  const sockets = [];
  const requests = [];
  const tracked = new Set();
  const controls = {
    preferences: new Map(), preferenceCalls: [], preferenceFlushFailures: 0,
    preferenceGetGate: undefined, preferenceFlushGate: undefined,
    preferenceGetError: false, preferenceFlushError: false, beforePreferenceFlush: undefined,
    actionGate: undefined, actionStatus: 204, actionMessage: '', actionError: false,
    connectError: false, connectCreated: true, runtimeGate: undefined, runtimeAvailable: true,
    runtimeError: false, runtimeReads: 0, destroyed: 0
  };
  const context = { filesDir: '/tools-fixture' };
  const schedule = (run, delay, repeat) => {
    const id = ++nextTimer;
    timers.set(id, { run, delay, repeat, at: now + delay });
    return id;
  };
  const clock = {
    Date: class extends Date {
      constructor(...args) { super(...(args.length === 0 ? [now] : args)); }
      static now() { return now; }
    },
    setTimeout: (run, delay) => schedule(run, delay, false),
    clearTimeout: id => timers.delete(id),
    setInterval: (run, delay) => schedule(run, delay, true),
    clearInterval: id => timers.delete(id)
  };
  const pref = {
    async get(key, fallback) {
      const result = controls.preferences.has(key) ? controls.preferences.get(key) : fallback;
      controls.preferenceCalls.push(['get', key]);
      await controls.preferenceGetGate;
      if (controls.preferenceGetError) throw new Error('private preference failure');
      return result;
    },
    getSync(key, fallback) { return controls.preferences.has(key) ? controls.preferences.get(key) : fallback; },
    async put(key, value) {
      controls.preferenceCalls.push(['put', key, value]);
      controls.preferences.set(key, value);
    },
    async delete(key) { controls.preferences.delete(key); },
    async flush() {
      controls.preferenceCalls.push(['flush']);
      await controls.preferenceFlushGate;
      await controls.beforePreferenceFlush?.();
      if (controls.preferenceFlushError || controls.preferenceFlushFailures > 0) {
        controls.preferenceFlushFailures = Math.max(0, controls.preferenceFlushFailures - 1);
        throw new Error('private flush failure');
      }
    }
  };
  const runtime = {
    CONTROLLER_ADDRESS: '127.0.0.1:19090',
    async readRuntime() {
      ++controls.runtimeReads;
      await controls.runtimeGate;
      if (controls.runtimeError) throw new Error('private runtime failure');
      return controls.runtimeAvailable ? { secret: 'fixture-secret' } : undefined;
    }
  };
  const network = {
    http: {
      RequestMethod: { GET: 'GET', POST: 'POST', PATCH: 'PATCH', DELETE: 'DELETE' },
      HttpDataType: { STRING: 0 },
      createHttp() {
        return {
          async request(address, options) {
            assert.equal(options.header.Authorization, 'Bearer fixture-secret');
            const body = options.extraData === undefined ? undefined : JSON.parse(options.extraData);
            requests.push({ address, route: new URL(address).pathname, method: options.method, body, options });
            const status = controls.actionStatus;
            const message = controls.actionMessage;
            const failure = controls.actionError;
            await controls.actionGate;
            if (failure) throw new Error('private transport failure fixture.example');
            if (controls.httpHandler) {
              return controls.httpHandler(address, options);
            }
            return { responseCode: status, result: status === 204 ? '' : JSON.stringify({ message }) };
          },
          destroy() { ++controls.destroyed; }
        };
      }
    },
    webSocket: {
      createWebSocket() {
        const callbacks = new Map();
        const socket = {
          callbacks, closed: false, address: '',
          on(name, callback) { callbacks.set(name, callback); },
          off(name) { callbacks.delete(name); },
          async connect(address, options) {
            assert.equal(options.header.Authorization, 'Bearer fixture-secret');
            socket.address = address;
            if (controls.connectError) throw new Error('private websocket failure');
            return controls.connectCreated;
          },
          async close() { socket.closed = true; },
          capture(name) { return callbacks.get(name); },
          emit(frame) { callbacks.get('message')?.(undefined, typeof frame === 'string' ? frame : JSON.stringify(frame)); },
          open() { callbacks.get('open')?.(undefined); },
          disconnect() { callbacks.get('close')?.(); },
          error() { callbacks.get('error')?.(new Error('private websocket failure')); }
        };
        sockets.push(socket);
        return socket;
      }
    }
  };
  const kits = {
    '@kit.AbilityKit': {}, '@kit.BasicServicesKit': {}, '@kit.NetworkKit': network,
    '@kit.ArkData': { preferences: { async getPreferences() {
      if (controls.preferenceGetError) throw new Error('private preferences unavailable');
      return pref;
    } } }
  };
  function load(relative) {
    const absolute = path.resolve(etsDir, relative);
    if (modules.has(absolute)) return modules.get(absolute).exports;
    const source = fs.readFileSync(absolute, 'utf8')
      .replace(/^\s*@ObservedV2\s*$/gm, '').replace(/@Trace\s+/g, '');
    const compiled = ts.transpileModule(source, {
      fileName: absolute.replace(/\.ets$/, '.ts'),
      compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 }
    }).outputText;
    const module = { exports: {} };
    modules.set(absolute, module);
    const bindings = {
      module, exports: module.exports, console, ...clock, $r: name => ({ name }),
      DataOperationType: { ADD: 'add', DELETE: 'delete', CHANGE: 'change', EXCHANGE: 'exchange' },
      require(name) {
        if (name in extraKits) return extraKits[name];
        if (name in kits) return kits[name];
        assert.ok(name.startsWith('.'), `unexpected platform dependency ${name}`);
        const target = path.resolve(path.dirname(absolute), `${name}.ets`);
        if (target === path.join(etsDir, 'shared/Runtime.ets')) return runtime;
        return load(path.relative(etsDir, target));
      }
    };
    vm.compileFunction(compiled, Object.keys(bindings), { filename: absolute })(...Object.values(bindings));
    if (module.exports.connectionRecords) tracked.add(module.exports.connectionRecords);
    if (module.exports.dnsRecords) tracked.add(module.exports.dnsRecords);
    return module.exports;
  }
  async function flush() {
    for (let round = 0; round < 80; round++) await Promise.resolve();
  }
  async function advance(milliseconds) {
    const end = now + milliseconds;
    for (;;) {
      const due = [...timers].filter(([, timer]) => timer.at <= end).sort((a, b) => a[1].at - b[1].at || a[0] - b[0]);
      if (due.length === 0) break;
      const [id, timer] = due[0];
      now = timer.at;
      if (timer.repeat) timer.at += timer.delay;
      else timers.delete(id);
      timer.run();
      await flush();
    }
    now = end;
    await flush();
  }
  function track(value) { tracked.add(value); return value; }
  async function cleanup() {
    for (const value of tracked) {
      if (value.setVisible) value.setVisible(false);
      else value.stop();
    }
    await flush();
    assert.equal(timers.size, 0, 'every case must release product timers');
    assert.ok(sockets.every(socket => socket.closed), 'every case must close platform sockets');
  }
  return { load, controls, context, advance, flush, sockets, requests, timers, cleanup, track,
    get now() { return now; } };
}

function deferredTools() {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return { promise, resolve };
}

async function toolsCase(run) {
  const h = createToolsHarness();
  try { await run(h); }
  finally { await h.cleanup(); }
}

async function contributorLayoutCase(run) {
  const h = createToolsHarness({ '@kit.ArkTS': {} });
  try { run(h.load('features/tools/ContributorLayout.ets')); }
  finally { await h.cleanup(); }
}

test('贡献者合影第八人起用最右一席显示余数，贡献最多的人仍在中央', () => contributorLayoutCase(({ ContributorPhoto }) => {
  const people = Array.from({ length: 8 }, (_, i) => ({ key: `${i}`, codeCount: i, issueCount: i === 0 ? 9 : 0 }));
  const full = new ContributorPhoto(people.slice(0, 7));
  assert.equal(full.extraCount, 0);
  assert.deepEqual(full.items.map(item => item.person.key), ['2', '4', '6', '0', '5', '3', '1']);
  const overflow = new ContributorPhoto(people);
  assert.deepEqual(overflow.items.map(item => item.person.key), ['3', '5', '7', '0', '6', '4']);
  assert.equal(overflow.extraCount, 2);
  const sizes = [...overflow.items.map(item => item.size), overflow.outerSize];
  assert.deepEqual(sizes, sizes.slice().reverse());
  assert.equal(overflow.width, full.width);
  assert.equal(people[1].key, '1');
}));

test('贡献回顾在横屏和矮自由窗口避开标题及头像条，折回手机沿用原画布', () => contributorLayoutCase(({ ReplayLayout }) => {
  for (const [w, hgt] of [[712, 798], [1137, 711], [736, 1120], [760, 524]]) {
    const layout = new ReplayLayout(w, hgt, true, 36, 24);
    const iconRadius = 150 * layout.unit;
    assert.ok(layout.centerY - iconRadius > layout.headerTop + 80);
    assert.ok(layout.centerY + iconRadius < hgt - layout.controlsBottom - 186);
    assert.ok(390 * layout.unit <= w - 48);
  }
  const phone = new ReplayLayout(390, 844, false, 36, 24);
  assert.equal(phone.centerY, 388);
  assert.equal(phone.unit, 1);
  assert.equal(phone.controlsBottom, 32);
}));

export function toolConnection(id, options = {}) {
  return { id, start: '2026-01-01T00:00:00.000000001Z',
  chains: ['Exit', 'Main'], providerChains: [], rule: 'Domain', rulePayload: 'example',
  upload: 0, download: 0, ...options, metadata: {
    network: 'tcp', type: 'HTTP', sourceIP: '127.0.0.1', sourcePort: '42000',
    destinationIP: '2001:db8::1', destinationPort: '443', host: 'fixture.example', dnsMode: 'normal',
    remoteDestination: '', sourceIPASN: '', destinationIPASN: 'AS64500', specialProxy: '', specialRules: '',
    sniffHost: '', sourceGeoIP: [], destinationGeoIP: ['ZZ'], ...options.metadata
  } };
}

export function toolDns(id, options = {}) {
  return { id, domain: 'fixture.example', type: 'A', initiator: 'app', upstream: '', rcode: 'NOERROR',
    error: '', cached: false, answers: ['127.0.0.1'], delay: 3, time: '2026-01-01T00:00:00.000000001Z', ...options };
}

export function toolFrame(type = 'connections', kind = 'snapshot', seq = 1, options = {}) {
  return { type, kind, bootId: 'boot-a', configRevision: 1, sessionId: 'session-a', seq,
    sampledAt: Date.parse('2026-01-01T00:00:01Z') + seq * 1000, dropped: 0, evicted: 0,
    ...(type === 'connections' ? kind === 'delta' ? { opened: [], traffic: [], closed: [] } : { live: [], recent: [] } :
      kind === 'delta' ? { added: [] } : { records: [] }), ...options };
}

async function onlineTools(h, type = 'connections', options = {}) {
  const { ConnectionRecordsStore, DnsRecordsStore } = h.load('features/tools/RecordStores.ets');
  const store = h.track(type === 'connections' ? new ConnectionRecordsStore() : new DnsRecordsStore());
  store.setConnection(true, options.bootId ?? 'boot-a', options.configRevision ?? 1, true);
  store.setVisible(true);
  await store.load(h.context);
  await h.flush();
  const socket = h.sockets.at(-1);
  assert.ok(socket);
  assert.equal(store.canAct, false, 'connect request is not a handshake or baseline');
  socket.open();
  assert.equal(store.canAct, false, 'handshake is not a baseline');
  socket.emit(toolFrame(type, 'snapshot', 1, options));
  assert.equal(store.canAct, true);
  return { store, socket };
}

const connectionIds = store => Array.from(store.source.values()).filter(row => row.record).map(row => row.record.connection.id);
const dnsIds = store => Array.from(store.source.values(), row => row.record.id);

test('baseline只进live；同tick短请求保留recent，关闭后累计值仍可收尾且一帧只刷新一次', async () => toolsCase(async h => {
  const { store, socket } = await onlineTools(h, 'connections', { live: [toolConnection('baseline')] });
  assert.deepEqual(connectionIds(store), ['baseline']);
  store.setFeed('recent');
  await h.flush();
  assert.equal(store.totalRecords, 0);
  const before = store.version;
  socket.emit(toolFrame('connections', 'delta', 2, { opened: [toolConnection('short')],
    traffic: [{ id: 'short', upload: 12, download: 34 }], closed: ['short'] }));
  assert.equal(store.version, before + 1);
  assert.deepEqual(connectionIds(store), ['short']);
  assert.equal(store.source.getData(0).record.connection.download, 34);
  const unchanged = store.source.getData(0);
  socket.emit(toolFrame('connections', 'delta', 2, { opened: [toolConnection('duplicate')] }));
  assert.strictEqual(store.source.getData(0), unchanged);
  assert.equal(store.version, before + 1);
  socket.emit(toolFrame('connections', 'delta', 3, { traffic: [{ id: 'short', upload: 14, download: 40 }] }));
  assert.equal(store.source.getData(0).record.connection.download, 40);
  store.setFeed('live');
  await h.flush();
  assert.deepEqual(connectionIds(store), ['baseline']);
  assert.equal(h.sockets.length, 1);
}));

test('活跃连接的流量原地更新；一帧内关闭、新增和换位不会重建存活行', async () => toolsCase(async h => {
  const { store, socket } = await onlineTools(h, 'connections', {
    live: ['a', 'b', 'c', 'd'].map(id => toolConnection(id))
  });
  const [a, b, c] = store.source.values();
  const batches = [];
  store.source.registerDataChangeListener({
    onDatasetChange(operations) { batches.push(plain(operations)); }
  });
  socket.emit(toolFrame('connections', 'delta', 2, { traffic: [{ id: 'a', upload: 0, download: 20 }] }));
  assert.strictEqual(store.source.getData(0), a);
  assert.equal(a.record.downloadSpeed, 20);
  assert.deepEqual(batches, []);

  socket.emit(toolFrame('connections', 'delta', 3, {
    opened: [toolConnection('e')], closed: ['d'],
    traffic: [{ id: 'b', upload: 0, download: 1000 }, { id: 'c', upload: 0, download: 500 }]
  }));
  assert.deepEqual(connectionIds(store), ['b', 'c', 'a', 'e']);
  assert.strictEqual(store.source.getData(0), b);
  assert.strictEqual(store.source.getData(1), c);
  assert.strictEqual(store.source.getData(2), a);
  assert.equal(b.record.downloadSpeed, 1000);
  assert.ok(batches.length > 0, 'native list must receive the new structure');
  for (const operation of batches.flat()) {
    assert.ok(['add', 'delete', 'move', 'exchange'].includes(operation.type), 'no full reload or row rebuild');
  }
}));

test('seq缺口停止流且保持真实历史；非法帧不重试，手动retry取得新baseline', async () => toolsCase(async h => {
  const { store, socket } = await onlineTools(h);
  socket.emit(toolFrame('connections', 'delta', 2, { opened: [toolConnection('seen')] }));
  socket.emit(toolFrame('connections', 'delta', 4, { opened: [toolConnection('gap')] }));
  assert.equal(store.error, 'diagnostics_invalid_data');
  assert.equal(store.streamState, 'failed');
  assert.equal(store.canAct, false);
  assert.equal(store.totalRecords, 0);
  assert.equal(socket.closed, true);
  assert.equal(h.timers.size, 0);
  store.setFeed('recent');
  await h.flush();
  assert.deepEqual(connectionIds(store), ['seen']);
  store.retry();
  await h.flush();
  h.sockets.at(-1).open();
  h.sockets.at(-1).emit(toolFrame('connections', 'snapshot', 1, { sessionId: 'session-b',
    live: [toolConnection('baseline-b')], recent: [toolConnection('canonical')] }));
  assert.equal(store.canAct, true);
  assert.deepEqual(connectionIds(store), ['canonical']);
  h.sockets.at(-1).emit('{broken');
  assert.equal(store.error, 'diagnostics_invalid_data');
  assert.equal(h.timers.size, 0);
}));

test('断流撤销live和动作；重连采用完整历史，隐藏取消timer且旧回调无效', async () => toolsCase(async h => {
  const { store, socket } = await onlineTools(h);
  socket.emit(toolFrame('connections', 'delta', 2, { opened: [toolConnection('seen')] }));
  const staleMessage = socket.capture('message');
  const staleOpen = socket.capture('open');
  socket.disconnect();
  assert.equal(store.streamState, 'retrying');
  assert.equal(store.totalRecords, 0);
  assert.equal(store.canAct, false);
  assert.equal(store.interruptions, 1);
  await store.closeAll();
  assert.equal(h.requests.length, 0);
  await h.advance(2000);
  const current = h.sockets.at(-1);
  assert.notStrictEqual(current, socket);
  current.open();
  current.emit(toolFrame('connections', 'snapshot', 1, { sessionId: 'session-b',
    live: [toolConnection('hidden')], recent: [toolConnection('seen'), toolConnection('between-streams')] }));
  staleOpen(undefined);
  staleMessage(undefined, JSON.stringify(toolFrame('connections', 'delta', 3, { opened: [toolConnection('stale')] })));
  store.setFeed('recent');
  await h.flush();
  assert.deepEqual(connectionIds(store), ['between-streams', 'seen']);
  store.select('seen');
  store.setQuery('fixture');
  store.toggleFacet('network', 'tcp');
  store.setGrouping('host');
  store.setFeed('live');
  await h.flush();
  assert.equal(h.sockets.length, 2, 'feed, filters and detail never restart collection');
  assert.deepEqual(connectionIds(store), []);
  store.toggleGroup(store.source.getData(0).key);
  assert.deepEqual(connectionIds(store), ['hidden']);
  current.disconnect();
  assert.equal(h.timers.size, 1);
  store.setVisible(false);
  assert.equal(h.timers.size, 0);
  await h.advance(20000);
  assert.equal(h.sockets.length, 2);
  store.setVisible(true);
  await h.flush();
  h.sockets.at(-1).open();
  h.sockets.at(-1).emit(toolFrame('connections', 'snapshot', 1, {
    sessionId: 'session-c', recent: [toolConnection('while-hidden')]
  }));
  store.setFeed('recent');
  await h.flush();
  store.toggleGroup(store.source.getData(0).key);
  assert.deepEqual(connectionIds(store), ['while-hidden']);
}));

test('普通脱离VPN保留历史和流；未知只暂停订阅，确认停止和身份变更清空历史', async () => toolsCase(async h => {
  const { store, socket } = await onlineTools(h);
  socket.emit(toolFrame('connections', 'delta', 2, { opened: [toolConnection('seen')] }));
  store.select('seen');
  store.setConnection(true, 'boot-a', 1, false);
  assert.equal(socket.closed, false);
  assert.equal(store.synced, true);
  assert.equal(store.canAct, false);
  await store.closeAll();
  assert.equal(h.requests.length, 0);
  store.setFeed('recent');
  await h.flush();
  assert.deepEqual(connectionIds(store), ['seen']);
  assert.ok(store.selected);
  store.setConnection(false, 'boot-a', 1, false);
  assert.equal(socket.closed, true);
  assert.deepEqual(connectionIds(store), ['seen']);
  store.setConnection(true, 'boot-a', 1, false);
  await h.flush();
  h.sockets.at(-1).open();
  h.sockets.at(-1).emit(toolFrame('connections', 'snapshot', 1, {
    sessionId: 'session-b', recent: [toolConnection('seen')]
  }));
  assert.deepEqual(connectionIds(store), ['seen']);
  store.setConnection(true, 'boot-a', 2, true);
  assert.equal(store.totalRecords, 0);
  assert.equal(store.selectedId, '');
  assert.equal(store.selected, undefined);
  await h.flush();
  h.sockets.at(-1).open();
  h.sockets.at(-1).emit(toolFrame('connections', 'snapshot', 1, { configRevision: 2, sessionId: 'session-c' }));
  h.sockets.at(-1).emit(toolFrame('connections', 'delta', 2, { configRevision: 2, sessionId: 'session-c', opened: [toolConnection('new')] }));
  assert.equal(store.totalRecords, 1);
  store.setConnection(false, 'boot-a', 0, false);
  assert.equal(store.totalRecords, 0);
  store.setConnection(true, 'boot-b', 2, true);
  assert.equal(store.totalRecords, 0);
}));

test('reset替换完整canonical并去重，暂停窗口保留锚直到恢复following', async () => toolsCase(async h => {
  const { store, socket } = await onlineTools(h);
  socket.emit(toolFrame('connections', 'delta', 2, { opened: [toolConnection('old-session')], closed: ['old-session'] }));
  store.setVisible(false);
  store.setVisible(true);
  await h.flush();
  const current = h.sockets.at(-1);
  current.open();
  current.emit(toolFrame('connections', 'snapshot', 1, {
    sessionId: 'session-b', recent: [toolConnection('old-session')]
  }));
  current.emit(toolFrame('connections', 'delta', 2, { sessionId: 'session-b', opened: [toolConnection('head'), toolConnection('remove')], closed: ['head', 'remove'] }));
  store.setFeed('recent');
  await h.flush();
  store.setFollowing(false);
  store.setAnchor('head');
  const head = store.source.values().find(row => row.key === 'head');
  current.emit(toolFrame('connections', 'reset', 3, { sessionId: 'session-b',
    recent: [toolConnection('head', { download: 12 }), toolConnection('tail'), toolConnection('tail')],
    dropped: 257, evicted: 4 }));
  assert.deepEqual(connectionIds(store), ['tail', 'remove', 'head', 'old-session']);
  assert.equal(store.anchorKey, 'head');
  assert.equal(store.dropped, 257);
  assert.equal(store.evicted, 4);
  store.setFollowing(true);
  assert.deepEqual(connectionIds(store), ['tail', 'head']);
  assert.strictEqual(store.source.getData(1), head);
  assert.equal(head.record.connection.download, 12);
  assert.equal(store.anchorKey, '');
  current.emit(toolFrame('connections', 'reset', 4, { sessionId: 'session-b', recent: [], live: [toolConnection('active')], dropped: 258 }));
  assert.deepEqual(connectionIds(store), []);
  store.setFeed('live');
  await h.flush();
  assert.deepEqual(connectionIds(store), ['active']);
}));

test('连接2000/暂停4000上限不截断live，锚被淘汰时迁移到保留行，resume只保留canonical', async () => toolsCase(async h => {
  const { store, socket } = await onlineTools(h);
  const first = Array.from({ length: 2001 }, (_, index) => toolConnection(`r${index}`));
  socket.emit(toolFrame('connections', 'delta', 2, { opened: first }));
  assert.equal(store.totalRecords, 2001);
  store.setFeed('recent');
  await h.flush();
  assert.equal(store.totalRecords, 2000);
  assert.equal(connectionIds(store).at(-1), 'r1');
  store.setFollowing(false);
  store.setAnchor('r1');
  const second = Array.from({ length: 2001 }, (_, index) => toolConnection(`n${index}`));
  socket.emit(toolFrame('connections', 'delta', 3, { opened: second }));
  assert.equal(store.totalRecords, 4000);
  assert.equal(store.anchorKey, 'r2');
  assert.equal(connectionIds(store)[0], 'n2000');
  store.setFollowing(true);
  assert.equal(store.totalRecords, 2000);
  assert.equal(connectionIds(store).at(-1), 'n1');
  store.setFeed('live');
  await h.flush();
  assert.equal(store.totalRecords, 4002);
}));

test('同一内容保留行对象，查询筛选分组跨feed共享，各feed排序独立且无新订阅', async () => toolsCase(async h => {
  const { store, socket } = await onlineTools(h);
  socket.emit(toolFrame('connections', 'delta', 2, { opened: [toolConnection('a'), toolConnection('b', { metadata: { network: 'udp', host: 'other.example' } })] }));
  store.setFeed('recent');
  await h.flush();
  const old = store.source.values().find(row => row.key === 'a');
  socket.emit(toolFrame('connections', 'delta', 3));
  assert.strictEqual(store.source.values().find(row => row.key === 'a'), old);
  store.setQuery('FIXTURE 443');
  store.toggleFacet('network', 'tcp');
  store.setGrouping('host');
  store.setSort({ column: 'target', direction: 'asc' });
  assert.equal(store.visibleRecords, 1);
  const header = store.source.getData(0);
  assert.equal(store.source.totalCount(), 1);
  assert.equal(header.expanded, false);
  store.toggleGroup(header.key);
  assert.equal(store.source.totalCount(), 2);
  assert.equal(store.source.getData(1).key, 'a');
  store.toggleGroup(header.key);
  assert.equal(store.source.totalCount(), 1);
  store.setFeed('live');
  await h.flush();
  assert.equal(store.sort.column, '');
  assert.equal(store.query, 'FIXTURE 443');
  assert.equal(store.grouping, 'host');
  assert.equal(store.visibleRecords, 1);
  store.setSort({ column: 'downloadSpeed', direction: 'desc' });
  store.setFeed('recent');
  await h.flush();
  assert.equal(store.sort.column, 'target');
  assert.equal(h.sockets.length, 1);
}));

test('close动作使用真实204和身份，不乐观删除，重复pending拒绝，迟到或stale响应无Toast', async () => toolsCase(async h => {
  const { store, socket } = await onlineTools(h, 'connections', { live: [toolConnection('active')] });
  const gate = deferredTools();
  h.controls.actionGate = gate.promise;
  const closing = store.closeOne('active');
  await h.flush();
  assert.equal(store.actionPending, true);
  await store.closeAll();
  assert.equal(h.requests.length, 1);
  assert.deepEqual(h.requests[0].body, { expectedBootId: 'boot-a', expectedConfigRevision: 1, scope: 'one', id: 'active' });
  assert.deepEqual(connectionIds(store), ['active']);
  gate.resolve();
  await closing;
  assert.equal(store.notice, 'closed');
  assert.deepEqual(connectionIds(store), ['active']);
  socket.emit(toolFrame('connections', 'delta', 2, { closed: ['active'] }));
  assert.equal(store.totalRecords, 0);
  h.controls.actionGate = undefined;
  store.clearNotice();
  await store.closeAll();
  assert.deepEqual(h.requests.at(-1).body, { expectedBootId: 'boot-a', expectedConfigRevision: 1, scope: 'all' });
  assert.equal(h.controls.destroyed, 2);
  store.clearNotice();
  const late = deferredTools();
  h.controls.actionGate = late.promise;
  const pending = store.closeAll();
  await h.flush();
  store.setVisible(false);
  late.resolve();
  await pending;
  assert.equal(store.notice, '');
  store.setVisible(true);
  await h.flush();
  h.sockets.at(-1).open();
  h.sockets.at(-1).emit(toolFrame('connections', 'snapshot', 1, { sessionId: 'session-b' }));
  h.controls.actionGate = undefined;
  h.controls.actionStatus = 409;
  h.controls.actionMessage = 'diagnostics_stale_runtime';
  await store.closeAll();
  assert.equal(store.notice, '');
  h.controls.actionMessage = 'private node fixture.example';
  await store.closeAll();
  assert.equal(store.notice, 'error');
  assert.equal(store.noticeError, 'diagnostics_operation_failed');
}));

test('DNS流独立、错误/无upstream保真，重复seq无重复，清缓存成功和失败均不清记录', async () => toolsCase(async h => {
  const { store, socket } = await onlineTools(h, 'dns');
  assert.ok(socket.address.includes('/diagnostics/dns?'));
  assert.equal(h.sockets.length, 1);
  const record = toolDns('dns-one', { rcode: 'NXDOMAIN', answers: [], upstream: '', initiator: 'rule' });
  socket.emit(toolFrame('dns', 'delta', 2, { added: [record] }));
  const row = store.source.getData(0);
  socket.emit(toolFrame('dns', 'delta', 2, { added: [record] }));
  assert.strictEqual(store.source.getData(0), row);
  socket.emit(toolFrame('dns', 'reset', 3, { records: [record], dropped: 300, evicted: 12 }));
  assert.strictEqual(store.source.getData(0), row);
  store.select('dns-one');
  assert.equal(store.selected.upstream, '');
  assert.equal(store.selected.rcode, 'NXDOMAIN');
  await store.clearCache();
  assert.equal(store.notice, 'cacheCleared');
  assert.deepEqual(dnsIds(store), ['dns-one']);
  assert.deepEqual(h.requests[0].body, { expectedBootId: 'boot-a', expectedConfigRevision: 1 });
  assert.equal(h.requests[0].route, '/arkclash/diagnostics/dns/clear-cache');
  store.clearNotice();
  h.controls.actionStatus = 503;
  h.controls.actionMessage = 'private resolver fixture.example';
  await store.clearCache();
  assert.equal(store.noticeError, 'diagnostics_operation_failed');
  assert.deepEqual(dnsIds(store), ['dns-one']);
  store.setQuery('nxdomain rule');
  store.toggleFacet('cache', 'false');
  assert.equal(store.visibleRecords, 1);
}));

test('DNS面板的多项选择只在应用时刷新一次，取消和重置保留查询关键词', async () => toolsCase(async h => {
  const { store, socket } = await onlineTools(h, 'dns');
  const { recordFacetsAfterToggle } = h.load('features/tools/RecordLogic.ets');
  socket.emit(toolFrame('dns', 'delta', 2, { added: [
    toolDns('a', { domain: 'fixture.example', type: 'A', cached: true }),
    toolDns('b', { domain: 'fixture.example', type: 'AAAA', cached: false })
  ] }));
  store.setQuery('fixture.example');
  const original = store.facets;
  let draft = recordFacetsAfterToggle(original, 'type', 'A');
  draft = recordFacetsAfterToggle(draft, 'type', 'AAAA');
  draft = recordFacetsAfterToggle(draft, 'cache', 'true');
  assert.deepEqual(original, {});
  assert.equal(store.visibleRecords, 2);
  const version = store.version;
  store.setFacets(draft);
  assert.equal(store.version, version + 1);
  assert.deepEqual(dnsIds(store), ['a']);
  recordFacetsAfterToggle(store.facets, 'type', 'A');
  assert.deepEqual(store.facets.type, ['A', 'AAAA']);
  store.setFacets({});
  assert.equal(store.visibleRecords, 2);
  assert.equal(store.query, 'fixture.example');
  assert.equal(h.sockets.length, 1);
}));

test('DNS3000/暂停6000边界、reset保留暂停头，新流重建canonical与暂停窗口', async () => toolsCase(async h => {
  const { store, socket } = await onlineTools(h, 'dns');
  socket.emit(toolFrame('dns', 'delta', 2, { added: Array.from({ length: 3001 }, (_, i) => toolDns(`d${i}`)) }));
  assert.equal(store.totalRecords, 3000);
  assert.equal(dnsIds(store).at(-1), 'd1');
  store.setFollowing(false);
  store.setAnchor('d1');
  socket.emit(toolFrame('dns', 'delta', 3, { added: Array.from({ length: 3001 }, (_, i) => toolDns(`n${i}`)) }));
  assert.equal(store.totalRecords, 6000);
  assert.equal(store.anchorKey, 'd2');
  socket.emit(toolFrame('dns', 'reset', 4, { records: [toolDns('retained')], dropped: 500, evicted: 400 }));
  assert.equal(store.totalRecords, 6000);
  assert.ok(dnsIds(store).includes('d3'));
  store.setFollowing(true);
  assert.deepEqual(dnsIds(store), ['retained']);
  store.setFollowing(false);
  store.setAnchor('retained');
  store.setVisible(false);
  store.setConnection(false, 'boot-a', 1, false);
  assert.deepEqual(dnsIds(store), ['retained']);
  store.setConnection(true, 'boot-a', 1, false);
  store.setVisible(true);
  await h.flush();
  const next = h.sockets.at(-1);
  next.open();
  next.emit(toolFrame('dns', 'snapshot', 1, {
    sessionId: 'session-b', records: [toolDns('canonical'), toolDns('current'), toolDns('current')], evicted: 7
  }));
  assert.deepEqual(dnsIds(store), ['current', 'canonical']);
  assert.equal(store.anchorKey, 'canonical');
  assert.equal(store.evicted, 7);
  assert.equal(store.canAct, false);
  store.setFollowing(true);
  next.emit(toolFrame('dns', 'reset', 2, {
    sessionId: 'session-b', records: [toolDns('current', { domain: 'updated.example' })]
  }));
  assert.deepEqual(dnsIds(store), ['current']);
  store.select('current');
  assert.equal(store.selected.domain, 'updated.example');
  store.setConnection(true, 'boot-a', 2, true);
  assert.equal(store.totalRecords, 0);
  assert.equal(store.selectedId, '');
}));

test('离页销毁释放连接与DNS界面侧记录缓存，重进后可重新订阅恢复', async () => toolsCase(async h => {
  const conn = await onlineTools(h, 'connections');
  conn.socket.emit(toolFrame('connections', 'delta', 2, { opened: [toolConnection('c1', { upload: 10 })] }));
  conn.store.setFeed('recent');
  assert.equal(conn.store.totalRecords, 1);
  conn.store.releaseRecords();
  assert.equal(conn.store.totalRecords, 0);
  assert.equal(conn.store.source.totalCount(), 0);
  assert.equal(conn.store.streamState, 'closed');

  const dns = await onlineTools(h, 'dns');
  dns.socket.emit(toolFrame('dns', 'delta', 2, { added: [toolDns('d1')] }));
  assert.equal(dns.store.totalRecords, 1);
  dns.store.releaseRecords();
  assert.equal(dns.store.totalRecords, 0);
  assert.equal(dns.store.source.totalCount(), 0);
  assert.equal(dns.store.streamState, 'closed');
  dns.store.setVisible(true);
  await h.flush();
  const reconnected = h.sockets.at(-1);
  reconnected.open();
  reconnected.emit(toolFrame('dns', 'snapshot', 1, { sessionId: 'session-reopen', records: [toolDns('d2')] }));
  assert.deepEqual(dnsIds(dns.store), ['d2']);
}));

test('分栏替换或重叠实例销毁时，旧页不能关闭或清空新页的连接与DNS诊断流', async () => toolsCase(async h => {
  const { ConnectionRecordsStore, DnsRecordsStore } = h.load('features/tools/RecordStores.ets');

  const connStore = h.track(new ConnectionRecordsStore());
  connStore.setConnection(true, 'boot-a', 1, true);
  connStore.setVisible(true, 'connections-1');
  await connStore.load(h.context, 'live', true);
  await h.flush();
  const firstConnSocket = h.sockets.at(-1);
  firstConnSocket.open();
  firstConnSocket.emit(toolFrame('connections', 'snapshot', 1, {
    sessionId: 'conn-1', live: [toolConnection('c1')]
  }));
  assert.equal(connStore.synced, true);

  // 模拟分栏 replacePath：旧页先 onHidden，新页 onShown 建流，随后旧页 aboutToDisappear。
  let animCalls = 0;
  connStore.source.registerDataChangeListener({ onDatasetChange() {} });
  connStore.setVisible(false, 'connections-1');
  connStore.setListAnimation(apply => { animCalls++; apply(); }, 'connections-2');
  connStore.setVisible(true, 'connections-2');
  await connStore.load(h.context, 'recent', true);
  await h.flush();
  const secondConnSocket = h.sockets.at(-1);
  secondConnSocket.open();
  secondConnSocket.emit(toolFrame('connections', 'snapshot', 1, {
    sessionId: 'conn-2', recent: [toolConnection('r1')]
  }));
  assert.equal(connStore.synced, true);
  assert.equal(connStore.visible, true);

  connStore.setListAnimation(undefined, 'connections-1');
  connStore.setVisible(false, 'connections-1');
  connStore.releaseRecords('connections-1');
  assert.equal(connStore.visible, true);
  assert.equal(connStore.synced, true);
  assert.equal(connStore.streamState, 'open');
  assert.equal(secondConnSocket.closed, false);
  assert.equal(connStore.totalRecords, 1);

  secondConnSocket.emit(toolFrame('connections', 'delta', 2, {
    sessionId: 'conn-2', opened: [toolConnection('r2')]
  }));
  assert.equal(animCalls, 1);
  assert.equal(connStore.totalRecords, 2);

  // 最后一个持有者销毁后仍应释放流和界面缓存。
  connStore.setVisible(false, 'connections-2');
  connStore.releaseRecords('connections-2');
  assert.equal(connStore.visible, false);
  assert.equal(connStore.streamState, 'closed');
  assert.equal(connStore.totalRecords, 0);

  // DNS 重叠切换：新页先进入，旧页后隐藏并销毁，新页流保持打开。
  const dnsStore = h.track(new DnsRecordsStore());
  dnsStore.setConnection(true, 'boot-a', 1, true);
  dnsStore.setVisible(true, 'dns-1');
  await dnsStore.load(h.context);
  await h.flush();
  const dnsSocket = h.sockets.at(-1);
  dnsSocket.open();
  dnsSocket.emit(toolFrame('dns', 'snapshot', 1, { sessionId: 'dns-1', records: [toolDns('d1')] }));

  dnsStore.setVisible(true, 'dns-2');
  dnsStore.setVisible(false, 'dns-1');
  dnsStore.releaseRecords('dns-1');
  assert.equal(dnsStore.visible, true);
  assert.equal(dnsStore.synced, true);
  assert.equal(dnsSocket.closed, false);
  assert.deepEqual(dnsIds(dnsStore), ['d1']);

  dnsStore.setVisible(false, 'dns-2');
  dnsStore.releaseRecords('dns-2');
  assert.equal(dnsStore.visible, false);
  assert.equal(dnsStore.streamState, 'closed');
  assert.equal(dnsStore.totalRecords, 0);
}));

test('DNS断流拒绝动作和seq缺口，隐藏或新代次的旧HTTP响应不能回放通知', async () => toolsCase(async h => {
  const { store, socket } = await onlineTools(h, 'dns');
  socket.emit(toolFrame('dns', 'delta', 2, { added: [toolDns('seen')] }));
  const gate = deferredTools();
  h.controls.actionGate = gate.promise;
  const pending = store.clearCache();
  await h.flush();
  await store.clearCache();
  assert.equal(h.requests.length, 1);
  store.setConnection(true, 'boot-b', 1, true);
  gate.resolve();
  await pending;
  assert.equal(store.notice, '');
  await h.flush();
  const current = h.sockets.at(-1);
  current.open();
  current.emit(toolFrame('dns', 'snapshot', 1, { bootId: 'boot-b', sessionId: 'session-b' }));
  current.disconnect();
  assert.equal(store.canAct, false);
  assert.equal(store.actionPending, false);
  await store.clearCache();
  assert.equal(h.requests.length, 1);
  await h.advance(2000);
  h.sockets.at(-1).open();
  h.sockets.at(-1).emit(toolFrame('dns', 'snapshot', 1, { bootId: 'boot-b', sessionId: 'session-c' }));
  h.sockets.at(-1).emit(toolFrame('dns', 'delta', 3, { bootId: 'boot-b', sessionId: 'session-c', added: [toolDns('gap')] }));
  assert.equal(store.error, 'diagnostics_invalid_data');
  assert.equal(store.totalRecords, 0);
  assert.equal(h.timers.size, 0);
}));

test('偏好迟到load不覆盖修改或阻塞采集，保存失败回滚且可显式重试', async () => toolsCase(async h => {
  const gate = deferredTools();
  h.controls.preferenceGetGate = gate.promise;
  h.controls.preferences.set('diagnostics.requestFeed', 'live');
  const { ConnectionRecordsStore } = h.load('features/tools/RecordStores.ets');
  const store = h.track(new ConnectionRecordsStore());
  store.setConnection(true, 'boot-a', 1, true);
  store.setVisible(true);
  const loading = store.load(h.context);
  await h.flush();
  assert.equal(h.sockets.length, 1);
  h.sockets[0].open();
  h.sockets[0].emit(toolFrame());
  store.setFeed('recent');
  store.setGrouping('rule');
  const saving = store.saveColumnWidths({ target: 180 });
  await h.flush();
  h.sockets[0].emit(toolFrame('connections', 'delta', 2, { opened: [toolConnection('while-loading')], closed: ['while-loading'] }));
  assert.equal(store.totalRecords, 1);
  gate.resolve();
  await Promise.all([loading, saving]);
  await h.flush();
  assert.equal(store.feed, 'recent');
  assert.equal(store.grouping, 'rule');
  assert.equal(store.columnWidths.target, 180);
  h.controls.preferenceFlushFailures = 1;
  store.setGrouping('host');
  await h.flush();
  assert.equal(store.grouping, 'rule');
  assert.equal(store.preferenceError, 'diagnostics_preferences_failed');
  await store.retryPreferences();
  assert.equal(store.grouping, 'host');
  assert.equal(store.preferenceError, '');
  assert.equal(h.sockets.length, 1);
}));

test('DNS偏好失败不阻塞流；列宽保存失败回滚和retry，迟到load不覆盖新宽度', async () => toolsCase(async h => {
  h.controls.preferenceGetError = true;
  const { store, socket } = await onlineTools(h, 'dns');
  assert.equal(store.preferenceError, 'diagnostics_preferences_failed');
  socket.emit(toolFrame('dns', 'delta', 2, { added: [toolDns('captured')] }));
  assert.equal(store.totalRecords, 1);
  h.controls.preferenceGetError = false;
  await store.retryPreferences();
  assert.equal(store.preferenceError, '');
  await store.saveColumnWidths({ domain: 210 });
  h.controls.preferenceFlushFailures = 1;
  await assert.rejects(store.saveColumnWidths({ domain: 320 }), /diagnostics_preferences_failed/);
  assert.equal(store.columnWidths.domain, 210);
  assert.equal(store.preferenceError, 'diagnostics_preferences_failed');
  await store.retryPreferences();
  assert.equal(store.columnWidths.domain, 320);
  const gate = deferredTools();
  h.controls.preferenceGetGate = gate.promise;
  const loading = store.load(h.context);
  await h.flush();
  const saving = store.saveColumnWidths({ domain: 410 });
  gate.resolve();
  await Promise.all([loading, saving]);
  assert.equal(store.columnWidths.domain, 410);
  assert.equal(store.totalRecords, 1);
}));

test('ControllerSocket握手状态、旧代次回调、五次有界重试与无第三参兼容', async () => toolsCase(async h => {
  const { ControllerSocket } = h.load('shared/ControllerSocket.ets');
  const states = [];
  const messages = [];
  const stream = h.track(new ControllerSocket('/fixture', text => messages.push(text), state => states.push(state)));
  stream.start(h.context.filesDir);
  await h.flush();
  const first = h.sockets[0];
  assert.equal(stream.state, 'connecting');
  const oldOpen = first.capture('open');
  const oldClose = first.capture('close');
  const oldMessage = first.capture('message');
  first.open();
  assert.equal(stream.state, 'open');
  first.disconnect();
  assert.equal(stream.state, 'retrying');
  oldOpen(undefined);
  oldMessage(undefined, 'old');
  oldClose();
  assert.deepEqual(messages, []);
  assert.equal(h.timers.size, 1);
  for (let retry = 0; retry < 5; retry++) {
    await h.advance(2000);
    h.sockets.at(-1).open();
    h.sockets.at(-1).disconnect();
  }
  assert.equal(h.sockets.length, 6);
  assert.equal(stream.state, 'failed');
  assert.equal(h.timers.size, 0);
  assert.ok(states.includes('connecting') && states.includes('open') && states.includes('retrying') && states.includes('failed'));
  stream.start(h.context.filesDir);
  await h.flush();
  h.sockets.at(-1).open();
  h.sockets.at(-1).emit('new');
  assert.deepEqual(messages, ['new']);
  stream.stop();
  assert.equal(stream.state, 'closed');
  const legacy = h.track(new ControllerSocket('/legacy', text => messages.push(text)));
  legacy.start(h.context.filesDir);
  await h.flush();
  h.sockets.at(-1).emit('legacy');
  assert.deepEqual(messages, ['new', 'legacy']);
  legacy.stop();
}));

test('ControllerSocket隐藏取消pending runtime和connect失败重连，消息重置重试预算', async () => toolsCase(async h => {
  const { ControllerSocket } = h.load('shared/ControllerSocket.ets');
  const gate = deferredTools();
  h.controls.runtimeGate = gate.promise;
  const states = [];
  const stream = h.track(new ControllerSocket('/fixture', () => {}, state => states.push(state)));
  stream.start(h.context.filesDir);
  stream.stop();
  gate.resolve();
  await h.flush();
  assert.equal(h.sockets.length, 0);
  assert.equal(stream.state, 'closed');
  h.controls.runtimeGate = undefined;
  h.controls.connectError = true;
  stream.start(h.context.filesDir);
  await h.flush();
  assert.equal(stream.state, 'retrying');
  assert.equal(h.timers.size, 1);
  h.controls.connectError = false;
  await h.advance(2000);
  h.sockets.at(-1).open();
  h.sockets.at(-1).emit('valid-data');
  h.sockets.at(-1).disconnect();
  for (let retry = 0; retry < 5; retry++) {
    await h.advance(2000);
    h.sockets.at(-1).disconnect();
  }
  assert.equal(stream.state, 'failed');
  assert.equal(h.sockets.length, 7);
  stream.stop();
  h.controls.runtimeAvailable = false;
  stream.start(h.context.filesDir);
  await h.flush();
  assert.equal(stream.state, 'closed');
  assert.equal(h.timers.size, 0);
}));

test('捕获流只有当前socket的ready确认才会恢复有界重试预算', async () => toolsCase(async h => {
  const { ControllerSocket } = h.load('shared/ControllerSocket.ets');
  const stream = h.track(new ControllerSocket('/fixture-capture', () => {}, undefined, 'ready'));
  stream.start(h.context.filesDir);
  await h.flush();
  const staleMessage = h.sockets[0].capture('message');
  for (let attempt = 0; attempt < 6; attempt++) {
    const socket = h.sockets.at(-1);
    socket.open();
    if (attempt > 0) staleMessage(undefined, 'ready');
    socket.emit('not ready');
    socket.disconnect();
    await h.advance(2000);
  }
  assert.equal(stream.state, 'failed');
  assert.equal(h.sockets.length, 6);

  stream.start(h.context.filesDir);
  await h.flush();
  h.sockets.at(-1).disconnect();
  await h.advance(2000);
  h.sockets.at(-1).open();
  h.sockets.at(-1).emit('ready');
  h.sockets.at(-1).disconnect();
  for (let retry = 0; retry < 5; retry++) {
    await h.advance(2000);
    h.sockets.at(-1).disconnect();
  }
  assert.equal(stream.state, 'failed');
  assert.equal(h.sockets.length, 13);
  assert.equal(h.timers.size, 0);
}));

test('真实parser逐字段验证数组/身份/时间/计数/initiator，坏协议停止且不输出原始错误', async () => toolsCase(async h => {
  const client = h.load('client/Diagnostics.ets');
  const runtime = { bootId: 'boot-a', configRevision: 1 };
  const valid = toolFrame('connections', 'delta', 2, { opened: [toolConnection('one')], traffic: [{ id: 'one', upload: 1, download: 2 }], closed: ['one'] });
  const parsed = client.parseDiagnosticConnections(JSON.stringify(valid), runtime);
  assert.equal(parsed.live.length, 0);
  assert.equal(parsed.opened[0].metadata.destinationIP, '2001:db8::1');
  for (const change of [
    frame => { frame.type = 'dns'; }, frame => { frame.kind = 'bogus'; },
    frame => { frame.bootId = 'old'; }, frame => { frame.configRevision = 0; },
    frame => { frame.seq = 0; }, frame => { frame.seq = 1.5; }, frame => { frame.seq = Number.MAX_SAFE_INTEGER + 1; },
    frame => { frame.sampledAt = -1; }, frame => { frame.dropped = -1; }, frame => { frame.evicted = 0.5; },
    frame => { frame.sessionId = ''; }, frame => { frame.opened = null; },
    frame => { frame.traffic[0].upload = -1; }, frame => { frame.closed = [1]; },
    frame => { frame.opened[0].metadata.sourceGeoIP = [1]; },
    frame => { frame.opened[0].start = 'not-a-date'; },
    frame => { frame.opened[0].chains = null; }, frame => { frame.opened[0].metadata.destinationPort = 443; }
  ]) {
    const frame = plain(valid); change(frame);
    assert.throws(() => client.parseDiagnosticConnections(JSON.stringify(frame), runtime), /diagnostics_invalid_data/);
  }
  for (const text of ['null', '[]', '42', '"raw"', '{invalid']) {
    assert.throws(() => client.parseDiagnosticConnections(text, runtime), /diagnostics_invalid_data/);
  }
  const dns = toolFrame('dns', 'delta', 2, { added: [toolDns('one')] });
  for (const change of [frame => { frame.added = null; }, frame => { frame.added[0].answers = [1]; },
    frame => { frame.added[0].initiator = 'fake-app'; }, frame => { frame.added[0].delay = -1; },
    frame => { frame.added[0].cached = 'false'; }, frame => { frame.added[0].time = ''; }]) {
    const frame = plain(dns); change(frame);
    assert.throws(() => client.parseDiagnosticDns(JSON.stringify(frame), runtime), /diagnostics_invalid_data/);
  }
  const stream = h.track(client.createDnsStream(runtime, () => assert.fail('invalid frame delivered'), () => {}));
  stream.start(h.context.filesDir);
  await h.flush();
  h.sockets.at(-1).open();
  h.sockets.at(-1).emit('{private malformed payload');
  assert.equal(stream.state, 'failed');
  assert.equal(stream.failure, 'diagnostics_invalid_data');
  assert.equal(h.timers.size, 0);
}));

test('客户端动作校验one/all身份并只走专用HTTP接口，错误规范化且destroy总执行', async () => toolsCase(async h => {
  const client = h.load('client/Diagnostics.ets');
  const runtime = { bootId: 'boot & a', configRevision: 7 };
  const stream = h.track(client.createConnectionsStream(runtime, () => {}, () => {}));
  stream.start(h.context.filesDir);
  await h.flush();
  const address = new URL(h.sockets.at(-1).address);
  assert.equal(address.searchParams.get('expectedBootId'), runtime.bootId);
  assert.equal(address.searchParams.get('expectedConfigRevision'), '7');
  await client.closeDiagnosticConnections(h.context.filesDir, runtime, 'one', 'id');
  await client.closeDiagnosticConnections(h.context.filesDir, runtime, 'all');
  await client.clearDiagnosticDnsCache(h.context.filesDir, runtime);
  assert.deepEqual(h.requests.map(request => request.body), [
    { expectedBootId: runtime.bootId, expectedConfigRevision: 7, scope: 'one', id: 'id' },
    { expectedBootId: runtime.bootId, expectedConfigRevision: 7, scope: 'all' },
    { expectedBootId: runtime.bootId, expectedConfigRevision: 7 }
  ]);
  await assert.rejects(client.closeDiagnosticConnections(h.context.filesDir, runtime, 'one'), /diagnostics_invalid_request/);
  await assert.rejects(client.closeDiagnosticConnections(h.context.filesDir, runtime, 'one', ''), /diagnostics_invalid_request/);
  await assert.rejects(client.closeDiagnosticConnections(h.context.filesDir, runtime, 'all', 'id'), /diagnostics_invalid_request/);
  await assert.rejects(client.clearDiagnosticDnsCache(h.context.filesDir, { bootId: '', configRevision: 0 }), /diagnostics_invalid_request/);
  assert.equal(h.requests.length, 3);
  h.controls.actionStatus = 409;
  h.controls.actionMessage = 'diagnostics_stale_runtime';
  await assert.rejects(client.clearDiagnosticDnsCache(h.context.filesDir, runtime), /diagnostics_stale_runtime/);
  h.controls.actionError = true;
  await assert.rejects(client.clearDiagnosticDnsCache(h.context.filesDir, runtime), /diagnostics_operation_failed/);
  assert.equal(h.controls.destroyed, 5);
}));

function connection(id, patch = {}) {
  return {
    id, start: '1970-01-01T00:00:00.000Z', upload: 0, download: 0,
    chains: [], providerChains: [], rule: 'MATCH', rulePayload: '',
    ...patch,
    metadata: {
      network: 'tcp', type: 'HTTP', sourceIP: '192.0.2.2', sourcePort: '1234',
      destinationIP: '2001:db8::1', destinationPort: '443', host: 'Example.COM', dnsMode: 'normal',
      remoteDestination: '', sourceIPASN: '', destinationIPASN: '', specialProxy: '', specialRules: '',
      sniffHost: '', sourceGeoIP: [], destinationGeoIP: [], ...(patch.metadata ?? {})
    }
  };
}

function row(id, patch = {}, speeds = {}) {
  return { key: id, connection: connection(id, patch), uploadSpeed: 0, downloadSpeed: 0,
    rankSpeed: 0, duration: 0, ...speeds };
}

function dns(id, patch = {}) {
  return { id, domain: 'Example.COM', type: 'A', initiator: 'app', upstream: '', rcode: 'NOERROR',
    error: '', cached: false, answers: ['192.0.2.4'], delay: 10,
    time: '2026-01-01T00:00:00Z', ...patch };
}

const ids = records => records.map(record => record.key ?? record.id);
const closeTo = (actual, expected) => assert.ok(Math.abs(actual - expected) < 1e-8, `${actual} != ${expected}`);

function registerToolsLogicTests(createHarness) {
  const run = (name, body) => test(name, async () => {
    const h = createHarness();
    try {
      await body(h, h.load('features/tools/RecordLogic.ets'));
    } finally {
      await h.cleanup();
    }
  });

  run('record search matches all casefolded words across every diagnostic field', (h, l) => {
    const rich = row('rich', { chains: ['exit-a', 'middle'], providerChains: ['provider-b'],
      rule: 'DOMAIN', rulePayload: 'example', metadata: {
        sourceGeoIP: ['US'], destinationGeoIP: ['DE'], sourceIPASN: 'AS123', destinationIPASN: 'AS456',
        remoteDestination: 'remote.test', specialProxy: 'special-exit', specialRules: 'special-rule',
        sniffHost: 'sniff.test'
      } });
    const other = row('other', { metadata: { host: 'other.test', network: 'udp' } });
    const records = [rich, other];
    assert.deepEqual(ids(l.filterConnections(records, '  EXAMPLE   TCP AS123 de exit-a PROVIDER-B ', {})), ['rich']);
    for (const term of ['HTTP', '192.0.2.2', '1234', '2001:db8::1', '443', 'US', 'AS456',
      'remote.test', 'special-exit', 'special-rule', 'sniff.test', 'normal']) {
      assert.ok(l.filterConnections([rich], term, {}).length === 1, term);
    }
    assert.deepEqual(l.filterConnections(records, 'example udp', {}), []);
    assert.equal(l.filterConnections(records, '', {})[0], rich);
    assert.deepEqual(ids(records), ['rich', 'other']);
  });

  run('record facets OR within one field and AND across fields without losing rare selections', (h, l) => {
    const a = row('a', { chains: ['exit', 'middle'], rule: 'DOMAIN', rulePayload: 'x' });
    const b = row('b', { metadata: { network: 'udp' }, chains: ['other'] });
    const c = row('c', { chains: ['third'] });
    assert.deepEqual(ids(l.filterConnections([a, b, c], '', { network: ['tcp', 'udp'], proxy: ['middle', 'other'] })),
      ['a', 'b']);
    const sameRule = row('same-kind', { rule: 'DOMAIN', rulePayload: 'another.test' });
    assert.deepEqual(ids(l.filterConnections([a, b, sameRule], '', { rule: ['DOMAIN'] })), ['a', 'same-kind']);
    assert.deepEqual(l.connectionFacetOptions([sameRule, a, b], 'rule', []), ['DOMAIN', 'MATCH']);
    assert.deepEqual(l.connectionFacetOptions([b, b, a], 'network', []), ['tcp', 'udp']);
    assert.deepEqual(l.filterConnections([], '', { network: ['tcp'] }), []);
    const many = Array.from({ length: 15 }, (_, i) => row(`${i}`, { metadata: { network: `n${i}` } }));
    const frequent = row('frequent', { metadata: { network: 'n14' } });
    const options = l.connectionFacetOptions([...many, frequent], 'network', ['n13', 'missing']);
    assert.equal(options.length, 14);
    assert.ok(options.includes('n14') && !options.includes('n12'));
    assert.deepEqual(options, [...options].sort());
    assert.ok(options.includes('n13') && options.includes('missing'));
    assert.deepEqual(l.connectionFacetOptions([a], 'proxy', []), ['exit', 'middle']);
  });

  run('IPv6 endpoints and grouping use host or destination IP, full rule and first chain exit', (h, l) => {
    assert.equal(l.diagnosticEndpoint('2001:db8::1', '443'), '[2001:db8::1]:443');
    assert.equal(l.diagnosticEndpoint('[::1]', '80'), '[::1]:80');
    assert.equal(l.diagnosticEndpoint('192.0.2.1', ''), '192.0.2.1');
    assert.equal(l.diagnosticEndpoint('', '443'), '');
    const a = row('a', { metadata: { host: '' }, rule: 'DOMAIN', rulePayload: 'example.test', chains: ['EXIT', 'INNER'] });
    const b = row('b', { metadata: { host: 'Raw.Host' }, chains: ['EXIT'] });
    const c = row('c', { metadata: { host: '', destinationIP: '203.0.113.9' } });
    const d = row('d', { metadata: { host: '' } });
    assert.equal(l.connectionRule(a.connection), 'DOMAIN(example.test)');
    const groups = l.groupConnections([a, b, c, d], 'host');
    assert.deepEqual(groups.map(group => group.title), ['2001:db8::1', 'Raw.Host', '203.0.113.9']);
    assert.deepEqual(ids(groups[0].items), ['a', 'd']);
    assert.equal(groups[0].key, 'host:2001:db8::1');
    assert.deepEqual(l.groupConnections([a, b], 'exit').map(group => ids(group.items)), [['a', 'b']]);
    assert.equal(l.groupConnections([a], 'rule')[0].title, 'DOMAIN(example.test)');
    assert.deepEqual(ids(l.groupConnections([a, b, c], 'none')[0].items), ['a', 'b', 'c']);
  });

  run('DNS matching covers answers, failures, unknown upstream and independent facets', (h, l) => {
    const hit = dns('hit', { cached: true, upstream: 'tcp://resolver', initiator: 'proxy' });
    const failed = dns('failed', { domain: 'Missing.Test', type: 'AAAA', rcode: 'NXDOMAIN',
      answers: [], error: 'lookup refused', initiator: 'rule' });
    assert.deepEqual(ids(l.filterDns([hit, failed], 'MISSING AAAA refused rule NXDOMAIN', {})), ['failed']);
    assert.deepEqual(ids(l.filterDns([hit, failed], 'resolver 192.0.2.4', {})), ['hit']);
    assert.deepEqual(ids(l.filterDns([hit, failed], '', { cache: ['true'], initiator: ['proxy', 'direct'] })), ['hit']);
    assert.deepEqual(ids(l.filterDns([hit, failed], '', { cache: ['false'], rcode: ['NXDOMAIN'] })), ['failed']);
    assert.deepEqual(l.filterDns([failed], '—', {}), []);
    assert.deepEqual(ids(l.sortDns([hit, failed], { column: 'upstream', direction: 'asc' })), ['failed', 'hit']);
    assert.deepEqual(l.dnsFacetOptions([hit, failed], 'cache', []), ['true', 'false']);
    assert.deepEqual(l.dnsFacetOptions([], 'type', ['TXT']), ['TXT']);
    const resultSorted = l.sortDns([dns('answer', { answers: ['z'] }), failed], { column: 'result', direction: 'asc' });
    assert.deepEqual(ids(resultSorted), ['failed', 'answer']);
  });

  run('three-state sorting uses recommended direction, preserves ties and never mutates input', (h, l) => {
    let sort = l.nextRecordSort({ column: '', direction: '' }, 'traffic', true);
    assert.equal(sort.direction, 'desc');
    sort = l.nextRecordSort(sort, 'traffic', true);
    assert.equal(sort.direction, 'asc');
    sort = l.nextRecordSort(sort, 'traffic', true);
    assert.deepEqual(sort, { column: '', direction: '' });
    assert.equal(l.nextRecordSort(sort, 'target', false).direction, 'asc');
    const records = [row('first', { upload: 4, metadata: { host: 'z' } }),
      row('second', { download: 4, metadata: { host: 'A' } }), row('third', { upload: 10 })];
    assert.deepEqual(ids(l.sortConnections(records, { column: 'traffic', direction: 'desc' })), ['third', 'first', 'second']);
    assert.deepEqual(ids(l.sortConnections(records, { column: 'target', direction: 'asc' })), ['second', 'third', 'first']);
    assert.deepEqual(ids(l.sortConnections(records, { column: '', direction: '' })), ids(records));
    const timed = [row('old'), row('new', { start: '1970-01-01T00:00:01Z' })];
    assert.deepEqual(ids(l.sortConnections(timed, { column: 'time', direction: 'desc' })), ['new', 'old']);
    const speeds = [row('slow', {}, { downloadSpeed: 5, duration: 2000 }), row('fast', {}, { downloadSpeed: 20, duration: 1 })];
    assert.deepEqual(ids(l.sortConnections(speeds, { column: 'downloadSpeed', direction: 'desc' })), ['fast', 'slow']);
    assert.deepEqual(ids(l.sortConnections(speeds, { column: 'duration', direction: 'desc' })), ['slow', 'fast']);
    assert.deepEqual(ids(records), ['first', 'second', 'third']);
    assert.deepEqual(ids(l.sortDns([dns('a', { delay: 10 }), dns('b', { delay: 50 }), dns('c', { delay: 50 })],
      { column: 'elapsed', direction: 'desc' })), ['b', 'c', 'a']);
  });

  run('speed samples use actual intervals, retain sub500 baseline, clamp rollback, decay and reset', (h, l) => {
    const ranker = new l.TrackerSpeedRanker();
    let ranked = ranker.rank([connection('a')], 1000);
    assert.equal(ranked[0].uploadSpeed, 0);
    assert.equal(ranked[0].duration, 1000);
    const original = ranked[0];
    assert.equal(ranker.rank([connection('a')], 1000)[0], original);
    ranked = ranker.rank([connection('a', { upload: 100 })], 1400);
    assert.equal(ranked[0].uploadSpeed, 0);
    ranked = ranker.rank([connection('a', { upload: 150, download: 75 })], 2500);
    assert.equal(ranked[0].uploadSpeed, 100);
    assert.equal(ranked[0].downloadSpeed, 50);
    assert.equal(ranked[0].rankSpeed, 75);
    ranked = ranker.rank([connection('a', { upload: 1, download: 0 })], 3500);
    assert.equal(ranked[0].uploadSpeed, 0);
    assert.equal(ranked[0].downloadSpeed, 0);
    assert.equal(ranked[0].rankSpeed, 37.5);
    for (let i = 0; i < 6; i++) ranked = ranker.rank([connection('a', { upload: 1 })], 4500 + i * 1000);
    assert.equal(ranked[0].rankSpeed, 0);
    ranker.reset();
    assert.equal(ranker.rank([connection('a', { upload: 9000 })], 20000)[0].uploadSpeed, 0);
  });

  run('speed buckets preserve previous active positions then use traffic/start/id tie breakers', (h, l) => {
    const ranker = new l.TrackerSpeedRanker();
    assert.deepEqual(ids(ranker.rank([connection('b'), connection('a', { upload: 10 })], 1000)), ['a', 'b']);
    let ranked = ranker.rank([connection('b', { upload: 120 }), connection('a', { upload: 110 })], 2000);
    assert.deepEqual(ids(ranked), ['a', 'b']);
    assert.equal(ranked[0].rankSpeed, 50);
    assert.equal(ranked[1].rankSpeed, 60);
    ranked = ranker.rank([connection('a', { upload: 110 }), connection('b', { upload: 2000 })], 3000);
    assert.equal(ranked[0].key, 'b');
    ranker.reset();
    assert.deepEqual(ids(ranker.rank([connection('z'), connection('a'), connection('new', { start: '1970-01-01T00:00:01Z' })],
      2000)), ['new', 'a', 'z']);
    ranker.rank([], 4000);
    assert.equal(ranker.rank([connection('b', { upload: 100000 })], 5000)[0].uploadSpeed, 0);
  });

  run('columns switch at actual 720/1000/1200 vp and honor measured localized labels', (h, l) => {
    assert.deepEqual(l.recordColumns('requests', 719.99, {}), []);
    assert.deepEqual(l.recordColumns('requests', 720, {}).map(c => c.id), ['time', 'target', 'rule', 'exit', 'traffic']);
    assert.deepEqual(l.recordColumns('requests', 1000, {}).map(c => c.id),
      ['time', 'target', 'protocol', 'rule', 'exit', 'download', 'upload']);
    assert.ok(!l.recordColumns('connections', 999.99, {}).some(c => c.id === 'rule'));
    assert.ok(l.recordColumns('connections', 1000, {}).some(c => c.id === 'rule'));
    assert.ok(!l.recordColumns('connections', 1199.99, {}).some(c => c.id === 'duration'));
    const full = l.recordColumns('connections', 1200, { protocol: 113, download: 130, upload: 70 });
    assert.equal(full.find(c => c.id === 'protocol').width, 113);
    assert.equal(full.find(c => c.id === 'download').width, 130);
    assert.equal(full.find(c => c.id === 'upload').width, 88);
    assert.equal(full.at(-1).id, 'duration');
    assert.equal(l.recordColumns('requests', 1000, { download: 150 }).find(c => c.id === 'download').width, 100);
    assert.ok(!l.recordColumns('dns', 999.99, {}).some(c => c.id === 'upstream'));
    assert.equal(l.recordColumns('dns', 1000, {}).at(-1).id, 'upstream');
  });

  run('Prism widths allocate flex, borrow right donors, enforce minimum, scale shrinking and reset', (h, l) => {
    const column = (id, width, flex = 0, resizable = true) =>
      ({ id, width, flex, resizable, numeric: false, descending: false });
    const columns = [column('a', 100), column('b', 0, 2), column('c', 0, 1)];
    assert.deepEqual(l.tableColumnWidths(columns, 400), [100, 200, 100]);
    const resized = l.resizedTableColumns(columns, [100, 200, 100], {}, 0, 180);
    assert.deepEqual(resized, { a: 280, b: 48, c: 72 });
    assert.deepEqual(l.tableColumnWidths(columns, 400, resized), [280, 48, 72]);
    const shrunk = l.tableColumnWidths(columns, 200, resized);
    assert.deepEqual(shrunk, [140, 24, 36]);
    assert.deepEqual(l.resizedTableColumns(columns, [100, 200, 100], {}, 0, -1000), { a: 48, b: 252 });
    const withFixed = [column('a', 100), column('b', 100), column('fixed', 70, 0, false), column('d', 100)];
    assert.deepEqual(l.resizedTableColumns(withFixed, [100, 100, 70, 100], {}, 0, 200), { a: 204, b: 48, d: 48 });
    assert.deepEqual(l.tableColumnWidths(columns, 400, {}), [100, 200, 100]);
    const partial = l.tableColumnWidths(columns, 250, { a: 200 });
    closeTo(partial[0], 200 * 250 / 296);
    closeTo(partial.reduce((a, b) => a + b, 0), 250);
    const unchanged = { a: 120 };
    l.resizedTableColumns(columns, [100, 200, 100], unchanged, 0, 10);
    assert.deepEqual(unchanged, { a: 120 });
  });

  run('preferences independently default malformed fields and discard unrelated/sensitive keys', async h => {
    const p = h.load('features/tools/RecordPreferences.ets');
    const values = h.controls.preferences;
    values.set('diagnostics.requestFeed', 'invalid');
    values.set('diagnostics.grouping', 'host');
    values.set('diagnostics.columnWidths.requests', JSON.stringify({ target: 99, rule: 47, time: '80', domain: 600 }));
    values.set('diagnostics.columnWidths.connections', '{');
    values.set('diagnostics.columnWidths.dns', JSON.stringify({ domain: 160, elapsed: 90, query: 'secret.test' }));
    let snapshot = await p.loadRecordPreferences(h.context);
    assert.equal(snapshot.feed, 'live');
    assert.equal(snapshot.grouping, 'host');
    assert.deepEqual(snapshot.requests, { target: 99 });
    assert.deepEqual(snapshot.connections, {});
    assert.deepEqual(snapshot.dns, { domain: 160, elapsed: 90 });
    values.set('diagnostics.columnWidths.dns', 'null');
    values.set('diagnostics.grouping', false);
    values.set('diagnostics.requestFeed', 'recent');
    snapshot = await p.loadRecordPreferences(h.context);
    assert.equal(snapshot.feed, 'recent');
    assert.equal(snapshot.grouping, 'none');
    assert.deepEqual(snapshot.dns, {});
  });

  run('preference writes serialize, capture caller widths and persist only approved keys', async h => {
    const p = h.load('features/tools/RecordPreferences.ets');
    let release;
    const gate = new Promise(resolve => { release = resolve; });
    const seen = [];
    h.controls.beforePreferenceFlush = async () => {
      seen.push(new Map(h.controls.preferences));
      if (seen.length === 1) await gate;
    };
    const widths = { target: 150, traffic: 90, query: 999 };
    const first = p.saveRecordColumnWidths(h.context, 'requests', widths);
    widths.target = 400;
    const second = p.saveRecordFeed(h.context, 'recent');
    const third = p.saveRecordGrouping(h.context, 'exit');
    await h.flush();
    assert.equal(seen.length, 1);
    assert.equal(h.controls.preferences.has('diagnostics.requestFeed'), false);
    release();
    await Promise.all([first, second, third]);
    assert.equal(seen.length, 3);
    assert.deepEqual(JSON.parse(h.controls.preferences.get('diagnostics.columnWidths.requests')), { target: 150, traffic: 90 });
    assert.equal(h.controls.preferences.get('diagnostics.requestFeed'), 'recent');
    assert.equal(h.controls.preferences.get('diagnostics.grouping'), 'exit');
    assert.deepEqual([...h.controls.preferences.keys()].sort(),
      ['diagnostics.columnWidths.requests', 'diagnostics.grouping', 'diagnostics.requestFeed']);
  });

  run('failed preference flush restores cached value before queued unrelated saves', async h => {
    const p = h.load('features/tools/RecordPreferences.ets');
    h.controls.preferences.set('diagnostics.requestFeed', 'live');
    h.controls.preferenceFlushFailures = 1;
    const failed = p.saveRecordFeed(h.context, 'recent');
    const failure = assert.rejects(failed, { message: 'diagnostics_preferences_failed' });
    const next = p.saveRecordGrouping(h.context, 'rule');
    await failure;
    await next;
    assert.equal(h.controls.preferences.get('diagnostics.requestFeed'), 'live');
    assert.equal(h.controls.preferences.get('diagnostics.grouping'), 'rule');
    assert.equal((await p.loadRecordPreferences(h.context)).feed, 'live');
    h.controls.preferenceGetError = true;
    await assert.rejects(p.loadRecordPreferences(h.context), { message: 'diagnostics_preferences_failed' });
    h.controls.preferenceGetError = false;
    await p.saveRecordFeed(h.context, 'recent');
    assert.equal((await p.loadRecordPreferences(h.context)).feed, 'recent');
  });
}

registerToolsLogicTests(createToolsHarness);

test('log history keeps an anchored reading window, counts matching arrivals and exports only the live window', () => {
  const h = createToolsHarness();
  try {
    const { LogHistory } = h.load('features/tools/LogHistory.ets');
    const history = new LogHistory(5000, record => record.level === 'debug' ? '测试超时' : '测试连接');
    const batch = (start, count) => Array.from({ length: count }, (_, index) => {
      const id = start + index;
      return { id: String(id), time: id, level: id % 2 ? 'debug' : 'info', message: 'Fixture event' };
    });
    history.receive(batch(0, 5000), 'snapshot', true);
    history.setFollowing(false);
    history.window.anchor = '125';
    history.receive(batch(5000, 5000), 'delta', false);
    assert.equal(history.filter('EVENT fixt', 'info').length, 5000);
    assert.equal(history.pending, 2500);
    assert.equal(history.filter('超时 fIxTuRe', '').length, 5000);
    assert.equal(history.pending, 2500);
    assert.equal(history.window.anchor, '125');
    assert.equal(history.window.latest()[0].id, '5000');
    history.receive(batch(10000, 256), 'delta', false);
    assert.equal(history.window.count, 10000);
    assert.equal(history.window.anchor, '256');
    const latest = history.filter('', '')[0];
    history.receive(batch(5256, 5000), 'reset', false);
    assert.equal(history.filter('', '')[0], latest);
    assert.equal(history.pending, 5000);
    history.receive(batch(0, 2), 'snapshot', true);
    assert.equal(history.filter('', '').length, 2);
    assert.equal(history.pending, 0);
    assert.equal(history.window.following, false);
    history.setFollowing(true);
    assert.equal(history.window.anchor, '');
  } finally { h.cleanup(); }
});

test('暂停浏览时显式清空日志，同步清掉暂停窗口并保持暂停状态', () => {
  const h = createToolsHarness();
  try {
    const { LogHistory } = h.load('features/tools/LogHistory.ets');
    const history = new LogHistory(5000, record => record.message);
    const batch = (start, count) => Array.from({ length: count }, (_, index) =>
      ({ id: String(start + index), time: start + index, level: 'info', message: 'Fixture event' }));
    history.receive(batch(0, 10), 'snapshot', true);
    history.setFollowing(false);
    history.receive(batch(10, 5), 'delta', false);
    assert.equal(history.filter('', '').length, 15);
    assert.equal(history.pending, 5);
    history.receive([], 'reset', false);
    assert.equal(history.window.latestCount, 0);
    assert.equal(history.filter('', '').length, 0);
    assert.equal(history.pending, 0);
    assert.equal(history.window.following, false);
    history.receive(batch(20, 2), 'delta', false);
    assert.equal(history.filter('', '').length, 2);
    assert.equal(history.pending, 2);
    history.setFollowing(true);
    assert.equal(history.filter('', '').length, 2);
  } finally { h.cleanup(); }
});

test('满载日志一批只裁去末尾和添加首行，重置中变化的同键记录仍会更新', () => {
  const h = createToolsHarness();
  try {
    const { KeyedListSource } = h.load('components/KeyedListSource.ets');
    const source = new KeyedListSource();
    const [a, b, c, d, e, f] = Array.from('abcdef', key => ({ key }));
    source.replace([d, c, b, a]);
    const notices = [];
    source.registerDataChangeListener({ onDatasetChange(operations) {
      notices.push({ keys: Array.from(source.values(), row => row.key).join(''), operations: plain(operations) });
    } });
    let animations = 0;
    source.replace([f, e, d, c], apply => { ++animations; apply(); }, true);
    assert.equal(animations, 1);
    assert.deepEqual(notices, [
      { keys: 'dc', operations: [{ type: 'delete', index: 2, count: 2 }] },
      { keys: 'fedc', operations: [{ type: 'add', index: 0, count: 2 }] }
    ]);
    assert.strictEqual(source.getData(3), c);
    notices.length = 0;
    const changed = { key: 'e', message: 'updated' };
    source.replace([{ key: 'g' }, f, changed, d], undefined, true);
    assert.strictEqual(source.getData(2), changed);
    assert.ok(notices.some(({ operations }) => operations.some(op => op.type === 'change' && op.index === 2)));
  } finally { h.cleanup(); }
});

test('日志中文搜索、详情快照和单条复制独立于完整实时导出', async () => {
  let exported = '';
  const h = createToolsHarness({
    '@kit.ArkTS': { util: { TextEncoder: class { encodeInto(text) { return Buffer.from(text); } } } },
    '@kit.CoreFileKit': {
      picker: { DocumentSaveOptions: class {}, DocumentViewPicker: class { async save() { return ['fixture']; } } },
      fileIo: { OpenMode: { WRITE_ONLY: 1, TRUNC: 2 }, open: async () => ({ fd: 1 }), close: async () => {},
        fsync: async () => {}, write: async (_fd, text) => { exported += text; return Buffer.byteLength(text); } }
    }
  });
  try {
    const { LogHistory } = h.load('features/tools/LogHistory.ets');
    const { logSummaryLabel, logCopyText } = h.load('features/tools/LogLabels.ets');
    const { exportLogs } = h.load('client/Logs.ets');
    const resources = JSON.parse(fs.readFileSync(path.join(etsDir, '../resources/zh_CN/element/string.json'))).string;
    const labels = new Map(resources.map(item => ['app.string.' + item.name, item.value]));
    const history = new LogHistory(2, record => {
      const label = logSummaryLabel(record);
      return typeof label === 'string' ? label : labels.get(label.name);
    });
    const record = { id: 'first', time: 123456789, level: 'warning', event: 'dial_failed', reason: 'timeout',
      message: 'Connection failed: timeout' };
    history.receive([record], 'snapshot', true);
    const selected = history.filter('超时 TIMEOUT', 'warning')[0];
    history.setFollowing(false);
    for (let i = 0; i < 5; i++) {
      history.receive([{ id: String(i), time: i, level: 'info', message: 'sanitized ' + i }], 'delta', false);
    }
    assert.equal(history.filter('超时', 'warning').length, 0);
    assert.match(logCopyText(selected.record, selected.summary), /\.789 \[warning\] 连接失败 · 超时\nConnection failed: timeout$/);
    assert.equal(await exportLogs(h.context, history.window.latest().map(row => row.record)), true);
    assert.equal(exported, '1970-01-01T00:00:00.003Z [info] sanitized 3\n1970-01-01T00:00:00.004Z [info] sanitized 4\n');

    // 关闭脱敏时已缓存的内核日志，在用户开启脱敏后导出诊断前必须补做脱敏。
    exported = '';
    const { exportDiagnostics, redactLogRecord } = h.load('client/Logs.ets');
    const cachedCore = [{
      id: 'c1', time: 1000, level: 'warning', event: 'dial_failed', tag: 'TCP',
      target: 'www.example.com:443', source: '198.18.0.1:52341', proxy: 'Proxy[HK-01]',
      detail: 'dial tcp 203.0.113.10:443: lookup origin.secret.example via 2001:db8::1',
      message: '[TCP] dial Proxy[HK-01] 198.18.0.1:52341 --> www.example.com:443 error: lookup origin.secret.example via https://u:p@sub.example/path?token=xyz at 20:05:12 203.0.113.10:443 [2001:db8::2]:443 2001:db8::1'
    }];
    const redactedCore = cachedCore.map(redactLogRecord);
    assert.ok(!redactedCore[0].detail.includes('203.0.113.10') && !redactedCore[0].detail.includes('origin.secret.example'));
    assert.ok(!redactedCore[0].detail.includes('2001:db8') && redactedCore[0].source === '…');
    assert.equal(await exportDiagnostics(h.context, ['# ArkClash diagnostics', 'redaction: on'], [], redactedCore, []), true);
    assert.ok(!exported.includes('origin.secret.example') && !exported.includes('sub.example') &&
      !exported.includes('203.0.113.10') && !exported.includes('198.18.0.1') && !exported.includes('2001:db8'), exported);
    assert.ok(exported.includes('lookup …') && exported.includes('https://…') && exported.includes('20:05:12'), exported);
  } finally { h.cleanup(); }
});

test('诊断导出按需拉取核心日志快照并在收到首帧或失败后立即关闭连接', async () => {
  const h = createToolsHarness({ '@kit.ArkTS': {}, '@kit.CoreFileKit': {} });
  try {
    const { fetchDiagnosticLogSnapshot } = h.load('client/Logs.ets');
    const pending = fetchDiagnosticLogSnapshot(h.context.filesDir, 'boot-a', 500);
    await h.flush();
    const first = h.sockets.at(-1);
    assert.ok(first.address.includes('/arkclash/diagnostics/logs?expectedBootId=boot-a'));
    first.open();
    first.emit(toolFrame('logs', 'snapshot', 1, {
      logs: [{ id: 'l1', time: 1700000000000, level: 'error', message: 'Start DNS server(UDP) error: address already in use' }]
    }));
    const logs = await pending;
    assert.equal(logs.length, 1);
    assert.equal(logs[0].message, 'Start DNS server(UDP) error: address already in use');
    assert.equal(first.closed, true);

    const failing = fetchDiagnosticLogSnapshot(h.context.filesDir, 'boot-a', 500);
    await h.flush();
    const second = h.sockets.at(-1);
    second.error('refused');
    assert.deepEqual(await failing, []);
    assert.equal(second.closed, true);

    assert.deepEqual(await fetchDiagnosticLogSnapshot(h.context.filesDir, '', 500), []);
  } finally { h.cleanup(); }
});

test('诊断头记录安装包变体、签名类型、分发方式与设备 ABI', async () => {
  let deviceTypes = ['phone', 'tablet'];
  let provisionType = 'debug';
  let distributionType = 'none';
  const h = createToolsHarness({
    '@kit.AbilityKit': {
      bundleManager: {
        BundleFlag: { GET_BUNDLE_INFO_WITH_APPLICATION: 1, GET_BUNDLE_INFO_WITH_HAP_MODULE: 2 },
        getBundleInfoForSelf: async flags => {
          assert.equal(flags, 3);
          return {
            versionName: '0.6.9',
            versionCode: 6009,
            appInfo: { appProvisionType: provisionType, appDistributionType: distributionType },
            hapModulesInfo: [{ name: 'entry', deviceTypes }]
          };
        }
      }
    },
    '@kit.BasicServicesKit': {
      deviceInfo: { osFullName: 'OpenHarmony-7.0.0.111', sdkApiVersion: 26, abiList: 'arm64-v8a' }
    },
    '@kit.ArkTS': { process: { pid: 1 } },
    '@kit.CoreFileKit': { fileIo: { access: async () => false } }
  });
  try {
    const { diagnosticHeader } = h.load('client/Logs.ets');
    const state = {
      hostState: 'running', coreReady: true, forward: 'running', vpnCreated: true, tunAttached: true,
      coreVersion: 'mihomo', captureLogs: true, logLevel: 'info'
    };
    const phoneHeader = await diagnosticHeader(h.context, state);
    assert.ok(phoneHeader.includes('app: 0.6.9 (6009)'), phoneHeader.join('\n'));
    assert.ok(phoneHeader.includes('package: default signing=debug distribution=none'), phoneHeader.join('\n'));
    assert.ok(phoneHeader.includes('os: OpenHarmony-7.0.0.111 (api 26) abi=arm64-v8a'), phoneHeader.join('\n'));

    deviceTypes = ['tablet', '2in1'];
    provisionType = 'release';
    distributionType = 'app_gallery';
    const tabletHeader = await diagnosticHeader(h.context, state);
    assert.ok(tabletHeader.includes('package: tablet-pc signing=release distribution=app_gallery'), tabletHeader.join('\n'));
  } finally { h.cleanup(); }
});

test('日志结构化搜索、多等级筛选、24小时时钟与清空接口', async () => {
  const h = createToolsHarness({ '@kit.ArkTS': {}, '@kit.CoreFileKit': {} });
  try {
    const { LogHistory } = h.load('features/tools/LogHistory.ets');
    const { logClock, logHasRoute, logHasDns, logSummaryLabel } = h.load('features/tools/LogLabels.ets');
    const { clearDiagnosticLogs } = h.load('client/Logs.ets');
    const history = new LogHistory(5000, record => {
      const label = logSummaryLabel(record);
      return typeof label === 'string' ? label : label.name;
    });
    const route = {
      id: 'r1', time: new Date(2026, 10, 26, 19, 5, 9).getTime(), level: 'info', event: 'route_selected',
      tag: 'TCP', target: 'www.example.com:443', rule: 'DOMAIN-SUFFIX(example.com)', proxy: 'Proxy[HK-01]',
      source: '198.18.0.1:54321', message: '[TCP] 198.18.0.1:54321 --> www.example.com:443 match DOMAIN-SUFFIX(example.com) using Proxy[HK-01]'
    };
    const dns = {
      id: 'd1', time: new Date(2026, 10, 26, 7, 4, 3).getTime(), level: 'debug', event: 'dns_answer',
      tag: 'DNS', target: 'api.example.com', detail: '[93.184.216.34] · 1.1.1.1:53',
      message: '[DNS] api.example.com --> [93.184.216.34] from 1.1.1.1:53'
    };
    const warn = {
      id: 'w1', time: new Date(2026, 10, 26, 20, 0, 1).getTime(), level: 'warning', event: 'component',
      tag: 'TUN', message: 'disabled TUN TCP & UDP GRO'
    };
    history.receive([route, dns, warn], 'snapshot', true);
    assert.equal(logClock(route.time), '19:05:09');
    assert.equal(logClock(dns.time), '07:04:03');
    assert.equal(logHasRoute(route), true);
    assert.equal(logHasDns(dns), true);
    assert.equal(logHasRoute(warn), false);
    assert.equal(history.filter('hk-01 domain-suffix', []).length, 1);
    assert.equal(history.filter('', ['info', 'warning']).length, 2);
    assert.deepEqual(history.levelCounts(), { info: 1, debug: 1, warning: 1 });
    assert.equal(history.filter('gro', ['warning'])[0].summary, 'disabled TUN TCP & UDP GRO');
    h.controls.http = async (url, options) => {
      assert.match(url, /\/arkclash\/diagnostics\/logs\/clear$/);
      assert.deepEqual(JSON.parse(options.extraData), { expectedBootId: 'boot-a' });
      return { responseCode: 204, result: '' };
    };
    await clearDiagnosticLogs(h.context.filesDir, 'boot-a');
  } finally { h.cleanup(); }
});

test('日志流损坏时保留已有记录，显式重连后接受新的快照', async () => {
  const h = createToolsHarness({ '@kit.ArkTS': {}, '@kit.CoreFileKit': {} });
  const { logStream } = h.load('client/Logs.ets');
  const { LogHistory } = h.load('features/tools/LogHistory.ets');
  const history = new LogHistory(5000, record => record.message);
  let state;
  const socket = logStream('boot-a', frame => history.receive(frame.logs, frame.kind, frame.kind === 'snapshot'),
    next => { state = next; });
  const record = { id: 'before', time: 10, level: 'info', message: 'safe' };
  try {
    socket.start(h.context.filesDir);
    await h.flush();
    const first = h.sockets.at(-1);
    first.open();
    first.emit(toolFrame('logs', 'snapshot', 1, { logs: [record] }));
    first.emit(toolFrame('logs', 'delta', 2, { logs: [null] }));
    assert.equal(state, 'failed');
    assert.equal(history.window.latest()[0].id, 'before');
    socket.stop();
    socket.start(h.context.filesDir);
    await h.flush();
    const next = h.sockets.at(-1);
    next.open();
    next.emit(toolFrame('logs', 'snapshot', 1, { sessionId: 'session-b', logs: [{ ...record, id: 'after' }] }));
    assert.equal(state, 'open');
    assert.deepEqual(Array.from(history.window.latest(), row => row.id), ['after']);
  } finally { socket.stop(); h.cleanup(); }
});

test('store速度只用sampledAt，空delta归零，重连同ID的大累计量不得跨断流计算', async () => toolsCase(async h => {
  const { store, socket } = await onlineTools(h, 'connections', { live: [toolConnection('active')] });
  store.select('active');
  assert.equal(store.selected.uploadSpeed, 0);
  socket.emit(toolFrame('connections', 'delta', 2, { traffic: [{ id: 'active', upload: 1000, download: 2000 }] }));
  assert.equal(store.selected.uploadSpeed, 1000);
  assert.equal(store.selected.downloadSpeed, 2000);
  socket.emit(toolFrame('connections', 'delta', 3));
  assert.equal(store.selected.uploadSpeed, 0);
  assert.equal(store.selected.downloadSpeed, 0);
  socket.disconnect();
  assert.equal(store.selected, undefined);
  assert.equal(store.totalRecords, 0);
  await h.advance(2000);
  const next = h.sockets.at(-1);
  next.open();
  next.emit(toolFrame('connections', 'snapshot', 1, {
    sessionId: 'session-b', sampledAt: Date.parse('2026-01-01T00:10:00Z'),
    live: [toolConnection('active', { upload: 1000000, download: 2000000 })]
  }));
  assert.equal(store.selected.uploadSpeed, 0);
  assert.equal(store.selected.downloadSpeed, 0);
  store.setFeed('recent');
  await h.flush();
  assert.equal(store.totalRecords, 0, 'reconnected baseline must never become a recent request');
}));

test('旧代次close响应不能覆盖新代次pending动作或通知，clearCache隐藏后无迟到Toast', async () => toolsCase(async h => {
  const { store } = await onlineTools(h);
  const firstGate = deferredTools();
  h.controls.actionGate = firstGate.promise;
  const oldAction = store.closeAll();
  await h.flush();
  store.setConnection(true, 'boot-a', 2, true);
  await h.flush();
  h.sockets.at(-1).open();
  h.sockets.at(-1).emit(toolFrame('connections', 'snapshot', 1, { configRevision: 2, sessionId: 'session-b' }));
  const secondGate = deferredTools();
  h.controls.actionGate = secondGate.promise;
  const newAction = store.closeAll();
  await h.flush();
  firstGate.resolve();
  await oldAction;
  assert.equal(store.notice, '');
  assert.equal(store.actionPending, true);
  secondGate.resolve();
  await newAction;
  assert.equal(store.notice, 'closed');
  assert.equal(store.actionPending, false);
  assert.equal(h.requests[0].body.expectedConfigRevision, 1);
  assert.equal(h.requests[1].body.expectedConfigRevision, 2);
  const dnsStore = (await onlineTools(h, 'dns')).store;
  const dnsGate = deferredTools();
  h.controls.actionGate = dnsGate.promise;
  const clear = dnsStore.clearCache();
  await h.flush();
  dnsStore.setVisible(false);
  dnsGate.resolve();
  await clear;
  assert.equal(dnsStore.notice, '');
  assert.equal(dnsStore.actionPending, false);
}));

test('DiagnosticStats 只在可见且核心就绪时订阅统计流，隐藏断开、代次变更归零且拒绝非法帧', async () => toolsCase(async h => {
  const { DiagnosticStats, parseDiagnosticStats } = h.load('client/Diagnostics.ets');
  const counts = (live, recent, dns, extra = {}) =>
    ({ live, recent, dns, opened: recent, failed: 0, queried: dns, dnsCached: 0, ...extra });
  const frame = (bootId, configRevision, live, recent, dns, extra) =>
    ({ type: 'stats', bootId, configRevision, ...counts(live, recent, dns, extra) });
  assert.throws(() => parseDiagnosticStats('{"type":"connections"}', { bootId: 'boot-a', configRevision: 1 }),
    /diagnostics_invalid_data/);
  for (const bad of [frame('boot-a', 1, -1, 0, 0), frame('boot-b', 1, 0, 0, 0),
    frame('boot-a', 1, 0, 0, 0, { failed: -1 }), frame('boot-a', 1, 0, 0, 0, { queried: undefined })]) {
    assert.throws(() => parseDiagnosticStats(JSON.stringify(bad), { bootId: 'boot-a', configRevision: 1 }),
      /diagnostics_invalid_data/);
  }

  const stats = h.track(new DiagnosticStats());
  stats.observe(h.context.filesDir, false, true, 'boot-a', 1);
  stats.observe(h.context.filesDir, true, false, 'boot-a', 1);
  await h.flush();
  assert.equal(h.sockets.length, 0);

  stats.observe(h.context.filesDir, true, true, 'boot-a', 1);
  await h.flush();
  assert.equal(h.sockets.length, 1);
  const first = h.sockets[0];
  assert.ok(first.address.includes('/arkclash/diagnostics/stats?expectedBootId=boot-a&expectedConfigRevision=1'));
  const staleEmit = first.capture('message');
  first.open();
  first.emit(frame('boot-a', 1, 3, 12, 25, { failed: 2, dnsCached: 18 }));
  assert.equal(stats.synced, true);
  assert.equal(stats.failed, 2);
  assert.equal(stats.dnsCached, 18);
  // 首帧只对齐基线；之后每次采样记录新增量，没有新帧的周期记 0。
  stats.sample();
  first.emit(frame('boot-a', 1, 3, 15, 26));
  stats.sample();
  stats.sample();
  assert.deepEqual(Array.from(stats.requestTrend), [0, 3, 0]);
  assert.deepEqual(Array.from(stats.dnsTrend), [0, 1, 0]);
  first.emit(frame('boot-a', 1, 3, 12, 25));
  assert.equal(stats.live, 3);
  assert.equal(stats.recent, 12);
  assert.equal(stats.dns, 25);

  // 隐藏立即停流并取消重试，但保留最近显示数值避免切页闪回 0。
  stats.observe(h.context.filesDir, false, true, 'boot-a', 1);
  assert.equal(first.closed, true);
  assert.equal(stats.live, 3);
  assert.equal(stats.recent, 12);
  assert.equal(stats.dns, 25);
  assert.equal(h.timers.size, 0);
  stats.sample();
  assert.equal(stats.requestTrend.length, 3);

  // 重新显示时按同一代次重连并接受刷新；旧 socket 回调无效。
  stats.observe(h.context.filesDir, true, true, 'boot-a', 1);
  await h.flush();
  assert.equal(h.sockets.length, 2);
  staleEmit(undefined, JSON.stringify(frame('boot-a', 1, 99, 99, 99)));
  assert.equal(stats.live, 3);
  const second = h.sockets[1];
  second.open();
  second.emit(frame('boot-a', 1, 4, 15, 30, { opened: 500 }));
  // 离页期间的增量不能在回来时画成尖峰。
  stats.sample();
  assert.deepEqual(Array.from(stats.requestTrend), [0, 3, 0, 0]);
  assert.equal(stats.live, 4);
  assert.equal(stats.recent, 15);
  assert.equal(stats.dns, 30);

  // 配置代次变更时清零旧计数并切到新流。
  stats.observe(h.context.filesDir, true, true, 'boot-a', 2);
  assert.equal(second.closed, true);
  assert.equal(stats.live, 0);
  assert.equal(stats.recent, 0);
  assert.equal(stats.dns, 0);
  assert.equal(stats.requestTrend.length, 0);
  assert.equal(stats.synced, false);
  await h.flush();
  const third = h.sockets[2];
  assert.ok(third.address.includes('expectedConfigRevision=2'));
  third.open();
  third.emit('{broken');
  assert.equal(stats.streamState, 'failed');
  assert.equal(third.closed, true);
  assert.equal(h.timers.size, 0);
}));

test('TrafficUsage 按本地日期汇总七天，先显示缓存，内核就绪才订阅推送，页面隐藏即退订', async () => {
  const files = new Map();
  const h = createToolsHarness({ '@kit.CoreFileKit': { fileIo: {
    access: async path => files.has(path), readText: async path => files.get(path) } } });
  try {
    const { TrafficUsage, dailyTrafficUsage, parseTrafficUsage } = h.load('client/TrafficUsage.ets');
    // 夹具时钟停在 2026-01-01T00:00:00Z，桶按本地时间构造，结果与时区无关。
    const now = Date.parse('2026-01-01T00:00:00Z');
    const local = new Date(now);
    const bucket = (back, hour, upload, download) => ({
      hour: Math.ceil(new Date(local.getFullYear(), local.getMonth(), local.getDate() - back, hour).getTime() / 3600000),
      upload, download });
    const hours = [bucket(7, 12, 1000, 1000), bucket(6, 12, 1, 2), bucket(1, 22, 10, 0), bucket(0, 1, 100, 20),
      bucket(0, 2, 0, 3)];
    assert.deepEqual(Array.from(dailyTrafficUsage(hours, now)), [3, 0, 0, 0, 0, 10, 123]);
    for (const bad of ['{broken', '{"version":2,"hours":[]}', '{"version":1,"hours":null}',
      '{"version":1,"hours":[{"hour":1,"upload":-1,"download":0}]}']) {
      assert.throws(() => parseTrafficUsage(bad));
    }

    const usage = h.track(new TrafficUsage());
    usage.observe(h.context.filesDir, true, false, '');
    await h.flush();
    assert.deepEqual(Array.from(usage.days), [0, 0, 0, 0, 0, 0, 0], '没有缓存文件时按零用量显示');
    assert.equal(h.sockets.length, 0);
    files.set(`${h.context.filesDir}/traffic-usage.json`, JSON.stringify({ version: 1, hours }));
    usage.observe(h.context.filesDir, true, false, '');
    await h.flush();
    assert.equal(usage.days[6], 123);

    usage.observe(h.context.filesDir, true, true, 'boot-a');
    await h.flush();
    assert.equal(h.sockets.length, 1);
    const socket = h.sockets[0];
    assert.ok(socket.address.endsWith('/arkclash/usage'));
    socket.open();
    socket.emit({ type: 'usage', version: 1, hours: [bucket(0, 3, 400, 100)] });
    assert.equal(usage.days[6], 500);
    usage.observe(h.context.filesDir, false, true, 'boot-a');
    assert.equal(socket.closed, true);
    assert.equal(usage.days[6], 500);
    assert.equal(h.timers.size, 0);

    usage.observe(h.context.filesDir, true, true, 'boot-b');
    await h.flush();
    h.sockets[1].open();
    h.sockets[1].emit('{broken');
    assert.equal(h.sockets[1].closed, true);
  } finally { await h.cleanup(); }
});

test('仪表盘跳入连接页指定 initialFeed 不被异步偏好覆盖，普通打开仍恢复上次偏好', async () => toolsCase(async h => {
  h.controls.preferences.set('diagnostics.requestFeed', 'live');
  h.controls.preferences.set('diagnostics.grouping', 'rule');
  const gate = deferredTools();
  h.controls.preferenceGetGate = gate.promise;
  const { ConnectionRecordsStore } = h.load('features/tools/RecordStores.ets');
  const store = h.track(new ConnectionRecordsStore());
  store.setConnection(true, 'boot-a', 1, true);
  store.setVisible(true);
  const loading = store.load(h.context, 'recent', true);
  await h.flush();
  assert.equal(store.feed, 'recent');
  gate.resolve();
  await loading;
  assert.equal(store.feed, 'recent', '异步偏好不得覆写仪表盘指定的 initialFeed');
  assert.equal(store.grouping, 'rule', '其余偏好（如分组）仍正常恢复');

  // 页面保活重入（preserveFeed=true）不退回旧偏好。
  h.controls.preferenceGetGate = undefined;
  await store.load(h.context, undefined, true);
  assert.equal(store.feed, 'recent');

  // 从工具页普通打开（无 initialFeed、preserveFeed=false）恢复已保存偏好。
  await store.load(h.context);
  assert.equal(store.feed, 'live');
}));

test('应用访问控制存储兼容旧黑名单迁移、独立保存双名单并拒绝空白名单与超限写入', async () => toolsCase(async h => {
  const {
    MAX_VPN_EXCLUDED_APPS, MAX_VPN_TRUSTED_APPS, VpnNetworkSettings, vpnAccessEffectiveEqual
  } = h.load('shared/VpnNetwork.ets');
  const {
    clearVpnNetworkSettingsCache, peekVpnNetworkSettings, readVpnNetworkSettings, saveVpnNetworkSettings
  } = h.load('client/VpnNetworkSettings.ets');
  const own = 'com.vodstudio.arkclash';
  const ctx = { ...h.context, applicationInfo: { name: own } };

  // 1. 旧版非空黑名单（无 appAccessMode）自动迁移为 blocked；空旧配置自动迁移为 off。
  h.controls.preferences.set('settings', JSON.stringify({
    stack: 'gvisor', mtu: 1500, ipv6: false, dnsHijacking: true,
    excludedApplications: ['com.tencent.wechat', own, 'com.tencent.wechat']
  }));
  const migrated = await readVpnNetworkSettings(ctx);
  assert.equal(migrated.appAccessMode, 'blocked');
  assert.deepEqual(migrated.excludedApplications, ['com.tencent.wechat']);
  assert.deepEqual(migrated.trustedApplications, []);
  assert.equal(peekVpnNetworkSettings().appAccessMode, 'blocked');

  h.controls.preferences.set('settings', JSON.stringify({
    stack: 'gvisor', mtu: 1500, excludedApplications: []
  }));
  const migratedOff = await readVpnNetworkSettings(ctx);
  assert.equal(migratedOff.appAccessMode, 'off');

  // 2. 切换模式独立保存两份名单；空白名单（或仅含自身）禁止保存为 trusted。
  const invalidTrusted = new VpnNetworkSettings();
  invalidTrusted.appAccessMode = 'trusted';
  invalidTrusted.excludedApplications = ['com.tencent.wechat'];
  invalidTrusted.trustedApplications = [own];
  await assert.rejects(() => saveVpnNetworkSettings(ctx, invalidTrusted), /empty_trusted_apps/);
  assert.equal(peekVpnNetworkSettings().appAccessMode, 'off', '校验失败不得污染缓存');

  const trusted = new VpnNetworkSettings();
  trusted.appAccessMode = 'trusted';
  trusted.excludedApplications = ['com.tencent.wechat', 'com.alipay.mobile.client'];
  trusted.trustedApplications = ['com.huawei.hmos.browser', own, 'com.droi.tong'];
  await saveVpnNetworkSettings(ctx, trusted);
  const reread = await readVpnNetworkSettings(ctx);
  assert.equal(reread.appAccessMode, 'trusted');
  assert.deepEqual(reread.excludedApplications, ['com.tencent.wechat', 'com.alipay.mobile.client']);
  assert.deepEqual(reread.trustedApplications, ['com.huawei.hmos.browser', 'com.droi.tong']);

  // 切到 off 后两份名单继续保留。
  const turnedOff = reread.copy();
  turnedOff.appAccessMode = 'off';
  await saveVpnNetworkSettings(ctx, turnedOff);
  const rereadOff = await readVpnNetworkSettings(ctx);
  assert.equal(rereadOff.appAccessMode, 'off');
  assert.deepEqual(rereadOff.excludedApplications, ['com.tencent.wechat', 'com.alipay.mobile.client']);
  assert.deepEqual(rereadOff.trustedApplications, ['com.huawei.hmos.browser', 'com.droi.tong']);

  // 3. 超过系统上限（黑名单 255、白名单 256）直接报错不静默截断。
  const overflowBlocked = new VpnNetworkSettings();
  overflowBlocked.appAccessMode = 'blocked';
  overflowBlocked.excludedApplications = Array.from({ length: MAX_VPN_EXCLUDED_APPS + 1 }, (_u, i) => `com.example.b${i}`);
  await assert.rejects(() => saveVpnNetworkSettings(ctx, overflowBlocked), /too_many_apps/);

  const overflowTrusted = new VpnNetworkSettings();
  overflowTrusted.appAccessMode = 'trusted';
  overflowTrusted.trustedApplications = Array.from({ length: MAX_VPN_TRUSTED_APPS + 1 }, (_u, i) => `com.example.t${i}`);
  await assert.rejects(() => saveVpnNetworkSettings(ctx, overflowTrusted), /too_many_apps/);

  // 4. flush 失败回滚偏好且不覆盖缓存，clearVpnNetworkSettingsCache 正确清空。
  h.controls.preferenceFlushError = true;
  const failing = rereadOff.copy();
  failing.appAccessMode = 'blocked';
  await assert.rejects(() => saveVpnNetworkSettings(ctx, failing), /flush failure/);
  h.controls.preferenceFlushError = false;
  assert.equal(peekVpnNetworkSettings().appAccessMode, 'off');
  clearVpnNetworkSettingsCache();
  assert.equal(peekVpnNetworkSettings(), undefined);

  // 5. vpnAccessEffectiveEqual 仅对生效模式与生效名单敏感。
  const base = reread.copy(); // trusted: [browser, droi]
  const inactiveEdit = base.copy();
  inactiveEdit.excludedApplications = ['com.jd.hm.mall'];
  assert.equal(vpnAccessEffectiveEqual(base, inactiveEdit), true);
  const activeEdit = base.copy();
  activeEdit.trustedApplications = ['com.huawei.hmos.browser'];
  assert.equal(vpnAccessEffectiveEqual(base, activeEdit), false);
  const offA = rereadOff.copy();
  const offB = rereadOff.copy();
  offB.excludedApplications = [];
  offB.trustedApplications = [];
  assert.equal(vpnAccessEffectiveEqual(offA, offB), true);
}));

test('应用访问控制草稿支持目录搜索、进入置顶不跳行、可见全选与 bm dump -a 导入导出', async () => toolsCase(async h => {
  const {
    isValidBundleName, MAX_VPN_EXCLUDED_APPS, parseBundleImportText, VpnNetworkSettings
  } = h.load('shared/VpnNetwork.ets');
  const { ACCESS_CONTROL_CATALOG } = h.load('features/tools/AccessControlCatalog.ets');
  const { AccessControlDraft } = h.load('features/tools/AccessControlLogic.ets');
  const own = 'com.vodstudio.arkclash';

  // 内置目录所有包名均须合法且无重复。
  const seen = new Set();
  for (const entry of ACCESS_CONTROL_CATALOG) {
    assert.equal(isValidBundleName(entry.bundleName), true, `invalid catalog bundle ${entry.bundleName}`);
    assert.equal(seen.has(entry.bundleName), false, `duplicate catalog bundle ${entry.bundleName}`);
    seen.add(entry.bundleName);
  }

  // 进入页已选置顶，且编辑途中取消勾选不跳行。
  const initial = new VpnNetworkSettings();
  initial.appAccessMode = 'blocked';
  initial.excludedApplications = ['com.custom.bankapp', 'yylx.danmaku.bili'];
  initial.trustedApplications = ['com.huawei.hmos.browser'];
  const draft = new AccessControlDraft(initial);
  // entries() 还含「添加应用」、分组标题和空结果行，这里只比对应用行。
  const appRows = (query, category, chinese) =>
    draft.entries(query, category, chinese).filter(entry => entry.kind === 'app');
  const firstOrder = appRows('', 'all', true).map(row => row.bundleName);
  assert.equal(firstOrder[0], 'com.custom.bankapp');
  assert.equal(firstOrder[1], 'yylx.danmaku.bili');
  assert.equal(draft.toggle('yylx.danmaku.bili'), '');
  const afterToggle = appRows('', 'all', true).map(row => row.bundleName);
  assert.deepEqual(afterToggle, firstOrder, '勾选或取消勾选不得让行跳动');
  assert.equal(draft.isDirty(), true);
  assert.equal(draft.effectiveChanged(), true);

  // 分类筛选与多词搜索（支持中文名、英文名、拼音关键词与包名）。
  const containerRows = appRows('', 'container', true);
  assert.deepEqual(containerRows.map(r => r.bundleName), ['com.droi.tong', 'com.easy.hmos.abroad']);
  assert.equal(containerRows.every(r => r.containerNote), true);
  assert.deepEqual(appRows('zhuoyitong droi', 'all', true).map(r => r.bundleName), ['com.droi.tong']);
  assert.deepEqual(appRows('wechat', 'all', false).map(r => r.bundleName), ['com.tencent.wechat']);

  // 可见项全选与取消全选仅作用于当前可见项，保留隐藏项选择。
  assert.equal(draft.toggleVisible(['com.droi.tong', 'com.easy.hmos.abroad']), '');
  assert.equal(draft.isSelected('com.custom.bankapp'), true, '隐藏的自定义项选择状态必须保持');
  assert.equal(draft.isSelected('com.droi.tong'), true);
  assert.equal(draft.isSelected('com.easy.hmos.abroad'), true);
  assert.equal(draft.toggleVisible(['com.droi.tong', 'com.easy.hmos.abroad']), '');
  assert.equal(draft.isSelected('com.droi.tong'), false);
  assert.equal(draft.isSelected('com.custom.bankapp'), true);

  // 切到白名单不清空黑名单，且允许独立导入与导出。
  draft.setMode('trusted');
  assert.deepEqual(draft.trusted, ['com.huawei.hmos.browser']);
  assert.deepEqual(draft.excluded, ['com.custom.bankapp']);

  // 解析 hdc shell bm dump -a 原始输出，自动跳过表头与自身包名。
  const bmOutput = [
    'ID: 100:',
    '\tcom.huawei.hmos.browser',
    '\tcom.droi.tong',
    `\t${own}`,
    '\tcom.custom.tool',
    '\t# 注释行',
    '\tbad-token'
  ].join('\n');
  const parsed = parseBundleImportText(bmOutput, own);
  assert.deepEqual(parsed.valid, ['com.huawei.hmos.browser', 'com.droi.tong', 'com.custom.tool']);
  assert.deepEqual(parsed.invalid, ['bad-token']);
  assert.equal(parsed.skippedOwn, true);

  // 全无效输入报错且不清空原有名单。
  const badOutcome = draft.applyImport('not_a_bundle\n123', own, true);
  assert.equal(badOutcome.ok, false);
  assert.equal(badOutcome.error, 'invalid_bundle_name');
  assert.deepEqual(draft.trusted, ['com.huawei.hmos.browser']);

  // 仅包含自身包名给出明确提示且不清空名单。
  const ownOutcome = draft.applyImport(own, own, true);
  assert.equal(ownOutcome.ok, false);
  assert.equal(ownOutcome.error, 'own_bundle_only');
  assert.deepEqual(draft.trusted, ['com.huawei.hmos.browser']);

  // 追加合并导入并导出。
  const okOutcome = draft.applyImport(bmOutput, own, false);
  assert.equal(okOutcome.ok, true);
  assert.equal(okOutcome.addedCount, 2);
  assert.equal(okOutcome.invalidCount, 1);
  assert.equal(okOutcome.skippedOwn, true);
  assert.equal(draft.exportText(), 'com.huawei.hmos.browser\ncom.droi.tong\ncom.custom.tool');

  // 白名单清空后不拦截保存，按关闭保存且名单保留。
  draft.clearActive();
  assert.equal(draft.validationError(), '');
  assert.equal(draft.emptiesToOff(), true);
  assert.equal(draft.toSettings().appAccessMode, 'off');

  // 切换回黑名单时原黑名单未丢，且超限时整体拒绝不部分写入。
  draft.setMode('blocked');
  assert.deepEqual(draft.excluded, ['com.custom.bankapp']);
  const many = Array.from({ length: MAX_VPN_EXCLUDED_APPS }, (_u, i) => `com.example.limit${i}`).join('\n');
  const overflowOutcome = draft.applyImport(many, own, false);
  assert.equal(overflowOutcome.ok, false);
  assert.equal(overflowOutcome.error, 'too_many_apps');
  assert.deepEqual(draft.excluded, ['com.custom.bankapp']);
}));

test('工具一级页设置搜索索引按关键词命中并精确拆分高亮片段', async () => toolsCase(async h => {
  const { buildToolSearchIndex, filterToolSearchItems, splitToolHighlight } =
    h.load('features/tools/ToolSearchIndex.ets');
  const items = buildToolSearchIndex();
  assert.ok(items.length >= 30);
  const timeoutHits = filterToolSearchItems(items, '超时', item => item.id, () => '');
  assert.ok(timeoutHits.some(item => item.id === 'speed_timeout'));
  const webdavHits = filterToolSearchItems(items, 'webdav', item => item.id, () => '');
  assert.ok(webdavHits.some(item => item.id === 'backup_webdav'));
  assert.deepEqual(filterToolSearchItems(items, '   ', item => item.id, () => ''), []);
  assert.deepEqual(splitToolHighlight('测速超时', '超时'), [
    { text: '测速', highlighted: false },
    { text: '超时', highlighted: true }
  ]);
  assert.deepEqual(splitToolHighlight('Fake-IP', 'fake'), [
    { text: 'Fake', highlighted: true },
    { text: '-IP', highlighted: false }
  ]);
  assert.deepEqual(splitToolHighlight('端口', '不存在'), [
    { text: '端口', highlighted: false }
  ]);
}));

test('DiagnosticStats 多消费方共享同一条统计流，全部退出后才断开', async () => toolsCase(async h => {
  const { DiagnosticStats } = h.load('client/Diagnostics.ets');
  const stats = new DiagnosticStats();
  stats.observe(h.context.filesDir, true, true, 'boot-a', 1, 'dashboard');
  await h.flush();
  assert.equal(h.sockets.length, 1);
  const socket = h.sockets[0];
  socket.open();
  socket.emit({
    type: 'stats', bootId: 'boot-a', configRevision: 1,
    live: 31, recent: 50, dns: 20, opened: 60, failed: 2, queried: 40, dnsCached: 10
  });
  assert.equal(stats.live, 31);
  assert.equal(stats.failed, 2);

  // 工具页接手后，仪表盘隐藏不会提前关闭流。
  stats.observe(h.context.filesDir, true, true, 'boot-a', 1, 'tools');
  stats.observe(h.context.filesDir, false, true, 'boot-a', 1, 'dashboard');
  await h.flush();
  assert.equal(socket.closed, false);
  assert.equal(h.sockets.length, 1);

  // 工具页也离开后，流才关闭。
  stats.stop('tools');
  await h.flush();
  assert.equal(socket.closed, true);
}));

test('记录模块支持只看代理/直连/失败筛选、域名规则建议与实时暂停攒新连接', async () => toolsCase(async h => {
  const {
    connectionExitKind, filterConnections, recordDomainSuggestion
  } = h.load('features/tools/RecordLogic.ets');
  const { ConnectionRecordsStore } = h.load('features/tools/RecordStores.ets');

  assert.equal(recordDomainSuggestion('www.youtube.com'), 'youtube.com');
  assert.equal(recordDomainSuggestion('api.v2.github.com:443'), 'github.com');
  assert.equal(recordDomainSuggestion('1.1.1.1'), '1.1.1.1');

  const mkConn = (id, host, chains, rule = 'MATCH', error = '') => ({
    id, start: '2026-04-01T10:00:00Z',
    metadata: {
      network: 'tcp', type: 'TUN', sourceIP: '198.18.0.1', sourcePort: '1234',
      destinationIP: '1.1.1.1', destinationPort: '443', host, dnsMode: 'fake-ip',
      remoteDestination: '', sourceIPASN: '', destinationIPASN: '', specialProxy: '',
      specialRules: '', sniffHost: '', sourceGeoIP: [], destinationGeoIP: []
    },
    chains, providerChains: [], rule, rulePayload: '', upload: 100, download: 500, error
  });
  const mkView = (c) => ({ key: c.id, connection: c, uploadSpeed: 0, downloadSpeed: 0, rankSpeed: 0, duration: 1000 });

  const cProxy = mkConn('1', 'www.youtube.com', ['东京 02', '节点选择']);
  const cDirect = mkConn('2', 'www.bilibili.com', ['DIRECT']);
  const cReject = mkConn('3', 'ads.example.net', ['REJECT'], 'RULE-SET');
  const cDialFail = mkConn('4', 'api.openai.com', ['日本 JP2', '节点选择'], 'RULE-SET', 'dial tcp: i/o timeout');
  assert.equal(connectionExitKind(cProxy), 'proxy');
  assert.equal(connectionExitKind(cDirect), 'direct');
  assert.equal(connectionExitKind(cReject), 'reject');

  const all = [mkView(cProxy), mkView(cDirect), mkView(cReject), mkView(cDialFail)];
  assert.deepEqual(filterConnections(all, '', { route: ['proxy'] }).map(r => r.key), ['1', '4']);
  assert.deepEqual(filterConnections(all, '', { route: ['direct'] }).map(r => r.key), ['2']);
  // 「只看失败」只认拨号失败，规则拒绝不算，和工具页「N 个失败」同一口径。
  assert.deepEqual(filterConnections(all, '', { status: ['failed'] }).map(r => r.key), ['4']);
  assert.deepEqual(filterConnections(all, 'timeout', {}).map(r => r.key), ['4']);

  const store = h.track(new ConnectionRecordsStore());
  store.setConnection(true, 'boot-a', 1, true);
  store.setVisible(true);
  await store.load(h.context, 'live', true);
  await h.flush();
  const socket = h.sockets[0];
  socket.open();
  socket.emit({
    type: 'connections', kind: 'snapshot', bootId: 'boot-a', configRevision: 1,
    sessionId: 's1', seq: 1, sampledAt: 1000, dropped: 0, evicted: 0,
    live: [cProxy], recent: [cProxy, cReject], opened: [], traffic: [], closed: []
  });
  assert.equal(store.visibleRecords, 1);

  // 实时暂停后新到达的连接攒进 pendingLive，拨号失败记录只进请求历史、不进 live 也不增加 pendingLive。
  store.setLivePaused(true);
  socket.emit({
    type: 'connections', kind: 'delta', bootId: 'boot-a', configRevision: 1,
    sessionId: 's1', seq: 2, sampledAt: 2000, dropped: 0, evicted: 0,
    live: [], recent: [], opened: [cDirect, cDialFail], traffic: [], closed: []
  });
  assert.equal(store.pendingLive, 1);
  assert.equal(store.visibleRecords, 1);

  store.flushLive();
  assert.equal(store.pendingLive, 0);
  assert.equal(store.livePaused, false);
  assert.equal(store.visibleRecords, 2);

  // 切到请求列表，筛选只看失败只命中拨号失败，清空记录调用内核接口并清掉历史。
  store.setFeed('recent');
  assert.equal(store.visibleRecords, 4);
  store.setFacetSingle('status', 'failed');
  assert.equal(store.visibleRecords, 1);
  store.clearFacets();
  assert.equal(store.canClearRecent, true);
  await store.clearRecent();
  assert.equal(store.visibleRecords, 0);
  assert.equal(store.notice, 'cleared');
  const clearReq = h.requests.find(r => r.route === '/arkclash/diagnostics/connections/clear');
  assert.ok(clearReq);
  assert.equal(clearReq.method, 'POST');
  assert.deepEqual(clearReq.body, { expectedBootId: 'boot-a', expectedConfigRevision: 1 });
}));

test('TrafficUsage 支持今天/7天/30天分柱统计及按出口和域名排行汇总', async () => {
  const h = createToolsHarness({ '@kit.CoreFileKit': { fileIo: {
    access: async () => false, readText: async () => '' } } });
  try {
  const { parseTrafficUsageSnapshot, trafficRangeReport } = h.load('client/TrafficUsage.ets');
  const now = new Date(2026, 3, 20, 15, 30, 0).getTime();
  const hourOf = (daysAgo, hour) => {
    const d = new Date(2026, 3, 20 - daysAgo, hour, 0, 0);
    return Math.floor(d.getTime() / 3600000);
  };
  const dayOf = (daysAgo) => {
    const d = new Date(2026, 3, 20 - daysAgo, 12, 0, 0);
    return Math.floor(d.getTime() / 86400000);
  };
  const snapshot = parseTrafficUsageSnapshot(JSON.stringify({
    version: 1,
    hours: [
      { hour: hourOf(0, 9), upload: 100, download: 900 },
      { hour: hourOf(2, 12), upload: 50, download: 450 },
      { hour: hourOf(20, 12), upload: 200, download: 1800 }
    ],
    hourBreakdowns: [
      {
        hour: hourOf(0, 9),
        outbounds: [{ name: '东京 02', upload: 100, download: 900 }],
        domains: [{ name: 'youtube.com', upload: 100, download: 900 }]
      },
      {
        hour: hourOf(2, 12),
        outbounds: [{ name: '东京 02', upload: 50, download: 450 }, { name: 'DIRECT', upload: 10, download: 40 }],
        domains: [{ name: 'github.com', upload: 50, download: 450 }]
      }
    ],
    days: [
      {
        day: dayOf(20),
        outbounds: [{ name: '香港 01', upload: 200, download: 1800 }],
        domains: [{ name: 'openai.com', upload: 200, download: 1800 }]
      }
    ]
  }));

  const today = trafficRangeReport(snapshot.hours, snapshot.hourBreakdowns, 'today', now, snapshot.days);
  assert.equal(today.bars.length, 6);
  assert.equal(today.download, 900);
  assert.equal(today.upload, 100);
  assert.equal(today.outbounds[0].name, '东京 02');
  assert.equal(today.domains[0].name, 'youtube.com');

  const week = trafficRangeReport(snapshot.hours, snapshot.hourBreakdowns, 'week', now, snapshot.days);
  assert.equal(week.bars.length, 7);
  assert.equal(week.download, 1350);
  assert.equal(week.upload, 150);
  assert.equal(week.outbounds[0].download, 1350);

  const month = trafficRangeReport(snapshot.hours, snapshot.hourBreakdowns, 'month', now, snapshot.days);
  assert.equal(month.bars.length, 4);
  assert.equal(month.download, 3150);
  assert.equal(month.outbounds[0].name, '香港 01');
  assert.equal(month.domains[0].name, 'openai.com');
  } finally { await h.cleanup(); }
});

test('TrafficUsage 非 UTC 跨日与夏令时 23/25 小时切换日严格按本地零点聚合分柱与明细', () => {
  const runInTz = (tz, body) => {
    const script = `
      const assert = require('node:assert/strict');
      const fs = require('node:fs');
      const vm = require('node:vm');
      const ts = require(process.env.ARKCLASH_TYPESCRIPT);
      const src = fs.readFileSync(${JSON.stringify(path.join(etsDir, 'client/TrafficUsage.ets'))}, 'utf8')
        .replace(/^\\s*@ObservedV2\\s*$/gm, '').replace(/@Trace\\s+/g, '');
      const code = ts.transpileModule(src, {
        compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 }
      }).outputText;
      const mod = { exports: {} };
      vm.runInNewContext(code, {
        Date, Math, Number, Array, Map, Set, Error, JSON, String, Promise,
        require: (id) => {
          if (id === '@kit.CoreFileKit') return { fileIo: {} };
          if (id === '@kit.NetworkKit') return { http: { RequestMethod: { GET: 'GET' } } };
          if (id === '../shared/ControllerRequest') return { call: async () => '' };
          return { ControllerSocket: class {} };
        },
        module: mod, exports: mod.exports
      });
      const { trafficRangeReport, trafficRangeWindow } = mod.exports;
      const plain = (v) => JSON.parse(JSON.stringify(v));
      ${body}
    `;
    execFileSync(process.execPath, ['-e', script], {
      env: { ...process.env, TZ: tz },
      stdio: 'pipe'
    });
  };

  // 1. Asia/Shanghai (UTC+8)：2026-12-08 15:00Z 是前一天 23:00，16:00Z 是今天 00:00；同属一个 UTC 日但本地日不同。
  runInTz('Asia/Shanghai', `
    const now = Date.parse('2026-12-09T02:30:00+08:00');
    const win = trafficRangeWindow('today', now);
    assert.equal(win.endHour - win.startHour, 24);
    const yesterdayLate = win.startHour - 1; // 2026-12-08 15:00Z = 23:00+08:00 昨日
    const todayEarly = win.startHour;        // 2026-12-08 16:00Z = 00:00+08:00 今日
    const todayLate = win.endHour - 1;       // 2026-12-09 15:00Z = 23:00+08:00 今日
    const tomorrowEarly = win.endHour;       // 2026-12-09 16:00Z = 00:00+08:00 明日
    const report = trafficRangeReport(
      [
        { hour: yesterdayLate, upload: 500, download: 500 },
        { hour: todayEarly, upload: 10, download: 90 },
        { hour: todayLate, upload: 20, download: 80 },
        { hour: tomorrowEarly, upload: 700, download: 700 }
      ],
      [
        { hour: yesterdayLate, outbounds: [{ name: '昨日节点', upload: 500, download: 500 }], domains: [{ name: 'yesterday.test', upload: 500, download: 500 }] },
        { hour: todayEarly, outbounds: [{ name: '今日节点', upload: 10, download: 90 }], domains: [{ name: 'today.test', upload: 10, download: 90 }] },
        { hour: todayLate, outbounds: [{ name: '今日节点', upload: 20, download: 80 }], domains: [{ name: 'today.test', upload: 20, download: 80 }] },
        { hour: tomorrowEarly, outbounds: [{ name: '明日节点', upload: 700, download: 700 }], domains: [{ name: 'tomorrow.test', upload: 700, download: 700 }] }
      ],
      'today',
      now
    );
    assert.equal(report.total, 200);
    assert.deepEqual(plain(report.outbounds), [{ name: '今日节点', upload: 30, download: 170 }]);
    assert.deepEqual(plain(report.domains), [{ name: 'today.test', upload: 30, download: 170 }]);
  `);

  // 2. America/New_York 夏令时 23/25 小时切换日：分柱与小时明细均严格对齐本地零点。
  runInTz('America/New_York', `
    const springStart = new Date(2026, 2, 8, 0, 0, 0).getTime();
    const springEnd = new Date(2026, 2, 9, 0, 0, 0).getTime();
    assert.equal((springEnd - springStart) / 3600000, 23);
    const spring = trafficRangeReport(
      [
        { hour: springStart / 3600000 + 22, upload: 10, download: 20 },
        { hour: springEnd / 3600000, upload: 999, download: 999 }
      ],
      [
        { hour: springStart / 3600000 + 22, outbounds: [{ name: 'DST-Spring', upload: 10, download: 20 }], domains: [{ name: 'spring.test', upload: 10, download: 20 }] },
        { hour: springEnd / 3600000, outbounds: [{ name: 'Next-Day', upload: 999, download: 999 }], domains: [{ name: 'next.test', upload: 999, download: 999 }] }
      ],
      'today',
      springStart + 12 * 3600000
    );
    assert.equal(spring.total, 30);
    assert.deepEqual(plain(spring.outbounds), [{ name: 'DST-Spring', upload: 10, download: 20 }]);

    const fallStart = new Date(2026, 10, 1, 0, 0, 0).getTime();
    const fallEnd = new Date(2026, 10, 2, 0, 0, 0).getTime();
    assert.equal((fallEnd - fallStart) / 3600000, 25);
    const fall = trafficRangeReport(
      [
        { hour: fallStart / 3600000 + 24, upload: 40, download: 60 },
        { hour: fallEnd / 3600000, upload: 888, download: 888 }
      ],
      [
        { hour: fallStart / 3600000 + 24, outbounds: [{ name: 'DST-Fall', upload: 40, download: 60 }], domains: [{ name: 'fall.test', upload: 40, download: 60 }] },
        { hour: fallEnd / 3600000, outbounds: [{ name: 'Next-Day', upload: 888, download: 888 }], domains: [{ name: 'next.test', upload: 888, download: 888 }] }
      ],
      'today',
      fallStart + 12 * 3600000
    );
    assert.equal(fall.total, 100);
    assert.deepEqual(plain(fall.outbounds), [{ name: 'DST-Fall', upload: 40, download: 60 }]);
  `);

  // 3. Asia/Kolkata (UTC+5:30) 半小时偏移时区：分柱与明细统一按小时桶起始时刻归属，跨零点边界不重不漏且总计一致。
  runInTz('Asia/Kolkata', `
    const now = Date.parse('2026-12-09T12:00:00+05:30');
    const win = trafficRangeWindow('today', now);
    assert.equal(win.endHour - win.startHour, 24);
    const prevOverlap = win.startHour - 1; // 18:00Z，起始时刻在本地 23:30（归属前一天）
    const firstToday = win.startHour;      // 19:00Z，起始时刻在本地 00:30（归属今天）
    const lastToday = win.endHour - 1;     // 次日 18:00Z，起始时刻在本地 23:30（归属今天）
    const nextDay = win.endHour;           // 次日 19:00Z，起始时刻在本地次日 00:30（归属明天）
    const report = trafficRangeReport(
      [
        { hour: prevOverlap, upload: 900, download: 900 },
        { hour: firstToday, upload: 12, download: 88 },
        { hour: lastToday, upload: 30, download: 70 },
        { hour: nextDay, upload: 800, download: 800 }
      ],
      [
        { hour: prevOverlap, outbounds: [{ name: '昨日节点', upload: 900, download: 900 }], domains: [] },
        { hour: firstToday, outbounds: [{ name: '印度今日', upload: 12, download: 88 }], domains: [] },
        { hour: lastToday, outbounds: [{ name: '印度今日', upload: 30, download: 70 }], domains: [] },
        { hour: nextDay, outbounds: [{ name: '明日节点', upload: 800, download: 800 }], domains: [] }
      ],
      'today',
      now
    );
    assert.equal(report.total, 200);
    assert.deepEqual(plain(report.outbounds), [{ name: '印度今日', upload: 42, download: 158 }]);
  `);

  // 4. Asia/Shanghai (UTC+8) 离线回退聚合 legacyDays：跨本地零点仅部分重叠的旧天桶按未覆盖小时流量占比折算。
  runInTz('Asia/Shanghai', `
    const now = Date.parse('2026-12-10T12:00:00+08:00');
    const utcDay = Math.floor(Date.parse('2026-12-09T00:00:00Z') / 86400000);
    const yesterdayHour = utcDay * 24 + 10; // 2026-12-09 18:00 CST（昨天）
    const todayEarlyHour = utcDay * 24 + 18; // 2026-12-10 02:00 CST（今天，落在同一个 UTC 日）
    const hours = [
      { hour: yesterdayHour, upload: 80, download: 720 },  // 800
      { hour: todayEarlyHour, upload: 20, download: 180 }  // 200
    ];
    const legacyDays = [
      {
        day: utcDay,
        outbounds: [{ name: 'DIRECT', upload: 100, download: 900 }],
        domains: [{ name: 'legacy.example', upload: 100, download: 900 }]
      }
    ];
    const today = trafficRangeReport(hours, [], 'today', now, legacyDays);
    assert.equal(today.total, 200);
    assert.deepEqual(plain(today.outbounds), [{ name: 'DIRECT', upload: 20, download: 180 }]);
    assert.deepEqual(plain(today.domains), [{ name: 'legacy.example', upload: 20, download: 180 }]);

    const week = trafficRangeReport(hours, [], 'week', now, legacyDays);
    assert.equal(week.total, 1000);
    assert.deepEqual(plain(week.outbounds), [{ name: 'DIRECT', upload: 100, download: 900 }]);
  `);
});

test('TrafficUsage 轻量推送不替首页拉取明细，仅统计页按需按本地窗口拉取并在修订变化时刷新', async () => {
  const h = createToolsHarness({ '@kit.CoreFileKit': { fileIo: {
    access: async () => false, readText: async () => '' } } });
  try {
    let breakdownRev = 1;
    h.controls.httpHandler = (address) => {
      const url = new URL(address);
      const startHour = Number(url.searchParams.get('startHour'));
      const endHour = Number(url.searchParams.get('endHour'));
      const span = endHour - startHour;
      return {
        responseCode: 200,
        result: JSON.stringify({
          startHour,
          endHour,
          breakdownRev,
          outbounds: [{ name: span > 24 ? '七日节点' : `今日节点-r${breakdownRev}`, upload: 10 * breakdownRev, download: 90 * breakdownRev }],
          domains: [{ name: span > 24 ? 'week.test' : 'today.test', upload: 10 * breakdownRev, download: 90 * breakdownRev }]
        })
      };
    };

    const { TrafficUsage, trafficRangeWindow } = h.load('client/TrafficUsage.ets');
    const usage = h.track(new TrafficUsage());

    // 1. 仅首页订阅：收到带 breakdownRev 的轻量帧，绝不发 HTTP 明细请求。
    usage.observe(h.context.filesDir, true, true, 'boot-1', 'dashboard');
    await h.flush();
    h.sockets[0].open();
    h.sockets[0].emit({ type: 'usage', version: 1, hours: [], breakdownRev: 1 });
    await h.flush();
    assert.equal(h.requests.length, 0, '首页订阅不应拉取明细接口');

    // 2. 打开流量统计页：按今天本地窗口拉取一次。
    usage.observe(h.context.filesDir, true, true, 'boot-1', 'traffic-stats');
    await h.flush();
    assert.equal(h.requests.length, 1);
    const todayWin = trafficRangeWindow('today', Date.parse('2026-01-01T00:00:00Z'));
    assert.equal(h.requests[0].route, '/arkclash/usage/breakdown');
    assert.ok(h.requests[0].address.includes(`startHour=${todayWin.startHour}&endHour=${todayWin.endHour}`));
    assert.equal(usage.report('today').outbounds[0].name, '今日节点-r1');

    // 3. 推送帧 breakdownRev 未变时不重复拉取；修订号递增后自动拉取最新明细。
    h.sockets[0].emit({ type: 'usage', version: 1, hours: [], breakdownRev: 1 });
    await h.flush();
    assert.equal(h.requests.length, 1);

    breakdownRev = 2;
    h.sockets[0].emit({ type: 'usage', version: 1, hours: [], breakdownRev: 2 });
    await h.flush();
    assert.equal(h.requests.length, 2);
    assert.equal(usage.report('today').outbounds[0].name, '今日节点-r2');

    // 4. 切换到 7 天范围按新窗口拉取。
    usage.setRange('week');
    await h.flush();
    assert.equal(h.requests.length, 3);
    assert.equal(usage.report('week').outbounds[0].name, '七日节点');

    // 5. 离开统计页后不再响应 breakdownRev 变更拉取。
    usage.stop('traffic-stats');
    breakdownRev = 3;
    h.sockets[0].emit({ type: 'usage', version: 1, hours: [], breakdownRev: 3 });
    await h.flush();
    assert.equal(h.requests.length, 3);
    usage.stop('dashboard');
  } finally { await h.cleanup(); }
});

test('TrafficUsage 明细请求在途期间离开并重进统计页时立即重拉且丢弃旧代次响应', async () => {
  const pending = [];
  const h = createToolsHarness({ '@kit.CoreFileKit': { fileIo: {
    access: async () => false, readText: async () => '' } } });
  try {
    h.controls.httpHandler = (address) => {
      if (new URL(address).pathname === '/arkclash/usage/breakdown') {
        return new Promise((resolve) => { pending.push(resolve); });
      }
      return { responseCode: 200, result: '{}' };
    };
    const { TrafficUsage, trafficRangeWindow } = h.load('client/TrafficUsage.ets');
    const usage = h.track(new TrafficUsage());
    const win = trafficRangeWindow('today', h.now);
    usage.observe(h.context.filesDir, true, true, 'boot-1', 'dashboard');
    await h.flush();
    h.sockets[0].open();
    usage.observe(h.context.filesDir, true, true, 'boot-1', 'traffic-stats');
    await h.flush();
    assert.equal(pending.length, 1);

    // 离开统计页再立即重进：旧代次请求仍在途，新代次应立即发起第二次请求而不是卡死在 dirty。
    usage.observe(h.context.filesDir, false, true, 'boot-1', 'traffic-stats');
    usage.observe(h.context.filesDir, true, true, 'boot-1', 'traffic-stats');
    await h.flush();
    assert.equal(pending.length, 2);

    // 先落地旧代次响应：不能覆盖缓存，也不能破坏新代次在途状态。
    pending[0]({
      responseCode: 200,
      result: JSON.stringify({
        startHour: win.startHour, endHour: win.endHour, breakdownRev: 1,
        outbounds: [{ name: '旧代次节点', upload: 1, download: 1 }],
        domains: [{ name: 'stale.test', upload: 1, download: 1 }]
      })
    });
    await h.flush();
    assert.equal(usage.report('today').outbounds.length, 0);

    // 新代次响应落地后展示最新排行。
    pending[1]({
      responseCode: 200,
      result: JSON.stringify({
        startHour: win.startHour, endHour: win.endHour, breakdownRev: 2,
        outbounds: [{ name: '新代次节点', upload: 20, download: 80 }],
        domains: [{ name: 'fresh.test', upload: 20, download: 80 }]
      })
    });
    await h.flush();
    assert.equal(usage.report('today').outbounds[0].name, '新代次节点');
    usage.stop('traffic-stats');
    usage.stop('dashboard');
  } finally { await h.cleanup(); }
});

test('TrustedWifi 清洗 SSID 并去重限长，忽略未知占位值', async () => {
  const h = createToolsHarness({
    '@kit.AbilityKit': {},
    '@kit.ArkData': { preferences: { getPreferencesSync: () => ({ getSync: () => '', putSync: () => {}, flush: async () => {} }) } },
    '@kit.ConnectivityKit': { wifiManager: { getLinkedInfo: async () => ({ ssid: '' }), getScanInfoList: () => [], on: () => {}, off: () => {} } }
  });
  try {
    const { normalizeWifiSsid, parseTrustedWifiList } = h.load('client/TrustedWifi.ets');
    assert.equal(normalizeWifiSsid('"Home-5G"'), 'Home-5G');
    assert.equal(normalizeWifiSsid('<unknown ssid>'), '');
    assert.equal(normalizeWifiSsid('   '), '');
    assert.deepEqual(
      parseTrustedWifiList(JSON.stringify(['"Home-5G"', 'Office', 'Home-5G', '<unknown ssid>', ''])),
      ['Home-5G', 'Office']
    );
    assert.deepEqual(parseTrustedWifiList('broken-json'), []);
  } finally { await h.cleanup(); }
});

test('AddedRules 从目标推导规则草稿并解析剪贴板多行规则', async () => {
  const h = createToolsHarness({
    '@kit.AbilityKit': {},
    '@kit.ArkData': {},
    '@kit.ArkTS': { url: { URL: { parseURL: raw => new URL(raw) } } },
    '@kit.CoreFileKit': { fileIo: { access: async () => false, readText: async () => '' } },
    '@kit.CryptoArchitectureKit': {},
    '@kit.PerformanceAnalysisKit': { hilog: { info: () => {}, warn: () => {}, error: () => {} } },
    '@kit.NetworkKit': { http: { RequestMethod: { GET: 'GET', PUT: 'PUT', POST: 'POST' }, createHttp: () => ({ request: async () => ({ responseCode: 200, result: '{}' }), destroy: () => {} }) } }
  });
  try {
    const { addedRuleFromTarget, parseAddedRuleLines } = h.load('client/AddedRules.ets');
    const domainRule = addedRuleFromTarget('https://www.youtube.com/watch?v=1');
    assert.equal(domainRule.kind, 'DOMAIN-SUFFIX');
    assert.equal(domainRule.payload, 'youtube.com');

    const ipRule = addedRuleFromTarget('1.1.1.1:443');
    assert.equal(ipRule.kind, 'IP-CIDR');
    assert.equal(ipRule.payload, '1.1.1.1/32');
    assert.equal(ipRule.noResolve, true);

    const parsed = parseAddedRuleLines([
      '# comment',
      '- DOMAIN-SUFFIX,openai.com,DIRECT',
      'IP-CIDR,192.168.0.0/16,DIRECT,no-resolve',
      'DOMAIN,ads.example.net,REJECT',
      'INVALID-KIND,foo,DIRECT'
    ].join('\n'));
    assert.equal(parsed.length, 3);
    assert.equal(parsed[0].kind, 'DOMAIN-SUFFIX');
    assert.equal(parsed[0].payload, 'openai.com');
    assert.equal(parsed[1].noResolve, true);
    assert.equal(parsed[2].target, 'REJECT');
  } finally { await h.cleanup(); }
});

test('AppUpdate 版本比较支持预发布通道与正式版晋级判断', async () => {
  const h = createToolsHarness({
    '@kit.AbilityKit': {},
    '@kit.AppGalleryKit': {},
    '@kit.ArkData': {},
    '@kit.BasicServicesKit': {},
    '@kit.CoreFileKit': { fileIo: { access: async () => false, unlink: async () => {} } },
    '@kit.NetworkKit': {}
  });
  try {
    const { formatDisplayVersion, isNewerRelease } = h.load('client/AppUpdate.ets');
    assert.equal(formatDisplayVersion('0.7.2'), '0.7.2');
    assert.equal(formatDisplayVersion('0.7.3'), '0.7.3');
    assert.equal(formatDisplayVersion('0.7.3.1'), '0.7.3-beta.1');
    assert.equal(formatDisplayVersion('0.7.3.98'), '0.7.3-beta.98');
    assert.equal(formatDisplayVersion('0.7.3.99'), '0.7.3.99');
    assert.equal(formatDisplayVersion('0.7.3.0'), '0.7.3.0');
    assert.equal(isNewerRelease('0.6.9', 'v0.7.0'), true);
    assert.equal(isNewerRelease('0.6.9', 'v0.7.0-beta.1'), true);
    assert.equal(isNewerRelease('0.7.0-beta.1', 'v0.7.0'), true);
    assert.equal(isNewerRelease('0.7.0', 'v0.7.0-beta.1'), false);
    assert.equal(isNewerRelease('0.7.0-beta.1', 'v0.7.0-beta.2'), true);
    // SemVer 2.0.0 §11.4 预发布优先级：数字段按数值比较、数字低于非数字、前缀相同时段数多者更大。
    assert.equal(isNewerRelease('0.7.0-beta.9', 'v0.7.0-beta.10'), true);
    assert.equal(isNewerRelease('0.7.0-beta.10', 'v0.7.0-beta.9'), false);
    assert.equal(isNewerRelease('0.7.0-alpha', 'v0.7.0-alpha.1'), true);
    assert.equal(isNewerRelease('0.7.0-alpha.1', 'v0.7.0-alpha'), false);
    assert.equal(isNewerRelease('0.7.0-1', 'v0.7.0-alpha'), true);
    assert.equal(isNewerRelease('0.7.0-alpha.1', 'v0.7.0-alpha.beta'), true);
    assert.equal(isNewerRelease('0.7.0-beta.2', 'v0.7.0-beta.2'), false);
    assert.equal(isNewerRelease('0.7.3.1', 'v0.7.2'), false);
    assert.equal(isNewerRelease('0.7.3.1', 'v0.7.3-beta.1'), false);
    assert.equal(isNewerRelease('0.7.3.1', 'v0.7.3-beta.2'), true);
    assert.equal(isNewerRelease('0.7.3.2', 'v0.7.3'), true);
  } finally { await h.cleanup(); }
});

test('AppUpdate 切换更新通道后清空旧缓存并丢弃旧通道的在途检查结果', async () => {
  const saved = new Map([['updateChannel', 'prerelease']]);
  let resolveSlow;
  const slowRequest = new Promise(resolve => { resolveSlow = resolve; });
  let reqCount = 0;
  const h = createToolsHarness({
    '@kit.AbilityKit': {
      bundleManager: {
        BundleFlag: { GET_BUNDLE_INFO_WITH_APPLICATION: 1, GET_BUNDLE_INFO_WITH_HAP_MODULE: 2 },
        getBundleInfoForSelf: async () => ({
          versionName: '0.6.9',
          appInfo: { appDistributionType: 'none' },
          hapModulesInfo: []
        })
      }
    },
    '@kit.AppGalleryKit': { updateManager: { UpdateAvailableCode: { LATER_VERSION_EXIST: 1 } } },
    '@kit.ArkData': {
      preferences: {
        getPreferences: async () => ({
          get: async (key, fallback) => saved.has(key) ? saved.get(key) : fallback,
          put: async (key, value) => { saved.set(key, value); },
          flush: async () => {}
        })
      }
    },
    '@kit.BasicServicesKit': {},
    '@kit.CoreFileKit': { fileIo: { access: async () => false, unlink: async () => {} } },
    '@kit.NetworkKit': {
      http: {
        RequestMethod: { GET: 'GET' },
        HttpDataType: { STRING: 0 },
        createHttp: () => ({
          request: async () => {
            reqCount++;
            if (reqCount === 1) {
              return { responseCode: 200, result: JSON.stringify([{ tag_name: 'v0.7.0-beta.10', assets: [] }]) };
            }
            return await slowRequest;
          },
          destroy: () => {}
        })
      }
    }
  });
  try {
    const { AppUpdateState } = h.load('client/AppUpdate.ets');
    const state = new AppUpdateState();
    const ctx = { cacheDir: '/cache' };
    await state.setForeground(ctx, true);
    await state.check(ctx, false);
    assert.equal(state.release?.available, 'v0.7.0-beta.10');

    // 切回正式版通道后，旧预发布版本缓存必须立刻清空。
    await state.setChannel(ctx, 'stable');
    assert.equal(state.channel, 'stable');
    assert.equal(state.release, undefined);
    assert.equal(state.checkFailed, false);

    // 发起一次在途检查，中途切换通道后，旧请求返回不得写回 release。
    const inflight = state.check(ctx, false);
    await Promise.resolve();
    await state.setChannel(ctx, 'prerelease');
    assert.equal(state.checking, false);
    resolveSlow({ responseCode: 200, result: JSON.stringify({ tag_name: 'v0.7.0', assets: [] }) });
    await inflight;
    assert.equal(state.release, undefined);
  } finally { await h.cleanup(); }
});

test('AppUpdate 预发布通道按 SemVer 选最高非草稿版本，不被较晚发布的旧分支稳定版遮挡', async () => {
  const saved = new Map([['updateChannel', 'prerelease']]);
  let installed = '0.6.10';
  let payload = [];
  const h = createToolsHarness({
    '@kit.AbilityKit': {
      bundleManager: {
        BundleFlag: { GET_BUNDLE_INFO_WITH_APPLICATION: 1, GET_BUNDLE_INFO_WITH_HAP_MODULE: 2 },
        getBundleInfoForSelf: async () => ({
          versionName: installed,
          appInfo: { appDistributionType: 'none' },
          hapModulesInfo: []
        })
      }
    },
    '@kit.AppGalleryKit': { updateManager: { UpdateAvailableCode: { LATER_VERSION_EXIST: 1 } } },
    '@kit.ArkData': {
      preferences: {
        getPreferences: async () => ({
          get: async (key, fallback) => saved.has(key) ? saved.get(key) : fallback,
          put: async (key, value) => { saved.set(key, value); },
          flush: async () => {}
        })
      }
    },
    '@kit.BasicServicesKit': {},
    '@kit.CoreFileKit': { fileIo: { access: async () => false, unlink: async () => {} } },
    '@kit.NetworkKit': {
      http: {
        RequestMethod: { GET: 'GET' },
        HttpDataType: { STRING: 0 },
        createHttp: () => ({
          request: async () => ({ responseCode: 200, result: JSON.stringify(payload) }),
          destroy: () => {}
        })
      }
    }
  });
  try {
    const { AppUpdateState } = h.load('client/AppUpdate.ets');
    const state = new AppUpdateState();
    const ctx = { cacheDir: '/cache' };
    await state.setForeground(ctx, true);

    // 较晚发布的旧分支热修稳定版排在前面，且混有 draft 与非 SemVer 标签，仍应选中更高的预发布版。
    payload = [
      null,
      { tag_name: 'nightly', draft: false, prerelease: true, assets: [] },
      { tag_name: 'v0.8.0-beta.1', draft: true, prerelease: true, assets: [] },
      { tag_name: 'v0.6.10', draft: false, prerelease: false, assets: [] },
      { tag_name: 'v0.7.0-beta.9', draft: false, prerelease: true, assets: [] },
      { tag_name: 'v0.7.0-beta.10', draft: false, prerelease: true, assets: [] }
    ];
    await state.check(ctx, false);
    assert.equal(state.release?.available, 'v0.7.0-beta.10');

    // 同主版本的正式版发布后，预发布通道用户仍能晋级到正式版。
    installed = '0.7.3.10';
    payload = [
      { tag_name: 'v0.7.3-beta.10', draft: false, prerelease: true, assets: [] },
      { tag_name: 'v0.7.3', draft: false, prerelease: false, assets: [] }
    ];
    await state.check(ctx, false);
    assert.equal(state.release?.available, 'v0.7.3');

    // 全部为草稿或非 SemVer 时视为检查失败。
    payload = [
      { tag_name: 'v0.7.1-beta.1', draft: true, prerelease: true, assets: [] },
      { tag_name: 'nightly', draft: false, prerelease: true, assets: [] }
    ];
    await state.check(ctx, false);
    assert.equal(state.checkFailed, true);
  } finally { await h.cleanup(); }
});

test('uiResourceText 按静态 id 与动态 id=-1 正确传递格式参数', async () => {
  const h = createToolsHarness({
    '@kit.AbilityKit': {},
    '@kit.ArkUI': {}
  });
  try {
    const { uiResourceText } = h.load('components/ResourceText.ets');
    const calls = [];
    const uiContext = {
      getHostContext() {
        return {
          resourceManager: {
            getStringSync(id, ...args) {
              calls.push(['id', id, args]);
              if (id === 101) {
                assert.equal(args.length, 0);
                return '更多';
              }
              if (id === 102) {
                assert.deepEqual(args, [41]);
                return `${args[0]} 秒`;
              }
              if (id === 103) {
                assert.equal(typeof args[0], 'number');
                assert.equal(typeof args[1], 'string');
                return `${args[0]} 分 ${args[1]} 秒`;
              }
              throw new Error(`unexpected id ${id}`);
            },
            getStringByNameSync(name, ...args) {
              calls.push(['name', name, args]);
              return args.length > 0 ? `${name}:${args.join(',')}` : name;
            }
          }
        };
      }
    };
    assert.equal(uiResourceText(uiContext, 'plain'), 'plain');
    assert.equal(uiResourceText(uiContext, { id: 101, type: 10003, params: [] }), '更多');
    assert.equal(uiResourceText(uiContext, { id: 102, type: 10003, params: [41] }), '41 秒');
    assert.equal(uiResourceText(uiContext, { id: 103, type: 10003, params: [3, '05'] }), '3 分 05 秒');
    assert.equal(uiResourceText(uiContext, { id: -1, type: -1, params: ['app.string.dash_profile_hint'] }),
      'dash_profile_hint');
    assert.equal(uiResourceText(uiContext, { id: -1, type: -1, params: ['app.string.records_duration_min', 2, '09'] }),
      'records_duration_min:2,09');
    assert.equal(uiResourceText(uiContext, { id: -1, type: -1, params: [] }), '');
    assert.equal(calls.length, 5);
  } finally { await h.cleanup(); }
});

test('recordDurationText 对非有限时长安全回退为 0 秒', async () => {
  const h = createToolsHarness();
  try {
    const { recordDurationText } = h.load('features/tools/RecordLabels.ets');
    const fromNaN = recordDurationText(Number.NaN);
    const fromInf = recordDurationText(Number.POSITIVE_INFINITY);
    assert.deepEqual(fromNaN, recordDurationText(0));
    assert.deepEqual(fromInf, recordDurationText(0));
  } finally { await h.cleanup(); }
});
