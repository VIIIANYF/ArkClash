import { UIContext, curves } from '@kit.ArkUI';
import { AppearanceState, appAppearance } from './AppearanceState';
import { COMPACT_TITLE_SIZE, HEADER_ACTION_SIZE, PAGE_GUTTER } from './Theme';

/** 行在分组卡片里的上下圆角（vp）：首行上圆下直、末行上直下圆、中间行四角直、单行四角圆。 */
export interface RowCornerRadii {
  top: number;
  bottom: number;
}

/** 被点行相对转场宿主容器的几何位置与尺寸（vp），附带采样时的宿主尺寸用于判断是否发生旋转或分屏缩放。 */
export interface RowExpandRect {
  x: number;
  y: number;
  width: number;
  height: number;
  topRadius: number;
  bottomRadius: number;
  hostWidth: number;
  hostHeight: number;
}

export function rowCornerRadii(index: number, count: number, cardRadius: number): RowCornerRadii {
  return {
    top: index === 0 ? cardRadius : 0,
    bottom: index === count - 1 ? cardRadius : 0
  };
}

/** 取 rowId 相对 hostId 容器的位置和大小（vp）；双端都用 windowOffset 相减以兼容沉浸式与自由多窗。 */
export function measureRowRect(ui: UIContext, rowId: string, hostId: string,
  corners: RowCornerRadii): RowExpandRect | undefined {
  try {
    const utils = ui.getComponentUtils();
    const row = utils.getRectangleById(rowId);
    if (row === undefined || row.size.width <= 0 || row.size.height <= 0) {
      return undefined;
    }
    const host = hostId !== '' ? utils.getRectangleById(hostId) : undefined;
    const originX = host !== undefined ? host.windowOffset.x : 0;
    const originY = host !== undefined ? host.windowOffset.y : 0;
    const hostWidth = host !== undefined && host.size.width > 0 ? ui.px2vp(host.size.width) : 0;
    const hostHeight = host !== undefined && host.size.height > 0 ? ui.px2vp(host.size.height) : 0;
    return {
      x: ui.px2vp(row.windowOffset.x - originX),
      y: ui.px2vp(row.windowOffset.y - originY),
      width: ui.px2vp(row.size.width),
      height: ui.px2vp(row.size.height),
      topRadius: corners.top,
      bottomRadius: corners.bottom,
      hostWidth: hostWidth,
      hostHeight: hostHeight
    };
  } catch (e) {
    return undefined;
  }
}

export function isRectVisibleInHost(rect: RowExpandRect): boolean {
  if (rect.width <= 0 || rect.height <= 0) {
    return false;
  }
  if (rect.hostHeight > 0 && (rect.y + rect.height <= 0 || rect.y >= rect.hostHeight)) {
    return false;
  }
  if (rect.hostWidth > 0 && (rect.x + rect.width <= 0 || rect.x >= rect.hostWidth)) {
    return false;
  }
  return true;
}

/**
 * 与 ScrollDestination 共享的目标页可见性遮罩：
 * 外框未铺满屏幕期间把 HdsNavDestination 整棵子树（含原生标题栏与返回键）保持透明，
 * 避免目标页内容露在外框之外或与下层工具页文字叠在一起。
 */
@ObservedV2
export class DestinationMaskState {
  @Trace hiddenRouteId: string = '';
  // pushPath 刚触发、onReady 尚未拿到 navDestinationId 时先按路由名隐藏，杜绝首帧闪出整页。
  @Trace pendingHiddenRoute: string = '';

  clear(): void {
    this.hiddenRouteId = '';
    this.pendingHiddenRoute = '';
  }
}

export const destinationMask: DestinationMaskState = new DestinationMaskState();

type RowTransitionMode = 'none' | 'open' | 'close';

// 打开总时长 420ms = 235ms 外框展开 + 185ms 页面内容淡入。
const OPEN_EXPAND_MS = 235;
const OPEN_SURFACE_DELAY_MS = 15;
const OPEN_SURFACE_MS = 195;
const OPEN_GHOST_OUT_MS = 95;
const OPEN_CONTENT_IN_MS = 185;

