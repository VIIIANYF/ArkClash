import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { uiResourceText } from '../../components/ResourceText';
import { SymbolIcon } from '../../components/SymbolIcon';
import { COMPACT_TITLE_LINE_HEIGHT, COMPACT_TITLE_SIZE, HEADER_ACTION, HEADER_GAP, HEADER_ICON_SIZE,
  PAGE_GUTTER, SHEET_HEADER_HEIGHT } from '../../components/Theme';

@ComponentV2
export struct ProfileSheetHeader {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param titleText: ResourceStr = '';
  @Param confirmLabel: ResourceStr = $r('app.string.action_save');
  @Param saving: boolean = false;
  @Param canSave: boolean = true;
  @BuilderParam actions: () => void = profileHeaderActions;
  @Event onSave: () => void = (): void => {};
  @Event onClose: () => void = (): void => {};

  build() {
    Row({ space: HEADER_GAP }) {
      Button({ type: ButtonType.Circle }) {
        SymbolIcon({ symbol: $r('sys.symbol.xmark'), iconSize: HEADER_ICON_SIZE, iconColor: $r('sys.color.font_primary') })
          .opacity(this.saving ? 0.38 : 1)
      }
      .attributeModifier(HEADER_ACTION)
      .systemMaterial(this.appStyle.headerMaterial())
      // 沉浸材质按钮初始禁用后恢复 .enabled(true) 会残留在置灰态，用命中拦截与图标透明度控制可用态。
      .stateEffect(!this.saving)
      .hitTestBehavior(this.saving ? HitTestMode.None : HitTestMode.Default)
      .accessibilityText($r('app.string.action_cancel'))
      .onClick((): void => {
        if (!this.saving) {
          this.onClose();
        }
      })
      Text(this.titleText)
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(COMPACT_TITLE_SIZE).lineHeight(COMPACT_TITLE_LINE_HEIGHT).fontWeight(600)
        .fontColor($r('sys.color.font_primary'))
        .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.Center).layoutWeight(1)
      this.actions()
      Button({ type: ButtonType.Circle }) {
        if (this.saving) {
          LoadingProgress().width(HEADER_ICON_SIZE).height(HEADER_ICON_SIZE).color(this.appStyle.palette.brand)
        } else {
          SymbolIcon({ symbol: $r('sys.symbol.checkmark'), iconSize: HEADER_ICON_SIZE, iconColor: this.appStyle.palette.brand })
            .opacity(this.canSave ? 1 : 0.38)
        }
      }
      .attributeModifier(HEADER_ACTION)
      .systemMaterial(this.appStyle.headerMaterial())
      .stateEffect(this.canSave && !this.saving)
      .hitTestBehavior(this.canSave && !this.saving ? HitTestMode.Default : HitTestMode.None)
      .accessibilityText(uiResourceText(this.getUIContext(), this.confirmLabel))
      .onClick((): void => {
        if (this.canSave && !this.saving) {
          this.onSave();
        }
      })
    }
    .width('100%').height(SHEET_HEADER_HEIGHT).padding({ left: PAGE_GUTTER, right: PAGE_GUTTER })
  }
}

@Builder
function profileHeaderActions() {}
