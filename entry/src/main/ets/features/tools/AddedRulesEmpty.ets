import { EmptyAction, EmptyKind, IllustratedEmpty } from '../../components/IllustratedEmpty';

/**
 * 附加规则页的占位：整页加载和空列表是同一只浣熊，空时一句说明和「添加规则」「快捷操作」两个入口；
 * 搜索无结果和读取失败换成单个图标块。
 */
@ComponentV2
export struct AddedRulesEmpty {
  @Param kind: EmptyKind = 'empty';
  @Param motion: boolean = true;
  @Param available: boolean = true;
  @Event onAdd: () => void = (): void => {};
  @Event onPresets: () => void = (): void => {};
  @Event onRetry: () => void = (): void => {};

  @Builder
  Actions() {
    if (this.kind === 'empty') {
      EmptyAction({ icon: $r('sys.symbol.plus'), label: $r('app.string.added_rules_add'), primary: true,
        motion: this.motion, available: this.available, onPress: (): void => this.onAdd() })
      EmptyAction({ icon: $r('sys.symbol.bolt'), label: $r('app.string.added_rules_presets'),
        motion: this.motion, available: this.available, onPress: (): void => this.onPresets() })
    } else {
      EmptyAction({ icon: $r('sys.symbol.arrow_clockwise'), label: $r('app.string.dns_override_retry'),
        motion: this.motion, available: this.available, onPress: (): void => this.onRetry() })
    }
  }

  private title(): Resource {
    if (this.kind === 'failed') { return $r('app.string.added_rules_load_failed'); }
    if (this.kind === 'noMatch') { return $r('app.string.added_rules_no_matches'); }
    return $r('app.string.added_rules_empty_title');
  }

  build() {
    IllustratedEmpty({
      kind: this.kind, motion: this.motion, heading: this.title(),
      hint: this.kind === 'empty' ? $r('app.string.added_rules_empty_hint') : '',
      actions: (): void => { this.Actions(); }
    })
      .width('100%')
      .height('100%')
  }
}
