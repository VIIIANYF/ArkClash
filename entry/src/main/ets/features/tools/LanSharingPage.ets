import { common } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { Connection, connection } from '../../client/Connection';
import { getProxyListeners } from '../../client/Controller';
import { ControllerSocket } from '../../client/ControllerSocket';
import {
  DiagnosticConnection, DiagnosticConnectionsFrame, DiagnosticRuntime, createConnectionsStream
} from '../../client/Diagnostics';
import { GeneralSettingsState, generalSettingsState } from '../../client/GeneralSettings';
import { lanNetwork } from '../../client/LanAddress';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { DestinationTitle } from '../../components/DestinationTitle';
import { formatSpeed } from '../../components/Format';
import { InlineExpand } from '../../components/InlineExpand';
import { uiResourceText } from '../../components/ResourceText';
import { ScrollDestination } from '../../components/ScrollDestination';
import { CARD_RADIUS, PAGE_GUTTER } from '../../components/Theme';
import { sheetKeyboardBottom, WindowInsets, windowInsets } from '../../components/WindowInsets';
import { defaultGeneralPorts, GeneralAuthentication, GeneralPorts, GeneralSettings } from '../../shared/GeneralSettings';
import { SettingsSection } from './SettingsSection';
import { SymbolIcon } from '../../components/SymbolIcon';

interface LanClientDevice {
  ip: string;
  connections: number;
  downSpeed: number;
}

interface LanTrackedConnection {
  sourceIp: string;
  download: number;
}

type LanSheetKind = 'none' | 'port' | 'username' | 'password' | 'credentials';

export function isLanClientIp(ip: string, localAddress: string): boolean {
  const clean = ip.trim();
  if (clean === '' || clean === '0.0.0.0' || clean === '::1' || clean === localAddress) {
    return false;
  }
  if (clean.startsWith('127.') || clean.startsWith('198.18.') || clean.toLowerCase().startsWith('fe80:')) {
    return false;
  }
  return true;
}

function cloneGeneralForLan(source: GeneralSettings): GeneralSettings {
  let ports: GeneralPorts = defaultGeneralPorts();
  if (source.ports !== undefined) {
    ports = {
      mixed: source.ports.mixed,
      http: source.ports.http,
      socks: source.ports.socks,
      redir: source.ports.redir,
      tproxy: source.ports.tproxy
    };
  }
  let auth: GeneralAuthentication = { enabled: false, username: '', password: '' };
  if (source.authentication !== undefined) {
    auth = {
      enabled: source.authentication.enabled,
      username: source.authentication.username,
      password: source.authentication.password
    };
  }
  return {
    revision: source.revision,
    ports: ports,
    authentication: auth,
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
    coreOverrides: source.coreOverrides
  };
}

// 局域网共享页：展示本机局域网代理地址、端口、认证开关及实时接入的其他设备。
@ComponentV2
export struct LanSharingPage {
  @Param foreground: boolean = true;
  @Param reduceMotion: boolean = false;
  @Event onOpenDevice: (ip: string) => void = () => {};
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private insets: WindowInsets = windowInsets();
  @Local private conn: Connection = connection;
  @Local private general: GeneralSettingsState = generalSettingsState;
  @Local private lanAddress: string = '';
  @Local private effectiveAllow: boolean = false;
  @Local private activePort: number = 0;
  @Local private activeMixedPort: number = 0;
  @Local private allowSaving: boolean = false;
  @Local private settingsSaving: boolean = false;
  @Local private authExpanded: boolean = false;
  @Local private devices: LanClientDevice[] = [];
  @Local private sheetOpen: boolean = false;
  @Local private sheetKind: LanSheetKind = 'none';
  @Local private portDraft: string = '';
  @Local private userDraft: string = '';
  @Local private passDraft: string = '';
  @Local private sheetError: ResourceStr = '';
  private shown: boolean = false;
  private refreshSeq: number = 0;
  private proxySeq: number = 0;
  private socket?: ControllerSocket;
  private tracked: Map<string, LanTrackedConnection> = new Map<string, LanTrackedConnection>();
  private lastSampledAt: number = 0;

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private toast(message: ResourceStr): void {
    if (this.shown && this.foreground) {
      this.getUIContext().getPromptAction().showToast({ message: message });
    }
  }

