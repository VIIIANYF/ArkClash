import { common } from '@kit.AbilityKit';
import { AppearanceState, appAppearance } from '../components/AppearanceState';
import { connection, Connection } from '../client/Connection';
import { generalSettingsState } from '../client/GeneralSettings';
import { readOnlineProxies } from '../client/Proxies';
import { proxyNoticeLabel } from '../features/proxies/ProxyNotice';
import { ProxyTestSession } from '../features/proxies/ProxyTests';
import { generalTestUrl } from '../shared/GeneralSettings';
import { NodeSheet } from './NodeSheet';
import { DiagnosticFeedTarget } from '../client/Diagnostics';
import { HomePage } from '../features/home/HomePage';
import { ProfileDetailsSheet } from '../features/profiles/ProfileDetailsSheet';
import { ProfileImportSheet } from '../features/profiles/ProfileImportSheet';
import { ProfileItem, ProfileStore } from '../features/profiles/Profiles';
import { SummaryGroup } from '../shared/profiles/Summary';

@ComponentV2
export struct DashboardTab {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require store: ProfileStore;
  @Param @Require scroller: Scroller;
  @Param topInset: number = 0;
  @Param visible: boolean = false;
  @Param closeEditSignal: number = 0;
  @Event onEditingChanged: (editing: boolean) => void = () => {};
  @Event onOpenProfiles: () => void = () => {};
  @Event onOpenResources: () => void = () => {};
  @Event onOpenDiagnostic: (target: DiagnosticFeedTarget) => void = (_target: DiagnosticFeedTarget): void => {};
  @Event onRuntimePreview: (profile: string, name: string) => void = (_profile: string, _name: string): void => {};
  @Local conn: Connection = connection;
  @Local detailShown: boolean = false;
  @Local detailItem: ProfileItem | undefined = undefined;
  @Local addShown: boolean = false;
  @Local adding: boolean = false;
  @Local nodeShown: boolean = false;
  @Local nodeGroup: string = '';
  @Local latencyTesting: boolean = false;
  @Local latencyRevision: number = 0;
  private latencyGeneration: number = 0;
  private context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
  // 首屏点延迟只测主代理组当前选中的节点；结果进内核的测速历史，首屏随后重读。
  private latencyTests: ProxyTestSession = new ProxyTestSession((finished: boolean): void => {
    if (finished) {
      this.latencyTesting = false;
      this.latencyRevision++;
    }
  }, (notice: string): void => {
    if (this.visible) {
      this.getUIContext().getPromptAction().showToast({ message: proxyNoticeLabel(notice) });
    }
  });

  aboutToDisappear(): void {
    this.cancelLatency();
  }

  @Monitor('visible', 'conn.state', 'conn.bootId', 'conn.configRevision', 'activeProfile')
  resetTransient(): void {
    this.cancelLatency();
    if (!this.visible) { this.nodeShown = false; }
  }

  private cancelLatency(): void {
    this.latencyGeneration++;
    this.latencyTests.cancel();
    this.latencyTesting = false;
  }

  private async testLatency(group: string): Promise<void> {
    const profile = this.activeProfile?.id ?? '';
    if (this.latencyTesting || profile === '' || !this.conn.coreReady) { return; }
    const generation = ++this.latencyGeneration;
    this.latencyTesting = true;
    try {
      if (!generalSettingsState.loaded) {
        await generalSettingsState.load(this.context);
      }
      const snapshot = await readOnlineProxies(this.context.filesDir, profile, this.store.summary);
      const selected = snapshot.nodes[group]?.nowId ?? '';
      if (generation !== this.latencyGeneration) { return; }
      if (selected === '') {
        this.latencyTesting = false;
        return;
      }
      this.latencyTests.start(this.context.filesDir, snapshot, group, '', selected,
        generalTestUrl(generalSettingsState.saved));
      // 节点测不了时会话只发提示、不开始批次，这里收掉等待状态。
      if (this.latencyTests.phases.size === 0 && !this.latencyTests.running()) {
        this.latencyTesting = false;
      }
    } catch (e) {
      if (generation === this.latencyGeneration) {
        this.latencyTesting = false;
        this.getUIContext().getPromptAction().showToast({ message: $r('app.string.proxy_test_no_conclusion') });
      }
    }
  }

  @Builder
  Nodes() {
    NodeSheet({ visible: this.visible && this.nodeShown, profileId: this.activeProfile?.id ?? '',
      profileReady: this.store.ready, summary: this.store.summary, initialGroup: this.nodeGroup,
      onClose: (): void => { this.nodeShown = false; } })
  }

