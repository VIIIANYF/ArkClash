import { EmptyAction, EmptyKind, IllustratedEmpty } from './IllustratedEmpty';

/**
 * 没有内容时的占位，统一走设计规范的插画空状态（IllustratedEmpty）：
 * 空列表和整页加载是浣熊，搜索无结果是举着放大镜的浣熊，读取失败换成单个图标块；有主操作时放一枚胶囊按钮。
 * 页面不在前台或开了减弱动态时 motion 传假。
 */
@ComponentV2
export struct EmptyState {
  @Param title: ResourceStr = '';
  @Param hint: ResourceStr = '';
  @Param actionLabel: ResourceStr = '';
  @Param actionIcon: Resource | undefined = undefined;
  @Param kind: EmptyKind = 'empty';
  @Param motion: boolean = true;
  @Event onAction: () => void = () => {};

  @Builder
  Actions() {
    if (this.actionLabel !== '') {
      EmptyAction({
        icon: this.actionIcon ?? (this.kind === 'failed' ? $r('sys.symbol.arrow_clockwise') : $r('sys.symbol.xmark')),
        label: this.actionLabel, primary: true, motion: this.motion, onPress: (): void => this.onAction()
      })
    }
  }

  build() {
    IllustratedEmpty({
      kind: this.kind, motion: this.motion, heading: this.title, hint: this.hint, actionsForNoMatch: true,
      actions: (): void => { this.Actions(); }
    })
      .width('100%')
      .height('100%')
  }
}
