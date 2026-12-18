// 画中画保活宿主（ADR-0051）：位于 pages/ 层，负责创建 PiPWindow 控制器与自定义状态小窗节点，
// 通过 KeepPipHost 接口注入 BackgroundKeep，保持 client/ 层不依赖 ArkUI 节点与主题模块。
import { common } from '@kit.AbilityKit';
import { BuilderNode, FrameNode, NodeController, PiPWindow, typeNode, UIContext } from '@kit.ArkUI';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { KeepPipEvent, KeepPipHost } from '../client/BackgroundKeep';
import { appAppearance } from '../components/AppearanceState';
import { appLauncherIcon } from '../components/AppLauncherIcon';

const DOMAIN = 0x0A11;
const TAG = 'BackgroundKeep';
const PIP_WIDTH_PX = 480;
const PIP_HEIGHT_PX = 200;

interface PipKeepCardParams {
  traffic: string;
  // 底色与图标经参数传入：BuilderNode 里的全局 @Builder 不追踪状态变化，只随 update() 刷新。
  background: number;
  preview: Resource;
  foreground: Resource;
  bgHex: string;
}

@Builder
function buildPipKeepCard(params: PipKeepCardParams) {
  Row({ space: 12 }) {
    if (params.bgHex === '') {
      Image(params.preview)
        .width(42)
        .height(42)
        .borderRadius(11)
    } else {
      Stack({ alignContent: Alignment.Center }) {
        Row()
          .width(42)
          .height(42)
          .backgroundColor(params.bgHex)
        Image(params.foreground)
          .width(42)
          .height(42)
      }
      .width(42)
      .height(42)
      .borderRadius(11)
      .clip(true)
    }
    Column({ space: 3 }) {
      Row({ space: 6 }) {
        Circle({ width: 7, height: 7 })
          .fill($r('app.color.status_connected'))
          .strokeWidth(0)
        Text($r('app.string.keep_notification_title'))
          .fontFamily(appAppearance.fontFamily)
          .fontSize(15)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('sys.color.font_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Text(params.traffic !== '' ? params.traffic : $r('app.string.run_keep_pip_active'))
        .fontFamily(appAppearance.fontFamily)
        .fontSize(13)
        .fontColor($r('sys.color.font_secondary'))
        .fontFeature('"tnum" on')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
    }
    .alignItems(HorizontalAlign.Start)
    .layoutWeight(1)
  }
  .width('100%')
  .height('100%')
  .padding({ left: 18, right: 18, top: 12, bottom: 12 })
  .alignItems(VerticalAlign.Center)
  .backgroundColor(params.background)
}

class PipKeepNodeController extends NodeController {
  private node: BuilderNode<[PipKeepCardParams]> | null = null;
  private traffic: string = '';

  makeNode(uiContext: UIContext): FrameNode | null {
    if (this.node === null) {
      this.node = new BuilderNode<[PipKeepCardParams]>(uiContext);
      this.node.build(wrapBuilder<[PipKeepCardParams]>(buildPipKeepCard), this.params());
    }
    return this.node.getFrameNode();
  }

  updateTraffic(text: string): void {
    this.traffic = text;
    if (this.node !== null) {
      this.node.update(this.params());
    }
  }

  // 自建节点收不到系统深浅色和语言变化：先下发配置刷新 sys.color 和字符串资源，再按新色板更新底色。
  refreshColors(): void {
    if (this.node !== null) {
      this.node.updateConfiguration();
      this.node.update(this.params());
    }
  }

  private params(): PipKeepCardParams {
    return {
      traffic: this.traffic,
      background: appAppearance.palette.cardBackground,
      preview: appLauncherIcon.currentPreview,
      foreground: appLauncherIcon.currentForeground,
      bgHex: appLauncherIcon.currentBgHex
    };
  }

  dispose(): void {
    if (this.node !== null) {
      this.node.dispose();
      this.node = null;
    }
  }
}

export class PipKeepHost implements KeepPipHost {
  private readonly context: common.UIAbilityContext;
  private readonly uiContext: UIContext;
  private controller?: PiPWindow.PiPController;
  private contentNode?: typeNode.XComponent;
  private xController?: XComponentController;
  private customUi?: PipKeepNodeController;
  private onEvent?: (event: KeepPipEvent) => void;
  private visible: boolean = false;
  private restoring: boolean = false;
  private suppressClose: boolean = false;
  private lastTraffic: string = '';

  constructor(context: common.UIAbilityContext, uiContext: UIContext) {
    this.context = context;
    this.uiContext = uiContext;
  }

  isSupported(): boolean {
    if (!canIUse('SystemCapability.Window.SessionManager')) {
      return false;
    }
    try {
      return PiPWindow.isPiPEnabled();
    } catch (_error) {
      return false;
    }
  }

  async arm(onEvent: (event: KeepPipEvent) => void): Promise<boolean> {
    if (!this.isSupported()) {
      return false;
    }
    if (this.controller !== undefined) {
      this.onEvent = onEvent;
      try {
        this.controller.setAutoStartEnabled(true);
      } catch (_error) {}
      return true;
    }
    this.onEvent = onEvent;
    this.restoring = false;
    this.suppressClose = false;
    try {
      const xController = new XComponentController();
      const contentNode = typeNode.createNode(this.uiContext, 'XComponent', {
        type: XComponentType.SURFACE,
        controller: xController
      });
      const customUi = new PipKeepNodeController();
      customUi.updateTraffic(this.lastTraffic);
      // 不传 navigationId：应用为单 Router 页，从画中画恢复时直接回到当前页面而不缓存旧栈。
      const config: PiPWindow.PiPConfiguration = {
        context: this.context,
        componentController: xController,
        templateType: PiPWindow.PiPTemplateType.VIDEO_LIVE,
        contentWidth: PIP_WIDTH_PX,
        contentHeight: PIP_HEIGHT_PX,
        controlGroups: [],
        customUIController: customUi
      };
      const controller = await PiPWindow.create(config, contentNode);
      this.xController = xController;
      this.contentNode = contentNode;
      this.customUi = customUi;
      this.controller = controller;
      controller.on('stateChange', (state: PiPWindow.PiPState, reason: string): void => {
        this.handleStateChange(state, reason);
      });
      controller.setAutoStartEnabled(true);
      return true;
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'pip create failed %{public}d', (error as BusinessError).code ?? -1);
      await this.disarm();
      return false;
    }
  }

  async startNow(): Promise<boolean> {
    const controller = this.controller;
    if (controller === undefined) {
      return false;
    }
    if (this.visible) {
      return true;
    }
    this.suppressClose = false;
    this.restoring = false;
    try {
      await controller.startPiP();
      return true;
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'pip start failed %{public}d', (error as BusinessError).code ?? -1);
      return false;
    }
  }

  async stopWindow(): Promise<void> {
    const controller = this.controller;
    if (controller === undefined || !this.visible) {
      return;
    }
    this.suppressClose = true;
    try {
      await controller.stopPiP();
    } catch (error) {
      this.suppressClose = false;
      hilog.warn(DOMAIN, TAG, 'pip stop failed %{public}d', (error as BusinessError).code ?? -1);
    }
  }

  async disarm(): Promise<void> {
    const controller = this.controller;
    const customUi = this.customUi;
    const contentNode = this.contentNode;
    const wasVisible = this.visible;
    this.controller = undefined;
    this.customUi = undefined;
    this.contentNode = undefined;
    this.xController = undefined;
    this.onEvent = undefined;
    this.visible = false;
    this.restoring = false;
    this.suppressClose = false;

    if (controller !== undefined) {
      try {
        controller.setAutoStartEnabled(false);
      } catch (_error) {}
      try {
        controller.off('stateChange');
      } catch (_error) {}
      if (wasVisible) {
        try {
          await controller.stopPiP();
        } catch (_error) {}
      }
    }
    customUi?.dispose();
    contentNode?.dispose();
  }

  updateTraffic(text: string): void {
    this.lastTraffic = text;
    this.customUi?.updateTraffic(text);
  }

  refreshColors(): void {
    this.customUi?.refreshColors();
  }

  private handleStateChange(state: PiPWindow.PiPState, reason: string): void {
    hilog.info(DOMAIN, TAG, 'pip state %{public}d (%{public}s)', state, reason);
    if (state === PiPWindow.PiPState.ABOUT_TO_RESTORE) {
      this.restoring = true;
      return;
    }
    if (state === PiPWindow.PiPState.STARTED) {
      this.visible = true;
      this.restoring = false;
      this.suppressClose = false;
      this.onEvent?.('started');
      return;
    }
    if (state === PiPWindow.PiPState.STOPPED) {
      const wasRestoring = this.restoring;
      const suppressed = this.suppressClose;
      this.visible = false;
      this.restoring = false;
      this.suppressClose = false;
      if (!suppressed) {
        this.onEvent?.(wasRestoring ? 'restored' : 'closed');
      }
      return;
    }
    if (state === PiPWindow.PiPState.ERROR) {
      this.visible = false;
      this.restoring = false;
      this.suppressClose = false;
      this.onEvent?.('error');
    }
  }
}
