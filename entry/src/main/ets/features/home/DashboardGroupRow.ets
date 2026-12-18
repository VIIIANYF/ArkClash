import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { LeafBadge } from '../../components/LeafBadge';
import { PressRipple, PressRippleState, rippleAllowed } from '../../components/PressRipple';
import { nameMonogram } from '../../components/NameMonogram';
import {
  displayNodeText, EMPTY_NODE_PARTS, NodeNameParts, nodeRegionCode, splitNodeTag
} from '../../components/NodeRegion';
import { NodeTagChip } from '../../components/NodeTagChip';

// 延迟分档与代理页保持一致：150ms 以内绿、300ms 以内黄、其余及超时/失败红。
const FAST_DELAY_MS = 150;
const SLOW_DELAY_MS = 300;
// 预留常见三位延迟（如 • 999 ms）的宽度，避免数值变化带着左侧文案横移。
export const DASHBOARD_GROUP_DELAY_MIN_WIDTH = 78;

export function dashboardDelayInk(delay: number): ResourceColor {
  if (delay === 0) { return $r('sys.color.font_tertiary'); }
  if (delay < 0 || delay >= SLOW_DELAY_MS) { return $r('app.color.status_error'); }
  return delay < FAST_DELAY_MS ? $r('app.color.success_foreground') : $r('app.color.warning');
}

export function dashboardDelayFill(delay: number, neutral: ResourceColor): ResourceColor {
  if (delay === 0) { return neutral; }
  if (delay < 0 || delay >= SLOW_DELAY_MS) { return $r('app.color.error_soft'); }
  return delay < FAST_DELAY_MS ? $r('app.color.success_soft') : $r('app.color.warning_soft');
}

/** 首页代理组卡的可观测行数据：按组名复用，节点与延迟更新时原地刷新，不重建行组件。 */
@ObservedV2
export class DashboardGroupItem {
  @Trace name: string = '';
  @Trace node: string = '';
  @Trace delay: number = 0;
  nodeId: string = '';
  testUrl: string = '';

  constructor(name: string, node: string = '', delay: number = 0, nodeId: string = '', testUrl: string = '') {
    this.name = name;
    this.node = node;
    this.delay = delay;
    this.nodeId = nodeId;
    this.testUrl = testUrl;
  }
}

/** 代理组行共享的交互与连接状态：行按组名稳定复用时，状态变更直接原地驱动刷新。 */
@ObservedV2
export class DashboardGroupRowContext {
  @Trace active: boolean = false;
  @Trace interactive: boolean = true;
  @Trace motionEnabled: boolean = false;
}

/** 首页代理组卡的一行：选中节点的地区四叶、组名、节点名和延迟胶囊。 */
@ComponentV2
export struct DashboardGroupRow {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require item: DashboardGroupItem;
  @Param @Require rowContext: DashboardGroupRowContext;
  @Event onPress: () => void = (): void => {};
  private press: PressRippleState = new PressRippleState();

  aboutToDisappear(): void {
    this.press.reset();
  }

  @Computed
  get nodeParts(): NodeNameParts {
    return this.item.node !== '' ? splitNodeTag(this.item.node) : EMPTY_NODE_PARTS;
  }

  private leafCode(): string {
    const region = nodeRegionCode(this.item.node);
    return region !== '' ? region : nameMonogram(this.item.name);
  }

  private tested(): boolean {
    return this.item.node !== '' && this.item.delay !== 0;
  }

  private delayText(): ResourceStr {
    if (!this.tested()) { return '—'; }
    if (this.item.delay === -1) { return $r('app.string.proxy_test_timeout'); }
    if (this.item.delay === -2) { return $r('app.string.proxy_test_failed'); }
    return `${this.item.delay} ms`;
  }

  private tint(): ResourceColor {
    return this.tested() ? dashboardDelayInk(this.item.delay) : $r('sys.color.font_tertiary');
  }

  private tintBackground(): ResourceColor {
    return this.tested() ?
      dashboardDelayFill(this.item.delay, this.appStyle.palette.tileBackground) : this.appStyle.palette.tileBackground;
  }

  build() {
    Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL, stateEffect: false }) {
     Stack({ alignContent: Alignment.TopStart }) {
      PressRipple({ feedback: this.press })
      Row({ space: 12 }) {
        LeafBadge({ code: this.leafCode(), leafSize: 36, codeSize: 11, active: this.rowContext.active })
        Column() {
          Text(displayNodeText(this.item.name))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(15)
            .lineHeight(20)
            .height(20)
            .fontWeight(600)
            .fontColor($r('sys.color.font_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .wordBreak(WordBreak.BREAK_ALL)
          // 节点名里的倍率/标签提成小标签，名字只留线路和地区。
          Row({ space: 6 }) {
            Text(this.item.node !== '' ? displayNodeText(this.nodeParts.name) : '—')
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(12.5)
              .lineHeight(16)
              .height(16)
              .fontColor($r('sys.color.font_secondary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .wordBreak(WordBreak.BREAK_ALL)
              .flexShrink(1)
            if (this.nodeParts.tag !== '') {
              NodeTagChip({ tag: this.nodeParts.tag, multiplier: this.nodeParts.multiplier })
            }
          }
          .width('100%')
          .height(16)
          .alignItems(VerticalAlign.Center)
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        Row({ space: 5 }) {
          if (this.tested()) {
            Row()
              .width(6)
              .height(6)
              .borderRadius(3)
              .backgroundColor(this.tint())
              .animation({ duration: this.rowContext.motionEnabled ? 200 : 0, curve: Curve.EaseOut })
          }
          Text(this.delayText())
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(12.5)
            .lineHeight(16)
            .fontWeight(600)
            .fontFeature('"tnum" on')
            .fontColor(this.tint())
            .maxLines(1)
        }
        .justifyContent(FlexAlign.Center)
        .constraintSize({ minWidth: DASHBOARD_GROUP_DELAY_MIN_WIDTH })
        .height(26)
        .padding({ left: 9, right: 9 })
        .borderRadius(13)
        .backgroundColor(this.tintBackground())
        .animation({ duration: this.rowContext.motionEnabled ? 200 : 0, curve: Curve.EaseOut })
      }
      .width('100%')
      .height(56)
     }
     .width('100%')
     .height(56)
    }
    .width('100%')
    .padding(0)
    .borderRadius(16)
    .clip(true)
    .onSizeChange((_before: SizeOptions, after: SizeOptions): void => {
      this.press.resize(Number(after.width), Number(after.height));
    })
    .onTouch((event: TouchEvent): void => {
      this.press.touch(event, this.getUIContext(), this.rowContext.interactive && rippleAllowed());
    })
    // 编辑态不拦截系统的点击命中，只是不给反馈。
    .hitTestBehavior(this.rowContext.interactive ? HitTestMode.Default : HitTestMode.None)
    .accessibilityText(`${this.item.name} ${this.item.node}`)
    .onClick((): void => { if (this.rowContext.interactive) { this.onPress(); } })
  }
}
