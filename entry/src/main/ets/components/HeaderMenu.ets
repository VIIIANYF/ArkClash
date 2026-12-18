import { accessibility } from '@kit.AccessibilityKit';
import { curves, LengthMetrics, SymbolGlyphModifier, uiMaterial } from '@kit.ArkUI';
import { AppearanceState, appAppearance } from './AppearanceState';
import { AppGlyph } from './AppGlyph';
import { uiResourceText } from './ResourceText';
import { SymbolIcon } from './SymbolIcon';
import { HEADER_ACTION, HEADER_ICON_SIZE } from './Theme';

export const HEADER_MENU_WIDTH = 236;
export const VALUE_MENU_WIDTH = 188;
export const HEADER_SUB_MENU_WIDTH = HEADER_MENU_WIDTH + 20;
export const HEADER_MENU_RADIUS = 20;
export const HEADER_MENU_FONT: Font = { size: 15, weight: FontWeight.Normal };

const HEADER_MENU_TARGET_SPACE = 8;
const VALUE_MENU_TARGET_SPACE = 6;
// 退出严禁使用弹簧：系统文档明确指出弹簧拖尾会导致菜单消失后短暂无法响应下层事件。
const MENU_ENTER_OPACITY_MS = 80;
const MENU_EXIT_OPACITY_MS = 130;
const MENU_EXIT_SCALE_MS = 140;

export interface MenuAnchorOptions {
  placement?: Placement;
  targetSpace?: number;
  centerX?: string | number;
  centerY?: string | number;
  onOpenChange?: (open: boolean) => void;
  onDisappear?: () => void;
  // 内容自己画面板（TieredMenu）时为 true：系统背板透明、不模糊
  bare?: boolean;
}

/** 由宿主按钮持有、菜单内容也能关掉的 bindMenu 开关（自定义内容里的点击不会自动关菜单）。 */
@ObservedV2
export class MenuSwitch {
  @Trace shown: boolean = false;

  close(): void {
    this.shown = false;
  }
}

function resolveMotion(motionEnabled?: boolean): boolean {
  if (motionEnabled !== undefined) {
    return motionEnabled;
  }
  try {
    return !accessibility.isAnimationReduceEnabledSync();
  } catch (_error) {
    return true;
  }
}

/** 菜单统一非对称过渡：整块从 45% 长出、远边略晚到并轻微过冲；退出固定时长不回弹；减弱动态时无动画。 */
export function menuTransition(motionEnabled: boolean, centerX: string | number = '90%',
  centerY: string | number = '0%'): TransitionEffect {
  if (!motionEnabled) {
    return TransitionEffect.IDENTITY;
  }
  // 两个 scale 各挂一个渲染修饰器，按乘积合成。面板和文字是同一个节点，横纵比差多少文字就被拉多少：
  // 主缩放必须等比；纵向只额外从 0.95 起（拉伸不超过 5%），换来远边晚到和约 3% 的回弹。
  const enter = TransitionEffect.OPACITY.animation({ duration: MENU_ENTER_OPACITY_MS, curve: Curve.Linear })
    .combine(TransitionEffect.scale({ x: 0.45, y: 0.45, centerX: centerX, centerY: centerY })
      .animation({ curve: curves.springMotion(0.30, 0.75) }))
    .combine(TransitionEffect.scale({ x: 1, y: 0.95, centerX: centerX, centerY: centerY })
      .animation({ curve: curves.springMotion(0.42, 0.4) }));
  const exit = TransitionEffect.OPACITY.animation({ duration: MENU_EXIT_OPACITY_MS, curve: Curve.EaseIn })
    .combine(TransitionEffect.scale({ x: 0.62, y: 0.62, centerX: centerX, centerY: centerY })
      .animation({ duration: MENU_EXIT_SCALE_MS, curve: Curve.FastOutSlowIn }));
  return TransitionEffect.asymmetric(enter, exit);
}

