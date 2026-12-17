import { displayNodeText, NodeNameParts, splitChainTag } from '../../components/NodeRegion';
import { NodeTagChip } from '../../components/NodeTagChip';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { curves } from '@kit.ArkUI';
import { AppGlyph } from '../../components/AppGlyph';
import {
  contextMenuOptions, HEADER_MENU_FONT, HEADER_MENU_RADIUS, HEADER_MENU_WIDTH
} from '../../components/HeaderMenu';
import { LeafBadge } from '../../components/LeafBadge';
import { INTERACTIVE_FRAME_RATE } from '../../components/Motion';
import { SETTLE_SPRING } from '../../components/SheetParts';
import { uiResourceText } from '../../components/ResourceText';
import { ProxyLatencyChip } from './ProxyLatencyChip';
import { proxyBadgeCode, proxyBadgeGlyph, proxyTypeLabel } from './ProxyLabels';
import { PROXY_GROUP_RADIUS, proxyHeaderHeight } from './ProxyMetrics';
import { ProxyTestGlyph } from './ProxyTestGlyph';
import { ProxyGroupView } from './ProxyView';

// 代理组折叠与标题箭头共用临界阻尼响应式弹簧：中途反切继承速度，无过冲回弹，且缩短末尾停稳拖尾。
export const PROXY_FOLD_CURVE: ICurve = curves.responsiveSpringMotion(0.25, 1.0);

const BADGE_SIZE = 36;
const PLAIN_BADGE_SIZE = 26;
const TOOL_SIZE = 36;
const TOOL_ICON_SIZE = 18;
const TOOL_GAP = 6;
const HEADER_END = 12;
// 预留常见延迟与未测标签宽度，避免测速前后挤压左侧标题。
const HEADER_LATENCY_MIN_WIDTH = 72;
// 按压反馈和卡片边缘之间留出的一圈卡片色。
const PRESS_INSET = 4;

@ComponentV2
export struct ProxyGroupHeader {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require group: ProxyGroupView;
  @Param online: boolean = false;
  @Param offlineWritable: boolean = false;
  @Param searching: boolean = false;
  // 仅在测速等持续动效运行时由宿主传入 true，避免切页触发静止标题重绘。
  @Param statusMotion: boolean = false;
  @Param motionEnabled: boolean = false;
  @Param textScale: number = 1;
  @Local private menuShown: boolean = false;
  @Event onToggle: () => void = () => {};
  @Event onLocate: () => void = () => {};
  @Event onTest: () => void = () => {};
  @Event onClearPin: () => void = () => {};
  @Local iconFailed: boolean = false;

  @Monitor('group.icon')
  resetIcon(): void {
    this.iconFailed = false;
  }

  private toolsShown(): boolean {
    return this.group.expanded && !this.searching;
  }

  private toolsWidth(): number {
    return TOOL_SIZE * 2 + TOOL_GAP;
  }

  private bottomRadius(): number {
    if (this.group.reveal.running) {
      return 0;
    }
    // 吸顶后下沿收成和上沿一样的圆角，和下面滚过的节点区分开。
    return this.group.expanded ? PROXY_GROUP_RADIUS * this.group.floating : PROXY_GROUP_RADIUS;
  }

  // 没有链路时不放空文字，换节点的翻入动画只在有新名字时触发。
  private chainItems(): string[] {
    return this.group.chain === '' ? [] : [this.group.chain];
  }

  private spring(): AnimateParam {
    return this.motionEnabled ? { curve: PROXY_FOLD_CURVE, expectedFrameRateRange: INTERACTIVE_FRAME_RATE } :
      { duration: 0 };
  }

  // 右侧延迟与操作按钮共用同一固定槽位，先淡出再淡入，避免两层重叠叠影。
  private slotFade(showing: boolean): AnimateParam {
    if (!this.motionEnabled) {
      return { duration: 0 };
    }
    return showing ? { duration: 140, delay: 70, curve: Curve.EaseOut, expectedFrameRateRange: INTERACTIVE_FRAME_RATE } :
      { duration: 70, curve: Curve.EaseOut, expectedFrameRateRange: INTERACTIVE_FRAME_RATE };
  }

  private hasGroupMenu(): boolean {
    return this.group.actualRetired || this.group.pinned !== '';
  }

  @Builder
  private groupMenu() {
    Menu() {
      if (this.group.actualRetired) {
        MenuItem({ content: $r('app.string.proxy_actual_retired') })
          .enabled(false)
      }
      if (this.group.pinned !== '') {
        MenuItem({ content: $r('app.string.proxy_pinned_name', displayNodeText(this.group.pinned)) })
          .enabled(false)
        MenuItem({ content: $r('app.string.proxy_clear_pin') })
          .enabled(this.online || this.offlineWritable)
          .onClick(() => this.onClearPin())
      }
    }
    .font(HEADER_MENU_FONT)
    .width(HEADER_MENU_WIDTH)
    .radius(HEADER_MENU_RADIUS)
  }

