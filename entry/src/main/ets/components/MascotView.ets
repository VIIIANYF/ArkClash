import { curves } from '@kit.ArkUI';
import { AppearanceState, appAppearance } from './AppearanceState';

/**
 * 吉祥物在整页加载、空状态和搜索无结果里的阶段：
 * loading 张望、slow 读了 3 秒还没好就犯困闭眼、ready 读到内容笑一下再缩下去、
 * empty 扒着文件夹往下看、noMatch 举着放大镜扫过两只眼睛。
 */
export type MascotPhase = 'loading' | 'slow' | 'ready' | 'empty' | 'noMatch';

// 舞台按设计稿 280×234 排版，所有位置和位移按 artWidth / 280 等比换算。
// 文件夹和爪子的 SVG 画布是 1120×936，正好是舞台的 4 倍，铺满舞台即对齐。
const STAGE_W = 280;
const STAGE_H = 234;
// 头部图（扁平款图标浣熊，面罩笔触已抹掉，778×687）在舞台里的位置。
const HEAD_X = 40;
const HEAD_Y = 14;
const HEAD_W = 200;
const HEAD_H = 176.6;
const HEAD_UNITS = 778;
// 眼睛中心在头部图里的纵向比例，眨眼以它为轴压扁。
const EYE_CENTER_Y = '59.45%';
// 左右爪掌心在舞台里的比例，各自从掌心弹出。
const PAW_LEFT_X = '24.82%';
const PAW_RIGHT_X = '75.18%';
const PAW_Y = '66.67%';

// 头：加载时小一号，空状态回到原大；读到内容时下移缩小淡出。
const LOAD_HEAD_SCALE = 0.86;
const READY_HEAD_SCALE = 0.7;
const READY_HEAD_DROP = 20;
// 文件夹藏在舞台下方 40 处，空状态时弹上来。
const FOLDER_DROP = 40;
// 瞳孔张望的横向幅度、空状态往下看的幅度（头部图坐标）。
const GLANCE_X = 13;
const LOOK_DOWN_Y = 14;
// 无结果：镜片从左眼扫到右眼（两眼相距 78.5），瞳孔跟着从 -10 看到 12，头跟着歪 4°；来回三趟后停。
const LENS_TRAVEL = 78.5;
const FOLLOW_FROM_X = -10;
const FOLLOW_TO_X = 12;
const FOLLOW_Y = 2;
const LEAN_DEG = 4;
const SWEEP_START_MS = 500;
const SWEEP_HALF_MS = 1600;
const SWEEP_TIMES = 3;

// 设计稿曲线：--q 到位带一点回弹，--out 收尾干净。
const Q_CURVE: ICurve = curves.cubicBezierCurve(0.32, 1.36, 0.52, 1);
const OUT_CURVE: ICurve = curves.cubicBezierCurve(0.35, 0.75, 0.3, 1);
const LOOP_FRAME_RATE: ExpectedFrameRateRange = { min: 30, max: 60, expected: 60 };

// 张望一圈 2.6 秒：停 → 看左 → 停 → 看右 → 停 → 回正。
const GLANCE_CYCLE_MS = 2600;
const GLANCE_MOVE_MS = 416;
const GLANCE_LEFT_AT = 260;
const GLANCE_RIGHT_AT = 1092;
const GLANCE_BACK_AT = 1976;
// 眨眼：压到 0.1 再弹回，各 104ms。加载时 3.5 秒起每圈一次；空状态 4.2 秒起每 3.2 秒一次，眨三次停。
const BLINK_HALF_MS = 104;
const LOAD_BLINK_FIRST_MS = 3488;
const EMPTY_BLINK_FIRST_MS = 4216;
const EMPTY_BLINK_EVERY_MS = 3200;
const EMPTY_BLINK_TIMES = 3;
const BOB_MS = 650;

/** 主题色压深：按 share 比例保留主题色，其余混入 #0B1026。文件夹后片和 z 用 62%，放大镜框用 70%。 */
function mascotShade(brand: number, share: number): number {
  const r = Math.round(((brand >>> 16) & 0xFF) * share + 0x0B * (1 - share));
  const g = Math.round(((brand >>> 8) & 0xFF) * share + 0x10 * (1 - share));
  const b = Math.round((brand & 0xFF) * share + 0x26 * (1 - share));
  return 0xFF000000 + (r << 16) + (g << 8) + b;
}

