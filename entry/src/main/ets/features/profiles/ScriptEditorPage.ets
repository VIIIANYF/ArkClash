import { accessibility } from '@kit.AccessibilityKit';
import { common } from '@kit.AbilityKit';
import { applyConfigScript } from '../../shared/profiles/ScriptApply';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { DestinationTitle } from '../../components/DestinationTitle';
import { ScrollDestination } from '../../components/ScrollDestination';
import { PrimaryButton, SecondaryButton, SheetTitleBar } from '../../components/SheetParts';
import { SourceCodeEditor, SourceCodeEditorController } from '../../components/SourceCodeEditor';
import { HEADER_GAP, PAGE_GUTTER } from '../../components/Theme';
import { adaptiveSheet, sheetKeyboardBottom, WindowInsets, windowInsets } from '../../components/WindowInsets';
import { ConfigScript, readConfigScripts, saveConfigScript, SCRIPT_TEMPLATE } from '../../shared/profiles/Scripts';
import { configScriptError } from './ScriptMessages';

@ComponentV2
export struct ScriptEditorPage {
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private insets: WindowInsets = windowInsets();
  @Param scriptId: string = '';
  @Param foreground: boolean = true;
  @Event onClose: () => void = (): void => {};
  @Local private record: ConfigScript | undefined = undefined;
  @Local private scriptName: string = '';
  @Local private draftName: string = '';
  @Local private loaded: boolean = false;
  @Local private ready: boolean = false;
  @Local private loadFailed: boolean = false;
  @Local private saving: boolean = false;
  @Local private dirty: boolean = false;
  @Local private nameShown: boolean = false;
  @Local private closeShown: boolean = false;
  @Local private failure: ResourceStr = '';
  @Local private reduceMotion: boolean = false;
  private initialSource: string = '';
  private mounted: boolean = false;
  private saveAfterName: boolean = false;
  private approvedClose: boolean = false;
  private readonly editorController: SourceCodeEditorController = new SourceCodeEditorController();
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
  }

  private async load(): Promise<void> {
    this.loadFailed = false;
    try {
      const store = await readConfigScripts(this.context.filesDir);
      if (!this.mounted) { return; }
      this.record = store.scripts.find((item: ConfigScript): boolean => item.id === this.scriptId);
      if (this.scriptId !== '' && this.record === undefined) { throw new Error('script_missing'); }
      this.initialSource = this.record?.source ?? SCRIPT_TEMPLATE;
      this.editorController.setFallback(this.initialSource);
      this.scriptName = this.record?.name ?? '';
      if (this.mounted) { this.loaded = true; }
    } catch (error) {
      if (this.mounted) { this.failure = configScriptError(error as Object); this.loadFailed = true; }
    }
  }

  private toast(message: ResourceStr): void {
    if (this.mounted && this.foreground) { this.getUIContext().getPromptAction().showToast({ message: message }); }
  }

  private editName(saveAfter: boolean): void {
    this.draftName = this.scriptName;
    this.saveAfterName = saveAfter;
    this.nameShown = true;
  }

  private confirmName(): void {
    this.scriptName = this.draftName.trim();
    this.nameShown = false;
  }

  private async save(): Promise<void> {
    if (!this.ready || this.saving) { return; }
    if (this.scriptName.trim() === '') { this.editName(true); return; }
    this.saving = true;
    this.failure = '';
    try {
      const source = await this.editorController.readText();
      const store = await saveConfigScript(this.context.filesDir, this.record, this.scriptName, source,
        this.record?.url ?? '');
      let feedback: ResourceStr = $r('app.string.script_saved');
      if (this.record !== undefined) {
        try {
          if (await applyConfigScript(this.context.filesDir, store, '', this.record.id)) {
            feedback = $r('app.string.script_applied');
          }
        } catch (error) {
          feedback = $r('app.string.script_saved_apply_error', configScriptError(error as Object));
        }
      }
      this.toast(feedback);
      this.close();
    } catch (error) {
      this.failure = configScriptError(error as Object);
      this.toast(this.failure);
    } finally { this.saving = false; }
  }

  private hasDraft(): boolean { return this.dirty || this.scriptName !== (this.record?.name ?? ''); }

  private close(): void { this.approvedClose = true; if (this.mounted) { this.onClose(); } }

  private requestBack(): boolean {
    if (this.approvedClose) { return false; }
    if (this.saving) { return true; }
    if (this.hasDraft()) { this.closeShown = true; return true; }
    return false;
  }

  @Builder
  HeaderTitle() {
    if (this.scriptId === '' || this.loaded) {
      DestinationTitle({ titleText: this.scriptName || $r('app.string.script_unnamed'), selectable: true,
        actionGlyph: 'edit', onSelect: (): void => { if (this.ready && !this.saving) { this.editName(false); } } })
    } else {
      DestinationTitle({ titleText: $r('app.string.script_title') })
    }
  }

  @Builder
  HeaderMenus() {
    Row({ space: HEADER_GAP }) {
      Button($r('app.string.action_save')).height(36).enabled(this.ready && !this.saving &&
        (this.record === undefined || this.hasDraft())).onClick((): void => { this.save(); })
    }.height('100%').padding({ right: PAGE_GUTTER })
  }

  @Builder
  NameSheet() {
    Column({ space: 14 }) {
      SheetTitleBar({
        heading: $r('app.string.script_name_hint'),
        onClose: (): void => {
          this.saveAfterName = false;
          this.nameShown = false;
        }
      })
      TextInput({ text: this.draftName, placeholder: $r('app.string.script_name_hint') })
        .id('script-editor-name-input')
        .defaultFocus(true)
        .maxLength(64)
        .width('100%')
        .height(48)
        .borderRadius(14)
        .backgroundColor(this.appStyle.palette.cardBackground)
        .caretColor(this.appStyle.palette.brand)
        .onAppear((): void => {
          this.getUIContext().getFocusController().requestFocus('script-editor-name-input');
        })
        .onChange((text: string): void => { this.draftName = text; })
        .onSubmit((): void => {
          if (this.draftName.trim() !== '') {
            this.confirmName();
          }
        })
      PrimaryButton({
        label: $r('app.string.action_save'),
        available: this.draftName.trim() !== '',
        onPress: (): void => this.confirmName()
      })
    }
    .width('100%')
    .padding({
      left: PAGE_GUTTER,
      right: PAGE_GUTTER,
      top: 20,
      bottom: sheetKeyboardBottom(this.getUIContext(), this.insets)
    })
  }

  @Builder
  CloseSheet() {
    Column({ space: 14 }) {
      SheetTitleBar({
        heading: $r('app.string.profile_unsaved_title'),
        subheading: $r('app.string.profile_unsaved_message'),
        onClose: (): void => {
          this.saveAfterName = false;
          this.closeShown = false;
        }
      })
      Row({ space: 10 }) {
        SecondaryButton({
          label: $r('app.string.profile_discard'),
          danger: true,
          onPress: (): void => { this.closeShown = false; this.close(); }
        }).layoutWeight(1)
        PrimaryButton({
          label: $r('app.string.action_save'),
          onPress: (): void => {
            this.saveAfterName = true;
            this.closeShown = false;
          }
        }).layoutWeight(1)
      }
      .width('100%')
      .margin({ top: 4 })
    }
    .width('100%')
    .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 20, bottom: 24 })
  }

  build() {
    ScrollDestination({
      heading: (): void => this.HeaderTitle(),
      actions: (): void => this.HeaderMenus(),
      handleBack: (): boolean => this.requestBack()
    }) {
      Column() {
        Column() {
          if (!this.loadFailed) {
            if (this.record?.url) {
              Text($r('app.string.script_remote_edit_hint')).fontSize(13).fontColor($r('sys.color.font_secondary'))
                .width('100%').padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 4, bottom: 4 })
            }
            if (this.failure !== '') {
              Text(this.failure).fontSize(13).fontColor($r('app.color.status_error'))
                .width('100%').padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 4, bottom: 4 })
            }
            if (this.loaded) {
              SourceCodeEditor({
                initialText: this.initialSource,
                language: 'javascript',
                editorEnabled: !this.saving,
                foreground: this.foreground,
                reduceMotion: this.reduceMotion,
                controller: this.editorController,
                onDirtyChange: (dirty: boolean): void => { this.dirty = dirty; },
                onReadyChange: (ready: boolean): void => { this.ready = ready; }
              })
            }
          } else {
            Column({ space: 12 }) {
              Text(this.failure).fontSize(15).fontColor($r('sys.color.font_secondary'))
              Button($r('app.string.action_retry')).onClick((): void => { this.load(); })
            }.width('100%').layoutWeight(1).justifyContent(FlexAlign.Center).padding(PAGE_GUTTER)
          }
        }.width('100%').height('100%')
        .bindSheet($$this.nameShown, this.NameSheet(), adaptiveSheet({
          scrollSizeMode: ScrollSizeMode.CONTINUOUS, height: SheetSize.FIT_CONTENT,
          showClose: false, keyboardAvoidMode: SheetKeyboardAvoidMode.NONE,
          systemMaterial: this.appStyle.sheetMaterial(),
          onWillDismiss: (action: DismissSheetAction): void => { this.saveAfterName = false; action.dismiss(); },
          onDisappear: (): void => {
            if (this.saveAfterName && this.scriptName !== '') { this.saveAfterName = false; this.save(); }
          }
        }))
      }.width('100%').height('100%')
      .bindSheet($$this.closeShown, this.CloseSheet(), adaptiveSheet({
        scrollSizeMode: ScrollSizeMode.CONTINUOUS, height: SheetSize.FIT_CONTENT,
        showClose: false, systemMaterial: this.appStyle.sheetMaterial(),
        onDisappear: (): void => { if (this.saveAfterName) { this.saveAfterName = false; this.save(); } }
      }))
    }
  }
}
