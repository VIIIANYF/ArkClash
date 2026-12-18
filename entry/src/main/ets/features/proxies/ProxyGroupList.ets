import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { ComponentContent, curves, FrameCallback, UIUtils } from '@kit.ArkUI';
import { EmptyState } from '../../components/EmptyState';
import { FLOATING_BAR_INSET, PAGE_GUTTER } from '../../components/Theme';
import { ProxyBrowser, ProxyLane } from './Proxies';
import { PROXY_FOLD_CURVE, ProxyGroupHeader } from './ProxyGroupHeader';
import {
  PROXY_GROUP_GAP, PROXY_GROUP_RADIUS, PROXY_LANE_GAP, proxyBodySide, proxyBodyTop, proxyHeaderHeight, proxyRowExtent,
  proxyTextScale
} from './ProxyMetrics';
import { ProxyNodeLine } from './ProxyNodeLine';
import { ProxyStateCard } from './ProxyStateCard';
import { ProxyGroupView, ProxyListEnv, ProxyLocateTarget, ProxyNodeRow } from './ProxyView';

// 对齐 FlClash 的 Curves.easeOutCubic 控制点，避免在点击或滚动回调里重复创建曲线。
const PROXY_LOCATE_CURVE = curves.cubicBezierCurve(0.215, 0.61, 0.355, 1);
const PROXY_LOCATE_FALLBACK_VIEWPORT = 640;
const PROXY_LOCATE_GLIDE_MS = 280;
// 折叠弹簧优先请求高刷，兼容 LTPO 触控升频结束后维持跟手帧率。
const PROXY_FOLD_FRAME_RATE: ExpectedFrameRateRange = { min: 60, max: 120, expected: 120 };

class LocateFrame extends FrameCallback {
  private action: () => void;

  constructor(action: () => void) {
    super();
    this.action = action;
  }

  onFrame(_frameTimeInNano: number): void {
    this.action();
  }
}

// 逐帧更新布局高度；普通 height 动画只插值绘制尺寸，不能驱动懒加载列表逐帧排版。
@AnimatableExtend(ListItem)
function proxyPanelHeight(value: number) {
  .height(value)
}

@ComponentV2
export struct ProxyGroupList {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require browser: ProxyBrowser;
  @Param @Require lane: ProxyLane;
  @Param gutter: number = PAGE_GUTTER;
  @Event onInteract: () => void = () => {};
  @Param @Require scroller: Scroller;
  @Param active: boolean = false;
  @Param contentInset: number = 0;
  @Param motionEnabled: boolean = false;
  @Param showDirectMode: boolean = false;
  @Param modeBusy: boolean = false;
  @Event onRuleMode: () => void = () => {};
  @Event onListScroll: (offset: number, source: ScrollSource) => void = () => {};
  @Event onScrollerReady: () => void = () => {};
  @Event onScrollerRelease: () => void = () => {};
  @Event onNodeActions: (group: string, node: string) => void = () => {};
  @Local movingGroup: ProxyGroupView | undefined = undefined;
  @Local viewportHeight: number = 0;
  private textScale: number = 1;
  private listBound: boolean = false;
  private listDragging: boolean = false;
  private listScrolling: boolean = false;
  private revealDragged: boolean = false;
  private pendingFinishGroup: ProxyGroupView | undefined = undefined;
  private lastScrollOffset: number = 0;
  private locateTargetOffset: number | undefined = undefined;
  private locateGeneration: number = 0;
  // 组标题挂在分组外单独建一次，避免分组属性变化时把标题整个重建。
  private headers: Map<string, ComponentContent<ProxyHeaderSlot>> = new Map<string, ComponentContent<ProxyHeaderSlot>>();
  private headerSlots: Map<string, ProxyHeaderSlot> = new Map<string, ProxyHeaderSlot>();
  private headerEnv: ProxyHeaderEnv = new ProxyHeaderEnv();
  private listEnv: ProxyListEnv = new ProxyListEnv();
  private headerActions: ProxyHeaderActions = {
    toggle: (group: ProxyGroupView): void => this.toggleGroup(group),
    locate: (group: ProxyGroupView): void => this.locate(group),
    test: (group: ProxyGroupView): void => {
      if (this.canUse(group)) {
        this.browser.test(group.name);
      }
    },
    clearPin: (group: ProxyGroupView): void => {
      if (this.canUse(group)) {
        this.browser.clearPin(group.name);
      }
    }
  };

