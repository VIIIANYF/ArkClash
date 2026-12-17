import { common } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { Connection, connection } from '../../client/Connection';
import { RuleTestResult, runRuleTest } from '../../client/RuleTest';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { DestinationTitle } from '../../components/DestinationTitle';
import { ScrollDestination } from '../../components/ScrollDestination';
import { PAGE_GUTTER } from '../../components/Theme';
import { SettingsSection } from './SettingsSection';
import { SymbolIcon } from '../../components/SymbolIcon';

interface RuleTestHistoryEntry {
  target: string;
  outbound: string;
  summary: string;
  blocked: boolean;
  direct: boolean;
}

const MAX_RECENT_TESTS = 12;
let cachedRecentTests: RuleTestHistoryEntry[] = [];

function ruleTestRuleSummary(result: RuleTestResult): string {
  if (result.ruleType === '') {
    return result.mode === 'global' ? 'GLOBAL' : (result.mode === 'direct' ? 'DIRECT' : 'MATCH');
  }
  return result.rulePayload !== '' ? `${result.ruleType} · ${result.rulePayload}` : result.ruleType;
}

function ruleTestOutboundSummary(result: RuleTestResult): string {
  if (result.blocked) {
    return 'REJECT';
  }
  if (result.direct) {
    return 'DIRECT';
  }
  if (result.chain.length > 0) {
    return result.chain[result.chain.length - 1];
  }
  return result.adapter || 'DIRECT';
}

function ruleTestChainText(result: RuleTestResult): string {
  if (result.chain.length > 0) {
    return result.chain.join(' → ');
  }
  return result.adapter || (result.blocked ? 'REJECT' : 'DIRECT');
}

function ruleTestVerdictTitle(res: RuleTestResult): ResourceStr {
  if (res.blocked) {
    return $r('app.string.rule_test_verdict_blocked');
  }
  if (res.direct) {
    return $r('app.string.rule_test_verdict_direct');
  }
  return $r('app.string.rule_test_verdict_proxy');
}

// 规则匹配单步时间线：用文字区左边框画竖线，避免在未定高的 Scroll/Row 内使用纵向 layoutWeight(1) 撑爆高度。
@ComponentV2
struct RuleTestStepItem {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param label: ResourceStr = '';
  @Param contentText: ResourceStr = '';
  @Param subText: ResourceStr = '';
  @Param danger: boolean = false;
  @Param isFirst: boolean = false;
  @Param isLast: boolean = false;

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      Row() {
        Column({ space: 2 }) {
          Text(this.label)
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
          Text(this.contentText)
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.danger ? $r('app.color.status_error') : $r('sys.color.font_primary'))
            .wordBreak(WordBreak.BREAK_WORD)
          if (this.subText !== '') {
            Text(this.subText)
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(12)
              .fontColor($r('sys.color.font_tertiary'))
              .wordBreak(WordBreak.BREAK_WORD)
          }
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        .padding({ left: 18.75, bottom: this.isLast ? 0 : 14 })
        .border({ width: { left: 1.5 }, color: this.isLast ? Color.Transparent : this.appStyle.palette.divider })
      }
      .width('100%')
      .padding({ left: 5.25 })

      if (this.isLast) {
        if (!this.isFirst) {
          Row()
            .width(1.5)
            .height(3)
            .margin({ left: 5.25 })
            .backgroundColor(this.appStyle.palette.divider)
        }
      } else if (this.isFirst) {
        Row()
          .width(12)
          .height(17)
          .backgroundColor(this.appStyle.palette.cardBackground)
      } else {
        Row()
          .width(12)
          .height(14)
          .margin({ top: 3 })
          .backgroundColor(this.appStyle.palette.cardBackground)
      }

      Row()
        .width(8)
        .height(8)
        .borderRadius(4)
        .backgroundColor(this.danger ? $r('app.color.status_error') : this.appStyle.palette.brand)
        .margin({ left: 2, top: 6 })
    }
    .width('100%')
  }
}

@ComponentV2
struct RuleTestResultCard {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require result: RuleTestResult;
  @Event onAddRule: (target: string) => void = (): void => {};
  @Event onCopy: () => void = (): void => {};

