import { adaptiveSheet } from '../../components/WindowInsets';
import { AppearanceColorStyle, appearanceHex } from '../../components/AppearancePalette';
import {
  AppearanceGlass, AppearanceMode, AppearanceMotion, AppearanceSettings, AppearanceState, appAppearance
} from '../../components/AppearanceState';
import { AppIcon } from '../../components/AppIcon';
import { AppLauncherIconState, THEME_PRESET_SEEDS, appLauncherIcon } from '../../components/AppLauncherIcon';
import { AppLauncherIconView } from '../../components/AppLauncherIconView';
import { CapsuleSeg, CapsuleSegOption } from '../../components/CapsuleSeg';
import { DestinationTitle } from '../../components/DestinationTitle';
import { ScrollDestination } from '../../components/ScrollDestination';
import { uiResourceText } from '../../components/ResourceText';
import { PAGE_GUTTER } from '../../components/Theme';
import { AppIconSheet } from './AppIconSheet';
import { SettingsSection } from './SettingsSection';
import { ThemeColorSheet } from './ThemeColorSheet';
import { ThemeFonts } from './ThemeFonts';
import { SymbolIcon } from '../../components/SymbolIcon';

// 8 个预设主题色与经典 8 色图标背景 1:1 对应：蓝、青、绿、紫、粉、红、黄、石墨黑。
const THEME_SEEDS: number[] = THEME_PRESET_SEEDS;

function themeSeedLuma(seed: number): number {
  const r = (seed >>> 16) & 0xFF;
  const g = (seed >>> 8) & 0xFF;
  const b = seed & 0xFF;
  return 0.299 * r + 0.587 * g + 0.114 * b;
}

function themeSwatchCheckColor(seed: number): string {
  return themeSeedLuma(seed) > 168 ? '#FF181C24' : '#FFFFFFFF';
}

function themeSwatchRingColor(seed: number, dark: boolean): ResourceColor {
  return dark && themeSeedLuma(seed) < 56 ? '#CCFFFFFF' : seed;
}

const MODE_OPTIONS: CapsuleSegOption[] = [
  { key: 'system', label: $r('app.string.theme_system') },
  { key: 'light', label: $r('app.string.theme_light') },
  { key: 'dark', label: $r('app.string.theme_dark') }
];

const DARK_BG_OPTIONS: CapsuleSegOption[] = [
  { key: 'standard', label: $r('app.string.theme_standard') },
  { key: 'pureBlack', label: $r('app.string.theme_pure_black') }
];

const STYLE_OPTIONS: CapsuleSegOption[] = [
  { key: 'vivid', label: $r('app.string.theme_vivid') },
  { key: 'tinted', label: $r('app.string.theme_tinted') },
  { key: 'soft', label: $r('app.string.theme_soft') },
  { key: 'monochrome', label: $r('app.string.theme_monochrome') }
];

const STYLE_KEYS: AppearanceColorStyle[] = ['vivid', 'tinted', 'soft', 'monochrome'];

const NAV_OPTIONS: CapsuleSegOption[] = [
  { key: 'floating', label: $r('app.string.theme_floating') },
  { key: 'docked', label: $r('app.string.theme_docked') }
];

const MOTION_OPTIONS: CapsuleSegOption[] = [
  { key: 'slide', label: $r('app.string.theme_slide') },
  { key: 'fade', label: $r('app.string.theme_fade') }
];

interface IconSetOption {
  key: string;
  label: Resource;
}

// 设置里可选的图标集。
const ICON_SETS: IconSetOption[] = [
  { key: 'bold', label: $r('app.string.icon_set_bold') },
  { key: 'line', label: $r('app.string.icon_set_line') },
  { key: 'solid', label: $r('app.string.icon_set_solid') },
  { key: 'glass', label: $r('app.string.icon_set_glass') },
  { key: 'flow', label: $r('app.string.icon_set_flow') },
  { key: 'sticker', label: $r('app.string.icon_set_sticker') }
];

const ICON_SAMPLES: string[] = ['dashboard', 'proxies', 'profiles', 'tools', 'search'];

