import { common } from '@kit.AbilityKit';
import { AnimatorOptions, AnimatorResult, DrawContext, FrameNode, NodeController, RenderNode, Size, UIContext, curves } from '@kit.ArkUI';
import { systemDateTime } from '@kit.BasicServicesKit';
import { image } from '@kit.ImageKit';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { SymbolIcon } from '../../components/SymbolIcon';
import { WindowInsets, windowInsets } from '../../components/WindowInsets';
import { ContributorAvatar } from './ContributorAvatar';
import { ContributorAvatarStore, contributorAvatars } from './ContributorAvatars';
import { ReplayLayout } from './ContributorLayout';
import {
  ContributorPerson, ContributorsBundle, buildContributorPeople, contributorTotals
} from './ContributorsData';
import { ReplayModel, ReplayPerson } from './ContributorReplayModel';
import { ReplayCue, ReplayCueEvent, ReplayScene } from './ContributorReplayScene';
import { ReplaySound } from './ContributorReplaySound';

// 用户上次选的声音开关：默认打开，本次运行内记住
let soundPreferred: boolean = true;

// 不锁定 min=120，兼顾 120Hz 满帧与 Code Linter 的高负载帧率约束。
// 按住画布多久进入读名字。
const READ_HOLD_MS = 300;
const HIGH_FRAME_RATE: ExpectedFrameRateRange = { min: 60, max: 120, expected: 120 };
const CLOCK_SYNC_MS = 50;
const SHEET_HIDDEN_OFFSET = 420;

function monotonicNs(): number {
  try {
    return systemDateTime.getUptime(systemDateTime.TimeType.ACTIVE, true);
  } catch (_error) {
    return Date.now() * 1e6;
  }
}

/** 直接向 Rosen RenderNode 录制原生 Drawing 指令，避免全屏 Canvas2D 离屏缓冲与清屏开销。 */
class ReplayRenderNode extends RenderNode {
  scene: ReplayScene | undefined = undefined;

  draw(context: DrawContext): void {
    const scene = this.scene;
    if (scene === undefined) {
      return;
    }
    const px = context.sizeInPixel;
    scene.draw(context.canvas, px.width, px.height);
  }
}

class ReplayNodeController extends NodeController {
  readonly renderNode: ReplayRenderNode = new ReplayRenderNode();
  private rootNode: FrameNode | null = null;
  private readonly onResize: (width: number, height: number) => void;

  constructor(onResize: (width: number, height: number) => void) {
    super();
    this.onResize = onResize;
    this.renderNode.clipToFrame = false;
  }

  makeNode(uiContext: UIContext): FrameNode | null {
    this.rootNode = new FrameNode(uiContext);
    const host = this.rootNode.getRenderNode();
    if (host !== null) {
      try {
        host.appendChild(this.renderNode);
      } catch (_error) {
        // 节点已挂载或正在释放时忽略。
      }
    }
    return this.rootNode;
  }

  aboutToResize(size: Size): void {
    if (size.width <= 0 || size.height <= 0) {
      return;
    }
    this.renderNode.frame = { x: 0, y: 0, width: size.width, height: size.height };
    this.onResize(size.width, size.height);
    this.renderNode.invalidate();
  }

  invalidate(): void {
    this.renderNode.invalidate();
  }

  dispose(): void {
    this.renderNode.scene = undefined;
    this.renderNode.dispose();
    if (this.rootNode !== null) {
      this.rootNode.dispose();
      this.rootNode = null;
    }
  }
}

/** 回顾进度（毫秒）。只有时间轴读它，主体不跟着每帧重建。 */
@ObservedV2
class ReplayClock {
  @Trace value: number = 0;
}

@ComponentV2
struct ReplayTimeline {
  @Param @Require clock: ReplayClock;
  @Param endAt: number = 1;
  @Param isPlaying: boolean = true;
  @Param showSlider: boolean = true;
  @Event onToggle: () => void = (): void => {};
  @Event onSeek: (value: number, mode: SliderChangeMode) => void = (): void => {};

  build() {
    Row({ space: 4 }) {
      Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.NORMAL }) {
        SymbolIcon({
          symbol: this.clock.value > this.endAt ? $r('sys.symbol.arrow_clockwise') :
            this.isPlaying ? $r('sys.symbol.pause_fill') : $r('sys.symbol.play_fill'),
          iconSize: 18,
          iconColor: '#FFFFFF'
        })
      }
      .width(44)
      .height(44)
      .backgroundColor('#2EFFFFFF')
      .accessibilityText(this.isPlaying ? $r('app.string.contributors_replay_pause') :
        $r('app.string.contributors_replay_play'))
      .onClick((): void => this.onToggle())
      if (this.showSlider) {
        Slider({ value: this.clock.value, min: 0, max: this.endAt, step: 1, style: SliderStyle.OutSet })
          .layoutWeight(1)
          .trackColor('#3DFFFFFF')
          .selectedColor('#FFFFFF')
          .blockColor('#FFFFFF')
          .trackThickness(4)
          .accessibilityText($r('app.string.contributors_replay_timeline'))
          .onChange((value: number, mode: SliderChangeMode): void => {
            this.onSeek(value, mode);
          })
      } else {
        Blank()
      }
    }
    .width('100%')
    .padding({ left: 12, right: 12 })
    .height(60)
    .alignItems(VerticalAlign.Top)
  }
}

