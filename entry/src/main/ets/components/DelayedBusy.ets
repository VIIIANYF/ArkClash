/** 超过该时长仍处于忙碌才展示加载指示，避免快速写盘或短时同步引起的闪烁。 */
export const BUSY_INDICATOR_DELAY_MS = 200;

/** 延迟可见的忙碌状态：开始忙碌后满 200ms 才置 visible 为 true，结束或销毁时立即清除。 */
@ObservedV2
export class DelayedBusy {
  @Trace visible: boolean = false;
  private timer: number = -1;

  sync(busy: boolean, delayMs: number = BUSY_INDICATOR_DELAY_MS): void {
    if (!busy) {
      this.reset();
      return;
    }
    if (this.visible || this.timer !== -1) {
      return;
    }
    this.timer = setTimeout((): void => {
      this.timer = -1;
      this.visible = true;
    }, delayMs);
  }

  reset(): void {
    if (this.timer !== -1) {
      clearTimeout(this.timer);
      this.timer = -1;
    }
    this.visible = false;
  }
}
