import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { formatProviderSchedule, formatUpdatedAgo } from '../../components/Format';
import { ExpandChevron } from '../../components/InlineExpand';
import { ProviderSubscriptionUsage } from '../../components/ProviderSubscriptionUsage';
import { SymbolIcon } from '../../components/SymbolIcon';
import {
  RuntimeProviderItem, RuntimeProviderKind, RuntimeProviderPhase, RuntimeProviderVehicle, runtimeProviderKey,
  sameRuntimeProviderUsage
} from '../../client/RuntimeProviders';
import { SubscriptionUsage } from '../../shared/profiles/Store';
import { DETAIL_CARD_RADIUS } from './ProfileDetailParts';

const COLLAPSED_PROVIDER_LIMIT = 5;

function providerErrorLabel(code: string): ResourceStr {
  switch (code) {
    case 'provider_unavailable': return $r('app.string.provider_err_unavailable');
    case 'provider_stale_config': return $r('app.string.provider_err_stale_config');
    case 'provider_not_found': return $r('app.string.provider_err_not_found');
    case 'provider_not_updatable': return $r('app.string.provider_err_not_updatable');
    case 'provider_not_replaceable': return $r('app.string.provider_err_not_replaceable');
    case 'provider_busy': return $r('app.string.provider_err_busy');
    case 'provider_invalid_content': return $r('app.string.provider_err_invalid_content');
    case 'provider_timeout': return $r('app.string.provider_err_timeout');
    case 'provider_io': return $r('app.string.provider_err_io');
    default: return $r('app.string.provider_err_update_failed');
  }
}

/** 单条外部资源的可观察行模型：仅变动项局部刷新，避免整张列表重建。 */
@ObservedV2
export class DetailProviderRow {
  readonly key: string;
  readonly kind: RuntimeProviderKind;
  readonly name: string;
  @Trace vehicleType: RuntimeProviderVehicle;
  @Trace count: number;
  @Trace updatedAt: number;
  @Trace intervalSeconds: number;
  @Trace subscriptionInfo?: SubscriptionUsage;
  @Trace updatable: boolean;
  @Trace phase: RuntimeProviderPhase;
  @Trace error: string;
  @Trace localBusy: boolean = false;

  constructor(item: RuntimeProviderItem) {
    this.key = runtimeProviderKey(item.kind, item.name);
    this.kind = item.kind;
    this.name = item.name;
    this.vehicleType = item.vehicleType;
    this.count = item.count;
    this.updatedAt = item.updatedAt;
    this.intervalSeconds = item.intervalSeconds;
    this.subscriptionInfo = item.subscriptionInfo;
    this.updatable = item.updatable;
    this.phase = item.phase;
    this.error = item.error;
  }

  /** 返回时间戳是否变化，供外层按需刷新相对时间基准。 */
  updateFrom(item: RuntimeProviderItem): boolean {
    const timestampChanged = this.updatedAt !== item.updatedAt;
    this.vehicleType = item.vehicleType;
    this.count = item.count;
    this.updatedAt = item.updatedAt;
    this.intervalSeconds = item.intervalSeconds;
    if (!sameRuntimeProviderUsage(this.subscriptionInfo, item.subscriptionInfo)) {
      this.subscriptionInfo = item.subscriptionInfo;
    }
    this.updatable = item.updatable;
    this.phase = item.phase;
    this.error = item.error;
    return timestampChanged;
  }
}

@ComponentV2
struct ProfileProviderItemRow {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require row: DetailProviderRow;
  @Param mixedKinds: boolean = false;
  @Param connected: boolean = false;
  @Param now: number = 0;
  @Event onRefresh: () => void = (): void => {};

  private vehicleLabel(): Resource {
    if (this.row.vehicleType === 'http') { return $r('app.string.provider_vehicle_http'); }
    if (this.row.vehicleType === 'file') { return $r('app.string.provider_vehicle_file'); }
    return $r('app.string.provider_vehicle_inline');
  }

  private scheduleText(): ResourceStr {
    return formatProviderSchedule(this.row.intervalSeconds, this.row.vehicleType);
  }

  private busy(): boolean {
    return this.row.localBusy || this.row.phase === 'updating';
  }