function dayNumber(date: string): number {
  const parts = date.split('-');
  if (parts.length !== 3) {
    return NaN;
  }
  return Date.UTC(Number(parts[0]), Number(parts[1]) - 1, Number(parts[2])) / 86400000;
}

function dotted(date: string): string {
  return date.replace(new RegExp('-', 'g'), '.');
}

/**
 * 贡献回顾：按首次出现的日期，贡献者头像依次登场，再拆成方块拼成软件图标；
 * 手指划过方块会被推开，点一块看是谁，底部时间轴可以回到任意一刻。
 * 背景由外层的展开容器提供，这里是透明的。
 */
@ComponentV2
export struct ContributorReplay {
  @Local private appStyle: AppearanceState = appAppearance;
  @Local private avatars: ContributorAvatarStore = contributorAvatars;
  @Local private insets: WindowInsets = windowInsets();
  @Param @Require bundle: ContributorsBundle;
  @Param foreground: boolean = true;
  @Param reduceMotion: boolean = false;
  // 从名单进来时直接选中的人（ContributorPerson.key），空串表示从头播放
  @Param focusKey: string = '';
  @Event onClose: () => void = (): void => {};
  @Local private arrived: number = 0;
  @Local private commits: number = 0;
  @Local private issues: number = 0;
  @Local private latestIndex: number = -1;
  @Local private phase: number = 0;
  @Local private selectedIndex: number = -1;
  @Local private isPlaying: boolean = true;
  private clock: ReplayClock = new ReplayClock();
  private lastClockAtMs: number = 0;
  private mounted: boolean = false;
  @Local private soundOn: boolean = false;
  private sound: ReplaySound = new ReplaySound();
  private bedSlot: number = -1;
  private lastScrubTickAt: number = 0;
  // 按住画布 0.3 秒进入「读名字」：计时器、是否已进入、按下位置
  private readTimer: number = -1;
  private readActive: boolean = false;
  private touchDownX: number = 0;
  private touchDownY: number = 0;
  @Local private replayLayout: ReplayLayout = new ReplayLayout(0, 0, false, 0, 0);
  @Local private touched: boolean = false;
  @Local private sheetOffset: number = SHEET_HIDDEN_OFFSET;
  @Local private shownIndex: number = -1;
  private people: ContributorPerson[] = [];
  private model: ReplayModel | undefined = undefined;
  private scene: ReplayScene | undefined = undefined;
  private avatarRefs: Array<image.PixelMap | undefined> = [];
  private personDoneAt: Float64Array = new Float64Array(0);
  private cumCommits: Int32Array = new Int32Array(0);
  private cumIssues: Int32Array = new Int32Array(0);
  private cachedSpanDays: number = 0;
  private cachedTotalCommits: number = 0;
  private cachedTotalIssues: number = 0;
  private frameAnimator: AnimatorResult | undefined = undefined;
  private syncRunning: boolean = false;
  private waitingForSound: boolean = false;
  private lastFrameNs: number = 0;
  private lastTouchMs: number = 0;
  private alive: boolean = false;
  private nodeController: ReplayNodeController = new ReplayNodeController((width: number, height: number): void => {
    this.layoutReplay(width, height);
  });

  private layoutReplay(width: number, height: number): void {
    const ui = this.getUIContext();
    this.replayLayout = new ReplayLayout(width, height, this.insets.wide,
      ui.px2vp(this.insets.top), ui.px2vp(this.insets.bottom));
    this.scene?.resize(this.replayLayout, ui.vp2px(1));
  }

  @Monitor('insets.wide', 'insets.top', 'insets.bottom')
  onReplayInsetsChanged(): void {
    if (this.replayLayout.width > 0 && this.alive) {
      this.layoutReplay(this.replayLayout.width, this.replayLayout.height);
      this.nodeController.invalidate();
    }
  }

  aboutToAppear(): void {
    this.alive = true;
    this.people = buildContributorPeople(this.bundle);
    if (this.people.length === 0) {
      return;
    }
    this.cachedSpanDays = this.computeSpanDays();
    const totals = contributorTotals(this.bundle);
    this.cachedTotalCommits = totals.commits;
    this.cachedTotalIssues = totals.issues;

    const model = new ReplayModel(this.people);
    this.model = model;
    const count = model.people.length;
    this.personDoneAt = new Float64Array(count);
    this.cumCommits = new Int32Array(count);
    this.cumIssues = new Int32Array(count);
    this.avatarRefs = [];
    let focus = -1;
    let sumCommits = 0;
    let sumIssues = 0;
    for (let i = 0; i < count; i++) {
      const entry = model.people[i];
      if (entry.person.key === this.focusKey) {
        focus = entry.index;
      }
      this.personDoneAt[i] = entry.arriveAt + 800;
      sumCommits += entry.person.codeCount;
      sumIssues += entry.person.issueCount;
      this.cumCommits[i] = sumCommits;
      this.cumIssues[i] = sumIssues;
      this.avatarRefs.push(undefined);
    }

    const startAt = this.reduceMotion || focus >= 0 ? model.endAt + 200 : 0;
    const scene = new ReplayScene(model, startAt, this.reduceMotion);
    scene.selected = focus;
    this.scene = scene;
    this.nodeController.renderNode.scene = scene;
    this.isPlaying = scene.playing;
    this.touched = focus >= 0;
    this.clock.value = startAt;
    this.syncAvatars();
    if (focus >= 0) {
      this.showSheet(focus);
    }
    this.syncState(0, true);
    this.initFrameAnimator();
    if (soundPreferred && startAt === 0 && !this.reduceMotion) {
      // 从头带声播放时先等开场音效解码完再起帧循环，避免首段和弦与第一位登场音被跳过。
      this.waitingForSound = true;
    }
    this.updateFrameLoop();
    if (soundPreferred) {
      this.enableSound(false);
    }
  }

