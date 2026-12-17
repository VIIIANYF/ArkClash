import { common } from '@kit.AbilityKit';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { connection, Connection } from '../../client/Connection';
import { TrafficUsage, trafficUsage, USAGE_DAYS } from '../../client/TrafficUsage';
import { uiResourceText } from '../../components/ResourceText';
import { DASHBOARD_CARD } from '../../components/Theme';
import { DashboardCardHeader } from './DashboardCardHeader';
import { dashboardTraffic } from './DashboardFormat';

const BAR_AREA_WIDTH = 150;
const BAR_AREA_HEIGHT = 46;
// 用量很少或为零的日子也留一截，7 天的位置看得出来。
const BAR_MIN_HEIGHT = 4;
const DAY_INDICES: number[] = [0, 1, 2, 3, 4, 5, 6];

/** 流量使用卡：今日经内核的上下行合计，右侧是最近 7 天的柱状图。 */
@ComponentV2
export struct DashboardUsage {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param visible: boolean = false;
  @Local private conn: Connection = connection;
  @Local private usage: TrafficUsage = trafficUsage;
  private context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;

  aboutToAppear(): void {
    this.sync();
  }

  aboutToDisappear(): void {
    this.usage.stop();
  }

  @Monitor('visible', 'conn.coreReady', 'conn.hostState', 'conn.bootId')
  sync(): void {
    this.usage.observe(this.context.filesDir, this.visible,
      this.conn.coreReady && this.conn.hostState === 'running', this.conn.bootId);
  }

  private today(): string {
    return this.usage.days.length === 0 ? '—' : dashboardTraffic(this.usage.days[this.usage.days.length - 1]);
  }

  @Computed
  get peak(): number {
    let max = 1;
    for (const value of this.usage.days) {
      if (value > max) {
        max = value;
      }
    }
    return max;
  }

  private barHeight(day: number): number {
    const days = this.usage.days;
    return Math.max(BAR_MIN_HEIGHT, BAR_AREA_HEIGHT * (day < days.length ? days[day] : 0) / this.peak);
  }

  private spoken(): string {
    const context = this.getUIContext();
    return `${uiResourceText(context, $r('app.string.card_traffic_usage'))} ` +
      `${uiResourceText(context, $r('app.string.dash_usage_today'))} ${this.today()}`;
  }

  build() {
    Column({ space: 12 }) {
      DashboardCardHeader({ title: $r('app.string.card_traffic_usage'), glyph: 'usage' })
      Row({ space: 16 }) {
        Column({ space: 2 }) {
          Text(this.today())
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(17.5)
            .minFontSize(12)
            .maxFontSize(17.5)
            .heightAdaptivePolicy(TextHeightAdaptivePolicy.MIN_FONT_SIZE_FIRST)
            .lineHeight(23)
            .height(23)
            .width('100%')
            .fontWeight(600)
            .fontColor($r('sys.color.font_primary'))
            .fontFeature('"tnum" on')
            .maxLines(1)
          Text($r('app.string.dash_usage_today'))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(12.5)
            .lineHeight(17)
            .height(17)
            .fontColor($r('sys.color.font_secondary'))
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        Row({ space: 6 }) {
          ForEach(DAY_INDICES, (day: number): void => {
            Column()
              .layoutWeight(1)
              .height(this.barHeight(day))
              .borderRadius(4)
              .backgroundColor(this.appStyle.palette.brand)
              .opacity(day === USAGE_DAYS - 1 ? 1 : 0.2)
          }, (day: number): string => `${day}`)
        }
        .width(BAR_AREA_WIDTH)
        .height(BAR_AREA_HEIGHT)
        .alignItems(VerticalAlign.Bottom)
      }
      .width('100%')
      .alignItems(VerticalAlign.Bottom)
    }
    .alignItems(HorizontalAlign.Start)
    .attributeModifier(DASHBOARD_CARD)
    .backgroundColor(this.appStyle.palette.cardBackground)
    .accessibilityGroup(true)
    .accessibilityText(this.spoken())
  }
}
