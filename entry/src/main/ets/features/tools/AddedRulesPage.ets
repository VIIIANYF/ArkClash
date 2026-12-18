import { adaptiveSheet } from '../../components/WindowInsets';
import { ScrollControls } from '../../components/ScrollControls';
import { common } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import {
  AddedRule, AddedRulesSettings, ProfileAddedRules, profileAddedRules, addedRuleFromTarget, addedRuleText,
  emptyAddedRules, newAddedRule, parseAddedRuleLines, readAddedRules, namedExits, saveAddedRules,
  validAddedRule, validExitName
} from '../../client/AddedRules';
import { readRuleSets, RuleSetItem } from '../../client/RuleSets';
import { ObjectActionSheet, SheetActionItem, SheetObjectHeader } from '../../components/ActionSheet';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { DestinationTitle } from '../../components/DestinationTitle';
import {
  HEADER_MENU_FONT, HEADER_MENU_RADIUS, HEADER_MENU_WIDTH, HeaderMoreButton
} from '../../components/HeaderMenu';
import { HeaderSearch } from '../../components/HeaderSearch';
import { menuIcon } from '../../components/MenuIcon';
import { ScrollDestination } from '../../components/ScrollDestination';
import { KeyedListSource } from '../../components/KeyedListSource';
import { PageLoad } from '../../components/PageLoad';
import { HEADER_ACTION, HEADER_ICON_SIZE, HEADER_GAP, PAGE_GUTTER } from '../../components/Theme';
import { AddedRuleDraft, AddedRuleEditor } from './AddedRuleEditor';
import { AddedRuleDeleteSheet, RULE_DELETE_PREVIEW_LIMIT, RuleDeletePreview } from './AddedRuleDeleteSheet';
import { AddedRulePresets } from './AddedRulePresets';
import { AddedRulesEmpty } from './AddedRulesEmpty';
import { ProfileRuleOptions } from './ProfileRuleOptions';
import { SymbolIcon } from '../../components/SymbolIcon';

function ruleBadgeText(kind: string): string {
  switch (kind) {
    case 'DOMAIN-SUFFIX': return '后缀';
    case 'DOMAIN': return '域名';
    case 'DOMAIN-KEYWORD': return '词';
    case 'DOMAIN-REGEX': return '正则';
    case 'DOMAIN-WILDCARD': return '通配';
    case 'GEOSITE':
    case 'GEOIP':
    case 'SRC-GEOIP': return 'GEO';
    case 'IP-CIDR':
    case 'IP-CIDR6':
    case 'IP-SUFFIX':
    case 'SRC-IP-CIDR':
    case 'SRC-IP-SUFFIX': return 'IP';
    case 'IP-ASN':
    case 'SRC-IP-ASN': return 'ASN';
    case 'RULE-SET': return '规则集';
    case 'DST-PORT':
    case 'SRC-PORT':
    case 'IN-PORT': return '端口';
    case 'AND':
    case 'OR':
    case 'NOT': return '逻辑';
    default: return '规则';
  }
}

class AddedRuleListItem {
  readonly key: string;
  readonly rule: AddedRule;
  readonly label: string;

  constructor(rule: AddedRule, label: string) {
    this.key = rule.id;
    this.rule = rule;
    this.label = label;
  }
}

let cachedAddedRules: AddedRulesSettings | undefined = undefined;
let cachedAddedRuleSets: RuleSetItem[] | undefined = undefined;

