import { adaptiveSheet } from '../../components/WindowInsets';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { connection, Connection } from '../../client/Connection';
import { exitIpProbe, ExitIpProbe } from '../../client/ExitIp';
import { DASHBOARD_CARD } from '../../components/Theme';
import { ScrollSheet } from '../../components/ScrollSheet';
import { DashboardCardHeader } from './DashboardCardHeader';
import { dashboardSettings, DashboardSettings } from './DashboardSettings';
import { DashboardExitDetails } from './DashboardExitDetails';
import { DashboardIpQuality } from './DashboardIpQuality';
import { dashboardLink, DashboardLink } from './DashboardLink';
import { LeafBadge } from '../../components/LeafBadge';

/** 出口卡：整行展示当前出口 IP、完整归属与类型质量；点按打开详情抽屉。探测由首屏统一驱动。 */
@ComponentV2
export struct DashboardExit {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param visible: boolean = false;
  @Param interactive: boolean = true;
  @Param motionEnabled: boolean = false;
  @Local conn: Connection = connection;
  // 卡片和出口探测都跟随隔帧的连接状态（DashboardLink），连接、断开那一帧不重算这张卡。
  @Local link: DashboardLink = dashboardLink;
  @Local settings: DashboardSettings = dashboardSettings;
  @Local probe: ExitIpProbe = exitIpProbe;
  @Local details: boolean = false;
  private detailScroller: Scroller = new Scroller();
  private appeared: boolean = false;
  private refreshGeneration: number = 0;

  aboutToAppear(): void {
    this.appeared = true;
  }

  aboutToDisappear(): void {
    this.appeared = false;
    this.refreshGeneration++;
  }

  @Monitor('visible')
  hideDetails(): void {
    if (!this.visible) { this.details = false; }
  }

  private address(): ResourceStr {
    if (this.settings.hideIp) {
      return '*****';
    }
    if (this.probe.result !== undefined) {
      return this.probe.result.ip;
    }
    return this.probe.busy ? $r('app.string.exit_ip_loading') : $r('app.string.dash_exit_failed');
  }

  private origin(): ResourceStr {
    const result = this.probe.result;
    if (result === undefined) { return '—'; }
    const parts: string[] = [];
    if (result.country !== '') { parts.push(result.country); }
    if (result.org !== '') { parts.push(result.org); }
    if (result.asn !== '' && !result.org.includes(result.asn)) { parts.push(result.asn); }
    return parts.join(' · ') || '—';
  }

  private showError(message: ResourceStr): void {
    if (this.appeared && this.visible) {
      this.getUIContext().getPromptAction().showToast({ message: message, duration: 4000 });
    }
  }

  private async refresh(): Promise<void> {
    if (!this.appeared || !this.visible || !this.interactive || this.conn.busy || this.probe.busy) {
      return;
    }
    const generation = ++this.refreshGeneration;
    await this.probe.refresh();
    if (generation !== this.refreshGeneration) {
      return;
    }
    if (this.probe.failed) {
      this.showError(this.probe.failure === 'capacity' ? $r('app.string.dash_probe_busy') :
        this.probe.failure === 'routeChanged' ? $r('app.string.dash_probe_changed') :
        $r('app.string.dash_exit_failed'));
    } else if (this.probe.qualityFailed) {
      this.showError($r('app.string.dash_ip_quality_failed'));
    }
  }

  private countryCode(): string {
    const code = this.probe.result?.countryCode ?? '';
    return new RegExp('^[A-Za-z]{2}$').test(code) ? code.toUpperCase() : '';
  }

  @Builder
  Details() {
    ScrollSheet({
      heading: $r('app.string.dash_exit_details'),
      showClose: true,
      scroller: this.detailScroller,
      onClose: (): void => { this.details = false; }
    }) {
      DashboardExitDetails({ visible: this.visible && this.details, scroller: this.detailScroller,
        onRefresh: (): void => { this.refresh(); } })
    }
  }

  private loadingExit(): boolean {
    return this.probe.result === undefined && !this.probe.failed;
  }

  build() {
    Column() {
      DashboardCardHeader({
        title: $r('app.string.card_exit'),
        glyph: 'locate',
        chevron: true,
        chevronVisible: this.interactive
      })
      Row({ space: 12 }) {
        Column() {
          if (this.loadingExit() && !this.settings.hideIp) {
            // 骨架容器与真实地址行同高（26vp），加载完成后不改变卡片高度。
            Row() {
              Row()
                .width(156)
                .height(18)
                .borderRadius(4)
                .backgroundColor(this.appStyle.palette.track)
                .opacity(0.55)
            }
            .width('100%')
            .height(26)
            .alignItems(VerticalAlign.Center)
          } else {
            Text(this.address())
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(20)
              .minFontSize(14)
              .maxFontSize(20)
              .heightAdaptivePolicy(TextHeightAdaptivePolicy.MIN_FONT_SIZE_FIRST)
              .lineHeight(26)
              .height(26)
              .width('100%')
              .fontWeight(600)
              .letterSpacing(-0.2)
              .fontFeature('"tnum" on')
              .fontColor(this.probe.failed && this.probe.result === undefined && !this.settings.hideIp ?
                $r('app.color.status_error') : $r('sys.color.font_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          if (this.loadingExit()) {
            Row() {
              Row()
                .width('56%')
                .height(13)
                .borderRadius(4)
                .backgroundColor(this.appStyle.palette.track)
                .opacity(0.55)
            }
            .width('100%')
            .height(18)
            .alignItems(VerticalAlign.Center)
            .margin({ top: 3 })
          } else {
            Text(this.origin())
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(13)
              .lineHeight(18)
              .height(18)
              .width('100%')
              .fontColor($r('sys.color.font_secondary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .margin({ top: 3 })
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        // 右侧固定 40×40 地区叶徽占位，与标题栏箭头及编辑态手柄错开，连接切换不挤动左侧文本。
        Stack() {
          if (this.countryCode() !== '') {
            LeafBadge({ code: this.countryCode(), leafSize: 40, codeSize: 12, active: this.link.connected })
          } else {
            LeafBadge({ leafSize: 40, ghost: true })
          }
        }
        .width(40)
        .height(40)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .margin({ top: 12 })
      // 始终保留类型与质量行占位，避免加载与连接切换引起卡片高度跳动。
      Stack({ alignContent: Alignment.TopStart }) {
        DashboardIpQuality({ quality: this.probe.quality,
          busy: this.probe.quality === undefined && (this.probe.busy || this.probe.qualityBusy),
          failed: this.probe.qualityFailed })
      }
      .width('100%')
      .height(22)
      .margin({ top: 10 })
    }
    .alignItems(HorizontalAlign.Start)
    .attributeModifier(DASHBOARD_CARD)
    .backgroundColor(this.appStyle.palette.cardBackground)
    .onClick((): void => { if (this.interactive) { this.details = true; } })
    .accessibilityDescription($r('app.string.dash_exit_hint'))
    .bindSheet($$this.details, this.Details, adaptiveSheet({
      detents: [SheetSize.MEDIUM, SheetSize.LARGE], scrollSizeMode: ScrollSizeMode.CONTINUOUS,
      systemMaterial: this.appStyle.sheetMaterial(), showClose: false, dragBar: false
    }))
  }
}
