import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { common } from '@kit.AbilityKit';
import { connection, Connection, ConnectionState } from '../../client/Connection';
import { getMainGroup, GroupSummary } from '../../client/Controller';
import { traffic, Traffic } from '../../client/Traffic';
import { formatSpeed } from '../../components/Format';
import { displayNodeText } from '../../components/NodeRegion';
import {
  homeForwardInterrupted, homeHasPendingCleanup, homeRunActionLabel, homeRunFailureMessage,
  homeRuntimeAppearsStarted, homeShouldStopRuntime
} from './HomeRunControls';
import { SymbolIcon } from '../../components/SymbolIcon';
import { INTERACTIVE_FRAME_RATE } from '../../components/Motion';
import { curves } from '@kit.ArkUI';

const BUTTON_SIZE = 40;
const PLAY_SIZE = 22;
const STOP_SIZE = 16;
const STOP_RADIUS = 4;
// 开 / 关按钮的动画（设计稿「首页」底栏按钮）：实底以弹簧从中心放大，播放图标旋转缩没、停止方块反向旋转弹出，
// 连接中一圈进度环，连上的一瞬间一圈光环向外扩散，按下时整体轻轻缩一下再弹回。
const BUTTON_SPRING: ICurve = curves.springMotion(0.42, 0.74);
const PRESS_SPRING: ICurve = curves.springMotion(0.3, 0.8);
const PULSE_MS = 640;

// 迷你栏会随页签栏重建，切换中要显示的节点名按配置缓存在模块里。
let lastNode: string = '';
let lastNodeProfile: string = '';

/**
 * 悬浮页签栏旁的迷你栏，对应音乐应用的「正在播放」。收起时只露出最左边的连接按钮；
 * 页面滚动、页签栏收起时展开，显示状态、当前节点和实时速率。
 */
@ComponentV2
export struct ConnectionBar {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param expanded: boolean = false;
  @Param visible: boolean = false;
  @Param profileId: string = '';
  @Param motionEnabled: boolean = true;
  @Event onOpen: () => void = () => {};
  @Local conn: Connection = connection;
  @Local stats: Traffic = traffic;
  @Local group: GroupSummary | undefined = undefined;
  @Local private pressed: boolean = false;
  @Local private pulseScale: number = 1;
  @Local private pulseAlpha: number = 0;
  private context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
  private generation: number = 0;
  private groupProfile: string = '';
  private pulseTimer: number = -1;

  aboutToDisappear(): void {
    if (this.pulseTimer >= 0) { clearTimeout(this.pulseTimer); }
  }

  // 连上的一瞬间放一圈扩散的光环。监听回调里改的状态不进动画事务，跳出回调再开始。
  @Monitor('conn.connected')
  onConnectedChanged(monitor: IMonitor): void {
    if (!this.motionEnabled || this.conn.connected !== true || monitor.value()?.before === true) { return; }
    if (this.pulseTimer >= 0) { clearTimeout(this.pulseTimer); }
    this.pulseScale = 1;
    this.pulseAlpha = 0.45;
    this.pulseTimer = setTimeout((): void => {
      this.pulseTimer = -1;
      this.getUIContext().animateTo({
        duration: PULSE_MS, curve: Curve.EaseOut, expectedFrameRateRange: INTERACTIVE_FRAME_RATE
      }, (): void => {
        this.pulseScale = 1.7;
        this.pulseAlpha = 0;
      });
    }, 0);
  }

  // 已连接并且不在切换中：整圆填主题色，显示停止方块。
  private isOn(): boolean {
    return !this.conn.busy && this.connectedLike();
  }

  private spring(): AnimateParam {
    return this.motionEnabled ? { curve: BUTTON_SPRING, expectedFrameRateRange: INTERACTIVE_FRAME_RATE } :
      { duration: 0 };
  }