  @Builder
  private badge() {
    Stack() {
      if (this.group.icon !== '' && !this.iconFailed) {
        // 配置给了组图标时，图标放在徽章的位置上。
        LeafBadge({ leafSize: this.group.iconStyle === 'icon' ? PLAIN_BADGE_SIZE : BADGE_SIZE, active: false,
          plain: this.group.iconStyle === 'icon' })
        Image(this.group.icon)
          .width(this.group.iconStyle === 'icon' ? PLAIN_BADGE_SIZE : 22)
          .height(this.group.iconStyle === 'icon' ? PLAIN_BADGE_SIZE : 22)
          .objectFit(ImageFit.Contain)
          .onError(() => { this.iconFailed = true; })
      } else {
        LeafBadge({
          code: proxyBadgeCode(this.group.currentName === '' ? this.group.name : this.group.currentName),
          glyph: proxyBadgeGlyph(this.group.currentNested, this.group.currentType),
          leafSize: this.group.iconStyle === 'icon' ? PLAIN_BADGE_SIZE : BADGE_SIZE, codeSize: 11,
          active: false, plain: this.group.iconStyle === 'icon'
        })
      }
    }
    .margin({ right: 10 })
  }

  @Builder
  private pinnedChip() {
    Text($r('app.string.proxy_preferred'))
      .fontFamily(this.appStyle.fontFamily)
      .fontSize(11)
      .lineHeight(14)
      .fontWeight(600)
      .fontColor(this.appStyle.palette.brand)
      .maxLines(1)
      .padding({ left: 7, right: 7, top: 3, bottom: 3 })
      .flexShrink(0)
      .borderRadius(10)
      .backgroundColor(this.appStyle.palette.brandSoft)
  }

