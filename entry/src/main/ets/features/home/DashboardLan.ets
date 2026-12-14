import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { AppGlyph } from '../../components/AppGlyph';
import { common } from '@kit.AbilityKit';
import { connection, Connection } from '../../client/Connection';
import { getAllowLan, getProxyPort } from '../../client/Controller';
import { GeneralSettingsState, generalSettingsState } from '../../client/GeneralSettings';
import { DASHBOARD_CARD } from '../../components/Theme';
import { DashboardCardHeader } from './DashboardCardHeader';
import { copyText } from './DashboardCopy';
import { dashboardLink, DashboardLink } from './DashboardLink';
import { dashboardSettings, DashboardSettings } from './DashboardSettings';
import { LanNetwork, lanNetwork } from '../../client/LanAddress';

/** 内网 IP 与局域网共享卡：上半区展示本机内网地址、网络名与 IPv6 状态，下半区控制局域网共享并支持复制代理地址。 */
@ComponentV2
export struct DashboardLan {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param visible: boolean = false;
  @Param interactive: boolean = true;
  @Param motionEnabled: boolean = false;
  @Param routeRevision: string = '';
  @Local conn: Connection = connection;
  // 局域网共享状态跟随隔帧的连接状态（DashboardLink），连接、断开那一帧不重算这张卡。
  @Local link: DashboardLink = dashboardLink;
  @Local settings: DashboardSettings = dashboardSettings;
  @Local private general: GeneralSettingsState = generalSettingsState;
  @Local network?: LanNetwork = undefined;
  @Local failed: boolean = false;
  @Local port: number = 0;
  @Local effectiveAllow: boolean = false;
  @Local changing: boolean = false;
  private networkGeneration: number = 0;
  private proxyGeneration: number = 0;
  private context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;

  aboutToAppear(): void {
    this.refreshNetwork();
    this.refreshProxy();
  }

  aboutToDisappear(): void {
    this.networkGeneration++;
    this.proxyGeneration++;
  }

  @Monitor('visible', 'conn.state', 'routeRevision')
  syncNetwork(): void {
    this.refreshNetwork();
  }

  @Monitor('visible', 'conn.state', 'conn.coreReady', 'conn.configRevision', 'conn.allowLan', 'link.connected',
    'general.saved')
  syncProxy(): void {
    if (!this.changing) {
      this.refreshProxy();
    }
  }

  private async refreshNetwork(): Promise<void> {
    const generation = ++this.networkGeneration;
    if (!this.visible) {
      return;
    }
    this.failed = false;
    try {
      const network = await lanNetwork();
      if (generation === this.networkGeneration) {
        this.network = network;
      }
    } catch (e) {
      if (generation === this.networkGeneration) {
        this.failed = true;
      }
    }
  }

  private async refreshProxy(): Promise<void> {
    const generation = ++this.proxyGeneration;
    if (!this.visible) {
      return;
    }
    if (!this.link.connected) {
      this.port = 0;
      this.effectiveAllow = false;
      return;
    }
    try {
      const port = await getProxyPort(this.context.filesDir);
      const allow = await getAllowLan(this.context.filesDir);
      if (generation === this.proxyGeneration) {
        this.port = port;
        this.effectiveAllow = allow;
      }
    } catch (e) {
      // 在线刷新偶发失败时保留已有端口与状态，避免界面闪回「未开放端口」。
    }
  }

  private async changeAllow(allow: boolean): Promise<void> {
    if (!this.interactive || this.changing || allow === this.desired()) {
      return;
    }
    const previous = this.effectiveAllow;
    this.changing = true;
    this.effectiveAllow = allow;
    try {
      await this.conn.changeAllowLan(allow);
      if (this.conn.connected) {
        if (this.port <= 0) {
          this.port = await getProxyPort(this.context.filesDir);
        }
        const effective = await getAllowLan(this.context.filesDir);
        this.effectiveAllow = effective;
        if (effective !== allow) {
          throw new Error('allow-lan not applied');
        }
      }
    } catch (e) {
      this.effectiveAllow = previous;
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.dash_lan_failed') });
    } finally {
      this.changing = false;
    }
  }

  private desired(): boolean {
    return this.conn.allowLan ?? this.effectiveAllow;
  }

  private proxyActive(): boolean {
    return this.link.connected && this.effectiveAllow && this.port > 0;
  }

  private address(): ResourceStr {
    // 隐藏 IP 开关同时遮蔽内网 IP；刷新失败时保留已有的内网地址。
    if (this.settings.hideIp) {
      return '*****';
    }
    if (this.network !== undefined) {
      return this.network.address || $r('app.string.no_network');
    }
    return this.failed ? $r('app.string.dash_lan_failed') : '';
  }

  private networkName(): ResourceStr {
    if (this.failed) {
      return $r('app.string.dash_retry');
    }
    if (this.network?.bearer === 'wifi') {
      return this.network.ssid === '' ? 'Wi-Fi' : `Wi-Fi · ${this.network.ssid}`;
    }
    if (this.network?.bearer === 'ethernet') {
      return $r('app.string.dash_lan_ethernet');
    }
    return this.network?.bearer === 'cellular' ? $r('app.string.dash_lan_cellular') : '—';
  }

  private proxyDetail(): ResourceStr {
    if (!this.desired()) {
      return $r('app.string.lan_proxy_off');
    }
    if (!this.link.connected) {
      return $r('app.string.lan_proxy_pending');
    }
    if (this.port <= 0) {
      return $r('app.string.dash_lan_no_port');
    }
    if (!this.settings.hideIp && this.network !== undefined && this.network.address !== '') {
      return `${this.network.address}:${this.port}`;
    }
    return $r('app.string.dash_lan_port', this.port);
  }

