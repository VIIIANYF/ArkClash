import { curves } from '@kit.ArkUI';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import {
  APP_LAUNCHER_ICONS, AppLauncherIconSpec, AppLauncherIconState, AppLauncherIconSwitchResult,
  appLauncherIcon, appLauncherIconSpec
} from '../../components/AppLauncherIcon';
import { uiResourceText } from '../../components/ResourceText';
import {
  ENTER_OFFSET, NoteCard, SETTLE_SPRING, SHEET_CARD_RADIUS, SheetTitleBar, enterMotion, pressEffect,
  sectionTransition
} from '../../components/SheetParts';
import { SymbolIcon } from '../../components/SymbolIcon';
import { PAGE_GUTTER } from '../../components/Theme';

const ICON_COLUMNS = 3;
const HERO_SPRING: ICurve = curves.springMotion(0.42, 0.78);
const TILE_STAGGER_MS = 32;

interface AppIconGridCell {
  key: string;
  spec: AppLauncherIconSpec | undefined;
  tileIndex: number;
}

function buildIconGridRows(icons: AppLauncherIconSpec[], columns: number): AppIconGridCell[][] {
  const rows: AppIconGridCell[][] = [];
  for (let start = 0; start < icons.length; start += columns) {
    const row: AppIconGridCell[] = [];
    for (let col = 0; col < columns; col++) {
      const idx = start + col;
      if (idx < icons.length) {
        const item = icons[idx];
        row.push({ key: item.id || 'default', spec: item, tileIndex: idx });
      } else {
        row.push({ key: `spacer:${start}:${col}`, spec: undefined, tileIndex: idx });
      }
    }
    rows.push(row);
  }
  return rows;
}

const ICON_ROWS: AppIconGridCell[][] = buildIconGridRows(APP_LAUNCHER_ICONS, ICON_COLUMNS);

function heroIconTransition(motion: boolean): TransitionEffect {
  if (!motion) {
    return TransitionEffect.IDENTITY;
  }
  return TransitionEffect.asymmetric(
    TransitionEffect.OPACITY
      .combine(TransitionEffect.scale({ x: 0.72, y: 0.72 }))
      .combine(TransitionEffect.rotate({ angle: -7 }))
      .animation({ curve: HERO_SPRING }),
    TransitionEffect.OPACITY
      .combine(TransitionEffect.scale({ x: 1.12, y: 1.12 }))
      .combine(TransitionEffect.rotate({ angle: 6 }))
      .animation({ duration: 150, curve: Curve.EaseIn })
  );
}

function heroTextTransition(motion: boolean): TransitionEffect {
  if (!motion) {
    return TransitionEffect.IDENTITY;
  }
  return TransitionEffect.asymmetric(
    TransitionEffect.OPACITY
      .combine(TransitionEffect.translate({ y: 6 }))
      .animation({ curve: SETTLE_SPRING, delay: 40 }),
    TransitionEffect.OPACITY.animation({ duration: 80, curve: Curve.Sharp })
  );
}

function glowWash(hex: string, dark: boolean): string {
  const alpha = dark ? '2B' : '1F';
  return `#${alpha}${hex.slice(1)}`;
}

/** 顶部沉浸预览舞台：展示当前选中图标与材质说明，切换时以徽章弹入和柔和色晕过渡。 */
@ComponentV2
struct AppIconPreviewStage {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require displayId: string;
  @Param applying: boolean = false;
  @Param motion: boolean = true;

  private activeSpec(): AppLauncherIconSpec {
    return appLauncherIconSpec(this.displayId);
  }

