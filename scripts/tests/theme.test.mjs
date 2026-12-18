import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { test } from 'node:test';

const require = createRequire(import.meta.url);
const ts = require(process.env.ARKCLASH_TYPESCRIPT);
function loadComponent(file, imports = {}, globals = {}) {
  const source = readFileSync(new URL(`../../entry/src/main/ets/components/${file}.ets`, import.meta.url), 'utf8');
  const code = ts.transpileModule(source, {
    compilerOptions: { target: ts.ScriptTarget.ES2022, module: ts.ModuleKind.CommonJS, experimentalDecorators: true }
  }).outputText;
  const exports = {};
  const extraNames = Object.keys(globals);
  const extraValues = extraNames.map(key => globals[key]);
  new Function('exports', 'require', 'ObservedV2', 'Trace', 'Computed', ...extraNames, code)(exports, name => {
    assert.ok(name in imports, `unexpected import ${name}`);
    return imports[name];
  }, type => type, () => {}, () => {}, ...extraValues);
  return exports;
}

const palette = loadComponent('AppearancePalette');
const { appearanceHex, appearancePalette, parseAppearanceHex } = palette;

async function appearanceFixture(flush, system = { dark: false }) {
  const prefs = {
    cached: '', stored: '', writes: 0,
    async get() { return this.cached; },
    async put(_key, value) { this.cached = value; },
    async flush() { await flush(++this.writes); this.stored = this.cached; }
  };
  const { AppearanceState } = loadComponent('AppearanceState', {
    './AppearancePalette': palette,
    '@kit.AbilityKit': { ConfigurationConstant: { ColorMode: {
      COLOR_MODE_DARK: 0, COLOR_MODE_LIGHT: 1, COLOR_MODE_NOT_SET: -1
    } } },
    '@kit.ArkData': { preferences: { getPreferences: async () => prefs } },
    '@kit.ArkUI': {
      uiAppearance: { getFontScale: () => 1, getDarkMode: () => system.dark ? 0 : 1, DarkMode: { ALWAYS_DARK: 0 } },
      uiMaterial: { ImmersiveMaterial: class {}, ImmersiveStyle: {} }
    },
    '@kit.LocalizationKit': {
      resourceManager: { getSysResourceManager: () => ({ getColorByNameSync: () => palette.DEFAULT_APPEARANCE_SEED }) }
    },
    '@kit.PerformanceAnalysisKit': { hilog: { warn() {}, error() {} } }
  });
  const state = new AppearanceState();
  await state.load({ config: {}, setColorMode() {} });
  return { prefs, state };
}

test('rapid theme selections merge in tap order and repeating the current value skips the write', async () => {
  let release;
  let entered;
  const gate = new Promise(resolve => { release = resolve; });
  const started = new Promise(resolve => { entered = resolve; });
  const { state, prefs } = await appearanceFixture(async write => {
    if (write === 1) { entered(); await gate; }
  });
  const first = state.save(next => { next.motion = 'fade'; });
  await started;
  const dock = state.save(next => { next.floating = false; });
  const reverse = state.save(next => { next.motion = 'slide'; });
  const repeat = state.save(next => { next.motion = 'slide'; });
  assert.equal(state.motion, 'slide');
  assert.equal(prefs.writes, 1);
  release();
  await Promise.all([first, dock, reverse, repeat]);
  assert.equal(state.floating, false);
  assert.equal(state.motion, 'slide');
  assert.deepEqual(JSON.parse(prefs.stored), { ...state.config });
  assert.equal(prefs.writes, 3);
});

test('a failed theme save rolls back the swatches and the following selection still persists', async () => {
  const { state, prefs } = await appearanceFixture(async write => {
    if (write === 1) { throw new Error('flush failed'); }
  });
  const swatches = state.config.swatches.slice();
  const failed = state.save(next => { next.swatches.pop(); next.glass = 'ultra'; });
  const following = state.save(next => { next.motion = 'fade'; });
  await assert.rejects(failed, /flush failed/);
  await following;
  assert.deepEqual(state.config.swatches, swatches);
  assert.equal(state.glass, 'standard');
  assert.equal(state.motion, 'fade');
  assert.deepEqual(JSON.parse(prefs.stored), { ...state.config });
});

