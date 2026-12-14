import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { GeneralSettingsState, generalSettingsState } from '../../client/GeneralSettings';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { CapsuleSeg, CapsuleSegOption } from '../../components/CapsuleSeg';
import { DestinationTitle } from '../../components/DestinationTitle';
import { uiResourceText } from '../../components/ResourceText';
import { ScrollDestination } from '../../components/ScrollDestination';
import { PAGE_GUTTER } from '../../components/Theme';
import { sheetKeyboardBottom, WindowInsets, windowInsets } from '../../components/WindowInsets';
import {
  compactGeneralCoreOverrides, DEFAULT_GENERAL_TEST_URL, GeneralCoreOverrides, GeneralSettings,
  generalTestUrl, validGeneralTestUrl, validGeneralUserAgent
} from '../../shared/GeneralSettings';
import { USER_AGENT } from '../../shared/profiles/Download';
import { SettingsSection } from './SettingsSection';
import { SymbolIcon } from '../../components/SymbolIcon';

const PREF_VERIFY_SUB_TLS = 'verifySubTls';
const PREF_SUB_AUTO_UPDATE = 'subAutoUpdateMinutes';

const TIMEOUT_VALUES: number[] = [3000, 5000, 10000];
const TIMEOUT_OPTIONS: CapsuleSegOption[] = [
  { key: '3000', label: $r('app.string.speed_timeout_3s') },
  { key: '5000', label: $r('app.string.speed_timeout_5s') },
  { key: '10000', label: $r('app.string.speed_timeout_10s') }
];

const AUTO_UPDATE_VALUES: number[] = [0, 360, 720, 1440];
const AUTO_UPDATE_OPTIONS: CapsuleSegOption[] = [
  { key: '0', label: $r('app.string.speed_sub_off') },
  { key: '360', label: $r('app.string.speed_sub_6h') },
  { key: '720', label: $r('app.string.speed_sub_12h') },
  { key: '1440', label: $r('app.string.speed_sub_daily') }
];

const SPEED_SHEET_INPUT_ID = 'speed-subscription-sheet-input';

interface SpeedTestUrlPreset {
  readonly key: string;
  readonly label: string;
  readonly url: string;
}

const TEST_URL_PRESETS: SpeedTestUrlPreset[] = [
  { key: 'gstatic', label: 'gstatic', url: DEFAULT_GENERAL_TEST_URL },
  { key: 'cloudflare', label: 'Cloudflare', url: 'https://cp.cloudflare.com/generate_204' },
  { key: 'google', label: 'Google', url: 'https://www.google.com/generate_204' }
];

type SpeedSheetKind = 'none' | 'testUrl' | 'userAgent';

function cloneGeneralForSpeed(source: GeneralSettings): GeneralSettings {
  let overrides: GeneralCoreOverrides | undefined = undefined;
  if (source.coreOverrides !== undefined) {
    overrides = {};
    if (source.coreOverrides.testUrl !== undefined) { overrides.testUrl = source.coreOverrides.testUrl; }
    if (source.coreOverrides.unifiedDelay !== undefined) { overrides.unifiedDelay = source.coreOverrides.unifiedDelay; }
    if (source.coreOverrides.tcpConcurrent !== undefined) { overrides.tcpConcurrent = source.coreOverrides.tcpConcurrent; }
    if (source.coreOverrides.ipv6 !== undefined) { overrides.ipv6 = source.coreOverrides.ipv6; }
    if (source.coreOverrides.geodataLoader !== undefined) { overrides.geodataLoader = source.coreOverrides.geodataLoader; }
  }
  return {
    revision: source.revision,
    ports: source.ports,
    authentication: source.authentication,
    controllerSecret: source.controllerSecret,
    controllerFromProfile: source.controllerFromProfile,
    userAgent: source.userAgent,
    userAgents: source.userAgents !== undefined ? source.userAgents.slice() : undefined,
    appendSystemDns: source.appendSystemDns,
    hosts: source.hosts,
    delayTimeout: source.delayTimeout,
    closeConnections: source.closeConnections,
    logLevel: source.logLevel,
    captureLogs: source.captureLogs,
    redactLogs: source.redactLogs,
    coreOverrides: overrides
  };
}

