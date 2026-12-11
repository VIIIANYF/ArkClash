const root = document.documentElement;
const motion = window.matchMedia('(prefers-reduced-motion: reduce)');
const maskButtons = document.querySelectorAll<HTMLButtonElement>('[data-connect]');
const connectionStatus = document.querySelector<HTMLElement>('[data-connection-status]');
const rates = {
  up: document.querySelectorAll<HTMLElement>('[data-demo-up]'),
  down: document.querySelectorAll<HTMLElement>('[data-demo-down]'),
};
const nodeCode = document.querySelector<HTMLElement>('[data-node-code]');
const nodeName = document.querySelector<HTMLElement>('[data-node-name]');
const latency = document.querySelector<HTMLElement>('[data-node-latency]');
const chartLine = document.querySelector<SVGPathElement>('[data-chart-line]');
const chartFill = document.querySelector<SVGPathElement>('[data-chart-fill]');
const visible = new Set<Element>();

const nodes = [
  { code: 'JP', name: '东京 · 01', latency: 38 },
  { code: 'SG', name: '新加坡 · 02', latency: 64 },
  { code: 'US', name: '洛杉矶 · 03', latency: 142 },
];
const samples = [
  { up: 1.2, down: 8.6 }, { up: 1.5, down: 10.8 }, { up: 1.3, down: 12.1 },
  { up: 0.9, down: 7.4 }, { up: 0.7, down: 5.8 }, { up: 1.2, down: 9.2 },
  { up: 1.8, down: 13.6 }, { up: 1.6, down: 11.8 }, { up: 1.4, down: 9.7 },
];
const idleSample = { up: 0, down: 0 };
const chartSeed = [4, 5, 4.5, 8, 7.2, 6, 9, 10, 6.5, 7.8, 10, 12, 11, 8.6];
let chartHistory = chartSeed.slice();
let connected = false;
let automatic = true;
let tick = 0;
let interval: number | undefined;
let startTimer: number | undefined;

function updateRates() {
  const sample = connected ? samples[tick % samples.length] : idleSample;
  for (const field of ['up', 'down'] as const) {
    for (const output of rates[field]) output.textContent = sample[field].toFixed(1);
  }

  const node = nodes[Math.floor(tick / 3) % nodes.length];
  if (nodeCode && nodeName && latency) {
    nodeCode.textContent = node.code;
    nodeName.textContent = node.name;
    latency.textContent = connected ? `${node.latency} ms` : '未连接';
    latency.classList.toggle('high-latency', connected && node.latency >= 100);
  }

  const line = connected
    ? `M${chartHistory.map((value, index) => `${index * 300 / (chartHistory.length - 1)} ${70 - value * 4}`).join('L')}`
    : 'M0 70H300';
  chartLine?.setAttribute('d', line);
  chartFill?.setAttribute('d', `${line}V72H0Z`);
}

function scheduleTraffic() {
  window.clearInterval(interval);
  interval = undefined;
  if (connected && visible.size > 0 && !document.hidden && !motion.matches) {
    interval = window.setInterval(() => {
      tick += 1;
      chartHistory = [...chartHistory.slice(1), samples[tick % samples.length].down];
      updateRates();
    }, 1400);
  }
}

function setConnection(next: boolean) {
  connected = next;
  if (next) {
    tick = 0;
    chartHistory = chartSeed.slice();
  }
  root.classList.toggle('demo-connected', connected);
  for (const button of maskButtons) {
    button.setAttribute('aria-pressed', String(connected));
  }
  if (connectionStatus) connectionStatus.textContent = connected ? '已连接，再点一下护目镜断开' : '未连接，点按护目镜体验';
  updateRates();
  scheduleTraffic();
}

function syncDemoVisibility() {
  window.clearTimeout(startTimer);
  if (automatic && visible.size > 0 && !document.hidden && !motion.matches) {
    startTimer = window.setTimeout(() => {
      automatic = false;
      setConnection(true);
    }, 1100);
  }
  scheduleTraffic();
}

for (const button of maskButtons) {
  button.addEventListener('click', () => {
    automatic = false;
    window.clearTimeout(startTimer);
    setConnection(!connected);
  });
}

const observer = new IntersectionObserver((entries) => {
  for (const entry of entries) {
    if (entry.isIntersecting) visible.add(entry.target);
    else visible.delete(entry.target);
  }
  syncDemoVisibility();
});
for (const section of document.querySelectorAll('[data-demo-viewport]')) observer.observe(section);
document.addEventListener('visibilitychange', syncDemoVisibility);
motion.addEventListener('change', syncDemoVisibility);

const modeControl = document.querySelector<HTMLElement>('[data-mode-control]');
const modeHint = document.querySelector<HTMLElement>('[data-mode-hint]');
const modeButtons = modeControl?.querySelectorAll<HTMLButtonElement>('[data-mode]');
if (modeControl && modeHint && modeButtons) {
  for (const button of modeButtons) {
    button.addEventListener('click', () => {
      modeControl.style.setProperty('--mode', button.dataset.mode ?? '0');
      modeHint.textContent = button.dataset.hint ?? '';
      for (const option of modeButtons) option.setAttribute('aria-pressed', String(option === button));
    });
  }
}

const accentLabel = document.querySelector<HTMLElement>('[data-accent-label]');
const accentButtons = document.querySelectorAll<HTMLButtonElement>('[data-accent-choice]');
for (const button of accentButtons) {
  button.addEventListener('click', () => {
    root.dataset.accent = button.dataset.accent;
    if (accentLabel) accentLabel.textContent = button.dataset.accentChoice ?? '';
    for (const option of accentButtons) option.setAttribute('aria-pressed', String(option === button));
  });
}

const themeSwitch = document.querySelector<HTMLButtonElement>('[data-theme-switch]');
if (themeSwitch) {
  const system = window.matchMedia('(prefers-color-scheme: dark)');
  let explicitTheme: string | null = null;
  try {
    explicitTheme = localStorage.getItem('starlight-theme');
  } catch {
    // 禁用站点存储时仍允许在本页切换。
  }

  const applyTheme = () => {
    const theme = explicitTheme === 'light' || explicitTheme === 'dark'
      ? explicitTheme
      : system.matches ? 'dark' : 'light';
    root.dataset.theme = theme;
    themeSwitch.textContent = theme === 'dark' ? '切换到浅色' : '切换到深色';
    document.querySelector('meta[name="theme-color"]')?.setAttribute('content', theme === 'dark' ? '#0A0B0E' : '#F1F3F7');
  };

  themeSwitch.addEventListener('click', () => {
    explicitTheme = root.dataset.theme === 'dark' ? 'light' : 'dark';
    try {
      localStorage.setItem('starlight-theme', explicitTheme);
    } catch {
      // 本页切换不依赖存储成功。
    }
    applyTheme();
  });
  system.addEventListener('change', applyTheme);
  applyTheme();
  themeSwitch.hidden = false;
}

for (const control of document.querySelectorAll<HTMLButtonElement>('[data-demo-control]')) control.disabled = false;

export {};
