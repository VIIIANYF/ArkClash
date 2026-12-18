import { LoadKind } from './IllustratedEmpty';

/**
 * 整页加载的阶段：wait 前 200ms 什么都不画；loading 吉祥物张望；slow 超过 3 秒犯困并提示内核响应慢；
 * ready 读到内容，吉祥物笑一下缩下去；done 交还给页面（列表、空状态或失败）。
 */
export type PageLoadPhase = 'done' | 'wait' | 'loading' | 'slow' | 'ready';

const SHOW_AFTER_MS = 200;
const MIN_SHOWN_MS = 480;
const SLOW_AFTER_MS = 3000;
// 「读到了」的笑脸停 260ms 后开始缩下去，460ms 时已经淡没，此时换上内容。
const READY_HOLD_MS = 460;

/**
 * 整页加载的计时（设计稿「加载与空状态」的时间规则）：有缓存的页面不调用 begin，不出加载；
 * 200ms 内读完什么都不画；一旦出现至少停 480ms，避免一闪而过。
 * 页面用 holding 决定是否显示占位，用 kind 作为 IllustratedEmpty 的 kind；
 * 加载与空状态放在同一个分支里，读完为空时同一只浣熊原地换成空状态。
 */
@ObservedV2
export class PageLoad {
  @Trace phase: PageLoadPhase = 'done';
  private shownAt: number = 0;
  private ending: boolean = false;
  private timers: number[] = [];

  /** 是否还由加载占位接管页面。 */
  get holding(): boolean {
    return this.phase !== 'done';
  }

  get kind(): LoadKind {
    switch (this.phase) {
      case 'loading': return 'loading';
      case 'slow': return 'loadSlow';
      case 'ready': return 'loadReady';
      default: return 'loadWait';
    }
  }

  /** 开始读取；已经在读时不重新计时。 */
  begin(): void {
    if (this.holding && !this.ending) {
      return;
    }
    this.clearTimers();
    this.ending = false;
    this.phase = 'wait';
    this.later(SHOW_AFTER_MS, (): void => {
      this.phase = 'loading';
      this.shownAt = Date.now();
    });
    this.later(SLOW_AFTER_MS, (): void => {
      if (this.phase === 'loading') {
        this.phase = 'slow';
      }
    });
  }

  /**
   * 读取结束。hasContent 为真时先放「读到了」再交还；为空或失败时直接交还，页面原地换成空状态或失败。
   * motion 为假（减弱动态、页面在后台）时不放笑脸。
   */
  end(hasContent: boolean, motion: boolean): void {
    if (!this.holding || this.ending) {
      return;
    }
    this.clearTimers();
    if (this.phase === 'wait') {
      this.phase = 'done';
      return;
    }
    this.ending = true;
    const remaining = Math.max(0, MIN_SHOWN_MS - (Date.now() - this.shownAt));
    this.later(remaining, (): void => {
      if (!hasContent || !motion) {
        this.finish();
        return;
      }
      this.phase = 'ready';
      this.later(READY_HOLD_MS, (): void => this.finish());
    });
  }

  /** 页面卸载时调用，停掉计时。 */
  dispose(): void {
    this.clearTimers();
    this.finish();
  }

  private finish(): void {
    this.ending = false;
    this.phase = 'done';
  }

  private later(delayMs: number, task: () => void): void {
    const id = setTimeout((): void => {
      const index = this.timers.indexOf(id);
      if (index !== -1) {
        this.timers.splice(index, 1);
      }
      task();
    }, delayMs);
    this.timers.push(id);
  }

  private clearTimers(): void {
    for (let i = 0; i < this.timers.length; i++) {
      clearTimeout(this.timers[i]);
    }
    this.timers = [];
  }
}