// 返回总时长 340ms = 85ms 页面内容（含返回键与正文）淡出 + 255ms 外框收回与行影子淡入。
const CLOSE_CONTENT_OUT_MS = 85;
const CLOSE_SHRINK_MS = 255;
const CLOSE_SURFACE_MS = 215;
const CLOSE_GHOST_DELAY_MS = 25;
const CLOSE_GHOST_IN_MS = 185;

// 与 ScrollDestination / DestinationTitle / ListRow 对齐的标题栏几何（vp）：
// 二级页标题左缘 = PAGE_GUTTER(16) + HEADER_ACTION_SIZE(40) + BACK_TITLE_GAP(12) = 68；
// 列表行标题左缘 = rect.x + padding.left(16) + icon(24) + space(14) = rect.x + 54。
const DESTINATION_TITLE_BAR_HEIGHT = 56;
const DESTINATION_TITLE_LEFT = PAGE_GUTTER + HEADER_ACTION_SIZE + 12;
const ROW_TITLE_INSET = 16 + 24 + 14;
const ROW_TITLE_SIZE = 16;

export interface RowExpandStyle {
  titleLeft: number;
  titleCenterY: number;
  titleSize: number;
  background: ResourceColor;
}

// 超时兜底略长于最慢转场，防止极端掉帧或系统取消回调丢失导致栈锁死。
export const ROW_EXPAND_TIMEOUT_MS = 1200;

interface RowLayerCallbacks {
  onOpen: (rect: RowExpandRect, destId: string, token: number) => void;
  onClose: (rect: RowExpandRect, destId: string, token: number) => void;
  onCancel: () => void;
}

/**
 * 协调 Navigation.customNavContentTransition 与顶层 RowExpandLayer 覆盖层。
 * 用单调递增的 token 区分动画代次，确保快速反向或系统取消时过期回调不会误结束新转场。
 */
@ObservedV2
export class RowExpandController {
  @Trace active: boolean = false;
  @Trace blockTouch: boolean = false;
  // 行影子内部分离控制：图标/右侧值/箭头快速淡出淡入，标题平滑跟随到二级页标题栏位置并放大到 20fp。
  @Trace accessoryAlpha: number = 1;
  @Trace titleAlpha: number = 1;
  @Trace titleScale: number = 1;
  @Trace titleShiftX: number = 0;
  mode: RowTransitionMode = 'none';
  rect: RowExpandRect | undefined = undefined;
  destId: string = '';
  token: number = 0;
  private proxy: NavigationTransitionProxy | undefined = undefined;
  private rectResolver: (() => RowExpandRect | undefined) | undefined = undefined;
  private layer: RowLayerCallbacks | undefined = undefined;

  attachLayer(callbacks: RowLayerCallbacks): void {
    this.layer = callbacks;
  }

  detachLayer(callbacks: RowLayerCallbacks): void {
    if (this.layer === callbacks) {
      this.layer = undefined;
    }
  }

  beginOpen(rect: RowExpandRect, destId: string, proxy: NavigationTransitionProxy): number {
    const prev = this.proxy;
    // 先递增代次再结束旧 proxy：旧 proxy.finishTransition() 会同步触发旧 onTransitionEnd，
    // 若代次未更新，onSystemEnd 会误把 active 置为 false 并吞掉本次转场。
    const token = ++this.token;
    this.mode = 'open';
    this.rect = rect;
    this.destId = destId;
    this.proxy = proxy;
    this.rectResolver = undefined;
    this.blockTouch = true;
    destinationMask.hiddenRouteId = destId;
    destinationMask.pendingHiddenRoute = '';
    if (prev !== undefined) {
      prev.finishTransition();
    }
    if (this.active && this.layer !== undefined) {
      this.layer.onOpen(rect, destId, token);
    } else {
      this.active = true;
    }
    return token;
  }

  beginClose(rect: RowExpandRect, destId: string, proxy: NavigationTransitionProxy,
    resolveRect?: () => RowExpandRect | undefined): number {
    const prev = this.proxy;
    const token = ++this.token;
    this.mode = 'close';
    this.rect = rect;
    this.destId = destId;
    this.proxy = proxy;
    this.rectResolver = resolveRect;
    this.blockTouch = true;
    destinationMask.pendingHiddenRoute = '';
    if (prev !== undefined) {
      prev.finishTransition();
    }
    if (this.active && this.layer !== undefined) {
      this.layer.onClose(rect, destId, token);
    } else {
      this.active = true;
    }
    return token;
  }