  aboutToAppear(): void {
    this.textScale = proxyTextScale(this.getUIContext());
    this.syncHeaderEnv();
  }

  @Monitor('browser', 'active', 'motionEnabled', 'gutter', 'viewportHeight', 'contentInset')
  syncHeaderEnv(): void {
    const env = this.headerEnv;
    env.browser = this.browser;
    env.active = this.active;
    env.motionEnabled = this.motionEnabled;
    env.viewportHeight = this.viewportHeight;
    env.contentInset = this.contentInset;
    env.headerExtent = this.headerExtent();
    env.textScale = this.textScale;
    this.listEnv.wide = this.gutter !== PAGE_GUTTER;
    this.listEnv.active = this.active;
    this.listEnv.motionEnabled = this.motionEnabled;
    this.listEnv.textScale = this.textScale;
  }

  private headerFor(group: ProxyGroupView): ComponentContent<ProxyHeaderSlot> {
    const content = this.headers.get(group.key);
    const slot = this.headerSlots.get(group.key);
    if (content !== undefined && slot !== undefined) {
      if (slot.group !== group) {
        const next = new ProxyHeaderSlot(group, this.headerEnv, this.headerActions);
        this.headerSlots.set(group.key, next);
        content.update(next);
      }
      return content;
    }
    const next = new ProxyHeaderSlot(group, this.headerEnv, this.headerActions);
    const created = new ComponentContent<ProxyHeaderSlot>(this.getUIContext(), wrapBuilder(proxyHeaderSlot), next);
    this.headers.set(group.key, created);
    this.headerSlots.set(group.key, next);
    return created;
  }

  private dropHeader(key: string): void {
    this.headers.get(key)?.dispose();
    this.headers.delete(key);
    this.headerSlots.delete(key);
  }

  aboutToDisappear(): void {
    this.stopLocateScroll();
    this.listBound = false;
    this.finishReveal(false);
    Array.from(this.headers.keys()).forEach((key: string): void => this.dropHeader(key));
    this.onScrollerRelease();
  }

  @Monitor('active', 'motionEnabled', 'browser.query', 'browser.appearance.style', 'contentInset', 'showDirectMode',
    'browser.layoutVersion')
  settleReveal(): void {
    // Monitor可能由外层applySync触发；这里只清视觉状态，交给外层提交。
    this.stopLocateScroll();
    this.finishReveal(false);
    this.syncFloating();
  }

  // 组标题由 ComponentContent 单独构建，不随系统深浅色或语言切换刷新 sys.color 和字符串资源，需手动下发配置变化。
  @Monitor('appStyle.configEpoch')
  refreshHeaderConfig(): void {
    this.headers.forEach((content: ComponentContent<ProxyHeaderSlot>): void => content.updateConfiguration());
  }

  @Monitor('browser.groups', 'browser.split')
  retireGroups(): void {
    this.stopLocateScroll();
    if (this.movingGroup !== undefined && !this.lane.values().includes(this.movingGroup)) {
      this.finishReveal(false);
    }
    Array.from(this.headers.keys()).forEach((key: string): void => {
      if (!this.lane.values().some((group: ProxyGroupView): boolean => group.key === key)) {
        this.dropHeader(key);
      }
    });
    this.syncFloating();
  }

  private rowExtent(group: ProxyGroupView, row: ProxyNodeRow): number {
    return proxyRowExtent(row, group.cardType, this.textScale);
  }

  private rowTemplate(row: ProxyNodeRow): string {
    if (!row.entry) {
      return 'grid';
    }
    return row.heading !== '' ? 'heading' : '';
  }

  private headerExtent(): number {
    return proxyHeaderHeight(this.textScale);
  }

  private foldAnimation(group: ProxyGroupView): AnimateParam {
    const version = group.reveal.version;
    return {
      curve: PROXY_FOLD_CURVE,
      expectedFrameRateRange: PROXY_FOLD_FRAME_RATE,
      onFinish: (): void => {
        if (this.listBound && this.movingGroup === group && group.reveal.version === version) {
          this.onRevealFinished(group);
        }
      }
    };
  }

