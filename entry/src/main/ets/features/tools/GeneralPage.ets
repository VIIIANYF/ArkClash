import { adaptiveSheet } from '../../components/WindowInsets';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { AppUpdateState, appUpdateState } from '../../client/AppUpdate';
import { getAllowLan } from '../../client/Controller';
import { cloneGeneralSettings, GeneralSettingsState, generalSettingsState } from '../../client/GeneralSettings';
import { Connection, connection } from '../../client/Connection';
import { appAppearance, AppearanceState } from '../../components/AppearanceState';
import { DelayedBusy } from '../../components/DelayedBusy';
import { DestinationTitle } from '../../components/DestinationTitle';
import { ScrollDestination } from '../../components/ScrollDestination';
import { ListRow } from '../../components/ListRow';
import { ValueDropdownOption, ValueDropdownRow } from '../../components/ValueDropdown';
import { uiResourceText } from '../../components/ResourceText';
import { SheetTitleBar } from '../../components/SheetParts';
import { PAGE_GUTTER } from '../../components/Theme';
import {
  compactGeneralCoreOverrides, DEFAULT_GENERAL_TEST_URL, defaultGeneralPorts, GeneralCoreOverrides,
  GeneralGeodataLoader, GeneralPorts, GeneralSettings, GENERAL_GEODATA_LOADERS, GENERAL_LEVELS, GENERAL_TIMEOUTS,
  GENERAL_USER_AGENT_LIMIT, validGeneralTestUrl, validGeneralUserAgent, DEFAULT_CONTROLLER_ADDRESS
} from '../../shared/GeneralSettings';
import { USER_AGENT } from '../../shared/profiles/Download';
import { SettingsSection } from './SettingsSection';
import { logLevelLabel } from './LogLabels';
import { SymbolIcon } from '../../components/SymbolIcon';

type GeneralEditor =
  'ports' | 'authentication' | 'controller' | 'userAgent' | 'hosts' | 'level' | 'timeout' | 'testUrl' | 'geodataLoader';
type GeneralToggle = 'capture' | 'closeConnections' | 'appendSystemDns';
type CoreOverrideKey = 'testUrl' | 'unifiedDelay' | 'tcpConcurrent' | 'ipv6' | 'geodataLoader';

const PORT_LABELS: string[] = ['Mixed', 'HTTP', 'SOCKS', 'Redir', 'TProxy'];
const CORE_OVERRIDE_KEYS: CoreOverrideKey[] = ['testUrl', 'unifiedDelay', 'tcpConcurrent', 'ipv6', 'geodataLoader'];
const SHEET_NESTED_SCROLL: NestedScrollOptions = {
  scrollForward: NestedScrollMode.PARENT_FIRST,
  scrollBackward: NestedScrollMode.SELF_FIRST
};

function coreOverrideYamlKey(key: CoreOverrideKey): string {
  switch (key) {
    case 'testUrl': return 'test-url';
    case 'unifiedDelay': return 'unified-delay';
    case 'tcpConcurrent': return 'tcp-concurrent';
    case 'ipv6': return 'ipv6';
    case 'geodataLoader': return 'geodata-loader';
  }
}

function generatedCredential(length: number): string {
  return util.generateRandomUUID(true).replace(new RegExp('-', 'g'), '').slice(0, length);
}

function formatPorts(ports: GeneralPorts): string[] {
  return [ports.mixed.toString(), ports.http.toString(), ports.socks.toString(), ports.redir.toString(),
    ports.tproxy.toString()];
}

function parseHostRows(raw: string): Record<string, string[]> {
  const hosts: Record<string, string[]> = {};
  for (const row of raw.split('\n')) {
    if (row.trim() === '') { continue; }
    const fields = row.trim().split(new RegExp('[\\s,]+'));
    const domain = fields[0].toLowerCase();
    if (fields.length < 2 || domain === '__proto__' || Object.keys(hosts).includes(domain)) {
      throw new Error('general_settings_invalid');
    }
    hosts[domain] = fields.slice(1);
  }
  return hosts;
}

function cloneCoreOverrides(source: GeneralCoreOverrides | undefined): GeneralCoreOverrides {
  const copy: GeneralCoreOverrides = {};
  if (source === undefined) {
    return copy;
  }
  if (source.testUrl !== undefined) { copy.testUrl = source.testUrl; }
  if (source.unifiedDelay !== undefined) { copy.unifiedDelay = source.unifiedDelay; }
  if (source.tcpConcurrent !== undefined) { copy.tcpConcurrent = source.tcpConcurrent; }
  if (source.ipv6 !== undefined) { copy.ipv6 = source.ipv6; }
  if (source.geodataLoader !== undefined) { copy.geodataLoader = source.geodataLoader; }
  return copy;
}

function geodataLoaderLabel(loader: string): Resource {
  return loader === 'standard' ? $r('app.string.general_core_geodata_standard') :
    $r('app.string.general_core_geodata_memconservative');
}

const LOG_LEVEL_OPTIONS: ValueDropdownOption[] = GENERAL_LEVELS.map((level: string): ValueDropdownOption => ({
  key: level,
  label: logLevelLabel(level)
}));

const TIMEOUT_OPTIONS: ValueDropdownOption[] = GENERAL_TIMEOUTS.map((ms: number): ValueDropdownOption => ({
  key: ms.toString(),
  label: $r('app.string.proxy_delay_ms', ms)
}));

const GEODATA_LOADER_OPTIONS: ValueDropdownOption[] =
  GENERAL_GEODATA_LOADERS.map((loader: string): ValueDropdownOption => ({
    key: loader,
    label: geodataLoaderLabel(loader)
  }));

