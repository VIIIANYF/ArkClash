import { accessibility } from '@kit.AccessibilityKit';
import { curves } from '@kit.ArkUI';
import { AppearanceState, appAppearance } from './AppearanceState';
import { HEADER_MENU_RADIUS, HEADER_MENU_WIDTH } from './HeaderMenu';
import { menuIcon } from './MenuIcon';
import { SymbolIcon } from './SymbolIcon';
import { WindowInsets, windowInsets } from './WindowInsets';

const PAD = 6;
const ITEM = 48;
const SEP = 12;
const SIDE_WIDTH = 220;
const SIDE_GAP = 8;
const OVERHANG = 10;
const ICON = 20;
const PICK_BACK_MS = 160;

export interface TieredOption {
  key: string;
  label: ResourceStr;
  icon?: Resource;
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

// 宿主含二级展开的预留空间，菜单默认的磨砂只画在两个实际面板上。
class MenuSurface implements AttributeModifier<ColumnAttribute> {
  applyNormalAttribute(panel: ColumnAttribute): void {
    panel.borderRadius(HEADER_MENU_RADIUS).shadow(ShadowStyle.OUTER_DEFAULT_MD);
    if (appAppearance.glass === 'none') {
      panel.backgroundColor($r('sys.color.comp_background_list_card'));
    } else {
      panel.backgroundBlurStyle(appAppearance.glass === 'ultra' ? BlurStyle.COMPONENT_THIN :
        BlurStyle.COMPONENT_ULTRA_THICK);
    }
  }
}

const MENU_SURFACE = new MenuSurface();
const OPEN_MS = 300;
const CLOSE_MS = 200;
const FADE_IN_MS = 100;
const FADE_OUT_DELAY_MS = 100;
const FADE_OUT_MS = 110;

function sideTransition(motion: boolean, anchorEnd: boolean): TransitionEffect {
  if (!motion) { return TransitionEffect.IDENTITY; }
  const centerX = anchorEnd ? '100%' : '0%';
  const centerY = PAD + ITEM / 2;
  const enter = TransitionEffect.OPACITY.animation({ duration: 140, curve: Curve.EaseOut })
    .combine(TransitionEffect.scale({ x: 0.68, y: 0.68, centerX, centerY })
      .animation({ duration: OPEN_MS, curve: curves.cubicBezierCurve(0.2, 0, 0.18, 1) }));
  const exit = TransitionEffect.OPACITY.combine(TransitionEffect.scale({ x: 0.92, y: 0.92, centerX, centerY }))
    .animation({ duration: 135, curve: Curve.EaseIn });
  return TransitionEffect.asymmetric(enter, exit);
}

@ComponentV2
struct TieredMenuLine {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require label: ResourceStr;
  @Param icon: Resource | undefined = undefined;
  @Param heading: boolean = false;
  @Param indent: boolean = false;
  @Param value: ResourceStr | undefined = undefined;
  @Param checked: boolean = false;
  @Param picked: boolean = false;
  @Param hasOptions: boolean = false;
  @Param arrow: Resource = $r('sys.symbol.chevron_down');
  @Param arrowRotated: boolean = false;
  @Param danger: boolean = false;
  @Param disabled: boolean = false;
  @Param hot: boolean = false;
  @Param motionEnabled: boolean = true;
  @Event onTap: () => void = (): void => {};
  @Local private pressed: boolean = false;

  @Builder
  Glyph() {
    if (this.icon !== undefined) {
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
        .fontWeight(this.heading || this.picked || this.hot ? FontWeight.Medium : FontWeight.Normal)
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
        SymbolIcon({
          symbol: this.arrow,
          iconSize: 16,
          iconColor: this.hot || this.heading ? this.appStyle.palette.brand : $r('sys.color.font_tertiary')
        })
          .rotate({ angle: this.arrowRotated ? 180 : 0 })
          .margin({ left: -6 })
      }
    }
    .width('100%')
    .constraintSize({ minHeight: ITEM })
    .padding({ left: this.indent ? 12 + ICON + 12 : 12, right: 12 })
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
  @Local private lifted: boolean = false;
  @Local private panelOpacity: number = 0;
  private opening: boolean = false;
  private mounted: boolean = true;
  private animGen: number = 0;
  @Local private systemReduceMotion: boolean = false;
  private timer: number = -1;
  private rowHeights: Map<string, number> = new Map<string, number>();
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
    this.mounted = false;
    ++this.animGen;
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
  get reservedWidth(): number {
    if (!this.rows.some((row: TieredRow): boolean => row.options !== undefined)) { return this.menuWidth; }
    return this.menuWidth + (this.insets.wide ? SIDE_GAP + SIDE_WIDTH : 2 * OVERHANG);
  }

