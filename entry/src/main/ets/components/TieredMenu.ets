import { accessibility } from '@kit.AccessibilityKit';
import { curves } from '@kit.ArkUI';
import { AppearanceState, appAppearance } from './AppearanceState';
import { HEADER_MENU_RADIUS, HEADER_MENU_WIDTH } from './HeaderMenu';
import { menuIcon } from './MenuIcon';
import { SymbolIcon } from './SymbolIcon';
import { WindowInsets, windowInsets } from './WindowInsets';

// 尺寸与画布「菜单与按压」一致：内边距 6、项高 48、分隔 12；侧边二级宽 220、与父菜单间隔 8。
const PAD = 6;
const ITEM = 48;
const SEP = 12;
const SIDE_WIDTH = 220;
const SIDE_GAP = 8;
const ICON = 20;
const PICK_BACK_MS = 160;
const SWITCH_MS = 180;

export interface TieredOption {
  key: string;
  label: ResourceStr;
}

export interface TieredRow {
  key: string;
  label: ResourceStr;
  icon?: Resource;
  value?: ResourceStr;
  // 有值 = 勾选行（点了不关菜单）；undefined = 普通动作或二级入口
  checked?: boolean;
  danger?: boolean;
  disabled?: boolean;
  // 在这一行上方画组间分隔
  divider?: boolean;
  options?: TieredOption[];
  // 有值 = 单选二级（选完回一级、菜单不关）；undefined = 动作二级（选完关菜单）
  selected?: string;
}

function panelTransition(motion: boolean, offset: number): TransitionEffect {
  if (!motion) { return TransitionEffect.IDENTITY; }
  const enter = TransitionEffect.OPACITY.combine(TransitionEffect.translate({ x: offset }))
    .animation({ duration: SWITCH_MS, curve: Curve.EaseOut });
  const exit = TransitionEffect.OPACITY.combine(TransitionEffect.translate({ x: offset }))
    .animation({ duration: 120, curve: Curve.EaseIn });
  return TransitionEffect.asymmetric(enter, exit);
}

@ComponentV2
struct TieredMenuLine {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require label: ResourceStr;
  @Param icon: Resource | undefined = undefined;
  @Param back: boolean = false;
  @Param value: ResourceStr | undefined = undefined;
  @Param checked: boolean = false;
  @Param picked: boolean = false;
  @Param hasOptions: boolean = false;
  @Param opensLeft: boolean = false;
  @Param danger: boolean = false;
  @Param disabled: boolean = false;
  @Param hot: boolean = false;
  @Param motionEnabled: boolean = true;
  @Event onTap: () => void = (): void => {};
  @Local private pressed: boolean = false;

  @Builder
  Glyph() {
    if (this.back) {
      SymbolGlyph($r('sys.symbol.chevron_left')).fontSize(18).fontColor([this.appStyle.palette.brand])
    } else if (this.icon !== undefined) {
      if (menuIcon(this.icon, this.danger) !== '') {
        Image(menuIcon(this.icon, this.danger)).width(ICON).height(ICON).draggable(false)
      } else {
        SymbolIcon({ symbol: this.icon, iconSize: ICON,
          iconColor: this.danger ? $r('app.color.status_error') : $r('sys.color.font_secondary') })
      }
    }
  }

  build() {
    Row({ space: 12 }) {
      this.Glyph()
      Text(this.label)
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(15)
        .lineHeight(20)
        .fontWeight(this.back || this.picked || this.hot ? FontWeight.Medium : FontWeight.Normal)
        .fontColor(this.danger ? $r('app.color.status_error') :
          (this.picked ? this.appStyle.palette.brand : $r('sys.color.font_primary')))
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
      if (this.value !== undefined) {
        Text(this.value)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(13)
          .lineHeight(18)
          .fontColor($r('sys.color.font_secondary'))
          .constraintSize({ maxWidth: '40%' })
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      if (this.checked) {
        SymbolGlyph($r('sys.symbol.checkmark_circle_fill'))
          .fontSize(20)
          .fontColor([this.appStyle.palette.brand])
          .transition(this.motionEnabled ? TransitionEffect.OPACITY.combine(TransitionEffect.scale({ x: 0.4, y: 0.4 }))
            .animation({ curve: curves.springMotion(0.3, 0.6) }) : TransitionEffect.IDENTITY)
      }
      if (this.hasOptions) {
        SymbolGlyph(this.opensLeft ? $r('sys.symbol.chevron_left') : $r('sys.symbol.chevron_right'))
          .fontSize(16)
          .fontColor([this.hot ? this.appStyle.palette.brand : $r('sys.color.font_tertiary')])
          .margin({ left: -6 })
      }
    }
    .width('100%')
    .constraintSize({ minHeight: ITEM })
    .padding({ left: 12, right: 12 })
    .borderRadius(14)
    .backgroundColor(this.pressed ? $r('sys.color.interactive_pressed') :
      (this.hot || this.picked ? this.appStyle.palette.brandSoft : Color.Transparent))
    .opacity(this.disabled ? 0.38 : 1)
    .accessibilityGroup(true)
    .accessibilitySelected(this.checked)
    .onTouch((event: TouchEvent): void => {
      if (this.disabled) {
        return;
      }
      if (event.type === TouchType.Down) {
        this.pressed = true;
      } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
        // 按下立即变深，松手 0.22s 淡出。
        this.getUIContext().animateTo({ duration: this.motionEnabled ? 220 : 0, curve: Curve.EaseOut }, (): void => {
          this.pressed = false;
        });
      }
    })
    .onClick((): void => {
      if (!this.disabled) {
        this.onTap();
      }
    })
  }
}