/** 标题栏与行内下拉菜单共用定位与过渡；锚点在 aboutToDisappear 即刻松开，与收回动画同步。 */
export function headerMenuOptions(motionEnabled?: boolean, options?: MenuAnchorOptions): MenuOptions {
  const motion = resolveMotion(motionEnabled);
  const space = options?.targetSpace ?? HEADER_MENU_TARGET_SPACE;
  const placement = options?.placement ?? Placement.BottomRight;
  const centerX = options?.centerX ?? '90%';
  // 系统未回调菜单是否因空间不足自动翻转到上方，未指定时统一按顶边锚定。
  const centerY = options?.centerY ?? (placement === Placement.TopRight || placement === Placement.TopLeft ||
    placement === Placement.Top ? '100%' : '0%');
  const result: MenuOptions = {
    placement: placement,
    targetSpace: LengthMetrics.vp(space),
    transition: menuTransition(motion, centerX, centerY),
    onWillAppear: (): void => { options?.onOpenChange?.(true); },
    aboutToDisappear: (): void => { options?.onOpenChange?.(false); },
    onDisappear: (): void => {
      options?.onOpenChange?.(false);
      options?.onDisappear?.();
    }
  };
  if (options?.bare === true) {
    // API 26 菜单默认带系统沉浸材质，会在整块内容范围画白底和阴影，透明背板要连材质一起关掉。
    result.backgroundColor = Color.Transparent;
    result.backgroundBlurStyle = BlurStyle.NONE;
    result.systemMaterial = uiMaterial.Material.empty;
  }
  return result;
}

/** 值下拉菜单参数：锚定胶囊下方 6vp、右缘对齐。 */
export function valueMenuOptions(motionEnabled?: boolean, options?: MenuAnchorOptions): MenuOptions {
  return headerMenuOptions(motionEnabled, {
    placement: options?.placement ?? Placement.BottomRight,
    targetSpace: options?.targetSpace ?? VALUE_MENU_TARGET_SPACE,
    centerX: options?.centerX ?? '90%',
    centerY: options?.centerY,
    onOpenChange: options?.onOpenChange,
    onDisappear: options?.onDisappear
  });
}

/** 确认框过渡（须在菜单 onDisappear 后弹出）：从下方 20vp 与 0.92 弹簧升起，周期 0.5s、回弹 0.25。 */
export function confirmDialogTransition(motionEnabled?: boolean): TransitionEffect {
  if (!resolveMotion(motionEnabled)) {
    return TransitionEffect.IDENTITY;
  }
  const enter = TransitionEffect.OPACITY.animation({ duration: 200, curve: Curve.EaseOut })
    .combine(TransitionEffect.translate({ y: 20 })
      .combine(TransitionEffect.scale({ x: 0.92, y: 0.92 }))
      .animation({ curve: curves.springMotion(0.5, 0.75) }));
  const exit = TransitionEffect.OPACITY.animation({ duration: 140, curve: Curve.EaseIn })
    .combine(TransitionEffect.scale({ x: 0.96, y: 0.96 }).animation({ duration: 140, curve: Curve.FastOutSlowIn }));
  return TransitionEffect.asymmetric(enter, exit);
}

/**
 * 长按跟随菜单共用参数：保留 IMAGE 预览缩放与触觉反馈。
 * 不设自定义 transition：它作用在「预览图 + 菜单」整个外层上，按外层顶边缩放会让卡片缩小后从上方飞下来；
 * 系统默认动效让菜单从抬起的卡片边上长出。`bare` 为 true 时背板透明，面板由 TieredMenu 画。
 */
export function contextMenuOptions(motionEnabled?: boolean, extra?: ContextMenuOptions,
  previewRadius?: Length, bare: boolean = false): ContextMenuOptions {
  const motion = resolveMotion(motionEnabled);
  const merged: ContextMenuOptions = {
    preview: extra?.preview ?? MenuPreviewMode.IMAGE,
    previewBorderRadius: extra?.previewBorderRadius ?? previewRadius,
    previewAnimationOptions: extra?.previewAnimationOptions ?? (motion ? { scale: [0.965, 1.015] } : undefined),
    hapticFeedbackMode: extra?.hapticFeedbackMode ?? HapticFeedbackMode.ENABLED,
    backgroundColor: bare ? Color.Transparent : extra?.backgroundColor,
    backgroundBlurStyle: bare ? BlurStyle.NONE : extra?.backgroundBlurStyle,
    systemMaterial: bare ? uiMaterial.Material.empty : extra?.systemMaterial,
    placement: extra?.placement,
    offset: extra?.offset,
    borderRadius: extra?.borderRadius,
    onWillAppear: extra?.onWillAppear,
    onDidAppear: extra?.onDidAppear,
    onWillDisappear: extra?.onWillDisappear,
    onDidDisappear: extra?.onDidDisappear,
    aboutToAppear: extra?.aboutToAppear,
    aboutToDisappear: extra?.aboutToDisappear,
    onAppear: extra?.onAppear,
    onDisappear: extra?.onDisappear
  };
  return merged;
}

