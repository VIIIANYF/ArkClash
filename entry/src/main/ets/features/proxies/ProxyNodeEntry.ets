import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import {
  displayNodeText, EMPTY_NODE_PARTS, nodeRegionName, NodeNameParts, splitNodeTag
} from '../../components/NodeRegion';
import { NodeTagChip } from '../../components/NodeTagChip';
import { LeafBadge } from '../../components/LeafBadge';
import { uiResourceText } from '../../components/ResourceText';
import { ProxyDelay } from './ProxyDelay';
import { proxyBadgeCode, proxyBadgeGlyph, proxyNodeProtocol, proxyNodeRestriction } from './ProxyLabels';
import { ProxyDensity, ProxyIconStyle } from './ProxyLogic';
import { proxyEntryHeight } from './ProxyMetrics';
import { ProxyNodeMark } from './ProxyNodeMark';
import { ProxyNodeName } from './ProxyNodeName';
import { PressRipple, PressRippleState } from '../../components/PressRipple';
import { ProxyListEnv, ProxyNodeView } from './ProxyView';

const ENTRY_RADIUS = 20;
const ENTRY_COMPACT_RADIUS = 16;

/** 单列布局的节点行：对齐首页节点抽屉，名称独占首行，次行左为地区·协议·倍率、右为可点测延迟文字。 */
@ComponentV2
export struct ProxyNodeEntry {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require node: ProxyNodeView;
  @Param @Require env: ProxyListEnv;
  @Param cardType: ProxyDensity = 'standard';
  @Param iconStyle: ProxyIconStyle = 'filled';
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
    if (this.node.name !== this.lastNodeName) {
      this.cancelClearTimer();
      this.lastNodeName = this.node.name;
      this.press.reset();
    }
  }

  private chosen(): boolean {
    return this.node.selected || this.node.pinned;
  }

  private badgeSize(): number {
    if (this.cardType === 'loose') { return 42; }
    return this.cardType === 'compact' ? 34 : 40;
  }

  private badgeCodeSize(): number {
    return this.cardType === 'compact' ? 10.5 : 12;
  }

  private markSize(): number {
    return this.cardType === 'compact' ? 16 : 18;
  }

  private nameSize(): number {
    if (this.cardType === 'loose') { return 16; }
    return this.cardType === 'compact' ? 14.5 : 15.5;
  }

  private nameLeading(): number {
    if (this.cardType === 'loose') { return 22; }
    return this.cardType === 'compact' ? 19 : 20;
  }

  private subSize(): number {
    return this.cardType === 'compact' ? 11.5 : 12.5;
  }

  private subLeading(): number {
    return this.cardType === 'compact' ? 16 : 17;
  }

  private rowGap(): number {
    if (this.cardType === 'loose') { return 2; }
    return this.cardType === 'compact' ? 0 : 1;
  }

  private rowRadius(): number {
    return this.cardType === 'compact' ? ENTRY_COMPACT_RADIUS : ENTRY_RADIUS;
  }

  @Computed
  get nameParts(): NodeNameParts {
    if (this.node.nested) {
      return this.node.leafName !== '' && this.node.leafName !== this.node.name ?
        splitNodeTag(this.node.leafName) : EMPTY_NODE_PARTS;
    }
    return splitNodeTag(this.node.name);
  }

  @Computed
  get subtitlePrefix(): string {
    if (this.node.nested) {
      return '';
    }
    return nodeRegionName(this.node.name);
  }

  private accessibleState(): string {
    const restriction = proxyNodeRestriction(this.node);
    return restriction === '' ? uiResourceText(this.getUIContext(), proxyNodeProtocol(this.node)) :
      uiResourceText(this.getUIContext(), restriction);
  }

  build() {
    Stack() {
      Button({ type: ButtonType.Normal }) {
        PressRipple({ feedback: this.press, color: this.appStyle.palette.brandSoft })
      }
        .width('100%')
        .height('100%')
        .padding(0)
        // 选中底色 brandSoft 为半透明；波纹扩满 300ms 前暂不叠加宿主底色，到点同一帧切走波纹避免双层变深。
        .backgroundColor(this.chosen() && !this.pendingSelect ? this.appStyle.palette.brandSoft : Color.Transparent)
        .animation(this.env.motionEnabled && !this.chosen() ? { duration: 200, curve: Curve.EaseOut } : { duration: 0 })
        .borderRadius(this.rowRadius())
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
      Row({ space: this.cardType === 'compact' ? 10 : 12 }) {
        if (this.iconStyle !== 'hidden') {
          Stack({ alignContent: Alignment.BottomEnd }) {
            LeafBadge({ code: proxyBadgeCode(this.node.name),
              glyph: proxyBadgeGlyph(this.node.nested, this.node.type), leafSize: this.badgeSize(),
              codeSize: this.badgeCodeSize(), active: this.chosen(), plain: this.iconStyle === 'icon' })
            if (this.chosen() || this.node.pending) {
              Column() {
                ProxyNodeMark({ node: this.node, env: this.env, markSize: this.markSize() })
              }
              .borderRadius(this.markSize() / 2 + 2)
              .border({ width: 2, color: this.appStyle.palette.cardBackground })
              .offset({ x: 4, y: 4 })
            }
          }
          .width(this.badgeSize())
          .height(this.badgeSize())
          .hitTestBehavior(HitTestMode.None)
        }
        Column({ space: this.rowGap() }) {
          Row({ space: 6 }) {
            Row() {
              ProxyNodeName({
                node: this.node,
                textSize: this.nameSize(),
                leading: this.nameLeading(),
                lines: 1,
                stripTag: !this.node.nested,
                accentSelected: false
              })
            }
            .layoutWeight(1)
            .alignItems(VerticalAlign.Center)
            // 隐藏徽章时，选中/待定标记紧贴首行右侧。
            if (this.iconStyle === 'hidden' && (this.chosen() || this.node.pending)) {
              ProxyNodeMark({ node: this.node, env: this.env, markSize: this.markSize() })
            }
          }
          .width('100%')
          .height(this.nameLeading() * this.env.textScale)
          .alignItems(VerticalAlign.Center)
          .hitTestBehavior(HitTestMode.None)

          Row({ space: 8 }) {
            Row({ space: 6 }) {
              if (this.node.nested && this.node.leafName !== '' && this.node.leafName !== this.node.name) {
                Text() {
                  Span(proxyNodeProtocol(this.node))
                  Span(` · ${displayNodeText(this.nameParts.name)}`)
                }
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(this.subSize())
                .lineHeight(this.subLeading())
                .fontColor(this.node.leafRetired ? $r('app.color.warning') : $r('sys.color.font_secondary'))
                .maxLines(1)
                .wordBreak(WordBreak.BREAK_ALL)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .flexShrink(1)
              } else if (this.subtitlePrefix !== '') {
                Text() {
                  Span(`${this.subtitlePrefix} · `)
                  Span(proxyNodeProtocol(this.node))
                }
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(this.subSize())
                .lineHeight(this.subLeading())
                .fontColor(this.node.leafRetired ? $r('app.color.warning') : $r('sys.color.font_secondary'))
                .maxLines(1)
                .wordBreak(WordBreak.BREAK_ALL)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .flexShrink(1)
              } else {
                Text(proxyNodeProtocol(this.node))
                  .fontFamily(this.appStyle.fontFamily)
                  .fontSize(this.subSize())
                  .lineHeight(this.subLeading())
                  .fontColor(this.node.leafRetired ? $r('app.color.warning') : $r('sys.color.font_secondary'))
                  .maxLines(1)
                  .wordBreak(WordBreak.BREAK_ALL)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .flexShrink(1)
              }

              if (this.nameParts.tag !== '') {
                NodeTagChip({ tag: this.nameParts.tag, multiplier: this.nameParts.multiplier })
              }
            }
            .layoutWeight(1)
            .clip(true)
            .alignItems(VerticalAlign.Center)
            .hitTestBehavior(HitTestMode.None)

            if (this.node.testable || this.node.phase !== 'idle' || this.node.delay !== 0) {
              Row() {
                ProxyDelay({
                  node: this.node,
                  env: this.env,
                  chip: false,
                  textSize: this.subSize(),
                  textLeading: this.subLeading(),
                  idleDash: true,
                  minTapWidth: 48,
                  restriction: proxyNodeRestriction(this.node),
                  onTest: () => this.onTest()
                })
              }
              .hitTestBehavior(HitTestMode.BLOCK_HIERARCHY)
            }
          }
          .width('100%')
          .height(this.subLeading() * this.env.textScale)
          .alignItems(VerticalAlign.Center)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        .hitTestBehavior(HitTestMode.None)
      }
      .width('100%')
      .height('100%')
      .padding({ left: 10, right: 12 })
      .alignItems(VerticalAlign.Center)
      .hitTestBehavior(HitTestMode.None)
    }
    .width('100%')
    .height(proxyEntryHeight(this.cardType, this.env.textScale))
    .borderRadius(this.rowRadius())
    // 只为定位高亮的描边与阴影挂隐式动画，避免宽高与圆角在挂载和复用时触发额外布局动画。
    .animation(undefined)
    .border({ width: this.node.located ? 2 : 0, color: this.appStyle.palette.brand })
    .shadow(this.node.located ? { radius: 12, color: this.appStyle.palette.brandPulse } : undefined)
    .animation({ duration: this.env.motionEnabled ? 220 : 0, curve: Curve.EaseOut })
    // 长按优先于行自身的点击，松手早于阈值时仍按点击处理。
    .priorityGesture(LongPressGesture({ duration: 450 }).onAction((): void => {
      if (this.env.active) {
        this.press.reset();
        this.onActions();
      }
    }))
  }
}