  private allowEnabled(): boolean {
    return this.conn.allowLan ?? this.effectiveAllow;
  }

  private configuredPort(): number {
    return this.general.saved.ports?.mixed ?? (this.mixedPortBusy() ? this.conn.skippedMixedPort :
      this.activeMixedPort > 0 ? this.activeMixedPort : 7890);
  }

  private mixedPortBusy(): boolean {
    return this.conn.connected && this.conn.skippedMixedPort > 0;
  }

  private proxyActive(): boolean {
    return this.allowEnabled() && this.conn.connected && this.activePort > 0;
  }

  private proxyAddress(): ResourceStr {
    if (this.mixedPortBusy()) {
      return $r('app.string.lan_sharing_mixed_busy', this.conn.skippedMixedPort);
    }
    if (!this.allowEnabled()) {
      return $r('app.string.lan_sharing_off');
    }
    if (!this.conn.connected) {
      return $r('app.string.lan_proxy_pending');
    }
    if (this.activePort <= 0) {
      return $r('app.string.dash_lan_no_port');
    }
    return this.lanAddress !== '' ? `${this.lanAddress}:${this.activePort}` : $r('app.string.lan_sharing_no_address');
  }

  private proxyProtocol(): ResourceStr {
    if (this.mixedPortBusy()) {
      if (!this.allowEnabled()) {
        return $r('app.string.lan_sharing_mixed_busy_off');
      }
      if (this.proxyActive() && this.lanAddress !== '') {
        return $r('app.string.lan_sharing_mixed_busy_http', `${this.lanAddress}:${this.activePort}`);
      }
      return $r('app.string.lan_sharing_mixed_busy_hint');
    }
    if (!this.proxyActive()) {
      return $r('app.string.lan_sharing_off_hint');
    }
    return this.activeMixedPort > 0 ? $r('app.string.lan_sharing_proto_hint') : 'HTTP';
  }

  private currentUsername(): string {
    return this.general.saved.authentication?.username ?? '';
  }

  private hasPassword(): boolean {
    return (this.general.saved.authentication?.password ?? '') !== '';
  }

  aboutToDisappear(): void {
    this.refreshSeq++;
    this.proxySeq++;
    this.stopDevicesStream();
  }

  @Monitor('foreground', 'conn.state', 'conn.forward', 'conn.coreReady', 'conn.allowLan', 'conn.bootId', 'conn.skippedMixedPort',
    'conn.configRevision')
  onStateChanged(): void {
    if (!this.shown || !this.foreground) {
      this.refreshSeq++;
      this.proxySeq++;
      this.activePort = 0;
      this.activeMixedPort = 0;
      this.stopDevicesStream();
      return;
    }
    this.refreshState();
    this.syncDevicesStream();
  }

  private async refreshState(): Promise<void> {
    const seq = ++this.refreshSeq;
    const proxy = this.refreshProxy();
    const context = this.context();
    try {
      await this.general.load(context);
    } catch (_error) {}
    if (seq !== this.refreshSeq) {
      return;
    }
    this.authExpanded = this.general.saved.authentication?.enabled === true;
    try {
      const info = await lanNetwork();
      if (seq === this.refreshSeq) {
        this.lanAddress = info.address;
      }
    } catch (_error) {
      if (seq === this.refreshSeq) {
        this.lanAddress = '';
      }
    }
    await proxy;
    if (seq === this.refreshSeq) {
      this.syncDevicesStream();
    }
  }

  private async refreshProxy(): Promise<void> {
    const seq = ++this.proxySeq;
    if (!this.conn.connected) {
      this.activePort = 0;
      this.activeMixedPort = 0;
    }
    if (!this.shown || !this.foreground || !this.conn.coreReady) {
      return;
    }
    const filesDir = this.context().filesDir;
    try {
      const listeners = await getProxyListeners(filesDir);
      if (seq === this.proxySeq) {
        this.effectiveAllow = listeners.allowLan;
        this.activeMixedPort = this.conn.connected ? listeners.mixed : 0;
        this.activePort = this.conn.connected ? listeners.httpProxyPort : 0;
      }
    } catch (_error) {
      if (seq === this.proxySeq) {
        this.activePort = 0;
        this.activeMixedPort = 0;
      }
    }
  }

