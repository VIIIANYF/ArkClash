import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { DiagnosticConnection, DiagnosticDnsRecord } from '../../client/Diagnostics';
import { formatSpeed } from '../../components/Format';
import { uiResourceText } from '../../components/ResourceText';
import { PAGE_GUTTER } from '../../components/Theme';
import {
  connectionExitKind, connectionIsFailed, connectionRuleLine, ConnectionRecordView, diagnosticEndpoint, recordHostOrIp
} from './RecordLogic';
import { recordClock, recordColumnTitle, recordDurationText, recordInitiatorText } from './RecordLabels';
import { SymbolIcon } from '../../components/SymbolIcon';

interface RecordDetailField {
  key: string;
  title: ResourceStr;
  text: ResourceStr;
  copyText: string;
  danger?: boolean;
  mono?: boolean;
}

interface DetailActionItem {
  key: string;
  label: ResourceStr;
  icon: Resource;
  danger?: boolean;
}

function appendRecordDetail(fields: RecordDetailField[], key: string, text: string): void {
  if (text !== '') {
    fields.push({ key: key, title: recordColumnTitle(key), text: text, copyText: text });
  }
}

function localSource(address: string): boolean {
  return address === '' || address.startsWith('127.') || address.startsWith('198.18.') || address === '::1';
}

function connectionRouteFields(record: DiagnosticConnection): RecordDetailField[] {
  const fields: RecordDetailField[] = [];
  appendRecordDetail(fields, 'rule', connectionRuleLine(record));
  const kind = connectionExitKind(record);
  if (kind === 'proxy') {
    const chain = record.chains.slice().reverse().join(' → ');
    fields.push({ key: 'exit', title: recordColumnTitle('exit'), text: chain, copyText: chain });
  } else {
    const label: ResourceStr = kind === 'direct' ? $r('app.string.records_exit_direct') : $r('app.string.records_exit_reject');
    fields.push({ key: 'exit', title: recordColumnTitle('exit'), text: label, copyText: '' });
  }
  return fields;
}

function connectionTargetFields(record: DiagnosticConnection): RecordDetailField[] {
  const metadata = record.metadata;
  const fields: RecordDetailField[] = [];
  const destination = diagnosticEndpoint(metadata.destinationIP, metadata.destinationPort);
  fields.push({
    key: 'destination', title: $r('app.string.records_detail_address'), text: destination === '' ? '—' : destination,
    copyText: destination, mono: true
  });
  const geo = [metadata.destinationGeoIP.join(' '), metadata.destinationIPASN]
    .filter((part: string): boolean => part.trim() !== '')
    .join(' · ');
  fields.push({ key: 'geo', title: $r('app.string.records_detail_location'), text: geo === '' ? '—' : geo, copyText: geo });
  const source = localSource(metadata.sourceIP) ? '' : diagnosticEndpoint(metadata.sourceIP, metadata.sourcePort);
  fields.push({
    key: 'source', title: $r('app.string.diagnostics_source'),
    text: source === '' ? $r('app.string.records_source_local') : source, copyText: source, mono: source !== ''
  });
  return fields;
}

function dnsResultFields(record: DiagnosticDnsRecord): RecordDetailField[] {
  const fields: RecordDetailField[] = [];
  const shown = record.answers.length > 0 ? record.answers.join('\n') : '—';
  fields.push({
    key: 'answers', title: $r('app.string.records_detail_answer'), text: shown, copyText: record.answers.join('\n'),
    mono: record.answers.length > 0
  });
  if (record.error !== '') {
    fields.push({ key: 'error', title: recordColumnTitle('error'), text: record.error, copyText: record.error, danger: true });
  }
  appendRecordDetail(fields, 'type', record.type);
  if (record.rcode !== '') {
    fields.push({
      key: 'rcode', title: recordColumnTitle('rcode'), text: record.rcode, copyText: record.rcode,
      danger: record.rcode !== 'NOERROR'
    });
  }
  return fields;
}