// 选中标记统一放在右侧，主题色实心圆勾，不混用系统左侧选中图标或纯文本勾号。
export function headerMenuCheckMark(on: boolean, brandColor: ResourceColor): SymbolGlyphModifier | undefined {
  if (!on) {
    return undefined;
  }
  return new SymbolGlyphModifier($r('sys.symbol.checkmark_circle_fill'))
    .fontSize(20)
    .fontColor([brandColor]);
}

@Builder
function emptyHeaderMenu() {}

// 全应用统一的标题栏 / 工具栏「⋯」更多菜单按钮；展开期间保持按钮可见与按下底色。
@ComponentV2
export struct HeaderMoreButton {
  @Local private appStyle: AppearanceState = appAppearance;
  @BuilderParam menu: () => void = emptyHeaderMenu;
  @Param label: ResourceStr = $r('app.string.action_more');
  @Param available: boolean = true;
  @Param busy: boolean = false;
  @Param motionEnabled: boolean | undefined = undefined;
  @Param inspectorId: string = '';
  @Event onMenuDisappear: () => void = (): void => {};
  // 自定义菜单内容（TieredMenu）要自己关菜单时由页面传入同一个开关；不传则按钮自用。
  @Param menuSwitch: MenuSwitch = new MenuSwitch();
  @Param bareMenu: boolean = false;
  @Local private menuOpen: boolean = false;
  @Local private systemReduceMotion: boolean = false;
  private readonly reduceMotionChanged = (enabled: boolean): void => { this.systemReduceMotion = enabled; };

  aboutToAppear(): void {
    this.systemReduceMotion = accessibility.isAnimationReduceEnabledSync();
    accessibility.onAnimationReduceStateChange(this.reduceMotionChanged);
  }

  aboutToDisappear(): void {
    accessibility.offAnimationReduceStateChange(this.reduceMotionChanged);
  }

  private effectiveMotion(): boolean {
    return this.motionEnabled !== undefined ? this.motionEnabled : !this.systemReduceMotion;
  }

  build() {
    // 菜单关闭时原生按钮会重置背景，材质留在外层，内层单独承载常态底色与按压反馈。
    Stack() {
      Button({ type: ButtonType.Circle }) {
        Stack() {
          if (this.busy) {
            LoadingProgress().width(HEADER_ICON_SIZE).height(HEADER_ICON_SIZE)
          } else {
            AppGlyph({ name: 'more', iconSize: HEADER_ICON_SIZE })
          }
        }
        .width('100%')
        .height('100%')
        .backgroundColor(this.menuOpen ? $r('sys.color.interactive_pressed') : Color.Transparent)
      }
      .attributeModifier(HEADER_ACTION)
      .backgroundColor($r('sys.color.comp_background_tertiary'))
      .accessibilityText(uiResourceText(this.getUIContext(), this.label))
      .id(this.inspectorId)
      .enabled(this.available)
      .onClick((): void => { this.menuSwitch.shown = true; })
      .bindMenu(this.menuSwitch.shown, this.menu, headerMenuOptions(this.effectiveMotion(), {
        bare: this.bareMenu,
        onOpenChange: (open: boolean): void => { this.menuOpen = open; },
        onDisappear: (): void => {
          this.menuSwitch.shown = false;
          this.onMenuDisappear();
        }
      }))
    }
    .borderRadius(20)
    .clip(true)
    .clickEffect(this.effectiveMotion() ? { level: ClickEffectLevel.LIGHT, scale: 0.92 } : undefined)
    .systemMaterial(this.appStyle.headerMaterial())
  }
}

