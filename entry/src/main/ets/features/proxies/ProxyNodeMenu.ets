import { common } from '@kit.AbilityKit';
import { Connection, connection } from '../../client/Connection';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { SheetOptionCard, SheetOptionItem, SheetTitleBar } from '../../components/SheetParts';
import { PAGE_GUTTER } from '../../components/Theme';
import { adaptiveSheet } from '../../components/WindowInsets';
import { ProxyBrowser } from './Proxies';
import { ProxyNodeActions } from './ProxyNodeActions';
import { showProxyToast } from './ProxyNotice';
import {
  prepareSaveRuntimeProxy, proxySaveErrorText, resolveSaveProxyConflict, SaveProxyConflict
} from './ProxySaveToLibrary';
import { ProxyGroupView, ProxyNodeView } from './ProxyView';

interface ProxyMenuTarget {
  group: ProxyGroupView;
  node: ProxyNodeView;
}

@ObservedV2
export class ProxyNodeMenuState {
  @Trace shown: boolean = false;
  @Trace target: ProxyMenuTarget | undefined = undefined;

  open(browser: ProxyBrowser, groupName: string, nodeId: string): void {
    if (this.target !== undefined) {
      return;
    }
    const group = browser.groups.find((candidate: ProxyGroupView): boolean => candidate.name === groupName);
    const node = group?.allNodes.get(nodeId);
    if (group === undefined || node === undefined || !group.nodes.includes(node)) {
      return;
    }
    this.target = { group: group, node: node };
    this.shown = true;
  }
}

@ComponentV2
export struct ProxyNodeMenu {
  @Param @Require menu: ProxyNodeMenuState;
  @Param @Require browser: ProxyBrowser;
  @Param visible: boolean = false;
  @Param profileId: string = '';
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private link: Connection = connection;
  @Local private saveConflictShown: boolean = false;
  @Local private saveConflict: SaveProxyConflict | undefined = undefined;
  private saveConflictChoice: '' | 'overwrite' | 'rename' = '';
  private saveConflictGeneration: number = 0;
  private savingToLibrary: boolean = false;
  private saveConflictOpen: boolean = false;
  private saveGeneration: number = 0;
  private afterActions: 'save' | 'login' | '' = '';

  aboutToDisappear(): void {
    this.invalidateActions();
    this.menu.target = undefined;
  }

  @Monitor('visible', 'profileId', 'link.bootId', 'link.configRevision')
  invalidateActions(): void {
    this.saveGeneration++;
    this.afterActions = '';
    this.menu.shown = false;
    this.saveConflictChoice = '';
    this.saveConflictShown = false;
  }

  private currentTarget(): ProxyMenuTarget | undefined {
    const target = this.menu.target;
    if (!this.visible || target === undefined || target.group.profile !== this.profileId ||
      !this.browser.groups.includes(target.group) || !target.group.nodes.includes(target.node)) {
      return undefined;
    }
    return target;
  }

  @Monitor('browser.groups')
  dismissStaleActions(): void {
    if (this.menu.target !== undefined && this.currentTarget() === undefined) {
      this.afterActions = '';
      this.menu.shown = false;
    }
  }

  private selectAction(action: 'choose' | 'test' | 'save' | 'login'): void {
    const target = this.currentTarget();
    if (!this.menu.shown || target === undefined) {
      return;
    }
    if (action === 'save' || action === 'login') {
      this.afterActions = action;
    }
    this.menu.shown = false;
    if (action === 'choose') {
      this.browser.choose(target.group.name, target.node.id);
    } else if (action === 'test') {
      this.browser.test(target.group.name, target.node.id);
    }
  }

  // 保存可能再开重名抽屉，登录可能跳出应用，等动作表完全退出后再执行。
  private handleActionsDisappear(): void {
    const target = this.currentTarget();
    const action = this.afterActions;
    this.afterActions = '';
    this.menu.shown = false;
    this.menu.target = undefined;
    if (target === undefined) { return; }
    if (action === 'save') {
      this.saveNodeToLibrary(target.group.name, target.node.id);
    } else if (action === 'login') {
      this.browser.loginTailscale(target.group.name, target.node.id);
    }
  }

  @Builder
  private NodeActionSheet() {
    Column() {
      if (this.menu.target !== undefined) {
        ProxyNodeActions({
          node: this.menu.target.node, groupType: this.menu.target.group.type, active: this.visible,
          onTest: (): void => this.selectAction('test'),
          onChoose: (): void => this.selectAction('choose'),
          onLogin: (): void => this.selectAction('login'),
          onSave: (): void => this.selectAction('save')
        })
      }
    }
    .width('100%')
  }

  private toastMessage(message: ResourceStr): void {
    if (!this.visible || this.profileId === '') {
      return;
    }
    showProxyToast(this.getUIContext(), message);
  }

