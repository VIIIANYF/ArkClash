import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { AppGlyph } from '../../components/AppGlyph';
import { SHEET_CONTENT_GAP, SHEET_HEADER_TOP_PLAIN } from '../../components/ScrollSheet';
import { uiResourceText } from '../../components/ResourceText';
import { dashboardCardGlyph, dashboardCardTitle } from './DashboardLayout';

const TILE_GAP = 10;

/** 添加组件抽屉：两列磁贴列出还没放到首页的卡片，点一下加入。 */
@ComponentV2
export struct DashboardAddSheet {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param cards: string[] = [];
  @Param busy: boolean = false;
  @Event onAdd: (id: string) => void = (_id: string): void => {};

  @Builder
  Tile(id: string) {
    Button({ type: ButtonType.Normal, stateEffect: true }) {
      Stack({ alignContent: Alignment.TopEnd }) {
        Column() {
          AppGlyph({ name: dashboardCardGlyph(id), iconSize: 22, iconColor: $r('sys.color.font_secondary') })
          Blank()
          Text(dashboardCardTitle(id))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(14.5)
            .fontWeight(600)
            .fontColor($r('sys.color.font_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .width('100%')
        .height('100%')
        .alignItems(HorizontalAlign.Start)
        .padding(16)
        Stack() {
          AppGlyph({ name: 'add', iconSize: 14, iconColor: this.appStyle.palette.onBrand })
        }
        .width(26)
        .height(26)
        .borderRadius(13)
        .backgroundColor(this.appStyle.palette.brand)
        .margin({ top: 12, right: 12 })
      }
      .width('100%')
      .height('100%')
    }
    .width('100%')
    .height(96)
    .padding(0)
    .borderRadius(22)
    .backgroundColor(this.appStyle.palette.tileBackground)
    .accessibilityText(uiResourceText(this.getUIContext(), dashboardCardTitle(id)))
    .onClick((): void => { if (!this.busy) { this.onAdd(id); } })
  }

  build() {
    Column() {
      Text($r('app.string.dash_add_cards'))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(20)
        .lineHeight(26)
        .fontWeight(600)
        .width('100%')
        .padding({ left: 16, right: 16, top: SHEET_HEADER_TOP_PLAIN, bottom: SHEET_CONTENT_GAP })
      if (this.cards.length === 0) {
        Text($r('app.string.dash_all_added'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(13.5)
          .fontColor($r('sys.color.font_tertiary'))
          .width('100%')
          .padding({ left: 16, right: 16, top: 8, bottom: 28 })
      } else {
        Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween }) {
          ForEach(this.cards, (id: string): void => {
            Column() { this.Tile(id) }
              .width(`calc(50% - ${TILE_GAP / 2}vp)`)
              .margin({ bottom: TILE_GAP })
          }, (id: string): string => id)
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 10 })
      }
    }
    .width('100%')
  }
}
