import { common } from '@kit.AbilityKit';
import { LengthMetrics } from '@kit.ArkUI';
import {
  BACKGROUND_KEEP_MODES, BACKGROUND_NOTICE_CHANNELS, BackgroundKeep, backgroundKeep, BackgroundKeepChannel,
  BackgroundKeepMode
} from '../../client/BackgroundKeep';
import { Connection, connection } from '../../client/Connection';
import { cloneGeneralSettings, GeneralSettingsState, generalSettingsState } from '../../client/GeneralSettings';
import { TrustedWifiState, trustedWifiState, normalizeWifiSsid } from '../../client/TrustedWifi';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { AppLauncherIconState, appLauncherIcon } from '../../components/AppLauncherIcon';
import { AppLauncherIconView } from '../../components/AppLauncherIconView';
import { CapsuleSeg, CapsuleSegOption } from '../../components/CapsuleSeg';
import { DestinationTitle } from '../../components/DestinationTitle';
import { InlineExpand } from '../../components/InlineExpand';
import { ScrollDestination } from '../../components/ScrollDestination';
import { uiResourceText } from '../../components/ResourceText';
import { PAGE_GUTTER } from '../../components/Theme';
import { adaptiveSheet, sheetKeyboardBottom, WindowInsets, windowInsets } from '../../components/WindowInsets';
import { SettingsSection } from './SettingsSection';
import { SymbolIcon } from '../../components/SymbolIcon';

type RunSheetKind = 'none' | 'addWifi' | 'removeWifi';

const KEEP_MODE_OPTIONS: CapsuleSegOption[] = [
  { key: 'notice', label: $r('app.string.run_keep_mode_notice') },
  { key: 'audio', label: $r('app.string.run_keep_mode_audio') },
  { key: 'location', label: $r('app.string.run_keep_mode_location') },
  { key: 'pip', label: $r('app.string.run_keep_mode_pip') }
];

const NOTICE_CHANNEL_OPTIONS: CapsuleSegOption[] = [
  { key: 'taskKeeping', label: $r('app.string.run_keep_notice_computing') },
  { key: 'dataTransfer', label: $r('app.string.run_keep_notice_download') }
];

// 与 backgroundTaskManager.ContinuousTaskSuspendReason（API 20 / 26）数值对齐。
const SUSPEND_DATA_LOW_SPEED = 4;
const SUSPEND_AUDIO_NO_AVSESSION = 5;
const SUSPEND_AUDIO_NOT_RUNNING = 6;
const SUSPEND_LOCATION_NOT_USED = 8;
const SUSPEND_POSITION_NOT_MOVED = 15;
const SUSPEND_AUDIO_MUTE = 16;
const SUSPEND_USER_UNAUTHORIZED = 19;

@ComponentV2
export struct RunPage {
  @Param foreground: boolean = true;
  @Param reduceMotion: boolean = false;
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private launcherIcon: AppLauncherIconState = appLauncherIcon;
  @Local private insets: WindowInsets = windowInsets();
  @Local private conn: Connection = connection;
  @Local private general: GeneralSettingsState = generalSettingsState;
  @Local private pendingProxyAlert: boolean | undefined = undefined;
  @Local private pendingSpeed: boolean | undefined = undefined;
  @Local private keep: BackgroundKeep = backgroundKeep;
  @Local private trustedWifi: TrustedWifiState = trustedWifiState;
  @Local private autoConnectSaving: boolean = false;
  @Local private onDemandSaving: boolean = false;
  @Local private requestingNotification: boolean = false;
  @Local private requestingLocation: boolean = false;
  @Local private pipBusy: boolean = false;
  @Local private sheetOpen: boolean = false;
  @Local private sheetKind: RunSheetKind = 'none';
  @Local private wifiDraft: string = '';
  @Local private removingSsid: string = '';
  private active: boolean = false;

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private toast(message: ResourceStr): void {
    if (this.active && this.foreground) {
      this.getUIContext().getPromptAction().showToast({ message: message });
    }
  }

  private async changeAutoConnect(isOn: boolean): Promise<void> {
    if (this.autoConnectSaving || isOn === this.conn.autoConnect) {
      return;
    }
    this.autoConnectSaving = true;
    try {
      await this.conn.setAutoConnect(isOn);
    } catch (_error) {
      this.toast($r('app.string.network_save_failed'));
    } finally {
      this.autoConnectSaving = false;
    }
  }

