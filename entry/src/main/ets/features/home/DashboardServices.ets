import { LengthMetrics } from '@kit.ArkUI';
import { adaptiveSheet } from '../../components/WindowInsets';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { common } from '@kit.AbilityKit';
import { connection, Connection } from '../../client/Connection';
import { AppGlyph } from '../../components/AppGlyph';
import { KeyedListSource } from '../../components/KeyedListSource';
import { SHEET_CARD_RADIUS } from '../../components/SheetParts';
import { DASHBOARD_CARD, HEADER_ACTION, HEADER_GAP,
  HEADER_ICON_SIZE, PAGE_GUTTER } from '../../components/Theme';
import { uiResourceText } from '../../components/ResourceText';
import { DashboardCardHeader } from './DashboardCardHeader';
import { dashboardLink, DashboardLink } from './DashboardLink';
import { DashboardServiceRow, serviceFailed, serviceLatency, serviceShortLabel } from './DashboardServiceRow';
import { dashboardServiceState, DashboardServiceState } from './DashboardServiceState';
import { dashboardSettings, DashboardSettings } from './DashboardSettings';
import { serviceInfo, ServiceSlot } from './Services';

// 延迟达到这个值（毫秒）就按偏慢显示。
const SLOW_LATENCY_MS = 200;

interface ServiceManageRowItem {
  readonly key: string;
}

@ComponentV2
export struct DashboardServices {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param visible: boolean = false;
  @Param interactive: boolean = true;
  @Param motionEnabled: boolean = false;
  @Param profileId: string = '';
  @Local conn: Connection = connection;
  // 卡片和检测都跟随隔帧的连接状态（DashboardLink），连接、断开那一帧不重算这张卡。
  @Local link: DashboardLink = dashboardLink;
  @Local settings: DashboardSettings = dashboardSettings;
  @Local state: DashboardServiceState = dashboardServiceState;
  @Local details: boolean = false;
  @Local managing: boolean = false;
  private context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
  private manualGeneration: number = 0;
  private manageRows: KeyedListSource<ServiceManageRowItem> = new KeyedListSource<ServiceManageRowItem>();

  private syncManageRows(): void {
    this.manageRows.replace(this.settings.services.map((slot: ServiceSlot): ServiceManageRowItem => ({ key: slot.id })));
  }

  aboutToAppear(): void {
    this.sync();
  }

  aboutToDisappear(): void {
    this.manualGeneration++;
    this.state.suspend();
  }

  @Monitor('visible', 'interactive', 'details', 'managing', 'settings.ready', 'settings.revision', 'profileId',
    'conn.routeRevision', 'conn.mode', 'conn.modePending', 'conn.sessionMode', 'conn.forward', 'conn.state',
    'link.connected')
  sync(): void {
    this.manualGeneration++;
    const route = `${this.profileId}:${this.conn.routeRevision}:${this.conn.mode}:` +
      `${this.conn.sessionMode}:${this.conn.forward}`;
    const ids = this.enabledIds();
    // 未连接时不检测，卡片和抽屉都显示未测。link.connected 为真时连接一定不在切换中，不另看 conn.busy：
    // 断开那一帧还看 busy 会立刻中止进行中的检测，服务格跟着在眼罩那一帧重算。
    this.state.observe(this.context.filesDir, route, this.link.connected,
      this.visible && this.interactive && this.link.connected && this.settings.ready &&
        !this.conn.modePending && !this.managing,
      this.details ? ids : ids.slice(0, 4));
    if (!this.visible) {
      this.details = false;
      this.managing = false;
    }
  }

  private enabledSlots(): ServiceSlot[] {
    return this.settings.services.filter((slot: ServiceSlot): boolean => slot.visible);
  }

  private enabledIds(): string[] {
    return this.enabledSlots().map((slot: ServiceSlot): string => slot.id);
  }

