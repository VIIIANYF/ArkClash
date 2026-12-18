import { common } from '@kit.AbilityKit';
import { accessibility } from '@kit.AccessibilityKit';
import { connection, Connection } from '../client/Connection';
import { generalSettingsState, GeneralSettingsState } from '../client/GeneralSettings';
import { AppearanceState, appAppearance } from '../components/AppearanceState';
import { AppGlyph } from '../components/AppGlyph';
import { HEADER_ACTION, HEADER_ICON_SIZE } from '../components/Theme';
import { displayNodeText } from '../components/NodeRegion';
import { ProxyBrowser } from '../features/proxies/Proxies';
import { PROXY_ENTRY_GAP, proxyEntryHeight, proxyTextScale } from '../features/proxies/ProxyMetrics';
import { ProxyNodeEntry } from '../features/proxies/ProxyNodeEntry';
import { ProxyNodeMenu, ProxyNodeMenuState } from '../features/proxies/ProxyNodeMenu';
import { proxyNoticeLabel, showProxyToast } from '../features/proxies/ProxyNotice';
import { ProxyGroupView, ProxyListEnv, ProxyNodeView } from '../features/proxies/ProxyView';
import { generalTestUrl } from '../shared/GeneralSettings';
import { ProfileSummary } from '../shared/profiles/Summary';

// 打开或切换代理组时滚到选中的节点，上方留两行做上下文。
const ROWS_ABOVE_SELECTED = 2;
const NODE_DELAY_MIN_WIDTH = 66;
const SKELETON_ROWS: number[] = [0, 1, 2, 3, 4, 5];
const SKELETON_CHIPS: number[] = [72, 86, 68, 94];

@ObservedV2
class NodeGroupSelection {
  @Trace name: string = '';
}

/** 首页节点抽屉：上方切换代理组，点节点即切换。选择和测速沿用代理页的 ProxyBrowser。 */
@ComponentV2
export struct NodeSheet {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param visible: boolean = false;
  @Param profileId: string = '';
  @Param profileReady: boolean = false;
  @Param summary: ProfileSummary | undefined = undefined;
  @Param initialGroup: string = '';
  @Local private browser: ProxyBrowser = new ProxyBrowser();
  @Local private conn: Connection = connection;
  @Local private general: GeneralSettingsState = generalSettingsState;
  @Local private current: string = '';
  @Local private selection: NodeGroupSelection = new NodeGroupSelection();
  @Local private nodeMenu: ProxyNodeMenuState = new ProxyNodeMenuState();
  @Local private listEnv: ProxyListEnv = new ProxyListEnv();
  private reductionListener: (enabled: boolean) => void = (enabled: boolean): void => {
    this.listEnv.motionEnabled = !enabled;
  };
  private context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;

  aboutToAppear(): void {
    this.current = this.initialGroup;
    this.selection.name = this.initialGroup;
    this.listEnv.textScale = proxyTextScale(this.getUIContext());
    this.syncListEnv();
    this.reductionListener(accessibility.isAnimationReduceEnabledSync());
    accessibility.onAnimationReduceStateChange(this.reductionListener);
    if (!this.general.loaded) {
      this.general.load(this.context).catch((): void => {});
    }
    this.configure();
  }

  aboutToDisappear(): void {
    accessibility.offAnimationReduceStateChange(this.reductionListener);
    this.browser.suspend();
  }

  @Monitor('visible', 'conn.coreReady', 'conn.state', 'conn.forward', 'conn.vpnCreated', 'conn.tunAttached')
  syncListEnv(): void {
    this.listEnv.active = this.visible;
    this.listEnv.dimDelay = !this.conn.connected;
  }

  @Monitor('visible', 'profileId', 'summary', 'profileReady', 'conn.coreReady', 'conn.hostState', 'conn.state', 'conn.mode',
    'conn.bootId', 'conn.configRevision', 'general.saved')
  configure(): void {
    this.browser.configure({
      context: this.context, profile: this.profileId, summary: this.summary, ready: this.profileReady,
      visible: this.visible, online: this.conn.coreReady, offlineWritable: this.conn.offlineWritable,
      bootId: this.conn.bootId, configRevision: this.conn.configRevision,
      mode: this.conn.mode === '' ? 'rule' : this.conn.mode, picker: true, initialGroup: this.initialGroup,
      defaultTestUrl: generalTestUrl(this.general.saved)
    });
  }

