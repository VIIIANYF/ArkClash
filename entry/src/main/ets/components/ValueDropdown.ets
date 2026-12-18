import { accessibility } from '@kit.AccessibilityKit';
import { curves } from '@kit.ArkUI';
import { AppearanceState, appAppearance } from './AppearanceState';
import { DelayedBusy } from './DelayedBusy';
import {
  HEADER_MENU_FONT, HEADER_MENU_RADIUS, headerMenuCheckMark, VALUE_MENU_WIDTH, valueMenuOptions
} from './HeaderMenu';
import { PressRipple, PressRippleState } from './PressRipple';
import { SymbolIcon } from './SymbolIcon';

export interface ValueDropdownOption {
  key: string;
  label: ResourceStr;
}

const SELECT_DISMISS_DELAY_MS = 170;
const VALUE_SWAP_DURATION_MS = 300;
const VALUE_SWAP_OFFSET_VP = 8;
const CHEVRON_CURVE: ICurve = curves.cubicBezierCurve(0.32, 1.36, 0.52, 1);
const VALUE_FLIP_CURVE: ICurve = curves.cubicBezierCurve(0.2, 0.9, 0.25, 1);

/**
 * 设置页单选值下拉行（不超过 8 项）：
 * - 行尾值胶囊绑定宽 188、间距 6vp、右下对齐的菜单；展开时胶囊保持按下底色、箭头转 180°；
 * - 选中后先在菜单内亮起右侧圆勾，170ms 后收起；菜单完全消失后新值从下方 8vp 淡入翻起；
 * - 开启系统「减弱动态」时跳过所有过渡与延迟。
 */
@ComponentV2
export struct ValueDropdownRow {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require title: ResourceStr;
  @Param @Require options: ValueDropdownOption[];
  @Param @Require selectedKey: string;
  @Param busy: boolean = false;
  @Param available: boolean = true;
  @Param motionEnabled: boolean | undefined = undefined;
  @Event onSelect: (key: string) => void = (): void => {};
  @Local private menuOpen: boolean = false;
  @Local private pendingKey: string | undefined = undefined;
  @Local private displayedKey: string = '';
  @Local private swapOpacity: number = 1;
  @Local private swapOffsetY: number = 0;
  @Local private systemReduceMotion: boolean = false;
  private dismissTimer: number = -1;
  private queuedSwapKey: string | undefined = undefined;
  private mounted: boolean = false;
  private press: PressRippleState = new PressRippleState();
  private indicator: DelayedBusy = new DelayedBusy();
  private readonly reduceMotionChanged = (enabled: boolean): void => { this.systemReduceMotion = enabled; };

  aboutToAppear(): void {
    this.mounted = true;
    this.displayedKey = this.selectedKey;
    this.indicator.sync(this.busy);
    this.systemReduceMotion = accessibility.isAnimationReduceEnabledSync();
    accessibility.onAnimationReduceStateChange(this.reduceMotionChanged);
  }

  aboutToDisappear(): void {
    this.mounted = false;
    this.clearDismissTimer();
    this.indicator.reset();
    this.press.reset();
    accessibility.offAnimationReduceStateChange(this.reduceMotionChanged);
  }

  @Monitor('busy')
  onBusyChange(): void {
    this.indicator.sync(this.busy);
  }

  @Monitor('selectedKey')
  onSelectedKeyChange(): void {
    if (this.menuOpen || this.queuedSwapKey !== undefined) {
      return;
    }
    this.displayedKey = this.selectedKey;
  }

  private effectiveMotion(): boolean {
    return this.motionEnabled !== undefined ? this.motionEnabled : !this.systemReduceMotion;
  }

  private clearDismissTimer(): void {
    if (this.dismissTimer >= 0) {
      clearTimeout(this.dismissTimer);
      this.dismissTimer = -1;
    }
  }

  private labelFor(key: string): ResourceStr {
    const found = this.options.find((item: ValueDropdownOption): boolean => item.key === key);
    return found !== undefined ? found.label : key;
  }

  private activeMenuKey(): string {
    return this.pendingKey ?? this.selectedKey;
  }

  private choose(key: string): void {
    this.clearDismissTimer();
    if (key === this.selectedKey) {
      this.pendingKey = undefined;
      this.menuOpen = false;
      return;
    }
    this.pendingKey = key;
    if (!this.effectiveMotion()) {
      this.displayedKey = key;
      this.menuOpen = false;
      this.pendingKey = undefined;
      this.onSelect(key);
      return;
    }
    this.dismissTimer = setTimeout((): void => {
      this.dismissTimer = -1;
      if (!this.mounted) {
        return;
      }
      this.queuedSwapKey = key;
      this.menuOpen = false;
      this.onSelect(key);
    }, SELECT_DISMISS_DELAY_MS);
  }

