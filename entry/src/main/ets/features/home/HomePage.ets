import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { common } from '@kit.AbilityKit';
import { accessibility } from '@kit.AccessibilityKit';
import { curves, LengthMetrics, UIUtils } from '@kit.ArkUI';
import { TabPage } from '../../components/TabPage';
import { uiResourceText } from '../../components/ResourceText';
import { DiagnosticFeedTarget } from '../../client/Diagnostics';
import { DashboardConnections } from './DashboardConnections';
import { DashboardGroups } from './DashboardGroups';
import { DashboardLan } from './DashboardLan';
import { dashboardCardHalf, DASHBOARD_CARDS } from './DashboardLayout';
import { DASHBOARD_GRID_ID, DashboardDrag, dashboardCardNodeId } from './DashboardDrag';
import { animationsEnabled, INTERACTIVE_FRAME_RATE } from '../../components/Motion';
import { DashboardMemory } from './DashboardMemory';
import { DashboardUsage } from './DashboardUsage';
import { DashboardProfile } from './DashboardProfile';
import { DashboardServices } from './DashboardServices';
import { dashboardSettings, DashboardSettings } from './DashboardSettings';
import { DashboardVpn } from './DashboardVpn';
import { AppGlyph } from '../../components/AppGlyph';
import { DashboardAddSheet } from './DashboardAddSheet';
import { DashboardGrip } from './DashboardGrip';
import { DashboardLiveStatus } from './DashboardLiveStatus';
import { DashboardExit } from './DashboardExit';
import { DashboardModeCard } from './DashboardModeCard';
import { DashboardHero } from './DashboardHero';
import { HeroScrollState } from './DashboardParallax';
import { connectionPower, dashboardLink, DashboardLink } from './DashboardLink';
import { DashboardSky } from './DashboardSky';
import { DashboardMiniRate, heroPin } from './DashboardMiniRate';
import { connection, Connection } from '../../client/Connection';
import {
  DASHBOARD_CARD, FLOATING_BAR_INSET, HEADER_ACTION, HEADER_GAP, HEADER_ICON_SIZE, PAGE_GUTTER, TAB_HEADER_HEIGHT,
  TAB_TITLE_LINE_HEIGHT, TAB_TITLE_SIZE
} from '../../components/Theme';
import { SymbolIcon } from '../../components/SymbolIcon';

// 首屏视差在滚动 200vp 内完成，再往下只需记住已越过的位置，不再逐帧刷新首屏和天色。
const HERO_SCROLL_LIMIT = 320;
// 卡片面板顶部圆角，从首屏下方盖上来。
const SHEET_RADIUS = 28;
// 卡片之间的横纵间距，设计稿「首页」是 12。
const CARD_GAP = 12;
// 与 DASHBOARD_CARD 的圆角一致，编辑态描边沿卡片外沿走。
const CARD_RADIUS = 28;
// 编辑态长按这么久后卡片浮起。
const PICK_UP_DELAY = 300;
// 浮起时的放大倍数。
const LIFT_SCALE = 1.03;
const PAGE_ID = 'dash_page';
// 添加完最后一张卡片后抽屉停留的时间。
const ADD_CLOSE_DELAY = 320;
const CONTENT_MAX_WIDTH = 560;
// 卡片面板顶边离标题栏不到这个距离时，眼罩已滚出视野，标题旁改显示实时速率。
const HERO_PIN_MARGIN = 40;
// 入场动画总长约 0.9 秒；结束后把各属性的动画参数还原，不影响之后的状态过渡和滚动跟手。
const ENTER_WINDOW = 1300;
const ENTER_SHEET_CURVE = curves.cubicBezierCurve(0.2, 0.8, 0.2, 1);
const EDIT_TRANSITION_CURVE = curves.springMotion(0.4, 0.92);
const EDIT_CONTROLS_CURVE = curves.responsiveSpringMotion(0.32, 0.88);

// 入场只在本次进程首次构建首页时播放，切页签回来走原生页签转场。
let homeEnterPlayed = false;

