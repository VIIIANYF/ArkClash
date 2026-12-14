import { SubscriptionUsage } from '../shared/profiles/Store';
import { AppearanceState, appAppearance } from './AppearanceState';
import { formatBytes, formatDate } from './Format';

@ComponentV2
export struct ProviderSubscriptionUsage {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require usage: SubscriptionUsage;
  @Param now: number = 0;

  @Computed
  get used(): number {
    return this.usage.upload + this.usage.download;
  }

  @Computed
  get share(): number {
    return this.usage.total > 0 ? Math.min(1, this.used / this.usage.total) : 0;
  }

  @Computed
  get meterColor(): ResourceColor {
    if (this.share >= 1) { return $r('app.color.status_error'); }
    return this.share >= 0.9 ? $r('app.color.warning') : this.appStyle.palette.brand;
  }

  @Computed
  get expiryMs(): number {
    return this.usage.expire * 1000;
  }

  build() {
    Column({ space: 4 }) {
      if (this.usage.total > 0 || this.used > 0) {
        Text(this.usage.total > 0 ? $r('app.string.usage_used', formatBytes(this.used), formatBytes(this.usage.total)) :
          $r('app.string.usage_used_amount', formatBytes(this.used)))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(13)
          .lineHeight(18)
          .fontFeature('"tnum" on')
          .fontColor($r('sys.color.font_secondary'))
      }
      if (this.usage.total > 0) {
        Progress({ value: this.share * 100, type: ProgressType.Linear })
          .width('100%')
          .style({ strokeWidth: 4, enableSmoothEffect: false })
          .color(this.meterColor)
          .backgroundColor(this.appStyle.palette.track)
          .accessibilityLevel('no')
      }
      if (this.expiryMs > 0) {
        Text($r('app.string.usage_expire', formatDate(this.expiryMs)))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(13)
          .lineHeight(18)
          .fontFeature('"tnum" on')
          .fontColor(this.expiryMs <= this.now ? $r('app.color.status_error') : $r('sys.color.font_secondary'))
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}