  private syncDevicesStream(): void {
    const shouldStream = this.shown && this.foreground && this.allowEnabled() &&
      this.conn.coreReady && this.conn.bootId !== '' && this.conn.configRevision > 0;
    if (!shouldStream) {
      this.stopDevicesStream();
      return;
    }
    if (this.socket !== undefined) {
      return;
    }
    const runtime: DiagnosticRuntime = {
      bootId: this.conn.bootId,
      configRevision: this.conn.configRevision
    };
    this.tracked.clear();
    this.lastSampledAt = 0;
    this.socket = createConnectionsStream(
      runtime,
      (frame: DiagnosticConnectionsFrame): void => { this.applyConnectionsFrame(frame); },
      (): void => {}
    );
    this.socket.start(this.context().filesDir);
  }

  private stopDevicesStream(): void {
    const active = this.socket;
    this.socket = undefined;
    active?.stop();
    this.tracked.clear();
    this.lastSampledAt = 0;
    if (this.devices.length > 0) {
      this.devices = [];
    }
  }

  private applyConnectionsFrame(frame: DiagnosticConnectionsFrame): void {
    const elapsedSec = this.lastSampledAt > 0 && frame.sampledAt > this.lastSampledAt ?
      Math.max(0.25, (frame.sampledAt - this.lastSampledAt) / 1000) : 1;
    this.lastSampledAt = frame.sampledAt;
    const speedByIp = new Map<string, number>();

    if (frame.kind === 'snapshot' || frame.kind === 'reset') {
      this.tracked.clear();
      for (const item of frame.live) {
        this.trackConnection(item);
      }
    } else {
      for (const item of frame.opened) {
        this.trackConnection(item);
      }
      for (const delta of frame.traffic) {
        const existing = this.tracked.get(delta.id);
        if (existing !== undefined) {
          const diff = Math.max(0, delta.download - existing.download);
          existing.download = delta.download;
          if (diff > 0 && isLanClientIp(existing.sourceIp, this.lanAddress)) {
            speedByIp.set(existing.sourceIp, (speedByIp.get(existing.sourceIp) ?? 0) + diff / elapsedSec);
          }
        }
      }
      for (const closedId of frame.closed) {
        this.tracked.delete(closedId);
      }
    }

    const counts = new Map<string, number>();
    for (const item of this.tracked.values()) {
      if (!isLanClientIp(item.sourceIp, this.lanAddress)) {
        continue;
      }
      counts.set(item.sourceIp, (counts.get(item.sourceIp) ?? 0) + 1);
    }
    const next: LanClientDevice[] = [];
    counts.forEach((count: number, ip: string): void => {
      next.push({
        ip: ip,
        connections: count,
        downSpeed: Math.round(speedByIp.get(ip) ?? 0)
      });
    });
    next.sort((a: LanClientDevice, b: LanClientDevice): number => {
      if (b.connections !== a.connections) {
        return b.connections - a.connections;
      }
      return a.ip.localeCompare(b.ip);
    });
    this.devices = next;
  }

  private trackConnection(record: DiagnosticConnection): void {
    this.tracked.set(record.id, {
      sourceIp: record.metadata.sourceIP,
      download: record.download
    });
  }

  private async changeAllowLan(isOn: boolean): Promise<void> {
    if (this.allowSaving || isOn === this.allowEnabled()) {
      return;
    }
    const previous = this.effectiveAllow;
    this.allowSaving = true;
    this.effectiveAllow = isOn;
    try {
      await this.conn.changeAllowLan(isOn);
      await this.refreshProxy();
      this.syncDevicesStream();
    } catch (_error) {
      this.effectiveAllow = previous;
      this.toast($r('app.string.dash_lan_failed'));
    } finally {
      this.allowSaving = false;
    }
  }

  private async changeAuthToggle(isOn: boolean): Promise<void> {
    if (this.settingsSaving) {
      return;
    }
    const current = this.general.saved.authentication;
    if (isOn && (current === undefined || current.username === '' || current.password === '')) {
      // 尚未填写用户名或密码时先弹出设置表，满足内核校验要求。
      this.userDraft = current?.username ?? '';
      this.passDraft = current?.password ?? '';
      this.sheetError = '';
      this.sheetKind = 'credentials';
      this.sheetOpen = true;
      return;
    }
    const draft = cloneGeneralForLan(this.general.saved);
    draft.authentication = {
      enabled: isOn,
      username: current?.username ?? '',
      password: current?.password ?? ''
    };
    await this.saveGeneral(draft);
  }