  private async changeProxyAlert(isOn: boolean): Promise<void> {
    if (this.pendingProxyAlert !== undefined || this.requestingNotification ||
      isOn === (this.general.saved.notifyProxyDown === true)) {
      return;
    }
    const context = this.context();
    this.pendingProxyAlert = isOn;
    try {
      if (isOn && !await this.keep.requestNotificationPermission(context)) {
        this.toast($r('app.string.run_proxy_alert_permission'));
        return;
      }
      const draft = cloneGeneralSettings(this.general.saved);
      draft.notifyProxyDown = isOn;
      await this.general.save(context, draft);
    } catch (_error) {
      this.toast($r('app.string.network_save_failed'));
      await this.general.load(context).catch((): void => {});
    } finally {
      this.pendingProxyAlert = undefined;
    }
  }

  private async changeSpeed(isOn: boolean): Promise<void> {
    if (this.pendingSpeed !== undefined || isOn === this.keep.speedEnabled) { return; }
    this.pendingSpeed = isOn;
    try {
      if (isOn && !await this.keep.requestNotificationPermission(this.context())) {
        this.toast($r('app.string.run_speed_permission'));
        return;
      }
      await this.keep.setSpeedEnabled(isOn);
    } catch (_error) {
      this.toast($r('app.string.network_save_failed'));
    } finally {
      this.pendingSpeed = undefined;
    }
  }

  private async changeKeep(isOn: boolean): Promise<void> {
    if (isOn === this.keep.enabled) {
      return;
    }
    try {
      await this.keep.setEnabled(this.context(), isOn);
    } catch (_error) {
      this.toast($r('app.string.network_save_failed'));
    }
  }

  private keepModeIndex(): number {
    const index = BACKGROUND_KEEP_MODES.indexOf(this.keep.mode);
    return index >= 0 ? index : 0;
  }

  private async changeKeepMode(index: number): Promise<void> {
    const next: BackgroundKeepMode = BACKGROUND_KEEP_MODES[index] ?? 'notice';
    if (next === this.keep.mode) {
      return;
    }
    try {
      await this.keep.setMode(this.context(), next);
    } catch (_error) {
      this.toast($r('app.string.network_save_failed'));
    }
  }

  private noticeChannelIndex(): number {
    const index = BACKGROUND_NOTICE_CHANNELS.indexOf(this.keep.channel);
    return index >= 0 ? index : 0;
  }

  private async changeNoticeChannel(index: number): Promise<void> {
    const next: BackgroundKeepChannel = BACKGROUND_NOTICE_CHANNELS[index] ?? 'taskKeeping';
    if (next === this.keep.channel) {
      return;
    }
    try {
      await this.keep.setNoticeChannel(this.context(), next);
    } catch (_error) {
      this.toast($r('app.string.network_save_failed'));
    }
  }

  private async togglePipWindow(): Promise<void> {
    if (this.pipBusy) {
      return;
    }
    this.pipBusy = true;
    try {
      if (this.keep.pipWindowVisible) {
        await this.keep.stopPipWindow();
      } else {
        const started = await this.keep.startPipNow();
        if (!started) {
          this.toast($r('app.string.run_keep_pip_failed'));
        }
      }
    } finally {
      this.pipBusy = false;
    }
  }

  private async changeTrustedWifi(isOn: boolean): Promise<void> {
    if (this.onDemandSaving || isOn === this.trustedWifi.enabled) {
      return;
    }
    this.onDemandSaving = true;
    try {
      await this.trustedWifi.setEnabled(isOn);
      if (isOn && !this.keep.enabled) {
        await this.keep.setEnabled(this.context(), true);
        this.toast($r('app.string.run_trusted_wifi_keep_enabled'));
      }
    } catch (_error) {
      this.toast($r('app.string.network_save_failed'));
    } finally {
      this.onDemandSaving = false;
    }
  }

  private async authorizeNotification(): Promise<void> {
    if (this.requestingNotification || this.keep.notificationAllowed) {
      return;
    }
    this.requestingNotification = true;
    try {
      const granted = await this.keep.requestNotificationPermission(this.context());
      if (!granted) {
        this.toast($r('app.string.network_keep_alive_notification'));
      }
    } finally {
      this.requestingNotification = false;
    }
  }

  private locationGranted(): boolean {
    return this.keep.locationAllowed && this.keep.backgroundLocationAllowed;
  }

  private locationStatusText(): ResourceStr {
    if (this.locationGranted()) {
      return $r('app.string.run_permission_allowed');
    }
    if (this.keep.locationAllowed) {
      return $r('app.string.run_permission_foreground_only');
    }
    return $r('app.string.run_permission_pending');
  }

  private async authorizeLocation(): Promise<void> {
    if (this.requestingLocation || this.locationGranted()) {
      return;
    }
    this.requestingLocation = true;
    try {
      const granted = await this.keep.requestLocationPermission(this.context());
      if (!granted) {
        this.toast($r('app.string.run_permission_location_denied'));
      }
    } finally {
      this.requestingLocation = false;
    }
  }