@ComponentV2
export struct HomePage {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require scroller: Scroller;
  @Param topInset: number = 0;
  @Param profileLoaded: boolean = true;
  @Param profileReady: boolean = false;
  @Param profileId: string = '';
  @Param profileName: string = '';
  @Param profileUpdatable: boolean = true;
  @Param profileSource: string = '';
  @Param profileProxyCount: number = -1;
  @Param profileRuleCount: number = -1;
  @Param routeRevision: string = '';
  @Param summaryGroups: string[] = [];
  @Param usedBytes: number = 0;
  @Param totalBytes: number = 0;
  @Param expireAt: number = 0;
  @Param visible: boolean = false;
  @Param closeEditSignal: number = 0;
  @Event onAddProfile: () => void = () => {};
  @Event onOpenProfiles: () => void = () => {};
  @Event onOpenProfile: () => void = (): void => { this.onOpenProfiles(); };
  @Event onOpenNodes: (group: string) => void = (_group: string): void => {};
  @Event onTestLatency: (group: string) => void = (_group: string): void => {};
  @Param latencyTesting: boolean = false;
  @Param latencyRevision: number = 0;
  @Event onOpenResources: () => void = () => {};
  @Event onOpenDiagnostic: (target: DiagnosticFeedTarget) => void = (_target: DiagnosticFeedTarget): void => {};
  @Event onEditingChanged: (editing: boolean) => void = () => {};
  @Local settings: DashboardSettings = dashboardSettings;
  @Local editing: boolean = false;
  // 独立于 editing 控制首屏收起高度，避免离顶滚动补偿时连带取消编辑控件的过渡动画。
  @Local private heroCollapsed: boolean = false;
  @Local private addShown: boolean = false;
  @Local displayedCards: string[] = [];
  @Local reduceMotion: boolean = true;
  @Local loadingSettings: boolean = false;
  @Local conn: Connection = connection;
  @Local private link: DashboardLink = dashboardLink;
  private readonly heroScroll: HeroScrollState = new HeroScrollState();
  @Local pageWidth: number = 0;
  @Local pageHeight: number = 0;
  @Local entering: boolean = false;
  @Local private sheetShown: boolean = true;
  // 首屏展开时的高度；编辑态首屏收起后仍保留，用于高度过渡与滚动位置换算。
  @Local private heroHeight: number = 0;
  // 进入编辑态前后的滚动位置，退出时用来判断编辑期间有没有滚动过。
  private browseOffset: number = 0;
  private editOffset: number = 0;
  private closeTimer: number = -1;
  private enterTimer: number = -1;
  private addCloseTimer: number = -1;
  private readonly cardTransition: TransitionEffect = TransitionEffect.opacity(0)
    .combine(TransitionEffect.translate({ y: 8 }))
    .animation({ curve: curves.springMotion(0.3, 0.9) });
  private readonly controlTransition: TransitionEffect = TransitionEffect.opacity(0)
    .combine(TransitionEffect.scale({ x: 0.8, y: 0.8 }))
    .animation({ curve: curves.responsiveSpringMotion() });
  private reductionListener: (enabled: boolean) => void = (enabled: boolean): void => {
    this.reduceMotion = enabled;
  };
  private drag: DashboardDrag = new DashboardDrag();
  private jiggleTimer: number = -1;
  private appeared: boolean = false;
  private savingCards: boolean = false;
  private savingReorder: boolean = false;
  private pendingOrder: string[] | undefined = undefined;
  private recoveryShown: boolean = false;
  private context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;

  aboutToAppear(): void {
    this.appeared = true;
    this.reduceMotion = accessibility.isAnimationReduceEnabledSync();
    accessibility.onAnimationReduceStateChange(this.reductionListener);
    if (!homeEnterPlayed) {
      homeEnterPlayed = true;
      this.entering = !this.reduceMotion;
      this.sheetShown = !this.entering;
      if (this.entering) {
        this.enterTimer = setTimeout((): void => {
          this.enterTimer = -1;
          this.entering = false;
        }, ENTER_WINDOW);
      }
    }
    this.displayedCards = this.settings.cards;
    this.link.sync(connectionPower(this.conn));
    this.drag.attach(this.getUIContext(), this.scroller, (cards: string[]): void => { this.reorder(cards); });
    this.loadSettings();
  }

  aboutToDisappear(): void {
    this.appeared = false;
    if (this.enterTimer !== -1) {
      clearTimeout(this.enterTimer);
      this.enterTimer = -1;
    }
    if (this.addCloseTimer !== -1) {
      clearTimeout(this.addCloseTimer);
      this.addCloseTimer = -1;
    }
    if (this.jiggleTimer !== -1) {
      clearTimeout(this.jiggleTimer);
      this.jiggleTimer = -1;
    }
    this.pendingOrder = undefined;
    this.drag.detach();
    if (this.closeTimer !== -1) {
      clearTimeout(this.closeTimer);
      this.closeTimer = -1;
    }
    heroPin.pinned = false;
    accessibility.offAnimationReduceStateChange(this.reductionListener);
    this.onEditingChanged(false);
  }

  // 天色和卡片隔帧跟上连接状态（DashboardLink），连接、断开那一帧只重算首屏和眼罩。
  // 首页不可见时没有要保护的帧，直接对齐。
  @Monitor('conn.state', 'conn.coreReady', 'conn.forward', 'conn.vpnCreated', 'conn.tunAttached', 'visible')
  followLink(): void {
    const power = connectionPower(this.conn);
    if (this.visible) {
      this.link.follow(this.getUIContext(), power);
    } else {
      this.link.sync(power);
    }
  }

  @Monitor('closeEditSignal')
  closeEditing(): void {
    if (!this.editing || this.closeTimer !== -1) { return; }
    // 退出时要同步刷新界面并换算滚动位置，@Monitor 里做不了，挪到下一轮。
    this.closeTimer = setTimeout((): void => {
      this.closeTimer = -1;
      if (this.editing) { this.setEditing(false); }
    }, 0);
  }

  @Monitor('editing')
  editingChanged(): void {
    if (!this.editing) {
      this.addShown = false;
    }
    this.onEditingChanged(this.editing);
    this.scheduleJiggle();
  }

  @Monitor('visible', 'reduceMotion', 'displayedCards')
  motionChanged(): void {
    this.scheduleJiggle();
  }