  refreshRect(): RowExpandRect | undefined {
    const resolved = this.rectResolver !== undefined ? this.rectResolver() : undefined;
    if (resolved !== undefined) {
      this.rect = resolved;
    }
    return this.rect;
  }

  complete(token: number): void {
    if (token !== this.token) {
      return;
    }
    const proxy = this.proxy;
    this.proxy = undefined;
    this.rectResolver = undefined;
    this.mode = 'none';
    this.destId = '';
    this.blockTouch = false;
    this.active = false;
    destinationMask.clear();
    if (proxy !== undefined) {
      proxy.finishTransition();
    }
  }

  /**
   * 展开动画铺满屏幕后立刻归还 proxy，让 Navigation 在正文淡入阶段即可响应返回，
   * 覆盖层继续留在顶层完成淡出；若用户中途返回，beginClose 会递增 token 接管该覆盖层。
   */
  releaseOpenProxy(token: number): void {
    if (token !== this.token) {
      return;
    }
    this.releaseProxy();
  }

  /** Navigation.onTransitionEnd 兜底清理：若本次代次已超时或被系统中断，立刻复位可见性与覆盖层。 */
  onSystemEnd(token: number): void {
    if (token !== this.token || this.proxy === undefined) {
      return;
    }
    this.proxy = undefined;
    this.rectResolver = undefined;
    this.mode = 'none';
    this.destId = '';
    this.blockTouch = false;
    this.active = false;
    destinationMask.clear();
  }

  cancelImmediately(): void {
    ++this.token;
    this.layer?.onCancel();
    this.releaseProxy();
    this.rectResolver = undefined;
    this.mode = 'none';
    this.destId = '';
    this.blockTouch = false;
    this.active = false;
    destinationMask.clear();
  }

  private releaseProxy(): void {
    const prev = this.proxy;
    this.proxy = undefined;
    if (prev !== undefined) {
      prev.finishTransition();
    }
  }
}

/**
 * 行展开/收回转场覆盖层：叠在 Navigation 之上，仅在工具页行进出二级页的动画期间挂载。
 * 卡片底（cardAlpha）与页面底幕布（pageAlpha）分离，避免容器级 opacity 把底层卡片色乘透出来：
 * - 打开：外框从原行展开并过渡到 pageBackground；行图标/值/箭头快速淡出，行标题随外框滑到二级页标题栏位并放大到 20fp，铺满后与真实标题原位交叉淡接，同时显出返回键与正文。
 * - 返回：先用 pageBackground 幕布快速淡出返回键与正文并接力标题，再隐藏目标页并将外框与标题收回到原行，同时淡回 cardBackground 与行图标/实时值/箭头。
 */
@ComponentV2
export struct RowExpandLayer {
  @Param @Require controller: RowExpandController;
  /** 状态栏避让高度（vp），用于把展开态行标题对齐到二级页标题栏（topInset + 56vp）。 */
  @Param topInset: number = 0;
  @Param sourceStyle: RowExpandStyle | undefined = undefined;
  @BuilderParam ghost: () => void = this.noGhost;
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private frameX: number = 0;
  @Local private frameY: number = 0;
  @Local private frameW: number = 0;
  @Local private frameH: number = 0;
  @Local private radiusTop: number = 0;
  @Local private radiusBottom: number = 0;
  @Local private cardAlpha: number = 0;
  @Local private pageAlpha: number = 0;
  @Local private ghostW: number = 0;
  @Local private ghostH: number = 0;
  @Local private ghostX: number = 0;
  @Local private ghostY: number = 0;
  private hostW: number = 0;
  private hostH: number = 0;
  private mounted: boolean = false;
  private startedToken: number = 0;
  private expandingPhase: boolean = false;
  private callbacks: RowLayerCallbacks = {
    onOpen: (rect: RowExpandRect, destId: string, token: number): void => {
      if (this.mounted && this.hostW > 0 && this.hostH > 0) {
        this.runOpen(rect, destId, token, false);
      }
    },
    onClose: (rect: RowExpandRect, destId: string, token: number): void => {
      if (this.mounted && this.hostW > 0 && this.hostH > 0) {
        this.runClose(rect, destId, token, this.expandingPhase);
      }
    },
    onCancel: (): void => {
      if (!this.mounted) {
        return;
      }
      this.expandingPhase = false;
      this.getUIContext().animateTo({ duration: 0 }, (): void => {
        this.cardAlpha = 0;
        this.pageAlpha = 0;
        this.controller.accessoryAlpha = 0;
        this.controller.titleAlpha = 0;
        this.controller.titleScale = 1;
        this.controller.titleShiftX = 0;
      });
    }
  };

