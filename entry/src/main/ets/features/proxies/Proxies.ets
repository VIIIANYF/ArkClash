import { connection } from '../../client/Connection';
import { requestTailscaleLogin, RuntimeProxyTarget } from '../../client/LocalProxyCore';
import { ProfileEvent, ProfileEvents } from '../../client/ProfileCommands';
import { ProxySnapshot, PROXY_TEST_URL, readOfflineProxies, readOnlineProxies } from '../../client/Proxies';
import { KeyedListSource } from '../../components/KeyedListSource';
import {
  proxyColumnCount, proxyGroupNames,
  ProxyStyle, ProxyViewState, validProxyView
} from './ProxyLogic';
import { ProxyAppearance } from './ProxyAppearance';
import { ProxyViewPatch } from './ProxyPreferences';
import { ProxySelectionSession } from './ProxySelection';
import { ProxyTestSession } from './ProxyTests';
import {
  applyProxyDelayViews, buildProxyViews, ProxyBrowserInput, ProxyGroupView, ProxyLocateTarget, ProxyNodeRow,
  ProxyNodeView, syncProxyGroupRows
} from './ProxyView';

// 定位到的节点高亮这么久后自己褪去。
const LOCATE_PULSE_MS = 1200;
// 切回已缓存的代理页签时，等页签滑动转场结束后再发起后台刷新与事件订阅，避免占用转场主线程。
const TAB_RETURN_REFRESH_DELAY_MS = 260;
// 离屏预热当前选中配置的代理快照：短延迟避开首帧并合并连续切配置点击，且不订阅事件流或发起测速。
const PRELOAD_DELAY_MS = 120;

function isReloadingSnapshotError(error: Object): boolean {
  const message = (error as Error)?.message ?? '';
  return message === 'proxy_profile_changed' || message === 'proxy_snapshot_changed';
}


// 左右列各有自己的原生索引和滚动偏移，共享同一批分组对象、选择与测速会话。
export class ProxyLane extends KeyedListSource<ProxyGroupView> {
  readonly offsets: Map<string, number> = new Map<string, number>();
}

@ObservedV2
export class ProxyBrowser {
  @Trace groups: ProxyGroupView[] = [];
  @Trace query: string = '';
  @Trace currentGroup: string = '';
  @Trace loading: boolean = false;
  /** 当前配置至少完成过一次快照读取、明确报错或确认无配置；为 false 时不展示空状态，避免切页先闪 Empty。 */
  @Trace settled: boolean = false;
  @Trace loadError: boolean = false;
  @Trace stale: boolean = false;
  @Trace notice: string = '';
  @Trace noticeVersion: number = 0;
  @Trace online: boolean = false;
  @Trace offlineWritable: boolean = false;
  @Trace totalGroups: number = 0;
  readonly primary: ProxyLane = new ProxyLane();
  readonly secondary: ProxyLane = new ProxyLane();
  @Trace split: boolean = false;
  @Trace layoutVersion: number = 0;
  @Trace appearance: ProxyAppearance = new ProxyAppearance((): void => this.rebuild());
  private input?: ProxyBrowserInput;
  private snapshot?: ProxySnapshot;
  private located: ProxyNodeView | undefined = undefined;
  private locateTimer: number = -1;
  private view: ProxyViewState = { expanded: [], currentGroup: '' };
  private preferencesLoaded: boolean = false;
  private availableWidth: number = 360;
  private refreshSequence: number = 0;
  private refreshTimer: number = -1;
  private preloadTimer: number = -1;
  private activeProfile: string = '';
  private contextEpoch: number = 0;
  private snapshotEpoch: number = -1;
  private loginRequest?: RuntimeProxyTarget;
  private mutation: number = 0;
  private selection: ProxySelectionSession = new ProxySelectionSession((): void => {
    this.mutation++;
    this.rebuild();
  }, (notice: string): void => { this.notice = notice; }, (): void => { this.refresh(); },
    (clearPin: boolean, groupType: string): void => this.announceSelection(clearPin, groupType));
  private tests: ProxyTestSession = new ProxyTestSession((rebuild: boolean): void => {
    if (rebuild) {
      this.rebuild();
    } else {
      applyProxyDelayViews(this.groups, this.tests.latest, this.tests.phases, this.tests.testingGroups);
    }
  }, (notice: string): void => { this.notice = notice; });
  private events: ProfileEvents = new ProfileEvents((event: ProfileEvent): void => {
    if ((event.type === 'updated' && event.ok === true) ||
      ((event.type === 'reloaded' || event.type === 'providers') && event.profile === this.input?.profile)) {
      this.refresh();
    }
  });

