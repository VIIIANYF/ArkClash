import {
  AppLauncherIconSpec, appIconBgSpec, appIconShadowArgb, appLauncherIconSpec
} from './AppLauncherIcon';
import { SETTLE_SPRING } from './SheetParts';

/**
 * 应用图标双层合成预览：原配背景保留毛毡/剪纸/珐琅专属纹理图，自选色板背景使用纯色底加透明前景，
 * 切换色板颜色时底色以弹簧动画平滑过渡。
 */
@ComponentV2
export struct AppLauncherIconView {
  @Param styleId: string = 'default';
  @Param bgId: string = '';
  @Param iconSide: number = 56;
  @Param cornerRadius: number = 14.5;
  @Param motion: boolean = true;
  @Param elevated: boolean = true;
  @Param shadowRadius: number = 12;
  @Param shadowOffsetY: number = 4;
  @Param shadowColorOverride: string = '';

  private spec(): AppLauncherIconSpec {
    return appLauncherIconSpec(this.styleId);
  }

  private customBgHex(): string {
    return appIconBgSpec(this.bgId)?.hex ?? '';
  }

  private resolvedShadow(): string {
    if (this.shadowColorOverride !== '') {
      return this.shadowColorOverride;
    }
    return appIconShadowArgb(this.styleId, this.bgId);
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      Stack({ alignContent: Alignment.Center }) {
        Row()
          .width(this.iconSide)
          .height(this.iconSide)
          .backgroundColor(this.customBgHex() !== '' ? this.customBgHex() : Color.Transparent)
          .animation(this.motion ? { curve: SETTLE_SPRING } : { duration: 0 })

        Image(this.spec().preview)
          .width(this.iconSide)
          .height(this.iconSide)
          .draggable(false)
          .syncLoad(true)
          .opacity(this.customBgHex() === '' ? 1 : 0)
          .animation(this.motion ? { duration: 180, curve: Curve.EaseOut } : { duration: 0 })

        Image(this.spec().foreground)
          .width(this.iconSide)
          .height(this.iconSide)
          .draggable(false)
          .syncLoad(true)
          .opacity(this.customBgHex() === '' ? 0 : 1)
          .animation(this.motion ? { duration: 180, curve: Curve.EaseOut } : { duration: 0 })
      }
      .width(this.iconSide)
      .height(this.iconSide)
      .borderRadius(this.cornerRadius)
      .clip(true)
    }
    .width(this.iconSide)
    .height(this.iconSide)
    .borderRadius(this.cornerRadius)
    .shadow(this.elevated ? {
      radius: this.shadowRadius,
      color: this.resolvedShadow(),
      offsetY: this.shadowOffsetY
    } : { radius: 0, color: Color.Transparent })
    .animation(this.motion ? { curve: SETTLE_SPRING } : { duration: 0 })
  }
}