/** 标题栏带下拉菜单的圆形操作按钮（如「+」），菜单展开期间保持按下底色。 */
@ComponentV2
export struct HeaderMenuActionButton {
  @Local private appStyle: AppearanceState = appAppearance;
  @BuilderParam menu: () => void = emptyHeaderMenu;
  @Param @Require icon: Resource;
  @Param iconSize: number = HEADER_ICON_SIZE;
  @Param label: ResourceStr = '';
  @Param available: boolean = true;
  @Param busy: boolean = false;
  @Param busySize: number = HEADER_ICON_SIZE;
  @Param motionEnabled: boolean | undefined = undefined;
  @Event onMenuDisappear: () => void = (): void => {};
  @Local private menuOpen: boolean = false;
  @Local private systemReduceMotion: boolean = false;
  private readonly reduceMotionChanged = (enabled: boolean): void => { this.systemReduceMotion = enabled; };

  aboutToAppear(): void {
    this.systemReduceMotion = accessibility.isAnimationReduceEnabledSync();
    accessibility.onAnimationReduceStateChange(this.reduceMotionChanged);
  }

  aboutToDisappear(): void {
    accessibility.offAnimationReduceStateChange(this.reduceMotionChanged);
  }

  private effectiveMotion(): boolean {
    return this.motionEnabled !== undefined ? this.motionEnabled : !this.systemReduceMotion;
  }

  build() {
    Stack() {
      Button({ type: ButtonType.Circle }) {
        Stack() {
          if (this.busy) {
            LoadingProgress().width(this.busySize).height(this.busySize).color(this.appStyle.palette.brand)
          } else {
            SymbolIcon({ symbol: this.icon, iconSize: this.iconSize, iconColor: $r('sys.color.font_primary') })
          }
        }
        .width('100%')
        .height('100%')
        .backgroundColor(this.menuOpen ? $r('sys.color.interactive_pressed') : Color.Transparent)
      }
      .attributeModifier(HEADER_ACTION)
      .backgroundColor($r('sys.color.comp_background_tertiary'))
      .accessibilityText(uiResourceText(this.getUIContext(), this.label))
      .enabled(this.available)
      .bindMenu(this.menu, headerMenuOptions(this.effectiveMotion(), {
        onOpenChange: (open: boolean): void => { this.menuOpen = open; },
        onDisappear: (): void => { this.onMenuDisappear(); }
      }))
    }
    .borderRadius(20)
    .clip(true)
    .clickEffect(this.effectiveMotion() ? { level: ClickEffectLevel.LIGHT, scale: 0.92 } : undefined)
    .systemMaterial(this.appStyle.headerMaterial())
  }
}

/** 列表行内「⋯」更多菜单按钮，菜单展开期间保持按下底色并复用统一过渡。 */
@ComponentV2
export struct InlineMoreButton {
  @BuilderParam menu: () => void = emptyHeaderMenu;
  @Param iconSize: number = 20;
  @Param label: ResourceStr = $r('app.string.action_more');
  @Param available: boolean = true;
  @Param motionEnabled: boolean | undefined = undefined;
  @Event onMenuDisappear: () => void = (): void => {};
  @Local private menuOpen: boolean = false;
  @Local private systemReduceMotion: boolean = false;
  private readonly reduceMotionChanged = (enabled: boolean): void => { this.systemReduceMotion = enabled; };

  aboutToAppear(): void {
    this.systemReduceMotion = accessibility.isAnimationReduceEnabledSync();
    accessibility.onAnimationReduceStateChange(this.reduceMotionChanged);
  }

  aboutToDisappear(): void {
    accessibility.offAnimationReduceStateChange(this.reduceMotionChanged);
  }

  private effectiveMotion(): boolean {
    return this.motionEnabled !== undefined ? this.motionEnabled : !this.systemReduceMotion;
  }

  build() {
    Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      SymbolIcon({ symbol: $r('sys.symbol.ellipsis_circle'), iconSize: this.iconSize,
        iconColor: $r('sys.color.font_secondary') })
    }
    .width(40)
    .height(40)
    .backgroundColor(this.menuOpen ? $r('sys.color.interactive_pressed') : Color.Transparent)
    .accessibilityText(uiResourceText(this.getUIContext(), this.label))
    .enabled(this.available)
    .bindMenu(this.menu, headerMenuOptions(this.effectiveMotion(), {
      onOpenChange: (open: boolean): void => { this.menuOpen = open; },
      onDisappear: (): void => { this.onMenuDisappear(); }
    }))
  }
}