  get style(): ProxyStyle {
    return this.appearance.style;
  }

  get preferenceError(): boolean {
    return this.appearance.error;
  }

  private defaultTestUrl(): string {
    return this.input?.defaultTestUrl ?? PROXY_TEST_URL;
  }

  configure(input: ProxyBrowserInput): void {
    const previous = this.input;
    const transientEmpty = input.profile === '' && input.resolving === true;
    const changedProfile = !transientEmpty && this.activeProfile !== input.profile;
    const changedTestUrl = (previous?.defaultTestUrl ?? PROXY_TEST_URL) !== (input.defaultTestUrl ?? PROXY_TEST_URL);
    const changedContext = changedProfile || transientEmpty || previous?.online !== input.online ||
      previous?.offlineWritable !== input.offlineWritable ||
      previous?.bootId !== input.bootId || previous?.configRevision !== input.configRevision ||
      (!input.online && previous?.summary?.revision !== input.summary?.revision);
    const refresh = changedContext || previous?.mode !== input.mode ||
      previous?.summary !== input.summary || previous?.ready !== input.ready || previous?.visible !== input.visible;
    this.input = input;
    if (input.visible && previous?.visible !== true) {
      this.preferencesLoaded = false;
    }
    this.online = input.online;
    this.offlineWritable = input.offlineWritable;
    if (changedContext || !input.visible) {
      this.loginRequest = undefined;
    }
    if (changedContext) {
      this.contextEpoch++;
      this.refreshSequence++;
      this.tests.cancel(true);
      this.selection.clear();
    } else if (changedTestUrl) {
      this.tests.cancel(false);
    }
    this.cancelDeferredRefresh();
    this.cancelPreload();
    this.selection.unobserve();
    this.events.stop();
    if (transientEmpty) {
      // 核心刚就绪、running 尚未返回时保留已有代理组在屏上，通过 contextEpoch++ 拦截过时写入。
      this.loading = false;
      this.tests.cancel();
      return;
    }
    this.activeProfile = input.profile;
    if (changedProfile) {
      this.snapshot = undefined;
      this.snapshotEpoch = -1;
      this.clearLocated();
      this.groups = [];
      this.publishGroups();
      this.totalGroups = 0;
      this.currentGroup = '';
      this.view = { expanded: [], currentGroup: '' };
      this.preferencesLoaded = false;
      this.notice = '';
      this.loadError = false;
      this.stale = false;
      this.settled = input.profile === '';
    } else if (input.profile === '') {
      this.settled = true;
    }
    if (!input.visible) {
      this.refreshSequence++;
      this.loading = false;
      this.tests.cancel();
      this.schedulePreload();
      return;
    }
    this.selection.observe((): ProxySnapshot | undefined =>
      this.snapshotEpoch === this.contextEpoch ? this.snapshot : undefined);
    const returningTab = previous?.visible === false && !changedContext && !changedTestUrl && !input.picker &&
      this.snapshot !== undefined && this.snapshotEpoch === this.contextEpoch &&
      this.snapshot.online === input.online && previous?.mode === input.mode &&
      previous?.summary === input.summary && previous?.ready === input.ready;
    if (returningTab) {
      if (this.snapshot !== undefined) {
        this.tests.seed(this.snapshot, this.defaultTestUrl());
        applyProxyDelayViews(this.groups, this.tests.latest, this.tests.phases, this.tests.testingGroups);
      }
      this.refreshTimer = setTimeout((): void => {
        this.refreshTimer = -1;
        if (this.input?.visible !== true) {
          return;
        }
        if (this.input.online) {
          this.events.start(this.input.context.filesDir);
        }
        this.refresh();
      }, TAB_RETURN_REFRESH_DELAY_MS);
      return;
    }
    if (input.online) {
      this.events.start(input.context.filesDir);
    }
    if (refresh || this.snapshot === undefined) {
      this.refresh();
    } else if (changedTestUrl && this.snapshot !== undefined) {
      this.tests.seed(this.snapshot, this.defaultTestUrl());
      this.rebuild();
    }
  }

