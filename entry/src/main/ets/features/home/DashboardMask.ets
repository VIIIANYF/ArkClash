import { curves, PathShape } from '@kit.ArkUI';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { clearColor, maskColors, MaskColors, MaskPower, maskTints, MaskTints } from './DashboardHeroColors';
import {
  MASK_NOSE, MASK_OUTLINE, MASK_SWOOSH, MASK_VIEW_HEIGHT, MASK_VIEW_WIDTH, MASK_WAVE, MASK_WAVE_HEIGHT, MASK_WAVE_WIDTH,
  scalePath
} from './DashboardMaskPaths';

// 失败时的晃动：每帧 [位移, 时长]，对应设计稿 550ms 的关键帧。
const SHAKE_FRAMES: number[][] = [[-7, 83], [6, 83], [-4, 83], [3, 83], [-1, 83], [0, 135]];
const SHAKE_DELAY = 150;
// 失败描边闪红时长，略长于延迟加晃动总耗时，结束后回到常态描边。
const FAILED_RIM_MS = 750;
// 液体容器高 152（设计坐标），未连接沉到眼罩下方，连接中半满，已连接把波浪推出上沿。
const LIQUID_HEIGHT = MASK_WAVE_HEIGHT;
const LIQUID_BODY_TOP = 15;
const LIQUID_GRADIENT_START = LIQUID_BODY_TOP / LIQUID_HEIGHT;
const LIQUID_OFF = 152;
const LIQUID_BUSY = 64;
const LIQUID_ON = -19;
// 笔触按设计稿 v2.6 横向 90%、纵向 68%，以笔触中心缩放；未连接的刻痕同步。
const STROKE_SCALE_X = 0.9;
const STROKE_SCALE_Y = 0.68;
const STROKE_CENTER_X = 164;
const STROKE_CENTER_Y = 62.4;

// 内阴影（模糊 6）和接光（模糊 3）各自的分层：越宽越淡，叠起来的剖面近似高斯。
const SHADE_LAYERS: number[][] = [[4, 0.24], [8, 0.3], [12, 0.19], [16, 0.08], [20, 0.02]];
const LIGHT_LAYERS: number[][] = [[2, 0.2], [4, 0.3], [6, 0.25], [8, 0.1]];

const FILL_CURVE = curves.cubicBezierCurve(0.3, 0.1, 0.2, 1);
const DRAIN_CURVE = curves.cubicBezierCurve(0.55, 0, 0.35, 1);
const DRAW_CURVE = curves.cubicBezierCurve(0.3, 0.7, 0.2, 1);
// 入场：白色笔触在 400ms 时从左到右写出，未连接时刻痕淡入，鼻子随后出现。
const ENTER_DRAW_DELAY = 400;
const ENTER_ETCH_DELAY = 350;
const ENTER_NOSE_DELAY = 500;
// 波浪只在连接中（液面停在眼罩中部）及注满上升的 1300ms 内运行；注满后液面已推出上沿（LIQUID_ON = -19），
// 及时停止无限循环让 LTPO 回落，不让首页静止时被锁在 60Hz。
const WAVE_FILL_SETTLE_MS = 1350;
const WAVE_FRAME_RATE: ExpectedFrameRateRange = { min: 0, max: 60, expected: 60 };

/** 液面与液身：单一渐变节点按完整波浪轮廓裁剪，避免半透明时波浪与液身重叠出横线；周期变化时原地启停动画不重建节点。 */
@ComponentV2
struct MaskWave {
  @Param duration: number = 0;
  @Param unit: number = 1;
  @Param shape: PathShape = new PathShape({ commands: '' });
  @Param topColor: ResourceColor = Color.Transparent;
  @Param bottomColor: ResourceColor = Color.Transparent;
  @Local private shiftX: number = 0;
  private timer: number = -1;
  private mounted: boolean = false;

  aboutToAppear(): void {
    this.mounted = true;
    this.sync();
  }

  aboutToDisappear(): void {
    this.mounted = false;
    this.clearTimer();
  }

  private clearTimer(): void {
    if (this.timer !== -1) {
      clearTimeout(this.timer);
      this.timer = -1;
    }
  }

