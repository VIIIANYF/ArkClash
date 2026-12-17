import { AppearanceState, appAppearance } from './AppearanceState';
import { EmptyAction, EmptyKind, IllustratedEmpty } from './IllustratedEmpty';
import { SymbolIcon } from './SymbolIcon';

/**
 * 没有内容时的占位，统一走设计规范的插画空状态（IllustratedEmpty）：
 * 空列表是一叠卡片、标题和说明；搜索无结果、读取失败换成单个图标块；有主操作时放一枚胶囊按钮。
 * icon 是页面自己的图标，画在最前那张卡里。
 */
@ComponentV2
export struct EmptyState {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param icon: Resource = $r('sys.symbol.doc_text');
  @Param title: ResourceStr = '';
  @Param hint: ResourceStr = '';
  @Param actionLabel: ResourceStr = '';
  @Param actionIcon: Resource | undefined = undefined;
  @Param kind: EmptyKind = 'empty';
  @Event onAction: () => void = () => {};

  @Builder
  Bar(width: number, height: number, color: ResourceColor) {
    Row().width(width).height(height).borderRadius(height / 2).backgroundColor(color)
  }

  // 插画最前面那张卡：页面图标、两道文字骨架和一枚灰色胶囊。
  @Builder
  FrontContent() {
    Row({ space: 12 }) {
      Stack() {
        SymbolIcon({ symbol: this.icon, iconSize: 18, iconColor: this.appStyle.palette.brand })
      }
      .width(34)
      .height(34)
      .borderRadius(17)
      .backgroundColor(this.appStyle.palette.brandSoft)
      Column({ space: 6 }) {
        this.Bar(86, 8, this.appStyle.palette.track)
        this.Bar(52, 6, this.appStyle.palette.divider)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      Row()
        .width(40)
        .height(20)
        .borderRadius(10)
        .backgroundColor(this.appStyle.palette.track)
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  Actions() {
    if (this.actionLabel !== '') {
      EmptyAction({
        icon: this.actionIcon ?? (this.kind === 'failed' ? $r('sys.symbol.arrow_clockwise') : $r('sys.symbol.xmark')),
        label: this.actionLabel, primary: true, onPress: (): void => this.onAction()
      })
    }
  }

  build() {
    IllustratedEmpty({
      kind: this.kind, heading: this.title, hint: this.hint, actionsForNoMatch: true,
      front: (): void => { this.FrontContent(); },
      actions: (): void => { this.Actions(); }
    })
      .width('100%')
      .height('100%')
  }
}
