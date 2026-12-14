import { AppearanceState, appAppearance } from './AppearanceState';
import { AppGlyph } from './AppGlyph';
import { NODE_BADGE, NODE_BADGE_VIEW } from './LeafShape';

const LEAF_COORD: RegExp = new RegExp('\\d+(?:\\.\\d+)?', 'g');
const LEAF_PATH_CACHE: Map<number, string> = new Map();

// ArkUI 的 Shape.viewPort 在动态改宽高后不会重算路径缩放矩阵，按像素直接缩放 Path 指令并缓存。
function scaledLeafCommands(px: number): string {
  const key = Math.round(px * 100);
  const cached = LEAF_PATH_CACHE.get(key);
  if (cached !== undefined) {
    return cached;
  }
  const scale = px / NODE_BADGE_VIEW;
  const scaled = NODE_BADGE.replace(LEAF_COORD, (raw: string): string =>
    `${Math.round(parseFloat(raw) * scale * 100) / 100}`);
  if (LEAF_PATH_CACHE.size >= 16) {
    LEAF_PATH_CACHE.clear();
  }
  LEAF_PATH_CACHE.set(key, scaled);
  return scaled;
}

/** 四叶徽章：浅色四叶底上放两位地区码或一个图标，首页卡片和代理页共用。 */
@ComponentV2
export struct LeafBadge {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param code: string = '';
  @Param leafSize: number = 36;
  @Param codeSize: number = 11;
  @Param active: boolean = true;
  // 非空时用图标代替地区码。
  @Param glyph: string = '';
  // 纯图标样式：不画四叶底，内容用品牌色。
  @Param plain: boolean = false;
  // 占位样式：虚线轮廓里一个小地球，表示这里连上之后才有内容。
  @Param ghost: boolean = false;

  private density: number = 0;

  aboutToAppear(): void {
    this.density = this.getUIContext().vp2px(1);
  }

  private ink(): ResourceColor {
    return this.active || this.plain ? this.appStyle.palette.brand : $r('sys.color.font_secondary');
  }

  private badgeCommands(): string {
    const density = this.density > 0 ? this.density : this.getUIContext().vp2px(1);
    return scaledLeafCommands(this.leafSize * density);
  }

  build() {
    Stack() {
      if (this.ghost) {
        Path()
          .width(this.leafSize)
          .height(this.leafSize)
          .commands(this.badgeCommands())
          .fill(Color.Transparent)
          .stroke($r('sys.color.font_tertiary'))
          .strokeWidth(1.2 * this.leafSize / NODE_BADGE_VIEW)
          .strokeMiterLimit(4)
          .strokeDashArray([3, 3])
          .strokeOpacity(0.7)
        SymbolGlyph($r('sys.symbol.worldclock'))
          .fontSize(this.leafSize * 0.42)
          .fontColor([$r('sys.color.font_tertiary')])
          .opacity(0.8)
      } else if (!this.plain) {
        Path()
          .width(this.leafSize)
          .height(this.leafSize)
          .commands(this.badgeCommands())
          .fill(this.active ? this.appStyle.palette.brandSoft : this.appStyle.palette.track)
          .strokeWidth(0)
      }
      if (this.ghost) {
        // 占位只画轮廓和小地球。
      } else if (this.glyph !== '') {
        AppGlyph({ name: this.glyph, iconSize: this.leafSize / 2, iconColor: this.ink() })
      } else {
        Text(this.code)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(this.codeSize)
          .fontWeight(FontWeight.Bold)
          .letterSpacing(0.3)
          .fontColor(this.ink())
          .maxLines(1)
          .maxFontScale(1)
      }
    }
    .width(this.leafSize)
    .height(this.leafSize)
    .accessibilityLevel('no')
  }
}