@ComponentV2
export struct GeneralPage {
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private settings: GeneralSettingsState = generalSettingsState;
  @Local private updates: AppUpdateState = appUpdateState;
  @Local private conn: Connection = connection;
  @Local private isSaving: boolean = false;
  @Local private savingKey: string = '';
  @Local private pendingSwitchKey: string = '';
  @Local private pendingSwitchValue: boolean = false;
  @Local private loadFailed: boolean = false;
  @Local private editing: boolean = false;
  @Local private editor: GeneralEditor = 'ports';
  @Local private corePickerOpen: boolean = false;
  @Local private editedPorts: string[] = formatPorts(defaultGeneralPorts());
  @Local private authEnabled: boolean = false;
  @Local private username: string = '';
  @Local private password: string = '';
  @Local private panelEnabled: boolean = false;
  @Local private editorText: string = '';
  @Local private editorError: ResourceStr = '';
  @Local private userAgents: string[] = [];
  @Local private activeAgent: string = '';
  @Local private agentEditorOpen: boolean = false;
  @Local private editedAgent: string = '';
  @Local private effectiveAllowLan: boolean = false;
  @Local private allowLanSaving: boolean = false;
  private editorRevision: string = '';
  private pendingCoreEditor?: 'testUrl' | 'geodataLoader';
  private allowLanGeneration: number = 0;
  private mounted: boolean = false;
  private savingIndicator: DelayedBusy = new DelayedBusy();

  private context(): common.UIAbilityContext { return this.getUIContext().getHostContext() as common.UIAbilityContext; }

  aboutToAppear(): void {
    this.mounted = true;
    this.load();
    this.syncAllowLan();
  }

  aboutToDisappear(): void {
    this.mounted = false;
    this.allowLanGeneration++;
    this.savingIndicator.reset();
  }

  @Monitor('isSaving')
  onSavingChange(): void {
    this.savingIndicator.sync(this.isSaving);
  }

  @Monitor('conn.coreReady', 'conn.configRevision', 'conn.allowLan')
  syncAllowLan(): void {
    const generation = ++this.allowLanGeneration;
    if (this.conn.allowLan !== undefined) {
      this.effectiveAllowLan = this.conn.allowLan;
      return;
    }
    if (!this.conn.coreReady) {
      this.effectiveAllowLan = false;
      return;
    }
    getAllowLan(this.context().filesDir).then((allow: boolean): void => {
      if (this.mounted && generation === this.allowLanGeneration && this.conn.allowLan === undefined) {
        this.effectiveAllowLan = allow;
      }
    }).catch((): void => {});
  }

  private desiredAllowLan(): boolean {
    return this.conn.allowLan ?? this.effectiveAllowLan;
  }

  private async toggleAllowLan(isOn: boolean): Promise<void> {
    if (this.allowLanSaving || isOn === this.desiredAllowLan()) {
      return;
    }
    const previous = this.effectiveAllowLan;
    this.allowLanSaving = true;
    this.effectiveAllowLan = isOn;
    try {
      await this.conn.changeAllowLan(isOn);
      if (this.conn.coreReady) {
        const effective = await getAllowLan(this.context().filesDir);
        this.effectiveAllowLan = effective;
        if (effective !== isOn) {
          throw new Error('allow_lan_not_applied');
        }
      }
    } catch (_error) {
      this.effectiveAllowLan = previous;
      if (this.mounted) {
        this.getUIContext().getPromptAction().showToast({ message: $r('app.string.dash_lan_failed') });
      }
    } finally {
      this.allowLanSaving = false;
    }
  }

  private async load(): Promise<void> {
    try {
      await this.settings.load(this.context());
      this.loadFailed = false;
    } catch (_error) { this.loadFailed = true; }
  }

  private draft(): GeneralSettings {
    return cloneGeneralSettings(this.settings.saved);
  }

  private hasCoreOverride(key: CoreOverrideKey): boolean {
    const overrides = this.settings.saved.coreOverrides;
    if (overrides === undefined) {
      return false;
    }
    switch (key) {
      case 'testUrl': return overrides.testUrl !== undefined;
      case 'unifiedDelay': return overrides.unifiedDelay !== undefined;
      case 'tcpConcurrent': return overrides.tcpConcurrent !== undefined;
      case 'ipv6': return overrides.ipv6 !== undefined;
      case 'geodataLoader': return overrides.geodataLoader !== undefined;
    }
  }

  private addedCoreOverrides(): CoreOverrideKey[] {
    return CORE_OVERRIDE_KEYS.filter((key: CoreOverrideKey): boolean => this.hasCoreOverride(key));
  }

  private availableCoreOverrides(): CoreOverrideKey[] {
    return CORE_OVERRIDE_KEYS.filter((key: CoreOverrideKey): boolean => !this.hasCoreOverride(key));
  }

  private coreOverrideLabel(key: CoreOverrideKey): Resource {
    switch (key) {
      case 'testUrl': return $r('app.string.general_core_test_url');
      case 'unifiedDelay': return $r('app.string.general_core_unified_delay');
      case 'tcpConcurrent': return $r('app.string.general_core_tcp_concurrent');
      case 'ipv6': return $r('app.string.general_core_ipv6');
      case 'geodataLoader': return $r('app.string.general_core_geodata_loader');
    }
  }

  private coreOverrideChecked(key: CoreOverrideKey): boolean {
    const overrides = this.settings.saved.coreOverrides;
    switch (key) {
      case 'unifiedDelay': return overrides?.unifiedDelay === true;
      case 'tcpConcurrent': return overrides?.tcpConcurrent === true;
      case 'ipv6': return overrides?.ipv6 === true;
      default: return false;
    }
  }

  private coreSectionFooter(): ResourceStr {
    if (this.hasCoreOverride('ipv6')) {
      return `${uiResourceText(this.getUIContext(), $r('app.string.general_core_override_desc'))}\n` +
        uiResourceText(this.getUIContext(), $r('app.string.general_core_ipv6_hint'));
    }
    return $r('app.string.general_core_override_desc');
  }

