import { accessibility } from '@kit.AccessibilityKit';
import { curves } from '@kit.ArkUI';
import { AppearanceState, appAppearance } from './AppearanceState';
import { headerMenuOptions } from './HeaderMenu';
import { MascotPhase, MascotView } from './MascotView';
import { ENTER_OFFSET, enterMotion, pressEffect } from './SheetParts';
import { SymbolIcon } from './SymbolIcon';

/** 整页加载的四个阶段（由 PageLoad 给出）：前 200ms 等待不画、张望、读了 3 秒犯困、读到内容。 */
export type LoadKind = 'loadWait' | 'loading' | 'loadSlow' | 'loadReady';
export type EmptyKind = 'empty' | 'noMatch' | 'failed' | LoadKind;

export function isLoadKind(kind: EmptyKind): boolean {
  return kind === 'loadWait' || kind === 'loading' || kind === 'loadSlow' || kind === 'loadReady';
}

// 图标块弹出：阻尼略低于区块入场，到位时带一点惯性，但不来回晃。
const BADGE_SPRING: ICurve = curves.springMotion(0.62, 0.8);
const ACTION_HEIGHT = 44;
// 吉祥物舞台按设计稿 280×234；高度不够时按可用高度等比缩小。
const STAGE_W = 280;
const STAGE_H = 234;
const STAGE_MIN_W = 160;
const STAGE_SIDE = 32;
const STAGE_BOTTOM = 64;
const COPY_GAP = 16;
// 文字区留足标题、说明和一行按钮的高度，加载和空状态之间切换时吉祥物不跟着跳。
const COPY_MIN_HEIGHT = 136;
// 文字依次浮现：比吉祥物晚 160ms，每行再错开 40ms。
const REVEAL_CURVE: ICurve = curves.cubicBezierCurve(0.2, 0.9, 0.25, 1);
const REVEAL_DELAY_MS = 160;
const REVEAL_STEP_MS = 40;

@Builder
function noContent() {}

/**
 * 列表页的占位。整页加载、空列表和搜索无结果是同一只浣熊（MascotView）：加载时张望，读完为空就原地扒住文件夹、
 * 文字和按钮随后浮现；读到内容时笑一下缩下去，由页面换成列表；搜索无结果时举着放大镜扫过两只眼睛。
 * 读取失败沿用图标块版式。操作按钮由页面提供，版式、尺寸和动效都在这里。
 */
@ComponentV2
export struct IllustratedEmpty {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param kind: EmptyKind = 'empty';
  @Param motion: boolean = true;
  @Param @Require heading: ResourceStr;
  @Param hint: ResourceStr = '';
  // 搜索无结果时通常不放操作；EmptyState 有「清除筛选」这类入口时设为 true。
  @Param actionsForNoMatch: boolean = false;
  // 操作按钮，用 EmptyAction；搜索无结果时不显示这一行。
  @BuilderParam actions: () => void = noContent;
  @Local private entered: boolean = false;
  @Local private areaWidth: number = 0;
  @Local private areaHeight: number = 0;
  @Local private systemReduce: boolean = false;
  private readonly reduceChanged = (enabled: boolean): void => {
    this.systemReduce = enabled;
  };

  aboutToAppear(): void {
    this.systemReduce = accessibility.isAnimationReduceEnabledSync();
    accessibility.onAnimationReduceStateChange(this.reduceChanged);
    this.entered = !this.animated();
  }

  aboutToDisappear(): void {
    accessibility.offAnimationReduceStateChange(this.reduceChanged);
  }

  /** 页面传入的 motion（前台、页面自己的开关）再叠加系统「减弱动态」。 */
  private animated(): boolean {
    return this.motion && !this.systemReduce;
  }

  private mascotShown(): boolean {
    return this.kind !== 'failed';
  }

  private mascotPhase(): MascotPhase {
    switch (this.kind) {
      case 'loadSlow': return 'slow';
      case 'loadReady': return 'ready';
      case 'empty': return 'empty';
      case 'noMatch': return 'noMatch';
      default: return 'loading';
    }
  }

