import { common } from '@kit.AbilityKit';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { CapsuleSeg, CapsuleSegOption } from '../../components/CapsuleSeg';
import { DestinationTitle } from '../../components/DestinationTitle';
import { ScrollDestination } from '../../components/ScrollDestination';
import { PAGE_GUTTER } from '../../components/Theme';
import { ExpandFromRect, ExpandRect, componentRect } from '../../components/ExpandFromRect';
import { ContributorAvatar } from './ContributorAvatar';
import { contributorAvatars } from './ContributorAvatars';
import { ContributorPhoto, ContributorPhotoItem, FAN_OVERLAP } from './ContributorLayout';
import { ContributorReplay } from './ContributorReplay';
import {
  ContributorPerson, ContributorsBundle, buildContributorPeople, contributorTotals, loadContributors
} from './ContributorsData';
import { SettingsSection } from './SettingsSection';
import { SymbolIcon } from '../../components/SymbolIcon';

const CONTRIBUTE_URL = 'https://github.com/VOD-Studio/ArkClash';

const TAB_OPTIONS: CapsuleSegOption[] = [
  { key: 'code', label: $r('app.string.contributors_tab_code') },
  { key: 'issues', label: $r('app.string.contributors_tab_issues') }
];

const CARD_ID = 'contributor_entry_card';
const CARD_BIG_RADIUS = 28;

// 贡献者页：顶部是「合影」入口卡（点开从卡片原位展开成回顾），下面按提交代码 / 反馈问题分栏的名单。
@ComponentV2
export struct ContributorsPage {
  @Param foreground: boolean = true;
  @Param reduceMotion: boolean = false;
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private bundle: ContributorsBundle = {
    generatedAt: '',
    totalCommits: 0,
    totalIssues: 0,
    milestones: [],
    code: [],
    issues: []
  };
  @Local private people: ContributorPerson[] = [];
  @Local private photoWidth: number = 0;
  private coverSource: string = CARD_ID;
  @Local private selectedTab: number = 0;
  @Local private coverOpen: boolean = false;
  @Local private coverClosing: boolean = false;
  @Local private coverRect: ExpandRect = { x: 0, y: 0, width: 0, height: 0, radius: CARD_BIG_RADIUS };
  @Local private coverGhost: boolean = true;

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  aboutToDisappear(): void {
    contributorAvatars.releaseAll();
  }

  private async load(): Promise<void> {
    this.bundle = await loadContributors(this.context());
    this.people = buildContributorPeople(this.bundle);
    const logins: string[] = [];
    for (const person of this.people) {
      if (person.login !== '') {
        logins.push(person.login);
      }
    }
    contributorAvatars.prepare(this.context(), logins).catch((): void => {});
  }

  private activePeople(): ContributorPerson[] {
    const code = this.selectedTab === 0;
    const list = this.people.filter((p: ContributorPerson): boolean => code ? p.codeCount > 0 : p.issueCount > 0);
    return list.sort((a: ContributorPerson, b: ContributorPerson): number =>
      code ? b.codeCount - a.codeCount : b.issueCount - a.issueCount);
  }

  @Computed
  get photo(): ContributorPhoto {
    return new ContributorPhoto(this.people);
  }

  @Computed
  get photoScale(): number {
    return this.photoWidth > 0 && this.photoWidth < this.photo.width ? this.photoWidth / this.photo.width : 1;
  }

  private openFrom(id: string, radius: number, ghost: boolean): void {
    if (this.people.length === 0) {
      return;
    }
    const rect = componentRect(this.getUIContext(), id, radius);
    if (rect === undefined) {
      return;
    }
    this.coverSource = id;
    this.coverRect = rect;
    this.coverGhost = ghost;
    this.coverClosing = false;
    this.coverOpen = true;
  }

  private requestClose(): void {
    if (this.coverOpen && !this.coverClosing) {
      // 折叠或分屏后，原卡片可能已从右栏移到全屏。
      this.coverRect = componentRect(this.getUIContext(), this.coverSource, this.coverRect.radius) ?? this.coverRect;
      this.coverClosing = true;
    }
  }