  @Monitor('duration', 'unit')
  sync(): void {
    this.clearTimer();
    if (!this.mounted) {
      return;
    }
    const targetDuration = this.duration;
    const travel = -MASK_VIEW_WIDTH * this.unit;
    // 监听回调里改的状态不进动画事务，跳出回调再启停；停止时用零时长事务彻底终止旧的无限循环。
    this.timer = setTimeout((): void => {
      this.timer = -1;
      if (!this.mounted) {
        return;
      }
      const ui = this.getUIContext();
      ui.animateTo({ duration: 0 }, (): void => { this.shiftX = 0; });
      if (targetDuration > 0) {
        ui.animateTo({
          duration: targetDuration, curve: Curve.Linear, iterations: -1, expectedFrameRateRange: WAVE_FRAME_RATE
        }, (): void => { this.shiftX = travel; });
      }
    }, 0);
  }

  build() {
    Column()
      .width(MASK_WAVE_WIDTH * this.unit)
      .height(MASK_WAVE_HEIGHT * this.unit)
      .linearGradient({
        angle: 180,
        colors: [[this.topColor, 0], [this.topColor, LIQUID_GRADIENT_START], [this.bottomColor, 1]]
      })
      .clipShape(this.shape)
      .translate({ x: this.shiftX })
  }
}

/**
 * 首页的连接开关：App 图标里浣熊的眼罩。凹槽嵌在背景里，连接时主题色液体带着波浪从底部注满，
 * 注满后白色笔触从左往右写出；断开时笔触先收起，液面退下去。只动 transform / opacity / 填充色。
 */
@ComponentV2
export struct DashboardMask {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param power: MaskPower = 'off';
  @Param stale: boolean = false;
  @Param motionEnabled: boolean = false;
  @Param ambientActive: boolean = false;
  @Param interactive: boolean = true;
  // 连接失败递增序号：触发一次短暂红边与左右轻晃，不常驻红框。
  @Param failedTrigger: number = 0;
  @Param maskWidth: number = 304;
  @Param label: Resource = $r('app.string.action_connect');
  // 冷启动首次显示首页时为 true：笔触、刻痕和鼻子从未出现状态过渡到当前状态。
  @Param entering: boolean = false;
  @Event onToggle: () => void = () => {};
  @Local private outlinePath: string = '';
  @Local private swooshPath: string = '';
  @Local private nosePath: string = '';
  @Local private outlineShape: PathShape = new PathShape({ commands: '' });
  @Local private swooshShape: PathShape = new PathShape({ commands: '' });
  @Local private waveShape: PathShape = new PathShape({ commands: '' });
  // 一个设计单位对应的物理像素数，描边宽度跟着路径一起缩放。
  @Local private pixels: number = 1;
  @Local private drawn: boolean = true;
  @Local private shift: number = 0;
  @Local private rimAlert: boolean = false;
  @Local private waveSettled: boolean = true;
  private mounted: boolean = false;
  private rimTimer: number = -1;
  private waveTimer: number = -1;
  private lastPower: MaskPower = 'off';
  private readonly refreshDensity = (): void => this.updatePaths();

  private clearRimTimer(): void {
    if (this.rimTimer !== -1) {
      clearTimeout(this.rimTimer);
      this.rimTimer = -1;
    }
  }

  private clearWaveTimer(): void {
    if (this.waveTimer !== -1) {
      clearTimeout(this.waveTimer);
      this.waveTimer = -1;
    }
  }

  @Monitor('power', 'ambientActive', 'stale')
  syncPowerAndWave(): void {
    const previous = this.lastPower;
    this.lastPower = this.power;
    if (this.power !== 'off') {
      this.clearRimTimer();
      this.rimAlert = false;
    }
    this.clearWaveTimer();
    if (!this.ambientActive || this.stale || this.power === 'off') {
      this.waveSettled = true;
      return;
    }
    if (this.power === 'busy') {
      this.waveSettled = false;
      return;
    }
    // 仅在由断开/连接中升入已连接的注满过渡期间运行波浪；注满后波浪位于裁剪上沿外，停止动画释放 LTPO。
    if (previous !== 'on') {
      this.waveSettled = false;
      this.waveTimer = setTimeout((): void => {
        this.waveTimer = -1;
        if (this.mounted && this.power === 'on') {
          this.waveSettled = true;
        }
      }, WAVE_FILL_SETTLE_MS);
    } else {
      this.waveSettled = true;
    }
  }