  // 摆动要用 animateTo 起停，@Monitor 里不能同步刷新界面，挪到下一轮。
  private scheduleJiggle(): void {
    if (this.jiggleTimer !== -1) { return; }
    this.jiggleTimer = setTimeout((): void => {
      this.jiggleTimer = -1;
      if (!this.appeared) { return; }
      this.drag.jiggle(this.displayedCards, this.editing && this.visible,
        !this.reduceMotion && animationsEnabled(this.context));
    }, 0);
  }

  @Monitor('settings.cards')
  updateDisplayedCards(): void {
    if (!this.savingCards) {
      this.pendingOrder = undefined;
      this.drag.reset();
      this.displayedCards = this.settings.cards;
      this.scheduleJiggle();
    }
  }

  private presentCards(): void {
    const cards = this.settings.cards;
    // 拖动落定已乐观更新顺序，保存成功且内容未变时不再重复赋值，避免再次触发摆动重排。
    if (cards.join() === this.displayedCards.join()) {
      return;
    }
    if (this.drag.activeId !== '') {
      this.drag.reset();
    }
    if (!this.appeared || !this.visible || !this.editing || this.reduceMotion || this.displayedCards.length === 0) {
      this.displayedCards = cards;
      return;
    }
    // Monitor 不能同步刷新 UI；只在用户保存完成后提交呈现动画。
    this.getUIContext().animateTo({
      curve: curves.springMotion(0.3, 0.9), expectedFrameRateRange: INTERACTIVE_FRAME_RATE
    }, (): void => {
      this.displayedCards = cards;
      UIUtils.flushUIUpdates();
    });
  }

  @Monitor('settings.failure')
  settingsFailureChanged(): void {
    if (!this.appeared || !this.visible || this.settings.failure === '') { return; }
    this.getUIContext().getPromptAction().showToast({ message: this.settings.failure === 'conflict' ?
      $r('app.string.dash_save_conflict') : this.settings.failure === 'lastService' ?
      $r('app.string.dash_service_keep_one') : $r('app.string.dash_save_failed') });
  }

  private async loadSettings(): Promise<void> {
    if (this.settings.ready || this.loadingSettings) { return; }
    this.loadingSettings = true;
    try {
      await this.settings.load(this.context);
    } finally {
      this.loadingSettings = false;
    }
  }

  private editCards(): void {
    if (!this.appeared || !this.visible || this.settings.saving || this.loadingSettings) { return; }
    if (!this.settings.ready) { this.loadSettings(); return; }
    if (this.settings.hasDraft) { this.recoverDraft(); return; }
    this.setEditing(!this.editing);
  }

  private recoverDraft(): void {
    if (this.recoveryShown) { return; }
    this.recoveryShown = true;
    const nextEditing = !this.editing;
    let choice: 'retry' | 'discard' | undefined = undefined;
    this.getUIContext().showActionSheet({
      title: $r('app.string.profile_unsaved_title'),
      message: this.settings.failure === 'conflict' ? $r('app.string.dash_save_conflict') :
        $r('app.string.profile_unsaved_message'),
      alignment: DialogAlignment.Bottom, systemMaterial: this.appStyle.sheetMaterial(), autoCancel: true,
      sheets: [
        { title: $r('app.string.dash_retry_save'), action: (): void => { choice = 'retry'; } },
        { title: $r('app.string.profile_discard'), action: (): void => { choice = 'discard'; } }
      ],
      confirm: { value: $r('app.string.action_cancel'), defaultFocus: true, action: (): void => {} },
      onWillDismiss: (action: DismissDialogAction): void => action.dismiss(),
      onDidDisappear: (): void => {
        this.recoveryShown = false;
        if (!this.appeared || !this.visible || this.settings.saving) { return; }
        if (choice === 'discard') {
          this.pendingOrder = undefined;
          this.settings.discardDraft();
          this.setEditing(nextEditing);
        } else if (choice === 'retry') {
          this.retrySave().then((saved: boolean): void => {
            if (saved && this.appeared && this.visible) { this.setEditing(nextEditing); }
          });
        }
      }
    });
  }

  private canEditCards(): boolean {
    return !this.settings.saving && !this.loadingSettings && (this.settings.ready || this.settings.failure !== '');
  }

  private async saveCards(cards: string[], fromReorder: boolean = false): Promise<boolean> {
    if (!this.appeared || (!fromReorder && (!this.visible || !this.editing)) || this.settings.saving ||
      this.savingCards || this.settings.hasDraft) {
      return false;
    }
    this.savingCards = true;
    this.savingReorder = fromReorder;
    try {
      await this.settings.commit({ cards: cards }, this.settings.revision);
      return true;
    } catch (e) {
      return false;
    } finally {
      this.savingCards = false;
      this.savingReorder = false;
      const pending = this.pendingOrder;
      this.pendingOrder = undefined;
      if (pending !== undefined && this.appeared && !this.settings.hasDraft &&
        pending.join() !== this.settings.cards.join()) {
        this.saveCards(pending, true);
      } else {
        this.presentCards();
      }
    }
  }


  private async addCard(id: string): Promise<void> {
    if (!await this.saveCards([...this.settings.cards, id]) || this.availableCards().length > 0) {
      return;
    }
    // 全部加完后让用户看到最后一张进了首页，再收起抽屉。
    this.addCloseTimer = setTimeout((): void => {
      this.addCloseTimer = -1;
      this.addShown = false;
    }, ADD_CLOSE_DELAY);
  }