  @Builder
  HeaderTitle() {
    DestinationTitle({ titleText: $r('app.string.contributors_title') })
  }

  @Builder
  EntryCardBody() {
    Column() {
      Row() {
        ForEach(this.photo.items, (item: ContributorPhotoItem, index: number) => {
          ContributorAvatar({
            name: item.person.name,
            login: item.person.login,
            tint: item.person.color,
            avatarSize: item.size * this.photoScale,
            ringWidth: 3 * this.photoScale,
            ringColor: this.appStyle.palette.cardBackground
          })
            .margin({ left: index === 0 ? 0 : -FAN_OVERLAP * this.photoScale })
            .zIndex(10 - Math.abs(item.order))
        }, (item: ContributorPhotoItem): string => item.person.key)
        if (this.photo.extraCount > 0) {
          Text($r('app.string.contributors_more_count', this.photo.extraCount))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(13 * this.photoScale)
            .fontWeight(600)
            .fontColor($r('sys.color.font_secondary'))
            .width(this.photo.outerSize * this.photoScale)
            .height(this.photo.outerSize * this.photoScale)
            .textAlign(TextAlign.Center)
            .borderRadius(this.photo.outerSize * this.photoScale / 2)
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .margin({ left: -FAN_OVERLAP * this.photoScale })
            .zIndex(10 + this.photo.items[0].order)
        }
      }
      .width('100%')
      .height(76)
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center)
      .onSizeChange((_previous: SizeOptions, next: SizeOptions): void => {
        this.photoWidth = Number(next.width);
      })

      Text(this.people.length === 1 ?
        $r('app.string.contributors_solo_title') : $r('app.string.contributors_thank_title', this.people.length))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(20)
        .lineHeight(26)
        .fontWeight(700)
        .fontColor($r('sys.color.font_primary'))
        .margin({ top: 14 })
      Text($r('app.string.contributors_totals', contributorTotals(this.bundle).commits, contributorTotals(this.bundle).issues))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(13)
        .lineHeight(18)
        .fontColor($r('sys.color.font_secondary'))
        .margin({ top: 2 })

      Row({ space: 6 }) {
        SymbolIcon({ symbol: $r('sys.symbol.play_fill'), iconSize: 14, iconColor: this.appStyle.palette.onBrand })
        Text($r('app.string.contributors_card_play'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(15)
          .fontWeight(600)
          .fontColor(this.appStyle.palette.onBrand)
      }
      .height(44)
      .padding({ left: 18, right: 22 })
      .borderRadius(22)
      .backgroundColor(this.appStyle.palette.brand)
      .margin({ top: 16 })
    }
    .width('100%')
    .padding({ top: 22, bottom: 20, left: 20, right: 20 })
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  EntryCard() {
    Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Stack({ alignContent: Alignment.Top }) {
        Column()
          .width('100%')
          .height(150)
          .radialGradient({
            center: ['50%', '34%'],
            radius: '60%',
            colors: [[this.appStyle.palette.brandSoft, 0], [Color.Transparent, 1]]
          })
        this.EntryCardBody()
      }
      .width('100%')
    }
    .id(CARD_ID)
    .width('100%')
    .padding(0)
    .borderRadius(CARD_BIG_RADIUS)
    .clip(true)
    .backgroundColor(this.appStyle.palette.cardBackground)
    .onClick((): void => this.openFrom(CARD_ID, CARD_BIG_RADIUS, true))
  }

  @Builder
  ContributorRows() {
    if (this.activePeople().length === 0) {
      Row() {
        Text($r('app.string.contributors_empty'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(14)
          .fontColor($r('sys.color.font_secondary'))
      }
      .width('100%')
      .constraintSize({ minHeight: 56 })
      .padding({ left: 16, right: 16 })
      .alignItems(VerticalAlign.Center)
    } else {
      ForEach(this.activePeople(), (person: ContributorPerson, index: number) => {
        if (index > 0) {
          Divider().color(this.appStyle.palette.divider).margin({ left: 66, right: 16 })
        }
        Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
          Row({ space: 12 }) {
            ContributorAvatar({
              name: person.name,
              login: person.login,
              tint: person.color,
              avatarSize: 38
            })

            Text(person.name)
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)

            Text(this.selectedTab === 0 ?
              $r('app.string.contributors_commits_count', person.codeCount) :
              $r('app.string.contributors_issues_count', person.issueCount))
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(13)
              .fontFeature('"tnum" on')
              .fontColor($r('sys.color.font_secondary'))
          }
          .width('100%')
          .constraintSize({ minHeight: 58 })
          .padding({ left: 14, right: 16, top: 8, bottom: 8 })
          .alignItems(VerticalAlign.Center)
        }
        .id(`contributor_row_${person.key}`)
        .width('100%')
        .padding(0)
        .borderRadius(0)
        .backgroundColor(Color.Transparent)
        .onClick((): void => this.openFrom(`contributor_row_${person.key}`, 12, false))
      }, (person: ContributorPerson): string => `${this.selectedTab}:${person.key}`)
    }
  }

  @Builder
  JoinRow() {
    Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Row({ space: 12 }) {
        SymbolIcon({ symbol: $r('sys.symbol.plus'), iconSize: 20, iconColor: this.appStyle.palette.brand })
        Text($r('app.string.contributors_join'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.appStyle.palette.brand)
          .layoutWeight(1)
          .textAlign(TextAlign.Start)
        SymbolIcon({ symbol: $r('sys.symbol.chevron_right'), iconSize: 14, iconColor: $r('sys.color.icon_secondary') })
      }
      .width('100%')
      .constraintSize({ minHeight: 54 })
      .padding({ left: 16, right: 16 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding(0)
    .borderRadius(0)
    .backgroundColor(Color.Transparent)
    .onClick((): void => {
      this.context().openLink(CONTRIBUTE_URL).catch((): void => {});
    })
  }

  @Builder
  CoverGhost() {
    if (this.coverGhost) {
      this.EntryCardBody()
    }
  }

  @Builder
  CoverContent() {
    ContributorReplay({
      bundle: this.bundle,
      foreground: this.foreground,
      reduceMotion: this.reduceMotion,
      onClose: (): void => this.requestClose()
    })
  }

  @Builder
  ReplayCover() {
    ExpandFromRect({
      rect: this.coverRect,
      baseColor: this.appStyle.palette.cardBackground,
      reduceMotion: this.reduceMotion,
      closing: this.coverClosing,
      onClosed: (): void => {
        this.coverOpen = false;
        this.coverClosing = false;
      },
      ghost: (): void => this.CoverGhost(),
      content: (): void => this.CoverContent()
    })
  }

  build() {
    ScrollDestination({
      heading: (): void => this.HeaderTitle(),
      pageShown: (): void => { this.load(); },
      pageHidden: (): void => { contributorAvatars.stop(); }
    }) {
      Scroll() {
        Column({ space: 16 }) {
          this.EntryCard()
          CapsuleSeg({
            options: TAB_OPTIONS,
            selectedIndex: this.selectedTab,
            reduceMotion: this.reduceMotion,
            onSelect: (index: number): void => { this.selectedTab = index; }
          })
          SettingsSection({
            rows: (): void => this.ContributorRows()
          })
          SettingsSection({
            rows: (): void => this.JoinRow()
          })
        }
        .width('100%')
        .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 16, bottom: 28 })
      }
      .width('100%')
      .height('100%')
      .align(Alignment.Top)
      .clipContent(ContentClipMode.SAFE_AREA)
      .scrollBar(BarState.Off)
      .bindContentCover($$this.coverOpen, this.ReplayCover, {
        modalTransition: ModalTransition.NONE,
        backgroundColor: Color.Transparent,
        onWillDismiss: (action: DismissContentCoverAction): void => {
          if (action.reason === DismissReason.PRESS_BACK) {
            this.requestClose();
          }
        }
      })
    }
  }
}
