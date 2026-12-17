// 内核 controller 的一次性查询和设置；推送类数据（流量等）在 Traffic.ets。
import { http } from '@kit.NetworkKit';
import { call } from '../shared/ControllerRequest';

export { call };

// 能选出实际节点的代理组类型，见 mihomo adapter/outboundgroup。
const GROUP_TYPES: string[] = ['Selector', 'URLTest', 'Fallback', 'LoadBalance'];

export type OutboundMode = 'rule' | 'global' | 'direct';

interface ModeBody {
  mode: string;
}


export interface RuntimeStatus {
  profile: string;
  running: boolean;
  intent: 'started' | 'stopped';
  forward: 'stopped' | 'preparing' | 'running' | 'paused' | 'interrupted' | 'failed';
  sessionMode: 'tun' | 'proxyOnly';
  listenersOpen: boolean;
  skippedMixedPort?: number;
  tunAttached: boolean;
  vpnCreated: boolean;
  startedAt: number;
  bootId: string;
  revision: number;
  configRevision: number;
  panelOpen?: boolean;
  // 外部控制器监听地址及其地址、密钥是否读自配置；开关关闭时没有地址（ADR-0056）。
  panelAddress?: string;
  panelAddressFromProfile?: boolean;
  panelSecretFromProfile?: boolean;
  profileExtension?: string;
  standardRulesRevision?: string;
  version: string;
  mode: OutboundMode;
}

interface ReloadBody {
  profile: string;
  path: string;
  expectedProfile?: string;
}

interface DelayHistory {
  delay: number;
  time?: string;
}

interface DelayExtra {
  history?: DelayHistory[];
}

interface ProxyInfo {
  name: string;
  type: string;
  testUrl?: string;
  url?: string;
  history?: DelayHistory[];
  extra?: Record<string, DelayExtra>;
  hidden?: boolean;
}

interface ProxySummaryReference {
  id: string;
  name: string;
}

interface ProxiesResponse {
  groups?: string[];
  proxies: Record<string, ProxySummaryReference>;
  nodes: Record<string, ProxyInfo>;
  members: Record<string, ProxySummaryReference[]>;
  actual: Record<string, string>;
  retired?: Record<string, boolean>;
}

/** 代理组概况：主代理组（配置里排第一的组）当前选中的节点，以及全部组名。delay 为 0 表示还没测过或超时。 */
export interface GroupSummary {
  group: string;
  node: string;
  nodeId: string;
  testUrl: string;
  type: string; // 节点协议
  delay: number;
  retired: boolean;
  groups: string[]; // 按配置顺序
}

// /configs 的字段名带连字符（mixed-port），按 Record 读。
async function configs(filesDir: string): Promise<Record<string, Object>> {
  return JSON.parse(await call(filesDir, http.RequestMethod.GET, '/configs')) as Record<string, Object>;
}

export async function getMode(filesDir: string): Promise<OutboundMode> {
  return ((await configs(filesDir))['mode'] as string).toLowerCase() as OutboundMode;
}

/** 立即改运行中的内核，热切换后也保持（ADR-0010）。下次连接用的值由 Connection 写进 runtime.json。 */
export async function setMode(filesDir: string, mode: OutboundMode): Promise<void> {
  const body: ModeBody = { mode: mode };
  await call(filesDir, http.RequestMethod.PATCH, '/arkclash/configs', JSON.stringify(body));
}

export async function getAllowLan(filesDir: string): Promise<boolean> {
  return ((await configs(filesDir))['allow-lan'] as boolean | undefined) ?? false;
}

/** 局域网内其他设备能否连本机的代理端口。和 setMode 一样，热切换后保持。 */
export async function setAllowLan(filesDir: string, allow: boolean): Promise<void> {
  const body: Record<string, boolean> = { 'allow-lan': allow };
  await call(filesDir, http.RequestMethod.PATCH, '/arkclash/configs', JSON.stringify(body));
}

/** 正在运行的配置编号（ADR-0010）。 */
export async function getRunningProfile(filesDir: string): Promise<string> {
  return (await getRuntimeStatus(filesDir)).profile;
}