  private openAddWifi(): void {
    this.wifiDraft = '';
    this.sheetKind = 'addWifi';
    this.sheetOpen = true;
    this.trustedWifi.refreshCurrent().catch((): void => {});
    this.trustedWifi.refreshNearby().catch((): void => {});
  }

  private openRemoveWifi(ssid: string): void {
    this.removingSsid = ssid;
    this.sheetKind = 'removeWifi';
    this.sheetOpen = true;
  }

  private async submitWifi(raw: string): Promise<void> {
    const clean = normalizeWifiSsid(raw);
    if (clean === '') {
      return;
    }
    if (this.trustedWifi.ssids.includes(clean)) {
      this.toast($r('app.string.run_trusted_wifi_duplicate'));
      return;
    }
    try {
      const added = await this.trustedWifi.addSsid(clean);
      if (added) {
        this.sheetOpen = false;
        this.toast($r('app.string.run_trusted_wifi_added'));
      }
    } catch (_error) {
      this.toast($r('app.string.network_save_failed'));
    }
  }

  private async confirmRemoveWifi(): Promise<void> {
    const target = this.removingSsid;
    this.sheetOpen = false;
    if (target === '') {
      return;
    }
    try {
      await this.trustedWifi.removeSsid(target);
      this.toast($r('app.string.run_trusted_wifi_removed'));
    } catch (_error) {
      this.toast($r('app.string.network_save_failed'));
    }
  }

  private suggestedSsids(): string[] {
    const candidates: string[] = [];
    if (this.trustedWifi.currentSsid !== '' && !this.trustedWifi.ssids.includes(this.trustedWifi.currentSsid)) {
      candidates.push(this.trustedWifi.currentSsid);
    }
    for (const ssid of this.trustedWifi.nearbySsids) {
      if (!this.trustedWifi.ssids.includes(ssid) && !candidates.includes(ssid)) {
        candidates.push(ssid);
      }
      if (candidates.length >= 6) {
        break;
      }
    }
    return candidates;
  }

  private hasKeepIssue(): boolean {
    if (!this.keep.enabled || this.keep.permissionMissing) {
      return false;
    }
    return this.keep.state === 'suspended' || this.keep.state === 'stopped' ||
      this.keep.state === 'removed' || this.keep.state === 'failed';
  }

  private keepSuspendText(): ResourceStr {
    switch (this.keep.suspendReason) {
      case SUSPEND_DATA_LOW_SPEED: return $r('app.string.run_keep_suspended_low_speed');
      case SUSPEND_AUDIO_NO_AVSESSION:
      case SUSPEND_AUDIO_NOT_RUNNING: return $r('app.string.run_keep_suspended_audio_idle');
      case SUSPEND_AUDIO_MUTE: return $r('app.string.run_keep_suspended_audio_mute');
      case SUSPEND_LOCATION_NOT_USED: return $r('app.string.run_keep_suspended_location_idle');
      case SUSPEND_POSITION_NOT_MOVED: return $r('app.string.run_keep_suspended_not_moved');
      case SUSPEND_USER_UNAUTHORIZED: return $r('app.string.run_keep_suspended_unauthorized');
      default: return $r('app.string.network_keep_alive_suspended');
    }
  }

  private keepIssueText(): ResourceStr {
    switch (this.keep.state) {
      case 'suspended': return this.keepSuspendText();
      case 'stopped': return $r('app.string.network_keep_alive_stopped');
      case 'removed':
        if (this.keep.mode === 'pip') {
          return $r('app.string.run_keep_pip_removed');
        }
        if (this.keep.mode === 'audio') {
          return $r('app.string.run_keep_audio_removed');
        }
        return $r('app.string.network_keep_alive_removed');
      default:
        if (this.keep.mode === 'audio' && !this.keep.audioSupported) {
          return $r('app.string.run_keep_audio_unsupported');
        }
        if (this.keep.mode === 'location') {
          if (!this.keep.locationSupported) {
            return $r('app.string.run_keep_location_unsupported');
          }
          if (!this.keep.locationServiceEnabled) {
            return $r('app.string.run_keep_location_service_off');
          }
        }
        if (this.keep.mode === 'pip' && !this.keep.pipSupported) {
          return $r('app.string.run_keep_pip_failed');
        }
        return $r('app.string.network_keep_alive_failed');
    }
  }

  private keepIssueDot(): ResourceColor {
    return this.keep.state === 'suspended' ? $r('app.color.warning') : $r('app.color.status_error');
  }

  private canRetryKeep(): boolean {
    const wantsConnection = this.conn.connected || this.conn.intent === 'started';
    return this.hasKeepIssue() && wantsConnection;
  }

