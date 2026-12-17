import { AppearanceState, appAppearance } from './AppearanceState';
import { INTERACTIVE_FRAME_RATE } from './Motion';
import { accessibility } from '@kit.AccessibilityKit';
import { curves, UIContext, UIUtils } from '@kit.ArkUI';

// 对齐设计稿 Mn.css 触点波纹：纯色圆 300ms cubic-bezier(.2,.7,.3,1) 铺满，松手 250ms linear 淡出。
const RIPPLE_EXPAND_MS = 300;
const RIPPLE_FADE_MS = 250;
const RIPPLE_CANCEL_MS = 80;
const RIPPLE_CURVE: ICurve = curves.cubicBezierCurve(0.2, 0.7, 0.3, 1);

/** 系统没开「减弱动态效果」时才做触点扩散。 */
export function rippleAllowed(): boolean {
  try {
    return !accessibility.isAnimationReduceEnabledSync();
  } catch (e) {
    return true;
  }
}

/**
 * 列表行和节点行的按压反馈（设计规范「按压 · 触点扩散」）：从手指按下的位置扩散到整行，松手淡出；
 * 手指滑动超过 8vp 视为在滚动，立刻淡掉。放在行的最底层，行自己用 onTouch 把事件交给 PressRippleState。
 */

@ObservedV2
export class PressRippleState {
  @Trace visible: boolean = false;
  @Trace flat: boolean = false;
  @Trace originX: number = 0;
  @Trace originY: number = 0;
  @Trace diameter: number = 0;
  @Trace inkScale: number = 0;
  @Trace inkOpacity: number = 0;
  // 反馈层按行的实测尺寸绝对定位，不参与父容器的尺寸计算，否则自适应高度的行会被它撑满整个列表。
  @Trace boxWidth: number = 0;
  @Trace boxHeight: number = 0;
  private width: number = 0;
  private height: number = 0;
  private pressed: boolean = false;

  resize(width: number, height: number): void {
    this.width = width;
    this.height = height;
    this.boxWidth = width;
    this.boxHeight = height;
  }

  recycle(): void {
    // 回收期间 V2 已冻结，复用解冻后再清可见状态，避免吞掉 UI 刷新。
    this.pressed = false;
  }

  reset(): void {
    this.pressed = false;
    this.visible = false;
    this.flat = false;
  }

  touch(event: TouchEvent, context: UIContext, motionEnabled: boolean, holdOnUp: boolean = false): void {
    const point = event.changedTouches[0] ?? event.touches[0];
    if (!motionEnabled) {
      // 减弱动态时关闭扩散波纹，仅保留无动画的整行按下底色。
      if (event.type === TouchType.Down && point !== undefined) {
        this.pressed = true;
        this.originX = point.x;
        this.originY = point.y;
        this.flat = true;
        this.visible = true;
        this.inkOpacity = 1;
      } else if (event.type === TouchType.Cancel || event.touches.length > 1 ||
        (event.type === TouchType.Move && point !== undefined &&
          Math.hypot(point.x - this.originX, point.y - this.originY) > 8) ||
        (event.type === TouchType.Up && !holdOnUp)) {
        this.reset();
      }
      return;
    }
    if (event.type === TouchType.Cancel || event.touches.length > 1) {
      this.fadeOut(context, true);
      return;
    }
    if (event.type === TouchType.Down && point !== undefined && this.width > 0 && this.height > 0) {
      this.pressed = true;
      // 直径取到最远角的两倍，纯色圆扩到 scale(1) 时完整铺满四角。
      const radius = Math.hypot(Math.max(point.x, this.width - point.x), Math.max(point.y, this.height - point.y));
      // 零时长事务中断上次反馈；扩散与淡出交给渲染侧，不占用逐帧回调。
      context.animateToImmediately({ duration: 0 }, (): void => {
        UIUtils.applySync((): void => {
          this.flat = false;
          this.visible = true;
          this.originX = point.x;
          this.originY = point.y;
          this.diameter = radius * 2;
          this.inkScale = 0;
          this.inkOpacity = 1;
        });
      });
      context.animateTo({ duration: RIPPLE_EXPAND_MS, curve: RIPPLE_CURVE, expectedFrameRateRange: INTERACTIVE_FRAME_RATE },
        (): void => {
          UIUtils.applySync((): void => { this.inkScale = 1; });
        });
    } else if (event.type === TouchType.Up) {
      if (!holdOnUp) {
        this.fadeOut(context, false);
      }
    } else if (event.type === TouchType.Move && point !== undefined &&
      Math.hypot(point.x - this.originX, point.y - this.originY) > 8) {
      this.fadeOut(context, true);
    }
  }

  /** 将当前波纹淡出；供值下拉菜单收起或节点卡放弃选中时调用。 */
  fadeOut(context: UIContext, cancelled: boolean = false): void {
    if (!this.pressed && !this.visible) {
      return;
    }
    this.pressed = false;
    if (this.flat) {
      this.reset();
      return;
    }
    context.animateTo({
      duration: cancelled ? RIPPLE_CANCEL_MS : RIPPLE_FADE_MS, delay: 0, curve: Curve.Linear,
      expectedFrameRateRange: INTERACTIVE_FRAME_RATE
    }, (): void => {
      UIUtils.applySync((): void => { this.inkOpacity = 0; });
    });
  }
}

@ComponentV2
export struct PressRipple {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require feedback: PressRippleState;
  @Param color: ResourceColor | undefined = undefined;

  private tint(): ResourceColor {
    return this.color ?? this.appStyle.palette.proxyPressFeedback;
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      if (this.feedback.visible) {
        if (this.feedback.flat) {
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor(this.tint())
            .opacity(this.feedback.inkOpacity)
        } else {
          Column()
            .width(this.feedback.diameter)
            .height(this.feedback.diameter)
            .borderRadius(this.feedback.diameter / 2)
            .backgroundColor(this.tint())
            .position({ x: this.feedback.originX - this.feedback.diameter / 2,
              y: this.feedback.originY - this.feedback.diameter / 2 })
            .scale({ x: this.feedback.inkScale, y: this.feedback.inkScale })
            .opacity(this.feedback.inkOpacity)
        }
      }
    }
    .width(this.feedback.boxWidth)
    .height(this.feedback.boxHeight)
    .position({ x: 0, y: 0 })
    .hitTestBehavior(HitTestMode.None)
    .accessibilityLevel('no')
  }
}