// 测速与订阅设置页：集中管理测速链接、超时、统一延迟、切换断连以及订阅 UA、TLS 校验与默认更新频率。
@ComponentV2
export struct SpeedSubscriptionPage {
  @Param foreground: boolean = true;
  @Param reduceMotion: boolean = false;
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private insets: WindowInsets = windowInsets();
  @Local private general: GeneralSettingsState = generalSettingsState;
  @Local private saving: boolean = false;
  @Local private verifyTls: boolean = true;
  @Local private autoUpdateMinutes: number = 1440;
  @Local private sheetOpen: boolean = false;
  @Local private sheetKind: SpeedSheetKind = 'none';
  @Local private draftText: string = '';
  @Local private sheetError: ResourceStr = '';
  private shown: boolean = false;
  private prefs?: preferences.Preferences;

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private toast(message: ResourceStr): void {
    if (this.shown && this.foreground) {
      this.getUIContext().getPromptAction().showToast({ message: message });
    }
  }

  private async load(): Promise<void> {
    const context = this.context();
    try {
      await this.general.load(context);
    } catch (_error) {}
    try {
      this.prefs = await preferences.getPreferences(context, { name: 'settings' });
      this.verifyTls = await this.prefs.get(PREF_VERIFY_SUB_TLS, true) !== false;
      const storedInterval = await this.prefs.get(PREF_SUB_AUTO_UPDATE, 1440) as number;
      this.autoUpdateMinutes = AUTO_UPDATE_VALUES.includes(storedInterval) ? storedInterval : 1440;
    } catch (_error) {}
  }

  private timeoutIndex(): number {
    const current = this.general.saved.delayTimeout;
    if (current <= 3000) {
      return 0;
    }
    if (current <= 5000) {
      return 1;
    }
    return 2;
  }

  private autoUpdateIndex(): number {
    const idx = AUTO_UPDATE_VALUES.indexOf(this.autoUpdateMinutes);
    return idx >= 0 ? idx : 3;
  }

  private async saveGeneral(update: (draft: GeneralSettings) => void): Promise<boolean> {
    if (this.saving) {
      return false;
    }
    this.saving = true;
    try {
      const draft = cloneGeneralForSpeed(this.general.saved);
      update(draft);
      draft.coreOverrides = compactGeneralCoreOverrides(draft.coreOverrides);
      await this.general.save(this.context(), draft);
      return true;
    } catch (_error) {
      this.toast($r('app.string.network_save_failed'));
      return false;
    } finally {
      this.saving = false;
    }
  }

  private selectTimeout(index: number): void {
    const value = TIMEOUT_VALUES[index] ?? 5000;
    if (value === this.general.saved.delayTimeout) {
      return;
    }
    this.saveGeneral((draft: GeneralSettings): void => {
      draft.delayTimeout = value;
    });
  }

  private setUnifiedDelay(isOn: boolean): void {
    const current = this.general.saved.coreOverrides?.unifiedDelay !== false;
    if (isOn === current) {
      return;
    }
    this.saveGeneral((draft: GeneralSettings): void => {
      const overrides: GeneralCoreOverrides = draft.coreOverrides ?? {};
      overrides.unifiedDelay = isOn ? undefined : false;
      draft.coreOverrides = overrides;
    });
  }

  private setCloseConnections(isOn: boolean): void {
    this.saveGeneral((draft: GeneralSettings): void => {
      draft.closeConnections = isOn;
    });
  }

  private setTcpConcurrent(isOn: boolean): void {
    this.saveGeneral((draft: GeneralSettings): void => {
      const overrides: GeneralCoreOverrides = draft.coreOverrides ?? {};
      overrides.tcpConcurrent = isOn;
      draft.coreOverrides = overrides;
    });
  }

  private async setVerifyTls(isOn: boolean): Promise<void> {
    this.verifyTls = isOn;
    try {
      this.prefs?.putSync(PREF_VERIFY_SUB_TLS, isOn);
      await this.prefs?.flush();
    } catch (_error) {}
  }

  private async selectAutoUpdate(index: number): Promise<void> {
    const minutes = AUTO_UPDATE_VALUES[index] ?? 0;
    this.autoUpdateMinutes = minutes;
    try {
      this.prefs?.putSync(PREF_SUB_AUTO_UPDATE, minutes);
      await this.prefs?.flush();
    } catch (_error) {}
  }

  private openSheet(kind: SpeedSheetKind): void {
    this.sheetKind = kind;
    this.sheetError = '';
    this.draftText = kind === 'testUrl' ? generalTestUrl(this.general.saved) : this.general.saved.userAgent;
    this.sheetOpen = true;
  }

