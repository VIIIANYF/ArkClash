#!/usr/bin/env node
// 生成关于页所需的真实贡献者与开源组件清单，写入 rawfile 供离线秒开展示。
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..');
const REPO = process.env.GITHUB_REPOSITORY || 'VOD-Studio/ArkClash';

function parseArgs(argv) {
  let strict = false;
  let outDir = path.join(ROOT, 'entry', 'src', 'main', 'resources', 'rawfile');
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--strict') {
      strict = true;
    } else if (arg === '--out-dir') {
      const next = argv[++i];
      if (!next) {
        throw new Error('--out-dir 缺少目录参数');
      }
      outDir = path.resolve(next);
    } else {
      throw new Error(`未知参数：${arg}`);
    }
  }
  return { strict, outDir };
}

const { strict: STRICT, outDir: RAWFILE_DIR } = parseArgs(process.argv.slice(2));

function assertFullGitHistory() {
  const shallow = execFileSync('git', ['rev-parse', '--is-shallow-repository'], {
    cwd: ROOT,
    encoding: 'utf8'
  }).trim();
  if (shallow === 'true') {
    throw new Error('当前仓库是浅克隆（shallow clone），无法计算完整提交历史；请使用 fetch-depth: 0 或先执行 git fetch --unshallow');
  }
}

function readExistingContributors(dir) {
  const filePath = path.join(dir, 'contributors.json');
  if (!fs.existsSync(filePath)) {
    return null;
  }
  try {
    const parsed = JSON.parse(fs.readFileSync(filePath, 'utf8'));
    if (parsed && Array.isArray(parsed.code) && Array.isArray(parsed.issues)) {
      return parsed;
    }
  } catch {
    // 忽略损坏的旧文件，按新数据重写。
  }
  return null;
}

const AVATAR_COLORS = [
  '#0A59F7', '#2563EB', '#0EA5E9', '#14B8A6', '#16A34A',
  '#F59E0B', '#E8701F', '#EC4899', '#8B5CF6', '#6366F1'
];

function colorFor(name) {
  let hash = 0;
  for (let i = 0; i < name.length; i++) {
    hash = (hash * 31 + name.charCodeAt(i)) >>> 0;
  }
  return AVATAR_COLORS[hash % AVATAR_COLORS.length];
}

// 提交者名字对应的 GitHub 账号：取最近的提交里 author.name → author.login。查不到时回退已有数据或留空。
function collectCommitLogins(existing) {
  const map = new Map();
  try {
    const raw = execFileSync(
      'gh',
      ['api', '--paginate', '--slurp', `repos/${REPO}/commits?per_page=100`],
      { cwd: ROOT, encoding: 'utf8', timeout: 30000, maxBuffer: 32 * 1024 * 1024 }
    );
    const pages = JSON.parse(raw);
    for (const item of Array.isArray(pages) ? pages.flat() : []) {
      const name = item.commit?.author?.name;
      const login = item.author?.login;
      if (name && login && !map.has(name)) { map.set(name, login); }
    }
  } catch (error) {
    if (STRICT) {
      throw new Error(`拉取 GitHub commits 失败：${error instanceof Error ? error.message : String(error)}`);
    }
    console.warn('警告：无法拉取 GitHub commits，沿用已有 contributors.json 中的 GitHub 账号映射');
    for (const item of existing?.code ?? []) {
      if (item?.name && item?.login && !map.has(item.name)) {
        map.set(item.name, item.login);
      }
    }
  }
  return map;
}

// 每位提交者第一次提交的日期（YYYY-MM-DD）。
function collectFirstCommitDates() {
  const raw = execFileSync('git', ['log', '--reverse', '--format=%an%x09%as', 'HEAD'], { cwd: ROOT, encoding: 'utf8' });
  const first = new Map();
  for (const line of raw.split('\n')) {
    const [name, date] = line.split('\t');
    if (name && date && !first.has(name)) { first.set(name, date); }
  }
  return first;
}