const SCALE_OPTIONS: CapsuleSegOption[] = [
  { key: 'small', label: $r('app.string.theme_scale_small') },
  { key: 'standard', label: $r('app.string.theme_standard') },
  { key: 'large', label: $r('app.string.theme_scale_large') }
];

const GLASS_OPTIONS: CapsuleSegOption[] = [
  { key: 'none', label: $r('app.string.theme_none') },
  { key: 'standard', label: $r('app.string.theme_standard') },
  { key: 'ultra', label: $r('app.string.theme_ultra') }
];

const GLASS_KEYS: AppearanceGlass[] = ['none', 'standard', 'ultra'];

// 分段行：选中项由自己从外观设置里读，设置一变就刷新；
// 之前由父级把下标传进来，设置保存后下标不更新，界面看起来像没点中。
@ComponentV2
struct ThemeSegRow {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param label: Resource = $r('app.string.theme_mode');
  @Param options: CapsuleSegOption[] = [];
  // mode / darkBg / style / scale / nav / motion / glass
  @Param field: string = 'mode';
  @Param reduceMotion: boolean = true;
  @Event onSelect: (idx: number) => void = () => {};

  private selectedIndex(): number {
    const config = this.appStyle.config;
    switch (this.field) {
      case 'mode': return config.mode === 'light' ? 1 : (config.mode === 'dark' ? 2 : 0);
      case 'darkBg': return config.pureBlack ? 1 : 0;
      case 'style': return Math.max(0, STYLE_KEYS.indexOf(config.style));
      case 'scale': {
        const scale = Math.min(1.75, config.customScale ? config.scale : this.appStyle.systemScale);
        return scale <= 0.92 ? 0 : (scale >= 1.1 ? 2 : 1);
      }
      case 'nav': return this.appStyle.floating ? 0 : 1;
      case 'motion': return this.appStyle.motion === 'fade' ? 1 : 0;
      default: {
        const index = GLASS_KEYS.indexOf(this.appStyle.glass);
        return index >= 0 ? index : 1;
      }
    }
  }

  build() {
    Column({ space: 10 }) {
      Text(this.label)
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.font_primary'))
        .width('100%')
      CapsuleSeg({
        options: this.options,
        selectedIndex: this.selectedIndex(),
        reduceMotion: this.reduceMotion,
        onSelect: (idx: number): void => this.onSelect(idx)
      })
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 14, bottom: 14 })
  }
}

@ComponentV2
export struct ThemePage {
  @Param reduceMotion: boolean = true;
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private launcherIcon: AppLauncherIconState = appLauncherIcon;
  @Local private fontsOpen: boolean = false;
  @Local private iconsOpen: boolean = false;
  @Local private appIconOpen: boolean = false;
  @Local private customOpen: boolean = false;
  private shown: boolean = false;

  @Computed
  get displayedScale(): number {
    const scale = this.appStyle.config.customScale ? this.appStyle.config.scale : this.appStyle.systemScale;
    return Math.min(1.75, scale);
  }

  // 文字大小三档：按当前生效的缩放归到小 / 标准 / 大。
  private async change(update: (config: AppearanceSettings) => void): Promise<void> {
    try {
      await this.appStyle.save(update);
    } catch (_error) {
      if (this.shown) {
        this.getUIContext().getPromptAction().showToast({ message: $r('app.string.theme_save_failed') });
      }
    }
  }

  private selectScale(index: number): void {
    const preset = index === 0 ? 0.85 : (index === 2 ? 1.15 : 1.0);
    this.change((config: AppearanceSettings): void => {
      config.customScale = true;
      config.scale = preset;
    });
  }

  @Builder
  HeaderTitle() {
    DestinationTitle({ titleText: $r('app.string.tools_theme') })
  }

  @Builder
  Rule() {
    Divider().color(this.appStyle.palette.divider).margin({ left: 16, right: 16 })
  }

