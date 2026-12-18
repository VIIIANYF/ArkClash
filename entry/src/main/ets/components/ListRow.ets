import { AppearanceState, appAppearance } from './AppearanceState';
import { AppIcon } from './AppIcon';
import { DelayedBusy } from './DelayedBusy';
import { PressRipple, PressRippleState, rippleAllowed } from './PressRipple';
import { SymbolIcon } from './SymbolIcon';

/** 分组列表里的一行，单行 56vp、双行 64vp，点按时显示按压背景。 */
@ComponentV2
export struct ListRow {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param icon: Resource | undefined = undefined;
  // 设计稿图标集里的键；设了就优先用它。
  @Param iconName: string = '';
  @Param iconColor: ResourceColor = $r('sys.color.icon_secondary');
  @Param title: ResourceStr = '';
  @Param titleColor: ResourceColor = $r('sys.color.font_primary');
  @Param subtitle: ResourceStr = '';
  @Param value: ResourceStr = '';
  @Param valueDot: ResourceColor | undefined = undefined;
  @Param trailingIcon: Resource | undefined = undefined;
  @Param chevron: boolean = true;
  @Param busy: boolean = false;
  // 行展开/收回转场影子专用：其余调用方保持默认，确保与真实行共用同一份排版。
  @Param accessoryOpacity: number = 1;
  @Param titleOpacity: number = 1;
  @Param titleScale: number = 1;
  @Param titleShiftX: number = 0;
  @Event onTap: () => void = () => {};
  private press: PressRippleState = new PressRippleState();
  private indicator: DelayedBusy = new DelayedBusy();

  aboutToAppear(): void {
    this.indicator.sync(this.busy);
  }

  aboutToDisappear(): void {
    this.indicator.reset();
    this.press.reset();
  }

  @Monitor('busy')
  onBusyChange(): void {
    this.indicator.sync(this.busy);
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      PressRipple({ feedback: this.press })
    Row({ space: 14 }) {
      if (this.iconName !== '') {
        AppIcon({ name: this.iconName, iconSize: 24, iconColor: this.iconColor })
          .opacity(this.accessoryOpacity)
      } else if (this.icon !== undefined) {
        SymbolIcon({ symbol: this.icon, iconSize: 24, iconColor: this.iconColor })
          .opacity(this.accessoryOpacity)
      }
      Column({ space: 2 }) {
        Text(this.title)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(16)
          .lineHeight(22)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.titleColor)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .translate({ x: this.titleShiftX })
          .scale({ x: this.titleScale, y: this.titleScale, centerX: 0, centerY: '50%' })
          .opacity(this.titleOpacity)
        if (this.subtitle !== '') {
          Text(this.subtitle)
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(13)
            .lineHeight(18)
            .fontColor($r('sys.color.font_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .opacity(this.accessoryOpacity)
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      if (this.value !== '') {
        Row({ space: 6 }) {
          if (this.valueDot !== undefined) {
            Row()
              .width(8)
              .height(8)
              .borderRadius(4)
              .backgroundColor(this.valueDot)
          }
          Text(this.value)
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(14)
            .fontFeature('"tnum" on')
            .fontColor($r('sys.color.font_tertiary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(VerticalAlign.Center)
        .constraintSize({ maxWidth: '52%' })
        .opacity(this.accessoryOpacity)
      }
      if (this.indicator.visible) {
        LoadingProgress()
          .width(20)
          .height(20)
          .color(this.appStyle.palette.brand)
          .opacity(this.accessoryOpacity)
      } else {
        if (this.trailingIcon !== undefined) {
          SymbolIcon({ symbol: this.trailingIcon, iconSize: 22, iconColor: $r('sys.color.icon_secondary') })
            .opacity(this.accessoryOpacity)
        }
        if (this.chevron) {
          SymbolIcon({ symbol: $r('sys.symbol.chevron_right'), iconSize: 18, iconColor: $r('sys.color.font_tertiary') })
            .opacity(this.accessoryOpacity)
        }
      }
    }
    .width('100%')
    .constraintSize({ minHeight: this.subtitle !== '' ? 64 : 56 })
    .padding({ left: 16, right: 14, top: 8, bottom: 8 })
    .onSizeChange((_before: SizeOptions, after: SizeOptions): void => {
      this.press.resize(Number(after.width), Number(after.height));
    })
    }
    .width('100%')
    .clip(true)
    .onTouch((event: TouchEvent): void => { this.press.touch(event, this.getUIContext(), rippleAllowed()); })
    .onClick(() => this.onTap())
  }
}
