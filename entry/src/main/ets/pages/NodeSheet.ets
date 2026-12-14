import { common } from '@kit.AbilityKit';
import { accessibility } from '@kit.AccessibilityKit';
import { connection, Connection } from '../client/Connection';
import { generalSettingsState, GeneralSettingsState } from '../client/GeneralSettings';
import { AppearanceState, appAppearance } from '../components/AppearanceState';
import { AppGlyph } from '../components/AppGlyph';
import { HEADER_ACTION, HEADER_ICON_SIZE } from '../components/Theme';
import { LeafBadge } from '../components/LeafBadge';
import { nameMonogram } from '../components/NameMonogram';
import {
  displayNodeText, EMPTY_NODE_PARTS, nodeRegionCode, nodeRegionName, NodeNameParts, splitNodeTag
} from '../components/NodeRegion';
import { NodeTagChip } from '../components/NodeTagChip';
import { PressRipple, PressRippleState, rippleAllowed } from '../components/PressRipple';
import { PulseDots } from '../components/PulseDots';
import { uiResourceText } from '../components/ResourceText';
import { ProxyBrowser } from '../features/proxies/Proxies';
import { proxyTypeLabel } from '../features/proxies/ProxyLabels';
import { proxyNoticeLabel } from '../features/proxies/ProxyNotice';
import { ProxyGroupView, ProxyNodeView } from '../features/proxies/ProxyView';
import { generalTestUrl } from '../shared/GeneralSettings';
import { ProfileSummary } from '../shared/profiles/Summary';