  private dnsValue(): ResourceStr {
    if (this.result.blocked) {
      return $r('app.string.rule_test_dns_skipped');
    }
    return this.result.resolvedIp !== '' ? this.result.resolvedIp : $r('app.string.rule_test_dns_none');
  }

  private dnsSub(): ResourceStr {
    if (this.result.blocked) {
      return $r('app.string.rule_test_dns_skipped_hint');
    }
    if (this.result.dnsError !== '') {
      return this.result.dnsError;
    }
    return this.result.dnsMode;
  }

  private exitValue(): ResourceStr {
    if (this.result.blocked) {
      return $r('app.string.records_exit_reject');
    }
    if (this.result.direct) {
      return $r('app.string.records_exit_direct');
    }
    return ruleTestChainText(this.result);
  }

  build() {
    Column({ space: 16 }) {
      // 顶部结论行：状态图标 + 结论 + 耗时。
      Row({ space: 12 }) {
        Stack() {
          SymbolIcon({
            symbol: this.result.blocked ? $r('sys.symbol.exclamationmark_circle') : $r('sys.symbol.checkmark_circle'),
            iconSize: 24,
            iconColor: this.result.blocked ? $r('app.color.status_error') : $r('app.color.status_connected')
          })
        }
        .width(38)
        .height(38)

        Column({ space: 2 }) {
          Text(ruleTestVerdictTitle(this.result))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(16)
            .fontWeight(600)
            .fontColor($r('sys.color.font_primary'))
          Text(this.result.host)
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(13)
            .fontColor($r('sys.color.font_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Text(this.result.blocked ? '—' : `${this.result.delay} ms`)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_secondary'))
          .fontFeature('"tnum" on')
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Divider().color(this.appStyle.palette.divider)

      // 匹配步骤时间线：DNS -> 命中规则 -> 最终出口。
      Column() {
        RuleTestStepItem({
          label: $r('app.string.rule_test_step_dns'),
          contentText: this.dnsValue(),
          subText: this.dnsSub(),
          danger: this.result.dnsError !== '',
          isFirst: true,
          isLast: false
        })
        RuleTestStepItem({
          label: $r('app.string.rule_test_step_rule'),
          contentText: ruleTestRuleSummary(this.result),
          subText: this.result.ruleIndex > 0 ?
            $r('app.string.rule_test_rule_position', this.result.ruleIndex, this.result.ruleTotal) : '',
          danger: false,
          isFirst: false,
          isLast: false
        })
        RuleTestStepItem({
          label: $r('app.string.rule_test_step_exit'),
          contentText: this.exitValue(),
          subText: '',
          danger: this.result.blocked,
          isFirst: false,
          isLast: true
        })
      }
      .width('100%')

      // 快捷操作：添加规则 / 复制结果。
      Row({ space: 10 }) {
        Button($r('app.string.records_action_add_rule'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary'))
          .backgroundColor(this.appStyle.palette.surfaceBlock)
          .constraintSize({ minHeight: 42 })
          .layoutWeight(1)
          .onClick((): void => { this.onAddRule(this.result.host || this.result.target); })
        Button($r('app.string.rule_test_copy_result'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary'))
          .backgroundColor(this.appStyle.palette.surfaceBlock)
          .constraintSize({ minHeight: 42 })
          .layoutWeight(1)
          .onClick((): void => { this.onCopy(); })
      }
      .width('100%')
    }
    .width('100%')
    .padding(16)
    .backgroundColor(this.appStyle.palette.cardBackground)
    .borderRadius(16)
  }
}

// 规则测试页：对任意域名、URL 或 IP 执行内核干跑规则匹配与可选 DNS 解析，不建立实际连接。
@ComponentV2
export struct RuleTestPage {
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private conn: Connection = connection;
  @Param foreground: boolean = true;
  @Param initialTarget: string = '';
  @Event onAddRule: (target: string) => void = () => {};
  @Local private targetInput: string = '';
  @Local private running: boolean = false;
  @Local private errorText: ResourceStr = '';
  @Local private result: RuleTestResult | undefined = undefined;
  @Local private recent: RuleTestHistoryEntry[] = cachedRecentTests.slice();
  private shown: boolean = false;
  private initialTriggered: boolean = false;
  private requestSeq: number = 0;

  @Builder
  private PageTitle() {
    DestinationTitle({ titleText: $r('app.string.tools_rule_test') })
  }

  private toast(message: ResourceStr): void {
    if (this.shown && this.foreground) {
      this.getUIContext().getPromptAction().showToast({ message: message });
    }
  }

  private triggerInitialIfNeeded(): void {
    if (this.initialTriggered || this.initialTarget.trim() === '') {
      return;
    }
    this.initialTriggered = true;
    this.targetInput = this.initialTarget.trim();
    if (this.conn.coreReady) {
      this.executeTest(this.targetInput);
    }
  }

  private async executeTest(rawTarget?: string): Promise<void> {
    const query = (rawTarget ?? this.targetInput).trim();
    if (query === '') {
      return;
    }
    this.targetInput = query;
    if (!this.conn.coreReady) {
      this.errorText = $r('app.string.rule_test_core_offline');
      return;
    }
    const seq = ++this.requestSeq;
    this.running = true;
    this.errorText = '';
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const res = await runRuleTest(context.filesDir, query, true);
      if (seq !== this.requestSeq) {
        return;
      }
      this.result = res;
      this.recordRecent(res);
    } catch (_error) {
      if (seq !== this.requestSeq) {
        return;
      }
      this.result = undefined;
      this.errorText = $r('app.string.rule_test_failed');
    } finally {
      if (seq === this.requestSeq) {
        this.running = false;
      }
    }
  }

  private recordRecent(res: RuleTestResult): void {
    const entry: RuleTestHistoryEntry = {
      target: res.target || res.host,
      outbound: ruleTestOutboundSummary(res),
      summary: ruleTestRuleSummary(res),
      blocked: res.blocked,
      direct: res.direct
    };
    const next = [entry, ...this.recent.filter((item: RuleTestHistoryEntry): boolean => item.target !== entry.target)]
      .slice(0, MAX_RECENT_TESTS);
    cachedRecentTests = next;
    this.recent = next;
  }

  private async copyResult(): Promise<void> {
    const res = this.result;
    if (res === undefined) {
      return;
    }
    const lines: string[] = [
      `Target: ${res.target || res.host}`,
      `Rule: ${ruleTestRuleSummary(res)}`,
      `Outbound: ${ruleTestChainText(res)}`,
      res.resolvedIp !== '' ? `DNS: ${res.resolvedIp}` : `DNS: ${res.blocked ? 'skipped (blocked)' : 'none'}`,
      `Delay: ${res.delay} ms`
    ];
    try {
      await pasteboard.getSystemPasteboard().setData(
        pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, lines.join('\n'))
      );
      this.toast($r('app.string.diagnostics_copied'));
    } catch (_error) {
      this.toast($r('app.string.diagnostics_copy_failed'));
    }
  }

  private outboundColor(blocked: boolean, direct: boolean): ResourceColor {
    if (blocked) {
      return $r('app.color.status_error');
    }
    if (direct) {
      return $r('sys.color.font_secondary');
    }
    return this.appStyle.palette.brand;
  }

  private outboundLabel(name: string, blocked: boolean, direct: boolean): ResourceStr {
    if (blocked) {
      return $r('app.string.records_exit_reject');
    }
    if (direct) {
      return $r('app.string.records_exit_direct');
    }
    return name;
  }

  build() {
    ScrollDestination({
      heading: (): void => this.PageTitle(),
      pageShown: (): void => {
        this.shown = true;
        this.triggerInitialIfNeeded();
      },
      pageHidden: (): void => {
        this.shown = false;
      }
    }) {
      Scroll() {
        Column({ space: 20 }) {
          // 顶部输入与测试按钮。
          Column({ space: 10 }) {
            Row({ space: 10 }) {
              TextInput({ text: this.targetInput, placeholder: $r('app.string.rule_test_placeholder') })
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(15)
                .fontColor($r('sys.color.font_primary'))
                .placeholderColor($r('sys.color.font_tertiary'))
                .caretColor(this.appStyle.palette.brand)
                .cancelButton({ style: CancelButtonStyle.INPUT })
                .backgroundColor(this.appStyle.palette.cardBackground)
                .borderRadius(14)
                .height(48)
                .padding({ left: 14, right: 14 })
                .layoutWeight(1)
                .enterKeyType(EnterKeyType.Go)
                .onChange((value: string): void => {
                  this.targetInput = value;
                  if (this.errorText !== '') { this.errorText = ''; }
                })
                .onSubmit((): void => {
                  if (!this.running) {
                    this.executeTest();
                  }
                })

              Button({ type: ButtonType.Normal }) {
                Row({ space: 6 }) {
                  if (this.running) {
                    LoadingProgress().width(16).height(16).color(this.appStyle.palette.onBrand)
                  }
                  Text($r('app.string.rule_test_run'))
                    .fontFamily(this.appStyle.fontFamily)
                    .fontSize(15)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(this.appStyle.palette.onBrand)
                }
              }
              .height(48)
              .constraintSize({ minWidth: 76 })
              .padding({ left: 18, right: 18 })
              .borderRadius(14)
              .backgroundColor(this.appStyle.palette.brand)
              .enabled(this.targetInput.trim() !== '')
              .onClick((): void => {
                if (!this.running) {
                  this.executeTest();
                }
              })
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)

            if (!this.conn.coreReady) {
              Text($r('app.string.rule_test_core_offline'))
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(13)
                .fontColor($r('sys.color.font_secondary'))
                .padding({ left: 4, right: 4 })
            } else if (this.errorText !== '') {
              Text(this.errorText)
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(13)
                .fontColor($r('app.color.status_error'))
                .padding({ left: 4, right: 4 })
            }
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          if (this.result !== undefined) {
            RuleTestResultCard({
              result: this.result,
              onAddRule: (target: string): void => { this.onAddRule(target); },
              onCopy: (): void => { this.copyResult(); }
            })
          }

          if (this.recent.length > 0) {
            SettingsSection({ heading: $r('app.string.rule_test_recent') }) {
              Repeat<RuleTestHistoryEntry>(this.recent).each((ri: RepeatItem<RuleTestHistoryEntry>): void => {
                Column() {
                  if (ri.index > 0) {
                    Divider().color(this.appStyle.palette.divider).margin({ left: 66, right: 16 })
                  }
                  Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
                    Row({ space: 12 }) {
                      Stack() {
                        SymbolIcon({ symbol: $r('sys.symbol.scope'), iconSize: 22, iconColor: this.appStyle.palette.brand })
                      }
                      .width(38)
                      .height(38)

                      Column({ space: 2 }) {
                        Text(ri.item.target)
                          .fontFamily(this.appStyle.fontFamily)
                          .fontSize(15)
                          .fontWeight(FontWeight.Medium)
                          .fontColor($r('sys.color.font_primary'))
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .width('100%')
                        Text(ri.item.summary)
                          .fontFamily(this.appStyle.fontFamily)
                          .fontSize(12)
                          .fontColor($r('sys.color.font_secondary'))
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .width('100%')
                      }
                      .layoutWeight(1)
                      .alignItems(HorizontalAlign.Start)

                      Text(this.outboundLabel(ri.item.outbound, ri.item.blocked, ri.item.direct))
                        .fontFamily(this.appStyle.fontFamily)
                        .fontSize(13)
                        .fontWeight(FontWeight.Medium)
                        .fontColor(this.outboundColor(ri.item.blocked, ri.item.direct))
                        .maxLines(1)
                        .constraintSize({ maxWidth: '34%' })
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                    }
                    .width('100%')
                    .constraintSize({ minHeight: 60 })
                    .padding({ left: 16, right: 16, top: 10, bottom: 10 })
                    .alignItems(VerticalAlign.Center)
                  }
                  .width('100%')
                  .padding(0)
                  .borderRadius(0)
                  .backgroundColor(Color.Transparent)
                  .onClick((): void => { this.executeTest(ri.item.target); })
                }
                .width('100%')
              }).key((item: RuleTestHistoryEntry): string => item.target)
            }
          }
        }
        .width('100%')
        .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 16, bottom: 28 })
      }
      .width('100%')
      .height('100%')
      .align(Alignment.Top)
      .clipContent(ContentClipMode.SAFE_AREA)
      .edgeEffect(EdgeEffect.Spring)
      .scrollBar(BarState.Off)
    }
  }
}