  private errorLabel(error: Error): Resource {
    const message = error.message;
    if (message.includes('general_settings_port_busy')) { return $r('app.string.general_port_busy'); }
    if (message.includes('general_settings_controller_busy')) { return $r('app.string.general_controller_busy'); }
    if (message.includes('general_settings_unavailable')) { return $r('app.string.general_unavailable'); }
    if (message.includes('general_settings_io')) { return $r('app.string.general_storage_failed'); }
    if (message.includes('general_settings_invalid')) { return $r('app.string.general_invalid'); }
    if (message.includes('general_settings_conflict')) { return $r('app.string.general_conflict'); }
    return $r('app.string.general_save_failed');
  }

  private switchChecked(key: string, savedValue: boolean): boolean {
    return this.pendingSwitchKey === key ? this.pendingSwitchValue : savedValue;
  }

  private async save(draft: GeneralSettings, inEditor: boolean = false, opKey: string = ''): Promise<void> {
    if (this.isSaving) { return; }
    this.isSaving = true;
    this.savingKey = opKey;
    this.editorError = '';
    try {
      await this.settings.save(this.context(), draft);
      if (inEditor) { this.closeEditor(); }
      if (this.availableCoreOverrides().length === 0) {
        this.corePickerOpen = false;
      }
    } catch (error) {
      const label = this.errorLabel(error as Error);
      if (inEditor) { this.editorError = label; }
      else if (this.mounted) { this.getUIContext().getPromptAction().showToast({ message: label }); }
      if ((error as Error).message.includes('general_settings_conflict')) { this.load(); }
    } finally {
      this.isSaving = false;
      this.savingKey = '';
      this.pendingSwitchKey = '';
    }
  }

  private openEditor(editor: GeneralEditor): void {
    if (this.isSaving) { return; }
    const saved = this.settings.saved;
    this.editor = editor;
    this.editorRevision = saved.revision;
    this.editorError = '';
    switch (editor) {
      case 'ports':
        this.editedPorts = formatPorts(saved.ports ?? defaultGeneralPorts());
        break;
      case 'authentication':
        this.authEnabled = saved.authentication?.enabled ?? false;
        this.username = saved.authentication?.username ?? '';
        this.password = saved.authentication?.password ?? '';
        break;
      case 'controller':
        this.panelEnabled = saved.controllerSecret !== '';
        this.editorText = saved.controllerSecret;
        break;
      case 'userAgent':
        this.activeAgent = saved.userAgent;
        this.userAgents = Array.from(new Set<string>((saved.userAgents ?? []).concat(
          saved.userAgent === '' ? [] : [saved.userAgent])));
        break;
      case 'hosts':
        const hosts = saved.hosts;
        this.editorText = hosts === null ? '' :
          Object.keys(hosts).map((domain: string): string => `${domain} ${hosts[domain].join(' ')}`).join('\n');
        break;
      case 'testUrl':
        this.editorText = saved.coreOverrides?.testUrl ?? DEFAULT_GENERAL_TEST_URL;
        break;
      case 'geodataLoader':
        this.editorText = saved.coreOverrides?.geodataLoader ?? 'memconservative';
        break;
    }
    this.editing = true;
  }

  private closeEditor(): void {
    this.editing = false;
    this.password = '';
    this.username = '';
    this.editorText = '';
    this.agentEditorOpen = false;
  }

  private addCoreOverride(key: CoreOverrideKey): void {
    if (this.isSaving) { return; }
    if (key === 'testUrl' || key === 'geodataLoader') {
      // 下一层编辑 Sheet 需等当前选择 Sheet 消失后再打开（docs/agents/ui.md）。
      this.pendingCoreEditor = key;
      this.corePickerOpen = false;
      return;
    }
    const draft = this.draft();
    const overrides = cloneCoreOverrides(draft.coreOverrides);
    switch (key) {
      case 'unifiedDelay': overrides.unifiedDelay = true; break;
      case 'tcpConcurrent': overrides.tcpConcurrent = true; break;
      case 'ipv6': overrides.ipv6 = false; break;
    }
    draft.coreOverrides = compactGeneralCoreOverrides(overrides);
    this.save(draft, false, `add:${key}`);
  }

  private openPendingCoreEditor(): void {
    const pending = this.pendingCoreEditor;
    this.pendingCoreEditor = undefined;
    if (pending !== undefined && this.mounted) {
      this.openEditor(pending);
    }
  }

  private removeCoreOverride(key: CoreOverrideKey): void {
    if (this.isSaving) { return; }
    const draft = this.draft();
    const overrides = cloneCoreOverrides(draft.coreOverrides);
    switch (key) {
      case 'testUrl': overrides.testUrl = undefined; break;
      case 'unifiedDelay': overrides.unifiedDelay = undefined; break;
      case 'tcpConcurrent': overrides.tcpConcurrent = undefined; break;
      case 'ipv6': overrides.ipv6 = undefined; break;
      case 'geodataLoader': overrides.geodataLoader = undefined; break;
    }
    draft.coreOverrides = compactGeneralCoreOverrides(overrides);
    this.save(draft, false, `remove:${key}`);
  }

  private setCoreToggle(key: CoreOverrideKey, isOn: boolean): void {
    if (this.isSaving || !this.hasCoreOverride(key) || this.coreOverrideChecked(key) === isOn) {
      return;
    }
    const opKey = `core:${key}`;
    this.pendingSwitchKey = opKey;
    this.pendingSwitchValue = isOn;
    const draft = this.draft();
    const overrides = cloneCoreOverrides(draft.coreOverrides);
    switch (key) {
      case 'unifiedDelay': overrides.unifiedDelay = isOn; break;
      case 'tcpConcurrent': overrides.tcpConcurrent = isOn; break;
      case 'ipv6': overrides.ipv6 = isOn; break;
    }
    draft.coreOverrides = compactGeneralCoreOverrides(overrides);
    this.save(draft, false, opKey);
  }