  private onRevealFinished(group: ProxyGroupView): void {
    const reveal = group.reveal;
    const needsRestore = group.expanded && (reveal.firstRow > 0 || reveal.crop > 0);
    // 动画停稳时若仍在拖动或惯性滚动，延后到列表静止再切换虚拟列表，避免手势中重排错位。
    if (this.listDragging || this.listScrolling) {
      this.pendingFinishGroup = group;
      return;
    }
    const dragged = this.revealDragged;
    this.finishReveal(true);
    if (group.expanded && !needsRestore && !dragged) {
      this.settleUnderTitle(group);
    }
  }

  private flushPendingFinish(): void {
    const group = this.pendingFinishGroup;
    if (group === undefined || this.listDragging || this.listScrolling) {
      return;
    }
    this.pendingFinishGroup = undefined;
    if (this.listBound && this.movingGroup === group) {
      this.finishReveal(true);
    }
  }

  private canUse(group: ProxyGroupView): boolean {
    return this.listBound && this.active && this.lane.values().includes(group);
  }

  private groupRect(group: ProxyGroupView): RectResult | undefined {
    if (!this.listBound) {
      return undefined;
    }
    const index = this.lane.values().indexOf(group);
    if (index < 0) {
      return undefined;
    }
    try {
      const rect = this.scroller.getItemRect(index + (this.showDirectMode ? 1 : 0));
      return rect.height > 0 ? rect : undefined;
    } catch (_error) {
      return undefined;
    }
  }

  // 只在列表滚动或布局变化时按需读取展开组的边界，避免给每个分组挂 onAreaChange 在横滑切页时逐帧回调。
  private syncFloating(): void {
    if (!this.listBound) {
      return;
    }
    const groups = this.lane.values();
    const headerHeight = this.headerExtent();
    const noticeOffset = this.showDirectMode ? 1 : 0;
    for (let index = 0; index < groups.length; index++) {
      const group = groups[index];
      if (!group.expanded || group.reveal.running) {
        if (group.floating !== 0 || group.lift !== 0) { this.resetFloating(group); }
        continue;
      }
      let rect: RectResult | undefined = undefined;
      try {
        const candidate = this.scroller.getItemRect(index + noticeOffset);
        if (candidate.height > 0) {
          rect = candidate;
        }
      } catch (_error) {}
      if (rect === undefined) {
        this.resetFloating(group);
        continue;
      }
      // 只在本组内容滚过标题后浮起；组尾推出标题时先收掉阴影。
      const under = Math.max(0, this.contentInset - rect.y);
      const floating = Math.min(1, under / 16);
      const remaining = rect.height - headerHeight - under;
      const lift = Math.max(0, Math.min(1, Math.min(under, remaining) / 16));
      if (group.floating !== floating) {
        group.floating = floating;
      }
      if (group.lift !== lift) {
        group.lift = lift;
      }
    }
  }

  private resetFloating(group: ProxyGroupView): void {
    if (group.floating !== 0) {
      group.floating = 0;
    }
    if (group.lift !== 0) {
      group.lift = 0;
    }
  }