/**
 * 整页加载、空状态和搜索无结果里的浣熊（设计稿「加载与空状态」扁平款）。
 * 身体直接用扁平款图标的渲染图，只把面罩笔触换成表情眼睛；文件夹、爪子和放大镜是矢量图层，
 * 后片在头下层，前片、爪子和放大镜在头上层。浣熊保持图标原色，文件夹、放大镜框和 z 跟主题色。
 * 阶段切换时同一只浣熊原地变表情；motion 为假时直接摆出终态，不跑任何循环。
 */
@ComponentV2
export struct MascotView {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param phase: MascotPhase = 'loading';
  @Param artWidth: number = STAGE_W;
  @Param motion: boolean = true;

  @Local private groundOpacity: number = 1;
  @Local private headScale: number = LOAD_HEAD_SCALE;
  @Local private headDrop: number = 0;
  @Local private headOpacity: number = 1;
  @Local private bobDrop: number = 0;
  @Local private bobScaleX: number = 1;
  @Local private bobScaleY: number = 1;
  @Local private lookOpacity: number = 1;
  @Local private happyOpacity: number = 0;
  @Local private sleepyOpacity: number = 0;
  @Local private zOpacity: number = 0;
  @Local private pupilX: number = 0;
  @Local private pupilY: number = 0;
  @Local private blink: number = 1;
  @Local private backDrop: number = FOLDER_DROP;
  @Local private backOpacity: number = 0;
  @Local private frontDrop: number = FOLDER_DROP;
  @Local private frontOpacity: number = 0;
  @Local private pawLeft: number = 0;
  @Local private pawRight: number = 0;
  @Local private lensOpacity: number = 0;
  @Local private lensShift: number = 0;
  @Local private headLean: number = 0;

  private mounted: boolean = false;
  private generation: number = 0;
  private timers: number[] = [];

  @Monitor('phase', 'motion')
  onPhaseChanged(): void {
    if (this.mounted) {
      this.enter(this.phase);
    }
  }

  aboutToAppear(): void {
    this.mounted = true;
    if (!this.motion) {
      this.pose(this.phase);
      return;
    }
    // 首帧先按加载姿态摆好（文件夹藏在下方），挂载后再过渡到目标阶段，直接进空状态时文件夹也会弹上来。
    this.enter(this.phase);
  }

  aboutToDisappear(): void {
    this.mounted = false;
    this.clearTimers();
  }

  private k(): number {
    return this.artWidth / STAGE_W;
  }

  /** 头部图坐标换算成 vp。 */
  private unit(): number {
    return HEAD_W * this.k() / HEAD_UNITS;
  }

  private clearTimers(): void {
    for (let i = 0; i < this.timers.length; i++) {
      clearTimeout(this.timers[i]);
    }
    this.timers = [];
  }

  private later(delayMs: number, generation: number, task: () => void): void {
    const id = setTimeout((): void => {
      const index = this.timers.indexOf(id);
      if (index !== -1) {
        this.timers.splice(index, 1);
      }
      if (this.mounted && generation === this.generation) {
        task();
      }
    }, delayMs);
    this.timers.push(id);
  }

  private enter(target: MascotPhase): void {
    this.clearTimers();
    const generation = ++this.generation;
    if (!this.motion) {
      this.pose(target);
      return;
    }
    // 跳出生命周期和 @Monitor 回调再开动画事务，首帧挂载后的过渡和循环才会生效。
    this.later(16, generation, (): void => this.play(target, generation));
  }

  /** 无动画摆出某个阶段的终态，同时用零时长动画终止还在跑的循环。 */
  private pose(target: MascotPhase): void {
    this.getUIContext().animateTo({ duration: 0 }, (): void => {
      const empty = target === 'empty';
      const ready = target === 'ready';
      const noMatch = target === 'noMatch';
      this.bobDrop = 0;
      this.bobScaleX = 1;
      this.bobScaleY = 1;
      this.blink = 1;
      this.headLean = 0;
      this.lensShift = 0;
      this.lensOpacity = noMatch ? 1 : 0;
      this.pupilX = noMatch ? FOLLOW_FROM_X : 0;
      this.pupilY = empty ? LOOK_DOWN_Y : noMatch ? FOLLOW_Y : 0;
      this.lookOpacity = target === 'loading' || empty || noMatch ? 1 : 0;
      this.happyOpacity = ready ? 1 : 0;
      this.sleepyOpacity = target === 'slow' ? 1 : 0;
      this.zOpacity = target === 'slow' ? 0.85 : 0;
      this.groundOpacity = empty || ready ? 0 : 1;
      this.headScale = empty || noMatch ? 1 : LOAD_HEAD_SCALE;
      this.headDrop = 0;
      this.headOpacity = 1;
      this.backDrop = empty ? 0 : FOLDER_DROP;
      this.backOpacity = empty ? 1 : 0;
      this.frontDrop = empty ? 0 : FOLDER_DROP;
      this.frontOpacity = empty ? 1 : 0;
      this.pawLeft = empty ? 1 : 0;
      this.pawRight = empty ? 1 : 0;
    });
  }