  private selectGeodataLoader(loader: GeneralGeodataLoader, fromSheet: boolean = true): void {
    if (this.isSaving) { return; }
    const draft = this.draft();
    if (fromSheet) {
      draft.revision = this.editorRevision;
    }
    if (draft.coreOverrides?.geodataLoader === loader) {
      if (fromSheet) { this.closeEditor(); }
      return;
    }
    const overrides = cloneCoreOverrides(draft.coreOverrides);
    overrides.geodataLoader = loader;
    draft.coreOverrides = compactGeneralCoreOverrides(overrides);
    this.save(draft, fromSheet, `choice:geodataLoader`);
  }

  private saveEditor(inheritPorts: boolean = false): void {
    if (this.isSaving) { return; }
    const draft = this.draft();
    draft.revision = this.editorRevision;
    try {
      switch (this.editor) {
        case 'ports':
          if (inheritPorts) {
            draft.ports = undefined;
            break;
          }
          const ports = this.editedPorts.map((input: string): number =>
            new RegExp('^[0-9]{1,5}$').test(input) ? Number(input) : -1);
          draft.ports = { mixed: ports[0], http: ports[1], socks: ports[2], redir: ports[3], tproxy: ports[4] };
          break;
        case 'authentication':
          draft.authentication = { enabled: this.authEnabled, username: this.username.trim(), password: this.password };
          break;
        case 'controller':
          if (this.panelEnabled && this.editorText.trim() === '') { throw new Error('general_settings_invalid'); }
          draft.controllerSecret = this.panelEnabled ? this.editorText.trim() : '';
          break;
        case 'userAgent':
          draft.userAgent = this.activeAgent;
          draft.userAgents = this.userAgents;
          break;
        case 'hosts':
          const hosts = parseHostRows(this.editorText);
          draft.hosts = Object.keys(hosts).length > 0 ? hosts : null;
          break;
        case 'testUrl':
          const target = this.editorText.trim();
          if (!validGeneralTestUrl(target)) { throw new Error('general_settings_invalid'); }
          const overrides = cloneCoreOverrides(draft.coreOverrides);
          overrides.testUrl = target;
          draft.coreOverrides = compactGeneralCoreOverrides(overrides);
          break;
      }
      this.save(draft, true, inheritPorts ? 'editor:inherit' : 'editor:save');
    } catch (error) {
      this.editorError = this.errorLabel(error as Error);
    }
  }

  private editAgent(agent: string): void {
    this.editedAgent = agent;
    this.editorText = agent;
    this.editorError = '';
    this.agentEditorOpen = true;
  }

  private closeAgentEditor(): void {
    this.agentEditorOpen = false;
    this.editorError = '';
  }

  private applyAgent(): void {
    const next = this.editorText.trim();
    if (next === '' || !validGeneralUserAgent(next) ||
      (next !== this.editedAgent && this.userAgents.includes(next))) {
      this.editorError = $r('app.string.general_ua_preset_invalid');
      return;
    }
    this.userAgents = this.editedAgent === '' ? this.userAgents.concat(next) :
      this.userAgents.map((agent: string): string => agent === this.editedAgent ? next : agent);
    if (this.editedAgent !== '' && this.activeAgent === this.editedAgent) { this.activeAgent = next; }
    this.closeAgentEditor();
  }

  private deleteAgent(): void {
    this.userAgents = this.userAgents.filter((agent: string): boolean => agent !== this.editedAgent);
    if (this.activeAgent === this.editedAgent) { this.activeAgent = ''; }
    this.closeAgentEditor();
  }

  private setSwitch(kind: GeneralToggle, isOn: boolean): void {
    if (this.isSaving) { return; }
    const draft = this.draft();
    switch (kind) {
      case 'capture':
        if (draft.captureLogs === isOn) { return; }
        draft.captureLogs = isOn;
        break;
      case 'closeConnections':
        if ((draft.closeConnections ?? true) === isOn) { return; }
        draft.closeConnections = isOn;
        break;
      case 'appendSystemDns':
        if ((draft.appendSystemDns ?? false) === isOn) { return; }
        draft.appendSystemDns = isOn;
        break;
    }
    const opKey = `switch:${kind}`;
    this.pendingSwitchKey = opKey;
    this.pendingSwitchValue = isOn;
    this.save(draft, false, opKey);
  }

  private selectLevel(level: string, fromSheet: boolean = true): void {
    if (this.isSaving) { return; }
    const draft = this.draft();
    if (draft.logLevel === level) { if (fromSheet) { this.closeEditor(); } return; }
    draft.logLevel = level;
    this.save(draft, fromSheet, 'choice:level');
  }

  private selectTimeout(ms: number, fromSheet: boolean = true): void {
    if (this.isSaving) { return; }
    const draft = this.draft();
    if (draft.delayTimeout === ms) { if (fromSheet) { this.closeEditor(); } return; }
    draft.delayTimeout = ms;
    this.save(draft, fromSheet, 'choice:timeout');
  }

  // 外部控制器实际地址：内核在线时取运行快照，离线且从配置读取时还不知道地址。
  private controllerAddressText(): ResourceStr {
    if (this.conn.coreReady && this.conn.panelAddress !== '') {
      return this.conn.panelAddress;
    }
    return this.settings.saved.controllerFromProfile === true ?
      $r('app.string.kernel_controller_read_on_connect') : DEFAULT_CONTROLLER_ADDRESS;
  }

  private hostCount(): string {
    const hosts = this.settings.saved.hosts;
    return hosts === null ? '0' : Object.keys(hosts).length.toString();
  }

  private editorTitle(): Resource {
    switch (this.editor) {
      case 'ports': return $r('app.string.general_ports');
      case 'authentication': return $r('app.string.general_auth');
      case 'controller': return $r('app.string.general_controller');
      case 'userAgent': return $r('app.string.general_ua');
      case 'hosts': return $r('app.string.general_hosts');
      case 'level': return $r('app.string.general_log_level');
      case 'timeout': return $r('app.string.general_delay_timeout');
      case 'testUrl': return $r('app.string.general_core_test_url');
      case 'geodataLoader': return $r('app.string.general_core_geodata_loader');
    }
  }