  // 编辑态收起首屏和浮动栏。进出时按首屏高度换算滚动位置，眼前的卡片留在原处。
  private setEditing(editing: boolean): void {
    this.drag.finish();
    if (!editing) {
      this.drag.jiggle([], false, false);
    }
    const offset = Math.max(0, this.scroller.currentOffset().yOffset);
    let target = 0;
    // 首屏还在视野里时走首屏高度收起/展开弹簧过渡；已滚过首屏时同帧补偿滚动，只动画编辑控件。
    let collapseAnimated = false;
    if (editing) {
      collapseAnimated = this.heroHeight > 0 && offset < this.heroHeight;
      target = collapseAnimated ? 0 : Math.max(0, offset - this.heroHeight);
      this.browseOffset = offset;
      this.editOffset = target;
    } else {
      // 从首屏处进入且编辑期间没滚动过，回到进入前的位置。
      const untouched = this.browseOffset < this.heroHeight && Math.abs(offset - this.editOffset) < 1;
      target = untouched ? this.browseOffset : offset + this.heroHeight;
      collapseAnimated = this.heroHeight > 0 && target < this.heroHeight;
    }
    if (this.reduceMotion) {
      this.heroCollapsed = editing;
      this.editing = editing;
      UIUtils.flushUIUpdates();
      this.scroller.scrollTo({ xOffset: 0, yOffset: target });
      return;
    }
    if (collapseAnimated) {
      if (Math.abs(offset - target) >= 1) {
        this.scroller.scrollTo({ xOffset: 0, yOffset: target,
          animation: { duration: 380, curve: EDIT_TRANSITION_CURVE } });
      }
      this.getUIContext().animateTo({
        curve: EDIT_TRANSITION_CURVE, expectedFrameRateRange: INTERACTIVE_FRAME_RATE
      }, (): void => {
        this.heroCollapsed = editing;
        this.editing = editing;
        UIUtils.flushUIUpdates();
      });
      return;
    }
    // 已滚过首屏：首屏高度变化与滚动补偿落在同一帧保住眼前卡片不动，编辑控件随后做弹簧过渡。
    this.heroCollapsed = editing;
    UIUtils.flushUIUpdates();
    this.scroller.scrollTo({ xOffset: 0, yOffset: target });
    this.getUIContext().animateTo({
      curve: EDIT_CONTROLS_CURVE, expectedFrameRateRange: INTERACTIVE_FRAME_RATE
    }, (): void => {
      this.editing = editing;
      UIUtils.flushUIUpdates();
    });
  }

  private pickUp(id: string, event: GestureEvent): void {
    if (!this.editing || !this.visible || (!this.settings.saving && this.settings.hasDraft) ||
      event.fingerList.length === 0) {
      return;
    }
    if ((this.settings.saving || this.savingCards) && !this.savingReorder) {
      return;
    }
    // 上一张卡还在松手回落尾声时立即落定，避免连续拖动吞掉下一次长按。
    if (this.drag.isSettling()) {
      this.drag.finish();
    }
    const page = this.getUIContext().getComponentUtils().getRectangleById(PAGE_ID);
    const top = this.getUIContext().px2vp(page.windowOffset.y);
    this.drag.pickUp(id, this.displayedCards, event.fingerList[0].globalX, event.fingerList[0].globalY, CARD_GAP,
      { top: top + this.topInset + TAB_HEADER_HEIGHT, bottom: top + this.getUIContext().px2vp(page.size.height) },
      !this.reduceMotion);
  }

  private dragTo(id: string, event: GestureEvent): void {
    if (this.drag.activeId === id && event.fingerList.length > 0) {
      this.drag.move(event.fingerList[0].globalX, event.fingerList[0].globalY);
    }
  }

  private dropCard(id: string): void {
    if (this.drag.activeId === id) {
      this.drag.drop();
    }
  }

  // 拖动落定：先按新顺序呈现，再保存；前一次排序仍在落盘时合并最新顺序，保存失败时 presentCards 退回原顺序。
  private reorder(cards: string[]): void {
    this.scheduleJiggle();
    if (cards.join() === this.displayedCards.join()) { return; }
    this.displayedCards = cards;
    if (this.settings.saving || this.savingCards) {
      this.pendingOrder = cards;
      return;
    }
    this.saveCards(cards, true);
  }

  private availableCards(): string[] {
    return DASHBOARD_CARDS.filter((id: string): boolean => !this.settings.cards.includes(id));
  }

  private async retrySave(): Promise<boolean> {
    if (!this.appeared || !this.visible || this.settings.saving || this.savingCards || !this.settings.hasDraft) {
      return false;
    }
    this.savingCards = true;
    try {
      await this.settings.retryDraft();
      return true;
    } catch (e) {
      return false;
    } finally {
      this.savingCards = false;
      this.presentCards();
    }
  }