  @Monitor('failedTrigger')
  shake(): void {
    if (this.failedTrigger <= 0 || !this.mounted) {
      return;
    }
    this.clearRimTimer();
    this.rimAlert = true;
    this.rimTimer = setTimeout((): void => {
      this.rimTimer = -1;
      if (this.mounted) {
        this.rimAlert = false;
      }
    }, FAILED_RIM_MS);
    if (!this.motionEnabled) {
      return;
    }
    const frames: KeyframeState[] = SHAKE_FRAMES.map((frame: number[]): KeyframeState => ({
      duration: frame[1], curve: Curve.EaseInOut, event: (): void => { this.shift = frame[0]; }
    }));
    this.getUIContext().keyframeAnimateTo({ delay: SHAKE_DELAY, iterations: 1 }, frames);
  }

  aboutToAppear(): void {
    this.mounted = true;
    this.drawn = !this.entering;
    this.lastPower = this.power;
    this.waveSettled = !this.ambientActive || this.stale || this.power !== 'busy';
    this.updatePaths();
    this.getUIContext().getUIObserver().on('densityUpdate', this.refreshDensity);
  }

  aboutToDisappear(): void {
    this.mounted = false;
    this.getUIContext().getUIObserver().off('densityUpdate', this.refreshDensity);
    this.clearRimTimer();
    this.clearWaveTimer();
  }

  private swooshShown(): boolean {
    return this.drawn && this.power === 'on';
  }

  @Monitor('maskWidth')
  updatePaths(): void {
    // 路径坐标按 px 解释，先把设计坐标换算到当前尺寸；裁剪和绘制共用同一份结果。
    // 不用 Shape 的 viewPort：首帧后宽度收窄时它仍按旧尺寸映射，描边和鼻子会与裁出的眼罩错开。
    const pixels = this.getUIContext().vp2px(this.maskWidth / MASK_VIEW_WIDTH);
    if (pixels === this.pixels && this.outlinePath !== '') { return; }
    this.pixels = pixels;
    this.outlinePath = scalePath(MASK_OUTLINE, this.pixels);
    this.swooshPath = scalePath(MASK_SWOOSH, this.pixels);
    this.nosePath = scalePath(MASK_NOSE, this.pixels);
    const scaledWave = scalePath(MASK_WAVE, this.pixels);
    this.outlineShape = new PathShape({ commands: this.outlinePath });
    this.swooshShape = new PathShape({ commands: this.swooshPath });
    this.waveShape = new PathShape({ commands: scaledWave });
  }

  private unit(): number {
    return this.maskWidth / MASK_VIEW_WIDTH;
  }

  // 与连接状态无关的配色单独缓存：连接切换时，只读这些颜色的节点（凹槽底、外沿、刻痕、液体、笔触）不重算，
  // 其中凹槽、液体和笔触各带一个 PathShape 裁剪，重算一次就要重建一遍裁剪路径。
  @Computed
  get base(): MaskColors {
    return maskColors(this.appStyle.palette.brand, this.appStyle.isDark);
  }

  @Computed
  get tints(): MaskTints {
    return maskTints(this.appStyle.palette.brand, this.appStyle.isDark, this.power);
  }

  private duration(milliseconds: number): number {
    return this.motionEnabled ? milliseconds : 0;
  }

  private liquidOffset(): number {
    return this.power === 'on' ? LIQUID_ON : this.power === 'busy' ? LIQUID_BUSY : LIQUID_OFF;
  }

  private waveDuration(): number {
    if (!this.ambientActive || this.stale || this.power === 'off' || this.waveSettled) {
      return 0;
    }
    return this.power === 'busy' ? 1400 : 2400;
  }

  @Builder
  Wave() {
    MaskWave({
      duration: this.waveDuration(),
      unit: this.unit(),
      shape: this.waveShape,
      topColor: this.base.liquidTop,
      bottomColor: this.base.liquidBottom
    })
  }

