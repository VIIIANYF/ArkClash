import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { dashboardCount, dashboardTraffic, dashboardTrafficValue } from './DashboardFormat';
import { DASHBOARD_CARD } from '../../components/Theme';
import { WindowInsets, windowInsets } from '../../components/WindowInsets';
import { DashboardUsageRing } from './DashboardUsageRing';
import { DashboardCardHeader } from './DashboardCardHeader';
import { DashboardFigure } from './DashboardFigure';

const DASHBOARD_DAY_MS = 24 * 60 * 60 * 1000;
// 剩余天数不多时副标题改用告警色。
const EXPIRY_WARNING_DAYS = 7;

@ComponentV2
export struct DashboardProfile {
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private insets: WindowInsets = windowInsets();
  @Local private narrow: boolean = false;
  @Param visible: boolean = false;
  @Param interactive: boolean = true;
  @Param profileLoaded: boolean = true;
  @Param profileReady: boolean = false;
  @Param profileName: string = '';
  @Param profileUpdatable: boolean = true;
  @Param profileSource: string = '';
  @Param usedBytes: number = 0;
  @Param totalBytes: number = 0;
  @Param expireAt: number = 0;
  @Param groupCount: number = -1;
  @Param proxyCount: number = -1;
  @Param ruleCount: number = -1;
  @Event onAdd: () => void = () => {};
  @Event onDetails: () => void = () => {};
  @Local clock: number = Date.now();

  aboutToAppear(): void {
    this.sync();
  }

  // 剩余天数按天变化，页面重新可见时取一次当前时间就够了，不挂定时器。
  @Monitor('visible')
  sync(): void {
    if (this.visible) {
      this.clock = Date.now();
    }
  }

  private tight(): boolean {
    return this.insets.wide && this.narrow;
  }

  private usedRatio(): number {
    return this.totalBytes > 0 ? Math.max(0, Math.min(1, this.usedBytes / this.totalBytes)) : 0;
  }

  private daysLeft(): number {
    return Math.max(0, Math.floor((this.expireAt * 1000 - this.clock) / DASHBOARD_DAY_MS));
  }

  private expiring(): boolean {
    return this.expireAt > 0 && this.daysLeft() <= EXPIRY_WARNING_DAYS;
  }

  // 半宽卡放不下两个单位：总量和已用量单位相同时只写数字。
  private quota(): ResourceStr {
    const total = dashboardTrafficValue(this.totalBytes);
    const used = dashboardTrafficValue(Math.max(0, this.usedBytes));
    const text = total.unit === used.unit ? total.amount : `${total.amount} ${total.unit}`;
    return this.expireAt > 0 ? $r('app.string.dash_quota_with_days', text, this.daysLeft()) :
      $r('app.string.dash_quota_total', text);
  }

  private source(): ResourceStr {
    if (this.profileSource === 'custom') {
      return $r('app.string.dash_profile_custom_type');
    }
    return this.profileUpdatable ? $r('app.string.dash_profile_remote') : $r('app.string.profile_source_local');
  }

  @Builder
  Usage() {
    Row({ space: this.tight() ? 5 : 10 }) {
      DashboardUsageRing({ share: this.usedRatio(), ringSize: this.tight() ? 32 : 40 })
      Column() {
        Text(dashboardTraffic(Math.max(0, this.usedBytes)))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(14)
          .minFontSize(this.tight() ? 10 : 0)
          .maxFontSize(14)
          .lineHeight(18)
          .height(18)
          .fontWeight(600)
          .fontFeature('"tnum" on')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.quota())
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(11.5)
          .lineHeight(15)
          .height(15)
          .fontFeature('"tnum" on')
          .fontColor(this.expiring() ? $r('app.color.warning') : $r('sys.color.font_tertiary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
    }
    .width('100%')
    .height(40)
  }

  // 没有订阅用量时（本地和自定义配置）改列规模。
  @Builder
  Scale() {
    Text(this.expireAt > 0 ? $r('app.string.days_left', this.daysLeft()) : this.source())
      .fontFamily(this.appStyle.fontFamily)
      .fontSize(12)
      .lineHeight(16)
      .height(16)
      .fontColor(this.expiring() ? $r('app.color.warning') : $r('sys.color.font_secondary'))
      .maxLines(1)
      .margin({ bottom: 8 })
    Row({ space: this.tight() ? 4 : 8 }) {
      DashboardFigure({ figureText: dashboardCount(this.groupCount), label: $r('app.string.card_group') })
        .flexShrink(1)
        .constraintSize({ minWidth: 0 })
      DashboardFigure({ figureText: dashboardCount(this.proxyCount), label: $r('app.string.tab_proxies') })
        .flexShrink(1)
        .constraintSize({ minWidth: 0 })
      DashboardFigure({ figureText: dashboardCount(this.ruleCount), label: $r('app.string.dash_rules') })
        .flexShrink(1)
        .constraintSize({ minWidth: 0 })
    }
    .width('100%')
    .justifyContent(FlexAlign.SpaceBetween)
  }

  @Builder
  LoadingUsage() {
    Row({ space: this.tight() ? 5 : 10 }) {
      Row()
        .width(this.tight() ? 32 : 40)
        .height(this.tight() ? 32 : 40)
        .borderRadius(20)
        .backgroundColor(this.appStyle.palette.track)
      Column({ space: 5 }) {
        Row().width('56%').height(14).borderRadius(4).backgroundColor(this.appStyle.palette.track)
        Row().width('76%').height(11).borderRadius(4).backgroundColor(this.appStyle.palette.track)
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
    }
    .width('100%')
    .height(40)
    .opacity(0.55)
  }

  build() {
    Column() {
      DashboardCardHeader({
        title: $r('app.string.card_profile'),
        glyph: 'profiles',
        chevron: true,
        chevronVisible: this.interactive
      })
      if (!this.profileLoaded) {
        Row() {
          Row()
            .width('64%')
            .height(16)
            .borderRadius(4)
            .backgroundColor(this.appStyle.palette.track)
            .opacity(0.55)
        }
        .width('100%')
        .height(22)
        .alignItems(VerticalAlign.Center)
        .margin({ top: 14 })
      } else {
        Text(this.profileReady ? this.profileName : $r('app.string.action_add_subscription'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(17)
          .minFontSize(this.profileReady ? 0 : 12)
          .maxFontSize(17)
          .lineHeight(22)
          .height(22)
          .width('100%')
          .fontWeight(600)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ top: 14 })
      }
      // 始终保留下方用量区高度，避免冷启动读取配置期间卡片高度跳动。
      Column() {
        if (!this.profileLoaded) {
          this.LoadingUsage()
        } else if (this.profileReady) {
          if (this.totalBytes > 0) {
            this.Usage()
          } else {
            this.Scale()
          }
        } else {
          Row()
            .width('100%')
            .height(40)
            .visibility(Visibility.Hidden)
        }
      }
      .width('100%')
      .constraintSize({ minHeight: 40 })
      .alignItems(HorizontalAlign.Start)
      .margin({ top: 12 })
    }
    .alignItems(HorizontalAlign.Start)
    .attributeModifier(DASHBOARD_CARD)
    .onSizeChange((_before: SizeOptions, size: SizeOptions): void => { this.narrow = Number(size.width) < 180; })
    .backgroundColor(this.appStyle.palette.cardBackground)
    .accessibilityDescription($r(this.profileReady ? 'app.string.dash_profile_hint' : 'app.string.action_add_subscription'))
    .onClick((): void => {
      if (this.interactive && this.profileLoaded) {
        if (this.profileReady) { this.onDetails(); } else { this.onAdd(); }
      }
    })
  }
}
