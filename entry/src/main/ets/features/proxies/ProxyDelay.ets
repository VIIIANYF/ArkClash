import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { PulseDots } from '../../components/PulseDots';
import { uiResourceText } from '../../components/ResourceText';
import { proxyDelayInk, proxyDelayText } from './ProxyLabels';
import { ProxyLatencyChip } from './ProxyLatencyChip';
import { ProxyListEnv, ProxyNodeView } from './ProxyView';

/** 节点上的延迟读数，点它单独测这个节点。 */
@ComponentV2
export struct ProxyDelay {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require node: ProxyNodeView;
  @Param @Require env: ProxyListEnv;
  @Param chip: boolean = false;
  @Param textSize: number = 11.5;
  @Param textLeading: number = 15;
  @Param idleDash: boolean = false;
  @Param minTapWidth: number = 0;
  @Param restriction: ResourceStr = '';
  @Event onTest: () => void = () => {};

  private statusLabel(): ResourceStr {
    if (this.node.phase === 'queued') {
      return $r('app.string.proxy_test_queued');
    }
    return this.node.phase === 'running' ? $r('app.string.proxy_test_running') : proxyDelayText(this.node.delay);
  }

  private accessibleState(): string {
    const status = uiResourceText(this.getUIContext(), this.statusLabel());
    const restriction = this.restriction !== '' ? this.restriction :
      !this.node.online ? $r('app.string.proxy_test_offline') : '';
    return restriction === '' ? status : `${status}，${uiResourceText(this.getUIContext(), restriction)}`;
  }

  private canTap(): boolean {
    return this.env.active && this.node.testable && this.node.phase === 'idle';
  }

  build() {
    Button({ type: ButtonType.Normal }) {
      if (this.chip) {
        ProxyLatencyChip({
          delayValue: this.node.delay, testing: this.node.phase !== 'idle',
          motionEnabled: this.node.phase !== 'idle' && this.env.motionEnabled && this.env.active,
          chipHeight: 26, minimumWidth: 72
        })
      } else {
        // 用 Row 承载最小点击宽度和右对齐，避免 Text.width('100%') 在自适应 Button 内撑满 maxWidth 或裁切文本。
        Row() {
          if (this.node.phase !== 'idle') {
            PulseDots({ motionEnabled: this.env.motionEnabled && this.env.active })
          } else {
            Text(this.idleDash && this.node.delay === 0 ? '—' : proxyDelayText(this.node.delay))
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(this.textSize)
              .lineHeight(this.textLeading)
              .fontWeight(600)
              .fontFeature('"tnum" on')
              .fontColor(this.env.dimDelay ? $r('sys.color.font_tertiary') : proxyDelayInk(this.node.delay))
              .maxLines(1)
          }
        }
        .constraintSize({ minWidth: this.minTapWidth, minHeight: this.textLeading * this.env.textScale })
        .justifyContent(this.minTapWidth > 0 ? FlexAlign.End : FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
      }
    }
    .constraintSize({ minWidth: this.minTapWidth, minHeight: this.textLeading * this.env.textScale, maxWidth: 84 })
    .padding(0)
    .borderRadius(4)
    .backgroundColor(Color.Transparent)
    // 不随收起或切页切换 Button.enabled，避免系统禁用态半透明导致收起首帧整列延迟突然发灰。
    .stateEffect(this.node.testable && this.node.phase === 'idle')
    .accessibilityText($r('app.string.proxy_test_node'))
    .accessibilityDescription(this.accessibleState())
    .onClick(() => {
      if (this.canTap()) {
        this.onTest();
      }
    })
    .visibility(this.node.testable || this.node.phase !== 'idle' || this.node.delay !== 0 ?
      Visibility.Visible : Visibility.None)
  }
}
