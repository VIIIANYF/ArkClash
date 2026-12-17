import { AppearanceState, appAppearance } from './AppearanceState';

/** 节点倍率或前缀标签：倍率大于 1 偏暖，小于 1（含 0x）偏绿，其余（1x 或非倍率）是中性底。 */
@ComponentV2
export struct NodeTagChip {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require tag: string;
  // 标签是倍率时的数值（含 0x 的 0）；非倍率传 -1。
  @Param multiplier: number = -1;
  // 上下内边距，节点行 2，抽屉和代理组行 1。
  @Param vertical: number = 1;

  private tagInk(): ResourceColor {
    if (this.multiplier > 1) { return this.appStyle.isDark ? '#FFB566' : '#B4630A'; }
    if (this.multiplier >= 0 && this.multiplier < 1) { return this.appStyle.isDark ? '#5FD79A' : '#12804A'; }
    return $r('sys.color.font_secondary');
  }

  private tagFill(): ResourceColor {
    if (this.multiplier > 1) { return this.appStyle.isDark ? '#2EFFAA3C' : '#26FF9E28'; }
    if (this.multiplier >= 0 && this.multiplier < 1) { return this.appStyle.isDark ? '#293CC882' : '#1F12A150'; }
    return this.appStyle.palette.track;
  }

  build() {
    Text(this.tag)
      .fontFamily(this.appStyle.fontFamily)
      .fontSize(11)
      .lineHeight(14)
      .fontWeight(600)
      .fontFeature('"tnum" on')
      .fontColor(this.tagInk())
      .maxLines(1)
      .padding({ left: 6, right: 6, top: this.vertical, bottom: this.vertical })
      .borderRadius(8 + this.vertical / 2)
      .backgroundColor(this.tagFill())
      .flexShrink(0)
  }
}