  aboutToDisappear(): void {
    this.alive = false;
    this.waitingForSound = false;
    this.disarmRead();
    this.mounted = false;
    this.releaseFrameAnimator();
    this.sound.release();
    this.nodeController.dispose();
    this.scene?.release();
    this.scene = undefined;
    this.avatarRefs = [];
  }

  @Monitor('foreground')
  onForegroundChanged(): void {
    this.updateFrameLoop();
  }

  @Monitor('avatars.version', 'appStyle.fontFamily')
  onAvatarsChanged(): void {
    if (this.syncAvatars()) {
      this.nodeController.invalidate();
    }
  }

  // 走 UIContext.createAnimator 绑定窗口动画帧率投票（实测独立 displaySync 在 LTPO 触控升频结束后会被拉回 60Hz）。
  private initFrameAnimator(): void {
    const options: AnimatorOptions = {
      duration: 1000,
      easing: 'linear',
      delay: 0,
      fill: 'none',
      direction: 'normal',
      iterations: -1,
      begin: 0,
      end: 1000
    };
    try {
      const animator = this.getUIContext().createAnimator(options);
      animator.setExpectedFrameRateRange(HIGH_FRAME_RATE);
      animator.onFrame = (_progress: number): void => {
        this.tick(monotonicNs());
      };
      this.frameAnimator = animator;
    } catch (_error) {
      this.frameAnimator = undefined;
    }
  }

  private releaseFrameAnimator(): void {
    const animator = this.frameAnimator;
    this.frameAnimator = undefined;
    if (animator !== undefined) {
      animator.onFrame = (_progress: number): void => {};
      animator.cancel();
      this.syncRunning = false;
    }
  }

  private updateFrameLoop(): void {
    const animator = this.frameAnimator;
    const scene = this.scene;
    if (animator === undefined || scene === undefined) {
      return;
    }
    const shouldRun = this.alive && this.foreground && !this.waitingForSound && scene.needsAnimation();
    if (shouldRun && !this.syncRunning) {
      this.lastFrameNs = 0;
      this.syncRunning = true;
      animator.setExpectedFrameRateRange(HIGH_FRAME_RATE);
      animator.play();
    } else if (!shouldRun && this.syncRunning) {
      animator.pause();
      this.syncRunning = false;
    }
  }

  private wakeFrames(): void {
    this.nodeController.invalidate();
    this.updateFrameLoop();
  }

  // ---------- 头像位图（按人增量更新） ----------
  private syncAvatars(): boolean {
    const scene = this.scene;
    const model = this.model;
    if (scene === undefined || model === undefined) {
      return false;
    }
    const count = model.people.length;
    for (let i = 0; i < count; i++) {
      this.avatarRefs[i] = this.avatars.get(model.people[i].person.login);
    }
    return scene.syncAvatars(this.avatarRefs, this.appStyle.fontFamily);
  }

  // ---------- VSync 逐帧 ----------
  private tick(timestampNs: number): void {
    const scene = this.scene;
    if (!this.alive || scene === undefined) {
      return;
    }
    let deltaMs = 0;
    if (this.lastFrameNs > 0 && timestampNs > this.lastFrameNs) {
      deltaMs = (timestampNs - this.lastFrameNs) * 1e-6;
      if (deltaMs > 50) {
        deltaMs = 50;
      }
    }
    this.lastFrameNs = timestampNs;
    const cues = scene.step(deltaMs);
    if (this.soundOn) {
      this.playCues(cues, scene);
    }
    this.nodeController.invalidate();
    this.syncState(timestampNs * 1e-6, false);
    if (!scene.needsAnimation()) {
      this.updateFrameLoop();
    }
  }

  // ---------- 声音 ----------
  private panOf(entry: ReplayPerson): number {
    return Math.max(-1, Math.min(1, Math.cos(entry.angle) * entry.radiusX / 200));
  }

  private isMajor(person: ContributorPerson): boolean {
    return person.codeCount + person.issueCount >= 100;
  }