  build() {
    Row({ space: 10 }) {
      Column({ space: 3 }) {
        Row({ space: 8 }) {
          Text(this.row.name)
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(15)
            .lineHeight(20)
            .fontColor($r('sys.color.font_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          // 全部直接绑定原生资源，不在渲染路径同步调用 resourceManager。
          Row({ space: 4 }) {
            if (this.mixedKinds) {
              Text(this.row.kind === 'proxy' ?
                $r('app.string.profile_detail_kind_proxy') : $r('app.string.profile_detail_kind_rule'))
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(12)
                .fontColor($r('sys.color.font_secondary'))
                .maxLines(1)
              Text('·')
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(12)
                .fontColor($r('sys.color.font_tertiary'))
            }
            Text(this.vehicleLabel())
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(12)
              .fontColor($r('sys.color.font_secondary'))
              .maxLines(1)
          }
          .padding({ left: 8, right: 8, top: 2, bottom: 2 })
          .backgroundColor(this.appStyle.palette.surfaceBlock)
          .borderRadius(8)
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        Row({ space: 5 }) {
          Text(this.row.kind === 'proxy' ?
            $r('app.string.provider_proxy_count', this.row.count) :
            $r('app.string.provider_rule_count', this.row.count))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(13)
            .lineHeight(18)
            .fontFeature('"tnum" on')
            .fontColor($r('sys.color.font_secondary'))
            .maxLines(1)
          Text('·')
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(13)
            .lineHeight(18)
            .fontColor($r('sys.color.font_tertiary'))
          Text(this.row.updatedAt > 0 ?
            formatUpdatedAgo(this.row.updatedAt, this.now) :
            $r('app.string.provider_never_updated'))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(13)
            .lineHeight(18)
            .fontFeature('"tnum" on')
            .fontColor($r('sys.color.font_secondary'))
            .maxLines(1)
          if (this.scheduleText() !== '') {
            Text('·')
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(13)
              .lineHeight(18)
              .fontColor($r('sys.color.font_tertiary'))
            Text(this.scheduleText())
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(13)
              .lineHeight(18)
              .fontFeature('"tnum" on')
              .fontColor($r('sys.color.font_secondary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          }
        }
        .width('100%')

        if (this.row.subscriptionInfo !== undefined) {
          ProviderSubscriptionUsage({ usage: this.row.subscriptionInfo, now: this.now })
            .margin({ top: 3 })
        }

        if (this.row.error !== '') {
          Text(providerErrorLabel(this.row.error))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(12.5)
            .lineHeight(17)
            .fontColor($r('app.color.status_error'))
            .width('100%')
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      if (this.row.updatable || this.busy()) {
        Stack({ alignContent: Alignment.Center }) {
          if (this.busy()) {
            LoadingProgress()
              .width(18)
              .height(18)
              .color(this.appStyle.palette.brand)
              .accessibilityText($r('app.string.provider_updating'))
          } else {
            Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.NORMAL }) {
              SymbolIcon({
                symbol: $r('sys.symbol.arrow_clockwise'),
                iconSize: 16,
                iconColor: this.connected ? $r('sys.color.font_secondary') : $r('sys.color.font_tertiary')
              })
            }
            .width(36)
            .height(36)
            .backgroundColor(Color.Transparent)
            .accessibilityText($r('app.string.action_update'))
            .onClick((): void => { this.onRefresh(); })
          }
        }
        .width(36)
        .height(36)
        .flexShrink(0)
      }
    }
    .width('100%')
    .constraintSize({ minHeight: 58 })
    .padding({ left: 16, right: 12, top: 10, bottom: 10 })
    .alignItems(VerticalAlign.Center)
  }
}

/** 配置详情底部的外部资源区块：按实际内容标明「规则集合 / 代理集合 / 外部资源」，与上方卡片统一字号尺度。 */
@ComponentV2
export struct ProfileProvidersCard {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param staticRuleProviders: number = 0;
  @Param staticProxyProviders: number = 0;
  @Param isRunningProfile: boolean = false;
  @Param connected: boolean = false;
  @Param rows: DetailProviderRow[] = [];
  @Param ruleCount: number = 0;
  @Param proxyCount: number = 0;
  @Param hasUpdatable: boolean = false;
  @Param batchUpdating: boolean = false;
  @Param now: number = 0;
  @Param reduceMotion: boolean = false;
  @Event onRefreshOne: (row: DetailProviderRow) => void = (_row: DetailProviderRow): void => {};
  @Event onRefreshAll: () => void = (): void => {};
  @Local private expanded: boolean = false;

  private shownRuleCount(): number {
    return this.isRunningProfile && this.rows.length > 0 ? this.ruleCount : this.staticRuleProviders;
  }

  private shownProxyCount(): number {
    return this.isRunningProfile && this.rows.length > 0 ? this.proxyCount : this.staticProxyProviders;
  }

  private sectionBaseTitle(): Resource {
    const rules = this.shownRuleCount();
    const proxies = this.shownProxyCount();
    if (rules > 0 && proxies === 0) { return $r('app.string.provider_rule_title'); }
    if (proxies > 0 && rules === 0) { return $r('app.string.provider_proxy_title'); }
    return $r('app.string.profile_detail_rules_section');
  }

  private totalCount(): number {
    return this.shownRuleCount() + this.shownProxyCount();
  }

  private visibleRows(): DetailProviderRow[] {
    if (this.expanded || this.rows.length <= COLLAPSED_PROVIDER_LIMIT) {
      return this.rows;
    }
    return this.rows.slice(0, COLLAPSED_PROVIDER_LIMIT);
  }

  @Builder
  Separator() {
    Row()
      .height(0.5)
      .width('100%')
      .backgroundColor(this.appStyle.palette.divider)
      .margin({ left: 16, right: 16 })
  }

  build() {
    Column({ space: 8 }) {
      Row({ space: 12 }) {
        Row({ space: 6 }) {
          Text(this.sectionBaseTitle())
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(13)
            .lineHeight(18)
            .fontWeight(600)
            .fontColor($r('sys.color.font_secondary'))
            .maxLines(1)
          if (this.totalCount() > 0) {
            Text('·')
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(13)
              .lineHeight(18)
              .fontColor($r('sys.color.font_tertiary'))
            Text($r('app.string.dns_override_count', this.totalCount()))
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(13)
              .lineHeight(18)
              .fontWeight(600)
              .fontFeature('"tnum" on')
              .fontColor($r('sys.color.font_secondary'))
              .maxLines(1)
          }
        }
        .layoutWeight(1)
        .alignItems(VerticalAlign.Center)

        if (this.isRunningProfile && this.hasUpdatable) {
          Stack({ alignContent: Alignment.Center }) {
            if (this.batchUpdating) {
              LoadingProgress()
                .width(17)
                .height(17)
                .color(this.connected ? this.appStyle.palette.brand : $r('sys.color.font_secondary'))
                .accessibilityText($r('app.string.provider_updating'))
            } else {
              Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.NORMAL }) {
                SymbolIcon({
                  symbol: $r('sys.symbol.arrow_clockwise'),
                  iconSize: 17,
                  iconColor: this.connected ? $r('sys.color.font_secondary') : $r('sys.color.font_tertiary')
                })
              }
              .width(32)
              .height(32)
              .backgroundColor(Color.Transparent)
              .accessibilityText($r('app.string.action_update_all'))
              .onClick((): void => { this.onRefreshAll(); })
            }
          }
          .width(32)
          .height(32)
          .flexShrink(0)
        }
      }
      .width('100%')
      .padding({ left: 4, right: 4, top: 4 })
      .alignItems(VerticalAlign.Center)

      Column() {
        if (this.isRunningProfile && this.rows.length > 0) {
          if (!this.connected && this.hasUpdatable) {
            Text($r('app.string.profile_detail_providers_connect_hint'))
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(13)
              .lineHeight(18)
              .fontColor($r('sys.color.font_secondary'))
              .width('100%')
              .padding({ left: 16, right: 16, top: 12, bottom: 12 })
            this.Separator()
          }

          ForEach(this.visibleRows(), (row: DetailProviderRow, index: number) => {
            if (index > 0) {
              this.Separator()
            }
            ProfileProviderItemRow({
              row: row,
              mixedKinds: this.ruleCount > 0 && this.proxyCount > 0,
              connected: this.connected,
              now: this.now,
              onRefresh: (): void => { this.onRefreshOne(row); }
            })
          }, (row: DetailProviderRow): string => row.key)

          if (this.rows.length > COLLAPSED_PROVIDER_LIMIT) {
            this.Separator()
            Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
              Row({ space: 6 }) {
                Text(this.expanded ?
                  $r('app.string.profile_detail_providers_collapse') :
                  $r('app.string.profile_detail_providers_expand', this.rows.length))
                  .fontFamily(this.appStyle.fontFamily)
                  .fontSize(13)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.appStyle.palette.brand)
                ExpandChevron({
                  expanded: this.expanded,
                  reduceMotion: this.reduceMotion,
                  iconSize: 12,
                  iconColor: this.appStyle.palette.brand
                })
              }
              .width('100%')
              .height(44)
              .justifyContent(FlexAlign.Center)
              .alignItems(VerticalAlign.Center)
            }
            .width('100%')
            .padding(0)
            .borderRadius(0)
            .backgroundColor(Color.Transparent)
            .onClick((): void => { this.expanded = !this.expanded; })
          }
        } else {
          Text($r('app.string.profile_detail_providers_inactive_hint'))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(13)
            .lineHeight(18)
            .fontColor($r('sys.color.font_secondary'))
            .width('100%')
            .padding({ left: 16, right: 16, top: 14, bottom: 14 })
        }
      }
      .width('100%')
      .borderRadius(DETAIL_CARD_RADIUS)
      .backgroundColor(this.appStyle.palette.cardBackground)
      .clip(true)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}
