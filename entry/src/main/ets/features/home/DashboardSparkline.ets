const SPARK_HEIGHT = 22;
// 描边宽 1.6，上下各留一点，峰值和零线不被裁掉。
const SPARK_TOP = 2;
const SPARK_BOTTOM = 20.5;

/** 首页统计块里的迷你走势图：折线加淡色面积；少于两个点时只画一条零线。 */
@ComponentV2
export struct DashboardSparkline {
  @Param values: number[] = [];
  @Param color: ResourceColor = Color.Transparent;
  @Param filled: boolean = true;
  // 纵轴满刻度的最小值：空闲时的零星数据不放大成尖峰。
  @Param minPeak: number = 1;
  @Local private trackWidth: number = 0;
  @Local private lineCommands: string = '';
  @Local private areaCommands: string = '';
  private density: number = 0;

  aboutToAppear(): void {
    this.density = this.getUIContext().vp2px(1);
    this.rebuildPaths();
  }

  // 折线与面积在单次遍历中用缓存的像素密度直接算出，避免每帧循环里上百次跨桥调用 vp2px。
  @Monitor('values', 'trackWidth', 'minPeak')
  rebuildPaths(): void {
    if (this.trackWidth <= 0) {
      this.lineCommands = '';
      this.areaCommands = '';
      return;
    }
    const density = this.density > 0 ? this.density : this.getUIContext().vp2px(1);
    this.density = density;
    const widthPx = Math.round(this.trackWidth * density * 10) / 10;
    const heightPx = Math.round(SPARK_HEIGHT * density * 10) / 10;
    const bottomPx = Math.round(SPARK_BOTTOM * density * 10) / 10;
    let line: string;
    if (this.values.length < 2) {
      line = `M0 ${bottomPx} L${widthPx} ${bottomPx}`;
    } else {
      let peak = this.minPeak;
      for (const value of this.values) {
        if (value > peak) {
          peak = value;
        }
      }
      const stepPx = widthPx / (this.values.length - 1);
      const spanPx = (SPARK_BOTTOM - SPARK_TOP) * density;
      const parts: string[] = [];
      for (let index = 0; index < this.values.length; index++) {
        const value = this.values[index];
        const x = Math.round(index * stepPx * 10) / 10;
        const y = Math.round((bottomPx - spanPx * Math.max(0, value) / peak) * 10) / 10;
        parts.push(`${index === 0 ? 'M' : 'L'}${x} ${y}`);
      }
      line = parts.join(' ');
    }
    this.lineCommands = line;
    this.areaCommands = `${line} L${widthPx} ${heightPx} L0 ${heightPx} Z`;
  }

  build() {
    Stack() {
      if (this.lineCommands !== '') {
        Path()
          .width('100%')
          .height(SPARK_HEIGHT)
          .commands(this.areaCommands)
          .fill(this.color)
          .fillOpacity(this.filled ? 0.12 : 0)
          .strokeWidth(0)
        Path()
          .width('100%')
          .height(SPARK_HEIGHT)
          .commands(this.lineCommands)
          .fillOpacity(0)
          .stroke(this.color)
          .strokeWidth(1.6)
          .strokeLineCap(LineCapStyle.Round)
          .strokeLineJoin(LineJoinStyle.Round)
          .strokeMiterLimit(4)
      }
    }
    .width('100%')
    .height(SPARK_HEIGHT)
    .accessibilityLevel('no')
    .onSizeChange((_previous: SizeOptions, current: SizeOptions): void => {
      const nextWidth = Number(current.width);
      if (nextWidth > 0 && Math.abs(nextWidth - this.trackWidth) > 0.5) {
        this.trackWidth = nextWidth;
      }
    })
  }
}