/** 一级与二级共用原生菜单的定位、遮罩和关闭行为，宿主使用透明背板。 */
@ComponentV2
export struct TieredMenu {
  @Local private insets: WindowInsets = windowInsets();
  @Param @Require rows: TieredRow[];
  @Param menuWidth: number = HEADER_MENU_WIDTH;
  // 菜单右缘贴锚点（标题栏 ⋯）为 true，二级向左长；左缘贴锚点（长按卡片）为 false，二级向右长
  @Param anchorEnd: boolean = true;
  @Param motionEnabled: boolean | undefined = undefined;
  @Event onRow: (key: string) => void = (_key: string): void => {};
  @Event onOption: (row: string, option: string) => void = (_row: string, _option: string): void => {};
  @Event onClose: () => void = (): void => {};
  @Local private subKey: string = '';
  @Local private systemReduceMotion: boolean = false;
  private timer: number = -1;
  private readonly reduceMotionChanged = (enabled: boolean): void => { this.systemReduceMotion = enabled; };

  aboutToAppear(): void {
    try {
      this.systemReduceMotion = accessibility.isAnimationReduceEnabledSync();
      accessibility.onAnimationReduceStateChange(this.reduceMotionChanged);
    } catch (_e) {
      this.systemReduceMotion = false;
    }
  }

  aboutToDisappear(): void {
    this.clearTimer();
    try {
      accessibility.offAnimationReduceStateChange(this.reduceMotionChanged);
    } catch (_e) {
    }
  }

  private motion(): boolean {
    return this.motionEnabled !== undefined ? this.motionEnabled : !this.systemReduceMotion;
  }

  private clearTimer(): void {
    if (this.timer >= 0) {
      clearTimeout(this.timer);
      this.timer = -1;
    }
  }

  private findRow(key: string): TieredRow | undefined {
    return this.rows.find((row: TieredRow): boolean => row.key === key);
  }

  private rowKeys(): string[] {
    return this.rows.map((row: TieredRow): string => row.key);
  }

  private rowAt(key: string): TieredRow {
    return this.findRow(key) ?? { key: key, label: '' };
  }

  // 二级面板每次都按 subKey 现查，页面改了选中值后勾和父行的值跟着刷新。
  private current(): TieredRow {
    return this.findRow(this.subKey) ?? { key: '', label: '' };
  }

  @Computed
  get sideBySide(): boolean {
    return this.insets.wide && this.rows.some((row: TieredRow): boolean => row.options !== undefined);
  }

  @Computed
  get showingOptions(): boolean {
    return this.subKey !== '' && this.findRow(this.subKey)?.options !== undefined;
  }

  // 改变原生菜单的测量范围会让长按预览重新定位。只让内部面板改变高度。
  @Computed
  get reservedHeight(): number {
    let primary = PAD * 2;
    let secondary = 0;
    for (const row of this.rows) {
      primary += ITEM + (row.divider ? SEP : 0);
      if (row.options !== undefined) {
        const heading = this.sideBySide ? 0 : ITEM + SEP;
        secondary = Math.max(secondary, PAD * 2 + heading + row.options.length * ITEM);
      }
    }
    return Math.max(primary, secondary);
  }

  private showSub(key: string): void {
    this.clearTimer();
    if (!this.motion()) {
      this.subKey = key;
      return;
    }
    this.getUIContext().animateTo({ duration: SWITCH_MS, curve: Curve.EaseOut }, (): void => {
      this.subKey = key;
    });
  }