  @Monitor('browser.notice', 'browser.noticeVersion')
  showNotice(): void {
    if (this.visible && this.browser.notice !== '') {
      showProxyToast(this.getUIContext(), proxyNoticeLabel(this.browser.notice));
    }
  }

  @Monitor('browser.groups')
  syncGroupSelection(): void {
    this.selection.name = this.group()?.name ?? this.current;
  }

  private group(): ProxyGroupView | undefined {
    return this.browser.groups.find((candidate: ProxyGroupView): boolean => candidate.name === this.current) ??
      this.browser.groups[0];
  }

  private groupFor(node: ProxyNodeView): ProxyGroupView | undefined {
    const group = this.group();
    return this.visible && group?.allNodes.get(node.id) === node ? group : undefined;
  }

  private testAll(): void {
    const group = this.group();
    if (group === undefined) {
      return;
    }
    if (!this.browser.online) {
      showProxyToast(this.getUIContext(), $r('app.string.dash_test_after_connect'));
      return;
    }
    this.browser.test(group.name);
  }

  private initialChip(): number {
    return Math.max(0, this.browser.groups.findIndex((group: ProxyGroupView): boolean => group.name === this.initialGroup));
  }

  private startIndex(): number {
    const index = this.group()?.nodes.findIndex((node: ProxyNodeView): boolean => node.selected || node.pinned) ?? -1;
    return Math.max(0, index - ROWS_ABOVE_SELECTED);
  }

  private headerTitle(): ResourceStr {
    const name = this.group()?.name ?? this.initialGroup;
    return name !== '' ? displayNodeText(name) : $r('app.string.card_group');
  }

