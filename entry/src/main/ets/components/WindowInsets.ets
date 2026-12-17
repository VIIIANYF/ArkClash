import { AppStorageV2 } from '@kit.ArkUI';

/** 避让区和软键盘以 px 记录，布局断点按主窗口的 vp 尺寸计算。 */
@ObservedV2
export class WindowInsets {
  @Trace top: number = 0;
  @Trace bottom: number = 0;
  @Trace keyboard: number = 0;
  @Trace widthVp: number = 0;
  @Trace heightVp: number = 0;
  @Trace wide: boolean = false;
  @Trace large: boolean = false;
  beforeReflow?: () => void;
  // 只记主窗口的触点，弹窗内的点击不改变定位，也不驱动整页刷新。
  touchX: number = 0;

  resize(width: number, height: number): void {
    if (width <= 0 || height <= 0) { return; }
    const wide = width >= 600;
    const large = width >= 840;
    if (this.widthVp > 0 && (wide !== this.wide || large !== this.large)) {
      this.beforeReflow?.();
    }
    this.widthVp = width;
    this.heightVp = height;
    this.wide = wide;
    this.large = large;
  }
}

/** 计算短输入半模态的底部内边距（vp）：收起键盘时按常规底部留白，弹起时在键盘上方保持与顶部一致的完整间距。 */
export function sheetKeyboardBottom(ui: UIContext, insets: WindowInsets, restingBottom: number = 28,
  keyboardGap: number = 20): number {
  if (insets.keyboard <= 0) {
    return restingBottom;
  }
  return ui.px2vp(insets.keyboard) + keyboardGap;
}

export function windowInsets(): WindowInsets {
  return AppStorageV2.connect(WindowInsets, () => new WindowInsets())!;
}

/** 各入口传入新建的原生选项，保留原来的生命周期、键盘避让和关闭保护。 */
export function adaptiveSheet(options: SheetOptions, spacious: boolean = options.height === SheetSize.LARGE): SheetOptions {
  const layout = windowInsets();
  if (!layout.wide) {
    options.preferType = SheetType.BOTTOM;
    return options;
  }
  options.dragBar = false;
  options.enableOutsideInteractive = false;
  options.detents = undefined;
  if (spacious || !layout.large) {
    options.preferType = SheetType.CENTER;
    options.width = spacious ? 560 : 480;
    options.maskColor = '#520A0E18';
    if (options.height !== SheetSize.FIT_CONTENT) {
      options.height = Math.min(720, Math.max(layout.heightVp - 200, layout.heightVp * 0.75));
    }
  } else {
    // 不指定 preferType，由系统在绑定节点附近摆放，空间不足时自动调整方向。
    const left = layout.touchX;
    const right = layout.widthVp - left;
    options.placement = left > right ? Placement.Left : Placement.Right;
    options.width = Math.max(360, Math.min(440, Math.max(left, right) - 48));
    options.maskColor = '#14080C18';
    if (options.height !== SheetSize.FIT_CONTENT) {
      options.height = Math.min(480, Math.max(layout.heightVp - 196, layout.heightVp * 0.65));
    }
  }
  return options;
}
