import { AppearanceState, appAppearance } from './AppearanceState';
import { uiResourceText } from './ResourceText';
import { PAGE_GUTTER } from './Theme';
import { SymbolIcon } from './SymbolIcon';

export interface SheetActionItem {
  key: string;
  label: ResourceStr;
  icon: Resource;
  danger?: boolean;
}

export interface SheetObjectHeader {
  badgeText?: string;
  badgeIcon?: Resource;
  badgeTint?: 'brand' | 'error' | 'warning' | 'neutral';
  title: ResourceStr;
  subtitle?: ResourceStr;
}

// 底部对象动作表：顶部展示操作对象摘要，下方按常规与危险操作分组呈现。
@ComponentV2
export struct ObjectActionSheet {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param header: SheetObjectHeader | undefined = undefined;
  @Param actions: SheetActionItem[] = [];
  @Param dangerActions: SheetActionItem[] = [];
  @BuilderParam details: () => void = this.EmptyDetails;
  @Event onAction: (key: string) => void = () => {};

  @Builder
  private EmptyDetails() {}

  private badgeBg(tint: string | undefined): ResourceColor {
    if (tint === 'error') {
      return $r('app.color.error_soft');
    }
    if (tint === 'warning') {
      return $r('app.color.warning_soft');
    }
    if (tint === 'neutral') {
      return this.appStyle.palette.surfaceBlock;
    }
    return this.appStyle.palette.brandSoft;
  }

  private badgeFg(tint: string | undefined): ResourceColor {
    if (tint === 'error') {
      return $r('app.color.status_error');
    }
    if (tint === 'warning') {
      return $r('app.color.warning');
    }
    if (tint === 'neutral') {
      return $r('sys.color.font_secondary');
    }
    return this.appStyle.palette.brand;
  }

  @Builder
  private ActionGroup(items: SheetActionItem[]) {
    Column() {
      ForEach(items, (item: SheetActionItem, index: number) => {
        if (index > 0) {
          Divider()
            .color(this.appStyle.palette.divider)
            .margin({ left: 52, right: 16 })
        }
        Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
          Row({ space: 14 }) {
            SymbolIcon({ symbol: item.icon, iconSize: 22, iconColor: item.danger === true ? $r('app.color.status_error') : $r('sys.color.icon_primary') })
            Text(item.label)
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(item.danger === true ? $r('app.color.status_error') : $r('sys.color.font_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
              .textAlign(TextAlign.Start)
          }
          .width('100%')
          .constraintSize({ minHeight: 54 })
          .padding({ left: 16, right: 16, top: 10, bottom: 10 })
          .alignItems(VerticalAlign.Center)
        }
        .width('100%')
        .padding(0)
        .borderRadius(0)
        .backgroundColor(Color.Transparent)
        .accessibilityText(uiResourceText(this.getUIContext(), item.label))
        .onClick((): void => { this.onAction(item.key); })
      }, (item: SheetActionItem): string => item.key)
    }
    .width('100%')
    .backgroundColor(this.appStyle.palette.cardBackground)
    .borderRadius(16)
    .clip(true)
  }

  build() {
    Column({ space: 12 }) {
      if (this.header !== undefined) {
        Row({ space: 12 }) {
          Stack() {
            if (this.header.badgeIcon !== undefined) {
              SymbolIcon({ symbol: this.header.badgeIcon, iconSize: 20, iconColor: this.badgeFg(this.header.badgeTint) })
            } else {
              Text(this.header.badgeText ?? '')
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(15)
                .fontWeight(600)
                .fontColor(this.badgeFg(this.header.badgeTint))
            }
          }
          .width(40)
          .height(40)
          .borderRadius(12)
          .backgroundColor(this.badgeBg(this.header.badgeTint))
          .flexShrink(0)

          Column({ space: 2 }) {
            Text(this.header.title)
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(16)
              .fontWeight(600)
              .fontColor($r('sys.color.font_primary'))
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
            if (this.header.subtitle !== undefined && this.header.subtitle !== '') {
              Text(this.header.subtitle)
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(13)
                .fontColor($r('sys.color.font_secondary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .width('100%')
            }
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 14, bottom: 14 })
        .backgroundColor(this.appStyle.palette.cardBackground)
        .borderRadius(16)
        .alignItems(VerticalAlign.Center)
      }

      this.details()

      if (this.actions.length > 0) {
        this.ActionGroup(this.actions)
      }
      if (this.dangerActions.length > 0) {
        this.ActionGroup(this.dangerActions)
      }
    }
    .width('100%')
    .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 16, bottom: 28 })
  }
}

/** 诊断导出方式选择抽屉：内核页与日志页共用同一套版式与文案。 */
@ComponentV2
export struct DiagnosticExportSheet {
  @Event onSelect: (redact: boolean) => void = (): void => {};

  build() {
    ObjectActionSheet({
      header: {
        badgeIcon: $r('sys.symbol.doc_plaintext'),
        badgeTint: 'brand',
        title: $r('app.string.logs_export_diagnostics'),
        subtitle: $r('app.string.kernel_diag_hint')
      } as SheetObjectHeader,
      actions: [
        { key: 'redacted', label: $r('app.string.logs_export_redacted'), icon: $r('sys.symbol.checkmark_shield') },
        { key: 'raw', label: $r('app.string.logs_export_raw'), icon: $r('sys.symbol.doc_plaintext') }
      ] as SheetActionItem[],
      onAction: (key: string): void => {
        this.onSelect(key !== 'raw');
      }
    })
  }
}