  /** 舞台宽度：默认 280；高度不够放下舞台和文字区时等比缩小。 */
  private stageWidth(): number {
    if (this.areaWidth <= 0 || this.areaHeight <= 0) {
      return STAGE_W;
    }
    const byHeight = (this.areaHeight - STAGE_BOTTOM - COPY_GAP - COPY_MIN_HEIGHT) * STAGE_W / STAGE_H;
    const byWidth = this.areaWidth - STAGE_SIDE * 2;
    return Math.max(STAGE_MIN_W, Math.floor(Math.min(STAGE_W, byHeight, byWidth)));
  }

  /** 文字和按钮只在不是加载阶段时出现，加载结束为空时依次浮现。 */
  private revealed(): boolean {
    return this.entered && !isLoadKind(this.kind);
  }

  private reveal(order: number): TransitionEffect {
    if (!this.animated()) {
      return TransitionEffect.IDENTITY;
    }
    return TransitionEffect.asymmetric(
      TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: 8 }))
        .animation({ duration: 450, curve: REVEAL_CURVE, delay: REVEAL_DELAY_MS + order * REVEAL_STEP_MS }),
      TransitionEffect.OPACITY.animation({ duration: 120, curve: Curve.Sharp })
    );
  }

  private badgeMotion(): AnimateParam {
    return this.animated() ? { curve: BADGE_SPRING } : { duration: 0 };
  }

  @Builder
  Heading() {
    Text(this.heading)
      .fontFamily(this.appStyle.fontFamily)
      .fontSize(20)
      .lineHeight(26)
      .fontWeight(600)
      .fontColor($r('sys.color.font_primary'))
      .textAlign(TextAlign.Center)
  }

  @Builder
  Hint() {
    Text(this.hint)
      .fontFamily(this.appStyle.fontFamily)
      .fontSize(14)
      .lineHeight(21)
      .fontColor($r('sys.color.font_secondary'))
      .textAlign(TextAlign.Center)
      .constraintSize({ maxWidth: 300 })
  }

  @Builder
  MascotLayout() {
    Stack() {
      MascotView({ phase: this.mascotPhase(), artWidth: this.stageWidth(), motion: this.animated() })
    }
    .width(this.stageWidth())
    .height(this.stageWidth() * STAGE_H / STAGE_W)
    // 前 200ms 什么都不画；之后淡入，读得快的页面不会闪一下吉祥物。
    .opacity(this.entered && this.kind !== 'loadWait' ? 1 : 0)
    .animation(this.animated() ? { duration: 200 } : { duration: 0 })
    .accessibilityLevel(isLoadKind(this.kind) ? 'yes' : 'no')
    .accessibilityText(this.kind === 'loadSlow' ? $r('app.string.page_loading_slow') : $r('app.string.page_loading'))

    Stack({ alignContent: Alignment.Top }) {
      Text($r('app.string.page_loading_slow'))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(13)
        .lineHeight(18)
        .fontColor($r('sys.color.font_tertiary'))
        .textAlign(TextAlign.Center)
        .margin({ top: 2 })
        .opacity(this.kind === 'loadSlow' ? 1 : 0)
        .animation(this.animated() ? { duration: 300 } : { duration: 0 })
        .accessibilityLevel('no')
      Column() {
        if (this.revealed()) {
          Column() {
            this.Heading()
          }
          .transition(this.reveal(0))
          if (this.hint !== '') {
            Column() {
              this.Hint()
            }
            .margin({ top: 6 })
            .transition(this.reveal(1))
          }
          if (this.kind !== 'noMatch' || this.actionsForNoMatch) {
            Row({ space: 12 }) {
              this.actions()
            }
            .margin({ top: 24 })
            .transition(this.reveal(2))
          }
        }
      }
      .width('100%')
    }
    .width('100%')
    .constraintSize({ minHeight: COPY_MIN_HEIGHT })
    .margin({ top: COPY_GAP })
  }

  /** 读取失败：警告图标块，只放「重试」。 */
  @Builder
  FailedLayout() {
    Stack() {
      SymbolIcon({ symbol: $r('sys.symbol.exclamationmark_triangle'), iconSize: 30, iconColor: $r('app.color.status_error') })
    }
    .width(72)
    .height(72)
    .borderRadius(24)
    .backgroundColor($r('app.color.error_soft'))
    .scale({ x: this.entered ? 1 : 0.86, y: this.entered ? 1 : 0.86 })
    .opacity(this.entered ? 1 : 0)
    .animation(this.badgeMotion())
    .accessibilityLevel('no')
    Column({ space: 8 }) {
      this.Heading()
      if (this.hint !== '') {
        this.Hint()
      }
    }
    .margin({ top: 24 })
    .opacity(this.entered ? 1 : 0)
    .translate({ y: this.entered ? 0 : ENTER_OFFSET })
    .animation(enterMotion(this.animated(), 3))
    Row({ space: 12 }) {
      this.actions()
    }
    .margin({ top: 28 })
    .opacity(this.entered ? 1 : 0)
    .translate({ y: this.entered ? 0 : ENTER_OFFSET })
    .animation(enterMotion(this.animated(), 4))
  }

  build() {
    Column() {
      if (this.mascotShown()) {
        this.MascotLayout()
      } else {
        this.FailedLayout()
      }
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .padding({ left: STAGE_SIDE, right: STAGE_SIDE, bottom: this.mascotShown() ? STAGE_BOTTOM : 0 })
    .onSizeChange((_previous: SizeOptions, next: SizeOptions): void => {
      const width = Number(next.width ?? 0);
      const height = Number(next.height ?? 0);
      if (width > 0 && height > 0 && (Math.abs(width - this.areaWidth) > 0.5 || Math.abs(height - this.areaHeight) > 0.5)) {
        this.areaWidth = width;
        this.areaHeight = height;
      }
    })
    .onAppear((): void => { this.entered = true; })
  }
}