// 选中的勾先出现，稍停再收起抽屉。
const CLOSE_DELAY_MS = 280;
// 打开或切换代理组时滚到选中的节点，上方留两行做上下文。
const ROWS_ABOVE_SELECTED = 2;
// 延迟分档与代理页、代理组卡保持一致：150ms 以内绿、300ms 以内黄、其余及超时/失败红。
const FAST_DELAY_MS = 150;
const SLOW_DELAY_MS = 300;
const NODE_ROW_HEIGHT = 62;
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
  @Event onClose: () => void = (): void => {};
  @Local private browser: ProxyBrowser = new ProxyBrowser();
  @Local private conn: Connection = connection;
  @Local private general: GeneralSettingsState = generalSettingsState;
  @Local private current: string = '';
  @Local private selection: NodeGroupSelection = new NodeGroupSelection();
  @Local private reduceMotion: boolean = true;
  private picking: string = '';
  private closeTimer: number = -1;
  private context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;

  aboutToAppear(): void {
    this.current = this.initialGroup;
    this.selection.name = this.initialGroup;
    this.reduceMotion = accessibility.isAnimationReduceEnabledSync();
    if (!this.general.loaded) {
      this.general.load(this.context).catch((): void => {});
    }
    this.configure();
  }

  aboutToDisappear(): void {
    if (this.closeTimer !== -1) {
      clearTimeout(this.closeTimer);
      this.closeTimer = -1;
    }
    this.browser.suspend();
  }

  @Monitor('visible', 'profileId', 'summary', 'profileReady', 'conn.coreReady', 'conn.offlineWritable', 'conn.mode',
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
      this.toast(proxyNoticeLabel(this.browser.notice));
    }
  }

  // 切换成功（待定标记消失且节点已选中或固定）后收起抽屉；失败时留在抽屉里并给提示。
  @Monitor('browser.groups')
  settlePick(): void {
    this.selection.name = this.group()?.name ?? this.current;
    const node = this.group()?.nodes.find((candidate: ProxyNodeView): boolean => candidate.id === this.picking);
    if (node === undefined || node.pending) {
      return;
    }
    this.picking = '';
    if (node.selected || node.pinned) {
      this.closeSoon();
    }
  }

  private toast(message: ResourceStr): void {
    this.getUIContext().getPromptAction().showToast({ message: message });
  }

  private closeSoon(): void {
    if (this.closeTimer === -1) {
      this.closeTimer = setTimeout((): void => {
        this.closeTimer = -1;
        this.onClose();
      }, CLOSE_DELAY_MS);
    }
  }

  private group(): ProxyGroupView | undefined {
    return this.browser.groups.find((candidate: ProxyGroupView): boolean => candidate.name === this.current) ??
      this.browser.groups[0];
  }

  private pick(node: ProxyNodeView): void {
    const group = this.group();
    if (group === undefined) {
      return;
    }
    if (!node.selectable) {
      this.toast(proxyNoticeLabel(node.addressable ? 'unsupported' : 'notAddressable'));
      return;
    }
    if (node.selected && group.type === 'Selector') {
      this.closeSoon();
      return;
    }
    this.picking = node.id;
    this.browser.choose(group.name, node.id);
  }

  private testAll(): void {
    const group = this.group();
    if (group === undefined) {
      return;
    }
    if (!this.browser.online) {
      this.toast($r('app.string.dash_test_after_connect'));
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

  private leafCode(node: ProxyNodeView): string {
    const region = nodeRegionCode(node.name);
    return region !== '' ? region : nameMonogram(node.name);
  }

  // 副标题是地区和协议；嵌套的代理组显示类型和它当前落到的出口名（倍率交由右侧标签）。
  private subtitle(node: ProxyNodeView): string {
    if (node.nested) {
      const type = uiResourceText(this.getUIContext(), proxyTypeLabel(node.type));
      const leaf = node.leafName !== '' && node.leafName !== node.name ? splitNodeTag(node.leafName).name : node.leafName;
      return [type, displayNodeText(leaf)].filter((part: string): boolean => part !== '').join(' · ');
    }
    return [nodeRegionName(node.name), node.type].filter((part: string): boolean => part !== '').join(' · ');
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
    .padding({ left: 20, right: 16, top: 24, bottom: 8 })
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
        .height(NODE_ROW_HEIGHT)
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
    List({ initialIndex: this.startIndex() }) {
      Repeat<ProxyNodeView>(this.group()?.nodes ?? [])
        .each((item: RepeatItem<ProxyNodeView>): void => {
          ListItem() {
            NodeSheetRow({ node: item.item, code: this.leafCode(item.item), subtitle: this.subtitle(item.item),
              connected: this.conn.connected, motionEnabled: !this.reduceMotion,
              onPress: (): void => { this.pick(item.item); } })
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

@ComponentV2
struct NodeSheetRow {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require node: ProxyNodeView;
  @Param code: string = '';
  @Param subtitle: string = '';
  @Param connected: boolean = false;
  @Param motionEnabled: boolean = true;
  @Event onPress: () => void = (): void => {};
  private press: PressRippleState = new PressRippleState();

  aboutToDisappear(): void {
    this.press.reset();
  }

  private chosen(): boolean {
    return this.node.selected || this.node.pinned;
  }

  private delayLabel(): ResourceStr {
    if (this.node.delay === -1) { return $r('app.string.proxy_test_timeout'); }
    if (this.node.delay === -2) { return $r('app.string.proxy_test_failed'); }
    return this.node.delay > 0 ? `${this.node.delay} ms` : '—';
  }

  // 未连接时的延迟是旧结果，统一用次要色。
  private delayColor(): ResourceColor {
    if (!this.connected || this.node.delay === 0) { return $r('sys.color.font_tertiary'); }
    if (this.node.delay < 0 || this.node.delay >= SLOW_DELAY_MS) { return $r('app.color.status_error'); }
    return this.node.delay < FAST_DELAY_MS ? $r('app.color.success_foreground') : $r('app.color.warning');
  }

  // 嵌套代理组保留组名并拆分出口节点的倍率标签；普通节点直接拆分自身标签。
  @Computed
  get tagParts(): NodeNameParts {
    if (this.node.nested) {
      return this.node.leafName !== '' && this.node.leafName !== this.node.name ?
        splitNodeTag(this.node.leafName) : EMPTY_NODE_PARTS;
    }
    return splitNodeTag(this.node.name);
  }

  // 布局对齐设计稿「首页 · 选择节点」：名称独占第一行；第二行左边是地区 · 协议 · 倍率，右边是延迟；
  // 选中的对勾挪到左边徽章的右下角，不占名称那一行。
  build() {
    Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL, stateEffect: false }) {
     Stack({ alignContent: Alignment.TopStart }) {
      PressRipple({ feedback: this.press })
      Row({ space: 12 }) {
        Stack({ alignContent: Alignment.BottomEnd }) {
          LeafBadge({ code: this.code, leafSize: 40, codeSize: 12, active: this.chosen() })
          if (this.node.pending) {
            Stack() {
              LoadingProgress().width(14).height(14).color(this.appStyle.palette.brand)
            }
            .width(18)
            .height(18)
            .borderRadius(9)
            .backgroundColor(this.appStyle.palette.tileBackground)
            .margin({ right: -4, bottom: -4 })
          } else if (this.chosen()) {
            Stack() {
              Row().width(18).height(18).borderRadius(9).backgroundColor(this.appStyle.palette.brand)
              AppGlyph({ name: 'check', iconSize: 11, iconColor: this.appStyle.palette.onBrand })
            }
            .width(18)
            .height(18)
            .borderRadius(9)
            // 外圈用卡片底色描一圈，让勾从徽章上「剪」出来。
            .border({ width: 2, color: this.appStyle.palette.tileBackground, radius: 9 })
            .margin({ right: -4, bottom: -4 })
          }
        }
        .width(40)
        .height(40)
        Column({ space: 1 }) {
          Text(displayNodeText(this.node.nested ? this.node.name : this.tagParts.name))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(15.5)
            .lineHeight(20)
            .height(20)
            .fontWeight(600)
            .fontColor($r('sys.color.font_primary'))
            .maxLines(1)
            .width('100%')
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .wordBreak(WordBreak.BREAK_ALL)
          Row({ space: 8 }) {
            Row({ space: 6 }) {
              Text(this.subtitle)
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(12.5)
                .lineHeight(17)
                .fontColor($r('sys.color.font_secondary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .wordBreak(WordBreak.BREAK_ALL)
                .flexShrink(1)
              if (this.tagParts.tag !== '') {
                NodeTagChip({ tag: this.tagParts.tag, multiplier: this.tagParts.multiplier })
              }
            }
            .layoutWeight(1)
            .clip(true)
            .alignItems(VerticalAlign.Center)
            Row() {
              if (this.node.phase !== 'idle') {
                PulseDots({ motionEnabled: this.motionEnabled })
              } else {
                Text(this.delayLabel())
                  .fontFamily(this.appStyle.fontFamily)
                  .fontSize(12.5)
                  .lineHeight(16)
                  .fontWeight(600)
                  .fontFeature('"tnum" on')
                  .fontColor(this.delayColor())
                  .maxLines(1)
              }
            }
            .constraintSize({ minWidth: NODE_DELAY_MIN_WIDTH - 18 })
            .justifyContent(FlexAlign.End)
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
      }
      .width('100%')
      .height(NODE_ROW_HEIGHT)
      .padding({ left: 12, right: 12 })
     }
     .width('100%')
     .height(NODE_ROW_HEIGHT)
    }
    .width('100%')
    .padding(0)
    .borderRadius(20)
    .clip(true)
    .onSizeChange((_before: SizeOptions, after: SizeOptions): void => {
      this.press.resize(Number(after.width), Number(after.height));
    })
    .onTouch((event: TouchEvent): void => { this.press.touch(event, this.getUIContext(), rippleAllowed()); })
    .backgroundColor(this.chosen() ? this.appStyle.palette.brandSoft : Color.Transparent)
    .accessibilityText(`${this.node.name} ${this.subtitle}`)
    .accessibilitySelected(this.chosen())
    .onClick((): void => { this.onPress(); })
  }
}