  @Builder
  Header() { DestinationTitle({ titleText: $r('app.string.tools_general') }) }

  @Builder
  Rule(left: number = 16) { Divider().color(this.appStyle.palette.divider).margin({ left: left, right: 16 }) }

  @Builder
  Inbounds() {
    ListRow({ title: $r('app.string.general_ports'),
      value: this.settings.saved.ports === undefined ? $r('app.string.general_inherit') :
        this.settings.saved.ports.mixed.toString(), onTap: (): void => this.openEditor('ports') })
    this.Rule()
    GeneralSwitchRow({ label: $r('app.string.lan_proxy'),
      checked: this.desiredAllowLan(), interactive: !this.allowLanSaving, busy: this.allowLanSaving,
      onToggle: (isOn: boolean): void => { this.toggleAllowLan(isOn); } })
    this.Rule()
    ListRow({ title: $r('app.string.general_auth'),
      value: this.settings.saved.authentication === undefined ? $r('app.string.general_inherit') :
        this.settings.saved.authentication.enabled ? $r('app.string.general_on') : $r('app.string.general_off'),
      onTap: (): void => this.openEditor('authentication') })
    this.Rule()
    ListRow({ title: $r('app.string.general_controller'),
      value: this.settings.saved.controllerSecret === '' ? $r('app.string.general_off') :
        this.conn.coreReady && !this.conn.panelOpen ? $r('app.string.general_controller_pending') : this.controllerAddressText(),
      onTap: (): void => this.openEditor('controller') })
  }

  @Builder
  Connections() {
    ValueDropdownRow({
      title: $r('app.string.general_delay_timeout'),
      options: TIMEOUT_OPTIONS,
      selectedKey: this.settings.saved.delayTimeout.toString(),
      busy: this.savingKey === 'choice:timeout',
      onSelect: (key: string): void => this.selectTimeout(Number(key), false)
    })
    this.Rule()
    GeneralSwitchRow({ label: $r('app.string.general_close_connections'),
      checked: this.switchChecked('switch:closeConnections', this.settings.saved.closeConnections ?? true),
      interactive: !this.isSaving, busy: this.savingKey === 'switch:closeConnections',
      onToggle: (isOn: boolean): void => this.setSwitch('closeConnections', isOn) })
  }