  private playCues(cues: ReplayCueEvent[], scene: ReplayScene): void {
    const model = this.model;
    if (model === undefined) {
      return;
    }
    for (const cue of cues) {
      if (cue.kind === ReplayCue.Arrive) {
        const entry = model.people[cue.personIndex];
        this.sound.arrive(entry.index, this.panOf(entry), this.isMajor(entry.person));
      } else if (cue.kind === ReplayCue.Assemble) {
        this.sound.assemble();
      } else if (cue.kind === ReplayCue.Land) {
        this.sound.land(cue.count);
      } else if (cue.kind === ReplayCue.Finish) {
        this.sound.finish();
      }
    }
    // 铺底和弦每 3.2 秒换一次，拼完后再延 3 秒；之后不再响（省电）
    if (scene.playing && !scene.scrubbing && scene.elapsed < model.endAt + 3000) {
      const slot = Math.floor(scene.elapsed / 3200);
      if (slot !== this.bedSlot && this.sound.bed(slot)) {
        this.bedSlot = slot;
      }
    }
    this.sound.setRustle(scene.rustleLevel());
  }

  private async enableSound(confirm: boolean): Promise<void> {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.soundOn = true;
    this.bedSlot = -1;
    try {
      const ready = await this.sound.prepare(context);
      if (!this.alive) {
        return;
      }
      if (ready) {
        if (confirm && this.soundOn) {
          this.sound.blip();
        }
      } else {
        this.soundOn = false;
      }
    } finally {
      if (this.waitingForSound) {
        this.waitingForSound = false;
        this.updateFrameLoop();
      }
    }
  }

  private toggleSound(): void {
    if (this.soundOn) {
      this.soundOn = false;
      soundPreferred = false;
      this.sound.hush();
      if (this.waitingForSound) {
        this.waitingForSound = false;
        this.updateFrameLoop();
      }
      return;
    }
    soundPreferred = true;
    this.enableSound(true);
  }

  // 只在值变了才写状态，避免每帧触发界面重建；personDoneAt 单调递增，按当前 arrived 就地前移/回退。
  private syncState(nowMs: number, forceClock: boolean): void {
    const scene = this.scene;
    const model = this.model;
    if (scene === undefined || model === undefined) {
      return;
    }
    const el = scene.elapsed;
    const done = this.personDoneAt;
    const total = done.length;
    let arrived = this.arrived;
    if (arrived > total) {
      arrived = total;
    }
    while (arrived < total && el >= done[arrived]) {
      arrived++;
    }
    while (arrived > 0 && el < done[arrived - 1]) {
      arrived--;
    }
    const latest = arrived - 1;
    const commits = latest >= 0 ? this.cumCommits[latest] : 0;
    const issues = latest >= 0 ? this.cumIssues[latest] : 0;
    const phase = el >= model.landedAt ? 2 : (el >= model.assembleAt ? 1 : 0);
    if (this.arrived !== arrived) {
      this.arrived = arrived;
    }
    if (this.commits !== commits) {
      this.commits = commits;
    }
    if (this.issues !== issues) {
      this.issues = issues;
    }
    if (this.latestIndex !== latest) {
      this.latestIndex = latest;
    }
    if (this.phase !== phase) {
      this.phase = phase;
    }
    if (this.isPlaying !== scene.playing) {
      this.isPlaying = scene.playing;
    }
    if (!scene.scrubbing && (forceClock || nowMs - this.lastClockAtMs >= CLOCK_SYNC_MS || nowMs < this.lastClockAtMs)) {
      this.lastClockAtMs = nowMs;
      const value = Math.round(el);
      if (this.clock.value !== value) {
        this.clock.value = value;
      }
    }
  }

  private armRead(): void {
    this.disarmRead();
    this.readTimer = setTimeout((): void => {
      this.readTimer = -1;
      const scene = this.scene;
      if (scene === undefined || !this.alive) {
        return;
      }
      const person = scene.beginRead();
      if (person >= 0) {
        this.readActive = true;
        this.pingPerson(person);
        this.wakeFrames();
      }
    }, READ_HOLD_MS);
  }

  private disarmRead(): void {
    if (this.readTimer >= 0) {
      clearTimeout(this.readTimer);
      this.readTimer = -1;
    }
  }

  // 头像条按住预览：他的方块在图标里亮起，松手恢复；点一下才是选中。
  private previewPerson(person: ContributorPerson, on: boolean): void {
    const scene = this.scene;
    const model = this.model;
    if (scene === undefined || model === undefined) {
      return;
    }
    scene.preview = on ? model.people.findIndex((entry: ReplayPerson): boolean => entry.person.key === person.key) : -1;
    this.wakeFrames();
  }

  // ---------- 选中与详情卡 ----------
  private select(index: number): void {
    const scene = this.scene;
    if (scene === undefined) {
      return;
    }
    const next = scene.selected === index ? -1 : index;
    scene.selected = next;
    this.selectedIndex = next;
    this.touched = true;
    this.wakeFrames();
    if (next >= 0) {
      this.pingPerson(next);
      this.showSheet(next);
    } else {
      this.hideSheet();
    }
  }

  private pingPerson(index: number): void {
    const model = this.model;
    if (!this.soundOn || model === undefined) {
      return;
    }
    const entry = model.people[index];
    this.sound.ping(index, this.panOf(entry), this.isMajor(entry.person));
  }