  private async submitSheet(): Promise<void> {
    const value = this.draftText.trim();
    if (this.sheetKind === 'testUrl') {
      if (value !== '' && !validGeneralTestUrl(value)) {
        this.sheetError = $r('app.string.speed_test_url_invalid');
        return;
      }
      const ok = await this.saveGeneral((draft: GeneralSettings): void => {
        const overrides: GeneralCoreOverrides = draft.coreOverrides ?? {};
        overrides.testUrl = value === '' || value === DEFAULT_GENERAL_TEST_URL ? undefined : value;
        draft.coreOverrides = overrides;
      });
      if (ok) {
        this.sheetOpen = false;
        this.toast($r('app.string.lan_sharing_saved'));
      }
    } else if (this.sheetKind === 'userAgent') {
      if (!validGeneralUserAgent(value)) {
        this.sheetError = $r('app.string.speed_ua_invalid');
        return;
      }
      const ok = await this.saveGeneral((draft: GeneralSettings): void => {
        draft.userAgent = value;
      });
      if (ok) {
        this.sheetOpen = false;
        this.toast($r('app.string.lan_sharing_saved'));
      }
    }
  }

  @Builder
  HeaderTitle() {
    DestinationTitle({ titleText: $r('app.string.tools_speed_sub') })
  }

  @Builder
  Rule() {
    Divider().color(this.appStyle.palette.divider).margin({ left: 16, right: 16 })
  }

  @Builder
  ToggleRow(label: Resource, checked: boolean, onToggle: (isOn: boolean) => void) {
    Row({ space: 12 }) {
      Text(label)
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(16)
        .fontColor($r('sys.color.font_primary'))
        .layoutWeight(1)
      Toggle({ type: ToggleType.Switch, isOn: checked })
        .accessibilityText(uiResourceText(this.getUIContext(), label))
        .selectedColor(this.appStyle.palette.brand)
        .onChange(onToggle)
    }
    .width('100%')
    .constraintSize({ minHeight: 56 })
    .padding({ left: 16, right: 16 })
  }