/**
 * 占位页的胶囊按钮：主操作品牌底，次操作浅品牌底配品牌色字。
 * hasMenu 为真时点按弹出 menu 里的菜单（锚定在按钮上），不再触发 onPress。
 */
@ComponentV2
export struct EmptyAction {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require icon: Resource;
  @Param @Require label: ResourceStr;
  @Param primary: boolean = false;
  @Param motion: boolean = true;
  @Param available: boolean = true;
  @Param hasMenu: boolean = false;
  @BuilderParam menu: () => void = noContent;
  @Event onPress: () => void = (): void => {};
  @Local private menuShown: boolean = false;

  build() {
    Button({ type: ButtonType.Capsule, stateEffect: true }) {
      Stack() {
        Row({ space: 6 }) {
          SymbolIcon({ symbol: this.icon, iconSize: 18, iconColor: this.primary ? this.appStyle.palette.onBrand : this.appStyle.palette.brand })
          Text(this.label)
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(15)
            .fontWeight(600)
            .fontColor(this.primary ? this.appStyle.palette.onBrand : this.appStyle.palette.brand)
            .maxLines(1)
        }
        .padding({ left: 18, right: 20 })
      }
      .height('100%')
      .backgroundColor(this.menuShown ? $r('sys.color.interactive_pressed') : Color.Transparent)
    }
    .height(ACTION_HEIGHT)
    .padding(0)
    .clip(true)
    .backgroundColor(this.primary ? this.appStyle.palette.brand : this.appStyle.palette.brandSoft)
    .clickEffect(pressEffect(this.motion))
    .enabled(this.available)
    .bindMenu(this.menuShown, this.menu, headerMenuOptions(this.motion, {
      centerX: '50%',
      onOpenChange: (open: boolean): void => { this.menuShown = open; },
      onDisappear: (): void => { this.menuShown = false; }
    }))
    .onClick((): void => {
      if (this.hasMenu) {
        this.menuShown = true;
      } else {
        this.onPress();
      }
    })
  }
}