export async function getRuntimeStatus(filesDir: string): Promise<RuntimeStatus> {
  return JSON.parse(await call(filesDir, http.RequestMethod.GET, '/arkclash/status')) as RuntimeStatus;
}

/** 在后台预先下载 path 里的 rule-provider（core/prefetch.go）。 */
export async function prefetchProfile(filesDir: string, path: string): Promise<void> {
  const body: Record<string, string> = { 'path': path };
  await call(filesDir, http.RequestMethod.POST, '/arkclash/prefetch', JSON.stringify(body), 120000);
}

/** 热切换到 path（配置目录下的文件）；内核解析失败时抛出它的错误信息，原配置不变。 */
export async function reloadProfile(filesDir: string, profile: string, path: string,
  expectedProfile?: string): Promise<void> {
  const body: ReloadBody = { profile: profile, path: path, expectedProfile: expectedProfile };
  // 新配置里有没下载过的 proxy-provider 时，内核要等它下载完。
  await call(filesDir, http.RequestMethod.POST, '/arkclash/reload', JSON.stringify(body), 60000);
}

export interface ProxyListeners {
  mixed: number;
  httpProxyPort: number;
  allowLan: boolean;
}

export async function getProxyListeners(filesDir: string): Promise<ProxyListeners> {
  const c = await configs(filesDir);
  const mixed = (c['mixed-port'] as number | undefined) ?? 0;
  return {
    mixed: mixed,
    httpProxyPort: mixed > 0 ? mixed : (c['port'] as number | undefined) ?? 0,
    allowLan: c['allow-lan'] === true
  };
}

/** 局域网共享所用的 HTTP 代理端口，0 表示未开放；出口与服务探测使用 /arkclash/probe。 */
export async function getProxyPort(filesDir: string): Promise<number> {
  return (await getProxyListeners(filesDir)).httpProxyPort;
}

/** 代理组及其选中节点的快照：getMainGroup、getGroupRows 共用同一份 /arkclash/proxies 解析。 */
interface GroupGraph {
  graph: ProxiesResponse;
  groups: string[]; // 当前模式下可见的组，按配置顺序
}

async function loadGroupGraph(filesDir: string): Promise<GroupGraph | undefined> {
  const mode = await getMode(filesDir);
  if (mode === 'direct') {
    return undefined;
  }
  const graph = JSON.parse(await call(filesDir, http.RequestMethod.GET, '/arkclash/proxies')) as ProxiesResponse;
  const isGroup = (name: string): boolean => {
    const ref = graph.proxies[name];
    return ref !== undefined && GROUP_TYPES.includes(graph.nodes[ref.id]?.type ?? '');
  };
  const order = graph.groups ?? graph.members['GLOBAL']?.map((ref: ProxySummaryReference): string => ref.name) ??
    Object.keys(graph.proxies);
  const visible = order.filter((name: string): boolean => name !== 'GLOBAL' && isGroup(name) &&
    graph.nodes[graph.proxies[name].id].hidden !== true);
  const groups = mode === 'global' && isGroup('GLOBAL') ? ['GLOBAL', ...visible] : visible;
  return groups.length === 0 ? undefined : { graph: graph, groups: groups };
}

interface ResolvedNode {
  nodeId: string;
  node?: ProxyInfo;
  // 链条停在没有当前节点的组上（如负载均衡）时，记下这个组，界面用它代替节点名。
  through?: ProxyInfo;
  testUrl: string;
  retired: boolean;
}

function validDelayUrl(candidate: string | undefined): string {
  if (candidate === undefined) {
    return '';
  }
  return new RegExp('^https?://[^\\s/]+(?:/[^\\s]*)?$').test(candidate) ? candidate : '';
}

function groupTestUrl(info: ProxyInfo | undefined): string {
  const explicit = validDelayUrl(info?.testUrl);
  return explicit !== '' ? explicit : validDelayUrl(info?.url);
}