function collectCodeContributors(existing) {
  const raw = execFileSync('git', ['shortlog', '-sn', 'HEAD'], { cwd: ROOT, encoding: 'utf8' });
  const logins = collectCommitLogins(existing);
  const firstDates = collectFirstCommitDates();
  const list = [];
  let totalCommits = 0;
  for (const line of raw.split('\n')) {
    const match = /^\s*(\d+)\s+(.+)$/.exec(line);
    if (!match) { continue; }
    const count = Number(match[1]);
    const name = match[2].trim();
    if (!name || name.toLowerCase().includes('[bot]') || name.toLowerCase().includes('release-please')) {
      continue;
    }
    totalCommits += count;
    const entry = { name, count, color: colorFor(name), firstAt: firstDates.get(name) ?? '' };
    const login = logins.get(name);
    if (login) { entry.login = login; }
    list.push(entry);
  }
  // 同一个账号只认提交最多的那位：邮箱绑定到同一账号的几个名字里，其余的账号不可信，留空用首字母头像。
  const owner = new Map();
  for (const entry of list) {
    if (entry.login && (!owner.has(entry.login) || owner.get(entry.login).count < entry.count)) { owner.set(entry.login, entry); }
  }
  for (const entry of list) {
    if (entry.login && owner.get(entry.login) !== entry) { delete entry.login; }
  }
  return { code: list, totalCommits };
}

function collectIssueContributors(existing) {
  try {
    const raw = execFileSync(
      'gh',
      ['api', '--paginate', '--slurp', `repos/${REPO}/issues?state=all&per_page=100`],
      { cwd: ROOT, encoding: 'utf8', timeout: 20000, maxBuffer: 16 * 1024 * 1024 }
    );
    const pages = JSON.parse(raw);
    const items = Array.isArray(pages) ? pages.flat() : [];
    const counts = new Map();
    const firstSeen = new Map();
    let totalIssues = 0;
    for (const item of items) {
      if (item.pull_request) { continue; }
      totalIssues++;
      const login = item.user?.login;
      if (!login || login.toLowerCase().includes('[bot]')) { continue; }
      counts.set(login, (counts.get(login) ?? 0) + 1);
      const day = String(item.created_at ?? '').slice(0, 10);
      if (day && (!firstSeen.has(login) || day < firstSeen.get(login))) { firstSeen.set(login, day); }
    }
    const issues = Array.from(counts.entries())
      .map(([name, count]) => ({ name, count, color: colorFor(name), login: name, firstAt: firstSeen.get(name) ?? '' }))
      .sort((a, b) => b.count - a.count || a.name.localeCompare(b.name));
    return { issues, totalIssues };
  } catch (error) {
    if (STRICT) {
      throw new Error(`拉取 GitHub issues 失败：${error instanceof Error ? error.message : String(error)}`);
    }
    if (existing) {
      console.warn('警告：无法拉取 GitHub issues，保留已有 contributors.json 中的反馈统计');
      return { issues: existing.issues, totalIssues: Number(existing.totalIssues ?? 0) };
    }
    return { issues: [], totalIssues: 0 };
  }
}

// go.mod 直接依赖的许可证（SPDX 标识）。go.mod 只有版本号，没有许可证信息，新增直接依赖时在这里补上；
// 发版的 --strict 模式遇到未登记的依赖会报错，本地生成时写空串，关于页显示为未知。
const GO_MODULE_LICENSES = {
  'github.com/dlclark/regexp2': 'MIT',
  'github.com/gobwas/ws': 'MIT',
  'github.com/klauspost/compress': 'BSD-3-Clause',
  'github.com/metacubex/age': 'BSD-3-Clause',
  'github.com/metacubex/chi': 'MIT',
  'github.com/metacubex/gvisor': 'Apache-2.0',
  'github.com/metacubex/http': 'BSD-3-Clause',
  'github.com/metacubex/quic-go': 'MIT',
  'github.com/metacubex/sing-tun': 'GPL-3.0-or-later',
  'github.com/metacubex/tailscale': 'BSD-3-Clause',
  'github.com/metacubex/tls': 'BSD-3-Clause',
  'github.com/miekg/dns': 'BSD-3-Clause',
  'github.com/oschwald/maxminddb-golang': 'ISC',
  'github.com/sirupsen/logrus': 'MIT',
  'go.yaml.in/yaml/v3': 'MIT, Apache-2.0',
  'golang.org/x/sys': 'BSD-3-Clause',
  'google.golang.org/protobuf': 'BSD-3-Clause'
};