  private showSheet(index: number): void {
    this.shownIndex = index;
    this.selectedIndex = index;
    if (this.reduceMotion) {
      this.sheetOffset = 0;
      return;
    }
    this.getUIContext().animateTo({
      duration: 500,
      curve: curves.cubicBezierCurve(0.2, 0.9, 0.25, 1),
      expectedFrameRateRange: HIGH_FRAME_RATE
    }, (): void => {
      this.sheetOffset = 0;
    });
  }

  private hideSheet(): void {
    this.selectedIndex = -1;
    if (this.reduceMotion) {
      this.sheetOffset = SHEET_HIDDEN_OFFSET;
      return;
    }
    this.getUIContext().animateTo({
      duration: 320,
      curve: Curve.EaseIn,
      expectedFrameRateRange: HIGH_FRAME_RATE
    }, (): void => {
      this.sheetOffset = SHEET_HIDDEN_OFFSET;
    });
  }

  private step(direction: number): void {
    const model = this.model;
    const scene = this.scene;
    if (model === undefined || scene === undefined) {
      return;
    }
    const order = model.clockOrder;
    const at = Math.max(0, order.indexOf(scene.selected));
    const next = order[(at + direction + order.length) % order.length];
    scene.selected = next;
    this.shownIndex = next;
    this.selectedIndex = next;
    this.wakeFrames();
    this.pingPerson(next);
  }

  // 滑块的值被程序更新（跟着播放走）时也会回调 End：没有先 Begin 的 End 和 Moving 一律忽略，只响应真正的拖动。
  private seekFromSlider(value: number, mode: SliderChangeMode): void {
    const scene = this.scene;
    if (scene === undefined) {
      return;
    }
    if (mode === SliderChangeMode.Begin) {
      scene.scrubbing = true;
    } else if (!scene.scrubbing && mode !== SliderChangeMode.Click) {
      return;
    }
    if (mode === SliderChangeMode.End) {
      scene.scrubbing = false;
      this.syncState(this.lastFrameNs * 1e-6, true);
      this.wakeFrames();
      return;
    }
    const before = scene.elapsed;
    this.waitingForSound = false;
    scene.playing = false;
    scene.seek(value);
    this.scrubSound(before, value);
    this.clock.value = value;
    this.syncState(this.lastFrameNs * 1e-6, false);
    this.wakeFrames();
    if (!this.touched) {
      this.touched = true;
    }
    if (this.selectedIndex >= 0) {
      this.hideSheet();
    }
  }

  // 拖时间轴经过每位加入的点，轻「嗒」一声
  private scrubSound(from: number, to: number): void {
    const model = this.model;
    const now = Date.now();
    if (!this.soundOn || model === undefined || now - this.lastScrubTickAt < 80) {
      return;
    }
    for (const entry of model.people) {
      const at = entry.arriveAt + 800;
      if ((from < at) !== (to < at)) {
        this.lastScrubTickAt = now;
        this.sound.scrubTick(entry.index, this.panOf(entry));
        return;
      }
    }
  }

  private togglePlay(): void {
    const scene = this.scene;
    const model = this.model;
    if (scene === undefined || model === undefined) {
      return;
    }
    this.waitingForSound = false;
    if (scene.elapsed >= model.endAt) {
      scene.restart();
      this.bedSlot = -1;
      this.touched = false;
      this.hideSheet();
      this.syncState(this.lastFrameNs * 1e-6, true);
    } else {
      scene.playing = !scene.playing;
    }
    this.isPlaying = scene.playing;
    this.wakeFrames();
  }

  private shownPerson(): ContributorPerson | undefined {
    const model = this.model;
    if (model === undefined || this.shownIndex < 0 || this.shownIndex >= model.people.length) {
      return undefined;
    }
    return model.people[this.shownIndex].person;
  }

  private openGithub(): void {
    const person = this.shownPerson();
    if (person === undefined || person.login === '') {
      return;
    }
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    context.openLink(`https://github.com/${person.login}`).catch((): void => {});
  }

  // ---------- 文案 ----------
  private computeSpanDays(): number {
    let first = '';
    for (const person of this.people) {
      if (person.firstAt !== '' && (first === '' || person.firstAt < first)) {
        first = person.firstAt;
      }
    }
    const last = this.bundle.generatedAt !== '' ? this.bundle.generatedAt : first;
    const days = dayNumber(last) - dayNumber(first);
    return Number.isFinite(days) ? Math.max(1, Math.round(days)) : 0;
  }

  private latestDate(): string {
    const model = this.model;
    if (model === undefined) {
      return '';
    }
    const at = this.latestIndex >= 0 ? this.latestIndex : 0;
    return dotted(model.people[at].person.firstAt);
  }