@ComponentV2
export struct AddedRulesPage {
  @Param foreground: boolean = true;
  @Param reduceMotion: boolean = true;
  @Param profileId: string = '';
  @Param initialTarget: string = '';
  @Event onGlobalRules: () => void = (): void => {};
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private settings: AddedRulesSettings = cachedAddedRules ?? emptyAddedRules();
  @Local private loading: boolean = cachedAddedRules === undefined;
  @Local private loadFailed: boolean = false;
  @Local private pageLoad: PageLoad = new PageLoad();
  @Local private saving: boolean = false;
  @Local private query: string = '';
  @Local private searchShown: boolean = false;
  @Local private selecting: boolean = false;
  @Local private selectedIds: string[] = [];
  @Local private visibleIds: string[] = [];
  @Local private visibleCount: number = 0;
  @Local private firstId: string = '';
  @Local private lastId: string = '';
  @Local private draft?: AddedRuleDraft;
  @Local private editingExisting: boolean = false;
  @Local private editShown: boolean = false;
  @Local private editFromSource: string = '';
  @Local private presetsShown: boolean = false;
  @Local private presetExisting: string[] = [];
  @Local private deleteShown: boolean = false;
  @Local private deletePreviews: RuleDeletePreview[] = [];
  @Local private deleteTotal: number = 0;
  @Local private discardRequested: boolean = false;
  @Local private editIssue: ResourceStr = '';
  @Local private ruleSets: RuleSetItem[] = cachedAddedRuleSets ?? [];
  @Local private actionRule?: AddedRule;
  @Local private actionLabel: string = '';
  @Local private actionSheetShown: boolean = false;
  private shown: boolean = false;
  private initialConsumed: boolean = false;
  private rows: KeyedListSource<AddedRuleListItem> = new KeyedListSource<AddedRuleListItem>();

  aboutToAppear(): void {
    if (cachedAddedRules !== undefined) {
      this.refreshRows();
    } else {
      this.pageLoad.begin();
    }
  }

  aboutToDisappear(): void {
    this.pageLoad.dispose();
  }

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private standard(): ProfileAddedRules { return profileAddedRules(this.settings, this.profileId); }

  private rules(): AddedRule[] { return this.profileId === '' ? this.settings.rules : this.standard().rules; }

  private toast(message: ResourceStr): void {
    if (this.shown && this.foreground) {
      this.getUIContext().getPromptAction().showToast({ message: message });
    }
  }

  private async load(): Promise<void> {
    const silent = cachedAddedRules !== undefined;
    if (!silent) {
      this.loading = true;
      this.pageLoad.begin();
    }
    try {
      const settings = await readAddedRules(this.context().filesDir);
      const catalog = await readRuleSets(this.context().filesDir).catch((): undefined => undefined);
      cachedAddedRules = settings;
      this.settings = settings;
      if (catalog !== undefined) {
        cachedAddedRuleSets = catalog.items;
        this.ruleSets = catalog.items;
      } else if (cachedAddedRuleSets === undefined) {
        this.ruleSets = [];
      }
      this.refreshRows();
      this.loadFailed = false;
      this.openInitialTargetIfNeeded();
    } catch (_error) {
      if (!silent) {
        this.loadFailed = true;
      }
    } finally {
      this.loading = false;
      this.pageLoad.end(!this.loadFailed && this.visibleCount > 0, !this.reduceMotion && this.foreground);
    }
  }