  build() {
    Stack({ alignContent: Alignment.Start }) {
      // 柔和的图标同色氛围渐变层，随选中图标平滑换色。
      Row()
        .width('100%')
        .height('100%')
        .linearGradient({
          angle: 115,
          colors: [
            [glowWash(this.activeSpec().glowHex, this.appStyle.isDark), 0],
            [Color.Transparent, 0.72]
          ]
        })
        .animation(this.motion ? { curve: SETTLE_SPRING } : { duration: 0 })

      Row({ space: 18 }) {
        Stack({ alignContent: Alignment.Center }) {
          ForEach(APP_LAUNCHER_ICONS, (spec: AppLauncherIconSpec) => {
            if (this.displayId === spec.id) {
              Image(spec.preview)
                .width(74)
                .height(74)
                .borderRadius(19)
                .draggable(false)
                .syncLoad(true)
                .shadow({ radius: 18, color: spec.shadowArgb, offsetY: 6 })
                .transition(heroIconTransition(this.motion))
            }
          }, (spec: AppLauncherIconSpec): string => spec.id || 'default')
        }
        .width(74)
        .height(74)
        .flexShrink(0)

        Column({ space: 6 }) {
          Row({ space: 10 }) {
            Stack({ alignContent: Alignment.Start }) {
              ForEach(APP_LAUNCHER_ICONS, (spec: AppLauncherIconSpec) => {
                if (this.displayId === spec.id) {
                  Text(spec.label)
                    .fontFamily(this.appStyle.fontFamily)
                    .fontSize(19)
                    .lineHeight(25)
                    .fontWeight(600)
                    .fontColor($r('sys.color.font_primary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .transition(heroTextTransition(this.motion))
                }
              }, (spec: AppLauncherIconSpec): string => `label:${spec.id || 'default'}`)
            }
            .layoutWeight(1)
            .constraintSize({ minHeight: 25 })

            Row({ space: 5 }) {
              if (this.applying) {
                LoadingProgress()
                  .width(12)
                  .height(12)
                  .color(this.appStyle.palette.brand)
              } else {
                SymbolIcon({
                  symbol: $r('sys.symbol.checkmark'),
                  iconSize: 11,
                  iconColor: this.appStyle.palette.brand
                })
              }
              Text(this.applying ? $r('app.string.theme_app_icon_applying') : $r('app.string.theme_app_icon_active'))
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(11.5)
                .fontWeight(600)
                .fontColor(this.appStyle.palette.brand)
                .maxLines(1)
            }
            .height(22)
            .padding({ left: 8, right: 9 })
            .borderRadius(11)
            .flexShrink(0)
            .backgroundColor(this.appStyle.palette.brandSoft)
            .animation(this.motion ? { curve: SETTLE_SPRING } : { duration: 0 })
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          Stack({ alignContent: Alignment.Start }) {
            ForEach(APP_LAUNCHER_ICONS, (spec: AppLauncherIconSpec) => {
              if (this.displayId === spec.id) {
                Text(spec.description)
                  .fontFamily(this.appStyle.fontFamily)
                  .fontSize(13.5)
                  .lineHeight(19)
                  .fontColor($r('sys.color.font_secondary'))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .transition(heroTextTransition(this.motion))
              }
            }, (spec: AppLauncherIconSpec): string => `desc:${spec.id || 'default'}`)
          }
          .width('100%')
          .constraintSize({ minHeight: 19 })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .padding({ left: 20, right: 18, top: 18, bottom: 18 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .height(110)
    .borderRadius(SHEET_CARD_RADIUS)
    .backgroundColor(this.appStyle.palette.cardBackground)
    .clip(true)
  }
}

/** 单个图标瓷砖：边框宽度恒定防抖动，选中时微抬放大、描品牌边并弹出圆勾。 */
@ComponentV2
struct AppIconTile {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require spec: AppLauncherIconSpec;
  @Param active: boolean = false;
  @Param applying: boolean = false;
  @Param interactive: boolean = true;
  @Param dimmed: boolean = false;
  @Param motion: boolean = true;
  @Param entered: boolean = true;
  @Param tileIndex: number = 0;
  @Event onPick: (id: string) => void = (_id: string): void => {};

  build() {
    Column() {
      Stack({ alignContent: Alignment.TopEnd }) {
        Column({ space: 10 }) {
          Image(this.spec.preview)
            .width(56)
            .height(56)
            .borderRadius(14.5)
            .draggable(false)
            .syncLoad(true)
            .scale(this.active ? { x: 1.05, y: 1.05 } : { x: 1, y: 1 })
            .shadow(this.active ?
              { radius: 12, color: this.spec.shadowArgb, offsetY: 4 } :
              { radius: 6, color: '#1A000000', offsetY: 2 })
            .animation(this.motion ? { curve: SETTLE_SPRING } : { duration: 0 })

          Text(this.spec.label)
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(13)
            .lineHeight(18)
            .fontWeight(this.active ? 600 : FontWeight.Medium)
            .fontColor(this.active ? this.appStyle.palette.brand : $r('sys.color.font_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .animation(this.motion ? { curve: SETTLE_SPRING } : { duration: 0 })
        }
        .width('100%')
        .padding({ left: 8, right: 8, top: 15, bottom: 13 })
        .alignItems(HorizontalAlign.Center)

        // 右上角固定 18×18 状态位：选中显示品牌圆勾，切换中原地转为进度环。
        Stack({ alignContent: Alignment.Center }) {
          if (this.applying) {
            LoadingProgress()
              .width(16)
              .height(16)
              .color(this.appStyle.palette.brand)
          } else {
            Stack({ alignContent: Alignment.Center }) {
              SymbolIcon({
                symbol: $r('sys.symbol.checkmark'),
                iconSize: 10,
                iconColor: this.appStyle.palette.onBrand
              })
            }
            .width(18)
            .height(18)
            .borderRadius(9)
            .backgroundColor(this.appStyle.palette.brand)
            .opacity(this.active ? 1 : 0)
            .scale(this.active ? { x: 1, y: 1 } : { x: 0.45, y: 0.45 })
            .animation(this.motion ? { curve: SETTLE_SPRING } : { duration: 0 })
          }
        }
        .width(18)
        .height(18)
        .margin({ top: 8, right: 8 })
      }
      .width('100%')
      .borderRadius(18)
      .backgroundColor(this.active ? this.appStyle.palette.selectionTonal : this.appStyle.palette.cardBackground)
      .border({
        width: 1.5,
        color: this.active ? this.appStyle.palette.brand : Color.Transparent,
        radius: 18
      })
      .animation(this.motion ? { curve: SETTLE_SPRING } : { duration: 0 })
      .clickEffect(pressEffect(this.motion && this.interactive))
      .opacity(this.dimmed ? 0.6 : 1)
      .id(`app-icon-tile-${this.spec.id || 'default'}`)
      .accessibilityGroup(true)
      .accessibilityText(this.spec.label)
      .accessibilitySelected(this.active)
      .onClick((): void => {
        if (this.interactive) {
          this.onPick(this.spec.id);
        }
      })
    }
    .layoutWeight(1)
    .opacity(this.entered ? 1 : 0)
    .translate({ y: this.entered ? 0 : ENTER_OFFSET })
    .animation(this.motion ? { curve: curves.springMotion(0.5, 0.9), delay: 60 + this.tileIndex * TILE_STAGGER_MS } :
      { duration: 0 })
  }
}

/**
 * 应用图标切换抽屉：顶部沉浸预览舞台 + 3×2 分层图标网格，支持包括默认图标在内的即时切换。
 */
@ComponentV2
export struct AppIconSheet {
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private launcherIcon: AppLauncherIconState = appLauncherIcon;
  @Param reduceMotion: boolean = false;
  @Event onClose: () => void = (): void => {};
  @Local private entered: boolean = false;
  @Local private pendingDisplayId: string | undefined = undefined;
  private mounted: boolean = false;

  private motionEnabled(): boolean {
    return !this.reduceMotion;
  }

  private shownIconId(): string {
    return this.pendingDisplayId !== undefined ? this.pendingDisplayId : this.launcherIcon.currentId;
  }

  aboutToAppear(): void {
    this.mounted = true;
    this.entered = !this.motionEnabled();
    this.launcherIcon.refresh().catch((): void => {});
  }

  aboutToDisappear(): void {
    this.mounted = false;
  }

  private showToast(message: ResourceStr): void {
    if (!this.mounted) {
      return;
    }
    try {
      this.getUIContext().getPromptAction().showToast({ message: message });
    } catch (_error) {}
  }

  private async pickIcon(targetId: string): Promise<void> {
    if (!this.launcherIcon.supported) {
      this.showToast($r('app.string.theme_app_icon_unsupported'));
      return;
    }
    if (this.launcherIcon.switchingId !== '' || targetId === this.launcherIcon.currentId) {
      return;
    }
    // 点选后立刻触发舞台预览弹性过渡，系统调用失败时再平滑回弹到原图标。
    this.pendingDisplayId = targetId;
    const result: AppLauncherIconSwitchResult = await this.launcherIcon.select(targetId);
    if (!this.mounted) {
      return;
    }
    this.pendingDisplayId = undefined;
    if (result === 'ok') {
      const name = uiResourceText(this.getUIContext(), appLauncherIconSpec(targetId).label);
      this.showToast($r('app.string.theme_app_icon_switched', name));
    } else if (result === 'theme_conflict') {
      this.showToast($r('app.string.theme_app_icon_theme_conflict'));
    } else if (result === 'unsupported') {
      this.showToast($r('app.string.theme_app_icon_unsupported'));
    } else if (result === 'failed') {
      this.showToast($r('app.string.theme_app_icon_failed'));
    }
  }

  build() {
    Scroll() {
      Column({ space: 14 }) {
        SheetTitleBar({
          heading: $r('app.string.theme_app_icon'),
          subheading: $r('app.string.theme_app_icon_subtitle'),
          closable: this.launcherIcon.switchingId === '',
          onClose: (): void => this.onClose()
        })

        Column() {
          AppIconPreviewStage({
            displayId: this.shownIconId(),
            applying: this.launcherIcon.switchingId !== '',
            motion: this.motionEnabled()
          })
        }
        .width('100%')
        .opacity(this.entered ? 1 : 0)
        .translate({ y: this.entered ? 0 : ENTER_OFFSET })
        .animation(enterMotion(this.motionEnabled(), 0))

        Column({ space: 10 }) {
          ForEach(ICON_ROWS, (rowCells: AppIconGridCell[], rowIndex: number) => {
            Row({ space: 10 }) {
              ForEach(rowCells, (cell: AppIconGridCell) => {
                if (cell.spec !== undefined) {
                  AppIconTile({
                    spec: cell.spec,
                    active: this.shownIconId() === cell.spec.id,
                    applying: this.launcherIcon.switchingId !== '' && this.launcherIcon.switchingId === cell.spec.id,
                    interactive: this.launcherIcon.supported && this.launcherIcon.switchingId === '',
                    dimmed: !this.launcherIcon.supported,
                    motion: this.motionEnabled(),
                    entered: this.entered,
                    tileIndex: cell.tileIndex,
                    onPick: (id: string): void => {
                      this.pickIcon(id).catch((): void => {});
                    }
                  })
                } else {
                  Column().layoutWeight(1)
                }
              }, (cell: AppIconGridCell): string => cell.key)
            }
            .width('100%')
          }, (_row: AppIconGridCell[], rowIndex: number): string => `row:${rowIndex}`)
        }
        .width('100%')

        if (!this.launcherIcon.supported) {
          Column() {
            NoteCard({
              icon: $r('sys.symbol.info_circle'),
              text: $r('app.string.theme_app_icon_unsupported')
            })
          }
          .width('100%')
          .transition(sectionTransition(this.motionEnabled()))
        }
      }
      .width('100%')
      .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 20, bottom: 28 })
    }
    .width('100%')
    .scrollBar(BarState.Off)
    .onAppear((): void => {
      this.entered = true;
    })
  }
}