  @Builder
  CoreOverrideRow(key: CoreOverrideKey) {
    Row() {
      Button({ type: ButtonType.Circle }) {
        if (this.savingIndicator.visible && this.savingKey === `remove:${key}`) {
          LoadingProgress().width(18).height(18).color($r('app.color.status_error'))
        } else {
          SymbolIcon({ symbol: $r('sys.symbol.minus'), iconSize: 16, iconColor: $r('app.color.status_error') })
        }
      }
      .width(40)
      .height(40)
      .buttonStyle(ButtonStyleMode.NORMAL)
      .accessibilityText($r('app.string.general_core_override_remove'))
      .hitTestBehavior(this.isSaving ? HitTestMode.None : HitTestMode.Default)
      .onClick((): void => this.removeCoreOverride(key))
      if (key === 'testUrl') {
        ListRow({ title: this.coreOverrideLabel(key),
          value: this.settings.saved.coreOverrides?.testUrl ?? DEFAULT_GENERAL_TEST_URL,
          onTap: (): void => this.openEditor('testUrl') })
          .layoutWeight(1)
      } else if (key === 'geodataLoader') {
        ValueDropdownRow({
          title: this.coreOverrideLabel(key),
          options: GEODATA_LOADER_OPTIONS,
          selectedKey: this.settings.saved.coreOverrides?.geodataLoader ?? 'memconservative',
          busy: this.savingKey === 'choice:geodataLoader',
          onSelect: (val: string): void => this.selectGeodataLoader(val as GeneralGeodataLoader, false)
        })
          .layoutWeight(1)
      } else {
        Text(this.coreOverrideLabel(key))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(16)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)
          .padding({ left: 12 })
        if (this.savingIndicator.visible && this.savingKey === `core:${key}`) {
          LoadingProgress()
            .width(20)
            .height(20)
            .color(this.appStyle.palette.brand)
            .margin({ right: 8 })
        }
        Toggle({ type: ToggleType.Switch, isOn: this.switchChecked(`core:${key}`, this.coreOverrideChecked(key)) })
          .accessibilityText(uiResourceText(this.getUIContext(), this.coreOverrideLabel(key)))
          .selectedColor(this.appStyle.palette.brand)
          .hitTestBehavior(this.isSaving ? HitTestMode.None : HitTestMode.Default)
          .onChange((isOn: boolean): void => this.setCoreToggle(key, isOn))
          .margin({ right: 16 })
      }
    }
    .width('100%')
    .constraintSize({ minHeight: 56 })
    .padding({ left: 8 })
  }

  @Builder
  Requests() {
    ListRow({ title: $r('app.string.general_ua'),
      value: this.settings.saved.userAgent === '' ? $r('app.string.general_default') : this.settings.saved.userAgent,
      onTap: (): void => this.openEditor('userAgent') })
    this.Rule()
    GeneralSwitchRow({ label: $r('app.string.general_auto_check_update'),
      checked: this.updates.automatic, interactive: this.updates.preferenceReady && !this.updates.preferenceSaving,
      busy: this.updates.preferenceSaving,
      onToggle: (isOn: boolean): void => {
        this.updates.setAutomatic(this.context(), isOn).catch((): void => {
          this.getUIContext().getPromptAction().showToast({ message: $r('app.string.general_save_failed') });
        });
      } })
    this.Rule()
    ListRow({ title: $r('app.string.general_hosts'),
      value: this.hostCount(), onTap: (): void => this.openEditor('hosts') })
    this.Rule()
    GeneralSwitchRow({ label: $r('app.string.general_append_system_dns'),
      checked: this.switchChecked('switch:appendSystemDns', this.settings.saved.appendSystemDns ?? false),
      interactive: !this.isSaving, busy: this.savingKey === 'switch:appendSystemDns',
      onToggle: (isOn: boolean): void => this.setSwitch('appendSystemDns', isOn) })
    ForEach(this.addedCoreOverrides(), (key: CoreOverrideKey): void => {
      this.Rule()
      this.CoreOverrideRow(key)
    }, (key: CoreOverrideKey): string => key)
    if (this.availableCoreOverrides().length > 0) {
      this.Rule()
      Row({ space: 12 }) {
        Stack() {
          SymbolIcon({ symbol: $r('sys.symbol.plus'), iconSize: 16, iconColor: this.appStyle.palette.brand })
        }
        .width(28)
        .height(28)
        .borderRadius(14)
        .backgroundColor(this.appStyle.palette.brandSoft)
        Text($r('app.string.general_core_override_add'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(16)
          .fontColor(this.appStyle.palette.brand)
          .layoutWeight(1)
      }
      .width('100%')
      .constraintSize({ minHeight: 56 })
      .padding({ left: 16, right: 16 })
      .stateStyles({
        pressed: { .backgroundColor($r('sys.color.interactive_pressed')) },
        normal: { .backgroundColor(Color.Transparent) }
      })
      .onClick((): void => { if (!this.isSaving) { this.corePickerOpen = true; } })
    }
  }

  @Builder
  CoreOverridePickerRows() {
    ForEach(this.availableCoreOverrides(), (key: CoreOverrideKey): void => {
      if (this.availableCoreOverrides()[0] !== key) {
        this.Rule()
      }
      CoreOverridePickerRow({
        label: this.coreOverrideLabel(key),
        yamlKey: coreOverrideYamlKey(key),
        opensEditor: key === 'testUrl' || key === 'geodataLoader',
        busy: this.savingKey === `add:${key}`,
        interactive: !this.isSaving,
        onSelect: (): void => this.addCoreOverride(key)
      })
    }, (key: CoreOverrideKey): string => key)
  }

  @Builder
  CoreOverridePicker() {
    Scroll() {
      Column({ space: 14 }) {
        SheetTitleBar({
          heading: $r('app.string.general_core_override_add'),
          closable: !this.isSaving,
          onClose: (): void => { this.corePickerOpen = false; }
        })
        SettingsSection({
          footer: this.availableCoreOverrides().includes('ipv6') ? $r('app.string.general_core_ipv6_hint') : '',
          rows: (): void => this.CoreOverridePickerRows()
        })
      }
      .width('100%')
      .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 20, bottom: 24 })
    }
    .width('100%')
    .align(Alignment.Top)
    .nestedScroll(SHEET_NESTED_SCROLL)
  }

  @Builder
  Diagnostics() {
    ValueDropdownRow({
      title: $r('app.string.general_log_level'),
      options: LOG_LEVEL_OPTIONS,
      selectedKey: this.settings.saved.logLevel,
      busy: this.savingKey === 'choice:level',
      onSelect: (key: string): void => this.selectLevel(key, false)
    })
    this.Rule()
    GeneralSwitchRow({ label: $r('app.string.general_capture_logs'),
      checked: this.switchChecked('switch:capture', this.settings.saved.captureLogs),
      interactive: !this.isSaving, busy: this.savingKey === 'switch:capture',
      onToggle: (isOn: boolean): void => this.setSwitch('capture', isOn) })
  }

  @Builder
  PortInputs() {
    ForEach(PORT_LABELS, (label: string, index: number): void => {
      Row({ space: 12 }) {
        Text(label).fontSize(16).layoutWeight(1)
        TextInput({ text: this.editedPorts[index] }).width(126).type(InputType.Number).maxLength(5)
          .accessibilityText(label).onChange((text: string): void => { this.editedPorts[index] = text; })
      }.width('100%')
    }, (label: string): string => label)
    Text($r('app.string.general_ports_hint')).fontSize(13).fontColor($r('sys.color.font_secondary'))
    if (this.settings.saved.ports !== undefined) {
      Button() {
        if (this.savingIndicator.visible && this.savingKey === 'editor:inherit') {
          LoadingProgress().width(18).height(18).color(this.appStyle.palette.brand)
        } else {
          Text($r('app.string.general_inherit'))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(16)
            .fontColor(this.appStyle.palette.brand)
        }
      }
      .buttonStyle(ButtonStyleMode.TEXTUAL)
      .hitTestBehavior(this.isSaving ? HitTestMode.None : HitTestMode.Default)
      .onClick((): void => this.saveEditor(true))
    }
  }

  @Builder
  AuthInputs() {
    GeneralSwitchRow({ label: $r('app.string.general_auth'), checked: this.authEnabled, interactive: !this.isSaving,
      onToggle: (isOn: boolean): void => {
        this.authEnabled = isOn;
        if (isOn && this.username === '') { this.username = generatedCredential(8); }
        if (isOn && this.password === '') { this.password = generatedCredential(16); }
      } })
    if (this.authEnabled) {
      TextInput({ text: this.username, placeholder: $r('app.string.local_proxy_field_username') }).maxLength(128)
        .onChange((text: string): void => { this.username = text; })
      TextInput({ text: this.password, placeholder: $r('app.string.local_proxy_field_password') })
        .type(InputType.Password).maxLength(512).onChange((text: string): void => { this.password = text; })
    }
  }

  @Builder
  ControllerInputs() {
    GeneralSwitchRow({ label: $r('app.string.general_controller'), checked: this.panelEnabled, interactive: !this.isSaving,
      onToggle: (isOn: boolean): void => {
        this.panelEnabled = isOn;
        if (isOn && this.editorText === '') { this.editorText = generatedCredential(32); }
      } })
    if (this.panelEnabled) {
      Text(this.controllerAddressText()).fontSize(14).fontColor($r('sys.color.font_secondary'))
      TextInput({ text: this.editorText, placeholder: $r('app.string.general_controller_secret') })
        .type(InputType.Password).maxLength(512).onChange((text: string): void => { this.editorText = text; })
      Button($r('app.string.general_new_secret')).buttonStyle(ButtonStyleMode.TEXTUAL)
        .onClick((): void => { this.editorText = generatedCredential(32); })
    }
  }

  @Builder
  Choices() {
    if (this.editor === 'level') {
      ForEach(GENERAL_LEVELS, (level: string): void => {
        ListRow({ title: logLevelLabel(level), chevron: false,
          trailingIcon: level === this.settings.saved.logLevel ? $r('sys.symbol.checkmark') : undefined,
          busy: this.savingKey === `choice:${level}`,
          onTap: (): void => this.selectLevel(level) })
      }, (level: string): string => level)
    } else if (this.editor === 'geodataLoader') {
      ForEach(GENERAL_GEODATA_LOADERS, (loader: string): void => {
        ListRow({ title: geodataLoaderLabel(loader), chevron: false,
          trailingIcon: loader === this.editorText ? $r('sys.symbol.checkmark') : undefined,
          busy: this.savingKey === `choice:${loader}`,
          onTap: (): void => this.selectGeodataLoader(loader as GeneralGeodataLoader) })
      }, (loader: string): string => loader)
    } else {
      ForEach(GENERAL_TIMEOUTS, (ms: number): void => {
        ListRow({ title: $r('app.string.proxy_delay_ms', ms), chevron: false,
          trailingIcon: ms === this.settings.saved.delayTimeout ? $r('sys.symbol.checkmark') : undefined,
          busy: this.savingKey === `choice:${ms}`,
          onTap: (): void => this.selectTimeout(ms) })
      }, (ms: number): string => ms.toString())
    }
  }

  @Builder
  UserAgentEditor() {
    if (this.agentEditorOpen) {
      TextInput({ text: this.editorText, placeholder: USER_AGENT }).maxLength(512)
        .accessibilityText($r('app.string.general_ua'))
        .onChange((text: string): void => { this.editorText = text; })
      Row({ space: 8 }) {
        Button($r('app.string.action_cancel')).buttonStyle(ButtonStyleMode.TEXTUAL)
          .onClick((): void => this.closeAgentEditor())
        if (this.editedAgent !== '') {
          Button($r('app.string.action_delete'), { role: ButtonRole.ERROR }).buttonStyle(ButtonStyleMode.TEXTUAL)
            .onClick((): void => this.deleteAgent())
        }
        Button($r('app.string.dash_done')).onClick((): void => this.applyAgent())
      }.width('100%').justifyContent(FlexAlign.End)
    } else {
      ListRow({ title: $r('app.string.general_default'), chevron: false,
        trailingIcon: this.activeAgent === '' ? $r('sys.symbol.checkmark') : undefined,
        onTap: (): void => { this.activeAgent = ''; } })
      ForEach(this.userAgents, (agent: string): void => {
        Row({ space: 8 }) {
          Row() {
            ListRow({ title: agent, chevron: false,
              trailingIcon: this.activeAgent === agent ? $r('sys.symbol.checkmark') : undefined,
              onTap: (): void => { this.activeAgent = agent; } })
          }.layoutWeight(1)
          Button($r('app.string.action_edit')).buttonStyle(ButtonStyleMode.TEXTUAL)
            .onClick((): void => this.editAgent(agent))
        }.width('100%')
      }, (agent: string): string => agent)
      Button($r('app.string.action_add')).buttonStyle(ButtonStyleMode.TEXTUAL)
        .enabled(this.userAgents.length < GENERAL_USER_AGENT_LIMIT)
        .onClick((): void => this.editAgent(''))
    }
  }

  @Builder
  EditorSheet() {
    Scroll() {
      Column({ space: 12 }) {
        if (this.editor === 'level' || this.editor === 'timeout' || this.editor === 'geodataLoader') {
          this.Choices()
        } else if (this.editor === 'ports') {
          this.PortInputs()
        } else if (this.editor === 'authentication') {
          this.AuthInputs()
        } else if (this.editor === 'controller') {
          this.ControllerInputs()
        } else if (this.editor === 'userAgent') {
          this.UserAgentEditor()
        } else if (this.editor === 'testUrl') {
          TextInput({ text: this.editorText, placeholder: DEFAULT_GENERAL_TEST_URL }).maxLength(2048)
            .accessibilityText($r('app.string.general_core_test_url'))
            .onChange((text: string): void => { this.editorText = text; this.editorError = ''; })
          Text($r('app.string.general_core_test_url_hint')).fontSize(13).fontColor($r('sys.color.font_secondary'))
        } else {
          TextArea({ text: this.editorText, placeholder: 'example.com 192.0.2.1' }).height(160)
            .maxLength(32768).onChange((text: string): void => { this.editorText = text; })
          Text($r('app.string.general_hosts_hint')).fontSize(13).fontColor($r('sys.color.font_secondary'))
        }
        if (this.editorError !== '') {
          Text(this.editorError).fontSize(13).fontColor($r('app.color.status_error'))
        }
        if (this.editor !== 'level' && this.editor !== 'timeout' && this.editor !== 'geodataLoader' &&
          !this.agentEditorOpen) {
          Button() {
            if (this.savingIndicator.visible && this.savingKey === 'editor:save') {
              LoadingProgress().width(20).height(20).color($r('sys.color.font_on_primary'))
            } else {
              Text($r('app.string.action_save'))
                .fontFamily(this.appStyle.fontFamily)
                .fontSize(16)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.font_on_primary'))
            }
          }
          .id('general-editor-save')
          .width('100%')
          .height(48)
          .hitTestBehavior(this.isSaving ? HitTestMode.None : HitTestMode.Default)
          .onClick((): void => this.saveEditor())
        }
      }.width('100%').alignItems(HorizontalAlign.Start)
        .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 12, bottom: 24 })
    }.width('100%').height('100%').align(Alignment.Top).nestedScroll(SHEET_NESTED_SCROLL)
  }

  build() {
    ScrollDestination({
      heading: (): void => this.Header()
    }) {
      Stack() {
        Scroll() {
          Column({ space: 16 }) {
            if (this.loadFailed) {
              Button($r('app.string.action_retry')).onClick((): void => { this.load(); })
            } else if (!this.settings.loaded) {
              LoadingProgress().width(32).height(32)
            } else {
              SettingsSection({ heading: $r('app.string.general_inbound_section'), rows: (): void => this.Inbounds() })
              SettingsSection({ heading: $r('app.string.tools_connections'), rows: (): void => this.Connections() })
              SettingsSection({ heading: $r('app.string.general_core_section'), footer: this.coreSectionFooter(),
                rows: (): void => this.Requests() })
              SettingsSection({ heading: $r('app.string.tools_logs'), rows: (): void => this.Diagnostics() })
            }
          }.width('100%').padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 16, bottom: 24 })
        }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Off)
          .clipContent(ContentClipMode.SAFE_AREA)
        Column()
          .bindSheet($$this.corePickerOpen, this.CoreOverridePicker, adaptiveSheet({
            scrollSizeMode: ScrollSizeMode.CONTINUOUS,
            height: SheetSize.FIT_CONTENT,
            showClose: false, systemMaterial: this.appStyle.sheetMaterial(),
            onWillDismiss: (action: DismissSheetAction): void => { if (!this.isSaving) { action.dismiss(); } },
            onDisappear: (): void => this.openPendingCoreEditor()
          }))
        Column()
          .bindSheet($$this.editing, this.EditorSheet, adaptiveSheet({
            title: { title: this.editorTitle() },
            detents: [SheetSize.MEDIUM, SheetSize.LARGE], scrollSizeMode: ScrollSizeMode.CONTINUOUS,
            systemMaterial: this.appStyle.sheetMaterial(), showClose: true,
            onWillDismiss: (action: DismissSheetAction): void => {
              if (!this.isSaving) { action.dismiss(); this.closeEditor(); }
            }
          }))
      }.width('100%').height('100%')
    }
  }
}

