import { accessibility } from '@kit.AccessibilityKit';
import { LengthMetrics, SymbolGlyphModifier } from '@kit.ArkUI';
import { AppearanceState, appAppearance } from './AppearanceState';
import { AppGlyph } from './AppGlyph';
import { uiResourceText } from './ResourceText';
import { HEADER_ACTION, HEADER_ICON_SIZE } from './Theme';
import { windowInsets } from './WindowInsets';

export const HEADER_MENU_WIDTH = 236;
export const HEADER_SUB_MENU_WIDTH = HEADER_MENU_WIDTH + 20;
export const HEADER_MENU_RADIUS = 20;
export const HEADER_MENU_FONT: Font = { size: 15, weight: FontWeight.Normal };
export const HEADER_MENU_SUB_MODE: SubMenuExpandingMode = SubMenuExpandingMode.STACK_EXPAND;

// 宽屏分栏下 STACK_EXPAND 子菜单会被系统误算到面板左侧，宽窗改用侧边展开以紧贴父菜单。
export function headerMenuSubMode(): SubMenuExpandingMode {
  return windowInsets().wide ? SubMenuExpandingMode.SIDE_EXPAND : HEADER_MENU_SUB_MODE;
}
const HEADER_MENU_TARGET_SPACE = 8;

@Builder
function emptyHeaderMenu() {}

// 标题栏与行内「⋯」下拉共用定位与动效：锚定按钮右下角并保留系统原生弹出/收起弹簧过渡，
// 减弱动态时退回无动画。
export function headerMenuOptions(motionEnabled: boolean = true): MenuOptions {
  if (motionEnabled) {
    return {
      placement: Placement.BottomRight,
      targetSpace: LengthMetrics.vp(HEADER_MENU_TARGET_SPACE)
    };
  }
  return {
    placement: Placement.BottomRight,
    targetSpace: LengthMetrics.vp(HEADER_MENU_TARGET_SPACE),
    transition: TransitionEffect.IDENTITY
  };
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

// 全应用统一的标题栏 / 工具栏「⋯」更多菜单按钮；展开期间保持按钮可见，不隐去锚点。
@ComponentV2
export struct HeaderMoreButton {
  @Local private appStyle: AppearanceState = appAppearance;
  @BuilderParam menu: () => void = emptyHeaderMenu;
  @Param label: ResourceStr = $r('app.string.action_more');
  @Param available: boolean = true;
  @Param busy: boolean = false;
  @Param motionEnabled: boolean | undefined = undefined;
  @Param inspectorId: string = '';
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
    Button({ type: ButtonType.Circle }) {
      if (this.busy) {
        LoadingProgress().width(HEADER_ICON_SIZE).height(HEADER_ICON_SIZE)
      } else {
        AppGlyph({ name: 'more', iconSize: HEADER_ICON_SIZE })
      }
    }
    .attributeModifier(HEADER_ACTION)
    .systemMaterial(this.appStyle.headerMaterial())
    .accessibilityText(uiResourceText(this.getUIContext(), this.label))
    .id(this.inspectorId)
    .enabled(this.available)
    .bindMenu(this.menu, headerMenuOptions(this.effectiveMotion()))
  }
}