  @Builder
  private noGhost(): void {}

  private expandedGhostY(rowHeight: number): number {
    return this.topInset + DESTINATION_TITLE_BAR_HEIGHT / 2 - (this.sourceStyle?.titleCenterY ?? rowHeight / 2);
  }

  private expandedTitleShiftX(rowX: number): number {
    return DESTINATION_TITLE_LEFT - (rowX + (this.sourceStyle?.titleLeft ?? ROW_TITLE_INSET));
  }

  private expandedTitleScale(): number {
    return COMPACT_TITLE_SIZE / (this.sourceStyle?.titleSize ?? ROW_TITLE_SIZE);
  }

  aboutToAppear(): void {
    this.mounted = true;
    this.controller.attachLayer(this.callbacks);
    const rect = this.controller.rect;
    if (rect === undefined) {
      return;
    }
    this.ghostW = rect.width;
    this.ghostH = rect.height;
    if (rect.hostWidth > 0 && rect.hostHeight > 0) {
      this.hostW = rect.hostWidth;
      this.hostH = rect.hostHeight;
    }
    if (this.controller.mode === 'open') {
      this.frameX = rect.x;
      this.frameY = rect.y;
      this.frameW = rect.width;
      this.frameH = rect.height;
      this.radiusTop = rect.topRadius;
      this.radiusBottom = rect.bottomRadius;
      this.cardAlpha = 1;
      this.pageAlpha = 0;
      this.ghostX = 0;
      this.ghostY = 0;
      this.controller.accessoryAlpha = 1;
      this.controller.titleAlpha = 1;
      this.controller.titleScale = 1;
      this.controller.titleShiftX = 0;
      this.expandingPhase = true;
    } else if (this.controller.mode === 'close') {
      const w = rect.hostWidth > 0 ? rect.hostWidth : 0;
      const h = rect.hostHeight > 0 ? rect.hostHeight : 0;
      this.frameX = 0;
      this.frameY = 0;
      this.frameW = w;
      this.frameH = h;
      this.radiusTop = 0;
      this.radiusBottom = 0;
      this.cardAlpha = 0;
      this.pageAlpha = 0;
      this.ghostX = rect.x;
      this.ghostY = this.expandedGhostY(rect.height);
      this.controller.accessoryAlpha = 0;
      this.controller.titleAlpha = 0;
      this.controller.titleScale = this.expandedTitleScale();
      this.controller.titleShiftX = this.expandedTitleShiftX(rect.x);
      this.expandingPhase = false;
    }
  }

  aboutToDisappear(): void {
    this.mounted = false;
    this.expandingPhase = false;
    this.controller.detachLayer(this.callbacks);
  }

  private startIfReady(): void {
    const rect = this.controller.rect;
    const token = this.controller.token;
    if (rect === undefined || token === this.startedToken || this.hostW <= 0 || this.hostH <= 0) {
      return;
    }
    if (this.controller.mode === 'open') {
      this.runOpen(rect, this.controller.destId, token, true);
    } else if (this.controller.mode === 'close') {
      this.runClose(rect, this.controller.destId, token, false);
    }
  }