  private play(target: MascotPhase, generation: number): void {
    const ui = this.getUIContext();
    // 先停掉上一阶段的弹跳、眨眼和放大镜来回。
    ui.animateTo({ duration: 0 }, (): void => {
      this.bobDrop = 0;
      this.bobScaleX = 1;
      this.bobScaleY = 1;
      this.blink = 1;
      this.headLean = 0;
      this.lensShift = 0;
    });
    ui.animateTo({ duration: 100 }, (): void => {
      this.lookOpacity = target === 'loading' || target === 'empty' || target === 'noMatch' ? 1 : 0;
      this.happyOpacity = target === 'ready' ? 1 : 0;
      this.sleepyOpacity = target === 'slow' ? 1 : 0;
      if (target !== 'noMatch') {
        this.lensOpacity = 0;
      }
    });
    if (target === 'empty') {
      this.playEmpty(generation);
    } else if (target === 'noMatch') {
      this.playNoMatch(generation);
    } else if (target === 'ready') {
      this.playReady();
    } else {
      this.playLoading(target, generation);
    }
  }

  private playLoading(target: MascotPhase, generation: number): void {
    const ui = this.getUIContext();
    ui.animateTo({ duration: 600, curve: Q_CURVE }, (): void => {
      this.headScale = LOAD_HEAD_SCALE;
      this.headDrop = 0;
    });
    ui.animateTo({ duration: 200 }, (): void => {
      this.headOpacity = 1;
      this.groundOpacity = 1;
      this.pupilX = 0;
      this.pupilY = 0;
    });
    this.hideFolder();
    if (target === 'slow') {
      ui.animateTo({ duration: 300, delay: 200 }, (): void => {
        this.zOpacity = 0.85;
      });
    } else {
      ui.animateTo({ duration: 100 }, (): void => {
        this.zOpacity = 0;
      });
    }
    // 轻轻弹：落下时略压扁，弹起时略拉长。
    ui.animateTo({ duration: 0 }, (): void => {
      this.bobDrop = 2;
      this.bobScaleX = 1.015;
      this.bobScaleY = 0.985;
    });
    ui.animateTo({
      duration: BOB_MS,
      curve: Curve.EaseInOut,
      iterations: -1,
      playMode: PlayMode.Alternate,
      expectedFrameRateRange: LOOP_FRAME_RATE
    }, (): void => {
      this.bobDrop = -5;
      this.bobScaleX = 0.99;
      this.bobScaleY = 1.01;
    });
    if (target === 'loading') {
      this.glanceCycle(generation);
      this.later(LOAD_BLINK_FIRST_MS, generation, (): void => this.blinkLoop(generation));
    }
  }

  private playReady(): void {
    const ui = this.getUIContext();
    ui.animateTo({ duration: 100 }, (): void => {
      this.zOpacity = 0;
    });
    ui.animateTo({ duration: 300, delay: 260, curve: OUT_CURVE }, (): void => {
      this.headDrop = READY_HEAD_DROP;
      this.headScale = READY_HEAD_SCALE;
    });
    ui.animateTo({ duration: 160, delay: 300 }, (): void => {
      this.headOpacity = 0;
    });
    ui.animateTo({ duration: 200, delay: 260 }, (): void => {
      this.groundOpacity = 0;
    });
  }