  private async setVisible(id: string, visible: boolean): Promise<void> {
    if (this.settings.saving || this.settings.hasDraft) { return; }
    const slots = this.settings.services.map((slot: ServiceSlot): ServiceSlot => ({
      id: slot.id, visible: slot.id === id ? visible : slot.visible, legacy: slot.legacy, raw: slot.raw
    }));
    try {
      await this.settings.commit({ services: slots }, this.settings.revision);
    } catch (e) {
      // 首页统一消费 settings.failure，抽屉不重复提示。
    }
  }

  private async move(from: number, to: number): Promise<void> {
    if (this.settings.saving || this.settings.hasDraft) { return; }
    const slots = this.settings.services.slice();
    if (from < 0 || from >= slots.length || to < 0 || to >= slots.length || from === to) {
      return;
    }
    const moved = slots.splice(from, 1)[0];
    slots.splice(to, 0, moved);
    // List 拖拽已完成视觉移位，只静默同步数据源，避免全量重载造成的跳动。
    this.manageRows.moveQuietly(from, to);
    try {
      await this.settings.commit({ services: slots }, this.settings.revision);
    } catch (e) {
      this.syncManageRows();
    }
  }

  private async run(ids: string[]): Promise<void> {
    if (!this.visible || !this.details || !this.interactive || this.conn.busy || this.conn.modePending || this.state.busy) {
      return;
    }
    if (!this.link.connected) {
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.dash_check_after_connect') });
      return;
    }
    const generation = ++this.manualGeneration;
    await this.state.run(ids);
    if (generation === this.manualGeneration && this.visible && this.details && this.state.failed) {
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.dash_probe_failed') });
    }
  }


  @Builder
  SheetHeader() {
    Row({ space: HEADER_GAP }) {
      Column({ space: 1 }) {
        Text($r('app.string.card_services'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(20)
          .lineHeight(26)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.managing ? $r('app.string.dash_service_manage_hint') :
          $r('app.string.dash_service_count', this.enabledSlots().length))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(12.5)
          .lineHeight(17)
          .fontColor($r('sys.color.font_secondary'))
          .maxLines(1)
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      Button({ type: ButtonType.Circle, stateEffect: true }) {
        Stack() {
          if (this.state.busy) {
            LoadingProgress().width(HEADER_ICON_SIZE).height(HEADER_ICON_SIZE).color(this.appStyle.palette.brand)
              .hitTestBehavior(HitTestMode.None)
          } else {
            AppGlyph({ name: 'bolt', iconSize: HEADER_ICON_SIZE, iconColor: $r('sys.color.font_primary') })
          }
        }
        .width('100%')
        .height('100%')
        .backgroundColor($r('sys.color.comp_background_tertiary'))
      }
      .attributeModifier(HEADER_ACTION)
      .backgroundColor(Color.Transparent)
      .clip(true)
      .systemMaterial(this.appStyle.headerMaterial())
      .enabled(!this.managing && !this.conn.busy && !this.conn.modePending)
      .visibility(this.managing ? Visibility.Hidden : Visibility.Visible)
      .accessibilityText(this.state.busy ? $r('app.string.action_cancel') : $r('app.string.dash_check_all'))
      .onClick((): void => {
        if (this.managing) { return; }
        if (this.state.busy) {
          this.manualGeneration++;
          this.state.cancel();
        } else {
          this.run(this.enabledIds());
        }
      })
      // 内层补底色避免 systemMaterial 重跑时闪白；不用 enabled(!hasDraft) 防止 5ms 写盘期间对号闪灰。
      Button({ type: ButtonType.Circle, stateEffect: true }) {
        Stack() {
          AppGlyph({ name: this.managing ? 'check' : 'edit', iconSize: HEADER_ICON_SIZE,
            iconColor: this.managing ? this.appStyle.palette.brand : $r('sys.color.font_primary') })
        }
        .width('100%')
        .height('100%')
        .backgroundColor($r('sys.color.comp_background_tertiary'))
      }
      .attributeModifier(HEADER_ACTION)
      .backgroundColor(Color.Transparent)
      .clip(true)
      .systemMaterial(this.appStyle.headerMaterial())
      .accessibilityText(this.managing ? $r('app.string.dash_done') : $r('app.string.dash_service_manage'))
      .onClick((): void => {
        if (this.settings.saving || this.settings.hasDraft) { return; }
        const next = !this.managing;
        if (next) {
          this.syncManageRows();
        }
        this.managing = next;
      })
    }
    .width('100%')
    .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 20, bottom: 8 })
  }

