import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { common } from '@kit.AbilityKit';
import { connection, Connection } from '../../client/Connection';
import { getGroupRows, GroupRow } from '../../client/Controller';
import { generalSettingsState, GeneralSettingsState } from '../../client/GeneralSettings';
import { getSharedProxyDelay, proxyDelayState, ProxyDelayState } from '../../client/Proxies';
import { generalTestUrl } from '../../shared/GeneralSettings';
import { DASHBOARD_CARD } from '../../components/Theme';
import { DashboardCardHeader } from './DashboardCardHeader';
import { dashboardLink, DashboardLink } from './DashboardLink';
import { AppGlyph } from '../../components/AppGlyph';
import {
  DASHBOARD_GROUP_DELAY_MIN_WIDTH, DashboardGroupItem, DashboardGroupRow, DashboardGroupRowContext
} from './DashboardGroupRow';

// 卡片里最多列出的代理组行数，多出的用一行提示。
const MAX_ROWS = 4;
const GROUP_ROW_HEIGHT = 56;
// 骨架与空态/错误态共用两行真实代理组的高度（112vp），互切不抖动。
const GROUP_PLACEHOLDER_HEIGHT = GROUP_ROW_HEIGHT * 2;
// 直连模式保留已显示代理组并变淡，与首屏节点行一致，不折叠高度。
const DIRECT_OPACITY = 0.36;

@ComponentV2
export struct DashboardGroups {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param visible: boolean = false;
  @Param interactive: boolean = true;
  @Param motionEnabled: boolean = false;
  @Param profileLoaded: boolean = true;
  @Param profileReady: boolean = false;
  @Param profileId: string = '';
  @Param summaryGroups: string[] = [];
  @Param latencyRevision: number = 0;
  // 组名为空时节点抽屉停在第一个组。
  @Event onOpenGroup: (group: string) => void = (_group: string): void => {};
  @Local conn: Connection = connection;
  @Local private general: GeneralSettingsState = generalSettingsState;
  @Local private delayState: ProxyDelayState = proxyDelayState;
  // 行的亮暗跟随隔帧的连接状态（DashboardLink），连接、断开那一帧不重算这张卡。
  @Local link: DashboardLink = dashboardLink;
  @Local rows: GroupRow[] | undefined = undefined;
  // 按组名复用的可观测行列表：节点与延迟变化时原地刷新，不重建行组件。
  @Local private visibleItems: DashboardGroupItem[] = [];
  @Local private totalCount: number = 0;
  @Local private rowContext: DashboardGroupRowContext = new DashboardGroupRowContext();
  @Local loading: boolean = false;
  @Local failed: boolean = false;
  private generation: number = 0;
  private target: string = '';
  private itemPool: Map<string, DashboardGroupItem> = new Map<string, DashboardGroupItem>();
  private context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;

  aboutToAppear(): void {
    this.syncRowContext();
    this.syncItems();
    this.sync();
  }

  aboutToDisappear(): void {
    this.generation++;
  }

  @Monitor('interactive', 'motionEnabled', 'link.connected', 'conn.mode')
  syncRowContext(): void {
    this.rowContext.active = this.link.connected && !this.isDirect();
    this.rowContext.interactive = this.interactive && !this.isDirect();
    this.rowContext.motionEnabled = this.motionEnabled;
  }

  @Monitor('summaryGroups')
  summaryChanged(): void {
    this.syncItems();
  }

  private effectiveDelay(row: GroupRow): number {
    if (row.nodeId !== '' && row.testUrl !== '') {
      const shared = getSharedProxyDelay(this.conn.bootId, this.conn.configRevision, row.testUrl, row.nodeId);
      if (shared !== undefined) {
        return shared;
      }
    }
    return row.delay;
  }

  @Monitor('delayState.version')
  syncSharedDelays(): void {
    for (const entry of this.visibleItems) {
      if (entry.nodeId !== '' && entry.testUrl !== '') {
        const shared = getSharedProxyDelay(this.conn.bootId, this.conn.configRevision, entry.testUrl, entry.nodeId);
        if (shared !== undefined && entry.delay !== shared) {
          entry.delay = shared;
        }
      }
    }
  }

  // 把最新组列表同步进复用的 @ObservedV2 行对象，只有组顺序或成员变化时才替换数组。
  private syncItems(): void {
    const source: GroupRow[] = this.rows !== undefined ? this.rows :
      this.summaryGroups.map((name: string): GroupRow => ({ name: name, node: '', nodeId: '', testUrl: '', delay: 0 }));
    this.totalCount = source.length;
    const shown = source.slice(0, MAX_ROWS);
    const next: DashboardGroupItem[] = [];
    for (const row of shown) {
      const delay = this.effectiveDelay(row);
      let entry = this.itemPool.get(row.name);
      if (entry === undefined) {
        entry = new DashboardGroupItem(row.name, row.node, delay, row.nodeId, row.testUrl);
        this.itemPool.set(row.name, entry);
      } else {
        if (entry.node !== row.node) { entry.node = row.node; }
        if (entry.delay !== delay) { entry.delay = delay; }
        entry.nodeId = row.nodeId;
        entry.testUrl = row.testUrl;
      }
      next.push(entry);
    }
    const changed = next.length !== this.visibleItems.length ||
      next.some((item: DashboardGroupItem, index: number): boolean => item !== this.visibleItems[index]);
    if (changed) {
      this.visibleItems = next;
    }
  }