test('only effective light/dark changes transition, including a return to the current system appearance', async () => {
  const system = { dark: false };
  const { state } = await appearanceFixture(async () => {}, system);
  const transitions = [];
  state.colorModeTransition = apply => {
    const before = state.isDark;
    apply();
    transitions.push([before, state.isDark]);
  };
  const choose = mode => state.save(next => { next.mode = mode; });
  await choose('light');
  await choose('dark');
  state.updateSystem({ colorMode: 0 });
  await choose('system');
  assert.equal(state.isDark, false);
  system.dark = true;
  state.updateSystem({ colorMode: 0 });
  state.updateSystem({ colorMode: 0 });
  await choose('dark');
  system.dark = false;
  await choose('system');
  await state.save(next => { next.pureBlack = true; });
  assert.deepEqual(transitions, [[false, true], [true, false], [false, true], [true, false]]);
});

test('system mode follows config.colorMode even when uiAppearance.getDarkMode lags during sleep-mode toggles', async () => {
  const system = { dark: false };
  const { state } = await appearanceFixture(async () => {}, system);
  const lightBg = state.palette.pageBackground;

  // 模拟开启睡眠模式：onConfigurationUpdate 已推送深色(0)，但 uiAppearance.getDarkMode 仍滞后返回浅色(1)。
  state.updateSystem({ colorMode: 0 });
  assert.equal(state.isDark, true);
  assert.notEqual(state.palette.pageBackground, lightBg);
  const darkBg = state.palette.pageBackground;

  // COLOR_MODE_NOT_SET(-1) 或未携带 colorMode 的无关配置变更不得把深色误判为浅色。
  state.updateSystem({ colorMode: -1 });
  state.updateSystem({});
  assert.equal(state.isDark, true);
  assert.equal(state.palette.pageBackground, darkBg);

  // 模拟关闭睡眠模式：getDarkMode 刚追上变成深色(0)，而新 config.colorMode 已切回浅色(1)。
  system.dark = true;
  state.updateSystem({ colorMode: 1 });
  assert.equal(state.isDark, false);
  assert.equal(state.palette.pageBackground, lightBg);
});

test('forced mode ignores overridden Ability colorMode and tracks system callback before returning to system', async () => {
  const system = { dark: false };
  const { state } = await appearanceFixture(async () => {}, system);

  await state.save(next => { next.mode = 'dark'; });
  state.updateSystem({ colorMode: 0 });
  assert.equal(state.dark, false);

  // 强制深色期间系统开启睡眠模式（推送深色 0），但 getDarkMode 仍滞后为浅色。
  state.updateSystemColorMode(0);
  assert.equal(state.dark, true);
  assert.equal(state.isDark, true);

  await state.save(next => { next.mode = 'system'; });
  assert.equal(state.isDark, true);
});

test('configEpoch only advances when the effective dark mode or language changes after a configuration update', async () => {
  const system = { dark: false };
  const { state } = await appearanceFixture(async () => {}, system);
  const start = state.configEpoch;

  // 跟随系统：睡眠模式切到深色，自建节点需要刷新一次；重复或无关配置变更不再通知。
  state.updateSystem({ colorMode: 0 });
  assert.equal(state.configEpoch, start + 1);
  state.updateSystem({ colorMode: 0 });
  state.updateSystem({ colorMode: -1 });
  state.updateSystem({});
  assert.equal(state.configEpoch, start + 1);

  // 强制浅色：设置变化后等配置回调再通知；之后系统睡眠模式切换不改变有效深浅色。
  await state.save(next => { next.mode = 'light'; });
  assert.equal(state.configEpoch, start + 1);
  state.updateSystem({ colorMode: 1 });
  assert.equal(state.configEpoch, start + 2);
  state.updateSystemColorMode(1);
  state.updateSystem({ colorMode: 1 });
  assert.equal(state.configEpoch, start + 2);

  // 系统语言变化同样推进 configEpoch；重复同语言不重复通知。
  state.updateSystem({ language: 'en-US' });
  assert.equal(state.configEpoch, start + 3);
  state.updateSystem({ language: 'en-US' });
  assert.equal(state.configEpoch, start + 3);
});

function lum(argb) {
  const channel = (shift) => {
    const s = ((argb >>> shift) & 255) / 255;
    return s <= 0.04045 ? s / 12.92 : ((s + 0.055) / 1.055) ** 2.4;
  };
  return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0);
}

function contrast(a, b) {
  const x = lum(a) + 0.05;
  const y = lum(b) + 0.05;
  return Math.max(x, y) / Math.min(x, y);
}