  @Computed
  get activeProfile(): ProfileItem | undefined {
    return this.store.active();
  }

  // 按 summary 缓存组名数组引用，切页签刷新 DashboardTab 时不把新数组传给 DashboardGroups 触发空重算。
  @Computed
  get summaryGroupNames(): string[] {
    return this.store.summary?.groups.map((group: SummaryGroup): string => group.name) ?? [];
  }

  @Builder
  Details() {
    if (this.detailItem !== undefined) {
      ProfileDetailsSheet({ store: this.store, item: this.detailItem, visible: this.visible && this.detailShown,
        runtimePreviewAvailable: true,
        onRuntimePreview: (): void => {
          const item = this.detailItem;
          this.detailShown = false;
          if (item !== undefined) { this.onRuntimePreview(item.id, item.name); }
        } })
    }
  }

  @Builder
  Import() {
    ProfileImportSheet({ store: this.store,
      onDone: (): void => { this.adding = false; this.addShown = false; },
      onBusy: (busy: boolean): void => { this.adding = busy; },
      onClose: (): void => { if (!this.adding) { this.addShown = false; } } })
  }

  build() {
    Column() {
      Column() {
        Column() {
          HomePage({
            scroller: this.scroller, topInset: this.topInset, visible: this.visible,
            closeEditSignal: this.closeEditSignal,
            onEditingChanged: (editing: boolean): void => this.onEditingChanged(editing),
            profileLoaded: this.store.loaded,
            profileReady: this.store.ready,
            profileId: this.activeProfile?.id ?? '',
            profileProxyCount: this.store.summary?.proxies ?? -1,
            profileRuleCount: this.store.summary?.rules ?? -1,
            profileSource: this.activeProfile?.isSubscription === true ? 'url' : 'local',
            routeRevision: this.conn.routeRevision,
            onOpenProfile: (): void => {
              this.detailItem = this.activeProfile;
              this.detailShown = this.detailItem !== undefined;
            },
            profileName: this.activeProfile?.name ?? '',
            profileUpdatable: this.activeProfile?.isSubscription ?? false,
            usedBytes: (this.activeProfile?.state.usage?.upload ?? 0) +
              (this.activeProfile?.state.usage?.download ?? 0),
            totalBytes: this.activeProfile?.state.usage?.total ?? 0,
            expireAt: this.activeProfile?.state.usage?.expire ?? 0,
            summaryGroups: this.summaryGroupNames,
            onAddProfile: (): void => { this.addShown = true; },
            onOpenProfiles: (): void => this.onOpenProfiles(),
            onOpenNodes: (group: string): void => {
              this.nodeGroup = group;
              this.nodeShown = true;
            },
            latencyTesting: this.latencyTesting,
            latencyRevision: this.latencyRevision,
            onTestLatency: (group: string): void => { this.testLatency(group); },
            onOpenResources: (): void => this.onOpenResources(),
            onOpenDiagnostic: (target: DiagnosticFeedTarget): void => this.onOpenDiagnostic(target)
          })
        }
        .width('100%')
        .height('100%')
        .bindSheet($$this.detailShown, this.Details, {
          title: { title: $r('app.string.profile_details_title') },
          detents: [SheetSize.MEDIUM, SheetSize.LARGE], scrollSizeMode: ScrollSizeMode.CONTINUOUS,
          systemMaterial: this.appStyle.sheetMaterial(), showClose: true,
          onDisappear: (): void => { this.detailItem = undefined; }
        })
      }
      .width('100%')
      .height('100%')
      .bindSheet($$this.nodeShown, this.Nodes, {
        detents: ['76%', SheetSize.LARGE], scrollSizeMode: ScrollSizeMode.CONTINUOUS, preferType: SheetType.BOTTOM,
        systemMaterial: this.appStyle.sheetMaterial(), showClose: false,
        // 抽屉里测过速或换过节点，收起后首屏和代理组卡重读。
        onDisappear: (): void => { this.latencyRevision++; }
      })
    }
    .width('100%')
    .height('100%')
    .bindSheet($$this.addShown, this.Import, {
      scrollSizeMode: ScrollSizeMode.CONTINUOUS,
      height: SheetSize.LARGE, systemMaterial: this.appStyle.sheetMaterial(), showClose: false,
      onWillDismiss: (action: DismissSheetAction): void => { if (!this.adding) { action.dismiss(); } }
    })
  }
}