  private refreshRows(animate: boolean = false): void {
    const words = this.query.trim().toLowerCase().split(/\s+/).filter((word: string): boolean => word !== '');
    const rows: AddedRuleListItem[] = [];
    for (const rule of this.rules()) {
      const label = rule.kind === 'RULE-SET' ?
        this.ruleSets.find((item: RuleSetItem): boolean => item.id === rule.payload)?.name ?? rule.payload : rule.payload;
      const text = addedRuleText(rule, label).toLowerCase();
      if (words.every((word: string): boolean => text.includes(word))) {
        rows.push(new AddedRuleListItem(rule, label));
      }
    }
    this.visibleCount = rows.length;
    this.visibleIds = rows.map((row: AddedRuleListItem): string => row.key);
    this.firstId = rows[0]?.key ?? '';
    this.lastId = rows[rows.length - 1]?.key ?? '';
    this.rows.replace(rows, animate && this.shown && this.foreground && !this.reduceMotion ?
      (apply: () => void): void => this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut }, apply) :
      undefined);
  }

  private updateSearch(value: string): void {
    this.query = value;
    this.refreshRows();
  }

  private toggleSearch(): void {
    this.searchShown = !this.searchShown;
    if (!this.searchShown) {
      this.updateSearch('');
    }
  }

  private openInitialTargetIfNeeded(): void {
    const target = this.initialTarget.trim();
    if (this.initialConsumed || target === '' || this.loading || this.loadFailed || this.saving) {
      return;
    }
    this.initialConsumed = true;
    this.editingExisting = false;
    this.editFromSource = target;
    this.draft = new AddedRuleDraft(addedRuleFromTarget(target));
    this.editIssue = '';
    this.discardRequested = false;
    this.editShown = true;
  }

  private openEdit(rule?: AddedRule): void {
    if (this.saving || this.loading || this.loadFailed) {
      return;
    }
    this.editingExisting = rule !== undefined;
    this.editFromSource = '';
    this.draft = new AddedRuleDraft(rule ?? newAddedRule('DOMAIN-SUFFIX'));
    this.editIssue = '';
    this.discardRequested = false;
    this.editShown = true;
  }

  private openRuleActions(rule: AddedRule, label: string): void {
    if (this.selecting || this.saving) {
      return;
    }
    this.actionRule = rule;
    this.actionLabel = label;
    this.actionSheetShown = true;
  }

  private async copyRuleText(text: string): Promise<void> {
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      await pasteboard.getSystemPasteboard().setData(data);
      this.toast($r('app.string.added_rules_copied'));
    } catch (_error) {
      this.toast($r('app.string.dash_copy_failed'));
    }
  }

  private async copyAllRules(): Promise<void> {
    const lines = this.rules().map((rule: AddedRule): string => {
      const label = rule.kind === 'RULE-SET' ?
        this.ruleSets.find((item: RuleSetItem): boolean => item.id === rule.payload)?.name ?? rule.payload :
        rule.payload;
      return addedRuleText(rule, label);
    });
    if (lines.length === 0) {
      return;
    }
    await this.copyRuleText(lines.join('\n'));
  }

  private async importFromClipboard(): Promise<void> {
    if (this.saving || this.loading || this.loadFailed) {
      return;
    }
    try {
      const data = await pasteboard.getSystemPasteboard().getData();
      const text = data.getPrimaryText();
      const parsed = parseAddedRuleLines(text);
      if (parsed.length === 0) {
        this.toast($r('app.string.added_rules_import_empty'));
        return;
      }
      const existing = new Set<string>(this.rules().map((item: AddedRule): string => addedRuleText(item)));
      const unique = parsed.filter((rule: AddedRule): boolean => !existing.has(addedRuleText(rule)));
      if (unique.length === 0) {
        this.toast($r('app.string.added_rules_import_duplicate'));
        return;
      }
      await this.commit(unique.concat(this.rules()));
    } catch (_error) {
      this.toast($r('app.string.added_rules_import_empty'));
    }
  }

  private moveRuleToTop(rule: AddedRule): void {
    const list = this.rules().slice();
    const index = list.findIndex((item: AddedRule): boolean => item.id === rule.id);
    if (index <= 0) {
      return;
    }
    const moved = list.splice(index, 1)[0];
    list.unshift(moved);
    this.commit(list, true);
  }

  private handleRuleAction(key: string): void {
    const rule = this.actionRule;
    const label = this.actionLabel;
    this.actionSheetShown = false;
    if (rule === undefined) {
      return;
    }
    if (key === 'edit') {
      this.openEdit(rule);
    } else if (key === 'copy') {
      this.copyRuleText(addedRuleText(rule, label));
    } else if (key === 'top') {
      this.moveRuleToTop(rule);
    } else if (key === 'delete') {
      this.commit(this.rules().filter((item: AddedRule): boolean => item.id !== rule.id));
    }
  }

  private openPresets(): void {
    if (this.saving || this.loading || this.loadFailed) {
      return;
    }
    // 打开时取一次快照；抽屉开着时列表只会被这个抽屉自己改，改完即关闭。
    this.presetExisting = this.rules().map((rule: AddedRule): string => addedRuleText(rule));
    this.presetsShown = true;
  }

  private requestCloseEditor(dismiss: () => void): void {
    if (this.saving) {
      return;
    }
    if (this.draft?.dirty() === true) {
      this.discardRequested = true;
    } else {
      dismiss();
    }
  }

  private saveDraft(): void {
    const draft = this.draft;
    if (draft === undefined) {
      return;
    }
    const rule = draft.rule();
    if (rule.kind === 'RULE-SET' && !this.ruleSets.some((item: RuleSetItem): boolean => item.id === rule.payload)) {
      this.editIssue = $r('app.string.rule_set_choose');
      return;
    }
    if (rule.customExit === true && !validExitName(rule.target)) {
      this.editIssue = $r('app.string.added_rules_exit_invalid');
      return;
    }
    if (!validAddedRule(rule)) {
      this.editIssue = $r('app.string.added_rules_invalid');
      return;
    }
    if (this.editingExisting && !draft.dirty()) {
      this.editShown = false;
      return;
    }
    const next = this.rules().slice();
    const index = next.findIndex((item: AddedRule): boolean => item.id === rule.id);
    if (index === -1) {
      if (this.editingExisting) {
        this.editIssue = $r('app.string.added_rules_conflict');
        return;
      }
      next.unshift(rule);
    } else {
      next[index] = rule;
    }
    this.commit(next);
  }

  private async commit(rules: AddedRule[], reordering: boolean = false, standard: ProfileAddedRules = this.standard()):
    Promise<void> {
    if (this.saving) {
      return;
    }
    const previous = this.settings;
    this.saving = true;
    const update: ProfileAddedRules | undefined = this.profileId === '' ? undefined : {
      profile: standard.profile, revision: standard.revision, rules: rules,
      disabled: standard.disabled, matchTarget: standard.matchTarget, exitTargets: standard.exitTargets
    };
    if (reordering) {
      this.settings = { revision: previous.revision, rules: update === undefined ? rules : previous.rules,
        profiles: previous.profiles?.map((item: ProfileAddedRules): ProfileAddedRules =>
          item.profile === update?.profile ? update : item) };
      this.refreshRows();
    }
    try {
      this.settings = await saveAddedRules(this.context(), previous, update === undefined ? rules : previous.rules, update);
      cachedAddedRules = this.settings;
      this.refreshRows(!reordering);
      this.editShown = false;
      this.presetsShown = false;
      if (this.deleteShown) {
        const remaining = new Set<string>(this.rules().map((rule: AddedRule): string => rule.id));
        this.selectedIds = this.selectedIds.filter((id: string): boolean => remaining.has(id));
        this.selecting = this.selectedIds.length > 0;
        this.deleteShown = false;
      }
      this.toast($r('app.string.added_rules_saved'));
    } catch (error) {
      this.settings = previous;
      this.refreshRows();
      const reason = (error as Error).message;
      const message = this.failureText(reason);
      if (reason === 'profile_settings_conflict') {
        await this.load();
        this.clearSelection();
        this.deleteShown = false;
      }
      if (this.editShown) {
        this.editIssue = message;
      } else {
        this.toast(message);
      }
    } finally {
      this.saving = false;
    }
  }

  private failureText(reason: string): Resource {
    switch (reason) {
      case 'profile_settings_invalid': return $r('app.string.added_rules_invalid');
      case 'profile_settings_conflict': return $r('app.string.added_rules_conflict');
      case 'profile_settings_unavailable': return $r('app.string.added_rules_unavailable');
      case 'added_rules_match_target': return $r('app.string.standard_match_target_missing');
      case 'rule_set_in_use': return $r('app.string.rule_set_choose');
      default: return $r('app.string.added_rules_save_failed');
    }
  }

  private addPresets(rules: AddedRule[]): void {
    const existing = new Set<string>(this.rules().map((item: AddedRule): string => addedRuleText(item)));
    const added = rules.filter((rule: AddedRule): boolean => !existing.has(addedRuleText(rule)));
    if (added.length === 0) {
      this.presetsShown = false;
      return;
    }
    this.commit(added.concat(this.rules()));
  }

  private clearSelection(): void {
    this.selecting = false;
    this.selectedIds = [];
  }

  private toggleRow(rule: AddedRule): void {
    if (!this.selecting) {
      this.openEdit(rule);
      return;
    }
    this.selectedIds = this.selectedIds.includes(rule.id) ?
      this.selectedIds.filter((id: string): boolean => id !== rule.id) : this.selectedIds.concat([rule.id]);
  }

  private selectVisible(): void {
    const selected = new Set<string>(this.selectedIds);
    const all = this.visibleIds.every((id: string): boolean => selected.has(id));
    for (const id of this.visibleIds) {
      if (all) { selected.delete(id); } else { selected.add(id); }
    }
    this.selectedIds = Array.from(selected);
  }

  private selectedVisible(): string[] {
    const selected = new Set<string>(this.selectedIds);
    return this.visibleIds.filter((id: string): boolean => selected.has(id));
  }

  private openDelete(): void {
    const selected = new Set<string>(this.selectedVisible());
    if (this.saving || selected.size === 0) {
      return;
    }
    // 打开时取一次快照；抽屉是模态的，开着时选择不会再变。
    const previews: RuleDeletePreview[] = [];
    for (const rule of this.rules()) {
      if (previews.length >= RULE_DELETE_PREVIEW_LIMIT) {
        break;
      }
      if (selected.has(rule.id)) {
        previews.push({
          key: rule.id, kind: rule.kind, target: rule.target, customExit: rule.customExit === true,
          payload: rule.kind === 'RULE-SET' ?
            this.ruleSets.find((item: RuleSetItem): boolean => item.id === rule.payload)?.name ?? rule.payload :
            rule.payload
        });
      }
    }
    this.deletePreviews = previews;
    this.deleteTotal = selected.size;
    this.deleteShown = true;
  }

  private deleteSelected(): void {
    const selected = new Set<string>(this.selectedVisible());
    this.commit(this.rules().filter((rule: AddedRule): boolean => !selected.has(rule.id)));
  }

  private reorder(from: number, to: number): void {
    if (this.selecting || this.query.trim() !== '' || this.saving) {
      return;
    }
    const rules = this.rules().slice();
    if (from === to || from < 0 || to < 0 || from >= rules.length || to >= rules.length) {
      return;
    }
    const moved = rules.splice(from, 1)[0];
    rules.splice(to, 0, moved);
    this.commit(rules, true);
  }

  private handleBack(): boolean {
    if (this.saving) { return true; }
    if (this.selecting) {
      this.clearSelection();
      return true;
    }
    if (this.searchShown) {
      this.toggleSearch();
      return true;
    }
    return false;
  }

  @Builder
  HeaderTitle() {
    DestinationTitle({ titleText: this.profileId === '' ? $r('app.string.added_rules_title') :
      $r('app.string.standard_rules_title') })
  }

  @Builder
  SearchHeading() {
    // 搜索圆键原地向左伸展到返回键旁，盖住标题；标题栏高度和列表都不动。
    HeaderSearch({
      title: (): void => this.HeaderTitle(),
      open: this.searchShown,
      query: this.query,
      placeholder: $r('app.string.added_rules_search_hint'),
      searchLabel: $r('app.string.diagnostics_search'),
      clearLabel: $r('app.string.header_search_clear'),
      closeLabel: $r('app.string.header_search_close'),
      leadingGap: HEADER_GAP,
      trailingGap: HEADER_GAP,
      available: !this.loading && !this.loadFailed,
      motionEnabled: !this.reduceMotion,
      onOpen: (): void => { this.searchShown = true; },
      onClose: (): void => { if (this.searchShown) { this.toggleSearch(); } },
      onQuery: (text: string): void => { this.query = text; this.refreshRows(); }
    })
  }

  @Builder
  MoreMenu() {
    Menu() {
      MenuItem({ content: $r('app.string.added_rules_presets'), startIcon: menuIcon($r('sys.symbol.square_stack_3d')) })
        .onClick((): void => this.openPresets())
      MenuItem({ content: $r('app.string.added_rules_import_clipboard'), startIcon: menuIcon($r('sys.symbol.square_and_arrow_down')) })
        .onClick((): void => { this.importFromClipboard(); })
      if (this.rules().length > 0) {
        MenuItemGroup() {
          MenuItem({ content: $r('app.string.added_rules_copy_all'), startIcon: menuIcon($r('sys.symbol.rectangle_on_rectangle')) })
            .onClick((): void => { this.copyAllRules(); })
          MenuItem({ content: $r('app.string.added_rules_select'), startIcon: menuIcon($r('sys.symbol.checkmark_circle')) })
            .onClick((): void => { this.selecting = true; })
        }
      }
    }
    .font(HEADER_MENU_FONT)
    .width(HEADER_MENU_WIDTH)
    .radius(HEADER_MENU_RADIUS)
  }

  @Builder
  HeaderMenus() {
    Row({ space: HEADER_GAP }) {
      if (this.selecting) {
        AddedRuleHeaderButton({ icon: $r('sys.symbol.xmark'), label: $r('app.string.action_cancel'),
          available: !this.saving, onPress: (): void => this.clearSelection() })
        AddedRuleHeaderButton({ icon: $r('sys.symbol.checkmark'), label: $r('app.string.added_rules_select_all'),
          available: !this.saving && this.visibleCount > 0, onPress: (): void => this.selectVisible() })
        AddedRuleHeaderButton({ icon: $r('sys.symbol.trash'), label: $r('app.string.action_delete'),
          available: !this.saving && this.selectedVisible().length > 0, onPress: (): void => this.openDelete() })
      } else {
        AddedRuleHeaderButton({ icon: $r('sys.symbol.plus'), label: $r('app.string.action_add'),
          available: !this.loading && !this.loadFailed && !this.saving, onPress: (): void => this.openEdit() })
        HeaderMoreButton({
          menu: (): void => this.MoreMenu(),
          available: !this.loading && !this.loadFailed && !this.saving
        })
      }
    }
    .height('100%')
    .alignItems(VerticalAlign.Center)
    .padding({ right: PAGE_GUTTER })
  }

  @Builder
  RuleList() {
    List() {
      LazyForEach(this.rows, (item: AddedRuleListItem) => {
        ListItem() {
          AddedRuleRow({
            rule: item.rule, payloadLabel: item.label, first: item.key === this.firstId, last: item.key === this.lastId,
            selecting: this.selecting, selected: this.selectedIds.includes(item.key),
            onTap: (): void => this.toggleRow(item.rule),
            onLongPress: (): void => this.openRuleActions(item.rule, item.label)
          })
        }
      }, (item: AddedRuleListItem): string => item.key)
        .onMove(!this.selecting && !this.saving && this.query.trim() === '' ?
          (from: number, to: number): void => this.reorder(from, to) : undefined)
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .cachedCount(2, true)
    .clipContent(ContentClipMode.SAFE_AREA)
    .contentStartOffset(12)
    .contentEndOffset(24)
    .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER })
  }

  @Builder
  RuleActionSheet() {
    if (this.actionRule !== undefined) {
      ObjectActionSheet({
        header: {
          badgeText: ruleBadgeText(this.actionRule.kind),
          badgeTint: 'brand',
          title: this.actionLabel,
          subtitle: `${this.actionRule.kind} → ${this.actionRule.target === 'MATCH' ? 'MATCH-TARGET' : this.actionRule.target}`
        } as SheetObjectHeader,
        actions: [
          { key: 'edit', label: $r('app.string.action_edit'), icon: $r('sys.symbol.square_and_pencil') },
          { key: 'copy', label: $r('app.string.added_rules_copy_one'), icon: $r('sys.symbol.rectangle_on_rectangle') },
          { key: 'top', label: $r('app.string.added_rules_move_top'), icon: $r('sys.symbol.arrow_up') }
        ] as SheetActionItem[],
        dangerActions: [
          { key: 'delete', label: $r('app.string.action_delete'), icon: $r('sys.symbol.trash'), danger: true }
        ] as SheetActionItem[],
        onAction: (key: string): void => this.handleRuleAction(key)
      })
    }
  }

  @Builder
  DeleteSheet() {
    AddedRuleDeleteSheet({
      previews: this.deletePreviews, total: this.deleteTotal, saving: this.saving, motion: !this.reduceMotion,
      onConfirm: (): void => this.deleteSelected(),
      onCancel: (): void => { if (!this.saving) { this.deleteShown = false; } }
    })
  }

  @Builder
  EditorSheet() {
    if (this.draft !== undefined) {
      AddedRuleEditor({
        draft: this.draft, editing: this.editingExisting, saving: this.saving, issue: this.editIssue,
        discardRequested: this.discardRequested, ruleSets: this.ruleSets, motion: !this.reduceMotion,
        fromSource: this.editFromSource,
        knownExits: namedExits(this.settings.rules.concat(this.standard().rules)),
        onSave: (): void => this.saveDraft(), onChange: (): void => { this.editIssue = ''; },
        onCancel: (): void => this.requestCloseEditor((): void => { this.editShown = false; }),
        onResume: (): void => { this.discardRequested = false; },
        onDiscard: (): void => { this.editShown = false; }
      })
    }
  }

  @Builder
  PresetsSheet() {
    AddedRulePresets({ saving: this.saving, existing: this.presetExisting, motion: !this.reduceMotion,
      onAdd: (rules: AddedRule[]): void => this.addPresets(rules),
      onClose: (): void => { if (!this.saving) { this.presetsShown = false; } } })
  }

  @Builder
  FilterControls() {
    if (this.profileId !== '' && !this.pageLoad.holding && !this.loadFailed) {
      ProfileRuleOptions({ standard: this.standard(), globals: this.settings.rules,
        ruleSets: this.ruleSets, saving: this.saving, onGlobalRules: (): void => this.onGlobalRules(),
        onChange: (next: ProfileAddedRules): void => { this.commit(next.rules, false, next); } })
        .margin({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 12 })
    }
  }

  @Builder
  Content() {
    ScrollControls({ controls: (): void => this.FilterControls() }) {
      // 整页加载和空列表在同一个分支：读完为空时同一只浣熊原地扒住文件夹，按钮随后浮现。
      if (this.pageLoad.holding || (!this.loadFailed && this.visibleCount === 0)) {
        AddedRulesEmpty({
          kind: this.pageLoad.holding ? this.pageLoad.kind : this.query.trim() === '' ? 'empty' : 'noMatch',
          motion: !this.reduceMotion && this.foreground, available: !this.saving,
          onAdd: (): void => this.openEdit(), onPresets: (): void => this.openPresets()
        })
        .layoutWeight(1)
      } else if (this.loadFailed) {
        AddedRulesEmpty({
          kind: 'failed', motion: !this.reduceMotion && this.foreground, available: !this.saving,
          onRetry: (): void => { this.load(); }
        })
        .layoutWeight(1)
      } else {
        this.RuleList()
      }
    }
  }

  build() {
    ScrollDestination({
      heading: (): void => this.SearchHeading(),
      actions: (): void => this.HeaderMenus(),
      pageShown: (): void => { this.shown = true; if (!this.saving) { this.load(); } },
      pageHidden: (): void => { this.shown = false; },
      handleBack: (): boolean => this.handleBack()
    }) {
      Stack() {
        this.Content()
        Column()
          // 规则编辑采用底部全屏大抽屉，预设列表同样用大尺寸；删除与对象动作表随内容自适应。
          .bindSheet($$this.editShown, this.EditorSheet, adaptiveSheet({
            scrollSizeMode: ScrollSizeMode.CONTINUOUS,
            height: SheetSize.LARGE,
            keyboardAvoidMode: SheetKeyboardAvoidMode.TRANSLATE_AND_RESIZE,
            systemMaterial: this.appStyle.sheetMaterial(), showClose: false,
            onWillDismiss: (action: DismissSheetAction): void =>
              this.requestCloseEditor((): void => action.dismiss())
          }))
        Column()
          .bindSheet($$this.actionSheetShown, this.RuleActionSheet, adaptiveSheet({
            scrollSizeMode: ScrollSizeMode.CONTINUOUS,
            height: SheetSize.FIT_CONTENT,
            systemMaterial: this.appStyle.sheetMaterial(), showClose: false,
            backgroundColor: this.appStyle.palette.pageBackground
          }))
        Column()
          .bindSheet($$this.presetsShown, this.PresetsSheet, adaptiveSheet({
            scrollSizeMode: ScrollSizeMode.CONTINUOUS,
            height: SheetSize.LARGE,
            systemMaterial: this.appStyle.sheetMaterial(), showClose: false,
            onWillDismiss: (action: DismissSheetAction): void => { if (!this.saving) { action.dismiss(); } }
          }))
        Column()
          .bindSheet($$this.deleteShown, this.DeleteSheet, adaptiveSheet({
            scrollSizeMode: ScrollSizeMode.CONTINUOUS,
            height: SheetSize.FIT_CONTENT,
            systemMaterial: this.appStyle.sheetMaterial(), showClose: false,
            onWillDismiss: (action: DismissSheetAction): void => { if (!this.saving) { action.dismiss(); } }
          }))
      }
      .width('100%').height('100%')
    }
  }
}

