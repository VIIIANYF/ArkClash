import { accessibility } from '@kit.AccessibilityKit';
import { curves } from '@kit.ArkUI';
import { AppearanceState, appAppearance } from './AppearanceState';
import { HEADER_MENU_RADIUS, HEADER_MENU_WIDTH, HEADER_SUB_MENU_WIDTH } from './HeaderMenu';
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
// 折回用临界阻尼弹簧（周期 0.28s），300ms 时离终点不到 2vp，到点再换回原行不会跳。
const FOLD_SETTLE_MS = 300;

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

function enterSpring(): ICurve {
  return curves.springMotion(0.30, 0.75);
}

/** 侧边二级：从父菜单那一侧整块长出（与一级同一套参数，主轴换成横向），收回不回弹。 */
function sideTransition(motion: boolean, anchorEnd: boolean, originY: number): TransitionEffect {
  if (!motion) {
    return TransitionEffect.IDENTITY;
  }
  const originX = anchorEnd ? '100%' : '0%';
  const enter = TransitionEffect.OPACITY.animation({ duration: 80, curve: Curve.Linear })
    .combine(TransitionEffect.scale({ x: 0.45, y: 0.45, centerX: originX, centerY: originY })
      .animation({ curve: enterSpring() }))
    .combine(TransitionEffect.scale({ x: 0.95, y: 1, centerX: originX, centerY: originY })
      .animation({ curve: curves.springMotion(0.42, 0.4) }));
  const exit = TransitionEffect.OPACITY.animation({ duration: 130, curve: Curve.EaseIn })
    .combine(TransitionEffect.scale({ x: 0.62, y: 0.62, centerX: originX, centerY: originY })
      .animation({ duration: 140, curve: Curve.FastOutSlowIn }));
  return TransitionEffect.asymmetric(enter, exit);
}

@ComponentV2
struct TieredMenuLine {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require label: ResourceStr;
  @Param icon: Resource | undefined = undefined;
  // 没有图标但留出图标列，让二级选项的文字和父项文字对齐
  @Param iconColumn: boolean = false;
  @Param value: ResourceStr | undefined = undefined;
  @Param checked: boolean = false;
  @Param picked: boolean = false;
  // < 0 不显示箭头；否则为箭头旋转角度
  @Param chevron: number = -1;
  @Param danger: boolean = false;
  @Param disabled: boolean = false;
  @Param hot: boolean = false;
  @Param motionEnabled: boolean = true;
  @Event onTap: () => void = (): void => {};
  @Event onHeight: (height: number) => void = (_height: number): void => {};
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
    } else if (this.iconColumn) {
      Blank().width(ICON).height(ICON)
    }
  }

  build() {
    Row({ space: 12 }) {
      this.Glyph()
      Text(this.label)
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(15)
        .lineHeight(20)
        .fontWeight(this.picked ? FontWeight.Medium : FontWeight.Normal)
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
          .maxLines(1)
      }
      if (this.checked) {
        SymbolGlyph($r('sys.symbol.checkmark_circle_fill'))
          .fontSize(20)
          .fontColor([this.appStyle.palette.brand])
          .transition(this.motionEnabled ? TransitionEffect.OPACITY.combine(TransitionEffect.scale({ x: 0.4, y: 0.4 }))
            .animation({ curve: curves.springMotion(0.3, 0.6) }) : TransitionEffect.IDENTITY)
      }
      if (this.chevron >= 0) {
        SymbolGlyph($r('sys.symbol.chevron_right'))
          .fontSize(18)
          .fontColor([$r('sys.color.font_tertiary')])
          .margin({ left: -6 })
          .rotate({ angle: this.chevron })
          .animation(this.motionEnabled ? { duration: 360, curve: curves.cubicBezierCurve(0.32, 1.36, 0.52, 1) } :
            { duration: 0 })
      }
    }
    .width('100%')
    .constraintSize({ minHeight: ITEM })
    .padding({ left: 12, right: 12 })
    .borderRadius(14)
    .backgroundColor(this.pressed || this.hot ? $r('sys.color.interactive_pressed') : Color.Transparent)
    .opacity(this.disabled ? 0.38 : 1)
    .accessibilityGroup(true)
    .accessibilitySelected(this.checked)
    .onSizeChange((_old: SizeOptions, next: SizeOptions): void => { this.onHeight(Number(next.height ?? ITEM)); })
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