  private cancelDeferredRefresh(): void {
    if (this.refreshTimer !== -1) {
      clearTimeout(this.refreshTimer);
      this.refreshTimer = -1;
    }
  }

  private cancelPreload(): void {
    if (this.preloadTimer !== -1) {
      clearTimeout(this.preloadTimer);
      this.preloadTimer = -1;
    }
  }

  private needsPreload(input: ProxyBrowserInput): boolean {
    if (input.visible || input.picker || input.profile === '' || (!input.online && input.summary === undefined)) {
      return false;
    }
    if (this.snapshot === undefined) {
      return true;
    }
    // 离屏期间发生离线切在线、配置热重载或出站模式变化时，后台更新缓存快照，避免切入代理页签时整列节点与延迟跳变。
    return this.snapshotEpoch !== this.contextEpoch ||
      this.snapshot.online !== input.online ||
      this.snapshot.mode !== input.mode;
  }

  private schedulePreload(): void {
    const input = this.input;
    if (input === undefined || !this.needsPreload(input)) {
      return;
    }
    this.preloadTimer = setTimeout((): void => {
      this.preloadTimer = -1;
      const current = this.input;
      if (current === undefined || !this.needsPreload(current)) {
        return;
      }
      const sequence = ++this.refreshSequence;
      const mutation = this.mutation;
      this.loadSnapshot(current, sequence, mutation, true).catch((): void => {});
    }, PRELOAD_DELAY_MS);
  }

  suspend(): void {
    this.cancelDeferredRefresh();
    this.cancelPreload();
    this.clearLocated();
    this.refreshSequence++;
    this.loginRequest = undefined;
    this.selection.unobserve();
    this.events.stop();
    this.tests.cancel();
    this.loading = false;
    if (this.input !== undefined) {
      this.input.visible = false;
    }
  }

  async refresh(): Promise<void> {
    this.cancelDeferredRefresh();
    this.cancelPreload();
    const input = this.input;
    if (input === undefined || !input.visible || input.profile === '') {
      return;
    }
    if (input.online) {
      this.events.start(input.context.filesDir);
    }
    const sequence = ++this.refreshSequence;
    const mutation = this.mutation;
    await this.loadSnapshot(input, sequence, mutation, false);
  }

