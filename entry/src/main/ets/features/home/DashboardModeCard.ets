import { curves } from '@kit.ArkUI';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { INTERACTIVE_FRAME_RATE } from '../../components/Motion';
import { connection, Connection } from '../../client/Connection';
import { OutboundMode } from '../../client/Controller';
import { DASHBOARD_MODE_CARD } from '../../components/Theme';
import { SymbolIcon } from '../../components/SymbolIcon';

interface ModeSegmentOption {
  mode: OutboundMode;
  symbol: Resource;
  label: Resource;
}

const MODE_OPTIONS: ModeSegmentOption[] = [
  { mode: 'rule', symbol: $r('sys.symbol.list_bullet'), label: $r('app.string.mode_rule') },
  { mode: 'global', symbol: $r('sys.symbol.worldclock'), label: $r('app.string.mode_global') },
  { mode: 'direct', symbol: $r('sys.symbol.arrow_right'), label: $r('app.string.mode_direct') }
];
// 卡片圆角 28 减内边距 5，里面的轨道和选中项都按 23 画，选中项的圆角才和卡片对得上。
const INNER_RADIUS = 23;
const SEGMENT_HEIGHT = 46;

/**
 * 出站模式卡：规则 / 全局 / 直连。
 * 使用 onSizeChange 计算滑块宽度，避免原生 CapsuleSegmentButtonV2 在滚动每一帧触发 onAreaChange 重排。
 */
@ComponentV2
export struct DashboardModeCard {
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private conn: Connection = connection;
  @Local private trackWidth: number = 0;
  @Param visible: boolean = false;
  @Param interactive: boolean = true;
  @Param motionEnabled: boolean = false;

  private selectedIndex(): number {
    const mode = this.conn.mode as OutboundMode;
    for (let i = 0; i < MODE_OPTIONS.length; i++) {
      if (MODE_OPTIONS[i].mode === mode) {
        return i;
      }
    }
    return 0;
  }

  private thumbWidth(): number {
    return this.trackWidth > 0 ? this.trackWidth / MODE_OPTIONS.length : 0;
  }

  private async choose(index: number): Promise<void> {
    const option = MODE_OPTIONS[index];
    if (!this.visible || !this.interactive || option === undefined || option.mode === this.conn.mode ||
      this.conn.modePending || this.conn.busy) {
      return;
    }
    try {
      await this.conn.changeMode(option.mode);
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.dash_mode_failed') });
    }
  }

  build() {
    Column() {
      Stack({ alignContent: Alignment.Start }) {
        if (this.thumbWidth() > 0) {
          Row()
            .width(this.thumbWidth())
            .height(SEGMENT_HEIGHT)
            .borderRadius(INNER_RADIUS)
            .backgroundColor(this.appStyle.palette.brandSoft)
            .translate({ x: this.thumbWidth() * this.selectedIndex() })
            .animation(this.motionEnabled ?
              { curve: curves.springMotion(0.32, 0.86), expectedFrameRateRange: INTERACTIVE_FRAME_RATE } :
              { duration: 0 })
        }
        Row() {
          ForEach(MODE_OPTIONS, (option: ModeSegmentOption, index: number) => {
            Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
              Row({ space: 6 }) {
                SymbolIcon({
                  symbol: option.symbol,
                  iconSize: 16,
                  iconColor: this.selectedIndex() === index ?
                    this.appStyle.palette.brand : $r('sys.color.font_secondary')
                })
                Text(option.label)
                  .fontFamily(this.appStyle.fontFamily)
                  .fontSize(14.5)
                  .maxFontScale(1)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.selectedIndex() === index ?
                    this.appStyle.palette.brand : $r('sys.color.font_secondary'))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .alignItems(VerticalAlign.Center)
            }
            .layoutWeight(1)
            .height(SEGMENT_HEIGHT)
            .padding({ left: 6, right: 6 })
            .borderRadius(INNER_RADIUS)
            .backgroundColor(Color.Transparent)
            .accessibilityText(option.label)
            .accessibilitySelected(this.selectedIndex() === index)
            .onClick((): void => { this.choose(index); })
          }, (option: ModeSegmentOption): string => option.mode)
        }
        .width('100%')
        .height(SEGMENT_HEIGHT)
      }
      .width('100%')
      .height(SEGMENT_HEIGHT)
      .enabled(!this.conn.modePending && !this.conn.busy)
      .hitTestBehavior(this.interactive ? HitTestMode.Default : HitTestMode.None)
      .accessibilityDescription(this.conn.modeError)
      .onSizeChange((_oldSize: SizeOptions, newSize: SizeOptions): void => {
        const width = Number(newSize.width ?? 0);
        if (Number.isFinite(width) && width > 0 && Math.abs(width - this.trackWidth) > 0.5) {
          this.trackWidth = width;
        }
      })
    }
    .attributeModifier(DASHBOARD_MODE_CARD)
    .backgroundColor(this.appStyle.palette.cardBackground)
  }
}