  // 预览卡：主题色方块、一句示例文字和两根进度条，字号跟着文字大小走。
  @Builder
  PreviewCard() {
    Row({ space: 12 }) {
      Column()
        .width(44)
        .height(44)
        .borderRadius(12)
        .backgroundColor(this.appStyle.palette.brand)
      Column({ space: 6 }) {
        Text($r('app.string.theme_text_sample'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(`${16 * this.displayedScale}vp`)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Row({ space: 6 }) {
          Column().width(64).height(4).borderRadius(2).backgroundColor(this.appStyle.palette.brand)
          Column().width(40).height(4).borderRadius(2).backgroundColor(this.appStyle.palette.track)
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .padding(16)
    .backgroundColor(this.appStyle.palette.cardBackground)
    .borderRadius(16)
  }

  @Builder
  SegmentRow(label: Resource, options: CapsuleSegOption[], field: string, onSelect: (idx: number) => void) {
    ThemeSegRow({ label: label, options: options, field: field, reduceMotion: this.reduceMotion, onSelect: onSelect })
  }

  @Builder
  AppearanceRows() {
    this.SegmentRow($r('app.string.theme_mode'), MODE_OPTIONS, 'mode', (index: number): void => {
      const modes: AppearanceMode[] = ['system', 'light', 'dark'];
      this.change((config: AppearanceSettings): void => { config.mode = modes[index] ?? 'system'; });
    })
    this.Rule()
    this.SegmentRow($r('app.string.theme_pure_black_mode'), DARK_BG_OPTIONS, 'darkBg',
      (index: number): void => {
        this.change((config: AppearanceSettings): void => { config.pureBlack = index === 1; });
      })
  }

  // 跟随系统（seed 为 0）时，系统蓝那一格视为选中。
  private swatchOn(seed: number): boolean {
    const current = this.appStyle.config.seed;
    return current === seed || (current === 0 && seed === THEME_SEEDS[0]);
  }

  // 当前主题色不是八个预设（也不是跟随系统）时，就是自定义色。
  private customSeed(): number {
    const current = this.appStyle.config.seed;
    return current !== 0 && !THEME_SEEDS.includes(current) ? current : 0;
  }

  // 标题栏右侧的自定义取色胶囊：未选过显示彩虹圆环 +「自定义」，选过后显示色点 + HEX。
  @Builder
  CustomSwatch() {
    Row({ space: 6 }) {
      if (this.customSeed() !== 0) {
        Row()
          .width(14)
          .height(14)
          .borderRadius(7)
          .backgroundColor(this.customSeed())
          .border({ width: 0.5, color: '#26000000', radius: 7 })
      } else {
        Stack() {
          Column().width(15).height(15).borderRadius(7.5)
            .sweepGradient({ center: [7.5, 7.5], start: 0, end: 360, colors: [['#FFFF5A5A', 0], ['#FFFFB84D', 0.16], ['#FFF5E24A', 0.32],
              ['#FF5ED38A', 0.5], ['#FF4DB8F0', 0.66], ['#FF7B6BF0', 0.82], ['#FFE872D8', 0.92], ['#FFFF5A5A', 1]] })
          Row().width(7).height(7).borderRadius(3.5).backgroundColor(this.appStyle.palette.tileBackground)
        }
        .width(15)
        .height(15)
      }
      Text(this.customSeed() !== 0 ? appearanceHex(this.customSeed()) : $r('app.string.theme_custom'))
        .fontFamily(this.customSeed() !== 0 ? 'monospace' : this.appStyle.fontFamily)
        .fontSize(12.5)
        .fontWeight(this.customSeed() !== 0 ? 600 : FontWeight.Medium)
        .fontColor(this.customSeed() !== 0 ? this.appStyle.palette.brand : $r('sys.color.font_secondary'))
    }
    .height(28)
    .padding({ left: 9, right: 10 })
    .borderRadius(14)
    .backgroundColor(this.customSeed() !== 0 ?
      this.appStyle.palette.brandSoft : this.appStyle.palette.tileBackground)
    .border({
      width: 1,
      color: this.customSeed() !== 0 ? this.appStyle.palette.brand : Color.Transparent,
      radius: 14
    })
    .id('theme-swatch-custom')
    .accessibilityText($r('app.string.theme_custom_color'))
    .accessibilitySelected(this.customSeed() !== 0)
    .onClick((): void => { this.customOpen = true; })
    .bindSheet($$this.customOpen, this.CustomColorSheet, adaptiveSheet({
      scrollSizeMode: ScrollSizeMode.CONTINUOUS,
      height: SheetSize.FIT_CONTENT,
      showClose: false,
      title: { title: $r('app.string.theme_custom_color') },
      systemMaterial: this.appStyle.sheetMaterial(),
      backgroundColor: this.appStyle.palette.pageBackground
    }))
  }

  @Builder
  CustomColorSheet() {
    ThemeColorSheet({
      seed: this.customSeed() !== 0 ? this.customSeed() : (this.appStyle.config.seed || THEME_SEEDS[0]),
      onApply: (seed: number): void => {
        this.change((config: AppearanceSettings): void => { config.seed = seed; });
        this.customOpen = false;
      }
    })
  }

  @Builder
  Swatch(seed: number) {
    Stack({ alignContent: Alignment.Center }) {
      Row()
        .width(36)
        .height(36)
        .borderRadius(18)
        .border({
          width: 2,
          color: this.swatchOn(seed) ? themeSwatchRingColor(seed, this.appStyle.isDark) : Color.Transparent,
          radius: 18
        })
      Stack({ alignContent: Alignment.Center }) {
        Row()
          .width(28)
          .height(28)
          .borderRadius(14)
          .backgroundColor(seed)
          .border({ width: 0.5, color: this.appStyle.isDark ? '#33FFFFFF' : '#1F000000', radius: 14 })
        Column() {
          SymbolIcon({
            symbol: $r('sys.symbol.checkmark'),
            iconSize: 13,
            iconColor: themeSwatchCheckColor(seed)
          })
        }
        .opacity(this.swatchOn(seed) ? 1 : 0)
        .scale(this.swatchOn(seed) ? { x: 1, y: 1 } : { x: 0.45, y: 0.45 })
      }
      .width(28)
      .height(28)
      .scale(this.swatchOn(seed) ? { x: 0.94, y: 0.94 } : { x: 1, y: 1 })
    }
    .width(36)
    .height(36)
    .id(`theme-swatch-${appearanceHex(seed).slice(1)}`)
    .accessibilityText(appearanceHex(seed))
    .accessibilitySelected(this.swatchOn(seed))
    .animation(this.reduceMotion ? { duration: 0 } : { duration: 200, curve: Curve.EaseOut })
    .onClick((): void => { this.change((config: AppearanceSettings): void => { config.seed = seed; }); })
  }

  @Builder
  ColorRows() {
    Column({ space: 12 }) {
      Row({ space: 8 }) {
        Text($r('app.string.theme_color'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)
        this.CustomSwatch()
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Row() {
        ForEach(THEME_SEEDS, (seed: number) => {
          this.Swatch(seed)
        }, (seed: number): string => `${seed}`)
      }
      .width('100%')
      .justifyContent(FlexAlign.SpaceBetween)
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .padding({ left: 16, right: 16, top: 14, bottom: 14 })

    this.Rule()
    this.SegmentRow($r('app.string.theme_color_style'), STYLE_OPTIONS, 'style', (index: number): void => {
      const style = STYLE_KEYS[index] ?? 'vivid';
      this.change((config: AppearanceSettings): void => { config.style = style; });
    })
  }

  @Builder
  TypographyRows() {
    Row({ space: 12 }) {
      Text($r('app.string.theme_font'))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(16)
        .fontColor($r('sys.color.font_primary'))
        .layoutWeight(1)
      Text(this.appStyle.fontFamily || $r('app.string.theme_default'))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(14)
        .fontColor($r('sys.color.font_secondary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      SymbolIcon({ symbol: $r('sys.symbol.chevron_right'), iconSize: 14, iconColor: $r('sys.color.icon_secondary') })
    }
    .width('100%')
    .height(56)
    .padding({ left: 16, right: 16 })
    .id('theme-font-open')
    .onClick((): void => { this.fontsOpen = true; })

    this.Rule()
    this.SegmentRow($r('app.string.theme_text_scale'), SCALE_OPTIONS, 'scale',
      (index: number): void => { this.selectScale(index); })
  }

  private iconSetLabel(): Resource {
    const found = ICON_SETS.find((option: IconSetOption): boolean => option.key === this.appStyle.config.iconSet);
    return (found ?? ICON_SETS[0]).label;
  }

  private launcherIconSummary(): ResourceStr {
    const ui = this.getUIContext();
    const styleName = uiResourceText(ui, this.launcherIcon.currentSpec.label);
    if (this.launcherIcon.bgMode === 'theme') {
      return `${styleName} · ${uiResourceText(ui, $r('app.string.theme_app_icon_mode_theme'))}`;
    }
    const bg = this.launcherIcon.currentBg;
    if (bg === undefined) {
      return this.launcherIcon.currentSpec.label;
    }
    return `${styleName} · ${uiResourceText(ui, bg.label)}`;
  }

  @Builder
  InterfaceRows() {
    Row({ space: 10 }) {
      Text($r('app.string.theme_app_icon'))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(16)
        .fontColor($r('sys.color.font_primary'))
        .layoutWeight(1)
      AppLauncherIconView({
        styleId: this.launcherIcon.styleId,
        bgId: this.launcherIcon.bgId,
        iconSide: 26,
        cornerRadius: 7,
        motion: !this.reduceMotion,
        shadowRadius: 6,
        shadowOffsetY: 2
      })
      Text(this.launcherIconSummary())
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(14)
        .fontColor($r('sys.color.font_secondary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .constraintSize({ maxWidth: 160 })
      AppIcon({ name: 'forward', iconSize: 18, iconColor: $r('sys.color.icon_secondary') })
    }
    .width('100%')
    .height(56)
    .padding({ left: 16, right: 16 })
    .id('theme-app-icon-open')
    .onClick((): void => { this.appIconOpen = true; })
    .bindSheet($$this.appIconOpen, this.LauncherIconSheet, adaptiveSheet({
      scrollSizeMode: ScrollSizeMode.CONTINUOUS,
      height: SheetSize.FIT_CONTENT,
      showClose: false,
      systemMaterial: this.appStyle.sheetMaterial(),
      backgroundColor: this.appStyle.palette.pageBackground,
      onWillDismiss: (action: DismissSheetAction): void => {
        if (!this.launcherIcon.switching) {
          action.dismiss();
        }
      }
    }))
    this.Rule()
    Row({ space: 12 }) {
      Text($r('app.string.theme_icon_set'))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(16)
        .fontColor($r('sys.color.font_primary'))
        .layoutWeight(1)
      Text(this.iconSetLabel())
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(14)
        .fontColor($r('sys.color.font_secondary'))
      AppIcon({ name: 'forward', iconSize: 18, iconColor: $r('sys.color.icon_secondary') })
    }
    .width('100%')
    .height(56)
    .padding({ left: 16, right: 16 })
    .id('theme-icon-set-open')
    .onClick((): void => { this.iconsOpen = true; })
    this.Rule()
    this.SegmentRow($r('app.string.theme_navigation'), NAV_OPTIONS, 'nav',
      (index: number): void => {
        this.change((config: AppearanceSettings): void => { config.floating = index === 0; });
      })
    // 连接按钮是悬浮栏旁边的圆形开关键，只有悬浮导航栏才有。
    if (this.appStyle.floating) {
      this.Rule()
      Row({ space: 12 }) {
        Text($r('app.string.theme_run_button'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(16)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.appStyle.runButton })
          .accessibilityText($r('app.string.theme_run_button'))
          .selectedColor(this.appStyle.palette.brand)
          .onChange((isOn: boolean): void => {
            this.change((config: AppearanceSettings): void => { config.runButton = isOn; });
          })
      }
      .width('100%')
      .constraintSize({ minHeight: 56 })
      .padding({ left: 16, right: 16 })
    }
    this.Rule()
    this.SegmentRow($r('app.string.theme_tab_motion'), MOTION_OPTIONS, 'motion',
      (index: number): void => {
        const motion: AppearanceMotion = index === 1 ? 'fade' : 'slide';
        this.change((config: AppearanceSettings): void => { config.motion = motion; });
      })
    this.Rule()
    this.SegmentRow($r('app.string.theme_glass'), GLASS_OPTIONS, 'glass',
      (index: number): void => {
        const glass: AppearanceGlass = GLASS_KEYS[index] ?? 'standard';
        this.change((config: AppearanceSettings): void => { config.glass = glass; });
      })
  }

  // 图标风格抽屉：每行一套，右边是这套的四个页签图标和搜索图标。
  @Builder
  IconSetSheet() {
    Column() {
      ForEach(ICON_SETS, (option: IconSetOption, index: number) => {
        if (index > 0) { this.Rule() }
        Row({ space: 12 }) {
          Text(option.label)
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(16)
            .fontColor(this.appStyle.config.iconSet === option.key ? this.appStyle.palette.brand : $r('sys.color.font_primary'))
            .layoutWeight(1)
          ForEach(ICON_SAMPLES, (name: string) => {
            AppIcon({ name: name, iconSize: 24, iconSet: option.key, iconColor: $r('sys.color.icon_primary') })
          }, (name: string): string => `${option.key}:${name}`)
        }
        .width('100%')
        .height(60)
        .padding({ left: 16, right: 16 })
        .backgroundColor(this.appStyle.config.iconSet === option.key ? this.appStyle.palette.selectionTonal : Color.Transparent)
        .onClick((): void => {
          this.change((config: AppearanceSettings): void => { config.iconSet = option.key; });
          this.iconsOpen = false;
        })
      }, (option: IconSetOption): string => option.key)
    }
    .width('100%')
    .padding({ bottom: 24 })
  }

  @Builder
  LauncherIconSheet() {
    AppIconSheet({
      reduceMotion: this.reduceMotion,
      onClose: (): void => {
        if (!this.launcherIcon.switching) {
          this.appIconOpen = false;
        }
      }
    })
  }

  @Builder
  FontSheet() {
    ThemeFonts({ onChoose: (family: string): void => {
      this.change((config: AppearanceSettings): void => { config.font = family; });
    } })
  }

  build() {
    ScrollDestination({
      heading: (): void => this.HeaderTitle(),
      pageShown: (): void => { this.shown = true; },
      pageHidden: (): void => { this.shown = false; }
    }) {
      Scroll() {
        Column({ space: 16 }) {
          this.PreviewCard()
          SettingsSection({
            heading: $r('app.string.theme_section_appearance'),
            rows: (): void => this.AppearanceRows()
          })
          SettingsSection({
            heading: $r('app.string.theme_section_color'),
            rows: (): void => this.ColorRows()
          })
          SettingsSection({
            heading: $r('app.string.theme_section_text'),
            rows: (): void => this.TypographyRows()
          })
          SettingsSection({
            heading: $r('app.string.theme_section_interface'),
            footer: this.appStyle.floating ? $r('app.string.theme_run_button_hint') : '',
            rows: (): void => this.InterfaceRows()
          })
        }
        .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 16, bottom: 32 })
        .width('100%')
        .bindSheet($$this.iconsOpen, this.IconSetSheet, adaptiveSheet({
          scrollSizeMode: ScrollSizeMode.CONTINUOUS,
          height: SheetSize.FIT_CONTENT,
          showClose: false,
          title: { title: $r('app.string.theme_icon_set') },
          systemMaterial: this.appStyle.sheetMaterial(),
          backgroundColor: this.appStyle.palette.pageBackground
        }))

      }
      .width('100%')
      .height('100%')
      .align(Alignment.Top)
      .scrollBar(BarState.Off)
      .clipContent(ContentClipMode.SAFE_AREA)
      .bindSheet($$this.fontsOpen, this.FontSheet, adaptiveSheet({
        scrollSizeMode: ScrollSizeMode.CONTINUOUS,
        height: SheetSize.LARGE,
        showClose: true,
        title: { title: $r('app.string.theme_font') },
        systemMaterial: this.appStyle.sheetMaterial(),
        backgroundColor: this.appStyle.palette.pageBackground
      }))
    }
  }
}