  @Computed
  get showingOptions(): boolean {
    return this.subKey !== '' && this.findRow(this.subKey)?.options !== undefined;
  }

  // 两个面板的内边距相同，首项自然对准触发行。
  private rowTop(): number {
    let top = 0;
    for (const row of this.rows) {
      if (row.divider) { top += SEP; }
      if (row.key === this.subKey) { break; }
      top += this.rowHeights.get(row.key) ?? ITEM;
    }
    return top;
  }

  // 一开始就留足每个分类向下展开的空间，避免系统重新定位长按预览。
  @Computed
  get reservedHeight(): number {
    let top = 0;
    let bottom = 0;
    for (const row of this.rows) {
      if (row.divider) { top += SEP; }
      if (row.options !== undefined) {
        const heading = this.insets.wide ? 0 : ITEM + SEP;
        bottom = Math.max(bottom, top + heading + row.options.length * ITEM);
      }
      top += ITEM;
    }
    return Math.max(top, bottom) + PAD * 2;
  }

  private panelHeight(): number {
    const row = this.current();
    const header = this.insets.wide ? 0 : (this.rowHeights.get(row.key) ?? ITEM);
    const options = this.lifted ? (row.options?.length ?? 0) * ITEM + (this.insets.wide ? 0 : SEP) : 0;
    return PAD * 2 + header + options;
  }

  // 先布置和原行重合的透明面板，初次测量完成后再展开尺寸并淡入浮层与阴影。
  private expandAfterLayout(): void {
    if (!this.opening || !this.mounted) { return; }
    this.opening = false;
    ++this.animGen;
    const ui = this.getUIContext();
    ui.animateTo({ duration: OPEN_MS, curve: curves.cubicBezierCurve(0.2, 0, 0.18, 1) }, (): void => {
      this.lifted = true;
    });
    ui.animateTo({ duration: FADE_IN_MS, curve: Curve.EaseOut }, (): void => {
      this.panelOpacity = 1;
    });
  }

  private showSub(key: string): void {
    this.clearTimer();
    const wasOpening = this.opening;
    this.opening = false;
    if (!this.motion()) {
      ++this.animGen;
      this.subKey = key;
      this.lifted = key !== '';
      this.panelOpacity = key !== '' ? 1 : 0;
      return;
    }
    if (!this.insets.wide && !this.showingOptions && key !== '') {
      ++this.animGen;
      this.opening = true;
      this.panelOpacity = 0;
      this.subKey = key;
      return;
    }
    const ui = this.getUIContext();
    if (!this.insets.wide && key === '') {
      if (!this.lifted) {
        if (wasOpening) {
          ++this.animGen;
          this.subKey = '';
          this.panelOpacity = 0;
        }
        return;
      }
      const gen = ++this.animGen;
      ui.animateTo({ duration: CLOSE_MS, curve: Curve.FastOutSlowIn }, (): void => {
        this.lifted = false;
      });
      // 收起尾段把浮层与阴影淡出到透明后再卸载，避免缩回单行时硬切消失。
      ui.animateTo({
        delay: FADE_OUT_DELAY_MS,
        duration: FADE_OUT_MS,
        curve: Curve.EaseOut,
        onFinish: (): void => {
          if (this.mounted && this.animGen === gen && !this.lifted) {
            this.subKey = '';
          }
        }
      }, (): void => {
        this.panelOpacity = 0;
      });
      return;
    }
    ++this.animGen;
    if (!this.insets.wide && key !== '') {
      const timing: AnimateParam = this.subKey !== key ? { curve: curves.springMotion(0.36, 0.88) } :
        { duration: OPEN_MS, curve: curves.cubicBezierCurve(0.2, 0, 0.18, 1) };
      ui.animateTo(timing, (): void => {
        this.subKey = key;
        this.lifted = true;
      });
      ui.animateTo({ duration: FADE_IN_MS, curve: Curve.EaseOut }, (): void => {
        this.panelOpacity = 1;
      });
      return;
    }
    const timing: AnimateParam = this.showingOptions && key !== '' ? { curve: curves.springMotion(0.36, 0.88) } :
      { duration: 150, curve: Curve.EaseOut };
    ui.animateTo(timing, (): void => {
      this.subKey = key;
      this.lifted = key !== '';
      this.panelOpacity = key !== '' ? 1 : 0;
    });
  }

