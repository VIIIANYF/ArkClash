import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { AppGlyph } from '../../components/AppGlyph';
import { PROXY_GROUP_RADIUS } from './ProxyMetrics';

@ComponentV2
export struct ProxyStateCard {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param available: boolean = true;
  @Event onRuleMode: () => void = (): void => {};

  build() {
    Row({ space: 12 }) {
      AppGlyph({ name: 'arrowForward', iconSize: 24,
        iconColor: $r('sys.color.font_secondary') })
      Column() {
        Text($r('app.string.proxy_direct_title'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(15)
          .lineHeight(21)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
        Text($r('app.string.proxy_direct_hint'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(12.5)
          .lineHeight(18)
          .fontColor($r('sys.color.font_secondary'))
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      Button({ type: ButtonType.Capsule, stateEffect: true }) {
        Text($r('app.string.proxy_switch_rule'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(13.5)
          .fontWeight(600)
          .fontColor(this.appStyle.palette.brand)
      }
      .height(34)
      .padding({ left: 14, right: 14 })
      .backgroundColor(this.appStyle.palette.brandSoft)
      .enabled(this.available)
      .onClick((): void => { this.onRuleMode(); })
    }
    .width('100%')
    .constraintSize({ minHeight: 64 })
    .padding({ left: 16, right: 14, top: 10, bottom: 10 })
    .borderRadius(PROXY_GROUP_RADIUS)
    .backgroundColor(this.appStyle.palette.cardBackground)
  }
}