  // 卡片自上而下每层都是单子项的 Row，子项 alignSelf(Stretch) 撑满所在行：半宽并排的两张据此等高。
  @Builder
  EditableCard(id: string) {
    Row() {
      Row() { this.Card(id) }
        .width('100%')
        .alignSelf(ItemAlign.Stretch)
        .enabled(!this.editing)
      if (this.editing) {
        DashboardGrip()
          .opacity(this.drag.motion(id).controlsHidden ? 0 : 1)
          .position({ x: '100%', y: 0 })
          .markAnchor({ x: '100%', y: 0 })
          .translate({ x: -11.5, y: 17 })
          .transition(this.reduceMotion ? TransitionEffect.IDENTITY : this.controlTransition)
        // 骑在卡片左上角，外圈一道页面底色把它和卡片分开。
        Button({ type: ButtonType.Circle }) {
          AppGlyph({ name: 'remove', iconSize: 14, iconColor: Color.White })
        }
        .width(31)
        .height(31)
        .padding(0)
        .backgroundColor($r('app.color.dash_remove_background'))
        .border({ width: 2.5, color: this.appStyle.palette.pageBackground, radius: 16 })
        // 保存期间只拦截点击，不用 enabled：它会把移除键整体调淡，拖完一张卡所有 − 都会闪一下。
        .hitTestBehavior(this.settings.saving || this.settings.hasDraft ? HitTestMode.None : HitTestMode.Default)
        .accessibilityText($r('app.string.dash_remove'))
        .position({ x: 0, y: 0 })
        .translate({ x: -9.5, y: -9.5 })
        .opacity(this.drag.motion(id).controlsHidden ? 0 : 1)
        .onClick((): void => {
          if (this.drag.activeId !== '') { return; }
          this.saveCards(this.settings.cards.filter((card: string): boolean => card !== id));
        })
        .transition(this.reduceMotion ? TransitionEffect.IDENTITY : this.controlTransition)
      }
    }
    .width('100%')
    .alignSelf(ItemAlign.Stretch)
    .borderRadius(CARD_RADIUS)
    // 摆角只由 DashboardDrag 改：表达式里另加条件会绕过零时长终止，无限动画停不下来。
    .rotate({ angle: this.drag.motion(id).tilt })
    .scale({ x: this.drag.motion(id).lifted ? LIFT_SCALE : 1, y: this.drag.motion(id).lifted ? LIFT_SCALE : 1 })
    // 未浮起时不施加外层阴影与描边，保持与浏览态卡片一致的质感。
    .shadow(this.drag.motion(id).lifted ? {
      radius: 36, offsetY: 14, color: this.appStyle.isDark ? '#B3000000' : '#38141E3C'
    } : undefined)
    .gesture(GestureGroup(GestureMode.Sequence,
      LongPressGesture({ duration: PICK_UP_DELAY })
        .onAction((event: GestureEvent): void => { this.pickUp(id, event); }),
      PanGesture({ distance: 1 })
        .onActionUpdate((event: GestureEvent): void => { this.dragTo(id, event); })
        .onActionEnd((): void => { this.dropCard(id); })
        .onActionCancel((): void => { this.dropCard(id); })
    ).onCancel((): void => { this.dropCard(id); }))
    // 浏览态放行卡片自己的点按和长按。
    .onGestureJudgeBegin((): GestureJudgeResult => this.editing ? GestureJudgeResult.CONTINUE :
      GestureJudgeResult.REJECT)
    // 长按浮起后没有移动就抬手时，拖动手势不会回调。
    .onTouch((event: TouchEvent): void => {
      if (event.type === TouchType.Up || event.type === TouchType.Cancel) { this.dropCard(id); }
    })
    .accessibilityDescription(this.editing ? uiResourceText(this.getUIContext(), $r('app.string.dash_drag_hint')) : '')
    .transition(this.reduceMotion ? TransitionEffect.IDENTITY : this.cardTransition)
  }

  @Builder
  Card(id: string) {
    // 有限状态过渡的 motionEnabled 只随减弱动态设置走，不随页签可见态翻转，避免切页时批量重评 .animation 触发整页重排。
    if (id === 'exit') {
      DashboardExit({ visible: this.visible, interactive: !this.editing,
        motionEnabled: !this.reduceMotion })
    } else if (id === 'profile') {
      DashboardProfile({
        visible: this.visible, interactive: !this.editing, profileLoaded: this.profileLoaded,
        profileReady: this.profileReady, profileName: this.profileName,
        profileUpdatable: this.profileUpdatable, profileSource: this.profileSource, usedBytes: this.usedBytes,
        totalBytes: this.totalBytes, expireAt: this.expireAt, groupCount: this.profileReady ? this.summaryGroups.length : -1,
        proxyCount: this.profileProxyCount, ruleCount: this.profileRuleCount,
        onAdd: (): void => { this.onAddProfile(); },
        onDetails: (): void => { this.onOpenProfile(); }
      })
    } else if (id === 'groups') {
      DashboardGroups({ visible: this.visible, interactive: !this.editing,
        motionEnabled: !this.reduceMotion, profileLoaded: this.profileLoaded,
        profileReady: this.profileReady, profileId: this.profileId, summaryGroups: this.summaryGroups,
        latencyRevision: this.latencyRevision, onOpenGroup: (group: string): void => { this.onOpenNodes(group); } })
    } else if (id === 'vpn') {
      DashboardVpn({ visible: this.visible, interactive: !this.editing,
        motionEnabled: !this.reduceMotion })
    } else if (id === 'services') {
      DashboardServices({ visible: this.visible, interactive: !this.editing,
        motionEnabled: !this.reduceMotion, profileId: this.profileId })
    } else if (id === 'connections') {
      DashboardConnections({ visible: this.visible, interactive: !this.editing,
        onOpen: (target: DiagnosticFeedTarget): void => { this.onOpenDiagnostic(target); } })
    } else if (id === 'lan') {
      DashboardLan({ visible: this.visible, interactive: !this.editing,
        motionEnabled: !this.reduceMotion, routeRevision: this.routeRevision })
    } else if (id === 'memory') {
      DashboardMemory({ visible: this.visible, interactive: !this.editing })
    } else if (id === 'traffic') {
      DashboardUsage({ visible: this.visible })
    } else if (id === 'mode') {
      DashboardModeCard({ visible: this.visible, interactive: !this.editing, motionEnabled: !this.reduceMotion })
    }
  }