function dnsQueryFields(record: DiagnosticDnsRecord): RecordDetailField[] {
  const fields: RecordDetailField[] = [];
  fields.push({
    key: 'upstream', title: recordColumnTitle('upstream'), text: record.upstream === '' ? '—' : record.upstream,
    copyText: record.upstream
  });
  fields.push({
    key: 'elapsed', title: recordColumnTitle('elapsed'), text: `${record.delay} ms`, copyText: `${record.delay} ms`,
    danger: record.error !== ''
  });
  fields.push({
    key: 'initiator', title: $r('app.string.records_detail_initiator'), text: recordInitiatorText(record.initiator),
    copyText: record.initiator
  });
  return fields;
}

// 抽屉标题区：20/26 的主标题加 13/18 的副标题。
@ComponentV2
struct DetailHeader {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param titleText: ResourceStr = '';
  @Param subtitle: ResourceStr = '';

  build() {
    Column() {
      Text(this.titleText)
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(20)
        .lineHeight(26)
        .fontWeight(600)
        .fontColor($r('sys.color.font_primary'))
        .wordBreak(WordBreak.BREAK_ALL)
        .width('100%')
      if (this.subtitle !== '') {
        Text(this.subtitle)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(13)
          .lineHeight(18)
          .fontColor($r('sys.color.font_secondary'))
          .fontFeature('"tnum" on')
          .width('100%')
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding({ top: 10, bottom: 12 })
  }
}

@ComponentV2
struct DetailLabel {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param text: ResourceStr = '';
  @Param first: boolean = false;

  build() {
    Text(this.text)
      .fontFamily(this.appStyle.fontFamily)
      .fontSize(13)
      .lineHeight(18)
      .fontWeight(600)
      .fontColor($r('sys.color.font_secondary'))
      .width('100%')
      .padding({ left: 4, right: 4, top: this.first ? 4 : 16, bottom: 8 })
  }
}

// 键值卡：左 76 宽的灰色名，右侧 15/20 的值，行间一条细线。
@ComponentV2
struct DetailKvSection {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param fields: RecordDetailField[] = [];
  @Event onCopy: (text: string) => void = () => {};

  build() {
    Column() {
      Repeat<RecordDetailField>(this.fields).each((ri: RepeatItem<RecordDetailField>): void => {
        Column() {
          if (ri.index > 0) {
            Divider().color(this.appStyle.palette.divider).strokeWidth(0.5)
          }
          Row({ space: 12 }) {
            Text(ri.item.title)
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(13)
              .lineHeight(20)
              .fontColor($r('sys.color.font_secondary'))
              .width(76)
            Text(ri.item.text)
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(15)
              .lineHeight(20)
              .fontWeight(FontWeight.Medium)
              .fontColor(ri.item.danger === true ? $r('app.color.status_error') : $r('sys.color.font_primary'))
              .fontFeature('"tnum" on')
              .wordBreak(WordBreak.BREAK_ALL)
              .layoutWeight(1)
          }
          .width('100%')
          .alignItems(VerticalAlign.Top)
          .padding({ left: 16, right: 16, top: 12, bottom: 12 })
          .onClick((): void => {
            if (ri.item.copyText !== '') {
              this.onCopy(ri.item.copyText);
            }
          })
        }
        .width('100%')
      }).key((field: RecordDetailField): string => field.key)
    }
    .width('100%')
    .backgroundColor(this.appStyle.palette.cardBackground)
    .borderRadius(16)
    .clip(true)
  }
}

// 两个速率格：下载 / 上传。
@ComponentV2
struct DetailRateTile {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param label: ResourceStr = '';
  @Param rateText: string = '';

  build() {
    Column() {
      Text(this.label)
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(12.5)
        .fontColor($r('sys.color.font_secondary'))
      Text(this.rateText)
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(20)
        .lineHeight(26)
        .fontWeight(600)
        .fontColor($r('sys.color.font_primary'))
        .fontFeature('"tnum" on')
        .maxLines(1)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding({ left: 14, right: 14, top: 12, bottom: 12 })
    .backgroundColor(this.appStyle.palette.cardBackground)
    .borderRadius(12)
  }
}

@ComponentV2
struct DetailRates {
  @Param download: string = '';
  @Param upload: string = '';

  build() {
    Row({ space: 8 }) {
      DetailRateTile({ label: $r('app.string.diagnostics_download'), rateText: this.download })
        .layoutWeight(1)
      DetailRateTile({ label: $r('app.string.diagnostics_upload'), rateText: this.upload })
        .layoutWeight(1)
    }
    .width('100%')
    .padding({ bottom: 4 })
  }
}

// 动作卡：每行 56 高，24 的图标，分隔线从文字左缘起。
@ComponentV2
struct DetailActionCard {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param items: DetailActionItem[] = [];
  @Event onTrigger: (key: string) => void = () => {};

  build() {
    Column() {
      ForEach(this.items, (item: DetailActionItem, index: number) => {
        if (index > 0) {
          Divider().color(this.appStyle.palette.divider).strokeWidth(0.5).margin({ left: 54 })
        }
        Row({ space: 14 }) {
          SymbolIcon({ symbol: item.icon, iconSize: 24, iconColor: item.danger === true ? $r('app.color.status_error') : $r('sys.color.icon_secondary') })
          Text(item.label)
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(16)
            .fontColor(item.danger === true ? $r('app.color.status_error') : $r('sys.color.font_primary'))
            .layoutWeight(1)
        }
        .width('100%')
        .height(56)
        .padding({ left: 16, right: 16 })
        .accessibilityText(uiResourceText(this.getUIContext(), item.label))
        .onClick((): void => { this.onTrigger(item.key); })
      }, (item: DetailActionItem): string => item.key)
    }
    .width('100%')
    .backgroundColor(this.appStyle.palette.cardBackground)
    .borderRadius(16)
    .clip(true)
  }
}

@ComponentV2
export struct ConnectionRecordDetails {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param record: ConnectionRecordView | undefined = undefined;
  @Param live: boolean = true;
  @Param canClose: boolean = false;
  @Event onCopy: (text: string) => void = () => {};
  @Event onAddRule: (target: string) => void = () => {};
  @Event onRuleTest: (target: string) => void = () => {};
  @Event onCloseConnection: () => void = () => {};

  @Computed
  get routeFields(): RecordDetailField[] {
    return this.record === undefined ? [] : connectionRouteFields(this.record.connection);
  }

  @Computed
  get targetFields(): RecordDetailField[] {
    return this.record === undefined ? [] : connectionTargetFields(this.record.connection);
  }

  private targetHost(): string {
    return this.record === undefined ? '' : recordHostOrIp(this.record.connection);
  }

  // 副标题：实时连接写「TCP · 3 分 12 秒」，历史请求写发起时刻。
  private headerSubtitle(): string {
    if (this.record === undefined) { return ''; }
    const proto = this.record.connection.metadata.network.toUpperCase();
    if (this.live) {
      const dur = uiResourceText(this.getUIContext(), recordDurationText(this.record.duration));
      return proto !== '' ? `${proto} · ${dur}` : dur;
    }
    return recordClock(this.record.connection.start);
  }

  private quickActions(): DetailActionItem[] {
    return [
      { key: 'rule', label: $r('app.string.records_action_add_rule'), icon: $r('sys.symbol.list_bullet') },
      { key: 'test', label: $r('app.string.records_action_test_address'), icon: $r('sys.symbol.scope') }
    ];
  }

  private closeActions(): DetailActionItem[] {
    return [
      { key: 'close', label: $r('app.string.diagnostics_close_one'), icon: $r('sys.symbol.xmark'), danger: true }
    ];
  }

  build() {
    Scroll() {
      Column() {
        if (this.record !== undefined) {
          DetailHeader({
            titleText: this.targetHost() || $r('app.string.diagnostics_unknown'),
            subtitle: this.headerSubtitle()
          })

          if (this.live) {
            DetailRates({
              download: formatSpeed(this.record.downloadSpeed),
              upload: formatSpeed(this.record.uploadSpeed)
            })
          }

          if (!this.live && connectionIsFailed(this.record.connection)) {
            DetailLabel({ text: $r('app.string.records_detail_failure'), first: true })
            DetailKvSection({
              fields: [{
                key: 'failure',
                title: $r('app.string.records_detail_reason'),
                text: (this.record.connection.error ?? '') !== '' ? (this.record.connection.error ?? '') :
                  $r('app.string.records_rejected_by_rule'),
                copyText: this.record.connection.error ?? '',
                danger: true
              }],
              onCopy: (text: string): void => { this.onCopy(text); }
            })
          }

          DetailLabel({ text: $r('app.string.records_detail_route'), first: this.live ? false : !connectionIsFailed(this.record.connection) })
          DetailKvSection({
            fields: this.routeFields,
            onCopy: (text: string): void => { this.onCopy(text); }
          })

          DetailLabel({ text: $r('app.string.diagnostics_target') })
          DetailKvSection({
            fields: this.targetFields,
            onCopy: (text: string): void => { this.onCopy(text); }
          })

          if (this.targetHost() !== '') {
            DetailActionCard({
              items: this.quickActions(),
              onTrigger: (key: string): void => {
                const target = this.targetHost();
                if (key === 'rule') { this.onAddRule(target); }
                else if (key === 'test') { this.onRuleTest(target); }
              }
            })
              .margin({ top: 12 })
          }

          if (this.live && this.canClose) {
            DetailActionCard({
              items: this.closeActions(),
              onTrigger: (_key: string): void => { this.onCloseConnection(); }
            })
              .margin({ top: 12 })
          }
        }
      }
      .width('100%')
      .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, bottom: 34 })
    }
    .width('100%')
    .constraintSize({ maxHeight: 700 })
    .align(Alignment.TopStart)
    .scrollBar(BarState.Off)
  }
}

@ComponentV2
export struct DnsRecordDetails {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param record: DiagnosticDnsRecord | undefined = undefined;
  @Event onCopy: (text: string) => void = () => {};
  @Event onAddRule: (target: string) => void = () => {};
  @Event onRuleTest: (target: string) => void = () => {};

