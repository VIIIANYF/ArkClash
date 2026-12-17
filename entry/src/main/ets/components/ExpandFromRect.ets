import { UIContext, curves } from '@kit.ArkUI';

export interface ExpandRect {
  x: number;
  y: number;
  width: number;
  height: number;
  radius: number;
}

/** 取带 id 的组件在窗口里的位置和大小（vp），组件还没布局好就返回 undefined。 */
export function componentRect(ui: UIContext, id: string, radius: number): ExpandRect | undefined {
  try {
    const info = ui.getComponentUtils().getRectangleById(id);
    if (info === undefined || info.size.width <= 0 || info.size.height <= 0) {
      return undefined;
    }
    return {
      x: ui.px2vp(info.windowOffset.x),
      y: ui.px2vp(info.windowOffset.y),
      width: ui.px2vp(info.size.width),
      height: ui.px2vp(info.size.height),
      radius: radius
    };
  } catch (e) {
    return undefined;
  }
}

const OPEN_MS = 460;
const CLOSE_MS = 340;
const HIGH_FRAME_RATE: ExpectedFrameRateRange = { min: 60, max: 120, expected: 120 };

/**
 * 行展开成页：外框从被点的卡片或行的位置和大小原位展开成全屏，收回时原位收回；下层页面不缩放、不压暗。
 * 打开：外框变大、底色由卡片色换成场景色，卡片影子在顶边很快淡出，内容从 0.94 长大。
 * 收回：内容缩到 0.9 快速淡出，卡片影子同时淡入，外框（卡片色）收到原位。
 * 放进透明背景的全屏模态里使用；parent 把 closing 设为 true 开始收回，收完回调 onClosed 再卸载模态。
 */
@ComponentV2
export struct ExpandFromRect {
  @Param @Require rect: ExpandRect;
  // 外框起始底色，取被点卡片的底色，收回时才不会露出另一种颜色。
  @Param baseColor: ResourceColor = Color.White;
  // 展开后的场景底色（径向渐变的色标）。
  @Param fieldColors: Array<[ResourceColor, number]> = [['#2F7BFF', 0], ['#0A59F7', 0.42], ['#0640C4', 1]];
  @Param reduceMotion: boolean = false;
  @Param closing: boolean = false;
  @Event onClosed: () => void = (): void => {};
  @BuilderParam ghost: () => void = this.noGhost;
  @BuilderParam content: () => void = this.noContent;
  @Local private frameX: number = 0;
  @Local private frameY: number = 0;
  @Local private frameW: number = 0;
  @Local private frameH: number = 0;
  @Local private frameRadius: number = 0;
  @Local private fieldOpacity: number = 0;
  @Local private ghostOpacity: number = 1;
  @Local private contentOpacity: number = 0;
  @Local private contentScale: number = 0.94;
  @Local private winW: number = 0;
  @Local private winH: number = 0;
  private started: boolean = false;
  private collapsing: boolean = false;
  private generation: number = 0;

  @Builder
  private noGhost(): void {}

  @Builder
  private noContent(): void {}

  aboutToAppear(): void {
    this.frameX = this.rect.x;
    this.frameY = this.rect.y;
    this.frameW = this.rect.width;
    this.frameH = this.rect.height;
    this.frameRadius = this.rect.radius;
  }

  @Monitor('closing')
  onClosingChanged(): void {
    if (this.closing && !this.collapsing) {
      this.collapsing = true;
      // 监听回调里改的状态不进动画事务，会直接跳到终点；跳出回调再开始收回动画。
      setTimeout((): void => this.collapse(), 0);
    }
  }