  private previewProgress(): number {
    const active = this.keep.state === 'active';
    const text = this.keep.lastTrafficText;
    const progress = this.keep.lastProgress;
    return active && text !== '' ? progress : 42;
  }

  private previewTraffic(): ResourceStr {
    const active = this.keep.state === 'active';
    const text = this.keep.lastTrafficText;
    if (active && text !== '') { return text; }
    return this.keep.speedEnabled ? $r('app.string.keep_notification_text', '128 KB/s', '3.5 MB/s') :
      $r('app.string.keep_notification_text', '1.2 MB', '36 MB');
  }

  @Builder
  HeaderTitle() {
    DestinationTitle({ titleText: $r('app.string.tools_run') })
  }

  @Builder
  Rule() {
    Divider().color(this.appStyle.palette.divider).margin({ left: 16, right: 16 })
  }

  // 仅在保活任务被系统暂停、停止或拒绝时展示异常说明与重试入口；正常态不额外占行。
  @Builder
  IssueRow() {
    Row({ space: 12 }) {
      Row({ space: 8 }) {
        Circle({ width: 6, height: 6 })
          .fill(this.keepIssueDot())
          .strokeWidth(0)
        Text(this.keepIssueText())
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(14)
          .fontColor($r('sys.color.font_secondary'))
          .layoutWeight(1)
      }
      .alignItems(VerticalAlign.Center)
      .layoutWeight(1)
      if (this.canRetryKeep()) {
        Text($r('app.string.run_keep_retry_inline'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.appStyle.palette.brand)
          .padding({ left: 4, top: 8, bottom: 8 })
          .onClick((): void => { this.keep.retry(); })
      }
    }
    .width('100%')
    .constraintSize({ minHeight: 52 })
    .padding({ left: 16, right: 16 })
  }

  private canLaunchPip(): boolean {
    const wantsConnection = this.conn.connected || this.conn.intent === 'started';
    return this.keep.enabled && this.keep.mode === 'pip' && this.keep.pipSupported && wantsConnection;
  }

  private pipPreviewSubtitle(): ResourceStr {
    if (this.keep.pipWindowVisible && this.keep.lastTrafficText !== '') {
      return this.keep.lastTrafficText;
    }
    if (!this.keep.pipSupported) {
      return $r('app.string.run_keep_pip_failed');
    }
    return $r('app.string.run_keep_preview_pip_sub');
  }

  private locationPreviewSubtitle(): ResourceStr {
    if (!this.keep.locationSupported) {
      return $r('app.string.run_keep_location_unsupported');
    }
    if (!this.keep.locationServiceEnabled) {
      return $r('app.string.run_keep_preview_location_off');
    }
    return $r('app.string.run_keep_preview_location_sub');
  }

  @Builder
  KeepModePicker() {
    Column({ space: 10 }) {
      Text($r('app.string.run_keep_mode'))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.font_primary'))
        .width('100%')
      CapsuleSeg({
        options: KEEP_MODE_OPTIONS,
        selectedIndex: this.keepModeIndex(),
        reduceMotion: this.reduceMotion,
        onSelect: (index: number): void => { this.changeKeepMode(index); }
      })
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 14, bottom: 12 })
  }

  @Builder
  KeepNoticeTypePicker() {
    Row({ space: 12 }) {
      Text($r('app.string.run_keep_notice_type'))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.font_primary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
      Row() {
        CapsuleSeg({
          options: NOTICE_CHANNEL_OPTIONS,
          selectedIndex: this.noticeChannelIndex(),
          reduceMotion: this.reduceMotion,
          onSelect: (index: number): void => { this.changeNoticeChannel(index); }
        })
      }
      .width(196)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 0, bottom: 12 })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  KeepPreviewBadge(symbol: Resource) {
    Row() {
      SymbolIcon({ symbol: symbol, iconSize: 18, iconColor: this.appStyle.palette.brand })
    }
    .width(38)
    .height(38)
    .borderRadius(19)
    .justifyContent(FlexAlign.Center)
    .alignItems(VerticalAlign.Center)
    .backgroundColor(this.appStyle.palette.surfaceBlock)
  }