/** 顺着嵌套的组一路找到真正选中的节点与生效测速地址；成环或断链时 node 为空。 */
function resolveSelectedNode(graph: ProxiesResponse, group: string, defaultTestUrl: string = ''): ResolvedNode {
  const rootRef = graph.proxies[group];
  const rootNode = rootRef !== undefined ? graph.nodes[rootRef.id] : undefined;
  let testUrl = groupTestUrl(rootNode);
  if (testUrl === '') {
    testUrl = validDelayUrl(defaultTestUrl);
  }
  let actualId = graph.actual[group] ?? '';
  let node: ProxyInfo | undefined = graph.nodes[actualId];
  let retired = graph.retired?.[actualId] === true;
  const seen: Set<string> = new Set<string>([group]);
  let through: ProxyInfo | undefined = undefined;
  while (node !== undefined && GROUP_TYPES.includes(node.type)) {
    const nestedUrl = groupTestUrl(node);
    if (nestedUrl !== '') {
      testUrl = nestedUrl;
    }
    if (seen.has(node.name)) {
      node = undefined;
      through = undefined;
      break;
    }
    seen.add(node.name);
    actualId = graph.actual[node.name] ?? '';
    retired = retired || graph.retired?.[actualId] === true;
    through = node;
    node = graph.nodes[actualId];
  }
  return { nodeId: node !== undefined ? actualId : '', node: node, through: node === undefined ? through : undefined,
    testUrl: testUrl, retired: retired };
}

// 测速结果按测试地址分开记在 extra 里（与代理页 ProxyTests.seed 口径一致）；未指定地址时退回到时间最新的一条。
function lastDelay(node: ProxyInfo | undefined, testUrl: string = ''): number {
  if (node === undefined) {
    return 0;
  }
  if (testUrl !== '') {
    const history = node.extra?.[testUrl]?.history ?? [];
    return history.length > 0 ? history[history.length - 1]?.delay ?? 0 : 0;
  }
  let latest: DelayHistory | undefined = undefined;
  const histories: DelayHistory[][] = [node.history ?? []];
  const extra = node.extra ?? {};
  for (const url of Object.keys(extra)) {
    histories.push(extra[url].history ?? []);
  }
  for (const history of histories) {
    const last = history.length > 0 ? history[history.length - 1] : undefined;
    if (last !== undefined && (latest === undefined || (last.time ?? '') > (latest.time ?? ''))) {
      latest = last;
    }
  }
  return latest?.delay ?? 0;
}

export async function getMainGroup(filesDir: string, defaultTestUrl: string = ''): Promise<GroupSummary | undefined> {
  const loaded = await loadGroupGraph(filesDir);
  if (loaded === undefined) {
    return undefined;
  }
  const group = loaded.groups[0];
  const resolved = resolveSelectedNode(loaded.graph, group, defaultTestUrl);
  const shown = resolved.node ?? resolved.through;
  return { group: group, node: shown?.name ?? '', nodeId: resolved.nodeId, testUrl: resolved.testUrl,
    type: shown?.type ?? '', delay: lastDelay(shown, resolved.testUrl), retired: resolved.retired,
    groups: loaded.groups };
}

/** 首页代理组卡的一行：组名、当前选中的节点和它最近一次的延迟（0 未测、-1 超时、-2 失败）。 */
export interface GroupRow {
  name: string;
  node: string;
  nodeId: string;
  testUrl: string;
  delay: number;
}

export async function getGroupRows(filesDir: string, defaultTestUrl: string = ''): Promise<GroupRow[] | undefined> {
  const loaded = await loadGroupGraph(filesDir);
  if (loaded === undefined) {
    return undefined;
  }
  return loaded.groups.map((name: string): GroupRow => {
    const resolved = resolveSelectedNode(loaded.graph, name, defaultTestUrl);
    const shown = resolved.node ?? resolved.through;
    return { name: name, node: shown?.name ?? '', nodeId: resolved.nodeId, testUrl: resolved.testUrl,
      delay: lastDelay(shown, resolved.testUrl) };
  });
}
