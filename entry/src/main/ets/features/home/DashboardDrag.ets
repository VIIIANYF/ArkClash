import { curves, UIUtils } from '@kit.ArkUI';
import { DASHBOARD_CARDS, DASHBOARD_GAP, dashboardDropIndex, dashboardDropTargets, DashboardGridMetrics,
  DashboardSlot, dashboardSlots, movedDashboardCards } from './DashboardLayout';

// 编辑态摆动的幅度和单程时长；起摆先从 0° 平滑摆到峰值，再衔接往返摆动。
const TILT_ANGLE = 0.7;
const TILT_DURATION = 260;
const TILT_ENTER_DURATION = TILT_DURATION / 2;
// 相邻卡片错开起摆，避免整页同步晃动。
const TILT_STAGGER = 70;
const TILT_CURVE = curves.cubicBezierCurve(0.37, 0, 0.63, 1);
const TILT_ENTER_CURVE = curves.cubicBezierCurve(0.33, 0, 0.67, 1);
// 浮起控件短促收起、回落自然淡回，避免跟着浮起弹簧拖半透明尾巴。
const CONTROLS_HIDE_DURATION = 90;
const CONTROLS_SHOW_DURATION = 160;
// 浮起、让位和落定曲线：落定采用定长弹簧，避免物理弹簧极长收敛拖尾阻塞下一次拖动。
const LIFT_RESPONSE = 0.22;
const LIFT_DAMPING = 0.86;
const SHIFT_RESPONSE = 0.28;
const SHIFT_DAMPING = 0.86;
const DROP_DURATION = 240;
const DROP_CURVE = curves.springCurve(0, 1, 280, 32);
// 换位前新落位至少要比当前落位近这么多。
const DROP_SLACK = 6;
// 手指进入上下边缘这个范围时页面自动滚动，越靠边越快。
const EDGE_ZONE = 72;
const EDGE_STEP = 12;
const EDGE_INTERVAL = 16;

/** 一张卡片在编辑态的位移、摆角、浮起状态与置顶层级。 */
@ObservedV2
export class DashboardCardMotion {
  @Trace x: number = 0;
  @Trace y: number = 0;
  @Trace tilt: number = 0;
  @Trace lifted: boolean = false;
  // 浮起期间同步置顶，与 lifted 分开，避免 zIndex 落入浮起动画事务。
  @Trace raised: boolean = false;
  // 移除键与拖动点单独走短促显隐，不与浮起弹簧耦合。
  @Trace controlsHidden: boolean = false;
}

interface DashboardOffset {
  x: number;
  y: number;
}

export interface DashboardDragBounds {
  top: number;
  bottom: number;
}

/**
 * 首页编辑态的拖动排序。拖动期间卡片顺序不变，只改位移：被拖卡片跟手，其余卡片弹向预排的落位；
 * 落定后才一次性提交新顺序并清零位移，手势所在节点不会在中途被重建。
 */
@ObservedV2
export class DashboardDrag {
  @Trace activeId: string = '';
  @Trace preview: Map<string, DashboardSlot> | undefined = undefined;
  private motions: Map<string, DashboardCardMotion> = new Map<string, DashboardCardMotion>();
  private grid: DashboardGridMetrics = new DashboardGridMetrics();
  private targets: DashboardSlot[] = [];
  private cards: string[] = [];
  private order: string[] = [];
  private startX: number = 0;
  private startY: number = 0;
  private startScroll: number = 0;
  private fingerX: number = 0;
  private fingerY: number = 0;
  private bounds: DashboardDragBounds = { top: 0, bottom: 0 };
  private scrollTimer: number = -1;
  private settling: boolean = false;
  private generation: number = 0;
  private jiggling: Set<string> = new Set<string>();
  private jiggleGeneration: number = 0;
  private animated: boolean = true;
  private ui: UIContext | undefined = undefined;
  private scroller: Scroller | undefined = undefined;
  private commit: (cards: string[]) => void = (_cards: string[]): void => {};

  constructor() {
    for (const id of DASHBOARD_CARDS) {
      this.motions.set(id, new DashboardCardMotion());
    }
  }

  motion(id: string): DashboardCardMotion {
    return this.motions.get(id) as DashboardCardMotion;
  }

  isSettling(): boolean {
    return this.settling;
  }

  attach(ui: UIContext, commit: (cards: string[]) => void): void {
    this.ui = ui;
    this.commit = commit;
  }

  // 页面卸载时无刷新清理：不调用 animateTo 或 flushUIUpdates，并令挂起的起摆与落定回调失效。
  detach(): void {
    this.jiggleGeneration++;
    this.jiggling.clear();
    this.reset();
    this.motions.forEach((motion: DashboardCardMotion): void => {
      motion.tilt = 0;
    });
    this.ui = undefined;
    this.scroller = undefined;
  }