  private async loadSnapshot(input: ProxyBrowserInput, sequence: number, mutation: number,
    silent: boolean): Promise<void> {
    if (!silent) {
      this.loading = this.snapshot === undefined;
      if (this.snapshot === undefined) {
        this.loadError = false;
      }
    }
    try {
      // 偏好读取与快照拉取并行，减少首次进入或切配置后的等待帧数。
      const viewPromise: Promise<void> = this.preferencesLoaded ? Promise.resolve() :
        this.appearance.load(input.context, input.profile, (): boolean => sequence === this.refreshSequence)
          .then((view: ProxyViewState): void => {
            if (sequence === this.refreshSequence) {
              this.view = view;
              this.preferencesLoaded = true;
            }
          })
          .catch((): void => {
            if (sequence === this.refreshSequence) {
              this.appearance.error = true;
              this.preferencesLoaded = true;
            }
          });
      let snapshot: ProxySnapshot;
      let previewOnly = false;
      if (input.online) {
        try {
          snapshot = await readOnlineProxies(input.context.filesDir, input.profile, input.summary);
        } catch (onlineError) {
          if (isReloadingSnapshotError(onlineError as Object) && input.summary !== undefined) {
            if (silent && this.snapshot !== undefined && this.snapshot.profile === input.profile && this.snapshot.online) {
              // 离屏热重载短暂冲突时保留已有在线快照，等待新 configRevision 触发下一次预热，避免回退为离线未测状态。
              return;
            }
            // 核心热切换配置期间先用只读本地摘要渲染代理组，待 reloaded / configRevision 就绪后原地升级。
            snapshot = await readOfflineProxies(input.context.filesDir, input.profile, input.summary, input.mode, false);
            previewOnly = true;
          } else {
            throw onlineError as Error;
          }
        }
      } else if (!input.offlineWritable && this.snapshot !== undefined && this.snapshot.profile === input.profile) {
        const cached = this.snapshot;
        snapshot = {
          profile: cached.profile, bootId: cached.bootId, revision: cached.revision, configRevision: cached.configRevision,
          online: false, offlineWritable: false, mode: input.mode, nodes: cached.nodes, memberNodes: cached.memberNodes,
          actualNodes: cached.actualNodes, groups: cached.groups, selected: cached.selected
        };
      } else if (input.summary !== undefined) {
        snapshot = await readOfflineProxies(input.context.filesDir, input.profile, input.summary, input.mode,
          input.offlineWritable);
      } else {
        if (!input.ready || silent) {
          return;
        }
        throw new Error('proxy_summary_unavailable');
      }
      await viewPromise;
      if (sequence !== this.refreshSequence || input.profile !== this.input?.profile || mutation !== this.mutation) {
        return;
      }
      if (this.snapshot?.revision !== snapshot.revision || this.snapshot?.bootId !== snapshot.bootId ||
        this.snapshot?.configRevision !== snapshot.configRevision || this.snapshot?.online !== snapshot.online ||
        this.snapshot?.offlineWritable !== snapshot.offlineWritable) {
        this.tests.cancel(true);
        this.contextEpoch++;
      }
      const names = proxyGroupNames(snapshot);
      if (this.snapshot === undefined && names.includes(input.initialGroup)) {
        this.view.currentGroup = input.initialGroup;
      }
      this.snapshot = snapshot;
      this.snapshotEpoch = previewOnly ? -1 : this.contextEpoch;
      this.view = validProxyView(this.view, names, snapshot.mode);
      this.tests.seed(snapshot, this.defaultTestUrl());
      this.loadError = false;
      this.stale = false;
      this.settled = true;
      this.rebuild();
    } catch (e) {
      if (!silent && sequence === this.refreshSequence) {
        this.loadError = true;
        this.stale = this.snapshot !== undefined;
        this.settled = true;
      }
    } finally {
      if (!silent && sequence === this.refreshSequence) {
        this.loading = false;
      }
    }
  }

  setQuery(query: string): void {
    this.query = query;
    this.rebuild();
  }

  resize(groupWidth: number, split: boolean, beforeReflow: () => void): boolean {
    if (groupWidth <= 0) { return false; }
    const columns = proxyColumnCount(groupWidth, this.style.layout);
    const rewrap = columns !== proxyColumnCount(this.availableWidth, this.style.layout);
    this.availableWidth = groupWidth;
    if (!rewrap && this.split === split) { return false; }
    beforeReflow();
    if (rewrap) {
      for (const group of this.groups) {
        if (group.expanded) {
          syncProxyGroupRows(group, columns, this.style, false);
        }
      }
    }
    if (this.split !== split) {
      this.split = split;
      this.publishGroups();
    }
    this.layoutVersion++;
    return true;
  }

  private publishGroups(): void {
    const count = this.groups.length;
    const cut = this.split ? Math.ceil(count / 2) : count;
    this.primary.replace(cut === count ? this.groups : this.groups.slice(0, cut));
    if (cut < count || this.secondary.totalCount() > 0) {
      this.secondary.replace(this.groups.slice(cut));
    }
  }

  toggleGroup(name: string): void {
    if (this.query.trim() !== '') { return; }
    const expanded = this.view.expanded.includes(name) ?
      this.view.expanded.filter((candidate: string): boolean => candidate !== name) : [...this.view.expanded, name];
    this.view = { expanded: expanded, currentGroup: this.view.currentGroup };
    this.persistView(expanded, undefined);
    // 仅原地更新目标分组的展开态与行列表，避免折叠首帧重算全部代理组并触发 groups 监听。
    const target = this.groups.find((group: ProxyGroupView): boolean => group.name === name);
    if (this.snapshot !== undefined && target !== undefined) {
      const picker = this.input?.picker ?? false;
      target.expanded = picker || this.query.trim() !== '' || expanded.includes(name);
      syncProxyGroupRows(target, proxyColumnCount(this.availableWidth, this.style.layout), this.style, picker);
      return;
    }
    this.rebuild();
  }