  private toggleGroup(group: ProxyGroupView): void {
    if (!this.canUse(group) || this.browser.query.trim() !== '') {
      return;
    }
    this.stopLocateScroll();
    if (this.movingGroup !== undefined && this.movingGroup !== group) {
      this.finishReveal(true);
    }
    const rect = this.groupRect(group);
    if (!this.motionEnabled || this.viewportHeight <= 0 || group.nodes.length === 0 || rect === undefined) {
      this.finishReveal(true);
      UIUtils.applySync<void>((): void => this.browser.toggleGroup(group.name));
      if (group.expanded && group.nodes.length > 0) {
        this.settleUnderTitle(group);
      }
      this.syncFloating();
      return;
    }
    const reveal = group.reveal;
    reveal.version++;
    if (this.movingGroup !== group) {
      this.revealDragged = false;
      this.pendingFinishGroup = undefined;
      const expanded = group.expanded;
      const rows = group.rows.values();
      const distance = expanded ? Math.max(0, this.contentInset - rect.y) : 0;
      // 收起按标题下方可见高度裁剪，避免屏幕外多余行造成起手空跑；展开至少给足一屏高度，
      // 防止点击靠近底部的分组后立即上滑拖动时动画窗口过短而停在首一两行。
      const headerTop = Math.max(this.contentInset, rect.y);
      const visibleBelow = Math.max(1, this.viewportHeight - headerTop - this.headerExtent());
      const usableViewport = Math.max(1, this.viewportHeight - this.contentInset - this.headerExtent());
      const revealWindow = expanded ? visibleBelow : Math.max(visibleBelow, usableViewport);
      const offset = this.scroller.currentOffset().yOffset;
      // 只绘制当前视口内的节点，ListItem 的真实高度驱动后续分组布局。
      this.getUIContext().animateToImmediately({ duration: 0 }, (): void => {
        UIUtils.applySync<void>((): void => {
          reveal.anchorOffset = offset - distance;
          if (!expanded) {
            this.browser.toggleGroup(group.name);
          }
          const list = expanded ? rows : group.rows.values();
          const extents = list.map((row: ProxyNodeRow): number => this.rowExtent(group, row));
          reveal.seek(extents, distance);
          reveal.begin(list, extents, revealWindow, expanded, false);
          if (expanded) {
            this.browser.toggleGroup(group.name);
            this.resetFloating(group);
          }
          this.movingGroup = group;
        });
        if (distance > 0) {
          this.scroller.scrollTo({ xOffset: 0, yOffset: reveal.anchorOffset, animation: false });
        }
      });
      UIUtils.applySync<void>((): void => {
        reveal.extent = group.expanded ? reveal.fullExtent : 0;
      });
    } else {
      // 动画中途反切：单次同步提交展开状态与新目标高度，让响应式弹簧继承当前高度和速度顺滑折返。
      this.pendingFinishGroup = undefined;
      UIUtils.applySync<void>((): void => {
        this.browser.toggleGroup(group.name);
        reveal.extent = group.expanded ? reveal.fullExtent : 0;
      });
    }
  }

  private finishReveal(commit: boolean): void {
    this.pendingFinishGroup = undefined;
    this.revealDragged = false;
    const group = this.movingGroup;
    if (group === undefined) {
      return;
    }
    const reveal = group.reveal;
    const current = this.listBound && this.lane.values().includes(group);
    const restore = current && group.expanded && (reveal.firstRow > 0 || reveal.crop > 0);
    // 动画期间若用户拖动了列表，基于当前实时偏移叠加 skipped + crop，避免回弹到动画前的旧锚点。
    const baseOffset = current ? this.scroller.currentOffset().yOffset : reveal.anchorOffset;
    const restoreOffset = Math.max(0, baseOffset + reveal.skipped + reveal.crop);
    if (group.expanded && (reveal.firstRow > 0 || reveal.crop > 0)) {
      this.lane.offsets.set(group.profile, restoreOffset);
    }
    reveal.version++;
    if (commit && current) {
      this.getUIContext().animateToImmediately({ duration: 0 }, (): void => {
        UIUtils.applySync<void>((): void => {
          reveal.running = false;
          reveal.rows = [];
          if (!group.expanded) {
            this.resetFloating(group);
          }
          this.movingGroup = undefined;
        });
        if (restore) {
          this.scroller.scrollTo({ xOffset: 0, yOffset: restoreOffset, animation: false });
        }
      });
      this.syncFloating();
    } else {
      reveal.running = false;
      reveal.rows = [];
      if (!group.expanded) {
        this.resetFloating(group);
      }
      this.movingGroup = undefined;
    }
  }

  private stopLocateScroll(): void {
    const locating = this.locateTargetOffset !== undefined;
    this.locateGeneration++;
    this.locateTargetOffset = undefined;
    if (locating && this.listBound) {
      this.scroller.scrollTo({
        xOffset: 0,
        yOffset: Math.max(0, this.lastScrollOffset),
        animation: false,
        canOverScroll: false
      });
      this.syncFloating();
    }
  }

  private locate(group: ProxyGroupView): void {
    if (!this.canUse(group)) {
      return;
    }
    this.stopLocateScroll();
    this.finishReveal(true);
    // 分组已展开时无需强制 applySync 同步刷新整棵 UI 树，避免点击首帧掉帧。
    const target = group.expanded ? this.browser.locate(group.name) :
      UIUtils.applySync<ProxyLocateTarget | undefined>(
        (): ProxyLocateTarget | undefined => this.browser.locate(group.name));
    if (target === undefined || !this.canUse(group) || this.browser.groups[target.groupIndex] !== group) {
      return;
    }
    const currentOffset = this.scroller.currentOffset().yOffset;
    const rect = this.groupRect(group);
    if (rect === undefined) {
      return;
    }
    // rect.y 和期望可见位置（吸顶标题下方）各含同一份 headerExtent()，计算时抵消。
    const rows = group.rows.values();
    let above = 0;
    const limit = Math.min(target.rowIndex, rows.length);
    for (let i = 0; i < limit; i++) {
      above += this.rowExtent(group, rows[i]);
    }
    this.scrollWithin(currentOffset, Math.max(0, currentOffset + rect.y - this.contentInset + above));
  }