function blend(bg, fg) {
  const alpha = (fg >>> 24) / 255;
  const channel = (shift) => Math.round(((bg >>> shift) & 255) * (1 - alpha) + ((fg >>> shift) & 255) * alpha);
  return 0xFF000000 + (channel(16) << 16) + (channel(8) << 8) + channel(0);
}

const styles = ['vivid', 'tinted', 'soft', 'monochrome'];
const seeds = ['#000000', '#FFFFFF', '#FFFF00', '#0000FF', '#00FF00', '#FF0033', '#CB30E0', '#007AFF'];

test('custom hex accepts only six color digits and canonicalizes the displayed swatch', () => {
  assert.equal(appearanceHex(parseAppearanceHex('  01a2F3  ')), '#01A2F3');
  assert.equal(parseAppearanceHex('#000000'), 0xFF000000);
  for (const bad of ['', '##012345', '#123', '#00ffffff', '123456x', '1234 56', 'gggggg']) {
    assert.equal(parseAppearanceHex(bad), undefined, bad);
  }
});

test('even extreme seeds keep selection labels and filled buttons legible', () => {
  for (const seed of seeds) {
    for (const style of styles) {
      for (const [dark, black] of [[false, false], [true, false], [true, true]]) {
        const palette = appearancePalette(parseAppearanceHex(seed), dark, black, style);
        const where = `${seed} ${style} dark=${dark} black=${black}`;
        assert.ok(contrast(palette.brand, palette.onBrand) >= 4.5, where);
        assert.ok(contrast(palette.brand, palette.pageBackground) >= 4.5, where);
        assert.ok(contrast(palette.brand, blend(palette.cardBackground, palette.profileExpiryTonal)) >= 4.5, where);
      }
    }
  }
});

test('pure black changes only dark surfaces without flattening the cards', () => {
  for (const style of styles) {
    const seed = parseAppearanceHex('#FF0033');
    const light = appearancePalette(seed, false, false, style);
    const black = appearancePalette(seed, true, true, style);
    const dark = appearancePalette(seed, true, false, style);
    assert.deepEqual(appearancePalette(seed, false, true, style), light);
    assert.equal(black.pageBackground, 0xFF000000);
    assert.ok(lum(black.cardBackground) > lum(black.pageBackground));
    assert.ok(lum(black.cardBackground) < lum(dark.cardBackground));
    assert.ok(lum(black.tileBackground) > lum(black.cardBackground));
  }
});

test('tinted changes surface hue, soft changes accent, and monochrome removes hue', () => {
  const seed = parseAppearanceHex('#00FF00');
  const palette = (style) => appearancePalette(seed, false, false, style);
  assert.notEqual(palette('vivid').pageBackground, palette('tinted').pageBackground);
  assert.notEqual(palette('vivid').brand, palette('soft').brand);
  for (const color of [palette('monochrome').brand, palette('monochrome').cardBackground]) {
    assert.equal((color >>> 16) & 255, color & 255);
    assert.equal((color >>> 8) & 255, color & 255);
  }
});

test('runButton defaults to false and preserves explicit true when decoding saved appearance', async () => {
  const { state } = await appearanceFixture(async () => {});
  assert.equal(state.runButton, false);
  assert.equal(state.config.runButton, false);

  const loadWith = async (storedJson) => {
    const prefs = {
      cached: storedJson, stored: storedJson,
      async get() { return this.cached; },
      async put(_key, value) { this.cached = value; },
      async flush() { this.stored = this.cached; }
    };
    const { AppearanceState } = loadComponent('AppearanceState', {
      './AppearancePalette': palette,
      '@kit.AbilityKit': { ConfigurationConstant: { ColorMode: {
        COLOR_MODE_DARK: 0, COLOR_MODE_LIGHT: 1, COLOR_MODE_NOT_SET: -1
      } } },
      '@kit.ArkData': { preferences: { getPreferences: async () => prefs } },
      '@kit.ArkUI': {
        uiAppearance: { getFontScale: () => 1, getDarkMode: () => 1, DarkMode: { ALWAYS_DARK: 0 } },
        ThemeControl: { setDefaultTheme() {} },
        uiMaterial: { ImmersiveMaterial: class {}, ImmersiveStyle: {} }
      },
      '@kit.LocalizationKit': {
        resourceManager: { getSysResourceManager: () => ({ getColorByNameSync: () => palette.DEFAULT_APPEARANCE_SEED }) }
      },
      '@kit.PerformanceAnalysisKit': { hilog: { warn() {}, error() {} } }
    });
    const next = new AppearanceState();
    await next.load({ config: {}, setColorMode() {} });
    return next;
  };

  assert.equal((await loadWith(JSON.stringify({ floating: true }))).runButton, false);
  assert.equal((await loadWith(JSON.stringify({ floating: true, runButton: true }))).runButton, true);
  assert.equal((await loadWith(JSON.stringify({ floating: true, runButton: false }))).runButton, false);
});