  choose(group: string, node: string): void {
    this.select(group, node, false);
  }

  clearPin(group: string): void {
    this.select(group, '', true);
  }

  // 选择已经存下，但要说明什么时候起作用；自动类型的组另报首选的变化。
  private announceSelection(clearPin: boolean, groupType: string): void {
    if (!connection.connected) {
      this.notice = 'savedForConnect';
    } else if (this.input?.mode === 'direct') {
      this.notice = 'savedForRule';
    } else if (groupType !== 'Selector') {
      this.notice = clearPin ? 'unpinned' : 'pinned';
    }
  }

  private beginAction(): void {
    this.notice = '';
    this.noticeVersion++;
  }

  private select(group: string, node: string, clearPin: boolean): void {
    this.beginAction();
    const snapshot = this.snapshot;
    const input = this.input;
    if (snapshot === undefined || input === undefined || !input.visible || connection.coreStarting || this.loadError ||
      snapshot.online !== input.online || snapshot.offlineWritable !== input.offlineWritable ||
      (!input.online && !input.offlineWritable) || this.snapshotEpoch !== this.contextEpoch) {
      this.notice = 'notReady';
      return;
    }
    const epoch = this.contextEpoch;
    const stillCurrent = (): boolean => epoch === this.contextEpoch && this.input?.profile === snapshot.profile &&
      this.input?.online === snapshot.online && this.input?.offlineWritable === snapshot.offlineWritable &&
      (snapshot.online ? connection.coreReady : connection.offlineWritable);
    if (clearPin) {
      this.selection.clearPin(input.context.filesDir, snapshot, group, this.appearance.closeConnections, stillCurrent);
    } else {
      this.selection.choose(input.context.filesDir, snapshot, group, node, this.appearance.closeConnections, stillCurrent);
    }
  }

  test(group: string, node: string = ''): void {
    this.beginAction();
    if (this.input?.visible === true && this.snapshot?.online === true && connection.coreReady &&
      !connection.coreStarting && !this.loadError && this.snapshotEpoch === this.contextEpoch) {
      this.tests.start(this.input.context.filesDir, this.snapshot, group, this.query, node, this.defaultTestUrl());
    } else {
      this.notice = this.online ? 'notReady' : 'offline';
    }
  }

  async loginTailscale(group: string, id: string): Promise<void> {
    const input = this.input;
    const snapshot = this.snapshot;
    const node = snapshot?.memberNodes[group]?.[id];
    if (this.loginRequest?.id === id && this.loginRequest.group === group) {
      return;
    }
    this.beginAction();
    if (input?.visible !== true || !snapshot?.online || this.loadError || this.snapshotEpoch !== this.contextEpoch ||
      !connection.coreReady || connection.coreStarting || connection.bootId !== snapshot.bootId ||
      connection.configRevision !== snapshot.configRevision || node === undefined || node.retired ||
      node.type.toLowerCase() !== 'tailscale') {
      this.notice = 'notReady';
      return;
    }
    const target: RuntimeProxyTarget = { bootId: snapshot.bootId, configRevision: snapshot.configRevision,
      group: group, id: id };
    this.loginRequest = target;
    const epoch = this.contextEpoch;
    const current = (): boolean => this.loginRequest === target && epoch === this.contextEpoch &&
      connection.coreReady && connection.bootId === target.bootId && connection.configRevision === target.configRevision;
    try {
      const result = await requestTailscaleLogin(input.context.filesDir, target);
      if (!current()) { return; }
      if (result.state === 'authorize' && result.authUrl !== undefined) {
        await input.context.openLink(result.authUrl);
      } else {
        this.notice = `tailscale-${result.state}`;
      }
    } catch (error) {
      if (current()) {
        this.notice = (error as Error).message === 'proxy_stale_config' ? 'tailscale-stale' : 'tailscale-failed';
      }
    } finally {
      if (this.loginRequest === target) { this.loginRequest = undefined; }
    }
  }