  private tapRow(row: TieredRow): void {
    if (row.disabled) { return; }
    if (row.options !== undefined) {
      this.showSub(this.subKey === row.key ? '' : row.key);
      return;
    }
    if (this.subKey !== '') { this.showSub(''); }
    if (row.checked === undefined) { this.onClose(); }
    this.onRow(row.key);
  }

  private tapOption(row: TieredRow, option: TieredOption): void {
    if (row.disabled || row.key !== this.subKey) { return; }
    this.clearTimer();
    if (row.selected === undefined) {
      this.onClose();
      this.onOption(row.key, option.key);
      return;
    }
    this.onOption(row.key, option.key);
    if (!this.motion()) {
      this.showSub('');
      return;
    }
    this.timer = setTimeout((): void => {
      this.timer = -1;
      if (this.subKey === row.key) { this.showSub(''); }
    }, PICK_BACK_MS);
  }

  @Builder
  Separator() {
    Column() {
      Divider().strokeWidth(0.5).color($r('sys.color.comp_divider'))
    }
    .width('100%')
    .height(SEP)
    .padding({ left: 12, right: 12 })
    .justifyContent(FlexAlign.Center)
  }

  @Builder
  PrimaryRows() {
    Column() {
      // 只按 key 遍历、行内容现查：ForEach 不会重建 key 没变的项，直接用项对象的话选中值、禁用态都不刷新。
      ForEach(this.rowKeys(), (key: string): void => {
        if (this.rowAt(key).divider === true) {
          this.Separator()
        }
        TieredMenuLine({
          label: this.rowAt(key).label,
          icon: this.rowAt(key).icon,
          value: this.rowAt(key).value,
          checked: this.rowAt(key).checked === true,
          hasOptions: this.rowAt(key).options !== undefined,
          opensLeft: this.sideBySide && this.anchorEnd,
          danger: this.rowAt(key).danger === true,
          disabled: this.rowAt(key).disabled === true,
          hot: this.subKey === key,
          motionEnabled: this.motion(),
          onTap: (): void => this.tapRow(this.rowAt(key))
        })
      }, (key: string): string => key)
    }
    .width('100%')
    .transition(panelTransition(this.motion() && !this.sideBySide, -20))
  }

  @Builder
  Options() {
    Column() {
      if (!this.sideBySide) {
        TieredMenuLine({ label: this.current().label, back: true, motionEnabled: this.motion(),
          onTap: (): void => this.showSub('') })
        this.Separator()
      }
      ForEach(this.current().options ?? [], (option: TieredOption): void => {
        TieredMenuLine({
          label: option.label,
          checked: this.current().selected === option.key,
          picked: this.current().selected === option.key,
          disabled: this.current().disabled === true,
          motionEnabled: this.motion(),
          onTap: (): void => this.tapOption(this.current(), option)
        })
      }, (option: TieredOption): string => `${this.subKey}:${option.key}`)
    }
    .width('100%')
    .transition(panelTransition(this.motion(), this.sideBySide ? 0 : 28))
  }

  @Builder
  Panel(side: boolean) {
    Stack({ alignContent: Alignment.TopStart }) {
      if (side || (!this.sideBySide && this.showingOptions)) {
        this.Options()
      } else {
        this.PrimaryRows()
      }
    }
    .width(side ? SIDE_WIDTH : this.menuWidth)
    .padding(PAD)
    .clip(true)
    .backgroundColor($r('sys.color.comp_background_list_card'))
    .borderRadius(HEADER_MENU_RADIUS)
    .shadow(ShadowStyle.OUTER_DEFAULT_MD)
    .onClick((): void => {})
  }

  build() {
    Stack({ alignContent: this.anchorEnd ? Alignment.TopEnd : Alignment.TopStart }) {
      // MenuPattern 沿首个子节点寻找 Menu，缺少它时点击任意选项都会关闭整个原生菜单。
      Menu() {
      }
      .width(0)
      .height(0)
      .visibility(Visibility.None)
      this.Panel(false)
      if (this.sideBySide && this.showingOptions) {
        Column() {
          this.Panel(true)
        }
        .position(this.anchorEnd ? { top: 0, left: 0 } : { top: 0, right: 0 })
        .transition(panelTransition(this.motion(), this.anchorEnd ? 16 : -16))
      }
    }
    .width(this.sideBySide ? this.menuWidth + SIDE_GAP + SIDE_WIDTH : this.menuWidth)
    .constraintSize({ minHeight: this.reservedHeight })
    .onClick((): void => {
      if (this.showingOptions) {
        this.showSub('');
      } else {
        this.onClose();
      }
    })
  }
}
