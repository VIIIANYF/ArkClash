import { curves } from '@kit.ArkUI';
import { appearanceHex } from '../../components/AppearancePalette';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import {
  APP_ICON_BG_GROUPS, APP_LAUNCHER_ICONS, AppIconBgGroup, AppIconBgGroupOption, AppIconBgMode, AppIconBgSpec,
  AppIconThemeSnapshot, AppLauncherIconSpec, AppLauncherIconState, AppLauncherIconSwitchResult,
  appIconBackgroundsInGroup, appIconBgSpec, appIconGlowHex, appLauncherIcon, appLauncherIconSpec,
  composeAlternateIconName, matchThemeIconBg
} from '../../components/AppLauncherIcon';
import { AppLauncherIconView } from '../../components/AppLauncherIconView';
import { CapsuleSeg, CapsuleSegOption } from '../../components/CapsuleSeg';
import { uiResourceText } from '../../components/ResourceText';
import {
  ENTER_OFFSET, NoteCard, SETTLE_SPRING, SHEET_CARD_RADIUS, SheetTitleBar, enterMotion, pressEffect,
  sectionTransition
} from '../../components/SheetParts';
import { SymbolIcon } from '../../components/SymbolIcon';
import { PAGE_GUTTER } from '../../components/Theme';

const ICON_COLUMNS = 4;
const SWATCH_SLOTS: number[] = [0, 1, 2, 3, 4, 5, 6, 7];
const HERO_SPRING: ICurve = curves.springMotion(0.42, 0.78);
const TILE_STAGGER_MS = 26;

const BG_MODE_OPTIONS: CapsuleSegOption[] = [
  { key: 'original', label: $r('app.string.theme_app_icon_mode_original') },
  { key: 'theme', label: $r('app.string.theme_app_icon_mode_theme') },
  { key: 'custom', label: $r('app.string.theme_app_icon_mode_custom') }
];

const BG_MODE_KEYS: AppIconBgMode[] = ['original', 'theme', 'custom'];

interface AppIconGridCell {
  key: string;
  spec: AppLauncherIconSpec | undefined;
  tileIndex: number;
}

interface PendingIconIntent {
  styleId: string;
  bgMode: AppIconBgMode;
  customBgId: string;
}