  private async saveGeneral(draft: GeneralSettings): Promise<boolean> {
    this.settingsSaving = true;
    try {
      await this.general.save(this.context(), draft);
      this.authExpanded = this.general.saved.authentication?.enabled === true;
      await this.refreshProxy();
      return true;
    } catch (error) {
      if (this.sheetKind === 'port' && (error as Error).message.includes('general_settings_port_busy')) {
        this.sheetError = $r('app.string.general_port_busy');
      } else {
        this.toast($r('app.string.network_save_failed'));
      }
      return false;
    } finally {
      this.settingsSaving = false;
    }
  }

  private openPortSheet(): void {
    this.portDraft = `${this.configuredPort()}`;
    this.sheetError = '';
    this.sheetKind = 'port';
    this.sheetOpen = true;
  }

  private openUsernameSheet(): void {
    this.userDraft = this.currentUsername();
    this.sheetError = '';
    this.sheetKind = 'username';
    this.sheetOpen = true;
  }

  private openPasswordSheet(): void {
    this.passDraft = '';
    this.sheetError = '';
    this.sheetKind = 'password';
    this.sheetOpen = true;
  }

  private validatePort(raw: string): number {
    const trimmed = raw.trim();
    if (!/^\d+$/.test(trimmed)) {
      return 0;
    }
    const value = Number(trimmed);
    if (!Number.isInteger(value) || value < 1024 || value > 49151) {
      return 0;
    }
    if (value === 19090 || (this.general.saved.controllerSecret !== '' && value === 9090)) {
      return 0;
    }
    return value;
  }

  private async submitPort(): Promise<void> {
    const port = this.validatePort(this.portDraft);
    if (port === 0) {
      this.sheetError = $r('app.string.lan_sharing_port_invalid');
      return;
    }
    if (this.mixedPortBusy() && port === this.conn.skippedMixedPort) {
      this.sheetError = $r('app.string.lan_sharing_mixed_busy', port);
      return;
    }
    const draft = cloneGeneralForLan(this.general.saved);
    const ports = draft.ports ?? defaultGeneralPorts();
    if (port === ports.http || port === ports.socks || port === ports.redir || port === ports.tproxy) {
      this.sheetError = $r('app.string.lan_sharing_port_conflict');
      return;
    }
    ports.mixed = port;
    draft.ports = ports;
    if (await this.saveGeneral(draft)) {
      this.sheetOpen = false;
      this.toast($r('app.string.lan_sharing_saved'));
    }
  }

  private async submitCredentials(): Promise<void> {
    const user = this.userDraft.trim();
    const pass = this.passDraft.trim();
    if (user === '' || user.includes(':') || pass === '') {
      this.sheetError = $r('app.string.lan_sharing_auth_invalid');
      return;
    }
    const draft = cloneGeneralForLan(this.general.saved);
    draft.authentication = { enabled: true, username: user, password: pass };
    if (await this.saveGeneral(draft)) {
      this.sheetOpen = false;
      this.toast($r('app.string.lan_sharing_saved'));
    }
  }

  private async submitUsername(): Promise<void> {
    const user = this.userDraft.trim();
    if (user === '' || user.includes(':')) {
      this.sheetError = $r('app.string.lan_sharing_auth_invalid');
      return;
    }
    const draft = cloneGeneralForLan(this.general.saved);
    const current = draft.authentication ?? { enabled: false, username: '', password: '' };
    draft.authentication = { enabled: current.enabled, username: user, password: current.password };
    if (await this.saveGeneral(draft)) {
      this.sheetOpen = false;
      this.toast($r('app.string.lan_sharing_saved'));
    }
  }

  private async submitPassword(): Promise<void> {
    const pass = this.passDraft.trim();
    if (pass === '') {
      this.sheetError = $r('app.string.lan_sharing_auth_invalid');
      return;
    }
    const draft = cloneGeneralForLan(this.general.saved);
    const current = draft.authentication ?? { enabled: false, username: '', password: '' };
    draft.authentication = { enabled: current.enabled, username: current.username, password: pass };
    if (await this.saveGeneral(draft)) {
      this.sheetOpen = false;
      this.toast($r('app.string.lan_sharing_saved'));
    }
  }