  @Monitor('visible', 'profileId', 'conn.routeRevision', 'conn.state', 'conn.coreReady', 'conn.mode',
    'latencyRevision', 'general.saved')
  sync(): void {
    // 只有切换配置时才清空旧组数据；断开或重连保留上次读到的节点与延迟，新数据到达后原地替换。
    // 不清空 itemPool：ForEach 按组名复用行组件，必须持续复用同一份 @ObservedV2 对象。
    if (this.profileId !== this.target) {
      this.rows = undefined;
      this.failed = false;
      this.target = this.profileId;
      this.syncItems();
    }
    this.generation++;
    this.loading = false;
    if (this.visible && this.conn.coreReady && this.conn.mode !== 'direct') {
      this.refresh();
    }
  }

  private async refresh(): Promise<void> {
    const generation = ++this.generation;
    const cold = this.rows === undefined && this.summaryGroups.length === 0;
    if (cold) {
      this.loading = true;
    }
    this.failed = false;
    try {
      const rows = await getGroupRows(this.context.filesDir, generalTestUrl(this.general.saved));
      if (generation === this.generation && this.visible && this.conn.coreReady &&
        !(rows === undefined && this.conn.mode === 'direct')) {
        this.rows = rows;
        this.syncItems();
      }
    } catch (e) {
      if (generation === this.generation) {
        this.failed = true;
      }
    } finally {
      if (generation === this.generation) {
        this.loading = false;
      }
    }
  }

  private isDirect(): boolean {
    return this.conn.mode === 'direct';
  }

  private hint(): ResourceStr {
    if (this.failed) {
      return $r('app.string.dash_groups_failed');
    }
    if (!this.profileReady) {
      return $r('app.string.home_no_profile');
    }
    if (this.totalCount === 0) {
      return $r('app.string.dash_groups_empty');
    }
    return $r('app.string.node_after_connect');
  }

  build() {
    Column({ space: 8 }) {
      DashboardCardHeader({
        title: $r('app.string.card_group'),
        glyph: 'layers',
        chevron: true,
        chevronVisible: this.interactive
      })
      if (this.visibleItems.length > 0) {
        Column() {
          ForEach(this.visibleItems, (item: DashboardGroupItem): void => {
            DashboardGroupRow({
              item: item,
              rowContext: this.rowContext,
              onPress: (): void => { this.onOpenGroup(item.name); }
            })
          }, (item: DashboardGroupItem): string => item.name)
          if (this.totalCount > MAX_ROWS) {
            Text($r('app.string.dash_groups_more', this.totalCount - MAX_ROWS))
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(12)
              .lineHeight(16)
              .height(16)
              .fontFeature('"tnum" on')
              .fontColor($r('sys.color.font_tertiary'))
              .margin({ top: 4 })
          }
        }
        .width('100%')
        .opacity(this.isDirect() ? DIRECT_OPACITY : 1)
        .animation({ duration: this.motionEnabled ? 300 : 0, curve: Curve.EaseOut })
      } else if (!this.profileLoaded || this.loading) {
        Column() {
          ForEach([0, 1], (_index: number): void => {
            Row({ space: 12 }) {
              Row().width(36).height(36).borderRadius(12).backgroundColor(this.appStyle.palette.track)
              Column({ space: 4 }) {
                Row().width('46%').height(14).borderRadius(4).backgroundColor(this.appStyle.palette.track)
                Row().width('70%').height(12).borderRadius(4).backgroundColor(this.appStyle.palette.track)
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)
              Row().width(DASHBOARD_GROUP_DELAY_MIN_WIDTH).height(26).borderRadius(13)
                .backgroundColor(this.appStyle.palette.track)
            }
            .width('100%')
            .height(GROUP_ROW_HEIGHT)
          }, (index: number): string => `${index}`)
        }
        .width('100%')
        .height(GROUP_PLACEHOLDER_HEIGHT)
        .opacity(0.55)
      } else {
        Column({ space: 8 }) {
          Stack() {
            AppGlyph({ name: 'layers', iconSize: 22, iconColor: $r('sys.color.font_secondary') })
          }
          .width(48)
          .height(48)
          .borderRadius(16)
          .backgroundColor(this.appStyle.palette.tileBackground)
          // 错误与重试放在同一行原位，不另增按钮行改变卡片高度。
          Row({ space: 6 }) {
            Text(this.hint())
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(14)
              .lineHeight(20)
              .height(20)
              .fontWeight(600)
              .fontColor(this.failed ? $r('app.color.status_error') : $r('sys.color.font_secondary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .flexShrink(1)
            if (this.failed) {
              Text($r('app.string.dash_retry'))
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(14)
                .lineHeight(20)
                .height(20)
                .fontWeight(600)
                .fontColor(this.appStyle.palette.brand)
                .maxLines(1)
            }
          }
          .height(20)
          .justifyContent(FlexAlign.Center)
          .constraintSize({ maxWidth: '100%' })
        }
        .width('100%')
        .height(GROUP_PLACEHOLDER_HEIGHT)
        .justifyContent(FlexAlign.Center)
      }
    }
    .alignItems(HorizontalAlign.Start)
    .attributeModifier(DASHBOARD_CARD)
    .backgroundColor(this.appStyle.palette.cardBackground)
    .onClick((): void => {
      if (!this.interactive) { return; }
      if (this.failed && !this.loading) {
        this.refresh();
      } else {
        this.onOpenGroup('');
      }
    })
  }
}