  // 展开后把分组标题滚到页面标题下方，让本组节点尽量完整露出。
  private settleUnderTitle(group: ProxyGroupView): void {
    const rect = this.groupRect(group);
    if (!this.canUse(group) || rect === undefined) {
      return;
    }
    const distance = rect.y - this.contentInset;
    if (distance > 1) {
      const currentOffset = this.scroller.currentOffset().yOffset;
      this.scrollWithin(currentOffset, currentOffset + distance);
    }
  }

  private scrollWithin(currentOffset: number, targetOffset: number): void {
    const delta = targetOffset - currentOffset;
    if (Math.abs(delta) <= 1) {
      return;
    }
    const generation = ++this.locateGeneration;
    this.lastScrollOffset = currentOffset;
    if (!this.motionEnabled) {
      this.locateTargetOffset = undefined;
      this.scroller.scrollTo({ xOffset: 0, yOffset: targetOffset, canOverScroll: false, animation: false });
      this.lastScrollOffset = this.scroller.currentOffset().yOffset;
      this.syncFloating();
      return;
    }
    const viewport = this.viewportHeight > 0 ? this.viewportHeight : PROXY_LOCATE_FALLBACK_VIEWPORT;
    const maxSmooth = Math.max(720, viewport * 1.4);
    const glideDistance = Math.max(360, viewport * 0.65);
    this.locateTargetOffset = targetOffset;
    if (Math.abs(delta) > maxSmooth) {
      // 超长距离定位：先无动画瞬移到目标附近约 0.65 屏，跳过中间数十上百个不可见节点的创建与排版，下一帧再平滑滑入。
      const stageOffset = Math.max(0, targetOffset - Math.sign(delta) * glideDistance);
      this.scroller.scrollTo({ xOffset: 0, yOffset: stageOffset, canOverScroll: false, animation: false });
      this.lastScrollOffset = stageOffset;
      this.syncFloating();
      this.getUIContext().postFrameCallback(new LocateFrame((): void => {
        if (!this.listBound || this.listDragging || generation !== this.locateGeneration) {
          return;
        }
        this.scroller.scrollTo({
          xOffset: 0,
          yOffset: targetOffset,
          canOverScroll: false,
          animation: { duration: PROXY_LOCATE_GLIDE_MS, curve: PROXY_LOCATE_CURVE, canOverScroll: false }
        });
      }));
      return;
    }
    const duration = Math.round(Math.max(180, Math.min(340, 140 + Math.abs(delta) * 0.18)));
    this.scroller.scrollTo({
      xOffset: 0,
      yOffset: targetOffset,
      canOverScroll: false,
      animation: { duration: duration, curve: PROXY_LOCATE_CURVE, canOverScroll: false }
    });
  }