@ComponentV2
struct AddedRuleHeaderButton {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require icon: Resource;
  @Param @Require label: Resource;
  @Param available: boolean = true;
  @Event onPress: () => void = (): void => {};

  build() {
    Button({ type: ButtonType.Circle }) {
      SymbolIcon({ symbol: this.icon, iconSize: HEADER_ICON_SIZE, iconColor: $r('sys.color.font_primary') })
    }
    .attributeModifier(HEADER_ACTION)
    .systemMaterial(this.appStyle.headerMaterial())
    .accessibilityText(this.label)
    .enabled(this.available)
    .onClick((): void => this.onPress())
  }
}

@ComponentV2
@ReusableV2
struct AddedRuleRow {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require rule: AddedRule;
  @Param payloadLabel: string = '';
  @Param first: boolean = false;
  @Param last: boolean = false;
  @Param selecting: boolean = false;
  @Param selected: boolean = false;
  @Event onTap: () => void = () => {};
  @Event onLongPress: () => void = () => {};

  private targetColor(): ResourceColor {
    if (this.rule.target === 'DIRECT' || this.rule.target === 'COMPATIBLE') {
      return $r('app.color.success_foreground');
    }
    if (this.rule.target.startsWith('REJECT')) {
      return $r('app.color.status_error');
    }
    return this.appStyle.palette.brand;
  }