  @Builder
  Liquid() {
    Stack({ alignContent: Alignment.TopStart }) {
      this.Wave()
      // 液体中下部一团柔光，让液面有厚度；区域在液身下段，不触碰波浪沿。
      Column()
        .width(this.maskWidth * 0.84)
        .height(this.maskWidth * 0.84)
        .radialGradient({
          center: ['50%', '50%'],
          radius: this.maskWidth * 0.42,
          colors: [[this.base.liquidGlow, 0], [clearColor(this.base.liquidGlow), 0.7]]
        })
        .scale({ y: (LIQUID_HEIGHT - LIQUID_BODY_TOP) * this.unit() * 0.49 / (this.maskWidth * 0.42) })
        .position({ x: this.maskWidth * 0.08,
          y: LIQUID_BODY_TOP * this.unit() + (LIQUID_HEIGHT - LIQUID_BODY_TOP) * this.unit() * 0.75 - this.maskWidth * 0.42 })
    }
    .width(this.maskWidth)
    .height(LIQUID_HEIGHT * this.unit())
    .translate({ y: this.liquidOffset() * this.unit() })
    .opacity(this.power === 'on' ? 1 : 0.55)
    .animation({
      duration: this.duration(this.power === 'on' ? 1300 : this.power === 'busy' ? 1400 : 1100),
      delay: this.power === 'off' ? this.duration(250) : 0,
      curve: this.power === 'off' ? DRAIN_CURVE : FILL_CURVE
    })
  }

  @Builder
  Etch() {
    Stack({ alignContent: Alignment.TopStart }) {
      Path()
        .commands(this.swooshPath)
        .fill(this.base.etchLight)
        .strokeWidth(0)
        .width(this.maskWidth)
        .height(MASK_VIEW_HEIGHT * this.unit())
        .translate({ y: 1.2 * this.unit() })
      Path()
        .commands(this.swooshPath)
        .fill(this.base.etchInk)
        .strokeWidth(0)
        .width(this.maskWidth)
        .height(MASK_VIEW_HEIGHT * this.unit())
    }
    .width(this.maskWidth)
    .height(MASK_VIEW_HEIGHT * this.unit())
    .opacity(!this.drawn || this.power === 'on' ? 0 : this.power === 'busy' ? 0.55 : 1)
    .animation(this.entering ? { duration: 500, delay: ENTER_ETCH_DELAY, curve: Curve.EaseOut } :
      { duration: this.duration(400), curve: Curve.EaseOut })
    .scale({ x: STROKE_SCALE_X, y: STROKE_SCALE_Y, centerX: STROKE_CENTER_X * this.unit(),
      centerY: STROKE_CENTER_Y * this.unit() })
  }

  @Builder
  Swoosh() {
    // 外层只负责缩放；揭开窗口与内容做等距反向平移，笔触不动、可见范围从左往右扩展。
    Stack({ alignContent: Alignment.TopStart }) {
      Stack({ alignContent: Alignment.TopStart }) {
        Stack({ alignContent: Alignment.TopStart }) {
          Path()
            .commands(this.swooshPath)
            .fill(this.base.swooshShadow)
            .strokeWidth(0)
            .width(this.maskWidth)
            .height(MASK_VIEW_HEIGHT * this.unit())
            .translate({ y: this.unit() })
            .foregroundEffect({ radius: 2 })
          Column()
            .width(this.maskWidth)
            .height(MASK_VIEW_HEIGHT * this.unit())
            .linearGradient({ angle: 90, colors: [[this.base.swooshEdge, 0], ['#FFFFFFFF', 0.4], ['#FFFFFFFF', 0.7],
              [this.base.swooshEdge, 1]] })
            .clipShape(this.swooshShape)
        }
        .width(this.maskWidth)
        .height(MASK_VIEW_HEIGHT * this.unit())
        .translate({ x: this.swooshShown() ? 0 : this.maskWidth })
        .animation(this.swooshMotion())
      }
      .width(this.maskWidth)
      .height(MASK_VIEW_HEIGHT * this.unit())
      .clip(true)
      .translate({ x: this.swooshShown() ? 0 : -this.maskWidth })
      .opacity(this.swooshShown() ? this.base.swooshOpacity : 0)
      .animation(this.swooshMotion())
    }
    .width(this.maskWidth)
    .height(MASK_VIEW_HEIGHT * this.unit())
    .scale({ x: STROKE_SCALE_X, y: STROKE_SCALE_Y, centerX: STROKE_CENTER_X * this.unit(),
      centerY: STROKE_CENTER_Y * this.unit() })
  }