  private runOpen(rect: RowExpandRect, destId: string, token: number, initialMount: boolean): void {
    this.startedToken = token;
    this.expandingPhase = true;
    const ui = this.getUIContext();
    const targetGhostX = rect.x;
    const targetGhostY = this.expandedGhostY(rect.height);
    const targetShiftX = this.expandedTitleShiftX(rect.x);
    if (!initialMount) {
      ui.animateTo({ duration: 0 }, (): void => {
        this.frameX = rect.x;
        this.frameY = rect.y;
        this.frameW = rect.width;
        this.frameH = rect.height;
        this.radiusTop = rect.topRadius;
        this.radiusBottom = rect.bottomRadius;
        this.cardAlpha = 1;
        this.pageAlpha = 0;
        this.ghostW = rect.width;
        this.ghostH = rect.height;
        this.ghostX = 0;
        this.ghostY = 0;
        this.controller.accessoryAlpha = 1;
        this.controller.titleAlpha = 1;
        this.controller.titleScale = 1;
        this.controller.titleShiftX = 0;
      });
    }
    destinationMask.hiddenRouteId = destId;

    ui.animateTo({ duration: OPEN_GHOST_OUT_MS, curve: Curve.EaseOut }, (): void => {
      this.controller.accessoryAlpha = 0;
    });
    ui.animateTo({ duration: OPEN_SURFACE_MS, delay: OPEN_SURFACE_DELAY_MS, curve: Curve.EaseOut }, (): void => {
      this.pageAlpha = 1;
    });
    ui.animateTo({
      duration: OPEN_EXPAND_MS,
      curve: curves.cubicBezierCurve(0.25, 0.62, 0.35, 1),
      onFinish: (): void => {
        if (!this.mounted || token !== this.controller.token) {
          return;
        }
        this.expandingPhase = false;
        this.controller.blockTouch = false;
        // 此时 pageAlpha 已为 1 盖住全屏且行标题正好落在二级页标题位；同步撤掉卡片底并显出目标页，
        // 让 pageAlpha 与 titleAlpha 同步淡出，标题保持连续无闪烁，返回键与正文平滑浮现。
        ui.animateTo({ duration: 0 }, (): void => {
          this.cardAlpha = 0;
          this.pageAlpha = 1;
          destinationMask.hiddenRouteId = '';
        });
        // Navigation 在自定义转场 finishTransition 前会吞掉目标页点击，外框铺满后立刻归还 proxy。
        this.controller.releaseOpenProxy(token);
        ui.animateTo({
          duration: OPEN_CONTENT_IN_MS,
          curve: Curve.EaseOut,
          onFinish: (): void => {
            if (!this.mounted || token !== this.controller.token) {
              return;
            }
            this.controller.complete(token);
          }
        }, (): void => {
          this.pageAlpha = 0;
          this.controller.titleAlpha = 0;
        });
      }
    }, (): void => {
      this.frameX = 0;
      this.frameY = 0;
      this.frameW = this.hostW;
      this.frameH = this.hostH;
      this.radiusTop = 0;
      this.radiusBottom = 0;
      this.ghostX = targetGhostX;
      this.ghostY = targetGhostY;
      this.controller.titleScale = this.expandedTitleScale();
      this.controller.titleShiftX = targetShiftX;
    });
  }

  private runClose(rect: RowExpandRect, destId: string, token: number, interruptExpanding: boolean): void {
    this.startedToken = token;
    this.expandingPhase = false;
    const ui = this.getUIContext();
    if (interruptExpanding) {
      // 打开阶段外框还没铺满、目标页仍是透明的，直接从当前位置原路收回，避免跳到全屏再缩。
      this.runCloseShrink(rect, destId, token, true);
      return;
    }
    ui.animateTo({ duration: 0 }, (): void => {
      this.frameX = 0;
      this.frameY = 0;
      this.frameW = this.hostW;
      this.frameH = this.hostH;
      this.radiusTop = 0;
      this.radiusBottom = 0;
      this.cardAlpha = 0;
      this.ghostW = rect.width;
      this.ghostH = rect.height;
      this.ghostX = rect.x;
      this.ghostY = this.expandedGhostY(rect.height);
      this.controller.accessoryAlpha = 0;
      this.controller.titleScale = this.expandedTitleScale();
      this.controller.titleShiftX = this.expandedTitleShiftX(rect.x);
    });
    // 返回键与正文随 pageAlpha 淡出；同时把影子标题接力到 1，确保标题从标题栏无缝跟回原行。
    ui.animateTo({
      duration: CLOSE_CONTENT_OUT_MS,
      curve: curves.cubicBezierCurve(0.4, 0, 1, 1),
      onFinish: (): void => {
        if (!this.mounted || token !== this.controller.token) {
          return;
        }
        const fresh = this.controller.refreshRect() ?? rect;
        this.runCloseShrink(fresh, destId, token, false);
      }
    }, (): void => {
      this.pageAlpha = 1;
      this.controller.titleAlpha = 1;
    });
  }

