/**
 * 点光源：按下时在触点处亮起一团柔光，松手淡出。放进卡片的 overlay，卡片自己负责按压缩放和松手回弹（脉冲）。
 * 设计规范「按压」：记录卡、活动卡、回顾卡用点光源 + 松手脉冲（缩放 0.97）。
 */
@ComponentV2
export struct PressLight {
  @Param on: boolean = false;
  /** 触点在卡片内的位置（vp）。 */
  @Param pointX: number = 0;
  @Param pointY: number = 0;
  @Param cornerRadius: number = 16;
  @Param reduceMotion: boolean = true;
  /**
   * 宿主卡片的实测尺寸（vp），由卡片 onSizeChange 传入。
   * overlay 里写 100% 时，列表复用或转场后浮层尺寸会和卡片对不上，光只盖住卡片一部分并漏到卡片外。
   */
  @Param @Require boxWidth: number;
  @Param @Require boxHeight: number;

  build() {
    Column()
      .width(this.boxWidth)
      .height(this.boxHeight)
      .borderRadius(this.cornerRadius)
      .radialGradient({
        center: [this.pointX, this.pointY],
        radius: 110,
        colors: [[$r('sys.color.interactive_pressed'), 0], [Color.Transparent, 1]]
      })
      .opacity(this.on && !this.reduceMotion ? 1 : 0)
      .animation(this.reduceMotion ? { duration: 0 } : { duration: this.on ? 80 : 350, curve: Curve.EaseOut })
      .hitTestBehavior(HitTestMode.None)
  }
}
