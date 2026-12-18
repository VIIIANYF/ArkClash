import { adaptiveSheet } from '../../components/WindowInsets';
import { bundleManager, common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { pasteboard } from '@kit.BasicServicesKit';
import {
  appReleaseUrl, AppUpdateChannel, AppUpdateState, appUpdateState, formatDisplayVersion
} from '../../client/AppUpdate';
import { Connection, connection } from '../../client/Connection';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { AppLauncherIconState, appLauncherIcon } from '../../components/AppLauncherIcon';
import { AppLauncherIconView } from '../../components/AppLauncherIconView';
import { CapsuleSeg, CapsuleSegOption } from '../../components/CapsuleSeg';
import { DestinationTitle } from '../../components/DestinationTitle';
import { ListRow } from '../../components/ListRow';
import { uiResourceText } from '../../components/ResourceText';
import { ScrollDestination } from '../../components/ScrollDestination';
import { CARD_RADIUS, PAGE_GUTTER } from '../../components/Theme';
import { ContributorAvatar } from './ContributorAvatar';
import { contributorAvatars } from './ContributorAvatars';
import {
  ContributorPerson, ContributorsBundle, buildContributorPeople, contributorTotals, contributorsTotal, loadContributors,
  loadOssComponents, OssComponentEntry
} from './ContributorsData';
import { SettingsSection } from './SettingsSection';
import { SymbolIcon } from '../../components/SymbolIcon';

const SOURCE_URL = 'https://github.com/VOD-Studio/ArkClash';
const ISSUES_URL = 'https://github.com/VOD-Studio/ArkClash/issues';
const LICENSE_URL = 'https://github.com/VOD-Studio/ArkClash/blob/main/LICENSE';
const TELEGRAM_APP_URL = 'tg://join?invite=lPRXbR-vjiNkODU1';
const TELEGRAM_WEB_URL = 'https://t.me/+lPRXbR-vjiNkODU1';
const CONTACT_EMAIL = 'contact@vodstudio.dev';
const PREF_DEV_MODE = 'developerModeEnabled';

const CHANNEL_OPTIONS: CapsuleSegOption[] = [
  { key: 'stable', label: $r('app.string.about_channel_stable') },
  { key: 'prerelease', label: $r('app.string.about_channel_prerelease') }
];

type AboutSheetKind = 'none' | 'oss' | 'disclaimer' | 'developer';

@ComponentV2
export struct AboutPage {
  @Param foreground: boolean = true;
  @Param reduceMotion: boolean = false;
  @Event onOpenContributors: () => void = () => {};
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private launcherIcon: AppLauncherIconState = appLauncherIcon;
  @Local private conn: Connection = connection;
  @Local private updates: AppUpdateState = appUpdateState;
  @Local private contributors: ContributorsBundle = {
    generatedAt: '',
    totalCommits: 0,
    totalIssues: 0,
    milestones: [],
    code: [],
    issues: []
  };
  @Local private ossItems: OssComponentEntry[] = [];
  @Local private devUnlocked: boolean = false;
  @Local private tapCount: number = 0;
  @Local private sheetOpen: boolean = false;
  @Local private sheetKind: AboutSheetKind = 'none';
  private version: string =
    bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT).versionName;
  private prefs?: preferences.Preferences;
  private shown: boolean = false;

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private toast(message: ResourceStr): void {
    if (this.shown && this.foreground) {
      this.getUIContext().getPromptAction().showToast({ message: message });
    }
  }

  private async load(): Promise<void> {
    const ctx = this.context();
    loadContributors(ctx).then((data: ContributorsBundle): void => {
      this.contributors = data;
      const logins: string[] = [];
      for (const person of buildContributorPeople(data)) {
        if (person.login !== '') {
          logins.push(person.login);
        }
      }
      contributorAvatars.prepare(ctx, logins).catch((): void => {});
    }).catch((): void => {});
    loadOssComponents(ctx).then((items: OssComponentEntry[]): void => { this.ossItems = items; }).catch((): void => {});
    try {
      this.prefs = await preferences.getPreferences(ctx, { name: 'settings' });
      this.devUnlocked = await this.prefs.get(PREF_DEV_MODE, false) === true;
    } catch (_error) {}
  }

  private async handleHeroTap(): Promise<void> {
    if (this.devUnlocked) {
      return;
    }
    this.tapCount++;
    if (this.tapCount >= 7) {
      this.devUnlocked = true;
      try {
        this.prefs?.putSync(PREF_DEV_MODE, true);
        await this.prefs?.flush();
      } catch (_error) {}
      this.toast($r('app.string.about_dev_unlocked'));
    }
  }

  private async disableDevMode(): Promise<void> {
    this.devUnlocked = false;
    this.tapCount = 0;
    this.sheetOpen = false;
    try {
      this.prefs?.putSync(PREF_DEV_MODE, false);
      await this.prefs?.flush();
    } catch (_error) {}
  }

  private heroTip(): ResourceStr {
    if (this.devUnlocked) {
      return $r('app.string.about_dev_unlocked');
    }
    if (this.tapCount >= 3 && this.tapCount < 7) {
      return $r('app.string.about_dev_countdown', 7 - this.tapCount);
    }
    return '';
  }

  private hasUpdate(): boolean {
    const rel = this.updates.release;
    return rel !== undefined && (rel.available !== '' || rel.galleryUpdate);
  }

  private async triggerUpdateAction(): Promise<void> {
    const ctx = this.context();
    const rel = this.updates.release;
    if (rel !== undefined && rel.galleryUpdate) {
      this.updates.install(ctx).catch((): void => {
        this.toast($r('app.string.network_save_failed'));
      });
      return;
    }
    if (rel !== undefined && rel.available !== '') {
      ctx.openLink(appReleaseUrl(rel.available)).catch((): void => {});
      return;
    }
    await this.updates.check(ctx, false);
    if (!this.updates.checkFailed && !this.hasUpdate()) {
      this.toast($r('app.string.about_update_latest'));
    } else if (this.updates.checkFailed) {
      this.toast($r('app.string.about_update_failed'));
    }
  }

  private async copyText(text: string, notice: Resource): Promise<void> {
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      await pasteboard.getSystemPasteboard().setData(data);
      this.toast(notice);
    } catch (_error) {}
  }

  private openTelegram(): void {
    const ctx = this.context();
    ctx.openLink(TELEGRAM_APP_URL).catch((): void => {
      this.copyText(TELEGRAM_WEB_URL, $r('app.string.about_telegram_copied'));
      ctx.openLink(TELEGRAM_WEB_URL).catch((): void => {});
    });
  }

  // 卡片上的几张头像：同一个人只出现一次，贡献最多的在前
  private previewAvatars(): ContributorPerson[] {
    return buildContributorPeople(this.contributors)
      .sort((a: ContributorPerson, b: ContributorPerson): number =>
        (b.codeCount + b.issueCount) - (a.codeCount + a.issueCount))
      .slice(0, 5);
  }

  private openSheet(kind: AboutSheetKind): void {
    this.sheetKind = kind;
    this.sheetOpen = true;
  }

  @Builder
  HeaderTitle() {
    DestinationTitle({ titleText: $r('app.string.tools_about') })
  }

  @Builder
  Rule() {
    Divider().color(this.appStyle.palette.divider).margin({ left: 16, right: 16 })
  }

  // 干净的 Hero：应用图标、名称、一行灰字版本；没有光晕和胶囊底。点图标 7 次进开发者模式。
  @Builder
  HeroSection() {
    Column() {
      Column() {
        AppLauncherIconView({
          styleId: this.launcherIcon.styleId,
          bgId: this.launcherIcon.bgId,
          iconSide: 88,
          cornerRadius: 24,
          motion: !this.reduceMotion,
          shadowRadius: 20,
          shadowOffsetY: 8
        })
      }
      .onClick((): void => { this.handleHeroTap(); })
      Text($r('app.string.app_title'))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(26)
        .lineHeight(32)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('sys.color.font_primary'))
        .margin({ top: 16 })
      Text(`v${formatDisplayVersion(this.version)} · arm64`)
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(14)
        .lineHeight(20)
        .fontWeight(FontWeight.Medium)
        .fontFeature('"tnum" on')
        .fontColor($r('sys.color.font_tertiary'))
        .margin({ top: 4 })
      if (this.heroTip() !== '') {
        Text(this.heroTip())
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.appStyle.palette.brand)
          .margin({ top: 8 })
      }
    }
    .width('100%')
    .padding({ top: 20, bottom: 6 })
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  UpdateRows() {
    Row({ space: 12 }) {
      SymbolIcon({
        symbol: this.hasUpdate() ? $r('sys.symbol.arrow_down_circle') : $r('sys.symbol.checkmark_circle'),
        iconSize: 26,
        iconColor: this.hasUpdate() ? this.appStyle.palette.brand : $r('app.color.success_foreground')
      })
        .width(40)
        .height(40)
        .flexShrink(0)

      Column({ space: 2 }) {
        Text(this.hasUpdate() ?
          $r('app.string.about_update_available', this.updates.release?.available || $r('app.string.about_update_new')) :
          $r('app.string.about_update_latest'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(15)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .maxLines(1)
        Text(this.conn.coreVersion !== '' ? `mihomo ${this.conn.coreVersion}` : $r('app.string.about_core_idle'))
          .fontFamily('monospace')
          .fontSize(12)
          .fontColor($r('sys.color.font_secondary'))
          .maxLines(1)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Button({ type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.NORMAL }) {
        if (this.updates.checking) {
          LoadingProgress().width(16).height(16).color(this.hasUpdate() ? this.appStyle.palette.onBrand : this.appStyle.palette.brand)
        } else {
          Text(this.hasUpdate() ? $r('app.string.about_update_action') : $r('app.string.about_update_check'))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.hasUpdate() ? this.appStyle.palette.onBrand : $r('sys.color.font_primary'))
        }
      }
      .height(32)
      .padding({ left: 14, right: 14 })
      .backgroundColor(this.hasUpdate() ? this.appStyle.palette.brand : this.appStyle.palette.surfaceBlock)
      .enabled(!this.updates.checking)
      .onClick((): void => { this.triggerUpdateAction(); })
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 14, bottom: 14 })
    .alignItems(VerticalAlign.Center)

    this.Rule()
    Row({ space: 12 }) {
      Text($r('app.string.about_auto_check'))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(16)
        .fontColor($r('sys.color.font_primary'))
        .layoutWeight(1)
      Toggle({ type: ToggleType.Switch, isOn: this.updates.automatic })
        .accessibilityText(uiResourceText(this.getUIContext(), $r('app.string.about_auto_check')))
        .selectedColor(this.appStyle.palette.brand)
        .enabled(!this.updates.preferenceSaving)
        .onChange((isOn: boolean): void => {
          this.updates.setAutomatic(this.context(), isOn).catch((): void => {});
        })
    }
    .width('100%')
    .constraintSize({ minHeight: 54 })
    .padding({ left: 16, right: 16 })

    this.Rule()
    Column({ space: 10 }) {
      Text($r('app.string.about_update_channel'))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.font_primary'))
        .width('100%')
      CapsuleSeg({
        options: CHANNEL_OPTIONS,
        selectedIndex: this.updates.channel === 'prerelease' ? 1 : 0,
        reduceMotion: this.reduceMotion,
        onSelect: (index: number): void => {
          const ch: AppUpdateChannel = index === 1 ? 'prerelease' : 'stable';
          this.updates.setChannel(this.context(), ch).catch((): void => {});
        }
      })
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 14, bottom: 14 })
  }

  // 品牌标志本身就是图标：不再套着色底块。tint 为空时保留标志自己的颜色（Telegram）。
  @Builder
  CommunityTile(image: Resource, tint: ResourceColor | undefined, title: ResourceStr, sub: ResourceStr, onTap: () => void) {
    Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Column({ space: 6 }) {
        if (tint !== undefined) {
          Image(image).width(36).height(36).fillColor(tint)
        } else {
          Image(image).width(36).height(36)
        }
        Text(title)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(13)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .maxLines(1)
        Text(sub)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(11)
          .fontColor($r('sys.color.font_secondary'))
          .maxLines(1)
      }
      .width('100%')
      .padding({ top: 12, bottom: 12 })
      .alignItems(HorizontalAlign.Center)
    }
    .layoutWeight(1)
    .padding(0)
    .borderRadius(12)
    .backgroundColor(Color.Transparent)
    .onClick(onTap)
  }

  @Builder
  CommunityRows() {
    Row({ space: 4 }) {
      this.CommunityTile($r('app.media.svc_github'), $r('sys.color.font_primary'), 'GitHub', $r('app.string.about_source'),
        (): void => { this.context().openLink(SOURCE_URL).catch((): void => {}); })
      this.CommunityTile($r('app.media.svc_telegram'), undefined, 'Telegram', $r('app.string.about_community_group'),
        (): void => this.openTelegram())
      this.CommunityTile($r('app.media.brand_issue'), $r('sys.color.font_primary'), $r('app.string.about_feedback'),
        $r('app.string.about_feedback_sub'),
        (): void => { this.context().openLink(ISSUES_URL).catch((): void => {}); })
      this.CommunityTile($r('app.media.brand_mail'), $r('sys.color.font_primary'), $r('app.string.about_email'),
        $r('app.string.about_email_sub'),
        (): void => { this.copyText(CONTACT_EMAIL, $r('app.string.about_email_copied')); })
    }
    .width('100%')
    .padding({ left: 8, right: 8, top: 4, bottom: 4 })
  }

  @Builder
  ContributorsCardRows() {
    Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Row({ space: 12 }) {
        Row() {
          ForEach(this.previewAvatars(), (item: ContributorPerson, index: number) => {
            ContributorAvatar({
              name: item.name,
              login: item.login,
              tint: item.color,
              avatarSize: 30,
              ringWidth: 2,
              ringColor: this.appStyle.palette.cardBackground
            })
              .margin({ left: index === 0 ? 0 : -10 })
          }, (item: ContributorPerson): string => item.key)
        }
        .alignItems(VerticalAlign.Center)

        Column({ space: 2 }) {
          Text($r('app.string.contributors_thank_title', contributorsTotal(this.contributors)))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(15)
            .fontWeight(600)
            .fontColor($r('sys.color.font_primary'))
            .maxLines(1)
          Text($r('app.string.contributors_totals', contributorTotals(this.contributors).commits, contributorTotals(this.contributors).issues))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
            .maxLines(1)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        SymbolIcon({ symbol: $r('sys.symbol.chevron_right'), iconSize: 14, iconColor: $r('sys.color.icon_secondary') })
      }
      .width('100%')
      .constraintSize({ minHeight: 66 })
      .padding({ left: 16, right: 16, top: 10, bottom: 10 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding(0)
    .borderRadius(0)
    .backgroundColor(Color.Transparent)
    .onClick((): void => this.onOpenContributors())
  }

  @Builder
  LegalRows() {
    ListRow({
      title: $r('app.string.about_license'),
      value: 'GPL-3.0',
      onTap: (): void => { this.context().openLink(LICENSE_URL).catch((): void => {}); }
    })
    this.Rule()
    ListRow({
      title: $r('app.string.about_oss_components'),
      value: $r('app.string.dns_override_count', this.ossItems.length),
      onTap: (): void => this.openSheet('oss')
    })
    this.Rule()
    ListRow({
      title: $r('app.string.about_disclaimer'),
      onTap: (): void => this.openSheet('disclaimer')
    })
    if (this.devUnlocked) {
      this.Rule()
      ListRow({
        title: $r('app.string.about_developer'),
        onTap: (): void => this.openSheet('developer')
      })
    }
  }

  @Builder
  SheetBody() {
    if (this.sheetKind === 'oss') {
      Column({ space: 12 }) {
        Text($r('app.string.about_oss_components'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(19)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .width('100%')
        List() {
          ForEach(this.ossItems, (item: OssComponentEntry, index: number) => {
            ListItem() {
              Column() {
                if (index > 0) {
                  Divider().color(this.appStyle.palette.divider)
                }
                Row({ space: 12 }) {
                  Text(item.name)
                    .fontFamily('monospace')
                    .fontSize(13)
                    .fontColor($r('sys.color.font_primary'))
                    .layoutWeight(1)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  // 生成脚本取不到许可证时写空串，显示为占位而不是留空。
                  Text(item.license !== '' ? item.license : '—')
                    .fontFamily('monospace')
                    .fontSize(12)
                    .fontColor($r('sys.color.font_secondary'))
                }
                .width('100%')
                .constraintSize({ minHeight: 46 })
                .alignItems(VerticalAlign.Center)
                .onClick((): void => {
                  if (item.url !== '') {
                    this.context().openLink(item.url).catch((): void => {});
                  }
                })
              }
            }
          }, (item: OssComponentEntry): string => item.name)
        }
        .layoutWeight(1)
        .width('100%')
        .scrollBar(BarState.Off)
      }
      .width('100%')
      .height('100%')
      .padding({ left: 20, right: 20, top: 20, bottom: 24 })
    } else if (this.sheetKind === 'disclaimer') {
      Column({ space: 14 }) {
        Text($r('app.string.about_disclaimer'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(19)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .width('100%')
        Text($r('app.string.about_disclaimer_body'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(14)
          .lineHeight(22)
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
        Button($r('app.string.action_done'))
          .fontFamily(this.appStyle.fontFamily)
          .width('100%')
          .constraintSize({ minHeight: 44 })
          .backgroundColor(this.appStyle.palette.brand)
          .fontColor(this.appStyle.palette.onBrand)
          .onClick((): void => { this.sheetOpen = false; })
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 20, bottom: 28 })
    } else if (this.sheetKind === 'developer') {
      Column({ space: 12 }) {
        Text($r('app.string.about_developer'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(19)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .width('100%')
        Column() {
          ListRow({ title: 'Version', value: this.version, chevron: false })
          this.Rule()
          ListRow({ title: 'Core', value: this.conn.coreVersion || 'idle', chevron: false })
          this.Rule()
          ListRow({ title: 'Boot ID', value: this.conn.bootId || '—', chevron: false })
          this.Rule()
          ListRow({ title: 'Config Revision', value: `${this.conn.configRevision}`, chevron: false })
        }
        .width('100%')
        .borderRadius(CARD_RADIUS)
        .clip(true)
        .backgroundColor(this.appStyle.palette.surfaceBlock)

        Button($r('app.string.about_dev_disable'))
          .fontFamily(this.appStyle.fontFamily)
          .width('100%')
          .constraintSize({ minHeight: 44 })
          .role(ButtonRole.ERROR)
          .onClick((): void => { this.disableDevMode(); })
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 20, bottom: 28 })
    }
  }

  build() {
    ScrollDestination({
      heading: (): void => this.HeaderTitle(),
      pageShown: (): void => {
        this.shown = true;
        this.load();
      },
      pageHidden: (): void => {
        this.shown = false;
      }
    }) {
      Scroll() {
        Column({ space: 16 }) {
          this.HeroSection()
          SettingsSection({ rows: (): void => this.UpdateRows() })
          SettingsSection({
            heading: $r('app.string.about_section_community'),
            rows: (): void => this.CommunityRows()
          })
          SettingsSection({
            heading: $r('app.string.contributors_title'),
            rows: (): void => this.ContributorsCardRows()
          })
          SettingsSection({ rows: (): void => this.LegalRows() })
        }
        .width('100%')
        .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 12, bottom: 28 })
      }
      .width('100%')
      .height('100%')
      .align(Alignment.Top)
      .clipContent(ContentClipMode.SAFE_AREA)
      .scrollBar(BarState.Off)
      .bindSheet($$this.sheetOpen, this.SheetBody, adaptiveSheet({
        scrollSizeMode: ScrollSizeMode.CONTINUOUS,
        height: this.sheetKind === 'oss' ? SheetSize.LARGE : SheetSize.FIT_CONTENT,
        showClose: false,
        systemMaterial: this.appStyle.sheetMaterial(),
        backgroundColor: this.appStyle.palette.cardBackground,
        onDisappear: (): void => { this.sheetKind = 'none'; }
      }))
    }
  }
}
