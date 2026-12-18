import { accessibility } from '@kit.AccessibilityKit';
import { common } from '@kit.AbilityKit';
import { connection } from '../../client/Connection';
import { fetchProfilePreview, isPreviewHostUnavailable, ProfilePreviewGuard, RuntimeProfilePreview }
  from '../../client/ProfilePreview';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { IllustratedEmpty } from '../../components/IllustratedEmpty';
import { PageLoad } from '../../components/PageLoad';
import { SheetTitleBar } from '../../components/SheetParts';
import { SourceCodeViewer } from '../../components/SourceCodeViewer';
import { SymbolIcon } from '../../components/SymbolIcon';
import { HEADER_ACTION, HEADER_GAP, HEADER_ICON_SIZE, PAGE_GUTTER } from '../../components/Theme';
import { configScriptError } from './ScriptMessages';

@ComponentV2
export struct ProfileRuntimePreviewSheet {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require profileId: string;
  @Param profileName: string = '';
  @Event onClose: () => void = (): void => {};
  @Local private loading: boolean = true;
  @Local private startingCore: boolean = false;
  @Local private hostUnavailable: boolean = false;
  @Local private failureText: ResourceStr = '';
  @Local private preview: RuntimeProfilePreview | undefined = undefined;
  @Local private reduceMotion: boolean = false;
  @Local private pageLoad: PageLoad = new PageLoad();
  private mounted: boolean = false;
  private guard: ProfilePreviewGuard = new ProfilePreviewGuard();
  private context = this.getUIContext().getHostContext() as common.UIAbilityContext;
  private readonly reductionListener = (enabled: boolean): void => {
    this.reduceMotion = enabled;
  };

  aboutToAppear(): void {
    this.mounted = true;
    this.reduceMotion = accessibility.isAnimationReduceEnabledSync();
    accessibility.onAnimationReduceStateChange(this.reductionListener);
    this.load();
  }

  aboutToDisappear(): void {
    this.mounted = false;
    accessibility.offAnimationReduceStateChange(this.reductionListener);
    this.guard.cancel();
    this.pageLoad.dispose();
  }

  @Monitor('profileId')
  onProfileChanged(): void {
    if (!this.mounted) { return; }
    this.preview = undefined;
    this.load();
  }

  private async load(): Promise<void> {
    const target = this.profileId;
    const token = this.guard.begin(target);
    this.loading = true;
    this.pageLoad.begin();
    this.hostUnavailable = false;
    this.failureText = '';
    try {
      const result = await fetchProfilePreview(this.context.filesDir, target);
      if (!this.mounted || !this.guard.accepts(token, target)) { return; }
      this.preview = result;
    } catch (error) {
      if (!this.mounted || !this.guard.accepts(token, target)) { return; }
      this.preview = undefined;
      if (isPreviewHostUnavailable(error as Object)) {
        this.hostUnavailable = true;
      } else {
        this.failureText = configScriptError(error as Object);
      }
    } finally {
      if (this.mounted && this.guard.accepts(token, target)) {
        this.loading = false;
        this.pageLoad.end(this.preview !== undefined, !this.reduceMotion);
      }
    }
  }

  private async startCoreAndRetry(): Promise<void> {
    if (this.startingCore || this.loading) { return; }
    const target = this.profileId;
    this.startingCore = true;
    this.pageLoad.begin();
    try {
      await connection.ensureReady(this.context);
    } catch (_error) {
      // 若启动失败或被拒绝，下面按最新状态重新提示原因。
    } finally {
      if (this.mounted) { this.startingCore = false; }
    }
    if (this.mounted && target === this.profileId) {
      await this.load();
    }
  }

  private versionSummary(item: RuntimeProfilePreview): ResourceStr {
    const rawSaved = item.contentRevision !== '' ? item.contentRevision : item.contentHash;
    const saved = rawSaved.length > 12 ? rawSaved.substring(0, 12) : rawSaved;
    if (item.applied) {
      return saved !== '' ?
        $r('app.string.profile_preview_version_applied', String(item.configRevision), saved) :
        $r('app.string.profile_preview_version_applied_only', String(item.configRevision));
    }
    return saved !== '' ?
      $r('app.string.profile_preview_version_saved', saved) :
      $r('app.string.profile_preview_version_unsaved');
  }

  @Builder
  Header() {
    Row({ space: HEADER_GAP }) {
      SheetTitleBar({ heading: $r('app.string.profile_runtime_preview'), subheading: this.profileName,
        showClose: false }).layoutWeight(1)
      Button({ type: ButtonType.Circle }) {
        SymbolIcon({ symbol: $r('sys.symbol.arrow_clockwise'), iconSize: HEADER_ICON_SIZE, iconColor: $r('sys.color.font_primary') })
      }.attributeModifier(HEADER_ACTION).systemMaterial(this.appStyle.headerMaterial())
        .accessibilityText($r('app.string.action_retry'))
        .enabled(!this.loading && !this.startingCore)
        .onClick((): void => { this.load(); })
      Button({ type: ButtonType.Circle }) {
        SymbolIcon({ symbol: $r('sys.symbol.xmark'), iconSize: 20, iconColor: $r('sys.color.icon_primary') })
      }.attributeModifier(HEADER_ACTION).systemMaterial(this.appStyle.headerMaterial())
        .accessibilityText($r('app.string.action_close'))
        .onClick((): void => this.onClose())
    }
    .width('100%')
    .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 18, bottom: 10 })
  }

  build() {
    Column() {
      this.Header()
      Column() {
        // 运行时配置是一整块文本，不知道长什么样，用整页加载（浣熊张望）而不是骨架。
        if (this.pageLoad.holding) {
          Column() {
            IllustratedEmpty({ kind: this.pageLoad.kind, motion: !this.reduceMotion, heading: '' })
          }.width('100%').layoutWeight(1)
        } else if (this.hostUnavailable) {
          Column({ space: 16 }) {
            Text($r('app.string.profile_preview_host_unavailable')).fontFamily(this.appStyle.fontFamily)
              .fontSize(15).lineHeight(22).fontColor($r('sys.color.font_secondary')).textAlign(TextAlign.Center)
            Row({ space: 12 }) {
              Button($r('app.string.profile_preview_start_core')).height(44)
                .onClick((): void => { this.startCoreAndRetry(); })
              Button($r('app.string.action_retry'), { buttonStyle: ButtonStyleMode.NORMAL }).height(44)
                .onClick((): void => { this.load(); })
            }
          }.width('100%').layoutWeight(1).justifyContent(FlexAlign.Center).padding(PAGE_GUTTER)
        } else if (this.failureText !== '') {
          Column({ space: 16 }) {
            Text(this.failureText).fontFamily(this.appStyle.fontFamily)
              .fontSize(15).lineHeight(22).fontColor($r('app.color.status_error')).textAlign(TextAlign.Center)
            Button($r('app.string.action_retry')).height(44).onClick((): void => { this.load(); })
          }.width('100%').layoutWeight(1).justifyContent(FlexAlign.Center).padding(PAGE_GUTTER)
        } else if (this.preview !== undefined) {
          SourceCodeViewer({
            sourceText: this.preview.yaml,
            subtitleText: this.versionSummary(this.preview),
            mode: 'yaml',
            showHeader: false,
            noticeText: this.preview.applied ? '' : $r('app.string.profile_preview_not_applied'),
            noticeTone: 'warning',
            reduceMotion: this.reduceMotion
          })
        }
      }.width('100%').layoutWeight(1)
    }
    .width('100%')
    .height('100%')
  }
}