  private trackScroll(offset: number): void {
    const pinned = this.heroHeight > 0 && offset > this.heroHeight - HERO_PIN_MARGIN;
    if (pinned !== heroPin.pinned) {
      heroPin.pinned = pinned;
    }
    // 顶部下拉回弹的负偏移要保留，天色靠它跟手；写入独立可观察对象，避免每帧触发 HomePage 重建。
    const next = Math.min(HERO_SCROLL_LIMIT, offset);
    if (next !== this.heroScroll.offset) {
      this.heroScroll.offset = next;
    }
  }

  // 卡片全部关闭且不在编辑态时不画卡片面板，避免首屏下方残留圆角空白横条。
  private hasCardSheet(): boolean {
    return this.editing || !this.settings.ready || this.displayedCards.length > 0;
  }

  // 仅剩少数卡片时将面板底色一路撑到屏幕底边，避免天色色晕硬切或面板底沿阴影落在悬浮栏上方。
  private sheetMinHeight(): number {
    if (this.pageHeight <= 0 || this.heroCollapsed) { return 0; }
    return Math.max(0, this.pageHeight - this.topInset - TAB_HEADER_HEIGHT - this.heroHeight);
  }

  private sheetBottomPadding(): number {
    return this.appStyle.floating ? FLOATING_BAR_INSET : 16;
  }