  private playEmpty(generation: number): void {
    const ui = this.getUIContext();
    ui.animateTo({ duration: 200 }, (): void => {
      this.groundOpacity = 0;
      this.zOpacity = 0;
      this.headOpacity = 1;
      this.pupilX = 0;
    });
    // 头回到原大但不下沉：鼻子露在文件夹沿上，爪子扒住沿口（构图按文件夹 SVG）。
    ui.animateTo({ duration: 600, curve: Q_CURVE }, (): void => {
      this.headScale = 1;
      this.headDrop = 0;
    });
    ui.animateTo({ duration: 300, delay: 400 }, (): void => {
      this.pupilY = LOOK_DOWN_Y;
    });
    ui.animateTo({ duration: 600, delay: 40, curve: Q_CURVE }, (): void => {
      this.backDrop = 0;
    });
    ui.animateTo({ duration: 200, delay: 40 }, (): void => {
      this.backOpacity = 1;
    });
    ui.animateTo({ duration: 600, delay: 80, curve: Q_CURVE }, (): void => {
      this.frontDrop = 0;
    });
    ui.animateTo({ duration: 200, delay: 80 }, (): void => {
      this.frontOpacity = 1;
    });
    ui.animateTo({ duration: 500, delay: 300, curve: Q_CURVE }, (): void => {
      this.pawLeft = 1;
    });
    ui.animateTo({ duration: 500, delay: 380, curve: Q_CURVE }, (): void => {
      this.pawRight = 1;
    });
    for (let i = 0; i < EMPTY_BLINK_TIMES; i++) {
      this.later(EMPTY_BLINK_FIRST_MS + i * EMPTY_BLINK_EVERY_MS, generation, (): void => this.blinkOnce(generation));
    }
  }

  private playNoMatch(generation: number): void {
    const ui = this.getUIContext();
    ui.animateTo({ duration: 600, curve: Q_CURVE }, (): void => {
      this.headScale = 1;
      this.headDrop = 0;
    });
    ui.animateTo({ duration: 200 }, (): void => {
      this.headOpacity = 1;
      this.groundOpacity = 1;
      this.zOpacity = 0;
    });
    ui.animateTo({ duration: 300 }, (): void => {
      this.pupilX = FOLLOW_FROM_X;
      this.pupilY = FOLLOW_Y;
    });
    this.hideFolder();
    ui.animateTo({ duration: 250, delay: 200 }, (): void => {
      this.lensOpacity = 1;
    });
    for (let i = 0; i < SWEEP_TIMES; i++) {
      const start = SWEEP_START_MS + i * SWEEP_HALF_MS * 2;
      this.later(start, generation, (): void => this.sweep(true));
      this.later(start + SWEEP_HALF_MS, generation, (): void => this.sweep(false));
    }
  }

  /** 放大镜扫一趟：镜片、瞳孔和歪头一起走，out 为真时从左眼扫到右眼。 */
  private sweep(out: boolean): void {
    this.getUIContext().animateTo({ duration: SWEEP_HALF_MS, curve: Curve.EaseInOut }, (): void => {
      this.lensShift = out ? LENS_TRAVEL : 0;
      this.pupilX = out ? FOLLOW_TO_X : FOLLOW_FROM_X;
      this.headLean = out ? LEAN_DEG : 0;
    });
  }

  private hideFolder(): void {
    const ui = this.getUIContext();
    ui.animateTo({ duration: 450, curve: OUT_CURVE }, (): void => {
      this.backDrop = FOLDER_DROP;
      this.frontDrop = FOLDER_DROP;
    });
    ui.animateTo({ duration: 150 }, (): void => {
      this.backOpacity = 0;
      this.frontOpacity = 0;
      this.pawLeft = 0;
      this.pawRight = 0;
    });
  }

  private glanceCycle(generation: number): void {
    this.later(GLANCE_LEFT_AT, generation, (): void => this.glanceTo(-GLANCE_X));
    this.later(GLANCE_RIGHT_AT, generation, (): void => this.glanceTo(GLANCE_X));
    this.later(GLANCE_BACK_AT, generation, (): void => this.glanceTo(0));
    this.later(GLANCE_CYCLE_MS, generation, (): void => this.glanceCycle(generation));
  }

  private glanceTo(x: number): void {
    this.getUIContext().animateTo({ duration: GLANCE_MOVE_MS, curve: Curve.EaseInOut }, (): void => {
      this.pupilX = x;
    });
  }

  private blinkLoop(generation: number): void {
    this.blinkOnce(generation);
    this.later(GLANCE_CYCLE_MS, generation, (): void => this.blinkLoop(generation));
  }

  private blinkOnce(generation: number): void {
    this.getUIContext().animateTo({ duration: BLINK_HALF_MS, curve: Curve.EaseIn }, (): void => {
      this.blink = 0.1;
    });
    this.later(BLINK_HALF_MS, generation, (): void => {
      this.getUIContext().animateTo({ duration: BLINK_HALF_MS, curve: Curve.EaseOut }, (): void => {
        this.blink = 1;
      });
    });
  }