  @Computed
  get resultFields(): RecordDetailField[] {
    return this.record === undefined ? [] : dnsResultFields(this.record);
  }

  @Computed
  get queryFields(): RecordDetailField[] {
    return this.record === undefined ? [] : dnsQueryFields(this.record);
  }

  private quickActions(): DetailActionItem[] {
    return [
      { key: 'rule', label: $r('app.string.records_action_add_rule'), icon: $r('sys.symbol.list_bullet') },
      { key: 'test', label: $r('app.string.records_action_test_address'), icon: $r('sys.symbol.scope') }
    ];
  }

  build() {
    Scroll() {
      Column() {
        if (this.record !== undefined) {
          DetailHeader({ titleText: this.record.domain, subtitle: recordClock(this.record.time) })

          DetailLabel({ text: $r('app.string.diagnostics_result'), first: true })
          DetailKvSection({
            fields: this.resultFields,
            onCopy: (text: string): void => { this.onCopy(text); }
          })

          DetailLabel({ text: $r('app.string.records_detail_query') })
          DetailKvSection({
            fields: this.queryFields,
            onCopy: (text: string): void => { this.onCopy(text); }
          })

          if (this.record.domain !== '') {
            DetailActionCard({
              items: this.quickActions(),
              onTrigger: (key: string): void => {
                if (this.record === undefined) { return; }
                if (key === 'rule') { this.onAddRule(this.record.domain); }
                else if (key === 'test') { this.onRuleTest(this.record.domain); }
              }
            })
              .margin({ top: 12 })
          }
        }
      }
      .width('100%')
      .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, bottom: 34 })
    }
    .width('100%')
    .constraintSize({ maxHeight: 700 })
    .align(Alignment.TopStart)
    .scrollBar(BarState.Off)
  }
}