  private handleDisappear(): void {
    this.clearDismissTimer();
    const pending = this.pendingKey;
    const swap = this.queuedSwapKey;
    this.pendingKey = undefined;
    this.queuedSwapKey = undefined;
    let nextSwap = swap;
    if (pending !== undefined && swap === undefined && pending !== this.selectedKey) {
      // 用户在 170ms 延迟内手动关闭或系统 MenuItem 立即收起时补发选中，不丢失选择。
      nextSwap = pending;
      this.onSelect(pending);
    }
    if (nextSwap === undefined || !this.effectiveMotion()) {
      this.displayedKey = nextSwap ?? this.selectedKey;
      return;
    }
    const ui = this.getUIContext();
    ui.animateTo({ duration: 0 }, (): void => {
      this.displayedKey = nextSwap as string;
      this.swapOpacity = 0;
      this.swapOffsetY = VALUE_SWAP_OFFSET_VP;
    });
    ui.animateTo({ duration: VALUE_SWAP_DURATION_MS, curve: VALUE_FLIP_CURVE }, (): void => {
      this.swapOpacity = 1;
      this.swapOffsetY = 0;
    });
  }

  @Builder
  DropdownMenu() {
    Menu() {
      ForEach(this.options, (option: ValueDropdownOption): void => {
        MenuItem({
          content: option.label,
          symbolEndIcon: headerMenuCheckMark(this.activeMenuKey() === option.key, this.appStyle.palette.brand)
        })
          .contentFontColor(this.activeMenuKey() === option.key ?
            this.appStyle.palette.brand : $r('sys.color.font_primary'))
          .accessibilitySelected(this.activeMenuKey() === option.key)
          .onClick((): void => { this.choose(option.key); })
      }, (option: ValueDropdownOption): string => option.key)
    }
    .font(HEADER_MENU_FONT)
    .width(VALUE_MENU_WIDTH)
    .radius(HEADER_MENU_RADIUS)
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      PressRipple({ feedback: this.press })
      Row({ space: 12 }) {
        Text(this.title)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(16)
          .lineHeight(22)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        if (this.indicator.visible) {
          LoadingProgress()
            .width(20)
            .height(20)
            .color(this.appStyle.palette.brand)
        } else {
          Button({ type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.NORMAL }) {
            Row({ space: 2 }) {
              Text(this.labelFor(this.displayedKey))
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(14)
                .fontFeature('"tnum" on')
                .fontColor($r('sys.color.font_secondary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .opacity(this.swapOpacity)
                .translate({ y: this.swapOffsetY })
              SymbolIcon({ symbol: $r('sys.symbol.chevron_down'), iconSize: 16,
                iconColor: $r('sys.color.font_tertiary') })
                .rotate({ angle: this.menuOpen ? 180 : 0 })
                .animation(this.effectiveMotion() ? { duration: 360, curve: CHEVRON_CURVE } : { duration: 0 })
            }
            .alignItems(VerticalAlign.Center)
            .padding({ left: 12, right: 6 })
          }
          .height(32)
          .backgroundColor(this.menuOpen ? $r('sys.color.interactive_pressed') : this.appStyle.palette.surfaceBlock)
          .enabled(this.available)
          .constraintSize({ maxWidth: '52%' })
          .bindMenu(this.menuOpen, this.DropdownMenu(), valueMenuOptions(this.effectiveMotion(), {
            onOpenChange: (open: boolean): void => {
              this.menuOpen = open;
              if (!open) {
                this.press.fadeOut(this.getUIContext(), false);
              }
            },
            onDisappear: (): void => { this.handleDisappear(); }
          }))
          .onClick((): void => {
            if (this.available && !this.busy) {
              this.menuOpen = true;
            }
          })
        }
      }
      .width('100%')
      .constraintSize({ minHeight: 56 })
      .padding({ left: 16, right: 16, top: 8, bottom: 8 })
      .alignItems(VerticalAlign.Center)
      .onSizeChange((_before: SizeOptions, after: SizeOptions): void => {
        this.press.resize(Number(after.width), Number(after.height));
      })
    }
    .width('100%')
    .clip(true)
    .onTouch((event: TouchEvent): void => {
      if (!this.available || this.busy) {
        this.press.reset();
        return;
      }
      // 值下拉展开期间保留行波纹，菜单收起时在 onOpenChange(false) 中淡出。
      this.press.touch(event, this.getUIContext(), this.effectiveMotion(), true);
    })
    .onClick((): void => {
      if (this.available && !this.busy) {
        this.menuOpen = true;
      }
    })
  }
}