  @Builder
  HeaderBlock() {
    Column({ space: 2 }) {
      if (this.phase === 2) {
        Text(this.cachedSpanDays > 0 ?
          $r('app.string.contributors_replay_days', this.cachedSpanDays) : $r('app.string.contributors_replay_subtitle'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(12)
          .fontColor('#BDD6FF')
        Text(this.people.length === 1 ?
          $r('app.string.contributors_solo_title') : $r('app.string.contributors_thank_title', this.people.length))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(30)
          .lineHeight(38)
          .fontWeight(700)
          .fontColor('#FFFFFF')
          .maxLines(1)
        Text($r('app.string.contributors_totals', this.cachedTotalCommits, this.cachedTotalIssues))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(14)
          .lineHeight(20)
          .fontColor('#E4EEFF')
      } else {
        Text($r('app.string.contributors_replay_subtitle'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(12)
          .fontColor('#BDD6FF')
        Text(this.latestDate() !== '' ? this.latestDate() : 'ArkClash')
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(30)
          .lineHeight(38)
          .fontWeight(700)
          .fontFeature('"tnum" on')
          .fontColor('#FFFFFF')
        if (this.phase === 0) {
          Row({ space: 14 }) {
            this.StatItem(0, $r('app.string.contributors_stat_people'))
            this.StatItem(1, $r('app.string.contributors_stat_commits'))
            this.StatItem(2, $r('app.string.contributors_stat_issues'))
          }
          .margin({ top: 6 })
        }
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .opacity(this.selectedIndex >= 0 ? 0 : 1)
    .animation({ duration: this.reduceMotion ? 0 : 250, curve: Curve.EaseOut })
  }

  @Builder
  StatItem(kind: number, label: ResourceStr) {
    Row({ space: 4 }) {
      Text(`${kind === 0 ? this.arrived : kind === 1 ? this.commits : this.issues}`)
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(16)
        .fontWeight(600)
        .fontFeature('"tnum" on')
        .fontColor('#FFFFFF')
      Text(label)
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(13)
        .fontColor('#D6E6FF')
    }
  }

  @Builder
  CircleAction(symbol: Resource, label: Resource, accent: boolean, action: () => void) {
    Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.NORMAL }) {
      SymbolIcon({ symbol: symbol, iconSize: 20, iconColor: accent ? '#0A3FB0' : '#FFFFFF' })
    }
    .width(44)
    .height(44)
    .backgroundColor(accent ? '#FFFFFF' : '#2EFFFFFF')
    .accessibilityText(label)
    .onClick(action)
  }

  @Builder
  SoundButton() {
    Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.NORMAL }) {
      SymbolIcon({
        symbol: this.soundOn ? $r('sys.symbol.speaker_wave_2_fill') : $r('sys.symbol.speaker_slash_fill'),
        iconSize: 20,
        iconColor: this.soundOn ? '#0A3FB0' : '#FFFFFF'
      })
    }
    .width(44)
    .height(44)
    .backgroundColor(this.soundOn ? '#FFFFFF' : '#2EFFFFFF')
    .accessibilityText(this.soundOn ? $r('app.string.contributors_replay_sound_off') :
      $r('app.string.contributors_replay_sound_on'))
    .onClick((): void => {
      this.toggleSound();
    })
  }

  @Builder
  AvatarStrip() {
    List({ space: 10 }) {
      ForEach(this.people, (person: ContributorPerson) => {
        ListItem() {
          Column({ space: 4 }) {
            ContributorAvatar({
              name: person.name,
              login: person.login,
              tint: person.color,
              avatarSize: 44,
              ringWidth: 2,
              ringColor: '#F2FFFFFF',
              ringDashed: person.codeCount === 0
            })
            Text(person.name)
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(10.5)
              .fontColor('#F0F6FF')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width(56)
              .textAlign(TextAlign.Center)
          }
          .onTouch((event: TouchEvent): void => {
            if (event.type === TouchType.Down) {
              this.previewPerson(person, true);
            } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
              this.previewPerson(person, false);
            }
          })
          .onClick((): void => {
            const model = this.model;
            if (model !== undefined) {
              this.select(model.people.findIndex((entry: ReplayPerson): boolean => entry.person.key === person.key));
            }
          })
        }
      }, (person: ContributorPerson): string => person.key)
    }
    .listDirection(Axis.Horizontal)
    .scrollBar(BarState.Off)
    .width('100%')
    .height(76)
    .contentStartOffset(this.insets.wide ? 12 : 20)
    .contentEndOffset(this.insets.wide ? 12 : 20)
    .alignListItem(ListItemAlign.Center)
    .opacity(this.phase === 2 && this.selectedIndex < 0 ? 1 : 0)
    .hitTestBehavior(this.phase === 2 && this.selectedIndex < 0 ? HitTestMode.Default : HitTestMode.None)
    .animation({ duration: this.reduceMotion ? 0 : 300, curve: Curve.EaseOut })
    .margin({ bottom: this.insets.wide ? 8 : 0 })
  }

  @Builder
  DetailSheet() {
    Column() {
      if (this.shownPerson() !== undefined) {
        Row({ space: 12 }) {
          ContributorAvatar({
            name: this.shownPerson()!.name,
            login: this.shownPerson()!.login,
            tint: this.shownPerson()!.color,
            avatarSize: 52
          })
          Column({ space: 2 }) {
            Text(this.shownPerson()!.name)
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(20)
              .lineHeight(26)
              .fontWeight(700)
              .fontColor($r('sys.color.font_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Row({ space: 6 }) {
              if (this.shownPerson()!.codeCount > 0) {
                this.RoleChip($r('app.string.contributors_tab_code'))
              }
              if (this.shownPerson()!.issueCount > 0) {
                this.RoleChip($r('app.string.contributors_tab_issues'))
              }
            }
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
          this.CircleSheetButton($r('sys.symbol.xmark'), $r('app.string.contributors_replay_close'), (): void => {
            this.select(this.selectedIndex);
          })
        }
        .width('100%')

        Row({ space: 10 }) {
          this.StatCell(0, $r('app.string.contributors_sheet_commits'))
          this.StatCell(1, $r('app.string.contributors_sheet_issues'))
        }
        .width('100%')
        .margin({ top: 14 })

        this.FirstSeenRow()
        this.ShareBar()

        Row({ space: 10 }) {
          this.CircleSheetButton($r('sys.symbol.chevron_left'), $r('app.string.contributors_sheet_prev'),
            (): void => this.step(-1))
          Button({ type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.EMPHASIZED }) {
            Text($r('app.string.contributors_sheet_github'))
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(15)
              .fontWeight(600)
              .fontColor(this.appStyle.palette.onBrand)
          }
          .layoutWeight(1)
          .height(48)
          .backgroundColor(this.appStyle.palette.brand)
          .enabled(this.shownPerson()!.login !== '')
          .opacity(this.shownPerson()!.login !== '' ? 1 : 0.4)
          .onClick((): void => this.openGithub())
          this.CircleSheetButton($r('sys.symbol.chevron_right'), $r('app.string.contributors_sheet_next'),
            (): void => this.step(1))
        }
        .width('100%')
        .margin({ top: 16 })
      }
    }
    .width('100%')
    .padding(16)
    .borderRadius(28)
    .backgroundColor(this.appStyle.palette.cardBackground)
    .shadow({ radius: 40, color: '#80000A3C', offsetY: 18 })
    .translate({ y: this.sheetOffset })
  }

  @Builder
  RoleChip(label: ResourceStr) {
    Text(label)
      .fontFamily(this.appStyle.fontFamily)
      .fontSize(12)
      .fontWeight(600)
      .fontColor(this.appStyle.palette.brand)
      .padding({ left: 8, right: 8 })
      .height(20)
      .borderRadius(10)
      .backgroundColor(this.appStyle.palette.brandSoft)
  }

  @Builder
  StatCell(kind: number, label: ResourceStr) {
    Column({ space: 2 }) {
      Text(label)
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(12)
        .fontColor($r('sys.color.font_secondary'))
      Text(this.statValue(kind))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(16)
        .fontWeight(700)
        .fontFeature('"tnum" on')
        .fontColor($r('sys.color.font_primary'))
        .maxLines(1)
    }
    .layoutWeight(1)
    .alignItems(HorizontalAlign.Start)
    .padding({ left: 12, right: 12, top: 10, bottom: 10 })
    .borderRadius(16)
    .backgroundColor($r('sys.color.comp_background_tertiary'))
  }

  @Builder
  FirstSeenRow() {
    Row() {
      Text($r('app.string.contributors_sheet_first'))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(12)
        .fontColor($r('sys.color.font_secondary'))
        .layoutWeight(1)
      Text(this.statValue(2))
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(12)
        .fontWeight(600)
        .fontFeature('"tnum" on')
        .fontColor($r('sys.color.font_primary'))
    }
    .width('100%')
    .margin({ top: 12 })
  }

  @Builder
  ShareBar() {
    Column({ space: 6 }) {
      Row() {
        Text($r('app.string.contributors_sheet_blocks', this.shownTiles()))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(12)
          .fontColor($r('sys.color.font_secondary'))
          .layoutWeight(1)
        Text(`${this.shownShare()}%`)
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(12)
          .fontWeight(600)
          .fontFeature('"tnum" on')
          .fontColor($r('sys.color.font_primary'))
      }
      .width('100%')
      Stack({ alignContent: Alignment.Start }) {
        Row()
          .width('100%')
          .height(6)
          .borderRadius(3)
          .backgroundColor($r('sys.color.comp_background_tertiary'))
        Row()
          .width(`${Math.max(2, this.shownShare())}%`)
          .height(6)
          .borderRadius(3)
          .backgroundColor(this.appStyle.palette.brand)
      }
      .width('100%')
    }
    .margin({ top: 14 })
  }

  private statValue(kind: number): string {
    const person = this.shownPerson();
    if (person === undefined) {
      return '';
    }
    if (kind === 0) {
      return `${person.codeCount}`;
    }
    return kind === 1 ? `${person.issueCount}` : (person.firstAt !== '' ? dotted(person.firstAt) : '—');
  }

  private shownTiles(): number {
    const model = this.model;
    return model !== undefined && this.shownIndex >= 0 ? model.people[this.shownIndex].tileCount : 0;
  }

  private shownShare(): number {
    const model = this.model;
    if (model === undefined || model.tiles.length === 0) {
      return 0;
    }
    return Math.round(this.shownTiles() / model.tiles.length * 100);
  }

  @Builder
  CircleSheetButton(symbol: Resource, label: Resource, action: () => void) {
    Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.NORMAL }) {
      SymbolIcon({ symbol: symbol, iconSize: 18, iconColor: $r('sys.color.icon_primary') })
    }
    .width(48)
    .height(48)
    .backgroundColor($r('sys.color.comp_background_tertiary'))
    .accessibilityText(label)
    .onClick(action)
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      NodeContainer(this.nodeController)
        .width('100%')
        .height('100%')
        .hitTestBehavior(HitTestMode.None)

      // 独立透明层承接画布手势，避免仅挂 RenderNode 的 NodeContainer 漏掉空白区命中测试。
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(Color.Transparent)
        .onTouch((event: TouchEvent): void => {
          const scene = this.scene;
          if (scene === undefined || event.touches.length === 0) {
            return;
          }
          const touch = event.touches[0];
          if (event.type === TouchType.Down) {
            const picked = scene.pointerDown(touch.x, touch.y);
            if (picked >= 0) {
              this.pingPerson(picked);
            }
            this.touchDownX = touch.x;
            this.touchDownY = touch.y;
            this.armRead();
            this.lastTouchMs = Date.now();
            this.wakeFrames();
          } else if (event.type === TouchType.Move) {
            if (this.readActive) {
              const next = scene.readMove(touch.x, touch.y);
              if (next >= 0) {
                this.pingPerson(next);
              }
              this.wakeFrames();
              return;
            }
            const dx = touch.x - this.touchDownX;
            const dy = touch.y - this.touchDownY;
            if (dx * dx + dy * dy > 64) {
              this.disarmRead();
            }
            const now = Date.now();
            const deltaMs = this.lastTouchMs > 0 && now > this.lastTouchMs ?
              Math.min(50, now - this.lastTouchMs) : 8.3;
            this.lastTouchMs = now;
            scene.pointerMove(touch.x, touch.y, deltaMs);
            if (!this.touched) {
              this.touched = true;
            }
          } else if (event.type === TouchType.Up) {
            this.lastTouchMs = 0;
            this.disarmRead();
            if (this.readActive) {
              this.readActive = false;
              scene.endRead();
              scene.pointerUp();
              this.wakeFrames();
              return;
            }
            const hit = scene.pointerUp();
            if (hit >= 0) {
              this.select(hit);
            } else if (hit === -1 && scene.selected >= 0) {
              this.select(scene.selected);
            } else {
              this.wakeFrames();
            }
          } else if (event.type === TouchType.Cancel) {
            this.lastTouchMs = 0;
            this.disarmRead();
            if (this.readActive) {
              this.readActive = false;
              scene.endRead();
            }
            scene.pointerUp();
            this.wakeFrames();
          }
        })

      Column() {
        this.HeaderBlock()
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding({ left: this.insets.wide ? 32 : 24, right: this.insets.wide ? 160 : 84,
        top: this.replayLayout.headerTop })
      .hitTestBehavior(HitTestMode.None)

      Row({ space: 8 }) {
        this.SoundButton()
        this.CircleAction($r('sys.symbol.xmark'), $r('app.string.contributors_replay_close'), false,
          (): void => this.onClose())
      }
      .width('100%')
      .justifyContent(FlexAlign.End)
      .padding({ right: this.insets.wide ? 24 : 16, top: this.getUIContext().px2vp(this.insets.top) + 4 })

      Column() {
        this.AvatarStrip()
        Text(this.phase === 0 && this.latestIndex >= 0 && this.model !== undefined ?
          $r('app.string.contributors_replay_join', this.model.people[this.latestIndex].person.name) : '')
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(14)
          .fontWeight(600)
          .fontColor('#F0F6FF')
          .height(24)
          .width('100%')
          .padding({ left: 24, right: 24 })
          .margin({ bottom: this.insets.wide ? 18 : 0 })
          .maxLines(1)
          .opacity(this.selectedIndex >= 0 ? 0 : 1)
        Column() {
          if (this.model !== undefined) {
            ReplayTimeline({
              clock: this.clock,
              endAt: this.model.endAt,
              isPlaying: this.isPlaying,
              showSlider: this.people.length >= 3,
              onToggle: (): void => this.togglePlay(),
              onSeek: (value: number, mode: SliderChangeMode): void => this.seekFromSlider(value, mode)
            })
          }
        }
        .opacity(this.selectedIndex >= 0 ? 0 : 1)
        .hitTestBehavior(this.selectedIndex >= 0 ? HitTestMode.None : HitTestMode.Default)
      }
      .width('100%')
      .constraintSize({ maxWidth: this.insets.wide ? 784 : '100%' })
      .position({ x: '50%', y: '100%' })
      .markAnchor({ x: '50%', y: '100%' })
      .translate({ y: -this.replayLayout.controlsBottom })

      Column() {
        this.DetailSheet()
      }
      .width('100%')
      .constraintSize({ maxWidth: this.insets.wide ? 432 : '100%' })
      .padding({ left: 16, right: 16, bottom: this.getUIContext().px2vp(this.insets.bottom) + 16 })
      .position({ x: '50%', y: '100%' })
      .markAnchor({ x: '50%', y: '100%' })
      .hitTestBehavior(this.selectedIndex >= 0 ? HitTestMode.Default : HitTestMode.None)
    }
    .width('100%')
    .height('100%')
    .onAppear((): void => {
      this.mounted = true;
      this.syncState(this.lastFrameNs * 1e-6, false);
    })
  }
}