  // 按所选保活方式渲染等高胶囊预览卡，切换分段时不抖动。
  @Builder
  KeepPreview() {
    Column() {
      Column() {
        if (this.keep.mode === 'audio') {
          Row({ space: 12 }) {
            AppLauncherIconView({
              styleId: this.launcherIcon.styleId,
              bgId: this.launcherIcon.bgId,
              iconSide: 38,
              cornerRadius: 10,
              motion: !this.reduceMotion,
              elevated: false
            })
            Column({ space: 2 }) {
              Text($r('app.string.keep_notification_title'))
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(15)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('sys.color.font_primary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Text($r('app.string.run_keep_preview_audio_sub'))
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(13)
                .fontColor($r('sys.color.font_secondary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            this.KeepPreviewBadge($r('sys.symbol.speaker_wave_2_fill'))
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
          .padding({ left: 14, right: 14, top: 14, bottom: 14 })
          .borderRadius(22)
          .backgroundColor(this.appStyle.palette.cardBackground)
        } else if (this.keep.mode === 'location') {
          Row({ space: 12 }) {
            AppLauncherIconView({
              styleId: this.launcherIcon.styleId,
              bgId: this.launcherIcon.bgId,
              iconSide: 38,
              cornerRadius: 10,
              motion: !this.reduceMotion,
              elevated: false
            })
            Column({ space: 2 }) {
              Text($r('app.string.keep_notification_title'))
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(15)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('sys.color.font_primary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Text(this.locationPreviewSubtitle())
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(13)
                .fontColor(!this.keep.locationServiceEnabled && this.keep.locationSupported ?
                  $r('app.color.warning') : $r('sys.color.font_secondary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            this.KeepPreviewBadge($r('sys.symbol.scope'))
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
          .padding({ left: 14, right: 14, top: 14, bottom: 14 })
          .borderRadius(22)
          .backgroundColor(this.appStyle.palette.cardBackground)
        } else if (this.keep.mode === 'pip') {
          Row({ space: 12 }) {
            AppLauncherIconView({
              styleId: this.launcherIcon.styleId,
              bgId: this.launcherIcon.bgId,
              iconSide: 38,
              cornerRadius: 10,
              motion: !this.reduceMotion,
              elevated: false
            })
            Column({ space: 2 }) {
              Text($r('app.string.keep_notification_title'))
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(15)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('sys.color.font_primary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Text(this.pipPreviewSubtitle())
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(13)
                .fontColor($r('sys.color.font_secondary'))
                .fontFeature('"tnum" on')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            if (this.canLaunchPip()) {
              Button(this.keep.pipWindowVisible ?
                $r('app.string.run_keep_pip_close') : $r('app.string.run_keep_pip_open'))
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(12)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.keep.pipWindowVisible ? $r('sys.color.font_primary') : this.appStyle.palette.brand)
                .backgroundColor(this.appStyle.palette.surfaceBlock)
                .type(ButtonType.Capsule)
                .height(32)
                .padding({ left: 12, right: 12 })
                .enabled(!this.pipBusy)
                .onClick((): void => { this.togglePipWindow(); })
            } else {
              this.KeepPreviewBadge($r('sys.symbol.rectangle_on_rectangle'))
            }
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
          .padding({ left: 14, right: 14, top: 14, bottom: 14 })
          .borderRadius(22)
          .backgroundColor(this.appStyle.palette.cardBackground)
        } else if (this.keep.channel === 'taskKeeping') {
          Row({ space: 12 }) {
            AppLauncherIconView({
              styleId: this.launcherIcon.styleId,
              bgId: this.launcherIcon.bgId,
              iconSide: 38,
              cornerRadius: 10,
              motion: !this.reduceMotion,
              elevated: false
            })
            Column({ space: 2 }) {
              Text($r('app.string.app_title'))
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(15)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('sys.color.font_primary'))
                .maxLines(1)
              Text($r('app.string.run_channel_task_keeping'))
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(13)
                .fontColor($r('sys.color.font_secondary'))
                .maxLines(1)
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            this.KeepPreviewBadge($r('sys.symbol.bolt'))
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
          .padding({ left: 14, right: 14, top: 14, bottom: 14 })
          .borderRadius(22)
          .backgroundColor(this.appStyle.palette.cardBackground)
        } else {
          Row({ space: 12 }) {
            AppLauncherIconView({
              styleId: this.launcherIcon.styleId,
              bgId: this.launcherIcon.bgId,
              iconSide: 38,
              cornerRadius: 10,
              motion: !this.reduceMotion,
              elevated: false
            })
            Column({ space: 2 }) {
              Text($r('app.string.keep_notification_title'))
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(15)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('sys.color.font_primary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Text(this.previewTraffic())
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(13)
                .fontColor($r('sys.color.font_secondary'))
                .fontFeature('"tnum" on')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            Progress({ value: this.previewProgress(), total: 100, type: ProgressType.Ring })
              .width(38)
              .height(38)
              .style({ strokeWidth: 5 })
              .color(this.appStyle.palette.brand)
              .backgroundColor(this.appStyle.palette.track)
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
          .padding({ left: 14, right: 14, top: 14, bottom: 14 })
          .borderRadius(22)
          .backgroundColor(this.appStyle.palette.cardBackground)
        }
      }
      .width('100%')
      .padding(10)
      .borderRadius(26)
      .backgroundColor(this.appStyle.palette.surfaceBlock)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 0, bottom: 14 })
  }

  @Builder
  ConnectionRows() {
    RunToggleRow({
      label: $r('app.string.run_auto_connect'),
      checked: this.conn.autoConnect,
      available: !this.autoConnectSaving,
      onToggle: (isOn: boolean): void => { this.changeAutoConnect(isOn); }
    })
    this.Rule()
    RunToggleRow({
      label: $r('app.string.run_proxy_alert'),
      detail: $r('app.string.run_proxy_alert_hint'),
      checked: this.pendingProxyAlert ?? (this.general.saved.notifyProxyDown === true),
      available: this.general.loaded && this.pendingProxyAlert === undefined && !this.requestingNotification &&
        this.pendingSpeed === undefined,
      onToggle: (isOn: boolean): void => { this.changeProxyAlert(isOn); }
    })
    this.Rule()
    RunToggleRow({
      label: $r('app.string.run_speed'),
      detail: this.keep.speedEnabled && !this.keep.notificationAllowed ? $r('app.string.run_speed_permission') :
        $r('app.string.run_speed_hint'),
      checked: this.pendingSpeed ?? this.keep.speedEnabled,
      available: this.pendingSpeed === undefined && !this.requestingNotification && this.pendingProxyAlert === undefined,
      onToggle: (isOn: boolean): void => { this.changeSpeed(isOn); }
    })
    this.Rule()
    RunToggleRow({
      label: $r('app.string.run_keep_alive'),
      checked: this.keep.enabled,
      onToggle: (isOn: boolean): void => { this.changeKeep(isOn); }
    })
    InlineExpand({
      expanded: this.keep.enabled,
      reduceMotion: this.reduceMotion,
      content: (): void => this.KeepExpandedBody()
    })
  }

  @Builder
  KeepExpandedBody() {
    this.Rule()
    this.KeepModePicker()
    if (this.keep.mode === 'notice' && this.keep.taskKeepingSupported) {
      this.KeepNoticeTypePicker()
    }
    this.KeepPreview()
    if (this.hasKeepIssue()) {
      this.Rule()
      this.IssueRow()
    }
  }

  @Builder
  TrustedWifiRows() {
    ForEach(this.trustedWifi.ssids, (ssid: string) => {
      this.Rule()
      Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
        Row({ space: 12 }) {
          SymbolIcon({ symbol: $r('sys.symbol.wifi'), iconSize: 20, iconColor: $r('sys.color.icon_secondary') })
          Column({ space: 2 }) {
            Text(ssid)
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(16)
              .fontColor($r('sys.color.font_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
            if (ssid === this.trustedWifi.currentSsid) {
              Text($r('app.string.run_trusted_wifi_current'))
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(12)
                .fontColor(this.appStyle.palette.brand)
                .maxLines(1)
            }
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .constraintSize({ minHeight: 54 })
        .padding({ left: 16, right: 16, top: 8, bottom: 8 })
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .padding(0)
      .borderRadius(0)
      .backgroundColor(Color.Transparent)
      .onClick((): void => { this.openRemoveWifi(ssid); })
    }, (ssid: string): string => ssid)

    this.Rule()
    Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Row({ space: 12 }) {
        SymbolIcon({ symbol: $r('sys.symbol.plus'), iconSize: 20, iconColor: this.appStyle.palette.brand })
        Text($r('app.string.run_trusted_wifi_add'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.appStyle.palette.brand)
          .layoutWeight(1)
          .textAlign(TextAlign.Start)
      }
      .width('100%')
      .constraintSize({ minHeight: 54 })
      .padding({ left: 16, right: 16 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding(0)
    .borderRadius(0)
    .backgroundColor(Color.Transparent)
    .onClick((): void => { this.openAddWifi(); })
  }

  @Builder
  OnDemandRows() {
    RunToggleRow({
      label: $r('app.string.run_trusted_wifi_toggle'),
      checked: this.trustedWifi.enabled,
      available: !this.onDemandSaving,
      onToggle: (isOn: boolean): void => { this.changeTrustedWifi(isOn); }
    })
    InlineExpand({
      expanded: this.trustedWifi.enabled,
      reduceMotion: this.reduceMotion,
      content: (): void => this.TrustedWifiRows()
    })
  }

  @Builder
  PermissionRows() {
    Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Row({ space: 12 }) {
        SymbolIcon({ symbol: $r('sys.symbol.checkmark_shield'), iconSize: 20, iconColor: $r('sys.color.icon_secondary') })
        Column({ space: 2 }) {
          Text($r('app.string.run_permission_notification'))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(16)
            .fontColor($r('sys.color.font_primary'))
          if (!this.keep.notificationAllowed) {
            Text($r('app.string.run_permission_notification_hint'))
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(12)
              .fontColor($r('sys.color.font_secondary'))
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        if (this.requestingNotification) {
          LoadingProgress()
            .width(18)
            .height(18)
            .color(this.appStyle.palette.brand)
        } else {
          Row({ space: 6 }) {
            Circle({ width: 7, height: 7 })
              .fill(this.keep.notificationAllowed ? $r('app.color.status_connected') : $r('app.color.warning'))
              .strokeWidth(0)
            Text(this.keep.notificationAllowed ? $r('app.string.run_permission_allowed') : $r('app.string.run_permission_pending'))
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(14)
              .fontColor($r('sys.color.font_secondary'))
            if (!this.keep.notificationAllowed) {
              SymbolIcon({ symbol: $r('sys.symbol.chevron_right'), iconSize: 14, iconColor: $r('sys.color.icon_secondary') })
            }
          }
          .alignItems(VerticalAlign.Center)
        }
      }
      .width('100%')
      .constraintSize({ minHeight: 56 })
      .padding({ left: 16, right: 16, top: 8, bottom: 8 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding(0)
    .borderRadius(0)
    .backgroundColor(Color.Transparent)
    .enabled(!this.keep.notificationAllowed && !this.requestingNotification && this.pendingProxyAlert === undefined &&
      this.pendingSpeed === undefined)
    .onClick((): void => { this.authorizeNotification(); })

    if (this.keep.mode === 'location' && this.keep.locationSupported) {
      this.Rule()
      Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
        Row({ space: 12 }) {
          SymbolIcon({ symbol: $r('sys.symbol.scope'), iconSize: 20, iconColor: $r('sys.color.icon_secondary') })
          Column({ space: 2 }) {
            Text($r('app.string.run_permission_location'))
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(16)
              .fontColor($r('sys.color.font_primary'))
            if (!this.locationGranted()) {
              Text($r('app.string.run_permission_location_hint'))
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(12)
                .fontColor($r('sys.color.font_secondary'))
            }
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)

          if (this.requestingLocation) {
            LoadingProgress()
              .width(18)
              .height(18)
              .color(this.appStyle.palette.brand)
          } else {
            Row({ space: 6 }) {
              Circle({ width: 7, height: 7 })
                .fill(this.locationGranted() ? $r('app.color.status_connected') : $r('app.color.warning'))
                .strokeWidth(0)
              Text(this.locationStatusText())
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(14)
                .fontColor($r('sys.color.font_secondary'))
              if (!this.locationGranted()) {
                SymbolIcon({ symbol: $r('sys.symbol.chevron_right'), iconSize: 14, iconColor: $r('sys.color.icon_secondary') })
              }
            }
            .alignItems(VerticalAlign.Center)
          }
        }
        .width('100%')
        .constraintSize({ minHeight: 56 })
        .padding({ left: 16, right: 16, top: 8, bottom: 8 })
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .padding(0)
      .borderRadius(0)
      .backgroundColor(Color.Transparent)
      .enabled(!this.locationGranted() && !this.requestingLocation)
      .onClick((): void => { this.authorizeLocation(); })
    }
  }

  @Builder
  SheetBody() {
    if (this.sheetKind === 'addWifi') {
      Column({ space: 14 }) {
        Text($r('app.string.run_trusted_wifi_add_title'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(19)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .width('100%')

        TextInput({ text: this.wifiDraft, placeholder: $r('app.string.run_trusted_wifi_placeholder') })
          .id('run-trusted-wifi-input')
          .defaultFocus(true)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(15)
          .height(46)
          .borderRadius(12)
          .backgroundColor(this.appStyle.palette.surfaceBlock)
          .onAppear((): void => {
            this.getUIContext().getFocusController().requestFocus('run-trusted-wifi-input');
          })
          .onChange((value: string): void => { this.wifiDraft = value; })
          .onSubmit((): void => { this.submitWifi(this.wifiDraft); })

        if (this.suggestedSsids().length > 0) {
          Column({ space: 8 }) {
            Text($r('app.string.run_trusted_wifi_nearby'))
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(12)
              .fontWeight(600)
              .fontColor($r('sys.color.font_secondary'))
              .width('100%')
            Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(8) } }) {
              ForEach(this.suggestedSsids(), (ssid: string) => {
                Button({ type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.NORMAL }) {
                  Row({ space: 6 }) {
                    SymbolIcon({ symbol: $r('sys.symbol.wifi'), iconSize: 13, iconColor: this.appStyle.palette.brand })
                    Text(ssid)
                      .fontFamily(this.appStyle.fontFamily)
                      .fontSize(13)
                      .fontColor($r('sys.color.font_primary'))
                      .maxLines(1)
                  }
                }
                .height(32)
                .padding({ left: 12, right: 12 })
                .backgroundColor(this.appStyle.palette.surfaceBlock)
                .onClick((): void => { this.wifiDraft = ssid; })
              }, (ssid: string): string => ssid)
            }
            .width('100%')
          }
          .width('100%')
        }

        Row({ space: 10 }) {
          Button($r('app.string.theme_cancel'))
            .fontFamily(this.appStyle.fontFamily)
            .layoutWeight(1)
            .constraintSize({ minHeight: 44 })
            .buttonStyle(ButtonStyleMode.NORMAL)
            .onClick((): void => { this.sheetOpen = false; })
          Button($r('app.string.run_trusted_wifi_confirm_add'))
            .fontFamily(this.appStyle.fontFamily)
            .layoutWeight(1)
            .constraintSize({ minHeight: 44 })
            .backgroundColor(this.appStyle.palette.brand)
            .fontColor(this.appStyle.palette.onBrand)
            .enabled(normalizeWifiSsid(this.wifiDraft) !== '')
            .onClick((): void => { this.submitWifi(this.wifiDraft); })
        }
        .width('100%')
      }
      .width('100%')
      .padding({
        left: 20, right: 20, top: 20,
        bottom: sheetKeyboardBottom(this.getUIContext(), this.insets)
      })
    } else if (this.sheetKind === 'removeWifi') {
      Column({ space: 16 }) {
        Text($r('app.string.run_trusted_wifi_remove_title', this.removingSsid))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(19)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .width('100%')
        Row({ space: 10 }) {
          Button($r('app.string.theme_cancel'))
            .fontFamily(this.appStyle.fontFamily)
            .layoutWeight(1)
            .constraintSize({ minHeight: 44 })
            .buttonStyle(ButtonStyleMode.NORMAL)
            .onClick((): void => { this.sheetOpen = false; })
          Button($r('app.string.run_trusted_wifi_remove_action'))
            .fontFamily(this.appStyle.fontFamily)
            .layoutWeight(1)
            .constraintSize({ minHeight: 44 })
            .role(ButtonRole.ERROR)
            .onClick((): void => { this.confirmRemoveWifi(); })
        }
        .width('100%')
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 20, bottom: 28 })
    }
  }

  build() {
    ScrollDestination({
      heading: (): void => this.HeaderTitle(),
      pageShown: (): void => {
        this.active = true;
        this.keep.foreground();
        if (this.pendingProxyAlert === undefined) {
          this.general.load(this.context()).catch((): void => { this.toast($r('app.string.run_settings_load_failed')); });
        }
        this.trustedWifi.refreshCurrent().catch((): void => {});
      },
      pageHidden: (): void => { this.active = false; }
    }) {
      Scroll() {
        Column({ space: 16 }) {
          SettingsSection({
            heading: $r('app.string.run_section_connection'),
            rows: (): void => this.ConnectionRows()
          })
          SettingsSection({
            heading: $r('app.string.run_section_on_demand'),
            rows: (): void => this.OnDemandRows()
          })
          SettingsSection({
            heading: $r('app.string.run_permissions'),
            rows: (): void => this.PermissionRows()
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
      .bindSheet($$this.sheetOpen, this.SheetBody, adaptiveSheet({
        scrollSizeMode: ScrollSizeMode.CONTINUOUS,
        height: SheetSize.FIT_CONTENT,
        showClose: false,
        keyboardAvoidMode: SheetKeyboardAvoidMode.NONE,
        systemMaterial: this.appStyle.sheetMaterial(),
        backgroundColor: this.appStyle.palette.cardBackground,
        onDisappear: (): void => { this.sheetKind = 'none'; }
      }))
    }
  }
}

@ComponentV2
struct RunToggleRow {
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private launcherIcon: AppLauncherIconState = appLauncherIcon;
  @Param @Require label: Resource;
  @Param detail: Resource | undefined = undefined;
  @Param checked: boolean = false;
  @Param available: boolean = true;
  @Event onToggle: (isOn: boolean) => void = (): void => {};

  build() {
    Row({ space: 12 }) {
      Column({ space: 3 }) {
        Text(this.label)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(16)
          .fontColor(this.available ? $r('sys.color.font_primary') : $r('sys.color.font_secondary'))
        if (this.detail !== undefined) {
          Text(this.detail)
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      .padding({ top: 12, bottom: 12 })
      Toggle({ type: ToggleType.Switch, isOn: this.checked })
        .accessibilityText(uiResourceText(this.getUIContext(), this.label))
        .selectedColor(this.appStyle.palette.brand)
        .enabled(this.available)
        .onChange((isOn: boolean): void => this.onToggle(isOn))
    }
    .width('100%')
    .constraintSize({ minHeight: 56 })
    .padding({ left: 16, right: 16 })
  }
}