  build() {
    List({ scroller: this.scroller, space: PROXY_GROUP_GAP }) {
      if (this.showDirectMode) {
        ListItem() {
          ProxyStateCard({ available: this.active && !this.modeBusy,
            onRuleMode: (): void => this.onRuleMode() })
        }
      }
      LazyForEach(this.lane, (group: ProxyGroupView) => {
        // 标题始终属于同一个原生分组；切换动画窗口时只替换节点区，避免重建文字和图标。
        ListItemGroup({
          headerComponent: this.headerFor(group),
          headerStyle: ListItemGroupHeaderFooterStyle.NONE
        }) {
          if (group.reveal.running) {
            ListItem() {
              Column() {
                ForEach(group.reveal.rows, (row: ProxyNodeRow) => {
                  ProxyNodeRowFrame({
                    row: row, group: group, env: this.listEnv,
                    onChoose: (node: string) => {
                      if (this.canUse(group)) { this.browser.choose(group.name, node); }
                    },
                    onTest: (node: string) => {
                      if (this.canUse(group)) { this.browser.test(group.name, node); }
                    },
                    onActions: (node: string) => {
                      if (this.canUse(group)) { this.onNodeActions(group.name, node); }
                    }
                  })
                }, (row: ProxyNodeRow): string => row.key)
              }
              .width('100%')
              .height(group.reveal.fullExtent + group.reveal.crop)
              .translate({ y: -group.reveal.crop })
              .alignItems(HorizontalAlign.Start)
            }
            .proxyPanelHeight(group.reveal.extent)
            .animation(this.foldAnimation(group))
            .align(Alignment.TopStart)
            .backgroundColor(this.appStyle.palette.cardBackground)
            .borderRadius({ bottomLeft: PROXY_GROUP_RADIUS, bottomRight: PROXY_GROUP_RADIUS })
            .clip(true)
            .hitTestBehavior(group.expanded ? HitTestMode.Default : HitTestMode.None)
            .transition(TransitionEffect.IDENTITY)
          } else if (group.expanded && group.rowCount === 0) {
            ListItem() {
              EmptyState({ title: $r('app.string.proxy_group_empty'),
                hint: group.dynamic ? $r('app.string.proxy_dynamic_offline') : $r('app.string.proxy_group_empty_hint') })
            }
            .backgroundColor(this.appStyle.palette.cardBackground)
            .borderRadius({ bottomLeft: PROXY_GROUP_RADIUS, bottomRight: PROXY_GROUP_RADIUS })
            .transition(TransitionEffect.IDENTITY)
          } else {
            // 每组独立使用 V2 Repeat 虚拟滚动并按结构分模板，避免跨组复用池在动画收尾闪出旧行。
            Repeat<ProxyNodeRow>(group.rowItems)
              .each((item: RepeatItem<ProxyNodeRow>) => {
                ListItem() {
                  ProxyNodeRowFrame({
                    row: item.item, group: group, env: this.listEnv,
                    onChoose: (node: string) => {
                      if (this.canUse(group)) { this.browser.choose(group.name, node); }
                    },
                    onTest: (node: string) => {
                      if (this.canUse(group)) { this.browser.test(group.name, node); }
                    },
                    onActions: (node: string) => {
                      if (this.canUse(group)) { this.onNodeActions(group.name, node); }
                    }
                  })
                }
                .backgroundColor(this.appStyle.palette.cardBackground)
                .borderRadius({
                  bottomLeft: item.item.last ? PROXY_GROUP_RADIUS : 0,
                  bottomRight: item.item.last ? PROXY_GROUP_RADIUS : 0
                })
                .transition(TransitionEffect.IDENTITY)
              })
              .template('heading', (item: RepeatItem<ProxyNodeRow>) => {
                ListItem() {
                  ProxyNodeRowFrame({
                    row: item.item, group: group, env: this.listEnv,
                    onChoose: (node: string) => {
                      if (this.canUse(group)) { this.browser.choose(group.name, node); }
                    },
                    onTest: (node: string) => {
                      if (this.canUse(group)) { this.browser.test(group.name, node); }
                    },
                    onActions: (node: string) => {
                      if (this.canUse(group)) { this.onNodeActions(group.name, node); }
                    }
                  })
                }
                .backgroundColor(this.appStyle.palette.cardBackground)
                .borderRadius({
                  bottomLeft: item.item.last ? PROXY_GROUP_RADIUS : 0,
                  bottomRight: item.item.last ? PROXY_GROUP_RADIUS : 0
                })
                .transition(TransitionEffect.IDENTITY)
              })
              .template('grid', (item: RepeatItem<ProxyNodeRow>) => {
                ListItem() {
                  ProxyNodeRowFrame({
                    row: item.item, group: group, env: this.listEnv,
                    onChoose: (node: string) => {
                      if (this.canUse(group)) { this.browser.choose(group.name, node); }
                    },
                    onTest: (node: string) => {
                      if (this.canUse(group)) { this.browser.test(group.name, node); }
                    },
                    onActions: (node: string) => {
                      if (this.canUse(group)) { this.onNodeActions(group.name, node); }
                    }
                  })
                }
                .backgroundColor(this.appStyle.palette.cardBackground)
                .borderRadius({
                  bottomLeft: item.item.last ? PROXY_GROUP_RADIUS : 0,
                  bottomRight: item.item.last ? PROXY_GROUP_RADIUS : 0
                })
                .transition(TransitionEffect.IDENTITY)
              })
              .templateId((row: ProxyNodeRow): string => this.rowTemplate(row))
              .key((row: ProxyNodeRow): string => row.key)
              .virtualScroll()
          }
        }
        // 折叠态由组标题自身绘制底色与圆角；仅在展开或折叠动画时开启圆角裁剪，避免切页滑动期间每个折叠分组触发 1280×256 离屏渲染通道。
        .backgroundColor(group.expanded || group.reveal.running ? this.appStyle.palette.cardBackground : Color.Transparent)
        .borderRadius(group.expanded || group.reveal.running ? PROXY_GROUP_RADIUS : 0)
        .clip(group.expanded || group.reveal.running)
        .transition(TransitionEffect.IDENTITY)
      }, (group: ProxyGroupView): string => group.key)
    }
    .width('100%')
    .height('100%')
    .padding({
      left: this.lane === this.browser.secondary ? PROXY_LANE_GAP / 2 : this.gutter,
      right: this.browser.split && this.lane === this.browser.primary ? PROXY_LANE_GAP / 2 : this.gutter
    })
    .safeAreaPadding({ top: this.contentInset })
    .contentStartOffset(0)
    .clipContent(ContentClipMode.BOUNDARY)
    .contentEndOffset((this.appStyle.floating ? FLOATING_BAR_INSET : 16))
    .cachedCount(6)
    .sticky(StickyStyle.Header)
    // 双列分栏时隐藏左列右侧滚动条，避免在两列中缝处出现一条竖线。
    .scrollBar(this.browser.split && this.lane === this.browser.primary ? BarState.Off : BarState.Auto)
    .edgeEffect(EdgeEffect.Spring)
    .onAppear((): void => {
      this.listBound = true;
      this.onScrollerReady();
      this.lastScrollOffset = this.scroller.currentOffset().yOffset;
      this.syncFloating();
    })
    .onDisAppear((): void => {
      this.listBound = false;
      this.listDragging = false;
      this.listScrolling = false;
      this.revealDragged = false;
      this.pendingFinishGroup = undefined;
      this.locateGeneration++;
      this.locateTargetOffset = undefined;
      this.onScrollerRelease();
    })
    .onTouch((event: TouchEvent): void => {
      if (event.type === TouchType.Down) {
        this.onInteract();
        // 触摸按下时立即停掉定位滚动，避免高速滚动期间屏蔽子按钮点击或与拖动冲突。
        this.listDragging = true;
        this.stopLocateScroll();
      } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
        this.listDragging = false;
        this.flushPendingFinish();
      }
    })
    .onSizeChange((_before: SizeOptions, after: SizeOptions): void => {
      this.viewportHeight = Number(after.height);
      this.textScale = proxyTextScale(this.getUIContext());
      this.headerEnv.headerExtent = this.headerExtent();
      this.headerEnv.textScale = this.textScale;
      this.listEnv.textScale = this.textScale;
      this.syncFloating();
    })
    .onScrollStart((): void => {
      this.listScrolling = true;
    })
    .onScrollStop((): void => {
      this.listScrolling = false;
      this.listDragging = false;
      if (this.locateTargetOffset !== undefined) {
        this.locateTargetOffset = undefined;
      }
      this.syncFloating();
      this.flushPendingFinish();
    })
    .onWillScroll((offset: number, _state: ScrollState, source: ScrollSource): void => {
      if (this.movingGroup !== undefined && source !== ScrollSource.SCROLLER &&
        source !== ScrollSource.SCROLLER_ANIMATION) {
        this.revealDragged = true;
      }
      if (this.listBound) {
        this.onListScroll(offset, source);
      }
    })
    .onDidScroll((_offset: number, _state: ScrollState): void => {
      if (!this.listBound) {
        return;
      }
      const offset = this.scroller.currentOffset().yOffset;
      this.lastScrollOffset = offset;
      // 小数 vp 舍入误差内视为到达目标；滚动到列表底部时由 isAtEnd 兜底结束定位状态。
      if (this.locateTargetOffset !== undefined) {
        if (Math.abs(offset - this.locateTargetOffset) <= 0.5 ||
          (this.scroller.isAtEnd() && this.locateTargetOffset >= offset)) {
          this.locateTargetOffset = undefined;
          this.syncFloating();
        }
        return;
      }
      this.syncFloating();
    })
  }
}

