import {
  AppLauncherIconSpec, appIconBgSpec, appIconShadowArgb, appLauncherIconSpec
} from './AppLauncherIcon';

/**
 * 应用图标双层合成预览：原配背景保留毛毡/剪纸/珐琅专属纹理图，自选色板背景使用纯色底加透明前景。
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
        Image(this.spec().preview)
          .width(this.iconSide)
          .height(this.iconSide)
          .draggable(false)
          .syncLoad(true)

        if (this.customBgHex() !== '') {
          Row()
            .width(this.iconSide)
            .height(this.iconSide)
            .backgroundColor(this.customBgHex())

          Image(this.spec().foreground)
            .width(this.iconSide)
            .height(this.iconSide)
            .draggable(false)
            .syncLoad(true)
        }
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
  }
}