  @Builder
  DashboardContent() {
    Column() {
      // 外层用数值高度加裁剪驱动收起与展开，Visibility.None 会跳过 animateTo 直接瞬切。
      Stack({ alignContent: Alignment.Top }) {
        DashboardHero({
          visible: this.visible, interactive: !this.editing,
          motionEnabled: !this.reduceMotion,
          ambientActive: this.visible && !this.editing && !this.reduceMotion,
          profileLoaded: this.profileLoaded, profileReady: this.profileReady, profileId: this.profileId,
          scroll: this.heroScroll, entering: this.entering,
          latencyTesting: this.latencyTesting, latencyRevision: this.latencyRevision,
          onOpenNodes: (group: string): void => { this.onOpenNodes(group); },
          onTestLatency: (group: string): void => { this.onTestLatency(group); }
        })
          .width('100%')
          .constraintSize({ maxWidth: CONTENT_MAX_WIDTH })
          // 收起时固定内层为已测高度，避免外层高度归零把首屏文字和分段条压空。
          .height(this.heroCollapsed && this.heroHeight > 0 ? this.heroHeight : 'auto')
          .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER })
          .onSizeChange((_previous: SizeOptions, current: SizeOptions): void => {
            const height = Number(current.height);
            if (height > 0 && !this.heroCollapsed) { this.heroHeight = height; }
          })
      }
      .width('100%')
      .height(this.heroCollapsed ? 0 : (this.heroHeight > 0 ? this.heroHeight : 'auto'))
      .opacity(this.heroCollapsed ? 0 : 1)
      .translate({ y: this.heroCollapsed ? -24 : 0 })
      .clip(true)
      .hitTestBehavior(this.heroCollapsed ? HitTestMode.None : HitTestMode.Default)
      .accessibilityLevel(this.heroCollapsed ? 'no-hide-descendants' : 'auto')
      if (this.hasCardSheet()) {
        Column() {
          this.Cards()
        }
        .width('100%')
        .constraintSize({ minHeight: this.sheetMinHeight() })
        .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: PAGE_GUTTER, bottom: this.sheetBottomPadding() })
        .borderRadius({ topLeft: this.heroCollapsed ? 0 : SHEET_RADIUS, topRight: this.heroCollapsed ? 0 : SHEET_RADIUS })
        .backgroundColor(this.appStyle.palette.pageBackground)
        // 卡片面板顶边只保留发丝线区分层级，不对整块长容器加 24vp 模糊阴影，避免滚动时整屏高开销合成。
        .border({ width: { top: this.heroCollapsed ? 0 : 0.5 },
          color: this.heroCollapsed ? Color.Transparent : (this.appStyle.isDark ? '#0DFFFFFF' : '#0D141E3C') })
        .opacity(this.sheetShown ? 1 : 0)
        .translate({ y: this.sheetShown ? 0 : 28 })
        .onAppear((): void => {
          if (this.sheetShown) { return; }
          if (this.entering && !this.editing) {
            this.getUIContext().animateTo({
              duration: 600, delay: 360, curve: ENTER_SHEET_CURVE, expectedFrameRateRange: INTERACTIVE_FRAME_RATE
            }, (): void => {
              this.sheetShown = true;
            });
          } else {
            this.sheetShown = true;
          }
        })
      }
    }
    .width('100%')
  }

  @Builder
  AddButton() {
    Button({ type: ButtonType.Normal, stateEffect: true }) {
      Row({ space: 8 }) {
        AppGlyph({ name: 'add', iconSize: 20, iconColor: $r('sys.color.font_secondary') })
        Text($r('app.string.dash_add_cards'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(15)
          .fontWeight(600)
          .fontColor($r('sys.color.font_secondary'))
      }
    }
    .width('100%')
    .height(64)
    .backgroundColor(Color.Transparent)
    .borderRadius(24)
    .border({ width: 1.5, style: BorderStyle.Dashed, color: this.appStyle.isDark ? '#24FFFFFF' : '#29141E3C',
      radius: 24 })
    .onClick((): void => { if (this.drag.activeId === '') { this.addShown = true; } })
    .bindSheet($$this.addShown, this.AddSheet, {
      scrollSizeMode: ScrollSizeMode.CONTINUOUS,
      height: SheetSize.FIT_CONTENT, preferType: SheetType.BOTTOM, showClose: false,
      systemMaterial: this.appStyle.sheetMaterial()
    })
    .transition(this.reduceMotion ? TransitionEffect.IDENTITY : this.controlTransition)
  }

  @Builder
  AddSheet() {
    DashboardAddSheet({ cards: this.availableCards(), busy: this.settings.saving || this.settings.hasDraft,
      onAdd: (id: string): void => { this.addCard(id); } })
  }

  private skeletonHeight(id: string): number {
    if (dashboardCardHalf(id)) { return 138; }
    if (id === 'mode') { return 56; }
    if (id === 'exit') { return 138; }
    if (id === 'lan') { return 175; }
    if (id === 'groups') { return 170; }
    if (id === 'connections') { return 188; }
    if (id === 'memory') { return 108; }
    return 132;
  }

  @Builder
  SkeletonCard(id: string) {
    Column({ space: 14 }) {
      Row().width(76).height(14).borderRadius(4).backgroundColor(this.appStyle.palette.track)
      Column({ space: 8 }) {
        Row().width('68%').height(18).borderRadius(5).backgroundColor(this.appStyle.palette.track)
        Row().width('48%').height(13).borderRadius(4).backgroundColor(this.appStyle.palette.track)
      }
      .alignItems(HorizontalAlign.Start)
      .width('100%')
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .height(this.skeletonHeight(id))
    .attributeModifier(DASHBOARD_CARD)
    .backgroundColor(this.appStyle.palette.cardBackground)
    .opacity(0.6)
  }

  @Builder
  Cards() {
    if (this.settings.ready) {
      Column({ space: 12 }) {
        Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween, alignItems: ItemAlign.Stretch,
          space: { cross: LengthMetrics.vp(CARD_GAP) } }) {
          ForEach(this.displayedCards, (id: string): void => {
            Row() { this.EditableCard(id) }
              .id(dashboardCardNodeId(id))
              .width(dashboardCardHalf(id) ? `calc(50% - ${CARD_GAP / 2}vp)` : '100%')
              .translate({ x: this.drag.motion(id).x, y: this.drag.motion(id).y })
              .zIndex(this.drag.motion(id).raised ? 10 : 0)
          }, (id: string): string => id)
        }
        .width('100%')
        .id(DASHBOARD_GRID_ID)
        // 卡片网格始终高于其后的添加按钮，拖到底部时浮起卡片不被虚线框压住。
        .zIndex(1)
        if (this.editing) {
          this.AddButton()
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: CONTENT_MAX_WIDTH })
    } else if (this.settings.failure === '') {
      // 首次读取布局配置期间用与真实卡片同版式的骨架占位，避免居中转圈突然撑开。
      Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween, alignItems: ItemAlign.Stretch,
        space: { cross: LengthMetrics.vp(CARD_GAP) } }) {
        ForEach(this.displayedCards, (id: string): void => {
          Row() { this.SkeletonCard(id) }
            .width(dashboardCardHalf(id) ? `calc(50% - ${CARD_GAP / 2}vp)` : '100%')
        }, (id: string): string => id)
      }
      .width('100%')
      .constraintSize({ maxWidth: CONTENT_MAX_WIDTH })
    } else {
      Column() {
        Row({ space: 8 }) {
          Text($r('app.string.dash_save_failed'))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(14)
            .lineHeight(20)
            .height(20)
            .fontColor($r('app.color.status_error'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          Text($r('app.string.dash_retry'))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(14)
            .lineHeight(20)
            .height(20)
            .fontWeight(600)
            .fontColor(this.appStyle.palette.brand)
            .maxLines(1)
        }
        .width('100%')
      }
      .width('100%')
      .constraintSize({ maxWidth: CONTENT_MAX_WIDTH, minHeight: 72 })
      .justifyContent(FlexAlign.Center)
      .attributeModifier(DASHBOARD_CARD)
      .backgroundColor(this.appStyle.palette.cardBackground)
      .onClick((): void => { this.loadSettings(); })
    }
  }

  // 使用自定义标题栏保持节点稳定挂载：HDS 原生 title/menus 切换会重建标题栏，导致「完成」按钮闪跳。
  @Builder
  HomeTitleBar() {
    Row({ space: HEADER_GAP }) {
      Stack({ alignContent: Alignment.Start }) {
        Row({ space: HEADER_GAP }) {
          Text($r('app.string.tab_home'))
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(TAB_TITLE_SIZE)
            .lineHeight(TAB_TITLE_LINE_HEIGHT)
            .fontWeight(600)
            .fontColor($r('sys.color.font_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .flexShrink(1)
          DashboardMiniRate({ motionEnabled: !this.reduceMotion })
        }
        .opacity(this.editing ? 0 : 1)
        .hitTestBehavior(HitTestMode.None)
        .accessibilityLevel(this.editing ? 'no-hide-descendants' : 'auto')
        Text($r('app.string.dash_edit_cards'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(TAB_TITLE_SIZE)
          .lineHeight(TAB_TITLE_LINE_HEIGHT)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .opacity(this.editing ? 1 : 0)
          .accessibilityLevel(this.editing ? 'auto' : 'no')
      }
      .flexShrink(1)
      Blank()
        .layoutWeight(1)
      Stack({ alignContent: Alignment.End }) {
        Row({ space: HEADER_GAP }) {
          DashboardLiveStatus({ visible: this.visible && !this.editing,
            onOpenResources: (): void => { if (!this.editing) { this.onOpenResources(); } } })
          Button({ type: ButtonType.Circle }) {
            Stack() {
              SymbolIcon({ symbol: $r('sys.symbol.waveform_path_ecg_square'), iconSize: HEADER_ICON_SIZE, iconColor: $r('sys.color.icon_primary') })
            }
            .width('100%')
            .height('100%')
            .backgroundColor($r('sys.color.comp_background_tertiary'))
          }
          .attributeModifier(HEADER_ACTION)
          .backgroundColor(Color.Transparent)
          .clip(true)
          .systemMaterial(this.appStyle.headerMaterial())
          .accessibilityText($r('app.string.dash_records'))
          .onClick((): void => { if (!this.editing) { this.onOpenDiagnostic('live'); } })
          // 内层补底色：ArkUI 响应式更新重跑 systemMaterial 时会清掉 Button 自身底色，导致编辑键比相邻键更白。
          Button({ type: ButtonType.Circle }) {
            Stack() {
              SymbolIcon({ symbol: $r('sys.symbol.pencil_line'), iconSize: HEADER_ICON_SIZE, iconColor: $r('sys.color.icon_primary') })
                .opacity(this.canEditCards() ? 1 : 0.4)
            }
            .width('100%')
            .height('100%')
            .backgroundColor($r('sys.color.comp_background_tertiary'))
          }
          .attributeModifier(HEADER_ACTION)
          .backgroundColor(Color.Transparent)
          .clip(true)
          .systemMaterial(this.appStyle.headerMaterial())
          .accessibilityText(uiResourceText(this.getUIContext(),
            !this.settings.ready && this.settings.failure !== '' ? $r('app.string.dash_retry') :
              $r('app.string.dash_edit_cards')))
          .onClick((): void => { if (!this.editing && this.canEditCards()) { this.editCards(); } })
        }
        .opacity(this.editing ? 0 : 1)
        .scale({ x: this.editing ? 0.88 : 1, y: this.editing ? 0.88 : 1 })
        .hitTestBehavior(this.editing ? HitTestMode.None : HitTestMode.Default)
        .accessibilityLevel(this.editing ? 'no-hide-descendants' : 'auto')
        // 文案固定为「完成」：拖动落定会触发保存，若随 saving 换成「保存中」，按钮宽度跟着变、会闪一下。
        Button($r('app.string.dash_done'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(15)
          .fontWeight(600)
          .height(38)
          .constraintSize({ minWidth: 74 })
          .padding({ left: 18, right: 18 })
          .backgroundColor(this.appStyle.palette.brand)
          .fontColor(this.appStyle.palette.onBrand)
          .stateEffect(!this.settings.saving)
          .opacity(this.editing ? 1 : 0)
          .scale({ x: this.editing ? 1 : 0.88, y: this.editing ? 1 : 0.88 })
          .hitTestBehavior(this.editing && !this.settings.saving ? HitTestMode.Default : HitTestMode.None)
          .accessibilityLevel(this.editing ? 'auto' : 'no-hide-descendants')
          .onClick((): void => { if (this.editing) { this.editCards(); } })
      }
    }
    .width('100%')
    .height(TAB_HEADER_HEIGHT)
    .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER })
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      DashboardSky({ power: this.link.power, contentTop: this.topInset + TAB_HEADER_HEIGHT, skyWidth: this.pageWidth,
        motionEnabled: !this.reduceMotion, ambientActive: this.visible && !this.reduceMotion,
        entering: this.entering, scroll: this.heroScroll })
        .opacity(this.heroCollapsed ? 0 : 1)
      TabPage({ customTitle: true, titleContent: (): void => this.HomeTitleBar(),
        topInset: this.topInset, scroller: this.scroller, content: (): void => this.DashboardContent(),
        gutter: 0, contentOwnsBottomInset: true,
        onScrollOffset: (offset: number): void => { this.trackScroll(offset); } })
    }
    .id(PAGE_ID)
    .width('100%')
    .height('100%')
    .onSizeChange((_previous: SizeOptions, current: SizeOptions): void => {
      this.pageWidth = Number(current.width);
      this.pageHeight = Number(current.height);
    })
  }
}