function loadMenuIcon(state) {
  const boldData = loadComponent('BoldIconData');
  const styles = {
    line: { base: 1.5, fillStroke: 1.5, ring: 2.1, cut: 1.5, gradient: undefined, filled: false },
    solid: { base: 2, fillStroke: 1.6, ring: 2.3, cut: 1.8, gradient: undefined, filled: true },
    bold: { base: 2.2, fillStroke: 2.2, ring: 2.7, cut: 2, gradient: undefined, filled: false },
    flow: { base: 1.6, fillStroke: 1.6, ring: 2.1, cut: 1.6, gradient: ['#18C8F0', '#0A4FE6'], filled: false },
    glass: { base: 1.7, fillStroke: 1.7, ring: 2.3, cut: 1.6, gradient: ['#7CC8FF', '#3784FF', '#0A52E8'], filled: true },
    sticker: { base: 2, fillStroke: 1.9, ring: 2.2, cut: 1.9, gradient: undefined, filled: true }
  };
  const symbols = new Map([
    [1, { key: 'edit', solid: false }],
    [2, { key: 'refresh', solid: false }],
    [3, { key: 'more', solid: false }],
    [4, { key: 'delete', solid: false }]
  ]);
  const mod = loadComponent('MenuIcon', {
    '@kit.ArkTS': {
      util: {
        TextEncoder: class { encodeInto(text) { return Buffer.from(text, 'utf8'); } },
        Base64Helper: class { encodeToStringSync(bytes) { return Buffer.from(bytes).toString('base64'); } }
      }
    },
    './AppearanceState': { appAppearance: state },
    './AppIcon': {
      iconStyleOf: (set) => styles[set] ?? styles.bold,
      STICKER_INK: '#1F2633',
      STICKER_EDGE: '#DCE1E8'
    },
    './BoldIconData': boldData,
    './SymbolIcon': { symbolIconRule: (symbol) => symbols.get(symbol.id) }
  });
  return { mod, boldData };
}

function decodeMenuSvg(uri) {
  const prefix = 'data:image/svg+xml;base64,';
  assert.ok(uri.startsWith(prefix), `expected svg data uri, got ${uri.slice(0, 40)}`);
  return Buffer.from(uri.slice(prefix.length), 'base64').toString('utf8');
}