  private swooshMotion(): AnimateParam {
    // 注满后再写出；断开时先快速收起，让液面退下去。入场时液体已满，直接写出。
    if (this.entering && this.power === 'on') {
      return { duration: 700, delay: ENTER_DRAW_DELAY, curve: DRAW_CURVE };
    }
    return this.power === 'on' ?
      { duration: this.duration(1000), delay: this.duration(750), curve: DRAW_CURVE } :
      { duration: this.duration(350), curve: Curve.EaseOut };
  }

  // 设计稿的内阴影是一条宽 16 的描边下移 7，再做 6 的高斯模糊；接光是宽 8 的描边上移 4，模糊 3。
  // 真机上 foregroundEffect 几乎不柔化，blur 又会把压在下面的液体和笔触一起糊掉，
  // 所以用几层由宽到窄、各自低透明度的描边叠出同样的柔和衰减。每项是 [半宽（设计单位）, 透明度]。
  @Builder
  Outline(shade: boolean) {
    Stack({ alignContent: Alignment.TopStart }) {
      ForEach(shade ? SHADE_LAYERS : LIGHT_LAYERS, (layer: number[]): void => {
        Path()
          .commands(this.outlinePath)
          .fillOpacity(0)
          .stroke(shade ? this.tints.cavityInk : this.tints.cavityLight)
          .strokeWidth(`${layer[0] * 2 * this.pixels}px`)
          .strokeMiterLimit(4)
          .opacity(layer[1])
          .width(this.maskWidth)
          .height(MASK_VIEW_HEIGHT * this.unit())
          .translate({ y: (shade ? 7 : -4) * this.unit() })
      }, (layer: number[]): string => `${layer[0]}`)
    }
    .width(this.maskWidth)
    .height(MASK_VIEW_HEIGHT * this.unit())
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // 凹槽：比背景略深，上沿内阴影、下沿接光；液体也盛在里面，上沿仍压着阴影。
      Stack({ alignContent: Alignment.TopStart }) {
        this.Liquid()
        // 刻痕、笔触和九层内阴影与接光描边只在状态切换时变；液面波浪一直在动，会让整块眼罩每帧重画。
        // 把这几层合成一组缓存成位图，滚动和波浪动画时直接贴图，不再每帧重新光栅化这些路径。
        Stack({ alignContent: Alignment.TopStart }) {
          this.Etch()
          this.Swoosh()
          this.Outline(true)
          this.Outline(false)
        }
        .width(this.maskWidth)
        .height(MASK_VIEW_HEIGHT * this.unit())
        .renderGroup(true)
      }
      .width(this.maskWidth)
      .height(MASK_VIEW_HEIGHT * this.unit())
      .linearGradient({ angle: 180, colors: [[this.base.cavityTop, 0], [this.base.cavityMid, 0.55],
        [this.base.cavityBottom, 1]] })
      .clip(true)
      .clipShape(this.outlineShape)
      Path()
        .commands(this.outlinePath)
        .fillOpacity(0)
        .stroke(this.rimAlert ? $r('app.color.mask_rim_failed') : this.base.rim)
        .strokeWidth(`${this.pixels}px`)
        .strokeMiterLimit(4)
        .width(this.maskWidth)
        .height(MASK_VIEW_HEIGHT * this.unit())
      // 外层只管入场透明度，内层只管换色，两段动画的时机不同。
      Stack() {
        Path()
          .commands(this.nosePath)
          .fill(this.tints.nose)
          .strokeWidth(0)
          .width(this.maskWidth)
          .height(MASK_VIEW_HEIGHT * this.unit())
          .animation({ duration: this.duration(600), delay: this.power === 'on' ? this.duration(600) : 0,
            curve: Curve.EaseOut })
      }
      .opacity(this.drawn ? 1 : 0)
      .animation({ duration: this.entering ? 400 : 0, delay: this.entering ? ENTER_NOSE_DELAY : 0,
        curve: Curve.EaseOut })
    }
    .width(this.maskWidth)
    .height(MASK_VIEW_HEIGHT * this.unit())
    .translate({ x: this.shift })
    .clickEffect(this.interactive ? { level: ClickEffectLevel.LIGHT, scale: 0.97 } : null)
    .accessibilityGroup(true)
    .accessibilityText(this.label)
    .onClick((): void => { if (this.interactive) { this.onToggle(); } })
    .onAppear((): void => { this.drawn = true; })
  }
}