@ComponentV2
struct GeneralSwitchRow {
  @Param @Require label: Resource;
  @Param checked: boolean = false;
  @Param interactive: boolean = true;
  @Param busy: boolean = false;
  @Event onToggle: (isOn: boolean) => void = () => {};
  @Local private appStyle: AppearanceState = appAppearance;
  private indicator: DelayedBusy = new DelayedBusy();

  aboutToAppear(): void { this.indicator.sync(this.busy); }
  aboutToDisappear(): void { this.indicator.reset(); }
  @Monitor('busy') onBusyChange(): void { this.indicator.sync(this.busy); }

  build() {
    Row({ space: 8 }) {
      Text(this.label).fontFamily(this.appStyle.fontFamily).fontSize(16).layoutWeight(1)
      if (this.indicator.visible) {
        LoadingProgress().width(20).height(20).color(this.appStyle.palette.brand)
      }
      Toggle({ type: ToggleType.Switch, isOn: this.checked }).accessibilityText(this.label)
        .selectedColor(this.appStyle.palette.brand)
        .hitTestBehavior(this.interactive ? HitTestMode.Default : HitTestMode.None)
        .onChange((isOn: boolean): void => { this.onToggle(isOn); })
    }.constraintSize({ minHeight: 56 }).padding({ left: 16, right: 16 }).width('100%')
  }
}