  private async copyAddress(): Promise<void> {
    if (!this.proxyActive() || this.lanAddress === '') {
      return;
    }
    const text = `${this.lanAddress}:${this.activePort}`;
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      await pasteboard.getSystemPasteboard().setData(data);
      this.toast($r('app.string.lan_sharing_copied'));
    } catch (_error) {
      this.toast($r('app.string.dash_copy_failed'));
    }
  }

  private deviceSubtitle(device: LanClientDevice): string {
    const base = uiResourceText(this.getUIContext(), $r('app.string.lan_sharing_device_conns', device.connections));
    if (device.downSpeed > 0) {
      return `${base} · ↓ ${formatSpeed(device.downSpeed)}`;
    }
    return base;
  }

  @Builder
  HeaderTitle() {
    DestinationTitle({ titleText: $r('app.string.tools_lan_sharing') })
  }

  @Builder
  Rule() {
    Divider().color(this.appStyle.palette.divider).margin({ left: 16, right: 16 })
  }

  @Builder
  AddressHeroCard() {
    Row({ space: 14 }) {
      Stack() {
        SymbolIcon({ symbol: this.mixedPortBusy() ? $r('sys.symbol.exclamationmark_triangle') :
          $r('sys.symbol.nearby_devices'), iconSize: this.mixedPortBusy() ? 23 : 26,
          iconColor: this.mixedPortBusy() ? $r('app.color.warning') :
            this.allowEnabled() ? this.appStyle.palette.brand : $r('sys.color.icon_secondary') })
      }
      .width(44)
      .height(44)
      .borderRadius(15)
      .backgroundColor(this.mixedPortBusy() ? $r('app.color.warning_soft') : Color.Transparent)
      .flexShrink(0)

      Column({ space: 3 }) {
        Text(this.proxyAddress())
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(17)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .fontFeature('"tnum" on')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.proxyProtocol())
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(13)
          .fontColor($r('sys.color.font_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      if (this.mixedPortBusy() && (!this.proxyActive() || this.lanAddress === '')) {
        Button({ type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.NORMAL }) {
          Text($r('app.string.lan_sharing_change_port'))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(13)
            .fontWeight(600)
            .fontColor($r('app.color.warning'))
            .maxLines(1)
        }
        .height(40)
        .padding({ left: 12, right: 12 })
        .backgroundColor($r('app.color.warning_soft'))
        .enabled(!this.settingsSaving)
        .accessibilityText(uiResourceText(this.getUIContext(), $r('app.string.lan_sharing_change_port')))
        .onClick((): void => { this.openPortSheet(); })
      } else if (this.allowEnabled() && this.lanAddress !== '') {
        Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.NORMAL }) {
          SymbolIcon({ symbol: $r('sys.symbol.rectangle_on_rectangle'), iconSize: 18, iconColor: this.appStyle.palette.brand })
        }
        .width(40)
        .height(40)
        .backgroundColor(this.appStyle.palette.brandSoft)
        .visibility(this.proxyActive() ? Visibility.Visible : Visibility.Hidden)
        .accessibilityText(uiResourceText(this.getUIContext(), $r('app.string.lan_sharing_copy')))
        .onClick((): void => { this.copyAddress(); })
      }
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 16, bottom: 16 })
    .borderRadius(CARD_RADIUS)
    .backgroundColor(this.appStyle.palette.cardBackground)
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  AuthCredentialRows() {
    this.Rule()
    Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Row({ space: 12 }) {
        Text($r('app.string.lan_sharing_username'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(16)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)
        Text(this.currentUsername() !== '' ? this.currentUsername() : $r('app.string.lan_sharing_unset'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(14)
          .fontColor($r('sys.color.font_secondary'))
          .maxLines(1)
        SymbolIcon({ symbol: $r('sys.symbol.chevron_right'), iconSize: 14, iconColor: $r('sys.color.icon_secondary') })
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
    .onClick((): void => { this.openUsernameSheet(); })

    this.Rule()
    Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Row({ space: 12 }) {
        Text($r('app.string.lan_sharing_password'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(16)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)
        Text(this.hasPassword() ? '••••••' : $r('app.string.lan_sharing_unset'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(14)
          .fontColor($r('sys.color.font_secondary'))
          .maxLines(1)
        SymbolIcon({ symbol: $r('sys.symbol.chevron_right'), iconSize: 14, iconColor: $r('sys.color.icon_secondary') })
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
    .onClick((): void => { this.openPasswordSheet(); })
  }

  @Builder
  SettingRows() {
    Row({ space: 12 }) {
      Text($r('app.string.lan_sharing_allow'))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(16)
        .fontColor($r('sys.color.font_primary'))
        .layoutWeight(1)
      Toggle({ type: ToggleType.Switch, isOn: this.allowEnabled() })
        .accessibilityText(uiResourceText(this.getUIContext(), $r('app.string.lan_sharing_allow')))
        .selectedColor(this.appStyle.palette.brand)
        .enabled(!this.allowSaving)
        .onChange((isOn: boolean): void => { this.changeAllowLan(isOn); })
    }
    .width('100%')
    .constraintSize({ minHeight: 56 })
    .padding({ left: 16, right: 16 })

    this.Rule()
    Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Row({ space: 12 }) {
        Text($r('app.string.lan_sharing_port'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(16)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)
        Text(`${this.configuredPort()}`)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(14)
          .fontFeature('"tnum" on')
          .fontColor(this.mixedPortBusy() ? $r('app.color.warning') : $r('sys.color.font_secondary'))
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
    .onClick((): void => { this.openPortSheet(); })

    this.Rule()
    Row({ space: 12 }) {
      Text($r('app.string.lan_sharing_auth'))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(16)
        .fontColor($r('sys.color.font_primary'))
        .layoutWeight(1)
      Toggle({ type: ToggleType.Switch, isOn: this.authExpanded })
        .accessibilityText(uiResourceText(this.getUIContext(), $r('app.string.lan_sharing_auth')))
        .selectedColor(this.appStyle.palette.brand)
        .enabled(!this.settingsSaving)
        .onChange((isOn: boolean): void => { this.changeAuthToggle(isOn); })
    }
    .width('100%')
    .constraintSize({ minHeight: 56 })
    .padding({ left: 16, right: 16 })

    InlineExpand({
      expanded: this.authExpanded,
      reduceMotion: this.reduceMotion,
      content: (): void => this.AuthCredentialRows()
    })
  }

  @Builder
  DeviceRows() {
    if (this.devices.length === 0) {
      Row() {
        Text(this.conn.coreReady ? $r('app.string.lan_sharing_devices_empty') : $r('app.string.lan_sharing_devices_offline'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(14)
          .fontColor($r('sys.color.font_secondary'))
      }
      .width('100%')
      .constraintSize({ minHeight: 56 })
      .padding({ left: 16, right: 16 })
      .alignItems(VerticalAlign.Center)
    } else {
      ForEach(this.devices, (device: LanClientDevice, index: number) => {
        if (index > 0) {
          this.Rule()
        }
        Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
          Row({ space: 12 }) {
            Stack() {
              SymbolIcon({ symbol: $r('sys.symbol.nearby_devices'), iconSize: 22, iconColor: index === 0 ? this.appStyle.palette.brand : $r('sys.color.icon_secondary') })
            }
            .width(38)
            .height(38)
            .flexShrink(0)

            Column({ space: 2 }) {
              Text(device.ip)
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontFeature('"tnum" on')
                .fontColor($r('sys.color.font_primary'))
                .maxLines(1)
              Text(this.deviceSubtitle(device))
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(12)
                .fontFeature('"tnum" on')
                .fontColor($r('sys.color.font_secondary'))
                .maxLines(1)
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)

            SymbolIcon({ symbol: $r('sys.symbol.chevron_right'), iconSize: 14, iconColor: $r('sys.color.icon_secondary') })
          }
          .width('100%')
          .constraintSize({ minHeight: 60 })
          .padding({ left: 16, right: 16, top: 8, bottom: 8 })
          .alignItems(VerticalAlign.Center)
        }
        .width('100%')
        .padding(0)
        .borderRadius(0)
        .backgroundColor(Color.Transparent)
        .onClick((): void => { this.onOpenDevice(device.ip); })
      }, (device: LanClientDevice): string => device.ip)
    }
  }

  @Builder
  SheetBody() {
    Column({ space: 14 }) {
      if (this.sheetKind === 'port') {
        Text($r('app.string.lan_sharing_port'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(19)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .width('100%')
        TextInput({ text: this.portDraft, placeholder: '7890' })
          .id('lan-sharing-sheet-port')
          .defaultFocus(true)
          .type(InputType.Number)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(16)
          .height(46)
          .borderRadius(12)
          .backgroundColor(this.appStyle.palette.surfaceBlock)
          .onAppear((): void => {
            this.getUIContext().getFocusController().requestFocus('lan-sharing-sheet-port');
          })
          .onChange((value: string): void => {
            this.portDraft = value;
            this.sheetError = '';
          })
          .onSubmit((): void => { this.submitPort(); })
        Text(this.sheetError !== '' ? this.sheetError : $r('app.string.lan_sharing_port_hint'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(12)
          .fontColor(this.sheetError !== '' ? $r('app.color.status_error') : $r('sys.color.font_secondary'))
          .width('100%')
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
            .enabled(!this.settingsSaving)
            .onClick((): void => { this.submitPort(); })
        }
        .width('100%')
      } else if (this.sheetKind === 'credentials') {
        Text($r('app.string.lan_sharing_auth'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(19)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .width('100%')
        TextInput({ text: this.userDraft, placeholder: $r('app.string.lan_sharing_username') })
          .id('lan-sharing-sheet-user')
          .defaultFocus(true)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(15)
          .height(46)
          .borderRadius(12)
          .backgroundColor(this.appStyle.palette.surfaceBlock)
          .onAppear((): void => {
            this.getUIContext().getFocusController().requestFocus('lan-sharing-sheet-user');
          })
          .onChange((value: string): void => {
            this.userDraft = value;
            this.sheetError = '';
          })
        TextInput({ text: this.passDraft, placeholder: $r('app.string.lan_sharing_password') })
          .type(InputType.Password)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(15)
          .height(46)
          .borderRadius(12)
          .backgroundColor(this.appStyle.palette.surfaceBlock)
          .onChange((value: string): void => {
            this.passDraft = value;
            this.sheetError = '';
          })
          .onSubmit((): void => { this.submitCredentials(); })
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
            .enabled(!this.settingsSaving)
            .onClick((): void => { this.submitCredentials(); })
        }
        .width('100%')
      } else if (this.sheetKind === 'username' || this.sheetKind === 'password') {
        Text(this.sheetKind === 'username' ? $r('app.string.lan_sharing_username') : $r('app.string.lan_sharing_password'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(19)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .width('100%')
        TextInput({
          text: this.sheetKind === 'username' ? this.userDraft : this.passDraft,
          placeholder: this.sheetKind === 'username' ? $r('app.string.lan_sharing_username') : $r('app.string.lan_sharing_password')
        })
          .id('lan-sharing-sheet-single')
          .defaultFocus(true)
          .onAppear((): void => {
            this.getUIContext().getFocusController().requestFocus('lan-sharing-sheet-single');
          })
          .type(this.sheetKind === 'password' ? InputType.Password : InputType.Normal)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(15)
          .height(46)
          .borderRadius(12)
          .backgroundColor(this.appStyle.palette.surfaceBlock)
          .onChange((value: string): void => {
            if (this.sheetKind === 'username') {
              this.userDraft = value;
            } else {
              this.passDraft = value;
            }
            this.sheetError = '';
          })
          .onSubmit((): void => {
            if (this.sheetKind === 'username') {
              this.submitUsername();
            } else {
              this.submitPassword();
            }
          })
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
            .enabled(!this.settingsSaving)
            .onClick((): void => {
              if (this.sheetKind === 'username') {
                this.submitUsername();
              } else {
                this.submitPassword();
              }
            })
        }
        .width('100%')
      }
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
        this.refreshState();
      },
      pageHidden: (): void => {
        this.shown = false;
        this.onStateChanged();
      }
    }) {
      Scroll() {
        Column({ space: 16 }) {
          this.AddressHeroCard()
          SettingsSection({
            rows: (): void => this.SettingRows()
          })
          if (this.allowEnabled()) {
            SettingsSection({
              heading: this.devices.length > 0 ?
                $r('app.string.lan_sharing_devices_heading_count', this.devices.length) :
                $r('app.string.lan_sharing_devices_heading'),
              rows: (): void => this.DeviceRows()
            })
          }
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