/**
 * 带二级的菜单内容，放进 bindMenu / bindContextMenu 的自定义 builder 里使用；容器背板需透明（`bare`），面板由这里画。
 * 系统二级不继承自定义 transition，也改不了展开方式，所以二级在这里按画布实现：
 * - 窄于 840：堆叠，那一行原位展开成子菜单，头部就是那一行；横向先到，底边稍晚到带回弹；其余行淡到 40%；
 * - 840 起：侧边，子菜单在父菜单旁边（背向锚点那一侧）整块长出；已开着时点另一行，形状滑过去、新选项从 30% 淡入。
 */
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
  @Local private subSide: boolean = false;
  @Local private folding: boolean = false;
  @Local private subTop: number = 0;
  @Local private subWidth: number = 0;
  @Local private subHeight: number = 0;
  @Local private dim: number = 1;
  @Local private optionAlpha: number = 1;
  @Local private systemReduceMotion: boolean = false;
  private rowHeights: Map<string, number> = new Map<string, number>();
  private generation: number = 0;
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

  private later(ms: number, action: () => void): void {
    this.clearTimer();
    const generation = this.generation;
    this.timer = setTimeout((): void => {
      this.timer = -1;
      if (generation === this.generation) {
        action();
      }
    }, ms);
  }

  private rowHeight(key: string): number {
    return this.rowHeights.get(key) ?? ITEM;
  }

  // 行在父面板里的顶边（含面板上内边距与组间分隔）。
  private rowTop(key: string): number {
    let top = PAD;
    for (const row of this.rows) {
      if (row.divider === true) {
        top += SEP;
      }
      if (row.key === key) {
        return top;
      }
      top += this.rowHeight(row.key);
    }
    return top;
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

  private optionCount(row: TieredRow): number {
    return row.options !== undefined ? row.options.length : 0;
  }

  private stackHeight(row: TieredRow): number {
    return PAD * 2 + this.rowHeight(row.key) + SEP + this.optionCount(row) * ITEM;
  }

  private sideHeight(row: TieredRow): number {
    return PAD * 2 + this.optionCount(row) * ITEM;
  }

  private sideTopFor(row: TieredRow): number {
    return Math.max(0, this.rowTop(row.key) - PAD);
  }

  private hasSub(): boolean {
    return this.rows.some((row: TieredRow): boolean => row.options !== undefined);
  }

  // 根节点一开始就按二级能长到的最大范围留足（透明）。展开途中改根节点尺寸会让系统重新摆放整个菜单，
  // 长按菜单会整块跳走。
  private reserveWidth(): number {
    if (!this.hasSub()) {
      return this.menuWidth;
    }
    return this.insets.large ? this.menuWidth + SIDE_GAP + SIDE_WIDTH : HEADER_SUB_MENU_WIDTH;
  }

  private reserveHeight(): number {
    let bottom = 0;
    for (const row of this.rows) {
      if (row.options !== undefined) {
        const extent = this.insets.large ? this.sideHeight(row) : this.stackHeight(row);
        bottom = Math.max(bottom, this.rowTop(row.key) - PAD + extent);
      }
    }
    // 两行文字的行比 48 高，预留时还没量到，多留一点免得展开时又撑大根节点。
    return bottom > 0 ? bottom + 8 : 0;
  }

  private tapRow(row: TieredRow): void {
    if (row.disabled === true || this.folding) {
      return;
    }
    if (row.options !== undefined) {
      this.toggleSub(row);
      return;
    }
    if (this.subKey !== '') {
      this.closeSub();
    }
    if (row.checked !== undefined) {
      this.onRow(row.key);
      return;
    }
    this.onClose();
    this.onRow(row.key);
  }

  private tapOption(row: TieredRow, option: TieredOption): void {
    if (this.folding) {
      return;
    }
    if (row.selected === undefined) {
      this.onClose();
      this.onOption(row.key, option.key);
      return;
    }
    this.onOption(row.key, option.key);
    // 单选：勾先弹入，160ms 后自动收回一级，父行右侧的值已换成新的；菜单不关。
    this.later(this.motion() ? PICK_BACK_MS : 0, (): void => this.closeSub());
  }

  private toggleSub(row: TieredRow): void {
    if (this.subKey === row.key) {
      this.closeSub();
      return;
    }
    if (this.insets.large) {
      this.openSide(row);
    } else if (this.subKey === '') {
      this.openStack(row);
    } else {
      this.closeSub();
    }
  }

  private openStack(row: TieredRow): void {
    ++this.generation;
    this.clearTimer();
    const top = this.rowTop(row.key) - PAD;
    const target = this.stackHeight(row);
    const startHeight = this.rowHeight(row.key) + PAD * 2;
    const ui = this.getUIContext();
    this.subSide = false;
    this.folding = false;
    this.subTop = top;
    this.subWidth = this.menuWidth;
    this.subHeight = startHeight;
    this.subKey = row.key;
    if (!this.motion()) {
      this.subWidth = HEADER_SUB_MENU_WIDTH;
      this.subHeight = target;
      this.dim = 0.4;
      return;
    }
    this.optionAlpha = 0;
    ui.animateTo({ curve: curves.springMotion(0.26, 0.92) }, (): void => {
      this.subWidth = HEADER_SUB_MENU_WIDTH;
    });
    ui.animateTo({ curve: curves.springMotion(0.42, 0.64) }, (): void => {
      this.subHeight = target;
    });
    ui.animateTo({ duration: 200, curve: Curve.EaseOut }, (): void => {
      this.dim = 0.4;
    });
    ui.animateTo({ duration: 160, delay: 60, curve: Curve.EaseOut }, (): void => {
      this.optionAlpha = 1;
    });
  }

  private openSide(row: TieredRow): void {
    ++this.generation;
    this.clearTimer();
    const top = this.sideTopFor(row);
    const height = this.sideHeight(row);
    this.folding = false;
    if (this.subKey !== '' && this.subSide) {
      // 已开着：形状带着速度滑到新那一行，新选项从 30% 淡入，框里一直有字。
      const ui = this.getUIContext();
      this.subKey = row.key;
      if (!this.motion()) {
        this.subTop = top;
        this.subHeight = height;
        return;
      }
      this.optionAlpha = 0.3;
      ui.animateTo({ curve: curves.springMotion(0.40, 0.78) }, (): void => {
        this.subTop = top;
        this.subHeight = height;
      });
      ui.animateTo({ duration: 220, delay: 60, curve: Curve.EaseOut }, (): void => {
        this.optionAlpha = 1;
      });
      return;
    }
    this.optionAlpha = 1;
    this.subSide = true;
    this.subTop = top;
    this.subHeight = height;
    this.subKey = row.key;
  }

  private closeSub(): void {
    if (this.subKey === '' || this.folding) {
      return;
    }
    ++this.generation;
    this.clearTimer();
    if (this.subSide) {
      // 侧边：整块缩向父菜单并淡出（退出 transition），收完再把根节点缩回。
      this.subKey = '';
      return;
    }
    const row = this.findRow(this.subKey);
    const rowHeight = row !== undefined ? this.rowHeight(row.key) : ITEM;
    if (!this.motion()) {
      this.subKey = '';
      this.dim = 1;
      return;
    }
    // 堆叠：折回那一行，不回弹；折到位后再换回父菜单里的原行。
    this.folding = true;
    const ui = this.getUIContext();
    ui.animateTo({ curve: curves.springMotion(0.28, 1) }, (): void => {
      this.subWidth = this.menuWidth;
      this.subHeight = rowHeight + PAD * 2;
    });
    ui.animateTo({ duration: 200, curve: Curve.EaseOut }, (): void => {
      this.dim = 1;
    });
    this.later(FOLD_SETTLE_MS, (): void => {
      this.subKey = '';
      this.folding = false;
    });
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
  ParentPanel() {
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
          chevron: this.rowAt(key).options !== undefined ? 0 : -1,
          danger: this.rowAt(key).danger === true,
          disabled: this.rowAt(key).disabled === true,
          hot: this.subSide && this.subKey === key,
          motionEnabled: this.motion(),
          onTap: (): void => this.tapRow(this.rowAt(key)),
          onHeight: (height: number): void => { this.rowHeights.set(key, height); }
        })
          .opacity(this.subKey !== '' && !this.subSide && this.subKey !== key ? this.dim : 1)
      }, (key: string): string => key)
    }
    .width(this.menuWidth)
    .padding(PAD)
    .backgroundColor($r('sys.color.comp_background_list_card'))
    .borderRadius(HEADER_MENU_RADIUS)
    .shadow(ShadowStyle.OUTER_DEFAULT_MD)
    .onClick((): void => {})
  }

  @Builder
  StackPanel() {
    Column() {
      TieredMenuLine({
        label: this.current().label,
        icon: this.current().icon,
        value: this.current().value,
        chevron: this.folding ? 0 : 90,
        motionEnabled: this.motion(),
        onTap: (): void => this.closeSub()
      })
      this.Separator()
      ForEach(this.current().options ?? [], (option: TieredOption): void => {
        TieredMenuLine({
          label: option.label,
          iconColumn: this.current().icon !== undefined,
          checked: this.current().selected === option.key,
          picked: this.current().selected === option.key,
          motionEnabled: this.motion(),
          onTap: (): void => this.tapOption(this.current(), option)
        })
          .opacity(this.optionAlpha)
      }, (option: TieredOption): string => option.key)
    }
    .position(this.anchorEnd ? { top: this.subTop, right: 0 } : { top: this.subTop, left: 0 })
    .width(this.subWidth)
    .height(this.subHeight)
    .padding(PAD)
    .clip(true)
    .backgroundColor($r('sys.color.comp_background_list_card'))
    .borderRadius(HEADER_MENU_RADIUS)
    .shadow(ShadowStyle.OUTER_DEFAULT_MD)
    .onClick((): void => {})
    // 起点和原行完全重合，不淡入；不写的话在动画里插入会被系统默认加一层透明度过渡，第一帧透出底下的父行。
    .transition(TransitionEffect.IDENTITY)
  }

  @Builder
  SidePanel() {
    Column() {
      ForEach(this.current().options ?? [], (option: TieredOption): void => {
        TieredMenuLine({
          label: option.label,
          checked: this.current().selected === option.key,
          picked: this.current().selected === option.key,
          motionEnabled: this.motion(),
          onTap: (): void => this.tapOption(this.current(), option)
        })
          .opacity(this.optionAlpha)
      }, (option: TieredOption): string => `${this.subKey}:${option.key}`)
    }
    .position(this.anchorEnd ? { top: this.subTop, right: this.menuWidth + SIDE_GAP } :
      { top: this.subTop, left: this.menuWidth + SIDE_GAP })
    .width(SIDE_WIDTH)
    .height(this.subHeight)
    .padding(PAD)
    .clip(true)
    .backgroundColor($r('sys.color.comp_background_list_card'))
    .borderRadius(HEADER_MENU_RADIUS)
    .shadow(ShadowStyle.OUTER_DEFAULT_MD)
    .onClick((): void => {})
    .transition(sideTransition(this.motion(), this.anchorEnd, this.rowHeight(this.subKey) / 2 + PAD))
  }

  build() {
    Stack({ alignContent: this.anchorEnd ? Alignment.TopEnd : Alignment.TopStart }) {
      // 自定义内容里没有 <Menu> 时，系统在菜单内任意一次点按抬起后就关菜单（MenuPattern::OnTouchEvent 只沿首个子节点
      // 往下找 <Menu>），不管子节点有没有消费点击。放一个不占位的空 Menu 在第一个位置，开关交给这里自己管。
      Menu() {
      }
      .width(0)
      .height(0)
      .visibility(Visibility.None)
      this.ParentPanel()
      if (this.subKey !== '' && !this.subSide && this.findRow(this.subKey) !== undefined) {
        this.StackPanel()
      }
      if (this.subKey !== '' && this.subSide && this.findRow(this.subKey) !== undefined) {
        this.SidePanel()
      }
    }
    .width(this.reserveWidth())
    .constraintSize({ minHeight: this.reserveHeight() })
    .onClick((): void => {
      // 点到面板之外的透明区域：有二级先收二级，否则关菜单。
      if (this.subKey !== '') {
        this.closeSub();
      } else {
        this.onClose();
      }
    })
  }
}