/** 组标题共用的列表状态；标题在分组外单独构建，读不到列表组件的参数。 */
@ObservedV2
class ProxyHeaderEnv {
  @Trace browser: ProxyBrowser | undefined = undefined;
  @Trace active: boolean = false;
  @Trace motionEnabled: boolean = false;
  @Trace viewportHeight: number = 0;
  @Trace contentInset: number = 0;
  @Trace headerExtent: number = 0;
  @Trace textScale: number = 1;
}

interface ProxyHeaderActions {
  toggle: (group: ProxyGroupView) => void;
  locate: (group: ProxyGroupView) => void;
  test: (group: ProxyGroupView) => void;
  clearPin: (group: ProxyGroupView) => void;
}

class ProxyHeaderSlot {
  readonly group: ProxyGroupView;
  readonly env: ProxyHeaderEnv;
  readonly actions: ProxyHeaderActions;

  constructor(group: ProxyGroupView, env: ProxyHeaderEnv, actions: ProxyHeaderActions) {
    this.group = group;
    this.env = env;
    this.actions = actions;
  }
}

@Builder
function proxyHeaderSlot(slot: ProxyHeaderSlot) {
  // 构建函数只建一次、不随状态刷新；状态放进组件里读，才能跟着变。
  ProxyHeaderHost({ slot: slot })
}