  private expand(): void {
    this.started = true;
    const generation = ++this.generation;
    if (this.reduceMotion) {
      this.applyOpen();
      return;
    }
    const ui = this.getUIContext();
    ui.animateTo({
      duration: OPEN_MS,
      curve: curves.cubicBezierCurve(0.2, 0.9, 0.25, 1),
      expectedFrameRateRange: HIGH_FRAME_RATE
    }, (): void => {
      this.frameX = 0;
      this.frameY = 0;
      this.frameW = this.winW;
      this.frameH = this.winH;
      this.frameRadius = 0;
    });
    ui.animateTo({ duration: 300, delay: 50, curve: Curve.EaseOut, expectedFrameRateRange: HIGH_FRAME_RATE }, (): void => {
      this.fieldOpacity = 1;
    });
    ui.animateTo({ duration: 160, delay: 20, curve: Curve.EaseOut, expectedFrameRateRange: HIGH_FRAME_RATE }, (): void => {
      this.ghostOpacity = 0;
    });
    ui.animateTo({ duration: 300, delay: 100, curve: Curve.EaseOut, expectedFrameRateRange: HIGH_FRAME_RATE }, (): void => {
      this.contentOpacity = 1;
    });
    ui.animateTo({
      duration: OPEN_MS,
      delay: 40,
      curve: curves.cubicBezierCurve(0.2, 0.9, 0.25, 1),
      expectedFrameRateRange: HIGH_FRAME_RATE
    }, (): void => {
      this.contentScale = 1;
    });
    // 记下代次：快速反向时，打开动画的收尾不能覆盖收回的状态。
    void generation;
  }

  private applyOpen(): void {
    this.frameX = 0;
    this.frameY = 0;
    this.frameW = this.winW;
    this.frameH = this.winH;
    this.frameRadius = 0;
    this.fieldOpacity = 1;
    this.ghostOpacity = 0;
    this.contentOpacity = 1;
    this.contentScale = 1;
  }

  private collapse(): void {
    ++this.generation;
    if (this.reduceMotion) {
      this.onClosed();
      return;
    }
    const ui = this.getUIContext();
    ui.animateTo({ duration: 150, curve: Curve.EaseIn, expectedFrameRateRange: HIGH_FRAME_RATE }, (): void => {
      this.contentOpacity = 0;
    });
    ui.animateTo({ duration: 300, curve: Curve.EaseIn, expectedFrameRateRange: HIGH_FRAME_RATE }, (): void => {
      this.contentScale = 0.9;
    });
    ui.animateTo({ duration: 200, curve: Curve.EaseIn, expectedFrameRateRange: HIGH_FRAME_RATE }, (): void => {
      this.fieldOpacity = 0;
    });
    ui.animateTo({ duration: 200, delay: 110, curve: Curve.EaseOut, expectedFrameRateRange: HIGH_FRAME_RATE }, (): void => {
      this.ghostOpacity = 1;
    });
    ui.animateTo({
      duration: CLOSE_MS,
      curve: curves.cubicBezierCurve(0.2, 0.9, 0.25, 1),
      expectedFrameRateRange: HIGH_FRAME_RATE,
      onFinish: (): void => {
        this.onClosed();
      }
    }, (): void => {
      this.frameX = this.rect.x;
      this.frameY = this.rect.y;
      this.frameW = this.rect.width;
      this.frameH = this.rect.height;
      this.frameRadius = this.rect.radius;
    });
  }

  build() {
    Stack() {
      Stack() {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor(this.baseColor)
        Column()
          .width('100%')
          .height('100%')
          .radialGradient({ center: ['50%', '42%'], radius: '90%', colors: this.fieldColors })
          .opacity(this.fieldOpacity)
        // 卡片影子：停在原卡片相对外框的位置，随外框展开淡出。
        Column() {
          this.ghost()
        }
        .width(this.rect.width)
        .height(this.rect.height)
        .position({ x: this.rect.x - this.frameX, y: this.rect.y - this.frameY })
        .opacity(this.ghostOpacity)
        .hitTestBehavior(HitTestMode.None)
        // 内容固定在窗口坐标里，外框只是它的取景框。
        Column() {
          this.content()
        }
        .width(this.winW)
        .height(this.winH)
        .position({ x: -this.frameX, y: -this.frameY })
        .opacity(this.contentOpacity)
        .scale({ x: this.contentScale, y: this.contentScale, centerX: this.winW / 2 - this.frameX, centerY: this.winH / 2 - this.frameY })
      }
      .width(this.frameW)
      .height(this.frameH)
      .borderRadius(this.frameRadius)
      .clip(true)
      .position({ x: this.frameX, y: this.frameY })
    }
    .width('100%')
    .height('100%')
    .onSizeChange((_old: SizeOptions, area: SizeOptions): void => {
      const w = Number(area.width);
      const h = Number(area.height);
      if (w > 0 && h > 0) {
        this.winW = w;
        this.winH = h;
        if (!this.started && !this.closing) {
          this.expand();
        } else if (!this.closing) {
          this.frameW = w;
          this.frameH = h;
        }
      }
    })
  }
}