  // 增量同步编辑态摆动：已在摆动的卡片不打断重置，避免松手后整页跳角；关闭动效时全部归零。
  jiggle(cards: string[], editing: boolean, animated: boolean): void {
    const ui = this.ui;
    if (ui === undefined) {
      return;
    }
    if (!editing || !animated) {
      this.jiggleGeneration++;
      this.jiggling.clear();
      // 零时长改同一属性以终止旧的无限动画。
      ui.animateTo({ duration: 0 }, (): void => {
        this.motions.forEach((motion: DashboardCardMotion): void => { motion.tilt = 0; });
        UIUtils.flushUIUpdates();
      });
      return;
    }
    const active = new Set<string>(cards);
    const retired: string[] = [];
    this.jiggling.forEach((id: string): void => {
      if (!active.has(id) || id === this.activeId) {
        retired.push(id);
      }
    });
    if (retired.length > 0) {
      for (const id of retired) {
        this.jiggling.delete(id);
      }
      ui.animateTo({ duration: 0 }, (): void => {
        for (const id of retired) {
          this.motion(id).tilt = 0;
        }
        UIUtils.flushUIUpdates();
      });
    }
    const jiggleGen = this.jiggleGeneration;
    cards.forEach((id: string, index: number): void => {
      if (id === this.activeId || this.jiggling.has(id)) {
        return;
      }
      this.jiggling.add(id);
      const motion = this.motion(id);
      const direction = index % 2 === 0 ? 1 : -1;
      ui.animateTo({
        duration: TILT_ENTER_DURATION,
        delay: (index % 3) * TILT_STAGGER,
        curve: TILT_ENTER_CURVE,
        onFinish: (): void => {
          if (jiggleGen !== this.jiggleGeneration || !this.jiggling.has(id) || this.activeId === id) {
            return;
          }
          ui.animateTo({
            duration: TILT_DURATION,
            iterations: -1,
            playMode: PlayMode.Alternate,
            curve: TILT_CURVE
          }, (): void => {
            motion.tilt = TILT_ANGLE * direction;
            UIUtils.flushUIUpdates();
          });
        }
      }, (): void => {
        motion.tilt = -TILT_ANGLE * direction;
        UIUtils.flushUIUpdates();
      });
    });
  }

  pickUp(id: string, cards: string[], x: number, y: number, grid: DashboardGridMetrics, scroller: Scroller,
    bounds: DashboardDragBounds, animated: boolean): void {
    const ui = this.ui;
    if (ui === undefined || this.activeId !== '' || !cards.includes(id) || !grid.slots.has(id)) {
      return;
    }
    this.scroller = scroller;
    this.grid = grid;
    this.cards = cards;
    this.order = cards;
    this.targets = dashboardDropTargets(cards, id, grid);
    this.startX = this.fingerX = x;
    this.startY = this.fingerY = y;
    this.startScroll = scroller.currentOffset().yOffset;
    this.bounds = bounds;
    this.animated = animated;
    this.settling = false;
    this.generation++;
    const motion = this.motion(id);
    // 先同步置顶再开浮起动画，确保 zIndex 立即生效而不受动画事务影响。
    this.jiggling.delete(id);
    this.activeId = id;
    motion.raised = true;
    UIUtils.flushUIUpdates();
    // 零时长终止这张卡的无限摆动，浮起后保持端正。
    ui.animateTo({ duration: 0 }, (): void => {
      motion.tilt = 0;
      UIUtils.flushUIUpdates();
    });
    if (!this.animated) {
      motion.controlsHidden = true;
      motion.lifted = true;
      return;
    }
    ui.animateTo({ duration: CONTROLS_HIDE_DURATION, curve: Curve.EaseOut }, (): void => {
      motion.controlsHidden = true;
      UIUtils.flushUIUpdates();
    });
    ui.animateTo({ curve: curves.springMotion(LIFT_RESPONSE, LIFT_DAMPING) }, (): void => {
      motion.lifted = true;
      UIUtils.flushUIUpdates();
    });
  }

  move(x: number, y: number): void {
    if (this.activeId === '' || this.settling) {
      return;
    }
    this.fingerX = x;
    this.fingerY = y;
    this.follow();
    this.autoScroll();
  }

  drop(): void {
    if (this.activeId === '' || this.settling) {
      return;
    }
    this.stopScroll();
    this.settling = true;
    const id = this.activeId;
    const generation = this.generation;
    const motion = this.motion(id);
    const target = this.slotOffset(this.targets[this.order.indexOf(id)], id);
    if (!this.animated || this.ui === undefined) {
      this.finish();
      return;
    }
    UIUtils.flushUIUpdates();
    this.ui.animateTo({ duration: CONTROLS_SHOW_DURATION, curve: Curve.EaseOut }, (): void => {
      motion.controlsHidden = false;
      UIUtils.flushUIUpdates();
    });
    this.ui.animateTo({ duration: DROP_DURATION, curve: DROP_CURVE, onFinish: (): void => {
      if (generation === this.generation) {
        this.finish();
      }
    } }, (): void => {
      motion.x = target.x;
      motion.y = target.y;
      motion.lifted = false;
      UIUtils.flushUIUpdates();
    });
  }

