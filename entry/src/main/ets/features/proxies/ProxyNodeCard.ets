import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { uiResourceText } from '../../components/ResourceText';
import { displayNodeText, EMPTY_NODE_PARTS, NodeNameParts, splitNodeTag } from '../../components/NodeRegion';
import { NodeTagChip } from '../../components/NodeTagChip';
import { ProxyDelay } from './ProxyDelay';
import { proxyNodeProtocol, proxyNodeRestriction } from './ProxyLabels';
import { ProxyDensity } from './ProxyLogic';
import { proxyCardHeight } from './ProxyMetrics';
import { ProxyNodeMark } from './ProxyNodeMark';
import { ProxyNodeName } from './ProxyNodeName';
import { PressRipple, PressRippleState } from '../../components/PressRipple';
import { ProxyListEnv, ProxyNodeView } from './ProxyView';

const CARD_RADIUS = 16;

/** 网格里的节点卡：节点名在上，协议和延迟在下。由外层 ProxyNodeLine 统一复用。 */
@ComponentV2
export struct ProxyNodeCard {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require node: ProxyNodeView;
  @Param @Require env: ProxyListEnv;
  @Param cardType: ProxyDensity = 'standard';
  // 紧凑布局列多卡窄：不显示协议，标记移到右下角。
  @Param tight: boolean = false;
  @Param nestedSurface: boolean = false;
  private press: PressRippleState = new PressRippleState();
  private lastNodeName: string = '';
  private downWasChosen: boolean = false;
  private downAt: number = 0;
  @Local private pendingSelect: boolean = false;
  private clearRippleTimer: number = -1;
  @Event onChoose: () => void = () => {};
  @Event onTest: () => void = () => {};
  @Event onActions: () => void = () => {};

  aboutToAppear(): void {
    this.lastNodeName = this.node.name;
  }

  private cancelClearTimer(): void {
    if (this.clearRippleTimer >= 0) {
      clearTimeout(this.clearRippleTimer);
      this.clearRippleTimer = -1;
    }
    this.pendingSelect = false;
  }

  aboutToDisappear(): void {
    this.cancelClearTimer();
    this.press.reset();
  }

  aboutToRecycle(): void {
    this.cancelClearTimer();
    this.press.recycle();
  }

  aboutToReuse(): void {
    this.cancelClearTimer();
    this.lastNodeName = this.node.name;
    this.press.reset();
  }

  @Monitor('node')
  resetPress(): void {
    // 同一个节点从未选中变为选中时保留正在扩散的波纹，等 300ms 铺满后由选中底色无缝接手。
    if (this.node.name !== this.lastNodeName) {
      this.cancelClearTimer();
      this.lastNodeName = this.node.name;
      this.press.reset();
    }
  }

  private chosen(): boolean {
    return this.node.selected || this.node.pinned;
  }

  private marked(): boolean {
    return this.chosen() || this.node.pending;
  }

  private selectionLabel(): ResourceStr {
    if (this.node.pending) {
      return $r('app.string.proxy_selection_pending');
    }
    if (this.node.pinned) {
      return $r('app.string.proxy_pinned');
    }
    return this.node.selected ? this.node.online ? $r('app.string.proxy_actual') : $r('app.string.proxy_selected') :
      $r('app.string.proxy_choose_node');
  }

  private accessibleState(): string {
    const state = uiResourceText(this.getUIContext(), this.selectionLabel());
    const restriction = proxyNodeRestriction(this.node);
    return restriction === '' ? state : `${state}，${uiResourceText(this.getUIContext(), restriction)}`;
  }

  private surface(): ResourceColor {
    return this.nestedSurface ? this.appStyle.palette.proxyNodeBackground : this.appStyle.palette.cardBackground;
  }

  @Computed
  get tagParts(): NodeNameParts {
    if (this.node.nested) {
      return this.node.leafName !== '' && this.node.leafName !== this.node.name ?
        splitNodeTag(this.node.leafName) : EMPTY_NODE_PARTS;
    }
    return splitNodeTag(this.node.name);
  }