  private tapRow(row: TieredRow): void {
    if (row.disabled) { return; }
    if (row.options !== undefined) {
      this.showSub(this.lifted && this.subKey === row.key ? '' : row.key);
      return;
    }
    if (this.subKey !== '') { this.showSub(''); }
    if (row.checked === undefined) { this.onClose(); }
    this.onRow(row.key);
  }

  private tapOption(row: TieredRow, option: TieredOption): void {
    if (!this.lifted || row.disabled || row.key !== this.subKey) { return; }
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
  PrimaryPanel() {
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
          arrow: this.insets.wide ? (this.anchorEnd ? $r('sys.symbol.chevron_left') :
            $r('sys.symbol.chevron_right')) : $r('sys.symbol.chevron_down'),
          danger: this.rowAt(key).danger === true,
          disabled: this.rowAt(key).disabled === true,
          hot: this.insets.wide && this.subKey === key,
          motionEnabled: this.motion(),
          onTap: (): void => this.tapRow(this.rowAt(key))
        })
          .onSizeChange((_old: SizeOptions, size: SizeOptions): void => {
            this.rowHeights.set(key, Number(size.height));
          })
          .opacity(!this.insets.wide && this.lifted ? 0.45 : 1)
      }, (key: string): string => key)
    }
    .width(this.menuWidth)
    .padding(PAD)
    .attributeModifier(MENU_SURFACE)
    .onClick((): void => {})
  }

  @Builder
  FloatingPanel() {
    Column() {
      if (!this.insets.wide) {
        TieredMenuLine({ label: this.current().label, icon: this.current().icon, heading: this.lifted,
          hasOptions: true, arrow: $r('sys.symbol.chevron_down'), arrowRotated: this.lifted,
          motionEnabled: this.motion(), onTap: (): void => this.showSub('') })
        this.Separator()
      }
      ForEach(this.current().options ?? [], (option: TieredOption): void => {
        TieredMenuLine({
          label: option.label,
          icon: option.icon,
          indent: option.icon === undefined && !this.insets.wide && this.current().icon !== undefined,
          checked: this.current().selected === option.key,
          picked: this.current().selected === option.key,
          disabled: this.current().disabled === true,
          motionEnabled: this.motion(),
          onTap: (): void => this.tapOption(this.current(), option)
        })
          .opacity(this.insets.wide || this.lifted ? 1 : 0)
          .transition(TransitionEffect.IDENTITY)
      }, (option: TieredOption): string => `${this.subKey}:${option.key}`)
    }
    .width(this.insets.wide ? SIDE_WIDTH : this.lifted ? this.reservedWidth : this.menuWidth)
    .height(this.panelHeight())
    .padding(PAD)
    .clip(true)
    .attributeModifier(MENU_SURFACE)
    .onSizeChange((): void => this.expandAfterLayout())
    .position({ x: this.insets.wide ? (this.anchorEnd ? 0 : this.menuWidth + SIDE_GAP) :
      (this.lifted ? 0 : OVERHANG), y: 0 })
    .translate({ y: this.rowTop() })
    .opacity(this.insets.wide ? 1 : this.panelOpacity)
    .transition(this.insets.wide ? sideTransition(this.motion(), this.anchorEnd) : TransitionEffect.IDENTITY)
    .hitTestBehavior(this.lifted ? HitTestMode.Default : HitTestMode.None)
    .onClick((): void => {})
  }

  build() {
    Stack({ alignContent: !this.insets.wide ? Alignment.Top :
      (this.anchorEnd ? Alignment.TopEnd : Alignment.TopStart) }) {
      // MenuPattern 沿首个子节点寻找 Menu，缺少它时点击任意选项都会关闭整个原生菜单。
      Menu() {
      }
      .width(0)
      .height(0)
      .visibility(Visibility.None)
      this.PrimaryPanel()
      if (this.showingOptions) {
        this.FloatingPanel()
      }
    }
    .width(this.reservedWidth)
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
