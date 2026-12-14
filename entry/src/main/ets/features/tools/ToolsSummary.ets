import { bundleManager, common } from '@kit.AbilityKit';
import { readAddedRules } from '../../client/AddedRules';
import { readBackupSettings } from '../../client/BackupService';
import { isDnsOverrideEnabled, readDnsOverrides } from '../../client/DnsOverrides';
import { generalSettingsState } from '../../client/GeneralSettings';
import { readRuleSets } from '../../client/RuleSets';
import { peekVpnNetworkSettings, readVpnNetworkSettings } from '../../client/VpnNetworkSettings';
import { readIconSets } from '../../shared/profiles/IconSets';
import { readLocalProxies } from '../../shared/profiles/LocalProxyStore';
import { readProxyFilters } from '../../shared/profiles/ProxyFilters';
import { readConfigScripts } from '../../shared/profiles/Scripts';
import { VpnAppAccessMode } from '../../shared/VpnNetwork';

interface ToolsSummarySnapshot {
  accessMode: VpnAppAccessMode;
  accessCount: number;
  addedRulesCount: number;
  ruleSetCount: number;
  localProxyCount: number;
  proxyFilterCount: number;
  scriptCount: number;
  iconSetCount: number;
  dnsOverridden: boolean;
  backupDavBound: boolean;
  appVersion: string;
}

/**
 * 工具一级页与扩展页的本地摘要缓存：刷新期间保留旧值避免界面抖动，全部文件读走异步。
 */
@ObservedV2
export class ToolsSummaryState {
  @Trace accessMode: VpnAppAccessMode = 'off';
  @Trace accessCount: number = 0;
  @Trace addedRulesCount: number = 0;
  @Trace ruleSetCount: number = 0;
  @Trace localProxyCount: number = 0;
  @Trace proxyFilterCount: number = 0;
  @Trace scriptCount: number = 0;
  @Trace iconSetCount: number = 0;
  @Trace dnsOverridden: boolean = false;
  @Trace backupDavBound: boolean = false;
  @Trace appVersion: string = '';
  @Trace loaded: boolean = false;
  private generation: number = 0;

  get extensionTotal(): number {
    return this.ruleSetCount + this.localProxyCount + this.proxyFilterCount + this.scriptCount + this.iconSetCount;
  }

  /** 首帧前先同步读内存缓存，减少切换页签时的空白闪烁。 */
  seedFromCache(): void {
    const net = peekVpnNetworkSettings();
    if (net !== undefined) {
      this.accessMode = net.appAccessMode;
      this.accessCount = net.appAccessMode === 'trusted' ? net.trustedApplications.length :
        net.appAccessMode === 'blocked' ? net.excludedApplications.length : 0;
    }
  }

  async refresh(context: common.UIAbilityContext): Promise<void> {
    const generation = ++this.generation;
    const filesDir = context.filesDir;
    // 先把全部异步文件读收集到普通对象里，最后一次性按变化提交 @Trace，避免十个回调分散在多帧里连环重绘工具页。
    const draft: ToolsSummarySnapshot = {
      accessMode: this.accessMode,
      accessCount: this.accessCount,
      addedRulesCount: this.addedRulesCount,
      ruleSetCount: this.ruleSetCount,
      localProxyCount: this.localProxyCount,
      proxyFilterCount: this.proxyFilterCount,
      scriptCount: this.scriptCount,
      iconSetCount: this.iconSetCount,
      dnsOverridden: this.dnsOverridden,
      backupDavBound: this.backupDavBound,
      appVersion: this.appVersion
    };
    const tasks: Promise<void>[] = [
      generalSettingsState.load(context).catch((): void => {}),
      readVpnNetworkSettings(context).then((net): void => {
        draft.accessMode = net.appAccessMode;
        draft.accessCount = net.appAccessMode === 'trusted' ? net.trustedApplications.length :
          net.appAccessMode === 'blocked' ? net.excludedApplications.length : 0;
      }).catch((): void => {}),
      readAddedRules(filesDir).then((rules): void => {
        draft.addedRulesCount = rules.rules.length;
      }).catch((): void => {}),
      readRuleSets(filesDir).then((sets): void => {
        draft.ruleSetCount = sets.items.length;
      }).catch((): void => {}),
      readLocalProxies(filesDir).then((proxies): void => {
        draft.localProxyCount = proxies.proxies.length;
      }).catch((): void => {}),
      readProxyFilters(filesDir).then((filters): void => {
        draft.proxyFilterCount = filters.presets.length;
      }).catch((): void => {}),
      readConfigScripts(filesDir).then((scripts): void => {
        draft.scriptCount = scripts.scripts.length;
      }).catch((): void => {}),
      readIconSets(filesDir).then((icons): void => {
        draft.iconSetCount = icons.sets.length;
      }).catch((): void => {}),
      readDnsOverrides(filesDir).then((dns): void => {
        draft.dnsOverridden = isDnsOverrideEnabled(dns);
      }).catch((): void => {}),
      readBackupSettings(filesDir).then((backup): void => {
        draft.backupDavBound = backup.dav !== undefined && backup.dav.address.trim() !== '';
      }).catch((): void => {})
    ];
    if (draft.appVersion === '') {
      tasks.push(bundleManager.getBundleInfoForSelf(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT).then((info): void => {
        draft.appVersion = info.versionName;
      }).catch((): void => {}));
    }
    await Promise.all(tasks);
    if (generation !== this.generation) {
      return;
    }
    if (this.accessMode !== draft.accessMode) { this.accessMode = draft.accessMode; }
    if (this.accessCount !== draft.accessCount) { this.accessCount = draft.accessCount; }
    if (this.addedRulesCount !== draft.addedRulesCount) { this.addedRulesCount = draft.addedRulesCount; }
    if (this.ruleSetCount !== draft.ruleSetCount) { this.ruleSetCount = draft.ruleSetCount; }
    if (this.localProxyCount !== draft.localProxyCount) { this.localProxyCount = draft.localProxyCount; }
    if (this.proxyFilterCount !== draft.proxyFilterCount) { this.proxyFilterCount = draft.proxyFilterCount; }
    if (this.scriptCount !== draft.scriptCount) { this.scriptCount = draft.scriptCount; }
    if (this.iconSetCount !== draft.iconSetCount) { this.iconSetCount = draft.iconSetCount; }
    if (this.dnsOverridden !== draft.dnsOverridden) { this.dnsOverridden = draft.dnsOverridden; }
    if (this.backupDavBound !== draft.backupDavBound) { this.backupDavBound = draft.backupDavBound; }
    if (this.appVersion !== draft.appVersion) { this.appVersion = draft.appVersion; }
    if (!this.loaded) { this.loaded = true; }
  }
}

export const toolsSummary: ToolsSummaryState = new ToolsSummaryState();