  @Builder
  Header() {
    Row({ space: 12 }) {
      Column({ space: 1 }) {
        Text(this.headerTitle())
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(20)
          .lineHeight(26)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text($r('app.string.dash_node_count', this.group()?.nodes.length ?? 0))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(12.5)
          .lineHeight(17)
          .height(17)
          .fontFeature('"tnum" on')
          .fontColor($r('sys.color.font_secondary'))
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.TEXTUAL, stateEffect: true }) {
        if (this.group()?.testing) {
          LoadingProgress().width(HEADER_ICON_SIZE).height(HEADER_ICON_SIZE).color(this.appStyle.palette.brand)
            .hitTestBehavior(HitTestMode.None)
        } else {
          AppGlyph({ name: 'bolt', iconSize: HEADER_ICON_SIZE, iconColor: $r('sys.color.font_primary') })
        }
      }
      .attributeModifier(HEADER_ACTION)
      .systemMaterial(this.appStyle.headerMaterial())
      .stateEffect(!(this.group()?.testing ?? false))
      .hitTestBehavior(this.group()?.testing ? HitTestMode.None : HitTestMode.Default)
      .accessibilityText($r('app.string.dash_test_all'))
      .onClick((): void => { if (!(this.group()?.testing ?? false)) { this.testAll(); } })
    }
    .width('100%')
    .padding({ left: 20, right: 16, top: 20, bottom: 8 })
  }

  @Builder
  GroupChips() {
    // 从代理组卡打开靠后的组时，标签条直接定位到它。
    List({ space: 8, initialIndex: this.initialChip() }) {
      ForEach(this.browser.groups, (group: ProxyGroupView): void => {
        ListItem() {
          NodeGroupChip({ name: group.name, selection: this.selection,
            onPress: (): void => {
              this.current = group.name;
              this.selection.name = group.name;
            } })
        }
      }, (group: ProxyGroupView): string => group.key)
    }
    .listDirection(Axis.Horizontal)
    .scrollBar(BarState.Off)
    .width('100%')
    .height(50)
    .contentStartOffset(20)
    .contentEndOffset(20)
    .edgeEffect(EdgeEffect.Spring)
  }

  @Builder
  SkeletonChips() {
    Row({ space: 8 }) {
      ForEach(SKELETON_CHIPS, (chipWidth: number, index: number): void => {
        Row()
          .width(chipWidth)
          .height(34)
          .borderRadius(17)
          .backgroundColor(this.appStyle.palette.track)
      }, (_chipWidth: number, index: number): string => `${index}`)
    }
    .width('100%')
    .height(50)
    .padding({ left: 20, right: 20 })
    .alignItems(VerticalAlign.Center)
    .opacity(0.55)
  }

  @Builder
  SkeletonList() {
    Column() {
      ForEach(SKELETON_ROWS, (_row: number): void => {
        Row({ space: 12 }) {
          Row().width(40).height(40).borderRadius(14).backgroundColor(this.appStyle.palette.track)
          Column({ space: 5 }) {
            Row().width('52%').height(15).borderRadius(4).backgroundColor(this.appStyle.palette.track)
            Row().width('38%').height(12).borderRadius(4).backgroundColor(this.appStyle.palette.track)
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          Row().width(NODE_DELAY_MIN_WIDTH).height(16).borderRadius(4).backgroundColor(this.appStyle.palette.track)
          Row().width(22).height(22).visibility(Visibility.Hidden)
        }
        .width('100%')
        .height(proxyEntryHeight('standard', this.listEnv.textScale))
        .padding({ left: 12, right: 12 })
      }, (row: number): string => `${row}`)
    }
    .width('100%')
    .layoutWeight(1)
    .padding({ left: 8, right: 8 })
    .opacity(0.55)
  }

  @Builder
  NodeList() {
    List({ space: PROXY_ENTRY_GAP, initialIndex: this.startIndex() }) {
      Repeat<ProxyNodeView>(this.group()?.nodes ?? [])
        .each((item: RepeatItem<ProxyNodeView>): void => {
          ListItem() {
            ProxyNodeEntry({
              node: item.item, env: this.listEnv,
              onChoose: (): void => {
                const group = this.groupFor(item.item);
                if (group !== undefined) { this.browser.choose(group.name, item.item.id); }
              },
              onTest: (): void => {
                const group = this.groupFor(item.item);
                if (group !== undefined) { this.browser.test(group.name, item.item.id); }
              },
              onActions: (): void => {
                const group = this.groupFor(item.item);
                if (group !== undefined) { this.nodeMenu.open(this.browser, group.name, item.item.id); }
              }
            })
          }
        })
        .key((node: ProxyNodeView): string => node.key)
        .virtualScroll()
    }
    .width('100%')
    .layoutWeight(1)
    .cachedCount(6)
    .padding({ left: 8, right: 8 })
    .contentEndOffset(24)
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
  }

  build() {
    Column() {
      this.Header()
      if (this.browser.groups.length > 1) {
        this.GroupChips()
      } else if (this.browser.loading && (this.summary?.groups.length ?? 0) > 1) {
        this.SkeletonChips()
      }
      if (this.browser.groups.length === 0) {
        if (!this.browser.loadError && (this.browser.loading || (!this.browser.settled && this.profileId !== ''))) {
          this.SkeletonList()
        } else {
          Column() {
            Text(this.browser.loadError ? $r('app.string.proxy_load_failed') : $r('app.string.dash_groups_empty'))
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(14)
              .fontColor(this.browser.loadError ? $r('app.color.status_error') : $r('sys.color.font_secondary'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        }
      } else {
        // 按代理组重建列表，initialIndex 才会对新的组生效。
        ForEach([this.group()?.key ?? ''], (_key: string): void => {
          this.NodeList()
        }, (key: string): string => key)
      }
      ProxyNodeMenu({ menu: this.nodeMenu, browser: this.browser, visible: this.visible, profileId: this.profileId })
    }
    .width('100%')
    .height('100%')
  }
}

@ComponentV2
struct NodeGroupChip {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param name: string = '';
  @Param @Require selection: NodeGroupSelection;
  @Event onPress: () => void = (): void => {};

  private isSelected(): boolean {
    return this.selection.name === this.name;
  }

  build() {
    Button({ type: ButtonType.Capsule, stateEffect: true }) {
      Text(displayNodeText(this.name))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(13.5)
        .fontWeight(600)
        .fontColor(this.isSelected() ? this.appStyle.palette.brand : $r('sys.color.font_secondary'))
        .maxLines(1)
    }
    .height(34)
    .padding({ left: 15, right: 15 })
    .backgroundColor(this.isSelected() ? this.appStyle.palette.brandSoft : this.appStyle.palette.tileBackground)
    .accessibilitySelected(this.isSelected())
    .onClick((): void => { this.onPress(); })
  }
}