  private tapAddress(): void {
    if (!this.interactive) {
      return;
    }
    if (this.failed) {
      this.refreshNetwork();
    } else if (!this.settings.hideIp && this.network !== undefined && this.network.address !== '') {
      copyText(this.getUIContext(), this.network.address);
    }
  }

  private async copyProxy(): Promise<void> {
    if (!this.interactive || this.settings.hideIp || !this.proxyActive()) {
      return;
    }
    try {
      const address = this.network !== undefined && this.network.address !== '' ?
        this.network.address : (await lanNetwork()).address;
      if (address !== '') {
        await copyText(this.getUIContext(), `${address}:${this.port}`);
      }
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.dash_copy_failed') });
    }
  }

  build() {
    Column() {
      Column() {
        DashboardCardHeader({ title: $r('app.string.card_lan_ip'), glyph: 'devices' })
        Row({ space: 12 }) {
          Column() {
            if (this.network === undefined && !this.failed && !this.settings.hideIp) {
              Row() {
                Row()
                  .width(148)
                  .height(18)
                  .borderRadius(4)
                  .backgroundColor(this.appStyle.palette.track)
                  .opacity(0.55)
              }
              .width('100%')
              .height(24)
              .alignItems(VerticalAlign.Center)
            } else {
              Text(this.address())
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(19)
                .minFontSize(14)
                .maxFontSize(19)
                .heightAdaptivePolicy(TextHeightAdaptivePolicy.MIN_FONT_SIZE_FIRST)
                .lineHeight(24)
                .height(24)
                .width('100%')
                .fontWeight(600)
                .letterSpacing(-0.2)
                .fontFeature('"tnum" on')
                .fontColor(this.failed && this.network === undefined && !this.settings.hideIp ?
                  $r('app.color.status_error') : $r('sys.color.font_primary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            Text(this.networkName())
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(13)
              .lineHeight(18)
              .height(18)
              .width('100%')
              .fontColor(this.failed ? this.appStyle.palette.brand : $r('sys.color.font_secondary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .margin({ top: 3 })
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          // 右侧 IPv6 状态胶囊：整行布局下与地址并排，完整展示 Wi-Fi 名称且高度紧凑。
          Row({ space: 5 }) {
            Row()
              .width(6)
              .height(6)
              .borderRadius(3)
              .backgroundColor(this.network?.ipv6 ? $r('app.color.success_foreground') : $r('sys.color.font_tertiary'))
              .animation({ duration: this.motionEnabled ? 200 : 0, curve: Curve.EaseOut })
            Text(this.network?.ipv6 ? $r('app.string.dash_lan_ipv6') : $r('app.string.dash_lan_no_ipv6'))
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(12)
              .lineHeight(16)
              .height(16)
              .fontWeight(600)
              .fontColor(this.network?.ipv6 ? $r('app.color.success_foreground') : $r('sys.color.font_tertiary'))
              .maxLines(1)
          }
          .height(26)
          .padding({ left: 10, right: 10 })
          .borderRadius(13)
          .backgroundColor(this.network?.ipv6 ? $r('app.color.success_soft') : this.appStyle.palette.tileBackground)
          .alignItems(VerticalAlign.Center)
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
        .margin({ top: 12 })
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .accessibilityDescription($r('app.string.dash_copy_address'))
      .onClick((): void => { this.tapAddress(); })

      // 下半区局域网共享条：左侧点按复制代理地址，右侧独立开关避免事件冲突。
      Row({ space: 10 }) {
        Row({ space: 10 }) {
          AppGlyph({
            name: 'wifi',
            iconSize: 18,
            iconColor: this.proxyActive() ? this.appStyle.palette.brand : $r('sys.color.font_secondary')
          })
          Column({ space: 2 }) {
            Text($r('app.string.tools_lan_sharing'))
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(13.5)
              .lineHeight(18)
              .height(18)
              .width('100%')
              .fontWeight(600)
              .fontColor($r('sys.color.font_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(this.proxyDetail())
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(12)
              .lineHeight(16)
              .height(16)
              .width('100%')
              .fontFeature('"tnum" on')
              .fontColor(this.desired() ? $r('sys.color.font_secondary') : $r('sys.color.font_tertiary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
        }
        .layoutWeight(1)
        .alignItems(VerticalAlign.Center)
        .accessibilityDescription($r('app.string.dash_lan_proxy_hint'))
        .onClick((): void => { this.copyProxy(); })

        Toggle({ type: ToggleType.Switch, isOn: this.desired() })
          .selectedColor(this.appStyle.palette.brand)
          .enabled(this.interactive && !this.changing)
          .accessibilityText($r('app.string.tools_lan_sharing'))
          .onChange((allow: boolean): void => { this.changeAllow(allow); })
      }
      .width('100%')
      .constraintSize({ minHeight: 56 })
      .padding({ left: 12, right: 12, top: 10, bottom: 10 })
      .borderRadius(16)
      .backgroundColor(this.appStyle.palette.tileBackground)
      .alignItems(VerticalAlign.Center)
      .margin({ top: 12 })
    }
    .alignItems(HorizontalAlign.Start)
    .attributeModifier(DASHBOARD_CARD)
    .backgroundColor(this.appStyle.palette.cardBackground)
  }
}