  @Builder
  private titleColumn() {
    Column() {
      // 组名与链路各占整行，折叠态的类型移到右侧延迟下方，避免把组名或出口名挤短。
      Row({ space: 6 }) {
        Text(displayNodeText(this.group.name))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(16)
          .lineHeight(22)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .maxLines(1)
          .wordBreak(WordBreak.BREAK_ALL)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .flexShrink(1)
        // 展开后右侧切换为定位和测速按钮，仅在存在手动首选时在组名旁保留提示。
        if (this.toolsShown() && this.group.pinned !== '') {
          this.pinnedChip()
        }
      }
      .width('100%')
      if (this.group.chain !== '') {
        Row() {
          // 按出口名重建文字，换节点时新名字从下方翻上来。
          ForEach(this.chainItems(), (chain: string): void => {
            ProxyGroupChainText({ chain: chain, retired: this.group.actualRetired })
              .transition(this.motionEnabled ?
                TransitionEffect.asymmetric(
                  TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: 8 }))
                    .animation({ curve: SETTLE_SPRING }),
                  TransitionEffect.IDENTITY) : TransitionEffect.IDENTITY)
          }, (chain: string): string => chain)
        }
        .width('100%')
        .height(20 * this.textScale)
      }
    }
    .layoutWeight(1)
    .alignItems(HorizontalAlign.Start)
  }

  build() {
    Stack({ alignContent: Alignment.End }) {
      Button({ type: ButtonType.Normal }) {
        Row() {
          if (this.group.iconStyle !== 'hidden') {
            this.badge()
          }
          this.titleColumn()
          // 固定槽位容纳延迟与类型，展开后原地淡出给定位与测速按钮，标题宽度保持稳定。
          Stack({ alignContent: Alignment.End }) {
            Column({ space: 2 }) {
              ProxyLatencyChip({
                delayValue: this.group.delay, testing: this.group.phase !== 'idle',
                motionEnabled: this.motionEnabled && this.statusMotion, chipHeight: 22,
                minimumWidth: HEADER_LATENCY_MIN_WIDTH
              })
              Text(this.group.pinned !== '' ? $r('app.string.proxy_preferred') : proxyTypeLabel(this.group.type))
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(11)
                .lineHeight(14)
                .fontWeight(this.group.pinned !== '' ? 600 : 500)
                .fontColor(this.group.pinned !== '' ? this.appStyle.palette.brand : $r('sys.color.font_secondary'))
                .maxLines(1)
                .padding({ right: 2 })
            }
            .alignItems(HorizontalAlign.End)
            .opacity(this.toolsShown() ? 0 : 1)
            .animation(this.slotFade(!this.toolsShown()))
          }
          .width(this.toolsWidth())
          .margin({ left: 8 })
          Stack() {
            AppGlyph({ name: 'chevronDown', iconSize: TOOL_ICON_SIZE })
              .rotate({ angle: this.group.expanded ? 180 : 0 })
              .animation(this.spring())
          }
          .width(TOOL_SIZE)
          .height(TOOL_SIZE)
          .borderRadius(TOOL_SIZE / 2)
          .backgroundColor(this.appStyle.palette.surfaceBlock)
          .margin({ left: TOOL_GAP })
        }
        .width('100%')
      }
      .width('100%')
      .height('100%')
      .padding({ left: (this.group.iconStyle === 'hidden' ? 16 : 14) - PRESS_INSET, right: HEADER_END - PRESS_INSET })
      .borderRadius(PROXY_GROUP_RADIUS - PRESS_INSET)
      .backgroundColor(Color.Transparent)
      .accessibilityText(this.group.name)
      .accessibilityDescription(this.group.actualRetired ?
        uiResourceText(this.getUIContext(), $r('app.string.proxy_actual_retired')) : this.group.chain)
      // 点击有效性由列表侧按页签可见态拦截，不靠禁用态置灰整行导致切页闪烁。
      .onClick(() => this.onToggle())
      if (!this.searching) {
        Row({ space: TOOL_GAP }) {
          Button({ type: ButtonType.Circle }) {
            AppGlyph({ name: 'locate', iconSize: TOOL_ICON_SIZE })
          }
          .width(TOOL_SIZE)
          .height(TOOL_SIZE)
          .padding(0)
          .backgroundColor(this.appStyle.palette.surfaceBlock)
          .accessibilityText($r('app.string.proxy_locate_selected'))
          .onClick(() => {
            if (this.toolsShown()) {
              this.onLocate();
            }
          })
          Button({ type: ButtonType.Circle }) {
            if (this.group.testing && this.statusMotion) {
              ProxyTestGlyph({ motionEnabled: this.motionEnabled })
            } else {
              AppGlyph({ name: 'bolt', iconSize: TOOL_ICON_SIZE,
                iconColor: this.online ? $r('sys.color.icon_primary') : $r('sys.color.font_tertiary') })
            }
          }
          .width(TOOL_SIZE)
          .height(TOOL_SIZE)
          .padding(0)
          .backgroundColor(this.group.testing ? this.appStyle.palette.brand : this.appStyle.palette.surfaceBlock)
          .accessibilityText($r('app.string.proxy_test_current_group'))
          // 内核未就绪时仍可点，由页面提示连接后再测。
          .onClick(() => {
            if (this.toolsShown() && !this.group.testing) {
              this.onTest();
            }
          })
        }
        .width(this.toolsWidth())
        .height(TOOL_SIZE)
        .justifyContent(FlexAlign.End)
        .opacity(this.toolsShown() ? 1 : 0)
        .animation(this.slotFade(this.toolsShown()))
        // 默认命中保留子按钮并挡住下层的折叠按钮；收起时整行都归折叠按钮。
        .hitTestBehavior(this.toolsShown() ? HitTestMode.Default : HitTestMode.None)
        .margin({ right: HEADER_END - PRESS_INSET + TOOL_SIZE + TOOL_GAP })
      }
    }
    .width('100%')
    .height(proxyHeaderHeight(this.textScale))
    .padding(PRESS_INSET)
    .borderRadius({ topLeft: PROXY_GROUP_RADIUS, topRight: PROXY_GROUP_RADIUS,
      bottomLeft: this.bottomRadius(), bottomRight: this.bottomRadius() })
    .backgroundColor(this.appStyle.palette.cardBackground)
    // 常态分组卡与配置页一致无外阴影；吸顶浮于节点行上方时按 lift 渐显阴影区分层级。
    .shadow(this.group.lift > 0 ? { radius: 16 * this.group.lift, offsetY: 4 * this.group.lift,
      color: $r('app.color.dashboard_shadow') } : undefined)
    // 仅在存在可展示项（退役提示或首选节点）时弹出跟随菜单，避免空菜单抬起卡片并露出白点。
    .bindContextMenu(this.menuShown, this.groupMenu, contextMenuOptions(this.motionEnabled, {
      onDisappear: (): void => { this.menuShown = false; }
    }, PROXY_GROUP_RADIUS))
    .parallelGesture(LongPressGesture({ repeat: false }).onAction((): void => {
      if (this.hasGroupMenu()) {
        this.menuShown = true;
      }
    }))
  }
}

@ComponentV2
struct ProxyGroupChainText {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require chain: string;
  @Param retired: boolean = false;

  @Computed
  get parts(): NodeNameParts {
    return splitChainTag(this.chain);
  }

  build() {
    Row({ space: 6 }) {
      Text(displayNodeText(this.parts.name))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(12.5)
        .lineHeight(20)
        .fontColor(this.retired ? $r('app.color.warning') : $r('sys.color.font_secondary'))
        .maxLines(1)
        .wordBreak(WordBreak.BREAK_ALL)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .flexShrink(1)
      if (this.parts.tag !== '') {
        NodeTagChip({ tag: this.parts.tag, multiplier: this.parts.multiplier })
      }
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }
}