  build() {
    Stack({ alignContent: this.tight ? Alignment.BottomEnd : Alignment.TopEnd }) {
      Button({ type: ButtonType.Normal }) {
        PressRipple({ feedback: this.press, color: this.appStyle.palette.brandSoft })
      }
        .width('100%')
        .height('100%')
        .padding(0)
        // 选中底色 brandSoft 为半透明；波纹扩满 300ms 前暂不叠加宿主底色，到点同一帧切走波纹避免双层变深。
        .backgroundColor(this.chosen() && !this.pendingSelect ? this.appStyle.palette.brandSoft : Color.Transparent)
        .animation(this.env.motionEnabled && !this.chosen() ? { duration: 200, curve: Curve.EaseOut } : { duration: 0 })
        .borderRadius(CARD_RADIUS)
        .clip(true)
        .stateEffect(false)
        .onSizeChange((_before: SizeOptions, after: SizeOptions): void => {
          this.press.resize(Number(after.width), Number(after.height));
        })
        .onTouch((event: TouchEvent): void => {
          if (!this.env.active) {
            this.press.reset();
            return;
          }
          if (event.type === TouchType.Down) {
            this.downWasChosen = this.chosen();
            if (this.downWasChosen) {
              this.press.reset();
              return;
            }
            this.cancelClearTimer();
            this.downAt = Date.now();
          } else if (this.downWasChosen) {
            return;
          }
          this.press.touch(event, this.getUIContext(), this.env.motionEnabled, true);
          if (event.type === TouchType.Up) {
            this.cancelClearTimer();
            const remaining = this.env.motionEnabled ? Math.max(0, 300 - (Date.now() - this.downAt)) : 0;
            if (remaining === 0) {
              this.press.reset();
            } else {
              this.pendingSelect = true;
              this.clearRippleTimer = setTimeout((): void => {
                this.clearRippleTimer = -1;
                this.pendingSelect = false;
                this.press.reset();
              }, remaining);
            }
          }
        })
        .accessibilityText(this.node.name)
        .accessibilityDescription(this.accessibleState())
        .accessibilitySelected(this.chosen())
        .enabled(this.node.selectable)
        .onClick(() => {
          if (this.env.active && this.node.selectable) {
            this.onChoose();
          }
        })
      Column() {
        Row() {
          ProxyNodeName({ node: this.node, textSize: this.tight ? 13 : 14.5, leading: this.tight ? 17 : 19,
            lines: this.cardType === 'compact' ? 1 : 2, stripTag: !this.tight && !this.node.nested })
        }
        .width('100%')
        .height((this.cardType === 'compact' ? 19 : 38) * this.env.textScale)
        .padding({ right: this.marked() && !this.tight ? 22 : 0 })
        .alignItems(VerticalAlign.Top)
        .hitTestBehavior(HitTestMode.None)
        Row({ space: 6 }) {
          if (!this.tight) {
            Row({ space: 4 }) {
              if (this.node.nested && this.node.leafName !== '' && this.node.leafName !== this.node.name) {
                Text() {
                  Span(proxyNodeProtocol(this.node))
                  Span(` · ${displayNodeText(this.tagParts.name)}`)
                }
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(11.5)
                .lineHeight(15)
                .fontColor(this.node.leafRetired ? $r('app.color.warning') : $r('sys.color.font_secondary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
                .hitTestBehavior(HitTestMode.None)
              } else {
                Text(proxyNodeProtocol(this.node))
                  .fontFamily(this.appStyle.fontFamily)
                  .fontSize(11.5)
                  .lineHeight(15)
                  .fontColor(this.node.leafRetired ? $r('app.color.warning') : $r('sys.color.font_secondary'))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)
                  .hitTestBehavior(HitTestMode.None)
              }
              if (this.tagParts.tag !== '') {
                NodeTagChip({ tag: this.tagParts.tag, multiplier: this.tagParts.multiplier })
              }
            }
            .layoutWeight(1)
            .clip(true)
            .hitTestBehavior(HitTestMode.None)
          }
          Row() {
            ProxyDelay({ node: this.node, env: this.env,
              restriction: proxyNodeRestriction(this.node), onTest: () => this.onTest() })
          }
          .hitTestBehavior(HitTestMode.BLOCK_HIERARCHY)
        }
        .height(16 * this.env.textScale)
        .width('100%')
        .alignItems(VerticalAlign.Center)
        .hitTestBehavior(HitTestMode.None)
      }
      .width('100%')
      .height('100%')
      .padding({
        left: this.tight ? 9 : 12, right: this.tight ? 9 : 12,
        top: this.cardType === 'compact' ? 9 : 11, bottom: this.cardType === 'compact' ? 8 : 10
      })
      .justifyContent(FlexAlign.SpaceBetween)
      .alignItems(HorizontalAlign.Start)
      .hitTestBehavior(HitTestMode.None)
      if (this.marked()) {
        Column() {
          ProxyNodeMark({ node: this.node, env: this.env, markSize: this.tight ? 18 : 20 })
        }
        .margin(this.tight ? 7 : 9)
        .hitTestBehavior(HitTestMode.None)
        .transition(this.env.motionEnabled ?
          TransitionEffect.OPACITY.combine(TransitionEffect.scale({ x: 0.2, y: 0.2 })) : TransitionEffect.IDENTITY)
      }
    }
    .width('100%')
    .height(proxyCardHeight(this.cardType, this.env.textScale))
    .borderRadius(CARD_RADIUS)
    .backgroundColor(this.surface())
    // 宽屏选中只改变底色，描边留给定位高亮，避免尺寸变化打断触点波纹。
    .animation(undefined)
    .border({
      width: this.node.located ? 2 : !this.env.wide && this.chosen() ? 1.5 : 0,
      color: this.node.located ? this.appStyle.palette.brand : this.appStyle.palette.brandPulse
    })
    .shadow(this.node.located ? { radius: 12, color: this.appStyle.palette.brandPulse } : undefined)
    .animation({ duration: this.env.motionEnabled ? 220 : 0, curve: Curve.EaseOut })
    // 长按优先于卡片自身的点击，松手早于阈值时仍按点击处理。
    .priorityGesture(LongPressGesture({ duration: 450 }).onAction((): void => {
      if (this.env.active) {
        this.press.reset();
        this.onActions();
      }
    }))
  }
}