  private async saveNodeToLibrary(groupName: string, nodeId: string): Promise<void> {
    if (!this.visible || !this.link.coreReady || this.savingToLibrary || this.saveConflictOpen ||
      this.link.bootId === '' || this.link.configRevision <= 0) {
      return;
    }
    const generation = ++this.saveGeneration;
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const bootId = this.link.bootId;
    const configRevision = this.link.configRevision;
    this.savingToLibrary = true;
    try {
      const result = await prepareSaveRuntimeProxy(context, bootId, configRevision, nodeId, groupName);
      if (!this.visible || generation !== this.saveGeneration) {
        return;
      }
      if (result.status === 'saved') {
        this.toastMessage($r('app.string.proxy_saved_to_library', result.savedName));
      } else if (result.conflict !== undefined) {
        this.presentSaveConflict(result.conflict, generation);
      }
    } catch (error) {
      if (this.visible && generation === this.saveGeneration) {
        this.toastMessage(proxySaveErrorText((error as Error).message));
      }
    } finally {
      this.savingToLibrary = false;
    }
  }

  private presentSaveConflict(conflict: SaveProxyConflict, generation: number): void {
    if (!this.visible || this.saveConflictOpen || this.saveConflictShown) {
      return;
    }
    this.saveConflictOpen = true;
    this.saveConflict = conflict;
    this.saveConflictChoice = '';
    this.saveConflictGeneration = generation;
    this.saveConflictShown = true;
  }

  private handleSaveConflictDisappear(): void {
    this.saveConflictOpen = false;
    const conflict = this.saveConflict;
    const choice = this.saveConflictChoice;
    const generation = this.saveConflictGeneration;
    this.saveConflict = undefined;
    this.saveConflictChoice = '';
    if (!this.visible || conflict === undefined || choice === '' || generation !== this.saveGeneration) {
      return;
    }
    this.finishSaveConflict(conflict, choice, generation);
  }

  private saveConflictOptions(conflict: SaveProxyConflict): SheetOptionItem[] {
    return [
      {
        key: 'overwrite',
        title: $r('app.string.proxy_save_conflict_overwrite'),
        icon: $r('sys.symbol.arrow_clockwise')
      },
      {
        key: 'rename',
        title: $r('app.string.proxy_save_conflict_rename', conflict.suggestedName),
        icon: $r('sys.symbol.plus_circle')
      }
    ];
  }

  @Builder
  private SaveConflictSheet() {
    Column({ space: 14 }) {
      SheetTitleBar({
        heading: $r('app.string.proxy_save_conflict_title'),
        subheading: this.saveConflict !== undefined ?
          $r('app.string.proxy_save_conflict_message', this.saveConflict.existingName) : '',
        onClose: (): void => {
          this.saveConflictChoice = '';
          this.saveConflictShown = false;
        }
      })
      if (this.saveConflict !== undefined) {
        SheetOptionCard({
          options: this.saveConflictOptions(this.saveConflict),
          onSelect: (key: string): void => {
            this.saveConflictChoice = key === 'rename' ? 'rename' : 'overwrite';
            this.saveConflictShown = false;
          }
        })
      }
    }
    .width('100%')
    .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 20, bottom: 24 })
  }

  private async finishSaveConflict(conflict: SaveProxyConflict, mode: 'overwrite' | 'rename',
    generation: number): Promise<void> {
    if (this.savingToLibrary) {
      return;
    }
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.savingToLibrary = true;
    try {
      const savedName = await resolveSaveProxyConflict(context, conflict, mode);
      if (this.visible && generation === this.saveGeneration) {
        this.toastMessage(mode === 'overwrite' ?
          $r('app.string.proxy_saved_overwritten', savedName) :
          $r('app.string.proxy_saved_to_library', savedName));
      }
    } catch (error) {
      if (this.visible && generation === this.saveGeneration) {
        this.toastMessage(proxySaveErrorText((error as Error).message));
      }
    } finally {
      this.savingToLibrary = false;
    }
  }

  build() {
    // 每个节点只能绑定一个抽屉，动作表和重名处理各自挂在列表外的固定节点上。
    Column() {
      Column().bindSheet($$this.menu.shown, this.NodeActionSheet, adaptiveSheet({
        scrollSizeMode: ScrollSizeMode.CONTINUOUS,
        height: SheetSize.FIT_CONTENT, showClose: false,
        systemMaterial: this.appStyle.sheetMaterial(),
        onDisappear: (): void => { this.handleActionsDisappear(); }
      }))
      Column().bindSheet($$this.saveConflictShown, this.SaveConflictSheet, adaptiveSheet({
        scrollSizeMode: ScrollSizeMode.CONTINUOUS,
        height: SheetSize.FIT_CONTENT, showClose: false,
        systemMaterial: this.appStyle.sheetMaterial(),
        onDisappear: (): void => { this.handleSaveConflictDisappear(); }
      }))
    }
    .height(0)
  }
}