test('menu icons follow all icon sets including sticker and adapt danger/ink colors to dark mode', async () => {
  const { state } = await appearanceFixture(async () => {});
  const { mod, boldData } = loadMenuIcon(state);
  const { menuIcon } = mod;

  await state.save(next => { next.iconSet = 'sticker'; next.mode = 'light'; });
  const editSticker = decodeMenuSvg(menuIcon({ id: 1 }));
  assert.ok(editSticker.includes('viewBox="-3 -3 30 30"'));
  assert.ok(editSticker.includes('stroke="#DCE1E8" stroke-width="6.6"'));
  assert.ok(editSticker.includes('stroke="#FFFFFF" stroke-width="5.2"'));
  assert.ok(editSticker.includes(`fill="${boldData.BOLD_ICONS.edit.sh}"`));
  assert.ok(editSticker.includes(`fill="${boldData.BOLD_ICONS.edit.c}"`));
  assert.ok(editSticker.includes(`rotate(${boldData.BOLD_ICONS.edit.rot} 12 12)`));
  assert.ok(editSticker.includes('mask="url(#c)"'));
  assert.ok(editSticker.includes('translate(-1.3 -1.3)'));

  const refreshSticker = decodeMenuSvg(menuIcon({ id: 2 }));
  assert.ok(refreshSticker.includes('stroke="#DCE1E8" stroke-width="6.6"'));
  assert.ok(refreshSticker.includes(`rotate(${boldData.BOLD_ICONS.refresh.rot} 12 12)`));
  assert.ok(!refreshSticker.includes('mask="url(#c)"'));

  const deleteSticker = decodeMenuSvg(menuIcon({ id: 4 }, true));
  assert.ok(deleteSticker.includes(`fill="${boldData.BOLD_ICONS.delete.c}"`));
  assert.ok(deleteSticker.includes(`fill="${boldData.BOLD_ICONS.delete.sh}"`));

  // 切回圆润风格并切换浅/深色：普通图标与删除图标均跟随深浅色语义色刷新。
  await state.save(next => { next.iconSet = 'bold'; next.mode = 'light'; });
  const editBoldLight = decodeMenuSvg(menuIcon({ id: 1 }));
  const deleteBoldLight = decodeMenuSvg(menuIcon({ id: 4 }, true));
  assert.ok(editBoldLight.includes('stroke="#182431"'));
  assert.ok(deleteBoldLight.includes('stroke="#E5484D"'));

  await state.save(next => { next.mode = 'dark'; });
  const editBoldDark = decodeMenuSvg(menuIcon({ id: 1 }));
  const deleteBoldDark = decodeMenuSvg(menuIcon({ id: 4 }, true));
  assert.ok(editBoldDark.includes('stroke="#F2F3F5"'));
  assert.ok(deleteBoldDark.includes('stroke="#FF6B6B"'));

  await state.save(next => { next.iconSet = 'glass'; });
  const editGlass = decodeMenuSvg(menuIcon({ id: 1 }));
  assert.ok(editGlass.includes('linearGradient'));
  assert.ok(editGlass.includes('#7CC8FF'));
  assert.ok(editGlass.includes('mask="url(#m)"'));

  await state.save(next => { next.iconSet = 'flow'; });
  const editFlow = decodeMenuSvg(menuIcon({ id: 1 }));
  assert.ok(editFlow.includes('#18C8F0'));
  assert.ok(editFlow.includes('stroke="url(#g)"'));
});

function loadLauncherIconFixture(options = {}) {
  const store = new Map(Object.entries(options.saved ?? {}));
  let active = options.initialSystemIcon ?? '';
  const calls = [];
  const prefs = {
    async get(key, fallback) { return store.has(key) ? store.get(key) : fallback; },
    async put(key, value) { store.set(key, value); },
    async flush() {}
  };
  const bundleManager = {
    async getAlternateIcons() {
      return active === '' ? [] : [{ iconName: active, iconId: 1, enabled: true }];
    },
    async setAlternateIcon(name) {
      calls.push(name);
      if (options.onSet) {
        await options.onSet(name);
      }
      active = name;
    }
  };
  const mod = loadComponent('AppLauncherIcon', {
    '@kit.AbilityKit': { bundleManager },
    '@kit.ArkData': { preferences: { getPreferences: async () => prefs } },
    '@kit.BasicServicesKit': { deviceInfo: { deviceType: 'phone' } },
    '@kit.ArkUI': {},
    '@kit.ImageKit': {},
    '@kit.PerformanceAnalysisKit': { hilog: { warn() {} } },
    './AppearancePalette': palette
  }, {
    $r: name => ({ name }),
    canIUse: () => true
  });
  return { mod, state: new mod.AppLauncherIconState(), store, calls, getActive: () => active };
}

test('matchThemeIconBg maps all 8 theme presets and dark/soft/pure-black/monochrome variants accurately', () => {
  const { mod } = loadLauncherIconFixture();
  const { THEME_PRESET_SEEDS, matchThemeIconBg } = mod;
  assert.equal(THEME_PRESET_SEEDS.length, 8);
  THEME_PRESET_SEEDS.forEach((seed, idx) => {
    const slot = `0${idx + 1}`;
    assert.equal(matchThemeIconBg({ seed, dark: false, pureBlack: false, style: 'vivid' }), `classic_${slot}`);
    assert.equal(matchThemeIconBg({ seed, dark: false, pureBlack: false, style: 'soft' }), `mist_${slot}`);
    assert.equal(matchThemeIconBg({ seed, dark: false, pureBlack: false, style: 'tinted' }), `mist_${slot}`);
    assert.equal(matchThemeIconBg({ seed, dark: true, pureBlack: false, style: 'vivid' }), `night_${slot}`);
    assert.equal(matchThemeIconBg({ seed, dark: true, pureBlack: true, style: 'vivid' }), 'night_08');
    assert.equal(matchThemeIconBg({ seed, dark: false, pureBlack: false, style: 'monochrome' }), 'classic_08');
    assert.equal(matchThemeIconBg({ seed, dark: true, pureBlack: false, style: 'monochrome' }), 'night_08');
  });
  // 自定义相近颜色与极低彩度中性色都能稳定归入对应色相/中性槽位。
  assert.equal(matchThemeIconBg({ seed: 0xFF007AFF, dark: false, pureBlack: false, style: 'vivid' }), 'classic_01');
  assert.equal(matchThemeIconBg({ seed: 0xFF8E8E93, dark: false, pureBlack: false, style: 'vivid' }), 'classic_08');
  assert.equal(matchThemeIconBg({ seed: 0xFF8E8E93, dark: true, pureBlack: false, style: 'vivid' }), 'night_08');
});