  @Monitor('expanded', 'profileId', 'conn.state', 'conn.coreReady', 'conn.routeRevision', 'conn.mode')
  refresh(): void {
    const generation = ++this.generation;
    const profile = this.profileId;
    // 同配置在线刷新保留上次节点名，新结果到达后再原地替换，避免闪成「已连接」。
    if (!this.conn.coreReady || profile !== this.groupProfile || this.conn.mode === 'direct') {
      this.group = undefined;
      this.groupProfile = profile;
    }
    if (this.expanded && this.conn.coreReady && this.conn.mode !== 'direct') {
      getMainGroup(this.context.filesDir).then((group: GroupSummary | undefined): void => {
        if (generation === this.generation && this.expanded && this.conn.coreReady) {
          this.group = group;
          this.groupProfile = profile;
          if (group !== undefined && group.node !== '') {
            lastNode = group.node;
            lastNodeProfile = profile;
          }
        }
      }).catch(() => {});
    }
  }

  build() {
    Row({ space: 2 }) {
      // 迷你栏重建时也能在首帧居中，展开时按钮仍在左端等高的正方形内。
      Stack({ alignContent: Alignment.Center }) {
        Button({ type: ButtonType.Circle }) {
          Stack() {
            // 实底：连上时从中心弹开，断开时缩回
            Row()
              .width('100%')
              .height('100%')
              .borderRadius(BUTTON_SIZE)
              .backgroundColor(this.appStyle.palette.brand)
              .opacity(this.isOn() ? 1 : 0)
              .scale(this.isOn() ? { x: 1, y: 1 } : { x: 0.6, y: 0.6 })
              .animation(this.spring())
            // 播放图标：连上时旋转着缩没；切换中变淡，外面套进度环
            SymbolIcon({ symbol: $r('sys.symbol.play_fill'), iconSize: PLAY_SIZE, iconColor: this.appStyle.palette.brand })
              .opacity(this.isOn() ? 0 : (this.conn.busy ? 0.35 : 1))
              .scale(this.isOn() ? { x: 0.3, y: 0.3 } : { x: 1, y: 1 })
              .rotate({ angle: this.isOn() ? 90 : 0 })
              .animation(this.spring())
            // 系统图标库没有实心停止图标，直接画圆角方块；断开时反向旋转着缩没
            Row()
              .width(STOP_SIZE)
              .height(STOP_SIZE)
              .borderRadius(STOP_RADIUS)
              .backgroundColor(this.appStyle.palette.onBrand)
              .opacity(this.isOn() ? 1 : 0)
              .scale(this.isOn() ? { x: 1, y: 1 } : { x: 0.3, y: 0.3 })
              .rotate({ angle: this.isOn() ? 0 : -90 })
              .animation(this.spring())
            if (this.conn.busy) {
              LoadingProgress()
                .width('100%')
                .height('100%')
                .color(this.appStyle.palette.brand)
                .transition(this.motionEnabled ? TransitionEffect.OPACITY.animation({ duration: 220 }) : TransitionEffect.IDENTITY)
            }
          }
          .width(BUTTON_SIZE)
          .height(BUTTON_SIZE)
          .scale(this.pressed && this.motionEnabled ? { x: 0.9, y: 0.9 } : { x: 1, y: 1 })
          .animation(this.motionEnabled ? { curve: PRESS_SPRING, expectedFrameRateRange: INTERACTIVE_FRAME_RATE } :
            { duration: 0 })
        }
        // 单独露出时整个圆钮就是按钮，连接后整圆填主题色；展开成迷你栏时缩成左端的小圆。
        .width(this.expanded ? BUTTON_SIZE : '100%')
        .height(this.expanded ? BUTTON_SIZE : '100%')
        .padding(0)
        .backgroundColor(!this.isOn() && this.expanded ? this.appStyle.palette.brandSoft : Color.Transparent)
        .onTouch((event: TouchEvent): void => {
          if (event.type === TouchType.Down) { this.pressed = true; }
          else if (event.type === TouchType.Up || event.type === TouchType.Cancel) { this.pressed = false; }
        })
        .enabled(this.conn.state !== ConnectionState.Disconnecting)
        .accessibilityText(homeRunActionLabel(this.conn.intent, this.conn.forward, this.conn.listenersOpen,
          this.conn.tunAttached, this.conn.vpnCreated, this.conn.hostState))
        .onClick((): void => {
          const shouldStop = homeShouldStopRuntime(this.conn.intent, this.conn.forward, this.conn.listenersOpen,
            this.conn.tunAttached, this.conn.vpnCreated, this.conn.hostState);
          const operation = shouldStop ? this.conn.disconnect(this.context) : this.conn.connect(this.context);
          operation.catch((error: Error): void => {
            if (this.visible) {
              const message = homeRunFailureMessage(error.message, this.cleanupPending(),
                shouldStop ? $r('app.string.dash_vpn_stop_failed') : $r('app.string.dash_vpn_connect_failed'));
              this.getUIContext().getPromptAction().showToast({ message: message, duration: 4000 });
            }
          });
        })
        // 连上时向外扩散的光环，不拦截点击
        Row()
          .width(this.expanded ? BUTTON_SIZE : '100%')
          .height(this.expanded ? BUTTON_SIZE : '100%')
          .border({ width: 2, color: this.appStyle.palette.brand, radius: 100 })
          .scale({ x: this.pulseScale, y: this.pulseScale })
          .opacity(this.pulseAlpha)
          .hitTestBehavior(HitTestMode.None)
      }
      .height('100%')
      .aspectRatio(1)

      if (this.expanded) {
        Column({ space: 2 }) {
          Text(this.primaryText())
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(14)
            .lineHeight(18)
            .height(18)
            .fontWeight(600)
            .fontColor($r('sys.color.font_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.secondaryText())
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(12)
            .lineHeight(16)
            .height(16)
            .fontColor($r('sys.color.font_secondary'))
            .fontFeature('"tnum" on')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        .margin({ right: 12 })
        .onClick(() => this.onOpen())
      }
    }
    .height('100%')
  }

  private connectedLike(): boolean {
    return homeRuntimeAppearsStarted(this.conn.intent, this.conn.forward, this.conn.listenersOpen,
      this.conn.tunAttached, this.conn.vpnCreated, this.conn.hostState) ||
      this.conn.state === ConnectionState.Disconnecting;
  }

  private cleanupPending(): boolean {
    return homeHasPendingCleanup(this.conn.forward, this.conn.listenersOpen, this.conn.tunAttached,
      this.conn.vpnCreated, this.conn.hostState);
  }

  private interrupted(): boolean {
    return homeForwardInterrupted(this.conn.forward, this.conn.hostState);
  }

  private primaryText(): ResourceStr {
    if (this.conn.hostState === 'unknown' && !this.conn.busy) {
      return $r('app.string.dash_runtime_unknown');
    }
    if (this.cleanupPending() && this.conn.state !== ConnectionState.Disconnecting) {
      return $r('app.string.dash_cleanup_required');
    }
    if (this.interrupted() && this.conn.state !== ConnectionState.Disconnecting) {
      return $r('app.string.dash_vpn_interrupted');
    }
    // 断开后内核可能仍在运行，第一行只在已连接时放节点名。
    if (this.conn.connected && this.group !== undefined) {
      return displayNodeText(this.group.node);
    }
    switch (this.conn.state) {
      case ConnectionState.Connecting:
        return $r('app.string.status_connecting');
      case ConnectionState.Connected:
        return $r('app.string.status_connected');
      case ConnectionState.Disconnecting:
        return $r('app.string.status_disconnecting');
      default:
        return $r('app.string.status_disconnected');
    }
  }

  private secondaryText(): ResourceStr {
    if (this.conn.hostState === 'unknown' && !this.conn.busy) {
      return $r('app.string.dash_runtime_tap_to_confirm');
    }
    if (this.cleanupPending() && this.conn.state !== ConnectionState.Disconnecting) {
      return $r('app.string.dash_stop_retry');
    }
    if (this.interrupted() && this.conn.state !== ConnectionState.Disconnecting) {
      return $r('app.string.action_disconnect');
    }
    // 切换中第一行是状态，这一行放节点名。
    if (this.conn.busy) {
      return lastNodeProfile === this.profileId && lastNode !== '' ? displayNodeText(lastNode) :
        $r('app.string.node_after_connect');
    }
    if (!this.conn.connected) {
      return $r('app.string.bar_tap_to_connect');
    }
    return this.stats.stale ? $r('app.string.bar_traffic_stale') :
      `↓ ${formatSpeed(this.stats.down)}  ↑ ${formatSpeed(this.stats.up)}`;
  }
}
