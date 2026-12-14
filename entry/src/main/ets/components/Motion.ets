import { common } from '@kit.AbilityKit';
import { settings } from '@kit.BasicServicesKit';

/** 交互切页、弹层、按压与跟手转场：优先 120Hz，允许 LTPO 按温控与场景平滑回落至 60Hz，绝不锁死高刷。 */
export const INTERACTIVE_FRAME_RATE: ExpectedFrameRateRange = { min: 60, max: 120, expected: 120 };

/** 柔和环境漂移（如首页背景色晕）：30Hz 已足够顺滑，静止时节省显示功耗。 */
export const AMBIENT_FRAME_RATE: ExpectedFrameRateRange = { min: 0, max: 30, expected: 30 };

/**
 * 系统把动画时长倍率设成 0（关闭动画）时返回 false。ArkUI 的一次性动画会自己跟着倍率走，
 * 无限循环的动效要调用方先问这里，关掉时直接不播（docs/agents/ui.md「减弱动态」）。
 */
export function animationsEnabled(context: Context | undefined): boolean {
  if (context === undefined) {
    return true;
  }
  try {
    const scale = settings.getValueSync(context as common.Context, settings.display.ANIMATOR_DURATION_SCALE, '1');
    return Number(scale) !== 0;
  } catch (e) {
    return true;
  }
}