test('AppLauncherIconState keeps original, theme-sync, and custom modes independent and remembers customBgId', async () => {
  const { state, calls, store } = loadLauncherIconFixture();
  const blueLight = { seed: 0xFF0A59F7, dark: false, pureBlack: false, style: 'vivid' };
  const purpleLight = { seed: 0xFF7254DB, dark: false, pureBlack: false, style: 'vivid' };
  const purpleDark = { seed: 0xFF7254DB, dark: true, pureBlack: false, style: 'vivid' };
  const purplePureBlack = { seed: 0xFF7254DB, dark: true, pureBlack: true, style: 'vivid' };

  state.attach({});
  await new Promise(resolve => setTimeout(resolve, 0));
  await state.refresh();

  // 1. 原配模式：保留样式自带背景，主题变化不干预。
  assert.equal(await state.applySelection('felt', 'original', blueLight), 'ok');
  assert.equal(state.currentId, 'felt');
  assert.equal(state.bgMode, 'original');
  await state.syncWithTheme(purpleDark);
  assert.equal(state.currentId, 'felt');

  // 2. 跟随主题模式：切主题色、深色、纯黑时自动同步桌面图标。
  assert.equal(await state.applySelection('felt', 'theme', blueLight), 'ok');
  assert.equal(state.currentId, 'felt_classic_01');
  assert.equal(state.bgMode, 'theme');
  await state.syncWithTheme(purpleLight);
  assert.equal(state.currentId, 'felt_classic_04');
  await state.syncWithTheme(purpleDark);
  assert.equal(state.currentId, 'felt_night_04');
  await state.syncWithTheme(purplePureBlack);
  assert.equal(state.currentId, 'felt_night_08');

  // 3. 自选模式：独立于主题变化；切回原配再切回自选时记住上次自选色。
  assert.equal(await state.applySelection('felt', 'custom', purplePureBlack, 'mist_05'), 'ok');
  assert.equal(state.currentId, 'felt_mist_05');
  assert.equal(state.bgMode, 'custom');
  assert.equal(state.customBgId, 'mist_05');
  await state.syncWithTheme(blueLight);
  assert.equal(state.currentId, 'felt_mist_05');

  assert.equal(await state.applySelection('felt', 'original', blueLight), 'ok');
  assert.equal(state.currentId, 'felt');
  assert.equal(state.customBgId, 'mist_05');
  assert.equal(await state.applySelection('felt', 'custom', blueLight), 'ok');
  assert.equal(state.currentId, 'felt_mist_05');
  assert.equal(store.get('customBgId'), 'mist_05');
  assert.ok(calls.length >= 6);
});

test('AppLauncherIconState rapid toggle reversal during in-flight IPC settles on the final user choice', async () => {
  let releaseFirst;
  let startedFirst;
  const gate = new Promise(resolve => { releaseFirst = resolve; });
  const entered = new Promise(resolve => { startedFirst = resolve; });
  let count = 0;
  const { state, calls } = loadLauncherIconFixture({
    initialSystemIcon: 'felt',
    saved: { activeIcon: 'felt', bgMode: 'original', customBgId: 'classic_02' },
    onSet: async () => {
      if (++count === 1) {
        startedFirst();
        await gate;
      }
    }
  });
  const theme = { seed: 0xFF0A59F7, dark: false, pureBlack: false, style: 'vivid' };
  state.attach({});
  await new Promise(resolve => setTimeout(resolve, 0));
  await state.refresh();

  const first = state.applySelection('felt', 'custom', theme, 'classic_02');
  await entered;
  const revert = state.applySelection('felt', 'original', theme, 'classic_02');
  releaseFirst();
  await Promise.all([first, revert]);

  assert.equal(state.currentId, 'felt');
  assert.equal(state.bgMode, 'original');
  assert.deepEqual(calls, ['felt_classic_02', 'felt']);
});