@ComponentV2
struct CoreOverridePickerRow {
  @Param @Require label: Resource;
  @Param @Require yamlKey: string;
  @Param opensEditor: boolean = false;
  @Param busy: boolean = false;
  @Param interactive: boolean = true;
  @Event onSelect: () => void = () => {};
  @Local private appStyle: AppearanceState = appAppearance;
  private indicator: DelayedBusy = new DelayedBusy();

  aboutToAppear(): void { this.indicator.sync(this.busy); }
  aboutToDisappear(): void { this.indicator.reset(); }
  @Monitor('busy') onBusyChange(): void { this.indicator.sync(this.busy); }

  build() {
    Row({ space: 12 }) {
      Column({ space: 2 }) {
        Text(this.label)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(15)
          .fontColor($r('sys.color.font_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.yamlKey)
          .fontFamily('monospace')
          .fontSize(12)
          .fontColor($r('sys.color.font_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      if (this.indicator.visible) {
        LoadingProgress()
          .width(20)
          .height(20)
          .color(this.appStyle.palette.brand)
      } else if (this.opensEditor) {
        SymbolIcon({ symbol: $r('sys.symbol.chevron_right'), iconSize: 16, iconColor: $r('sys.color.font_tertiary') })
      } else {
        Stack() {
          SymbolIcon({ symbol: $r('sys.symbol.plus'), iconSize: 14, iconColor: this.appStyle.palette.brand })
        }
        .width(26)
        .height(26)
        .borderRadius(13)
        .backgroundColor(this.appStyle.palette.brandSoft)
      }
    }
    .width('100%')
    .constraintSize({ minHeight: 56 })
    .padding({ left: 16, right: 14, top: 8, bottom: 8 })
    .stateStyles({
      pressed: { .backgroundColor($r('sys.color.interactive_pressed')) },
      normal: { .backgroundColor(Color.Transparent) }
    })
    .onClick((): void => {
      if (this.interactive) {
        this.onSelect();
      }
    })
  }
}