  @Builder
  SpeedRows() {
    Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Row({ space: 12 }) {
        Column({ space: 3 }) {
          Text($r('app.string.speed_test_url'))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(16)
            .fontColor($r('sys.color.font_primary'))
          Text(generalTestUrl(this.general.saved))
            .fontFamily('monospace')
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        SymbolIcon({ symbol: $r('sys.symbol.chevron_right'), iconSize: 14, iconColor: $r('sys.color.icon_secondary') })
      }
      .width('100%')
      .constraintSize({ minHeight: 62 })
      .padding({ left: 16, right: 16, top: 8, bottom: 8 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding(0)
    .borderRadius(0)
    .backgroundColor(Color.Transparent)
    .onClick((): void => this.openSheet('testUrl'))

    this.Rule()
    Column({ space: 10 }) {
      Text($r('app.string.speed_timeout'))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.font_primary'))
        .width('100%')
      CapsuleSeg({
        options: TIMEOUT_OPTIONS,
        selectedIndex: this.timeoutIndex(),
        reduceMotion: this.reduceMotion,
        onSelect: (index: number): void => this.selectTimeout(index)
      })
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 14, bottom: 14 })

    this.Rule()
    this.ToggleRow($r('app.string.speed_unified_delay'), this.general.saved.coreOverrides?.unifiedDelay !== false,
      (isOn: boolean): void => this.setUnifiedDelay(isOn))
    this.Rule()
    this.ToggleRow($r('app.string.speed_close_on_switch'), this.general.saved.closeConnections !== false,
      (isOn: boolean): void => this.setCloseConnections(isOn))
    this.Rule()
    this.ToggleRow($r('app.string.speed_tcp_concurrent'), this.general.saved.coreOverrides?.tcpConcurrent === true,
      (isOn: boolean): void => this.setTcpConcurrent(isOn))
  }

  @Builder
  SubscriptionRows() {
    Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Row({ space: 12 }) {
        Text('User-Agent')
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(16)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)
        Text(this.general.saved.userAgent !== '' ? this.general.saved.userAgent : USER_AGENT)
          .fontFamily('monospace')
          .fontSize(13)
          .fontColor($r('sys.color.font_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ maxWidth: '52%' })
        SymbolIcon({ symbol: $r('sys.symbol.chevron_right'), iconSize: 14, iconColor: $r('sys.color.icon_secondary') })
      }
      .width('100%')
      .constraintSize({ minHeight: 56 })
      .padding({ left: 16, right: 16 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding(0)
    .borderRadius(0)
    .backgroundColor(Color.Transparent)
    .onClick((): void => this.openSheet('userAgent'))

    this.Rule()
    this.ToggleRow($r('app.string.speed_verify_tls'), this.verifyTls,
      (isOn: boolean): void => { this.setVerifyTls(isOn); })

    this.Rule()
    Column({ space: 10 }) {
      Text($r('app.string.speed_sub_auto_update'))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.font_primary'))
        .width('100%')
      CapsuleSeg({
        options: AUTO_UPDATE_OPTIONS,
        selectedIndex: this.autoUpdateIndex(),
        reduceMotion: this.reduceMotion,
        onSelect: (index: number): void => { this.selectAutoUpdate(index); }
      })
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 14, bottom: 14 })
  }

  @Builder
  SheetBody() {
    Column({ space: 14 }) {
      Text(this.sheetKind === 'testUrl' ? $r('app.string.speed_test_url') : 'User-Agent')
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(19)
        .fontWeight(600)
        .fontColor($r('sys.color.font_primary'))
        .width('100%')
      if (this.sheetKind === 'testUrl') {
        Row({ space: 8 }) {
          ForEach(TEST_URL_PRESETS, (preset: SpeedTestUrlPreset) => {
            Button({ type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.NORMAL, stateEffect: true }) {
              Text(preset.label)
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(13)
                .fontWeight(this.draftText.trim() === preset.url ? 600 : FontWeight.Medium)
                .fontColor(this.draftText.trim() === preset.url ?
                  this.appStyle.palette.brand : $r('sys.color.font_secondary'))
                .maxLines(1)
            }
            .layoutWeight(1)
            .height(34)
            .padding({ left: 6, right: 6 })
            .backgroundColor(this.draftText.trim() === preset.url ?
              this.appStyle.palette.brandSoft : this.appStyle.palette.surfaceBlock)
            .onClick((): void => {
              this.draftText = preset.url;
              this.sheetError = '';
            })
          }, (preset: SpeedTestUrlPreset): string => preset.key)
        }
        .width('100%')
      }
      TextInput({
        text: this.draftText,
        placeholder: this.sheetKind === 'testUrl' ? DEFAULT_GENERAL_TEST_URL : USER_AGENT
      })
        .id(SPEED_SHEET_INPUT_ID)
        .defaultFocus(true)
        .type(this.sheetKind === 'testUrl' ? InputType.URL : InputType.Normal)
        .fontFamily('monospace')
        .fontSize(14)
        .height(46)
        .borderRadius(12)
        .backgroundColor(this.appStyle.palette.surfaceBlock)
        .onAppear((): void => {
          this.getUIContext().getFocusController().requestFocus(SPEED_SHEET_INPUT_ID);
        })
        .onChange((value: string): void => {
          this.draftText = value;
          this.sheetError = '';
        })
        .onSubmit((): void => { this.submitSheet(); })
      if (this.sheetError !== '') {
        Text(this.sheetError)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(12)
          .fontColor($r('app.color.status_error'))
          .width('100%')
      }
      Row({ space: 10 }) {
        Button($r('app.string.theme_cancel'))
          .fontFamily(this.appStyle.fontFamily)
          .layoutWeight(1)
          .constraintSize({ minHeight: 44 })
          .buttonStyle(ButtonStyleMode.NORMAL)
          .onClick((): void => { this.sheetOpen = false; })
        Button($r('app.string.action_save'))
          .fontFamily(this.appStyle.fontFamily)
          .layoutWeight(1)
          .constraintSize({ minHeight: 44 })
          .backgroundColor(this.appStyle.palette.brand)
          .fontColor(this.appStyle.palette.onBrand)
          .enabled(!this.saving)
          .onClick((): void => { this.submitSheet(); })
      }
      .width('100%')
    }
    .width('100%')
    .padding({
      left: 20, right: 20, top: 20,
      bottom: sheetKeyboardBottom(this.getUIContext(), this.insets)
    })
  }

  build() {
    ScrollDestination({
      heading: (): void => this.HeaderTitle(),
      pageShown: (): void => {
        this.shown = true;
        this.load();
      },
      pageHidden: (): void => { this.shown = false; }
    }) {
      Scroll() {
        Column({ space: 16 }) {
          SettingsSection({
            heading: $r('app.string.speed_section_speed'),
            rows: (): void => this.SpeedRows()
          })
          SettingsSection({
            heading: $r('app.string.speed_section_subscription'),
            rows: (): void => this.SubscriptionRows()
          })
        }
        .width('100%')
        .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 16, bottom: 28 })
      }
      .width('100%')
      .height('100%')
      .align(Alignment.Top)
      .clipContent(ContentClipMode.SAFE_AREA)
      .scrollBar(BarState.Off)
      .bindSheet($$this.sheetOpen, this.SheetBody, {
        scrollSizeMode: ScrollSizeMode.CONTINUOUS,
        height: SheetSize.FIT_CONTENT,
        preferType: SheetType.BOTTOM,
        showClose: false,
        keyboardAvoidMode: SheetKeyboardAvoidMode.NONE,
        systemMaterial: this.appStyle.sheetMaterial(),
        backgroundColor: this.appStyle.palette.cardBackground,
        onDisappear: (): void => { this.sheetKind = 'none'; }
      })
    }
  }
}