  private targetBg(): ResourceColor {
    if (this.rule.target === 'DIRECT' || this.rule.target === 'COMPATIBLE') {
      return $r('app.color.success_soft');
    }
    if (this.rule.target.startsWith('REJECT')) {
      return $r('app.color.error_soft');
    }
    return this.appStyle.palette.brandSoft;
  }

  build() {
    Column() {
      Row({ space: 12 }) {
        if (this.selecting) {
          SymbolIcon({ symbol: this.selected ? $r('sys.symbol.checkmark') : $r('sys.symbol.circle'), iconSize: 18, iconColor: this.selected ? this.appStyle.palette.brand : $r('sys.color.font_tertiary') })
            .width(24)
        } else {
          Stack() {
            Text(ruleBadgeText(this.rule.kind))
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(11)
              .fontWeight(600)
              .fontColor(this.appStyle.palette.brand)
              .maxLines(1)
          }
          .width(40)
          .height(40)
          .borderRadius(12)
          .backgroundColor(this.appStyle.palette.brandSoft)
          .flexShrink(0)
        }
        Column({ space: 2 }) {
          Text(this.payloadLabel)
            .fontFamily('monospace')
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.rule.kind)
            .fontFamily('monospace')
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        Text(this.rule.target === 'MATCH' ? 'MATCH-TARGET' : this.rule.target)
          .fontFamily('monospace')
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.targetColor())
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .borderRadius(8)
          .backgroundColor(this.targetBg())
          .constraintSize({ maxWidth: '42%' })
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .constraintSize({ minHeight: 62 })
      .padding({ left: 14, right: 14, top: 9, bottom: 9 })
      .alignItems(VerticalAlign.Center)
      if (!this.last) {
        Divider().color(this.appStyle.palette.divider).margin({ left: 66, right: 16 })
      }
    }
    .width('100%')
    .borderRadius({ topLeft: this.first ? 20 : 0, topRight: this.first ? 20 : 0,
      bottomLeft: this.last ? 20 : 0, bottomRight: this.last ? 20 : 0 })
    .backgroundColor(this.selected ? this.appStyle.palette.tileBackground : this.appStyle.palette.cardBackground)
    .accessibilitySelected(this.selected)
    .onClick((): void => this.onTap())
    .gesture(LongPressGesture().onAction((): void => { this.onLongPress(); }))
  }
}