  @Builder
  Details() {
    Column({ space: 8 }) {
      this.SheetHeader()
      if (this.managing) {
        List({ space: 8 }) {
          LazyForEach(this.manageRows, (row: ServiceManageRowItem): void => {
            ListItem() {
              DashboardServiceRow({
                slotId: row.key,
                managing: true,
                onToggle: (visible: boolean): void => { this.setVisible(row.key, visible); },
                onRun: (): void => { this.run([row.key]); }
              })
            }
            // 圆角、底色与裁切挂在 ListItem 自身，让原生 onMove 浮起投影沿圆角绘制，避免透明四角透出矩形底影。
            .backgroundColor(this.appStyle.palette.cardBackground)
            .borderRadius(SHEET_CARD_RADIUS)
            .clip(true)
          }, (row: ServiceManageRowItem): string => row.key)
            .onMove((from: number, to: number): void => { this.move(from, to); })
        }
        .width('100%')
        .layoutWeight(1)
        // ListItem 保持卡片自身宽，避免系统拖拽高亮溢出到左右留白；用 BOUNDARY 裁剪边界防止放大被 padding 裁切。
        .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER })
        .clipContent(ContentClipMode.BOUNDARY)
        .clip(false)
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
        .cachedCount(2, true)
        .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(16) })
        // 上下预留 16vp 缓冲，防止首尾项长按放大与投影在列表边界被硬切。
        .contentStartOffset(16)
        .contentEndOffset(20)
      } else {
        List({ space: 8 }) {
          ForEach(this.enabledSlots(), (slot: ServiceSlot): void => {
            ListItem() {
              DashboardServiceRow({
                slotId: slot.id,
                managing: false,
                onToggle: (visible: boolean): void => { this.setVisible(slot.id, visible); },
                onRun: (): void => { this.run([slot.id]); }
              })
            }
            .backgroundColor(this.appStyle.palette.cardBackground)
            .borderRadius(SHEET_CARD_RADIUS)
            .clip(true)
          }, (slot: ServiceSlot): string => slot.id)
        }
        .width('100%')
        .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER })
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
        .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(16) })
        .contentStartOffset(16)
        .contentEndOffset(20)
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .height('100%')
    .padding({ bottom: 24 })
  }

  // 仅首次尚无结果时显示转圈；已有结果后再次刷新保留旧读数，新结果到位原地替换。
  private initialChecking(slot: ServiceSlot): boolean {
    return this.link.connected && this.state.busyIds.includes(slot.id) && this.state.results[slot.id] === undefined;
  }

  private latencyOf(slot: ServiceSlot): number {
    return this.link.connected && !this.initialChecking(slot) ? serviceLatency(this.state.results[slot.id]) : 0;
  }

  private statusWord(slot: ServiceSlot): ResourceStr {
    if (!this.link.connected) { return $r('app.string.dash_svc_untested'); }
    return this.state.failed && this.state.results[slot.id] === undefined ? $r('app.string.dash_svc_failed') :
      serviceShortLabel(this.state.results[slot.id]);
  }

  private dotColor(slot: ServiceSlot): ResourceColor {
    if (!this.link.connected || this.initialChecking(slot)) { return $r('sys.color.font_tertiary'); }
    const result = this.state.results[slot.id];
    if (result?.reachability === 'reachable') { return $r('app.color.status_connected'); }
    return result === undefined && !this.state.failed ? $r('sys.color.font_tertiary') : $r('app.color.warning');
  }

  // 数字延迟 200ms 以内用主色，更慢用告警色；没有延迟时显示状态文字，不可用类用错误色。
  private valueColor(slot: ServiceSlot, latency: number): ResourceColor {
    if (latency > 0) {
      return latency < SLOW_LATENCY_MS ? $r('sys.color.font_primary') : $r('app.color.warning');
    }
    const result = this.state.results[slot.id];
    if (!this.link.connected || result === undefined) { return $r('sys.color.font_tertiary'); }
    return serviceFailed(result) ? $r('app.color.status_error') : $r('app.color.warning');
  }

  /** 首页卡片里的单个服务：品牌图标带状态点，下面是大号延迟。 */
  @Builder
  ServiceCell(slot: ServiceSlot) {
    Column({ space: 8 }) {
      Stack({ alignContent: Alignment.BottomEnd }) {
        Stack() {
          if (serviceInfo(slot.id) !== undefined) {
            Image(serviceInfo(slot.id)?.icon)
              .width(22)
              .height(22)
              .objectFit(ImageFit.Contain)
          } else {
            Text(slot.id.slice(0, 1).toUpperCase()).fontFamily(this.appStyle.fontFamily).fontSize(16)
          }
        }
        .width(40)
        .height(40)
        .borderRadius(13)
        .backgroundColor($r('app.color.service_icon_background'))
        // 用带边框的圆角 Row 代替 Circle.fill，状态切换时颜色可平滑过渡。
        Row()
          .width(13)
          .height(13)
          .borderRadius(6.5)
          .backgroundColor(this.dotColor(slot))
          .border({ width: 2.5, color: this.appStyle.palette.cardBackground })
          .animation({ duration: this.motionEnabled ? 200 : 0, curve: Curve.EaseOut })
          .offset({ x: 3, y: 3 })
      }
      .width(40)
      .height(40)
      .grayscale(this.link.connected ? 0 : 1)
      .opacity(this.link.connected ? 1 : 0.55)
      Row({ space: 1 }) {
        if (this.initialChecking(slot)) {
          LoadingProgress().width(16).height(16).color(this.appStyle.palette.brand)
        } else if (this.latencyOf(slot) > 0) {
          Text(this.latencyOf(slot).toString())
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(this.latencyOf(slot) < SLOW_LATENCY_MS ? 17 : 14)
            .lineHeight(20)
            .height(20)
            .fontWeight(600)
            .fontFeature('"tnum" on')
            .fontColor(this.valueColor(slot, this.latencyOf(slot)))
            .maxLines(1)
          Text('ms')
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(11)
            .lineHeight(20)
            .height(20)
            .fontColor($r('sys.color.font_tertiary'))
        } else {
          Text(this.statusWord(slot))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(13)
            .lineHeight(20)
            .height(20)
            .fontWeight(500)
            .fontColor(this.valueColor(slot, 0))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .height(20)
      .opacity(this.link.connected && this.state.busyIds.includes(slot.id) &&
        this.state.results[slot.id] !== undefined ? 0.55 : 1)
      .constraintSize({ maxWidth: '100%' })
    }
    .width('25%')
    .padding({ left: 2, right: 2 })
    .accessibilityText(uiResourceText(this.getUIContext(), serviceInfo(slot.id)?.name ?? slot.id))
  }

  build() {
    Column({ space: 14 }) {
      DashboardCardHeader({ title: $r('app.string.card_services'), glyph: 'verified', chevron: true,
        chevronVisible: this.interactive })
      Row() {
        ForEach(this.enabledSlots().slice(0, 4), (slot: ServiceSlot): void => {
          this.ServiceCell(slot)
        }, (slot: ServiceSlot): string => slot.id)
      }
      .width('100%')
      .height(68)
    }
    .alignItems(HorizontalAlign.Start)
    .attributeModifier(DASHBOARD_CARD)
    .backgroundColor(this.appStyle.palette.cardBackground)
    .onClick((): void => { if (this.interactive) { this.details = true; } })
    .bindSheet($$this.details, this.Details, adaptiveSheet({
      detents: [SheetSize.MEDIUM, SheetSize.LARGE], scrollSizeMode: ScrollSizeMode.CONTINUOUS,
      systemMaterial: this.appStyle.sheetMaterial(), showClose: false,
      backgroundColor: this.appStyle.palette.pageBackground,
      onDisappear: (): void => { this.managing = false; }
    }))
  }
}