@ComponentV2
struct ProxyHeaderHost {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require slot: ProxyHeaderSlot;

  private maskExtent(): number {
    return Math.max(this.slot.env.viewportHeight, this.slot.env.contentInset + 120);
  }

  build() {
    Stack() {
      if (this.slot.group.expanded || this.slot.group.reveal.running) {
        // 遮挡层随原生吸顶标题同帧移动，由本组边界裁剪，不影响其他分组的沉浸滚动。
        Column()
          .width('100%')
          .height(this.maskExtent() + PROXY_GROUP_RADIUS)
          .position({ x: 0, y: -this.maskExtent() })
          .backgroundColor(this.appStyle.palette.pageBackground)
          .hitTestBehavior(HitTestMode.None)
      }
      ProxyGroupHeader({
        group: this.slot.group, online: this.slot.env.browser?.online ?? false,
        offlineWritable: this.slot.env.browser?.offlineWritable ?? false,
        searching: (this.slot.env.browser?.query ?? '').trim() !== '',
        statusMotion: (this.slot.group.testing || this.slot.group.phase !== 'idle') && this.slot.env.active,
        motionEnabled: this.slot.env.motionEnabled,
        textScale: this.slot.env.textScale,
        onToggle: (): void => this.slot.actions.toggle(this.slot.group),
        onLocate: (): void => this.slot.actions.locate(this.slot.group),
        onTest: (): void => this.slot.actions.test(this.slot.group),
        onClearPin: (): void => this.slot.actions.clearPin(this.slot.group)
      })
    }
    .width('100%')
    .height(this.slot.env.headerExtent)
    .zIndex(1)
    .transition(TransitionEffect.IDENTITY)
  }
}

/** 节点行外框：统一计算行高和左右/首行内边距，供 Repeat 各模板复用。 */
@ComponentV2
struct ProxyNodeRowFrame {
  @Param @Require row: ProxyNodeRow;
  @Param @Require group: ProxyGroupView;
  @Param @Require env: ProxyListEnv;
  @Event onChoose: (node: string) => void = () => {};
  @Event onTest: (node: string) => void = () => {};
  @Event onActions: (node: string) => void = () => {};

  build() {
    Row() {
      ProxyNodeLine({
        row: this.row, env: this.env, cardType: this.group.cardType, iconStyle: this.group.iconStyle,
        nestedSurface: true,
        onChoose: this.onChoose,
        onTest: this.onTest,
        onActions: this.onActions
      })
    }
    .width('100%')
    .height(proxyRowExtent(this.row, this.group.cardType, this.env.textScale))
    .alignItems(VerticalAlign.Top)
    .padding({
      left: proxyBodySide(this.row.entry), right: proxyBodySide(this.row.entry),
      top: this.row.first ? proxyBodyTop(this.row.entry) : 0
    })
  }
}