  @Builder
  Layer(src: Resource) {
    Image(src)
      .width('100%')
      .height('100%')
      .objectFit(ImageFit.Fill)
      .syncLoad(true)
      .draggable(false)
  }

  @Builder
  TintedLayer(src: Resource, tint: ResourceColor) {
    Image(src)
      .width('100%')
      .height('100%')
      .objectFit(ImageFit.Fill)
      .fillColor(tint)
      .syncLoad(true)
      .draggable(false)
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // 地面阴影：只在加载时托着头。
      Row()
        .width(124 * this.k())
        .height(16 * this.k())
        .borderRadius(8 * this.k())
        .backgroundColor(this.appStyle.isDark ? '#0FFFFFFF' : '#12182431')
        .position({ x: 78 * this.k(), y: 198 * this.k() })
        .opacity(this.groundOpacity)

      // 文件夹后片（带标签页）在头的下层。
      Stack() {
        this.TintedLayer($r('app.media.mascot_folder_back'), mascotShade(this.appStyle.palette.brand, 0.62))
      }
      .width('100%')
      .height('100%')
      .translate({ y: this.backDrop * this.k() })
      .opacity(this.backOpacity)

      Stack() {
        Stack() {
          this.Layer($r('app.media.mascot_head'))
          Stack() {
            this.Layer($r('app.media.mascot_eye_whites'))
            Stack() {
              this.Layer($r('app.media.mascot_eye_pupils'))
            }
            .width('100%')
            .height('100%')
            .translate({ x: this.pupilX * this.unit(), y: this.pupilY * this.unit() })
          }
          .width('100%')
          .height('100%')
          .scale({ x: 1, y: this.blink, centerX: '50%', centerY: EYE_CENTER_Y })
          .opacity(this.lookOpacity)
          Stack() {
            this.Layer($r('app.media.mascot_eye_happy'))
          }
          .width('100%')
          .height('100%')
          .opacity(this.happyOpacity)
          Stack() {
            this.Layer($r('app.media.mascot_eye_sleepy'))
          }
          .width('100%')
          .height('100%')
          .opacity(this.sleepyOpacity)
          Stack() {
            this.TintedLayer($r('app.media.mascot_eye_z'), mascotShade(this.appStyle.palette.brand, 0.62))
          }
          .width('100%')
          .height('100%')
          .opacity(this.zOpacity)
        }
        .width('100%')
        .height('100%')
        .translate({ y: this.bobDrop * this.k() })
        .scale({ x: this.bobScaleX, y: this.bobScaleY, centerX: '50%', centerY: '100%' })
        .rotate({ angle: this.headLean, centerX: '50%', centerY: '100%' })
      }
      .position({ x: HEAD_X * this.k(), y: HEAD_Y * this.k() })
      .width(HEAD_W * this.k())
      .height(HEAD_H * this.k())
      .translate({ y: this.headDrop * this.k() })
      .scale({ x: this.headScale, y: this.headScale, centerX: '50%', centerY: '92%' })
      .opacity(this.headOpacity)

      // 文件夹前片和三道白线在头的上层，盖住下巴。
      Stack() {
        this.TintedLayer($r('app.media.mascot_folder_front_bg'), this.appStyle.palette.brand)
        this.Layer($r('app.media.mascot_folder_front_lines'))
      }
      .width('100%')
      .height('100%')
      .translate({ y: this.frontDrop * this.k() })
      .opacity(this.frontOpacity)

      Stack() {
        this.Layer($r('app.media.mascot_paw_left'))
      }
      .width('100%')
      .height('100%')
      .scale({ x: this.pawLeft, y: this.pawLeft, centerX: PAW_LEFT_X, centerY: PAW_Y })
      Stack() {
        this.Layer($r('app.media.mascot_paw_right'))
      }
      .width('100%')
      .height('100%')
      .scale({ x: this.pawRight, y: this.pawRight, centerX: PAW_RIGHT_X, centerY: PAW_Y })

      // 放大镜在头的上层，不随头歪：镜片半透明白，框和柄跟主题色。
      Stack() {
        this.Layer($r('app.media.mascot_lens_glass'))
        this.TintedLayer($r('app.media.mascot_lens_frame'), mascotShade(this.appStyle.palette.brand, 0.7))
      }
      .width('100%')
      .height('100%')
      .translate({ x: this.lensShift * this.k() })
      .opacity(this.lensOpacity)
    }
    .width(this.artWidth)
    .height(this.artWidth * STAGE_H / STAGE_W)
    .accessibilityLevel('no')
  }
}