// ohpm 包的许可证取自已安装包自己的 oh-package.json5，取不到返回空串。
function ohPackageLicense(pkg) {
  const manifest = path.join(ROOT, 'oh_modules', ...pkg.split('/'), 'oh-package.json5');
  try {
    const match = fs.readFileSync(manifest, 'utf8').match(/"license"\s*:\s*"([^"]+)"/);
    return match ? match[1].trim() : '';
  } catch {
    return '';
  }
}

function collectOssComponents() {
  const items = [
    { name: 'mihomo (Clash Meta)', license: 'GPL-3.0', url: 'https://github.com/MetaCubeX/mihomo' },
    { name: 'gVisor', license: 'Apache-2.0', url: 'https://github.com/google/gvisor' },
    { name: 'quickjs-ng', license: 'MIT', url: 'https://github.com/quickjs-ng/quickjs' },
    { name: 'CodeMirror 6', license: 'MIT', url: 'https://codemirror.net' }
  ];
  const seen = new Set(items.map(i => i.name.toLowerCase()));
  const goModPath = path.join(ROOT, 'core', 'go.mod');
  if (fs.existsSync(goModPath)) {
    const text = fs.readFileSync(goModPath, 'utf8');
    let inRequire = false;
    for (const rawLine of text.split('\n')) {
      const line = rawLine.trim();
      if (line.startsWith('require (')) { inRequire = true; continue; }
      if (inRequire && line === ')') { inRequire = false; continue; }
      if (!inRequire || line === '' || line.startsWith('//') || line.includes('// indirect')) { continue; }
      const parts = line.split(/\s+/);
      if (parts.length < 2) { continue; }
      const mod = parts[0];
      if (seen.has(mod.toLowerCase())) { continue; }
      seen.add(mod.toLowerCase());
      items.push({ name: mod, license: GO_MODULE_LICENSES[mod] ?? '', url: `https://${mod}` });
    }
  }
  const ohPkgPath = path.join(ROOT, 'oh-package.json5');
  if (fs.existsSync(ohPkgPath)) {
    const text = fs.readFileSync(ohPkgPath, 'utf8');
    for (const match of text.matchAll(/"(@[^"]+|[^"]+)":\s*"([\^~]?\d[^"]*)"/g)) {
      const pkg = match[1];
      if (pkg === 'modelVersion' || seen.has(pkg.toLowerCase())) { continue; }
      seen.add(pkg.toLowerCase());
      items.push({ name: pkg, license: ohPackageLicense(pkg), url: '' });
    }
  }
  const unknown = items.filter(item => item.license === '').map(item => item.name);
  if (unknown.length > 0) {
    if (STRICT) {
      throw new Error(`以下依赖缺少许可证信息，请在 GO_MODULE_LICENSES 中登记：${unknown.join(', ')}`);
    }
    console.warn(`警告：以下依赖缺少许可证信息，关于页将显示为未知：${unknown.join(', ')}`);
  }
  return items;
}

assertFullGitHistory();
fs.mkdirSync(RAWFILE_DIR, { recursive: true });
const existingContributors = readExistingContributors(RAWFILE_DIR);
const { code, totalCommits } = collectCodeContributors(existingContributors);
const { issues, totalIssues } = collectIssueContributors(existingContributors);
const contributorsPayload = {
  generatedAt: new Date().toISOString().slice(0, 10),
  totalCommits,
  totalIssues,
  milestones: [
    { progress: 0.0, label: '首个原型 · 原生鸿蒙起步' },
    { progress: 0.25, label: 'TUN 内核与多配置管理' },
    { progress: 0.5, label: '访问控制与实况窗保活' },
    { progress: 0.75, label: '实时连接、DNS 与诊断体系' },
    { progress: 0.9, label: '工具 v3 全面重构' }
  ],
  code,
  issues
};
fs.writeFileSync(
  path.join(RAWFILE_DIR, 'contributors.json'),
  JSON.stringify(contributorsPayload, null, 2) + '\n',
  'utf8'
);

const ossPayload = collectOssComponents();
fs.writeFileSync(
  path.join(RAWFILE_DIR, 'oss-licenses.json'),
  JSON.stringify(ossPayload, null, 2) + '\n',
  'utf8'
);

console.log(`Generated contributors.json (code=${code.length}, issues=${issues.length}, commits=${totalCommits}, issuesTotal=${totalIssues}) and oss-licenses.json (${ossPayload.length} items)`);