  // 立即落定并提交预排顺序；编辑态结束或连续拖动打断回落时也走这里。flush 在 @Monitor 里必须为 false。
  finish(flush: boolean = true): void {
    if (this.activeId === '') {
      return;
    }
    const changed = this.order.join() !== this.cards.join();
    const order = this.order;
    const apply = (): void => {
      this.reset();
      // 提交与清零在同一帧生效，卡片停在原处。
      this.commit(changed ? order : this.cards);
      if (flush) {
        UIUtils.flushUIUpdates();
      }
    };
    if (flush && this.ui !== undefined) {
      // 零时长事务同帧终止其他卡片尚未收敛完的让位弹簧或被打断的回落动画，避免归零后余震。
      this.ui.animateTo({ duration: 0 }, apply);
      return;
    }
    apply();
  }

  // 放弃本次拖动，卡片回到原位。
  reset(): void {
    this.stopScroll();
    this.generation++;
    this.settling = false;
    this.activeId = '';
    this.preview = undefined;
    this.motions.forEach((motion: DashboardCardMotion): void => {
      motion.x = 0;
      motion.y = 0;
      motion.lifted = false;
      motion.raised = false;
      motion.controlsHidden = false;
    });
  }

  private animate(curve: ICurve, change: () => void): void {
    if (!this.animated || this.ui === undefined) {
      change();
      return;
    }
    UIUtils.flushUIUpdates();
    this.ui.animateTo({ curve: curve }, (): void => {
      change();
      UIUtils.flushUIUpdates();
    });
  }

  private slotOffset(to: DashboardSlot, id: string): DashboardOffset {
    const from = this.grid.slots.get(id) as DashboardSlot;
    return { x: to.x - from.x, y: to.y - from.y };
  }

  private follow(): void {
    const id = this.activeId;
    const slot = this.grid.slots.get(id);
    if (slot === undefined) {
      return;
    }
    const motion = this.motion(id);
    const scrolled = (this.scroller?.currentOffset().yOffset ?? 0) - this.startScroll;
    // 整行卡片只有上下顺序，横向锁住。
    motion.x = slot.width < this.grid.width ? this.fingerX - this.startX : 0;
    motion.y = this.fingerY - this.startY + scrolled;
    const from = this.order.indexOf(id);
    const to = dashboardDropIndex(this.targets, from, slot.x + slot.width / 2 + motion.x,
      slot.y + slot.height / 2 + motion.y, DROP_SLACK);
    if (to === from) { return; }
    this.order = movedDashboardCards(this.order, from, to);
    const slots = dashboardSlots(this.order, this.grid.heights, this.grid.width, DASHBOARD_GAP, this.grid.columns);
    this.animate(curves.springMotion(SHIFT_RESPONSE, SHIFT_DAMPING), (): void => {
      this.preview = slots;
      for (const card of this.cards) {
        if (card !== id) {
          const offset = this.slotOffset(slots.get(card) as DashboardSlot, card);
          this.motion(card).x = offset.x;
          this.motion(card).y = offset.y;
        }
      }
    });
  }

  private edgeStep(): number {
    const above = this.bounds.top + EDGE_ZONE - this.fingerY;
    const below = this.fingerY - (this.bounds.bottom - EDGE_ZONE);
    // 只在手指朝边缘方向拖过时滚动，原地长按靠边的卡片不会自己滚走。
    if (above > 0 && this.fingerY < this.startY) {
      return -EDGE_STEP * Math.min(1, above / EDGE_ZONE);
    }
    if (below > 0 && this.fingerY > this.startY) {
      return EDGE_STEP * Math.min(1, below / EDGE_ZONE);
    }
    return 0;
  }

  private autoScroll(): void {
    if (this.scrollTimer !== -1 || this.edgeStep() === 0) {
      return;
    }
    this.scrollTimer = setInterval((): void => {
      const scroller = this.scroller;
      const step = this.edgeStep();
      if (scroller === undefined || step === 0 || (step < 0 && scroller.currentOffset().yOffset <= 0) ||
        (step > 0 && scroller.isAtEnd())) {
        this.stopScroll();
        return;
      }
      scroller.scrollBy(0, step);
      this.follow();
    }, EDGE_INTERVAL);
  }

  private stopScroll(): void {
    if (this.scrollTimer !== -1) {
      clearInterval(this.scrollTimer);
      this.scrollTimer = -1;
    }
  }
}