  locate(groupName: string): ProxyLocateTarget | undefined {
    this.beginAction();
    const groupIndex = this.groups.findIndex((group: ProxyGroupView): boolean => group.name === groupName);
    const group = this.groups[groupIndex];
    const index = group?.nodes.findIndex((card: ProxyNodeView): boolean => card.pinned || card.selected) ?? -1;
    if (group === undefined || index < 0) {
      this.notice = 'filtered';
      return undefined;
    }
    this.clearLocated();
    const card = group.nodes[index];
    card.located = true;
    this.located = card;
    this.locateTimer = setTimeout((): void => this.clearLocated(), LOCATE_PULSE_MS);
    if (!group.expanded && this.input?.picker !== true) {
      this.toggleGroup(groupName);
    }
    const rowIndex = this.groups[groupIndex].rows.values()
      .findIndex((row: ProxyNodeRow): boolean => row.nodes.includes(card));
    return { groupIndex: groupIndex, rowIndex: Math.max(0, rowIndex) };
  }

  private clearLocated(): void {
    if (this.locateTimer !== -1) {
      clearTimeout(this.locateTimer);
      this.locateTimer = -1;
    }
    if (this.located !== undefined) {
      this.located.located = false;
      this.located = undefined;
    }
  }

  changeStyle(style: ProxyStyle): void {
    if (this.input !== undefined) {
      this.appearance.change(this.input.context, style);
    }
  }

  async startCore(): Promise<void> {
    const input = this.input;
    if (input === undefined || !input.visible || connection.coreStarting) {
      return;
    }
    this.beginAction();
    try {
      await connection.ensureReady(input.context, false);
      if (this.input !== undefined && this.input.visible) {
        this.configure({
          context: this.input.context, profile: this.input.profile, summary: this.input.summary,
          ready: this.input.ready, visible: true, online: connection.coreReady,
          offlineWritable: connection.offlineWritable, bootId: connection.bootId,
          configRevision: connection.configRevision,
          mode: connection.mode === '' ? 'rule' : connection.mode,
          picker: this.input.picker, initialGroup: this.input.initialGroup,
          defaultTestUrl: this.input.defaultTestUrl
        });
        await this.refresh();
      }
    } catch (e) {
      this.notice = 'notReady';
    }
  }

  async retryPreferences(): Promise<void> {
    const input = this.input;
    if (input === undefined) {
      return;
    }
    const epoch = this.contextEpoch;
    const stillCurrent = (): boolean => this.input?.profile === input.profile && epoch === this.contextEpoch;
    try {
      const retry = this.appearance.retry(input.context, input.profile, stillCurrent);
      const version = this.appearance.viewIntentVersion;
      const view = await retry;
      if (stillCurrent() && version === this.appearance.viewIntentVersion && view !== undefined) {
        this.view = view;
        this.rebuild();
      }
    } catch (e) {
      if (stillCurrent()) {
        this.appearance.error = true;
      }
    }
  }

  private persistView(expanded: string[] | undefined, current: string | undefined): void {
    const input = this.input;
    if (input === undefined) {
      return;
    }
    const patch: ProxyViewPatch = { expanded: expanded, currentGroup: current };
    this.appearance.persistView(input.context, input.profile, patch,
      (): boolean => this.input?.profile === input.profile);
  }

  private rebuild(): void {
    const snapshot = this.snapshot;
    if (snapshot === undefined) {
      return;
    }
    this.totalGroups = proxyGroupNames(snapshot).length;
    this.groups = buildProxyViews({
      snapshot: snapshot, style: this.style, view: this.view, query: this.query,
      columns: proxyColumnCount(this.availableWidth, this.style.layout), latest: this.tests.latest,
      completedForGroup: (name: string): Map<string, number> => this.tests.completedFor(name),
      phases: this.tests.phases, pending: this.selection.pending,
      testingGroups: this.tests.testingGroups, previous: this.groups, picker: this.input?.picker ?? false,
      defaultTestUrl: this.defaultTestUrl()
    });
    this.currentGroup = this.groups.some((group: ProxyGroupView): boolean => group.name === this.view.currentGroup) ?
      this.view.currentGroup : this.groups[0]?.name ?? '';
    this.publishGroups();
  }
}
