import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { ExitIpQuality } from '../../client/ExitIpQuality';
import { uiResourceText } from '../../components/ResourceText';

export function exitIpTypeLabel(quality: ExitIpQuality | undefined, busy: boolean = false): ResourceStr {
  if (quality === undefined) {
    return busy ? $r('app.string.dash_ip_checking') : $r('app.string.dash_ip_type_unknown');
  }
  switch (quality.type) {
    case 'residential': return $r('app.string.dash_ip_residential');
    case 'mobile': return $r('app.string.dash_ip_mobile');
    case 'business': return $r('app.string.dash_ip_business');
    case 'hosting': return $r('app.string.dash_ip_hosting');
  }
}

export function exitIpQualityLabel(quality: ExitIpQuality | undefined, busy: boolean = false): ResourceStr {
  if (quality === undefined) {
    return busy ? $r('app.string.dash_ip_checking') : $r('app.string.dash_ip_quality_unknown');
  }
  switch (quality.level) {
    case 'good': return $r('app.string.dash_ip_quality_good');
    case 'normal': return $r('app.string.dash_ip_quality_normal');
    case 'risky': return $r('app.string.dash_ip_quality_risky');
  }
}

@ComponentV2
export struct DashboardIpQuality {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param quality: ExitIpQuality | undefined = undefined;
  @Param busy: boolean = false;
  @Param failed: boolean = false;

  private qualityTextColor(): ResourceColor {
    switch (this.quality?.level) {
      case 'good': return $r('app.color.success_foreground');
      case 'normal': return $r('app.color.warning');
      case 'risky': return $r('app.color.status_error');
      default: return $r('sys.color.font_secondary');
    }
  }

  private qualityBackgroundColor(): ResourceColor {
    switch (this.quality?.level) {
      case 'good': return $r('app.color.success_soft');
      case 'normal': return $r('app.color.warning_soft');
      case 'risky': return $r('app.color.error_soft');
      default: return this.appStyle.palette.tileBackground;
    }
  }

  @Builder
  Labels() {
    Row({ space: 6 }) {
      Text(this.quality === undefined && !this.busy && this.failed ?
        $r('app.string.dash_exit_failed') : exitIpTypeLabel(this.quality, this.busy))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(11.5)
        .fontWeight(600)
        .fontColor($r('sys.color.font_secondary'))
        .padding({ left: 8, right: 8 })
        .height(22)
        .borderRadius(11)
        .backgroundColor(this.appStyle.palette.tileBackground)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .flexShrink(1)
      // 没有质量结果时只留类型标签：单独的「未知」看不出指代对象。
      if (this.quality !== undefined) {
        Text(`${uiResourceText(this.getUIContext(), $r('app.string.dash_ip_quality'))} ${uiResourceText(this.getUIContext(), exitIpQualityLabel(this.quality, this.busy))}`)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(11.5)
          .fontWeight(600)
          .fontColor(this.qualityTextColor())
          .padding({ left: 8, right: 8 })
          .height(22)
          .borderRadius(11)
          .backgroundColor(this.qualityBackgroundColor())
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .flexShrink(1)
      }
    }
    .width('100%')
    .height(22)
  }

  build() {
    if (this.busy) {
      Row({ space: 6 }) {
        Row()
          .width(72)
          .height(22)
          .borderRadius(11)
          .backgroundColor(this.appStyle.palette.track)
        Row()
          .width(56)
          .height(22)
          .borderRadius(11)
          .backgroundColor(this.appStyle.palette.track)
      }
      .width('100%')
      .height(22)
      .opacity(0.55)
    } else {
      this.Labels()
    }
  }
}
