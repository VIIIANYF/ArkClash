import { EmptyAction, IllustratedEmpty, LoadKind } from '../../components/IllustratedEmpty';
import { menuIcon } from '../../components/MenuIcon';

export type ScriptsEmptyKind = 'empty' | 'failed' | LoadKind;

/**
 * 脚本页的占位：整页加载和空列表是同一只浣熊，空时一句说明和「新建脚本」「导入」两个入口，
 * 「导入」在按钮上弹出链接和文件两种来源；读取失败换成警告图标块，只留「重试」。
 */
@ComponentV2
export struct ScriptsEmpty {
  @Param kind: ScriptsEmptyKind = 'empty';
  @Param motion: boolean = true;
  @Param available: boolean = true;
  @Event onCreate: () => void = (): void => {};
  @Event onImportUrl: () => void = (): void => {};
  @Event onImportFile: () => void = (): void => {};
  @Event onRetry: () => void = (): void => {};

  @Builder
  ImportMenu() {
    Menu() {
      MenuItem({ content: $r('app.string.script_import_url'),
        startIcon: menuIcon($r('sys.symbol.link')) })
        .onClick((): void => this.onImportUrl())
      MenuItem({ content: $r('app.string.script_import_file'),
        startIcon: menuIcon($r('sys.symbol.folder')) })
        .onClick((): void => this.onImportFile())
    }
  }

  @Builder
  Actions() {
    if (this.kind === 'empty') {
      EmptyAction({ icon: $r('sys.symbol.plus'), label: $r('app.string.script_create'), primary: true,
        motion: this.motion, available: this.available, onPress: (): void => this.onCreate() })
      EmptyAction({ icon: $r('sys.symbol.square_and_arrow_down'), label: $r('app.string.script_import'),
        motion: this.motion, available: this.available, hasMenu: true,
        menu: (): void => { this.ImportMenu(); } })
    } else {
      EmptyAction({ icon: $r('sys.symbol.arrow_clockwise'), label: $r('app.string.action_retry'),
        motion: this.motion, available: this.available, onPress: (): void => this.onRetry() })
    }
  }

  build() {
    IllustratedEmpty({
      kind: this.kind, motion: this.motion,
      heading: this.kind === 'failed' ? $r('app.string.script_err_store') : $r('app.string.script_no_items'),
      hint: this.kind === 'empty' ? $r('app.string.script_empty_hint') : '',
      actions: (): void => { this.Actions(); }
    })
      .width('100%')
      .height('100%')
  }
}