function buildIconGridRows(icons: AppLauncherIconSpec[], columns: number): AppIconGridCell[][] {
  const rows: AppIconGridCell[][] = [];
  for (let start = 0; start < icons.length; start += columns) {
    const row: AppIconGridCell[] = [];
    for (let col = 0; col < columns; col++) {
      const idx = start + col;
      if (idx < icons.length) {
        const item = icons[idx];
        row.push({ key: item.id, spec: item, tileIndex: idx });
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
      .animation({ duration: 140, curve: Curve.EaseIn })
  );
}

function heroTextTransition(motion: boolean): TransitionEffect {
  if (!motion) {
    return TransitionEffect.IDENTITY;
  }
  return TransitionEffect.asymmetric(
    TransitionEffect.OPACITY
      .combine(TransitionEffect.translate({ y: 5 }))
      .animation({ curve: SETTLE_SPRING, delay: 35 }),
    TransitionEffect.OPACITY.animation({ duration: 75, curve: Curve.Sharp })
  );
}

function glowWash(hex: string, dark: boolean): string {
  const alpha = dark ? '2D' : '20';
  return `#${alpha}${hex.slice(1)}`;
}

function hexLuma(hex: string): number {
  const value = parseInt(hex.slice(1), 16);
  const r = (value >> 16) & 255;
  const g = (value >> 8) & 255;
  const b = value & 255;
  return 0.299 * r + 0.587 * g + 0.114 * b;
}

// 亮底色块（如奶油黄、薄荷青、琥珀黄）上用深色对勾以保证足够对比度。
function swatchCheckColor(hex: string): string {
  return hexLuma(hex) > 168 ? '#FF181C24' : '#FFFFFFFF';
}

// 深色模式下极暗色块（如石墨黑、午夜黑）的选中外环提亮，避免融进深色卡片。
function swatchRingColor(hex: string, dark: boolean): string {
  return dark && hexLuma(hex) < 56 ? '#CCFFFFFF' : hex;
}

/** 顶部沉浸预览舞台：展示当前「样式 + 背景模式/背景色」，切样式时徽章弹入，切颜色时底色与柔光平滑流转。 */
@ComponentV2
struct AppIconPreviewStage {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require displayStyleId: string;
  @Param @Require displayBgId: string;
  @Param @Require displayMode: AppIconBgMode;
  @Param applying: boolean = false;
  @Param motion: boolean = true;

  private activeBg(): AppIconBgSpec | undefined {
    return appIconBgSpec(this.displayBgId);
  }

  private stageGlowHex(): string {
    return appIconGlowHex(this.displayStyleId, this.displayBgId);
  }

  private backgroundCaption(): ResourceStr {
    const bg = this.activeBg();
    if (bg === undefined) {
      return $r('app.string.theme_app_icon_bg_original_full');
    }
    if (this.displayMode === 'theme') {
      const ui = this.getUIContext();
      return `${uiResourceText(ui, $r('app.string.theme_app_icon_mode_theme'))} · ${uiResourceText(ui, bg.label)}`;
    }
    return bg.label;
  }

  build() {
    Stack({ alignContent: Alignment.Start }) {
      Row()
        .width('100%')
        .height('100%')
        .linearGradient({
          angle: 115,
          colors: [
            [glowWash(this.stageGlowHex(), this.appStyle.isDark), 0],
            [Color.Transparent, 0.72]
          ]
        })
        .animation(this.motion ? { curve: SETTLE_SPRING } : { duration: 0 })

      Row({ space: 16 }) {
        Stack({ alignContent: Alignment.Center }) {
          ForEach(APP_LAUNCHER_ICONS, (spec: AppLauncherIconSpec) => {
            if (this.displayStyleId === spec.id) {
              Column() {
                AppLauncherIconView({
                  styleId: spec.id,
                  bgId: this.displayBgId,
                  iconSide: 72,
                  cornerRadius: 18.5,
                  motion: this.motion,
                  shadowRadius: 18,
                  shadowOffsetY: 6
                })
              }
              .transition(heroIconTransition(this.motion))
            }
          }, (spec: AppLauncherIconSpec): string => spec.id)
        }
        .width(72)
        .height(72)
        .flexShrink(0)

        Column({ space: 6 }) {
          Row({ space: 8 }) {
            Stack({ alignContent: Alignment.Start }) {
              ForEach(APP_LAUNCHER_ICONS, (spec: AppLauncherIconSpec) => {
                if (this.displayStyleId === spec.id) {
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
              }, (spec: AppLauncherIconSpec): string => `label:${spec.id}`)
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

          Row({ space: 7 }) {
            Row()
              .width(8)
              .height(8)
              .borderRadius(4)
              .backgroundColor(this.stageGlowHex())
              .animation(this.motion ? { curve: SETTLE_SPRING } : { duration: 0 })

            Text(this.backgroundCaption())
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(13)
              .lineHeight(18)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_secondary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })

            Text('·')
              .fontSize(13)
              .fontColor($r('sys.color.font_tertiary'))

            Text(appLauncherIconSpec(this.displayStyleId).description)
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(13)
              .lineHeight(18)
              .fontColor($r('sys.color.font_tertiary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .padding({ left: 18, right: 16, top: 16, bottom: 16 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .height(104)
    .borderRadius(SHEET_CARD_RADIUS)
    .backgroundColor(this.appStyle.palette.cardBackground)
    .clip(true)
  }
}

/** 紧凑样式瓷砖（4 列网格）：背景实时跟随当前背景模式（原配/跟随主题/自选）联动。 */
@ComponentV2
struct AppIconStyleTile {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require spec: AppLauncherIconSpec;
  @Param previewBgId: string = '';
  @Param active: boolean = false;
  @Param dimmed: boolean = false;
  @Param motion: boolean = true;
  @Param entered: boolean = true;
  @Param tileIndex: number = 0;
  @Event onPick: (styleId: string) => void = (_styleId: string): void => {};

  build() {
    Column() {
      Stack({ alignContent: Alignment.TopEnd }) {
        Column({ space: 7 }) {
          Column() {
            AppLauncherIconView({
              styleId: this.spec.id,
              bgId: this.previewBgId,
              iconSide: 46,
              cornerRadius: 12,
              motion: this.motion,
              shadowRadius: this.active ? 10 : 5,
              shadowOffsetY: this.active ? 3 : 2,
              shadowColorOverride: this.active ? '' : '#1A000000'
            })
          }
          .scale(this.active ? { x: 1.05, y: 1.05 } : { x: 1, y: 1 })
          .animation(this.motion ? { curve: SETTLE_SPRING } : { duration: 0 })

          Text(this.spec.label)
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(12)
            .lineHeight(16)
            .fontWeight(this.active ? 600 : FontWeight.Medium)
            .fontColor(this.active ? this.appStyle.palette.brand : $r('sys.color.font_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .animation(this.motion ? { curve: SETTLE_SPRING } : { duration: 0 })
        }
        .width('100%')
        .padding({ left: 4, right: 4, top: 12, bottom: 10 })
        .alignItems(HorizontalAlign.Center)

        Stack({ alignContent: Alignment.Center }) {
          SymbolIcon({
            symbol: $r('sys.symbol.checkmark'),
            iconSize: 9,
            iconColor: this.appStyle.palette.onBrand
          })
        }
        .width(16)
        .height(16)
        .borderRadius(8)
        .backgroundColor(this.appStyle.palette.brand)
        .margin({ top: 6, right: 6 })
        .opacity(this.active ? 1 : 0)
        .scale(this.active ? { x: 1, y: 1 } : { x: 0.45, y: 0.45 })
        .animation(this.motion ? { curve: SETTLE_SPRING } : { duration: 0 })
      }
      .width('100%')
      .borderRadius(16)
      .backgroundColor(this.active ? this.appStyle.palette.selectionTonal : this.appStyle.palette.cardBackground)
      .border({
        width: 1.5,
        color: this.active ? this.appStyle.palette.brand : Color.Transparent,
        radius: 16
      })
      .animation(this.motion ? { curve: SETTLE_SPRING } : { duration: 0 })
      .clickEffect(pressEffect(this.motion && !this.dimmed))
      .opacity(this.dimmed ? 0.6 : 1)
      .id(`app-icon-tile-${this.spec.id}`)
      .accessibilityGroup(true)
      .accessibilityText(this.spec.label)
      .accessibilitySelected(this.active)
      .onClick((): void => {
        if (!this.dimmed) {
          this.onPick(this.spec.id);
        }
      })
    }
    .layoutWeight(1)
    .opacity(this.entered ? 1 : 0)
    .translate({ y: this.entered ? 0 : ENTER_OFFSET })
    .animation(this.motion ? { curve: curves.springMotion(0.5, 0.9), delay: 50 + this.tileIndex * TILE_STAGGER_MS } :
      { duration: 0 })
  }
}

/** 单个背景色块：用圆角容器画圆使切换色系时 8 枚同色相圆点原地平滑变色。 */
@ComponentV2
struct AppIconBgSwatch {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require spec: AppIconBgSpec;
  @Param active: boolean = false;
  @Param dimmed: boolean = false;
  @Param motion: boolean = true;
  @Event onPick: (bgId: string) => void = (_bgId: string): void => {};

  build() {
    Stack({ alignContent: Alignment.Center }) {
      Row()
        .width(36)
        .height(36)
        .borderRadius(18)
        .border({
          width: 2,
          color: this.active ? swatchRingColor(this.spec.hex, this.appStyle.isDark) : Color.Transparent,
          radius: 18
        })
        .animation(this.motion ? { curve: SETTLE_SPRING } : { duration: 0 })

      Stack({ alignContent: Alignment.Center }) {
        Row()
          .width(28)
          .height(28)
          .borderRadius(14)
          .backgroundColor(this.spec.hex)
          .border({ width: 0.5, color: this.appStyle.isDark ? '#33FFFFFF' : '#1F000000', radius: 14 })
          .animation(this.motion ? { curve: SETTLE_SPRING } : { duration: 0 })

        Column() {
          SymbolIcon({
            symbol: $r('sys.symbol.checkmark'),
            iconSize: 13,
            iconColor: swatchCheckColor(this.spec.hex)
          })
        }
        .opacity(this.active ? 1 : 0)
        .scale(this.active ? { x: 1, y: 1 } : { x: 0.45, y: 0.45 })
        .animation(this.motion ? { curve: SETTLE_SPRING } : { duration: 0 })
      }
      .width(28)
      .height(28)
      .scale(this.active ? { x: 0.94, y: 0.94 } : { x: 1, y: 1 })
      .animation(this.motion ? { curve: SETTLE_SPRING } : { duration: 0 })
    }
    .width(36)
    .height(36)
    .clickEffect(pressEffect(this.motion && !this.dimmed))
    .opacity(this.dimmed ? 0.6 : 1)
    .id(`app-icon-bg-${this.spec.id}`)
    .accessibilityGroup(true)
    .accessibilityText(this.spec.label)
    .accessibilitySelected(this.active)
    .onClick((): void => {
      if (!this.dimmed) {
        this.onPick(this.spec.id);
      }
    })
  }
}

/** 背景设置卡片：原配 / 跟随主题 / 自选三态独立切换，切到自选时展示 3 色系共 24 色。 */
@ComponentV2
struct AppIconBackgroundCard {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require bgMode: AppIconBgMode;
  @Param @Require activeGroup: AppIconBgGroup;
  @Param @Require customBgId: string;
  @Param @Require themeMatchedBgId: string;
  @Param dimmed: boolean = false;
  @Param motion: boolean = true;
  @Event onModeChange: (mode: AppIconBgMode) => void = (_mode: AppIconBgMode): void => {};
  @Event onGroupChange: (group: AppIconBgGroup) => void = (_group: AppIconBgGroup): void => {};
  @Event onPickCustomBg: (bgId: string) => void = (_bgId: string): void => {};

  private modeIndex(): number {
    const idx = BG_MODE_KEYS.indexOf(this.bgMode);
    return idx >= 0 ? idx : 0;
  }

  private groupSwatches(): AppIconBgSpec[] {
    return appIconBackgroundsInGroup(this.activeGroup);
  }

  private swatchAt(slot: number): AppIconBgSpec {
    const list = this.groupSwatches();
    return list[slot] ?? list[0];
  }

  private matchedBg(): AppIconBgSpec {
    return appIconBgSpec(this.themeMatchedBgId) ?? this.swatchAt(0);
  }

  private currentCustomBg(): AppIconBgSpec | undefined {
    return appIconBgSpec(this.customBgId);
  }

  private modeBadgeText(): ResourceStr {
    if (this.bgMode === 'original') {
      return $r('app.string.theme_app_icon_bg_original_full');
    }
    if (this.bgMode === 'theme') {
      return this.matchedBg().label;
    }
    return this.currentCustomBg()?.label ?? $r('app.string.theme_app_icon_mode_custom');
  }

  build() {
    Column({ space: 12 }) {
      Row({ space: 8 }) {
        Text($r('app.string.theme_app_icon_bg_section'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(15)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
        Text(this.modeBadgeText())
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(13)
          .fontColor($r('sys.color.font_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .textAlign(TextAlign.End)
          .layoutWeight(1)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      CapsuleSeg({
        options: BG_MODE_OPTIONS,
        selectedIndex: this.modeIndex(),
        reduceMotion: !this.motion,
        onSelect: (index: number): void => {
          if (!this.dimmed) {
            const nextMode = BG_MODE_KEYS[index] ?? 'original';
            this.onModeChange(nextMode);
          }
        }
      })

      Column() {
        if (this.bgMode === 'original') {
          Row({ space: 10 }) {
            SymbolIcon({
              symbol: $r('sys.symbol.wand_and_stars'),
              iconSize: 16,
              iconColor: this.appStyle.palette.brand
            })
            Text($r('app.string.theme_app_icon_mode_original_hint'))
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(13)
              .lineHeight(18)
              .fontColor($r('sys.color.font_secondary'))
              .layoutWeight(1)
          }
          .width('100%')
          .padding({ left: 12, right: 12, top: 12, bottom: 12 })
          .borderRadius(12)
          .backgroundColor(this.appStyle.palette.tileBackground)
          .transition(sectionTransition(this.motion))
        } else if (this.bgMode === 'theme') {
          Column({ space: 8 }) {
            Row({ space: 8 }) {
              Row()
                .width(18)
                .height(18)
                .borderRadius(9)
                .backgroundColor(appearanceHex(this.appStyle.seed))
                .border({ width: 0.5, color: this.appStyle.isDark ? '#33FFFFFF' : '#26000000', radius: 9 })
              SymbolIcon({
                symbol: $r('sys.symbol.chevron_right'),
                iconSize: 12,
                iconColor: $r('sys.color.icon_tertiary')
              })
              Row()
                .width(18)
                .height(18)
                .borderRadius(9)
                .backgroundColor(this.matchedBg().hex)
                .border({ width: 0.5, color: this.appStyle.isDark ? '#33FFFFFF' : '#26000000', radius: 9 })
                .animation(this.motion ? { curve: SETTLE_SPRING } : { duration: 0 })
              Text($r('app.string.theme_app_icon_mode_theme_matched',
                uiResourceText(this.getUIContext(), this.matchedBg().label)))
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(13.5)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.font_primary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)

            Text($r('app.string.theme_app_icon_mode_theme_hint'))
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(12.5)
              .lineHeight(17)
              .fontColor($r('sys.color.font_secondary'))
              .width('100%')
          }
          .width('100%')
          .padding({ left: 12, right: 12, top: 10, bottom: 10 })
          .borderRadius(12)
          .backgroundColor(this.appStyle.palette.tileBackground)
          .transition(sectionTransition(this.motion))
        } else {
          Column({ space: 10 }) {
            Row({ space: 6 }) {
              ForEach(APP_ICON_BG_GROUPS, (groupOption: AppIconBgGroupOption) => {
                Row() {
                  Text(groupOption.label)
                    .fontFamily(this.appStyle.fontFamily)
                    .fontSize(12.5)
                    .fontWeight(this.activeGroup === groupOption.id ? 600 : FontWeight.Medium)
                    .fontColor(this.activeGroup === groupOption.id ?
                      this.appStyle.palette.brand : $r('sys.color.font_secondary'))
                }
                .height(28)
                .padding({ left: 12, right: 12 })
                .borderRadius(14)
                .backgroundColor(this.activeGroup === groupOption.id ?
                  this.appStyle.palette.brandSoft : this.appStyle.palette.tileBackground)
                .animation(this.motion ? { curve: SETTLE_SPRING } : { duration: 0 })
                .clickEffect(pressEffect(this.motion))
                .id(`app-icon-group-${groupOption.id}`)
                .accessibilitySelected(this.activeGroup === groupOption.id)
                .onClick((): void => {
                  if (this.activeGroup !== groupOption.id) {
                    this.onGroupChange(groupOption.id);
                  }
                })
              }, (groupOption: AppIconBgGroupOption): string => groupOption.id)
            }
            .width('100%')

            Row() {
              ForEach(SWATCH_SLOTS, (slot: number) => {
                AppIconBgSwatch({
                  spec: this.swatchAt(slot),
                  active: this.customBgId === this.swatchAt(slot).id,
                  dimmed: this.dimmed,
                  motion: this.motion,
                  onPick: (bgId: string): void => this.onPickCustomBg(bgId)
                })
              }, (slot: number): string => `swatch-slot:${slot}`)
            }
            .width('100%')
            .justifyContent(FlexAlign.SpaceBetween)
            .padding({ top: 2, bottom: 2 })
          }
          .width('100%')
          .transition(sectionTransition(this.motion))
        }
      }
      .width('100%')
      .constraintSize({ minHeight: 80 })
      .justifyContent(FlexAlign.Center)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding({ left: 16, right: 16, top: 14, bottom: 14 })
    .borderRadius(SHEET_CARD_RADIUS)
    .backgroundColor(this.appStyle.palette.cardBackground)
  }
}

/**
 * 应用图标切换抽屉：顶部沉浸预览舞台 + 7 款样式 4 列网格 + 原配 / 跟随主题 / 自选三态背景设置。
 */
@ComponentV2
export struct AppIconSheet {
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private launcherIcon: AppLauncherIconState = appLauncherIcon;
  @Param reduceMotion: boolean = false;
  @Event onClose: () => void = (): void => {};
  @Local private entered: boolean = false;
  @Local private activeGroup: AppIconBgGroup = 'classic';
  @Local private pendingIntent: PendingIconIntent | undefined = undefined;
  private mounted: boolean = false;
  private pickGeneration: number = 0;

  private motionEnabled(): boolean {
    return !this.reduceMotion;
  }

  private currentThemeSnapshot(): AppIconThemeSnapshot {
    return {
      seed: this.appStyle.seed,
      dark: this.appStyle.isDark,
      pureBlack: this.appStyle.isDark && this.appStyle.config.pureBlack,
      style: this.appStyle.config.style
    };
  }

  private themeMatchedBgId(): string {
    return matchThemeIconBg(this.currentThemeSnapshot());
  }

  private shownStyleId(): string {
    return this.pendingIntent !== undefined ? this.pendingIntent.styleId : this.launcherIcon.styleId;
  }

  private shownBgMode(): AppIconBgMode {
    return this.pendingIntent !== undefined ? this.pendingIntent.bgMode : this.launcherIcon.bgMode;
  }

  private shownCustomBgId(): string {
    return this.pendingIntent !== undefined ? this.pendingIntent.customBgId : this.launcherIcon.customBgId;
  }

  private shownBgId(): string {
    const mode = this.shownBgMode();
    if (mode === 'original') {
      return '';
    }
    if (mode === 'theme') {
      return this.themeMatchedBgId();
    }
    return this.shownCustomBgId();
  }

  aboutToAppear(): void {
    this.mounted = true;
    this.entered = !this.motionEnabled();
    const initialBg = appIconBgSpec(this.launcherIcon.customBgId);
    if (initialBg !== undefined) {
      this.activeGroup = initialBg.group;
    }
    this.launcherIcon.refresh().then((): void => {
      if (!this.mounted || this.pendingIntent !== undefined) {
        return;
      }
      const syncedBg = appIconBgSpec(this.launcherIcon.customBgId);
      if (syncedBg !== undefined) {
        this.activeGroup = syncedBg.group;
      }
    }).catch((): void => {});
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

  private summaryText(styleId: string, mode: AppIconBgMode, resolvedBgId: string): string {
    const ui = this.getUIContext();
    const styleName = uiResourceText(ui, appLauncherIconSpec(styleId).label);
    if (mode === 'original') {
      return styleName;
    }
    const bg = appIconBgSpec(resolvedBgId);
    if (bg === undefined) {
      return styleName;
    }
    if (mode === 'theme') {
      return `${styleName} · ${uiResourceText(ui, $r('app.string.theme_app_icon_mode_theme'))}`;
    }
    return `${styleName} · ${uiResourceText(ui, bg.label)}`;
  }

  private async commitIntent(nextStyleId: string, nextMode: AppIconBgMode, nextCustomBgId: string): Promise<void> {
    if (!this.launcherIcon.supported) {
      this.showToast($r('app.string.theme_app_icon_unsupported'));
      return;
    }
    const theme = this.currentThemeSnapshot();
    const resolvedBg = nextMode === 'original' ? '' :
      (nextMode === 'theme' ? matchThemeIconBg(theme) : nextCustomBgId);
    const targetName = composeAlternateIconName(nextStyleId, resolvedBg);
    const shownName = composeAlternateIconName(this.shownStyleId(), this.shownBgId());
    if (targetName === shownName && nextMode === this.shownBgMode() && nextCustomBgId === this.shownCustomBgId()) {
      return;
    }
    const generation = ++this.pickGeneration;
    const applyLocal = (): void => {
      this.pendingIntent = { styleId: nextStyleId, bgMode: nextMode, customBgId: nextCustomBgId };
    };
    if (this.motionEnabled() && nextMode !== this.shownBgMode()) {
      this.getUIContext().animateTo({ curve: SETTLE_SPRING }, applyLocal);
    } else {
      applyLocal();
    }
    const result: AppLauncherIconSwitchResult =
      await this.launcherIcon.applySelection(nextStyleId, nextMode, theme, nextCustomBgId);
    if (!this.mounted || generation !== this.pickGeneration) {
      return;
    }
    this.pendingIntent = undefined;
    if (result === 'ok') {
      this.showToast($r('app.string.theme_app_icon_switched', this.summaryText(nextStyleId, nextMode, resolvedBg)));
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
          closable: !this.launcherIcon.switching,
          onClose: (): void => this.onClose()
        })

        Column() {
          AppIconPreviewStage({
            displayStyleId: this.shownStyleId(),
            displayBgId: this.shownBgId(),
            displayMode: this.shownBgMode(),
            applying: this.launcherIcon.switching,
            motion: this.motionEnabled()
          })
        }
        .width('100%')
        .opacity(this.entered ? 1 : 0)
        .translate({ y: this.entered ? 0 : ENTER_OFFSET })
        .animation(enterMotion(this.motionEnabled(), 0))

        Column({ space: 8 }) {
          ForEach(ICON_ROWS, (rowCells: AppIconGridCell[], rowIndex: number) => {
            Row({ space: 8 }) {
              ForEach(rowCells, (cell: AppIconGridCell) => {
                if (cell.spec !== undefined) {
                  AppIconStyleTile({
                    spec: cell.spec,
                    previewBgId: this.shownBgId(),
                    active: this.shownStyleId() === cell.spec.id,
                    dimmed: !this.launcherIcon.supported,
                    motion: this.motionEnabled(),
                    entered: this.entered,
                    tileIndex: cell.tileIndex,
                    onPick: (styleId: string): void => {
                      this.commitIntent(styleId, this.shownBgMode(), this.shownCustomBgId()).catch((): void => {});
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

        Column() {
          AppIconBackgroundCard({
            bgMode: this.shownBgMode(),
            activeGroup: this.activeGroup,
            customBgId: this.shownCustomBgId(),
            themeMatchedBgId: this.themeMatchedBgId(),
            dimmed: !this.launcherIcon.supported,
            motion: this.motionEnabled(),
            onModeChange: (mode: AppIconBgMode): void => {
              if (mode === 'custom') {
                const bg = appIconBgSpec(this.shownCustomBgId());
                if (bg !== undefined) {
                  this.activeGroup = bg.group;
                }
              }
              this.commitIntent(this.shownStyleId(), mode, this.shownCustomBgId()).catch((): void => {});
            },
            onGroupChange: (group: AppIconBgGroup): void => {
              this.activeGroup = group;
            },
            onPickCustomBg: (bgId: string): void => {
              this.commitIntent(this.shownStyleId(), 'custom', bgId).catch((): void => {});
            }
          })
        }
        .width('100%')
        .opacity(this.entered ? 1 : 0)
        .translate({ y: this.entered ? 0 : ENTER_OFFSET })
        .animation(enterMotion(this.motionEnabled(), 3))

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