  private runCloseShrink(rect: RowExpandRect, destId: string, token: number, fromMidFlight: boolean): void {
    const ui = this.getUIContext();
    if (!fromMidFlight) {
      ui.animateTo({ duration: 0 }, (): void => {
        this.cardAlpha = 1;
        destinationMask.hiddenRouteId = destId;
        this.ghostW = rect.width;
        this.ghostH = rect.height;
        this.pageAlpha = 1;
        this.ghostX = rect.x;
        this.ghostY = this.expandedGhostY(rect.height);
        this.controller.accessoryAlpha = 0;
        this.controller.titleAlpha = 1;
        this.controller.titleScale = this.expandedTitleScale();
        this.controller.titleShiftX = this.expandedTitleShiftX(rect.x);
      });
    } else {
      this.cardAlpha = 1;
      destinationMask.hiddenRouteId = destId;
      this.ghostW = rect.width;
      this.ghostH = rect.height;
    }
    ui.animateTo({ duration: CLOSE_SURFACE_MS, curve: Curve.EaseOut }, (): void => {
      this.pageAlpha = 0;
    });
    ui.animateTo({
      duration: CLOSE_GHOST_IN_MS,
      delay: fromMidFlight ? 0 : CLOSE_GHOST_DELAY_MS,
      curve: Curve.EaseOut
    }, (): void => {
      this.controller.accessoryAlpha = 1;
    });
    ui.animateTo({
      duration: CLOSE_SHRINK_MS,
      curve: curves.cubicBezierCurve(0.22, 0.76, 0.28, 1),
      onFinish: (): void => {
        if (!this.mounted || token !== this.controller.token) {
          return;
        }
        this.controller.complete(token);
      }
    }, (): void => {
      this.frameX = rect.x;
      this.frameY = rect.y;
      this.frameW = rect.width;
      this.frameH = rect.height;
      this.radiusTop = rect.topRadius;
      this.radiusBottom = rect.bottomRadius;
      this.ghostX = 0;
      this.ghostY = 0;
      this.controller.titleAlpha = 1;
      this.controller.titleScale = 1;
      this.controller.titleShiftX = 0;
    });
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      Stack({ alignContent: Alignment.TopStart }) {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor(this.sourceStyle?.background ?? this.appStyle.palette.cardBackground)
          .opacity(this.cardAlpha)
          .hitTestBehavior(HitTestMode.None)
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor(this.appStyle.palette.pageBackground)
          .opacity(this.pageAlpha)
          .hitTestBehavior(HitTestMode.None)
        Column() {
          this.ghost()
        }
        .width(this.ghostW)
        .height(this.ghostH)
        .justifyContent(FlexAlign.Center)
        .position({ x: this.ghostX, y: this.ghostY })
        .hitTestBehavior(HitTestMode.None)
      }
      .width(this.frameW)
      .height(this.frameH)
      .position({ x: this.frameX, y: this.frameY })
      .borderRadius({
        topLeft: this.radiusTop,
        topRight: this.radiusTop,
        bottomLeft: this.radiusBottom,
        bottomRight: this.radiusBottom
      })
      .clip(true)
      .hitTestBehavior(HitTestMode.None)
    }
    .width('100%')
    .height('100%')
    .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP])
    .expandSafeArea([SafeAreaType.KEYBOARD])
    .hitTestBehavior(this.controller.blockTouch ? HitTestMode.Block : HitTestMode.None)
    .onAppear((): void => {
      this.startIfReady();
    })
    .onAreaChange((_old: Area, area: Area): void => {
      const w = Number(area.width);
      const h = Number(area.height);
      if (w <= 0 || h <= 0) {
        return;
      }
      this.hostW = w;
      this.hostH = h;
      this.startIfReady();
    })
  }
}
