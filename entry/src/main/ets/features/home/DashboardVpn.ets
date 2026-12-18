import { adaptiveSheet } from '../../components/WindowInsets';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { connection, Connection } from '../../client/Connection';
import { LabeledValue } from '../../components/Labels';
import { ScrollSheet } from '../../components/ScrollSheet';
import { DASHBOARD_CARD, PAGE_GUTTER } from '../../components/Theme';
import { DashboardCardHeader } from './DashboardCardHeader';

@ComponentV2
export struct DashboardVpn {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param visible: boolean = false;
  @Param interactive: boolean = true;
  @Param motionEnabled: boolean = false;
  @Local conn: Connection = connection;
  @Local details: boolean = false;
  private detailScroller: Scroller = new Scroller();

  @Monitor('visible')
  sync(): void {
    if (!this.visible) { this.details = false; }
  }

  private title(): ResourceStr {
    if (!this.conn.connected && !this.conn.tunAttached) {
      return $r('app.string.dash_vpn_off');
    }
    return this.conn.sessionMode === 'tun' ? $r('app.string.dash_vpn_mode_tun') : $r('app.string.dash_vpn_mode_proxy');
  }

  @Builder
  Details() {
    ScrollSheet({
      heading: $r('app.string.dash_vpn'),
      showClose: true,
      scroller: this.detailScroller,
      onClose: (): void => { this.details = false; }
    }) {
      Scroll(this.detailScroller) {
        Column({ space: 16 }) {
          Text(this.conn.sessionMode === 'tun' ? $r('app.string.dash_vpn_mode_tun') :
            $r('app.string.dash_vpn_mode_proxy'))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(17)
            .lineHeight(22)
            .fontWeight(600)
            .width('100%')
            .padding({ left: 5, right: 5 })
        Column({ space: 16 }) {
          LabeledValue({ label: $r('app.string.dash_vpn_listeners'), value: this.conn.listenersOpen ?
            $r('app.string.dash_vpn_open') : $r('app.string.dash_vpn_closed') })
            .width('100%')
          LabeledValue({ label: $r('app.string.dash_vpn_tun'), value: this.conn.tunAttached ?
            $r('app.string.dash_vpn_attached') : $r('app.string.dash_vpn_detached') })
            .width('100%')
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding(16)
        .borderRadius(22)
        .backgroundColor(this.appStyle.palette.tileBackground)
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, bottom: 24 })
    }
      .width('100%')
      .height('100%')
      .align(Alignment.TopStart)
      .clipContent(ContentClipMode.SAFE_AREA)
      .scrollBar(BarState.Off)
    }
  }

  build() {
    Column() {
      DashboardCardHeader({
        title: $r('app.string.dash_vpn'),
        glyph: 'vpn',
        chevron: true,
        chevronVisible: this.interactive
      })
      Text(this.title())
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(17.5)
        .lineHeight(22)
        .height(22)
        .fontWeight(600)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .margin({ top: 12 })
      Text($r('app.string.dash_vpn_tun'))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(12.5)
        .lineHeight(17)
        .height(17)
        .fontColor($r('sys.color.font_secondary'))
        .maxLines(1)
        .margin({ top: 2 })
      Row({ space: 5 }) {
        Row()
          .width(6)
          .height(6)
          .borderRadius(3)
          .backgroundColor(this.conn.tunAttached ? $r('app.color.success_foreground') : $r('sys.color.font_secondary'))
          .animation({ duration: this.motionEnabled ? 200 : 0, curve: Curve.EaseOut })
        Text(this.conn.tunAttached ? $r('app.string.dash_vpn_attached') : $r('app.string.dash_vpn_detached'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(12.5)
          .lineHeight(17)
          .height(17)
          .fontWeight(600)
          .fontColor(this.conn.tunAttached ? $r('app.color.success_foreground') : $r('sys.color.font_secondary'))
          .maxLines(1)
      }
      .height(17)
      .margin({ top: 10 })
    }
    .alignItems(HorizontalAlign.Start)
    .attributeModifier(DASHBOARD_CARD)
    .backgroundColor(this.appStyle.palette.cardBackground)
    .accessibilityText($r('app.string.dash_vpn'))
    .accessibilityDescription($r('app.string.dash_vpn_capability'))
    .onClick((): void => { if (this.interactive) { this.details = true; } })
    .bindSheet($$this.details, this.Details, adaptiveSheet({
      detents: [SheetSize.MEDIUM, SheetSize.LARGE], scrollSizeMode: ScrollSizeMode.CONTINUOUS,
      systemMaterial: this.appStyle.sheetMaterial(), showClose: false, dragBar: false
    }))
  }
}
