import { common2D, drawing } from '@kit.ArkGraphics2D';
import { LengthMetricsUnit } from '@kit.ArkUI';
import { image } from '@kit.ImageKit';
import {
  FLY_MS, ICON_SCALE, REGION_COLORS, REGION_TINT, ReplayModel, ReplayPerson, ReplayTile,
  TILE_FLIGHT_MS
} from './ContributorReplayModel';
import { contributorInitial } from './ContributorsData';
import { ReplayLayout } from './ContributorLayout';

const TAU = Math.PI * 2;
// 单个方块预合成图的边长与透明留边（px）：留边配合 SrcRectConstraint.FAST 避免纹理采样渗色。
const SPRITE_PX = 80;
const SPRITE_PAD = 2;
const SPRITE_CELL = SPRITE_PX + SPRITE_PAD * 2;
const SPRITE_VARIANTS = 5;
const MONOGRAM_PX = 96;
const AVATAR_PAD = 4;
const RING_WIDTH = 3;
// 手指推开方块的半径（设计单位）与弹簧参数。
const PUSH_RADIUS = 74;
const SPRING_STIFFNESS = 90;
const SPRING_DAMPING = 7.5;
// 288 个轮廓点按空间相位聚成 12 个静态 Path，每帧从 288 次 arc 降为最多 12 次 drawPath。
const GHOST_BUCKETS = 12;
// 头像互相挤开的力度、手指推开头像的半径与力度、拖起时的放大倍数与手指上方的避让（设计单位）。
const AVATAR_PUSH_RADIUS = 110;
const AVATAR_PUSH_FORCE = 3000;
const AVATAR_BUMP_FORCE = 1400;
const AVATAR_DRAG_SCALE = 1.22;
const AVATAR_DRAG_LIFT = 26;
// 名字气泡的设计尺寸。
const BUBBLE_WIDTH_UNIT = 150;
const BUBBLE_HEIGHT_UNIT = 40;
// 登场弹出：回弹曲线系数与浮起距离（设计单位）。
// 头像放完自己的方块后的淡出时长。
const AVATAR_FADE_MS = 360;
// 落位冲击：自己顺来向滑过头的初速度、邻居被顶开的初速度（设计单位 / 秒）。
const LAND_SLIDE = 110;
const LAND_BUMP = 60;
const POP_C1 = 1.2;
const POP_C3 = 2.2;
const LIFT_UNIT = 22;
const MAX_CACHE_PX = 4096;
const LABEL_WIDTH_UNIT = 98;
const LABEL_HEIGHT_SMALL_UNIT = 18;
const LABEL_HEIGHT_BIG_UNIT = 34;

const LINEAR_SAMPLING: drawing.SamplingOptions = new drawing.SamplingOptions(drawing.FilterMode.FILTER_MODE_LINEAR);
const EMPTY_RECT: common2D.Rect = { left: 0, top: 0, right: 0, bottom: 0 };
const REGION_RGB: Int32Array = parseRegionColors();

function parseRegionColors(): Int32Array {
  const out = new Int32Array(SPRITE_VARIANTS * 3);
  for (let i = 0; i < REGION_COLORS.length; i++) {
    const hex = REGION_COLORS[i];
    out[i * 3] = parseInt(hex.slice(1, 3), 16);
    out[i * 3 + 1] = parseInt(hex.slice(3, 5), 16);
    out[i * 3 + 2] = parseInt(hex.slice(5, 7), 16);
  }
  // 第 4 槽为纯白外圈（飞行 / 扫光 / 选中）。
  out[12] = 255;
  out[13] = 255;
  out[14] = 255;
  return out;
}

function clamp(v: number, lo: number, hi: number): number {
  return v < lo ? lo : (v > hi ? hi : v);
}

function createEmptyRgba(width: number, height: number): image.PixelMap | undefined {
  if (width < 1 || height < 1 || width > MAX_CACHE_PX || height > MAX_CACHE_PX) {
    return undefined;
  }
  try {
    return image.createPixelMapSync({
      size: { width: width, height: height },
      pixelFormat: image.PixelMapFormat.RGBA_8888,
      alphaType: image.AlphaType.PREMUL,
      editable: true
    });
  } catch (_error) {
    return undefined;
  }
}

// 转为 editable=false 的不可变 PixelMap，让 Rosen 持久缓存 GPU 纹理，避免每帧跨线程拷贝。
function freezeCopy(src: image.PixelMap, width: number, height: number): image.PixelMap | undefined {
  try {
    const buf = new ArrayBuffer(src.getPixelBytesNumber());
    src.readPixelsToBufferSync(buf);
    return image.createPixelMapSync(buf, {
      size: { width: width, height: height },
      srcPixelFormat: image.PixelMapFormat.RGBA_8888,
      pixelFormat: image.PixelMapFormat.RGBA_8888,
      alphaType: image.AlphaType.PREMUL,
      editable: false
    });
  } catch (_error) {
    return undefined;
  }
}

function freezeAndRelease(src: image.PixelMap, width: number, height: number): image.PixelMap {
  const frozen = freezeCopy(src, width, height);
  if (frozen !== undefined) {
    releasePixelMap(src);
    return frozen;
  }
  return src;
}

function releasePixelMap(pm: image.PixelMap | undefined): void {
  if (pm !== undefined) {
    pm.release().catch((): void => {});
  }
}

/** 回顾的一次触发：声音和触感按它对时，同一帧里最多出现几种。 */
export enum ReplayCue {
  Arrive = 1,
  Assemble = 2,
  Land = 3,
  Finish = 4
}

export interface ReplayCueEvent {
  kind: ReplayCue;
  personIndex: number;
  // 落位的方块序号（Land 用）
  count: number;
}

/**
 * 回顾的画面状态与原生 Drawing 绘制：时间轴、头像环、方块飞向图标、手指推开方块、点选高亮。
 * 坐标以设计画布（390 宽）等比放缩到 vp，绘制时由 RenderNode 的 drawing.Canvas 缩放到物理像素。
 */
export class ReplayScene {
  readonly model: ReplayModel;
  // 减弱动态：不扫光、不微闪
  private readonly reduceMotion: boolean;
  elapsed: number = 0;
  playing: boolean = true;
  scrubbing: boolean = false;
  selected: number = -1;
  // 手指在画布上的位置；on 为 false 时方块自己弹回
  private pointerOn: boolean = false;
  private pointerX: number = 0;
  private pointerY: number = 0;
  private pointerVX: number = 0;
  private pointerVY: number = 0;
  private width: number = 0;
  private height: number = 0;
  private unit: number = 1;
  private stageCenterY: number = 0;
  private density: number = 1;
  private fontFamily: string = '';
  private clock: number = 0;
  private ringRotation: number = 0;
  private camera: number = 0;

  // 人物扁平数组，避免逐帧解引用对象。
  private readonly personCount: number;
  private readonly personArriveAt: Float64Array;
  private readonly personArriveDoneAt: Float64Array;
  private readonly personFirstLaunchAt: Float64Array;
  private readonly personLeaveAt: Float64Array;
  private readonly personAngle: Float64Array;
  private readonly personRadiusX: Float32Array;
  private readonly personRadiusY: Float32Array;
  private readonly personRotFactor: Float32Array;
  private readonly personSize: Float32Array;
  private readonly personLabelLevel: Uint8Array;
  private readonly personHasCode: Uint8Array;
  private readonly personRegionMask: Uint8Array;
  private readonly maxAvatarFadeEnd: number;

  // 方块扁平数组（SoA）。
  private readonly tileCount: number;
  private readonly tilePerson: Int32Array;
  private readonly tileIx: Float32Array;
  private readonly tileIy: Float32Array;
  private readonly tileLaunchAt: Float64Array;
  private readonly tileLandAt: Float64Array;
  private readonly tileLandSorted: Float64Array;
  private readonly tileArc: Float32Array;
  private readonly tilePhase3: Float32Array;
  private readonly tileSweepBase: Float32Array;
  private readonly tileBaseSrc: common2D.Rect[];
  private readonly tileWhiteSrc: common2D.Rect[];
  private readonly firstLandAt: number;
  private readonly minIx: number;
  private readonly maxIx: number;
  private readonly minIy: number;
  private readonly maxIy: number;

  // 预分配的半透明叠层缓冲（两遍批处理用，避免每帧堆分配）。
  private readonly ovTile: Int32Array;
  private readonly ovX: Float32Array;
  private readonly ovY: Float32Array;
  private readonly ovR: Float32Array;
  private readonly ovAlpha: Uint8Array;
  private readonly ovWhite: Uint8Array;

  // 单张方块纹理图集：仅打包实际用到的 (person, variant) 槽位；staging 增量写入，绘制时懒冻结为不可变图集。
  private readonly slotCol: Int32Array;
  private readonly slotRow: Int32Array;
  private readonly atlasWidth: number;
  private readonly atlasHeight: number;
  private atlasStaging: image.PixelMap | undefined = undefined;
  private tileAtlas: image.PixelMap | undefined = undefined;
  private atlasDirty: boolean = false;

  // 预分桶的轮廓点 Path（归一化到图标坐标）。
  private readonly ghostPaths: drawing.Path[] = [];
  private readonly ghostPhases: Float32Array;

  // 每人一张带白圈的不可变圆形头像 + 可选文字标签位图。
  private sourceAvatars: Array<image.PixelMap | undefined> = [];
  private sourceBuilt: Uint8Array;
  private avatarSprites: Array<image.PixelMap | undefined> = [];
  private avatarDrawScale: Float32Array;
  private labelSprites: Array<image.PixelMap | undefined> = [];
  private labelScaleKey: number = 0;
  private labelFontKey: string = '';
  private monogramCanvas: OffscreenCanvas | undefined = undefined;
  private monogramSettings: RenderingContextSettings = new RenderingContextSettings(true);

  // 全部落位且静止时的整幅不可变图标缓存（只覆盖图标包围盒）。
  private mosaicCache: image.PixelMap | undefined = undefined;
  private mosaicDirty: boolean = true;
  private mosaicUnit: number = 0;
  private mosaicDensity: number = 0;
  private mosaicLeftRel: number = 0;
  private mosaicTopRel: number = 0;
  private mosaicWidthVp: number = 0;
  private mosaicHeightVp: number = 0;

  // 复用的绘图工具与矩形，保证热路径零堆分配。
  private readonly imageBrush: drawing.Brush = new drawing.Brush();
  private readonly fillBrush: drawing.Brush = new drawing.Brush();
  private readonly glowBrush: drawing.Brush = new drawing.Brush();
  private readonly solidPen: drawing.Pen = new drawing.Pen();
  private readonly dashedPen: drawing.Pen = new drawing.Pen();
  private readonly tmpDstRect: common2D.Rect = { left: 0, top: 0, right: 0, bottom: 0 };
  private readonly cueBuffer: ReplayCueEvent[] = [];

  private avatarX: Float64Array;
  private avatarY: Float64Array;
  private avatarSlotX: Float64Array;
  private avatarSlotY: Float64Array;
  private avatarProgress: Float64Array;
  private avatarEase: Float64Array;
  // 登场弹出的回弹曲线值（过冲后回到 1）
  private avatarPop: Float64Array;
  // 登场阶段头像被手指推开、被拖起、互相挤开的偏移与速度
  private avatarOffX: Float32Array;
  private avatarOffY: Float32Array;
  private avatarVelX: Float32Array;
  private avatarVelY: Float32Array;
  private avatarMotion: boolean = false;
  // 被拖起的人（-1 没有）与手指位置
  private dragPerson: number = -1;
  private dragX: number = 0;
  private dragY: number = 0;
  // 点头像弹一下的起始时刻（clock 秒）
  private bumpAt: Float64Array;
  // 读名字 / 预览：高亮这个人的方块但不开名片、不动镜头；-1 无
  preview: number = -1;
  private readPerson: number = -1;
  private readX: number = 0;
  private readY: number = 0;
  private bubbleSprites: Array<image.PixelMap | undefined> = [];
  private bubbleKey: number = 0;
  private offsetX: Float32Array;
  private offsetY: Float32Array;
  private velocityX: Float32Array;
  private velocityY: Float32Array;
  private glow: Float32Array;
  // 1 表示这块的余晖是落位闪光，衰减要快；手指划过会把它改回 0
  private glowFast: Uint8Array;
  private motionActive: boolean = false;
  private hasDisplacement: boolean = false;
  private landedSeen: number = 0;
  private arriveCursor: number = 0;
  private dragging: boolean = false;
  private downX: number = 0;
  private downY: number = 0;
  private lastElapsed: number = 0;
  private released: boolean = false;

  constructor(model: ReplayModel, startAt: number, reduceMotion: boolean) {
    this.model = model;
    this.reduceMotion = reduceMotion;

    const people = model.people.length;
    this.personCount = people;
    this.personArriveAt = new Float64Array(people);
    this.personArriveDoneAt = new Float64Array(people);
    this.personFirstLaunchAt = new Float64Array(people);
    this.personFirstLaunchAt.fill(Number.POSITIVE_INFINITY);
    this.personLeaveAt = new Float64Array(people);
    this.personAngle = new Float64Array(people);
    this.personRadiusX = new Float32Array(people);
    this.personRadiusY = new Float32Array(people);
    this.personRotFactor = new Float32Array(people);
    this.personSize = new Float32Array(people);
    this.personLabelLevel = new Uint8Array(people);
    this.personHasCode = new Uint8Array(people);
    this.personRegionMask = new Uint8Array(people);
    this.sourceBuilt = new Uint8Array(people);
    this.avatarDrawScale = new Float32Array(people);

    for (let i = 0; i < people; i++) {
      const entry: ReplayPerson = model.people[i];
      this.personArriveAt[i] = entry.arriveAt;
      this.personArriveDoneAt[i] = entry.arriveAt + FLY_MS;
      this.personAngle[i] = entry.angle;
      this.personRadiusX[i] = entry.radiusX;
      this.personRadiusY[i] = entry.radiusY;
      this.personRotFactor[i] = 1;
      this.personSize[i] = entry.size;
      this.personLabelLevel[i] = entry.labelLevel;
      this.personHasCode[i] = entry.person.codeCount > 0 ? 1 : 0;
      this.avatarDrawScale[i] = 1;
      this.sourceAvatars.push(undefined);
      this.avatarSprites.push(undefined);
      this.labelSprites.push(undefined);
    }
    const n = model.tiles.length;
    this.tileCount = n;
    this.tilePerson = new Int32Array(n);
    this.tileIx = new Float32Array(n);
    this.tileIy = new Float32Array(n);
    this.tileLaunchAt = new Float64Array(n);
    this.tileLandAt = new Float64Array(n);
    this.tileLandSorted = new Float64Array(n);
    this.tileArc = new Float32Array(n);
    this.tilePhase3 = new Float32Array(n);
    this.tileSweepBase = new Float32Array(n);
    this.tileBaseSrc = [];
    this.tileWhiteSrc = [];

    // 预分配 2*n 上限，避免同帧同时出现飞入淡入与 pop 叠层越界。
    const ovCap = Math.max(1, n * 2);
    this.ovTile = new Int32Array(ovCap);
    this.ovX = new Float32Array(ovCap);
    this.ovY = new Float32Array(ovCap);
    this.ovR = new Float32Array(ovCap);
    this.ovAlpha = new Uint8Array(ovCap);
    this.ovWhite = new Uint8Array(ovCap);

    let minLand = Number.POSITIVE_INFINITY;
    let minIx = Number.POSITIVE_INFINITY;
    let maxIx = Number.NEGATIVE_INFINITY;
    let minIy = Number.POSITIVE_INFINITY;
    let maxIy = Number.NEGATIVE_INFINITY;
    for (let i = 0; i < n; i++) {
      const tile: ReplayTile = model.tiles[i];
      const land = tile.launchAt + TILE_FLIGHT_MS;
      this.tilePerson[i] = tile.personIndex;
      this.personRegionMask[tile.personIndex] |= (1 << tile.region);
      this.tileIx[i] = tile.ix;
      this.tileIy[i] = tile.iy;
      this.tileLaunchAt[i] = tile.launchAt;
      if (tile.launchAt < this.personFirstLaunchAt[tile.personIndex]) {
        this.personFirstLaunchAt[tile.personIndex] = tile.launchAt;
      }
      if (tile.launchAt > this.personLeaveAt[tile.personIndex]) {
        this.personLeaveAt[tile.personIndex] = tile.launchAt;
      }
      this.tileLandAt[i] = land;
      this.tileLandSorted[i] = land;
      this.tileArc[i] = tile.arc;
      this.tilePhase3[i] = tile.phase * 3;
      this.tileSweepBase[i] = tile.ix * ICON_SCALE * 0.8 + tile.iy * ICON_SCALE * 0.6;
      if (land < minLand) { minLand = land; }
      if (tile.ix < minIx) { minIx = tile.ix; }
      if (tile.ix > maxIx) { maxIx = tile.ix; }
      if (tile.iy < minIy) { minIy = tile.iy; }
      if (tile.iy > maxIy) { maxIy = tile.iy; }
    }
    // 头像在自己最后一块方块出发后淡出
    let maxFade = model.assembleAt + 600;
    for (let i = 0; i < people; i++) {
      if (this.personLeaveAt[i] === 0) {
        this.personLeaveAt[i] = model.assembleAt;
        this.personFirstLaunchAt[i] = model.assembleAt;
      }
      this.personLeaveAt[i] += TILE_FLIGHT_MS * 0.2;
      maxFade = Math.max(maxFade, this.personLeaveAt[i] + AVATAR_FADE_MS);
    }
    this.maxAvatarFadeEnd = maxFade;
    this.tileLandSorted.sort();
    this.firstLandAt = n > 0 ? minLand : Number.POSITIVE_INFINITY;
    this.minIx = n > 0 ? minIx : 0;
    this.maxIx = n > 0 ? maxIx : 0;
    this.minIy = n > 0 ? minIy : 0;
    this.maxIy = n > 0 ? maxIy : 0;

    // 紧致排布单张图集槽位：每人只占实际出现的 region 加上第 4 槽（纯白圈）。
    const slotCount = people * SPRITE_VARIANTS;
    this.slotCol = new Int32Array(slotCount);
    this.slotRow = new Int32Array(slotCount);
    this.slotCol.fill(-1);
    this.slotRow.fill(-1);
    let usedSlots = 0;
    for (let p = 0; p < people; p++) {
      const mask = this.personRegionMask[p];
      for (let v = 0; v < SPRITE_VARIANTS; v++) {
        if (v === 4 || (mask & (1 << v)) !== 0) {
          usedSlots++;
        }
      }
    }
    const cols = Math.max(1, Math.ceil(Math.sqrt(usedSlots)));
    const rows = Math.max(1, Math.ceil(usedSlots / cols));
    this.atlasWidth = cols * SPRITE_CELL;
    this.atlasHeight = rows * SPRITE_CELL;
    const slotRects: Array<common2D.Rect | undefined> = [];
    for (let s = 0; s < slotCount; s++) {
      slotRects.push(undefined);
    }
    let cursor = 0;
    for (let p = 0; p < people; p++) {
      const mask = this.personRegionMask[p];
      for (let v = 0; v < SPRITE_VARIANTS; v++) {
        if (v < 4 && (mask & (1 << v)) === 0) {
          continue;
        }
        const col = cursor % cols;
        const row = Math.floor(cursor / cols);
        cursor++;
        const idx = p * SPRITE_VARIANTS + v;
        this.slotCol[idx] = col;
        this.slotRow[idx] = row;
        const left = col * SPRITE_CELL + SPRITE_PAD;
        const top = row * SPRITE_CELL + SPRITE_PAD;
        slotRects[idx] = { left: left, top: top, right: left + SPRITE_PX, bottom: top + SPRITE_PX };
      }
    }
    for (let i = 0; i < n; i++) {
      const tile: ReplayTile = model.tiles[i];
      this.tileBaseSrc.push(slotRects[tile.personIndex * SPRITE_VARIANTS + tile.region] ?? EMPTY_RECT);
      this.tileWhiteSrc.push(slotRects[tile.personIndex * SPRITE_VARIANTS + 4] ?? EMPTY_RECT);
    }

    // 预构建轮廓点分桶 Path。
    const bucketPaths: Array<drawing.Path | undefined> = [];
    for (let b = 0; b < GHOST_BUCKETS; b++) {
      bucketPaths.push(undefined);
    }
    const dotRadius = 1.5 / ICON_SCALE;
    for (const dot of model.ghostDots) {
      const raw = dot.x * 0.05 + dot.y * 0.07;
      const norm = ((raw % TAU) + TAU) % TAU;
      const b = Math.floor(norm / TAU * GHOST_BUCKETS) % GHOST_BUCKETS;
      let path = bucketPaths[b];
      if (path === undefined) {
        path = new drawing.Path();
        bucketPaths[b] = path;
      }
      path.addCircle(dot.x, dot.y, dotRadius, drawing.PathDirection.CLOCKWISE);
    }
    const activePhases: number[] = [];
    for (let b = 0; b < GHOST_BUCKETS; b++) {
      const path = bucketPaths[b];
      if (path !== undefined) {
        this.ghostPaths.push(path);
        activePhases.push((b + 0.5) * TAU / GHOST_BUCKETS);
      }
    }
    this.ghostPhases = new Float32Array(activePhases);

    this.offsetX = new Float32Array(n);
    this.offsetY = new Float32Array(n);
    this.velocityX = new Float32Array(n);
    this.velocityY = new Float32Array(n);
    this.glow = new Float32Array(n);
    this.glowFast = new Uint8Array(n);
    this.avatarX = new Float64Array(people);
    this.avatarY = new Float64Array(people);
    this.avatarSlotX = new Float64Array(people);
    this.avatarSlotY = new Float64Array(people);
    this.avatarProgress = new Float64Array(people);
    this.avatarEase = new Float64Array(people);
    this.avatarPop = new Float64Array(people);
    this.avatarOffX = new Float32Array(people);
    this.avatarOffY = new Float32Array(people);
    this.avatarVelX = new Float32Array(people);
    this.avatarVelY = new Float32Array(people);
    this.bumpAt = new Float64Array(people);
    this.bumpAt.fill(-9);
    for (let i = 0; i < people; i++) {
      this.bubbleSprites.push(undefined);
    }

    this.imageBrush.setColor(255, 255, 255, 255);
    this.imageBrush.setAntiAlias(true);
    this.fillBrush.setColor(255, 255, 255, 255);
    this.fillBrush.setAntiAlias(true);
    // 单位半径的偏蓝径向渐变：画的时候平移 + 缩放到目标位置与大小，避免叠圆带来的一圈圈色带。
    this.glowBrush.setColor(170, 210, 255, 255);
    this.glowBrush.setAntiAlias(true);
    this.glowBrush.setShaderEffect(drawing.ShaderEffect.createRadialGradient({ x: 0, y: 0 }, 1,
      [0x8CAAD2FF, 0x40AAD2FF, 0x00AAD2FF], drawing.TileMode.CLAMP, [0, 0.55, 1]));
    this.solidPen.setColor(255, 255, 255, 255);
    this.solidPen.setAntiAlias(true);
    this.dashedPen.setColor(255, 255, 255, 255);
    this.dashedPen.setAntiAlias(true);
    this.dashedPen.setPathEffect(drawing.PathEffect.createDashPathEffect([5, 4], 0));

    this.elapsed = startAt;
    this.lastElapsed = startAt;
    this.playing = startAt < model.endAt;
    this.resetCursors(startAt);
  }

  /**
   * 增量同步每位贡献者的源头像（只重绘 PixelMap 或字体发生变化的条目，不持有外部 PixelMap 所有权）。
   */
  syncAvatars(sources: Array<image.PixelMap | undefined>, fontFamily: string): boolean {
    if (this.released) {
      return false;
    }
    const fontChanged = this.fontFamily !== fontFamily;
    this.fontFamily = fontFamily;
    let changed = fontChanged;
    let spritesChanged = false;
    for (let i = 0; i < this.personCount; i++) {
      const next = sources[i];
      if (this.sourceBuilt[i] === 1 && this.sourceAvatars[i] === next && (!fontChanged || next !== undefined)) {
        continue;
      }
      this.sourceAvatars[i] = next;
      this.sourceBuilt[i] = 1;
      this.rebuildPersonSprites(i, next);
      changed = true;
      spritesChanged = true;
    }
    if (spritesChanged) {
      this.atlasDirty = true;
      this.mosaicDirty = true;
    }
    return changed;
  }

  private ensureAtlasStaging(): image.PixelMap | undefined {
    if (this.atlasStaging !== undefined) {
      return this.atlasStaging;
    }
    const staging = createEmptyRgba(this.atlasWidth, this.atlasHeight);
    if (staging !== undefined) {
      const off = new drawing.Canvas(staging);
      off.clear(0x00000000);
      this.atlasStaging = staging;
    }
    return staging;
  }

  private ensureTileAtlas(): image.PixelMap | undefined {
    if (!this.atlasDirty && this.tileAtlas !== undefined) {
      return this.tileAtlas;
    }
    const staging = this.atlasStaging;
    if (staging === undefined) {
      return undefined;
    }
    this.atlasDirty = false;
    releasePixelMap(this.tileAtlas);
    this.tileAtlas = freezeCopy(staging, this.atlasWidth, this.atlasHeight) ?? staging;
    return this.tileAtlas;
  }

  private rebuildPersonSprites(personIndex: number, borrowed: image.PixelMap | undefined): void {
    const tempMono = borrowed === undefined ? this.makeMonogram(this.model.people[personIndex]) : undefined;
    const source = borrowed ?? tempMono;
    releasePixelMap(this.avatarSprites[personIndex]);
    if (source !== undefined) {
      this.paintPersonAtlasSlots(personIndex, source);
      this.avatarSprites[personIndex] = this.makeAvatarSprite(personIndex, source);
    } else {
      this.avatarSprites[personIndex] = undefined;
    }
    releasePixelMap(tempMono);
  }

  private makeMonogram(entry: ReplayPerson): image.PixelMap | undefined {
    if (this.monogramCanvas === undefined) {
      this.monogramCanvas = new OffscreenCanvas(MONOGRAM_PX, MONOGRAM_PX, LengthMetricsUnit.PX);
    }
    const c = this.monogramCanvas.getContext('2d', this.monogramSettings);
    c.fillStyle = entry.person.color;
    c.fillRect(0, 0, MONOGRAM_PX, MONOGRAM_PX);
    c.fillStyle = '#FFFFFF';
    const family = this.fontFamily !== '' ? this.fontFamily : 'sans-serif';
    c.font = `600 ${Math.round(MONOGRAM_PX * 0.42)}px ${family}`;
    c.textAlign = 'center';
    c.textBaseline = 'middle';
    c.fillText(contributorInitial(entry.person.name), MONOGRAM_PX / 2, MONOGRAM_PX / 2 + 2);
    return c.getPixelMap(0, 0, MONOGRAM_PX, MONOGRAM_PX);
  }

  private paintPersonAtlasSlots(personIndex: number, source: image.PixelMap): void {
    const staging = this.ensureAtlasStaging();
    if (staging === undefined) {
      return;
    }
    const off = new drawing.Canvas(staging);
    const brush = new drawing.Brush();
    brush.setAntiAlias(true);
    const half = SPRITE_PX * 0.5;
    const inner = half * (this.model.tileSize * 0.5) / (this.model.tileSize * 0.5 + RING_WIDTH);
    const baseIdx = personIndex * SPRITE_VARIANTS;

    for (let v = 0; v < SPRITE_VARIANTS; v++) {
      const col = this.slotCol[baseIdx + v];
      if (col < 0) {
        continue;
      }
      const row = this.slotRow[baseIdx + v];
      const cellLeft = col * SPRITE_CELL;
      const cellTop = row * SPRITE_CELL;
      const cx = cellLeft + SPRITE_CELL * 0.5;
      const cy = cellTop + SPRITE_CELL * 0.5;

      // 先清该槽位，避免旧首字母边缘残留。
      off.save();
      off.clipRect({ left: cellLeft, top: cellTop, right: cellLeft + SPRITE_CELL, bottom: cellTop + SPRITE_CELL },
        drawing.ClipOp.INTERSECT, false);
      off.clear(0x00000000);

      const r = REGION_RGB[v * 3];
      const g = REGION_RGB[v * 3 + 1];
      const b = REGION_RGB[v * 3 + 2];
      brush.setColor(255, r, g, b);
      off.attachBrush(brush);
      off.drawCircle(cx, cy, half);

      const clipPath = new drawing.Path();
      clipPath.addCircle(cx, cy, inner, drawing.PathDirection.CLOCKWISE);
      off.clipPath(clipPath, drawing.ClipOp.INTERSECT, true);
      brush.setColor(255, 255, 255, 255);
      off.attachBrush(brush);
      off.drawImageRect(source, { left: cx - inner, top: cy - inner, right: cx + inner, bottom: cy + inner },
        LINEAR_SAMPLING);
      const tint = v === 4 ? 0 : REGION_TINT[v];
      if (tint > 0) {
        brush.setColor(Math.round(tint * 255), r, g, b);
        off.attachBrush(brush);
        off.drawCircle(cx, cy, inner);
      }
      off.restore();
    }
    off.detachBrush();
  }

  private makeAvatarSprite(personIndex: number, source: image.PixelMap): image.PixelMap | undefined {
    const sizeUnit = this.personSize[personIndex];
    const px = sizeUnit <= 16 ? 48 : (sizeUnit <= 46 ? 144 : 224);
    const pm = createEmptyRgba(px, px);
    if (pm === undefined) {
      return undefined;
    }
    const off = new drawing.Canvas(pm);
    off.clear(0x00000000);
    const half = px * 0.5;
    const outer = half - AVATAR_PAD;
    const rVp = sizeUnit * 0.5;
    const pxPerVp = outer / (rVp + 1);
    const circleR = rVp * pxPerVp;
    const strokeW = 2 * pxPerVp;
    this.avatarDrawScale[personIndex] = half / circleR;

    const clipPath = new drawing.Path();
    clipPath.addCircle(half, half, circleR, drawing.PathDirection.CLOCKWISE);
    const brush = new drawing.Brush();
    brush.setAntiAlias(true);
    brush.setColor(255, 255, 255, 255);
    off.save();
    off.clipPath(clipPath, drawing.ClipOp.INTERSECT, true);
    off.attachBrush(brush);
    off.drawImageRect(source, { left: half - circleR, top: half - circleR, right: half + circleR, bottom: half + circleR },
      LINEAR_SAMPLING);
    off.detachBrush();
    off.restore();

    const pen = new drawing.Pen();
    pen.setAntiAlias(true);
    pen.setColor(255, 255, 255, 255);
    pen.setStrokeWidth(strokeW);
    if (this.personHasCode[personIndex] === 0) {
      pen.setPathEffect(drawing.PathEffect.createDashPathEffect([5 * pxPerVp, 4 * pxPerVp], 0));
    }
    off.attachPen(pen);
    off.drawCircle(half, half, circleR);
    off.detachPen();
    return freezeAndRelease(pm, px, px);
  }

  private ensureLabels(): void {
    const scale = this.unit * this.density;
    if (scale <= 0) {
      return;
    }
    if (this.labelFontKey === this.fontFamily && Math.abs(this.labelScaleKey - scale) <= scale * 0.005) {
      return;
    }
    this.releaseLabels();
    this.labelScaleKey = scale;
    this.labelFontKey = this.fontFamily;
    const family = this.fontFamily !== '' ? this.fontFamily : 'sans-serif';
    let smallCanvas: OffscreenCanvas | undefined = undefined;
    let bigCanvas: OffscreenCanvas | undefined = undefined;
    const wPx = Math.max(2, Math.ceil(LABEL_WIDTH_UNIT * scale));
    const smallHPx = Math.max(2, Math.ceil(LABEL_HEIGHT_SMALL_UNIT * scale));
    const bigHPx = Math.max(2, Math.ceil(LABEL_HEIGHT_BIG_UNIT * scale));

    for (let i = 0; i < this.personCount; i++) {
      const level = this.personLabelLevel[i];
      if (level === 0) {
        continue;
      }
      const big = level === 2;
      const hPx = big ? bigHPx : smallHPx;
      let off: OffscreenCanvas;
      if (big) {
        if (bigCanvas === undefined) {
          bigCanvas = new OffscreenCanvas(wPx, hPx, LengthMetricsUnit.PX);
        }
        off = bigCanvas;
      } else {
        if (smallCanvas === undefined) {
          smallCanvas = new OffscreenCanvas(wPx, hPx, LengthMetricsUnit.PX);
        }
        off = smallCanvas;
      }
      const c = off.getContext('2d', this.monogramSettings);
      c.clearRect(0, 0, wPx, hPx);
      c.textAlign = 'center';
      c.textBaseline = 'top';
      c.fillStyle = 'rgba(255,255,255,0.95)';
      c.font = `${big ? 600 : 500} ${(big ? 13 : 11) * scale}px ${family}`;
      const entry = this.model.people[i];
      c.fillText(entry.person.name, wPx / 2, scale, 92 * scale);
      if (big) {
        c.fillStyle = 'rgba(255,255,255,0.78)';
        c.font = `400 ${11 * scale}px ${family}`;
        c.fillText(`${entry.person.codeCount + entry.person.issueCount}`, wPx / 2, 18 * scale, 92 * scale);
      }
      this.labelSprites[i] = c.getPixelMap(0, 0, wPx, hPx);
    }
  }

  private ensureMosaicCache(atlas: image.PixelMap): image.PixelMap | undefined {
    if (this.tileCount === 0 || this.unit <= 0 || this.density <= 0) {
      return undefined;
    }
    const scaleMatch = Math.abs(this.mosaicUnit - this.unit) <= this.unit * 0.002 &&
      Math.abs(this.mosaicDensity - this.density) <= 0.01;
    if (!this.mosaicDirty && scaleMatch && this.mosaicCache !== undefined) {
      return this.mosaicCache;
    }
    releasePixelMap(this.mosaicCache);
    this.mosaicCache = undefined;
    this.mosaicDirty = false;
    this.mosaicUnit = this.unit;
    this.mosaicDensity = this.density;

    const unit = this.unit;
    const su = ICON_SCALE * unit;
    const baseRadius = (this.model.tileSize * 0.5 + RING_WIDTH) * unit;
    const margin = baseRadius + 2 * unit;
    const leftRel = this.minIx * su - margin;
    const topRel = this.minIy * su - margin;
    const widthVp = (this.maxIx - this.minIx) * su + margin * 2;
    const heightVp = (this.maxIy - this.minIy) * su + margin * 2;
    const wPx = Math.max(1, Math.ceil(widthVp * this.density));
    const hPx = Math.max(1, Math.ceil(heightVp * this.density));
    const pm = createEmptyRgba(wPx, hPx);
    if (pm === undefined) {
      return undefined;
    }
    const off = new drawing.Canvas(pm);
    off.clear(0x00000000);
    off.scale(wPx / widthVp, hPx / heightVp);
    off.translate(-leftRel, -topRel);
    this.imageBrush.setAlpha(255);
    off.attachBrush(this.imageBrush);
    const dst = this.tmpDstRect;
    for (let i = 0; i < this.tileCount; i++) {
      const x = this.tileIx[i] * su;
      const y = this.tileIy[i] * su;
      dst.left = x - baseRadius;
      dst.top = y - baseRadius;
      dst.right = x + baseRadius;
      dst.bottom = y + baseRadius;
      off.drawImageRectWithSrc(atlas, this.tileBaseSrc[i], dst, LINEAR_SAMPLING, drawing.SrcRectConstraint.FAST);
    }
    off.detachBrush();
    this.mosaicLeftRel = leftRel;
    this.mosaicTopRel = topRel;
    this.mosaicWidthVp = widthVp;
    this.mosaicHeightVp = heightVp;
    this.mosaicCache = freezeAndRelease(pm, wPx, hPx);
    return this.mosaicCache;
  }

  private releaseLabels(): void {
    for (let i = 0; i < this.labelSprites.length; i++) {
      releasePixelMap(this.labelSprites[i]);
      this.labelSprites[i] = undefined;
    }
    this.labelScaleKey = 0;
  }

  /** 离开时释放所有自建离屏位图，不释放外部共享的头像 PixelMap。 */
  release(): void {
    this.released = true;
    if (this.tileAtlas !== this.atlasStaging) {
      releasePixelMap(this.tileAtlas);
    }
    this.tileAtlas = undefined;
    releasePixelMap(this.atlasStaging);
    this.atlasStaging = undefined;
    for (let i = 0; i < this.avatarSprites.length; i++) {
      releasePixelMap(this.avatarSprites[i]);
      this.avatarSprites[i] = undefined;
    }
    this.releaseLabels();
    for (let i = 0; i < this.bubbleSprites.length; i++) {
      releasePixelMap(this.bubbleSprites[i]);
      this.bubbleSprites[i] = undefined;
    }
    releasePixelMap(this.mosaicCache);
    this.mosaicCache = undefined;
    this.monogramCanvas = undefined;
    this.sourceAvatars = [];
  }

  resize(layout: ReplayLayout, density: number): void {
    this.width = layout.width;
    this.height = layout.height;
    this.unit = layout.unit;
    this.stageCenterY = layout.centerY;
    if (density > 0) {
      this.density = density;
    }
  }

  /** 手指推方块的力度 0~1，声音的沙沙声按它走。 */
  rustleLevel(): number {
    if (!this.pointerOn || !this.dragging) {
      return 0;
    }
    return clamp(Math.sqrt(this.pointerVX * this.pointerVX + this.pointerVY * this.pointerVY) / 2500, 0, 1);
  }

  isFinished(): boolean {
    return this.elapsed >= this.model.landedAt;
  }

  /** 当前是否处于周期扫光窗口内（返回第几轮扫光，未扫光返回 -1）。 */
  idleSweepCycle(): number {
    if (this.reduceMotion || this.elapsed < this.model.endAt || this.selected >= 0) {
      return -1;
    }
    return (this.clock % 8) < 1.2 ? Math.floor(this.clock / 8) : -1;
  }

  /** 是否有方块弹簧位移或余晖仍在衰减。 */
  isSpringActive(): boolean {
    return this.motionActive || this.pointerOn;
  }

  cameraProgress(): number {
    return this.camera;
  }

  private lastBump(): number {
    let latest = -9;
    for (let i = 0; i < this.personCount; i++) {
      if (this.bumpAt[i] > latest) {
        latest = this.bumpAt[i];
      }
    }
    return latest;
  }

  /** 是否仍有需要持续推进的视觉变化；减弱动态且静止时可停掉帧循环省电。 */
  needsAnimation(): boolean {
    if (this.playing || this.scrubbing || this.pointerOn || this.dragging || this.motionActive || this.avatarMotion ||
      this.dragPerson >= 0 || this.readPerson >= 0 || this.clock - this.lastBump() < 1.2) {
      return true;
    }
    const targetCamera = this.selected >= 0 ? 1 : 0;
    if (Math.abs(this.camera - targetCamera) > 0.001) {
      return true;
    }
    const waveEnd = this.model.landedAt + 1320;
    if (this.elapsed >= this.model.landedAt && this.elapsed <= waveEnd) {
      return true;
    }
    if (!this.reduceMotion) {
      return this.elapsed < this.model.landedAt || this.selected < 0;
    }
    return false;
  }

  private resetCursors(ms: number): void {
    let landed = 0;
    while (landed < this.tileCount && ms >= this.tileLandSorted[landed]) {
      landed++;
    }
    this.landedSeen = landed;
    let arrived = 0;
    while (arrived < this.personCount && ms >= this.personArriveDoneAt[arrived]) {
      arrived++;
    }
    this.arriveCursor = arrived;
  }

  private clearTileMotion(): void {
    if (!this.motionActive && !this.hasDisplacement) {
      return;
    }
    this.offsetX.fill(0);
    this.offsetY.fill(0);
    this.velocityX.fill(0);
    this.velocityY.fill(0);
    this.glow.fill(0);
    this.glowFast.fill(0);
    this.motionActive = false;
    this.hasDisplacement = false;
  }

  private clearAvatarMotion(): void {
    this.avatarOffX.fill(0);
    this.avatarOffY.fill(0);
    this.avatarVelX.fill(0);
    this.avatarVelY.fill(0);
    this.avatarMotion = false;
    this.dragPerson = -1;
  }

  seek(ms: number): void {
    this.clearAvatarMotion();
    this.elapsed = clamp(ms, 0, this.model.endAt + 1);
    this.lastElapsed = this.elapsed;
    this.selected = -1;
    this.resetCursors(this.elapsed);
    if (this.elapsed < this.firstLandAt) {
      this.clearTileMotion();
    }
  }

  restart(): void {
    this.clearAvatarMotion();
    this.elapsed = 0;
    this.lastElapsed = 0;
    this.playing = true;
    this.selected = -1;
    this.landedSeen = 0;
    this.arriveCursor = 0;
    this.clearTileMotion();
  }

  /** 推进一帧，返回复用的触发点数组（调用方勿跨帧持有）。 */
  step(deltaMs: number): ReplayCueEvent[] {
    const dt = deltaMs > 50 ? 0.05 : (deltaMs > 0 ? deltaMs * 0.001 : 0);
    this.clock += dt;
    if (!this.reduceMotion) {
      this.ringRotation += dt * 0.1;
    }
    const cues = this.cueBuffer;
    cues.length = 0;
    if (this.playing && !this.scrubbing) {
      this.elapsed += deltaMs;
      if (this.elapsed >= this.model.endAt) {
        this.elapsed = this.model.endAt + 1;
        this.playing = false;
      }
      this.collectCues(this.lastElapsed, this.elapsed, cues);
      this.kickLandings(this.lastElapsed, this.elapsed);
    }
    this.lastElapsed = this.elapsed;
    const target = this.selected >= 0 ? 1 : 0;
    const camDiff = target - this.camera;
    if (Math.abs(camDiff) <= 0.0005) {
      this.camera = target;
    } else {
      const blend = dt * 7;
      this.camera += camDiff * (blend > 1 ? 1 : blend);
    }
    this.stepTiles(dt);
    this.stepAvatars(dt);
    return cues;
  }

  /** 方块落位：亮一下头像脸，顺着来向冲过头一点再弹回，顺带把落点周围已落位的邻居轻轻顶开。 */
  private kickLandings(from: number, to: number): void {
    if (this.reduceMotion || to <= from || to < this.firstLandAt) {
      return;
    }
    const unit = this.unit;
    const su = ICON_SCALE * this.viewUnit();
    const cx = this.iconCenterX();
    const cy = this.iconCenterY();
    const nearSq = 46 * unit * 46 * unit;
    let prepared = false;
    for (let i = 0; i < this.tileCount; i++) {
      const land = this.tileLandAt[i];
      if (!(from < land && to >= land)) {
        continue;
      }
      if (!prepared) {
        this.computeAvatars();
        prepared = true;
      }
      const owner = this.tilePerson[i];
      const tx = cx + this.tileIx[i] * su;
      const ty = cy + this.tileIy[i] * su;
      const ox = this.avatarSlotX[owner];
      const oy = this.avatarSlotY[owner];
      const dx = tx - ox;
      const dy = ty - oy;
      const k = this.tileArc[i];
      const gx = tx - (ox + dx * 0.68 - dy * k * 0.45);
      const gy = ty - (oy + dy * 0.68 + dx * k * 0.45);
      const gl = Math.sqrt(gx * gx + gy * gy) || 1;
      this.velocityX[i] += gx / gl * LAND_SLIDE * unit;
      this.velocityY[i] += gy / gl * LAND_SLIDE * unit;
      this.glow[i] = 1;
      this.glowFast[i] = 1;
      for (let j = 0; j < this.tileCount; j++) {
        if (j === i || to < this.tileLandAt[j]) {
          continue;
        }
        const nx = cx + this.tileIx[j] * su - tx;
        const ny = cy + this.tileIy[j] * su - ty;
        const dSq = nx * nx + ny * ny;
        if (dSq < nearSq && dSq > 0.01) {
          const d = Math.sqrt(dSq);
          const w = 1 - d / (46 * unit);
          this.velocityX[j] += nx / d * LAND_BUMP * unit * w;
          this.velocityY[j] += ny / d * LAND_BUMP * unit * w;
        }
      }
      this.motionActive = true;
    }
  }

  private collectCues(from: number, to: number, out: ReplayCueEvent[]): void {
    const model = this.model;
    while (this.arriveCursor < this.personCount && to >= this.personArriveDoneAt[this.arriveCursor]) {
      if (from < this.personArriveDoneAt[this.arriveCursor]) {
        out.push({ kind: ReplayCue.Arrive, personIndex: this.arriveCursor, count: 0 });
      }
      this.arriveCursor++;
    }
    if (from < model.assembleAt && to >= model.assembleAt) {
      out.push({ kind: ReplayCue.Assemble, personIndex: -1, count: 0 });
    }
    let landed = this.landedSeen;
    while (landed < this.tileCount && to >= this.tileLandSorted[landed]) {
      landed++;
    }
    if (landed > this.landedSeen) {
      out.push({ kind: ReplayCue.Land, personIndex: -1, count: landed });
      this.landedSeen = landed;
    }
    if (from < model.landedAt && to >= model.landedAt) {
      out.push({ kind: ReplayCue.Finish, personIndex: -1, count: 0 });
    }
  }

  private iconCenterX(): number {
    return this.width * 0.5;
  }

  private iconCenterY(): number {
    return this.stageCenterY - 100 * this.unit * this.camera;
  }

  private viewUnit(): number {
    return this.unit * (1 - 0.14 * this.camera);
  }

  /** 登场阶段头像是一个个软球：被手指推开、被拖起、靠太近互相挤开，松手后弹回原位。 */
  private stepAvatars(dt: number): void {
    const live = this.elapsed < this.model.assembleAt + 700 && !this.reduceMotion;
    if (!live) {
      if (this.avatarMotion) {
        this.avatarOffX.fill(0);
        this.avatarOffY.fill(0);
        this.avatarVelX.fill(0);
        this.avatarVelY.fill(0);
        this.avatarMotion = false;
      }
      return;
    }
    if (!this.avatarMotion && !this.pointerOn && this.dragPerson < 0) {
      return;
    }
    this.computeAvatars();
    const unit = this.unit;
    const vu = this.viewUnit();
    const pushR = AVATAR_PUSH_RADIUS * unit;
    let any = false;
    for (let i = 0; i < this.personCount; i++) {
      if (this.avatarProgress[i] < 1) {
        this.avatarOffX[i] = 0;
        this.avatarOffY[i] = 0;
        this.avatarVelX[i] = 0;
        this.avatarVelY[i] = 0;
        continue;
      }
      let ox = this.avatarOffX[i];
      let oy = this.avatarOffY[i];
      let vx = this.avatarVelX[i];
      let vy = this.avatarVelY[i];
      const sx = this.avatarSlotX[i];
      const sy = this.avatarSlotY[i];
      if (i === this.dragPerson) {
        const tx = this.dragX - sx;
        const ty = this.dragY - AVATAR_DRAG_LIFT * vu - sy;
        vx += (-300 * (ox - tx) - 26 * vx) * dt;
        vy += (-300 * (oy - ty) - 26 * vy) * dt;
        ox += vx * dt;
        oy += vy * dt;
        this.avatarOffX[i] = ox;
        this.avatarOffY[i] = oy;
        this.avatarVelX[i] = vx;
        this.avatarVelY[i] = vy;
        any = true;
        continue;
      }
      if (this.pointerOn && this.dragPerson < 0) {
        const dx = sx + ox - this.pointerX;
        const dy = sy + oy - this.pointerY;
        const d = Math.sqrt(dx * dx + dy * dy);
        if (d < pushR) {
          const w = 1 - d / pushR;
          const nx = d > 0.1 ? dx / d : 0;
          const ny = d > 0.1 ? dy / d : 1;
          vx += (nx * AVATAR_PUSH_FORCE * unit * w + this.pointerVX * 0.6 * w) * dt;
          vy += (ny * AVATAR_PUSH_FORCE * unit * w + this.pointerVY * 0.6 * w) * dt;
        }
      }
      // 靠得比两个半径加 8 还近就互相推开，被推的再去推别人，一碰带起一片。
      for (let j = 0; j < this.personCount; j++) {
        if (j === i || this.avatarProgress[j] < 1) {
          continue;
        }
        const dx = sx + ox - (this.avatarSlotX[j] + this.avatarOffX[j]);
        const dy = sy + oy - (this.avatarSlotY[j] + this.avatarOffY[j]);
        const gap = (this.personSize[i] + this.personSize[j]) * 0.5 * vu + 8 * unit;
        const dSq = dx * dx + dy * dy;
        if (dSq < gap * gap && dSq > 0.01) {
          const d = Math.sqrt(dSq);
          const w = 1 - d / gap;
          vx += dx / d * AVATAR_BUMP_FORCE * unit * w * dt;
          vy += dy / d * AVATAR_BUMP_FORCE * unit * w * dt;
        }
      }
      vx += (-55 * ox - 6 * vx) * dt;
      vy += (-55 * oy - 6 * vy) * dt;
      ox += vx * dt;
      oy += vy * dt;
      if (Math.abs(ox) < 0.05 && Math.abs(oy) < 0.05 && Math.abs(vx) < 0.5 && Math.abs(vy) < 0.5) {
        ox = 0;
        oy = 0;
        vx = 0;
        vy = 0;
      } else {
        any = true;
      }
      this.avatarOffX[i] = ox;
      this.avatarOffY[i] = oy;
      this.avatarVelX[i] = vx;
      this.avatarVelY[i] = vy;
    }
    this.avatarMotion = any;
  }

  private stepTiles(dt: number): void {
    if (this.elapsed < this.firstLandAt) {
      this.clearTileMotion();
      return;
    }
    if (!this.pointerOn && !this.motionActive) {
      return;
    }
    const cx = this.iconCenterX();
    const cy = this.iconCenterY();
    const su = ICON_SCALE * this.viewUnit();
    const radius = PUSH_RADIUS * this.unit;
    const radiusSq = radius * radius;
    const invRadius = radius > 0 ? 1 / radius : 0;
    const decay = Math.exp(-dt * 1.6);
    const decayFast = Math.exp(-dt * 5);
    const pointerOn = this.pointerOn;
    const px = this.pointerX;
    const py = this.pointerY;
    const pvx = this.pointerVX * 0.9;
    const pvy = this.pointerVY * 0.9;
    const el = this.elapsed;
    let anyMotion = false;
    let anyDisp = false;

    for (let i = 0; i < this.tileCount; i++) {
      if (el < this.tileLandAt[i]) {
        this.offsetX[i] = 0;
        this.offsetY[i] = 0;
        this.velocityX[i] = 0;
        this.velocityY[i] = 0;
        this.glow[i] = 0;
        continue;
      }
      let vx = this.velocityX[i];
      let vy = this.velocityY[i];
      let ox = this.offsetX[i];
      let oy = this.offsetY[i];
      let g = this.glow[i];

      if (pointerOn) {
        const dx = cx + this.tileIx[i] * su + ox - px;
        const dy = cy + this.tileIy[i] * su + oy - py;
        const dSq = dx * dx + dy * dy;
        if (dSq < radiusSq) {
          const d = Math.sqrt(dSq);
          const u = 1 - d * invRadius;
          const w = u * u;
          const invD = d > 0.1 ? 1 / d : 0;
          const nx = d > 0.1 ? dx * invD : 0;
          const ny = d > 0.1 ? dy * invD : 1;
          vx += (nx * 1500 * w + pvx * w) * dt;
          vy += (ny * 1500 * w + pvy * w) * dt;
          if (u > g) {
            g = u;
            this.glowFast[i] = 0;
          }
        }
      }

      if (ox !== 0 || oy !== 0 || vx !== 0 || vy !== 0) {
        vx += (-SPRING_STIFFNESS * ox - SPRING_DAMPING * vx) * dt;
        vy += (-SPRING_STIFFNESS * oy - SPRING_DAMPING * vy) * dt;
        ox += vx * dt;
        oy += vy * dt;
        if (Math.abs(ox) < 0.05 && Math.abs(oy) < 0.05 && Math.abs(vx) < 0.5 && Math.abs(vy) < 0.5) {
          ox = 0;
          oy = 0;
          vx = 0;
          vy = 0;
        } else {
          anyMotion = true;
          anyDisp = true;
        }
        this.offsetX[i] = ox;
        this.offsetY[i] = oy;
        this.velocityX[i] = vx;
        this.velocityY[i] = vy;
      }
      if (g > 0) {
        g *= this.glowFast[i] === 1 ? decayFast : decay;
        if (g < 0.004) {
          g = 0;
          this.glowFast[i] = 0;
        } else {
          anyMotion = true;
        }
        this.glow[i] = g;
      }
    }
    this.motionActive = anyMotion;
    this.hasDisplacement = anyDisp;
    if (pointerOn) {
      // 按 30Hz 原参考步长做指数衰减，保证 120Hz 下手势惯性手感一致。
      const dragDecay = Math.pow(0.8, dt * 30);
      this.pointerVX *= dragDecay;
      this.pointerVY *= dragDecay;
    }
  }

  // ---------- 手势 ----------
  /** 按下；登场阶段按在头像上就是把它拿起来，返回被拿起的人（没有返回 -1）。 */
  pointerDown(x: number, y: number): number {
    this.pointerOn = true;
    this.pointerX = x;
    this.pointerY = y;
    this.pointerVX = 0;
    this.pointerVY = 0;
    this.downX = x;
    this.downY = y;
    this.dragging = false;
    this.dragPerson = -1;
    if (this.elapsed < this.model.assembleAt) {
      const hit = this.hitAvatar(x, y);
      if (hit >= 0) {
        this.dragPerson = hit;
        this.dragX = x;
        this.dragY = y;
        this.bumpAt[hit] = this.clock;
        return hit;
      }
    }
    return -1;
  }

  pointerMove(x: number, y: number, deltaMs: number): void {
    const moveDx = x - this.downX;
    const moveDy = y - this.downY;
    if (!this.dragging && moveDx * moveDx + moveDy * moveDy > 36) {
      this.dragging = true;
    }
    const dt = deltaMs > 4 ? deltaMs * 0.001 : 0.004;
    this.pointerVX = clamp((x - this.pointerX) / dt, -2500, 2500);
    this.pointerVY = clamp((y - this.pointerY) / dt, -2500, 2500);
    this.pointerX = x;
    this.pointerY = y;
    this.dragX = x;
    this.dragY = y;
  }

  /** 抬手：没拖动就是点按，返回点中的人（没点中返回 -1）；拖动过返回 -2。拖起的头像松手弹回，顺势甩出会带惯性。 */
  pointerUp(): number {
    const moved = this.dragging;
    const held = this.dragPerson;
    if (held >= 0 && moved) {
      this.avatarVelX[held] += clamp(this.pointerVX, -1500, 1500) * 0.3;
      this.avatarVelY[held] += clamp(this.pointerVY, -1500, 1500) * 0.3;
    }
    this.dragPerson = -1;
    this.pointerOn = false;
    this.dragging = false;
    if (moved) {
      return -2;
    }
    if (held >= 0) {
      return held;
    }
    return this.hitPerson(this.downX, this.downY);
  }

  /** 拼完后按住某一块进入读名字：名字气泡跟着手指，高亮这个人所有的块；返回这个人（没按在块上返回 -1）。 */
  beginRead(): number {
    if (this.elapsed < this.model.landedAt) {
      return -1;
    }
    const hit = this.hitPerson(this.downX, this.downY);
    if (hit < 0) {
      return -1;
    }
    this.pointerOn = false;
    this.readPerson = hit;
    this.preview = hit;
    this.readX = this.pointerX;
    this.readY = this.pointerY;
    return hit;
  }

  /** 读名字时手指移动：划到另一个人返回新的人，否则返回 -1。 */
  readMove(x: number, y: number): number {
    this.readX = x;
    this.readY = y;
    const hit = this.hitPerson(x, y);
    if (hit >= 0 && hit !== this.readPerson) {
      this.readPerson = hit;
      this.preview = hit;
      return hit;
    }
    return -1;
  }

  endRead(): void {
    this.readPerson = -1;
    this.preview = -1;
    this.dragging = false;
  }

  isReading(): boolean {
    return this.readPerson >= 0;
  }

  /** 登场阶段命中某位已弹出的头像。 */
  private hitAvatar(x: number, y: number): number {
    this.computeAvatars();
    const vu = this.viewUnit();
    for (let i = this.personCount - 1; i >= 0; i--) {
      if (this.avatarProgress[i] >= 1) {
        const hitR = this.personSize[i] * vu * 0.5 + 10;
        const dx = this.avatarX[i] - x;
        const dy = this.avatarY[i] - y;
        if (dx * dx + dy * dy < hitR * hitR) {
          return i;
        }
      }
    }
    return -1;
  }

  private hitPerson(x: number, y: number): number {
    const model = this.model;
    const unit = this.unit;
    if (this.elapsed >= model.landedAt) {
      const cx = this.iconCenterX();
      const cy = this.iconCenterY();
      const su = ICON_SCALE * this.viewUnit();
      let best = -1;
      let bestDistSq = 20 * unit * 20 * unit;
      for (let i = 0; i < this.tileCount; i++) {
        const dx = cx + this.tileIx[i] * su + this.offsetX[i] - x;
        const dy = cy + this.tileIy[i] * su + this.offsetY[i] - y;
        const dSq = dx * dx + dy * dy;
        if (dSq < bestDistSq) {
          bestDistSq = dSq;
          best = this.tilePerson[i];
        }
      }
      return best;
    }
    if (this.elapsed < model.assembleAt) {
      return this.hitAvatar(x, y);
    }
    return -1;
  }

  // ---------- 绘制 ----------
  private computeAvatars(): void {
    const vu = this.viewUnit();
    const cx = this.iconCenterX();
    const cy = this.iconCenterY();
    const el = this.elapsed;
    const rot = this.ringRotation;
    const invFly = 1 / FLY_MS;
    for (let i = 0; i < this.personCount; i++) {
      const raw = (el - this.personArriveAt[i]) * invFly;
      const progress = raw <= 0 ? 0 : (raw >= 1 ? 1 : raw);
      const inv = 1 - progress;
      const e = 1 - inv * inv * inv;
      const theta = this.personAngle[i] + this.personRotFactor[i] * rot;
      const rx = vu * this.personRadiusX[i];
      const ry = vu * this.personRadiusY[i];
      this.avatarProgress[i] = progress;
      this.avatarEase[i] = e;
      this.avatarPop[i] = 1 - POP_C3 * inv * inv * inv + POP_C1 * inv * inv;
      this.avatarX[i] = cx + rx * Math.cos(theta) + this.avatarOffX[i];
      this.avatarY[i] = cy + ry * Math.sin(theta) + LIFT_UNIT * vu * (1 - e) + this.avatarOffY[i];
      this.avatarSlotX[i] = cx + rx * Math.cos(theta);
      this.avatarSlotY[i] = cy + ry * Math.sin(theta);
    }
  }

  private sweepValue(): number {
    if (this.reduceMotion) {
      return NaN;
    }
    const model = this.model;
    let phase = (this.elapsed - (model.landedAt - 250)) / 1200;
    if (!(phase >= 0 && phase <= 1) && this.elapsed >= model.endAt) {
      phase = (this.clock % 8) / 1.2;
    }
    if (phase < 0 || phase > 1) {
      return NaN;
    }
    return -160 + phase * 780;
  }

  /** 直接向 RenderNode 提供的原生 drawing.Canvas 录制绘制指令（物理像素坐标）。 */
  draw(canvas: drawing.Canvas, pxWidth: number, pxHeight: number): void {
    if (this.released || this.width <= 0 || this.height <= 0 || pxWidth <= 0 || pxHeight <= 0) {
      return;
    }
    const sx = pxWidth / this.width;
    const sy = pxHeight / this.height;
    if (Math.abs(sx - this.density) > 0.01) {
      this.density = sx;
    }

    const model = this.model;
    const el = this.elapsed;
    const cx = this.iconCenterX();
    const cy = this.iconCenterY();
    const vu = this.viewUnit();

    canvas.save();
    canvas.scale(sx, sy);

    if (el < model.landedAt || el < this.maxAvatarFadeEnd) {
      this.computeAvatars();
    }
    if (el < model.assembleAt) {
      this.drawGhostDots(canvas, cx, cy, ICON_SCALE * vu);
    }
    if (el < this.maxAvatarFadeEnd) {
      this.drawAvatars(canvas, cx, cy, vu);
    }
    if (el >= model.assembleAt) {
      this.drawTiles(canvas, cx, cy, vu);
    }
    if (el >= model.landedAt && el <= model.landedAt + 1320) {
      this.drawWaves(canvas, cx, cy, vu);
    }
    this.drawBubble(canvas, vu);

    canvas.detachBrush();
    canvas.detachPen();
    canvas.restore();
  }

  private drawGhostDots(canvas: drawing.Canvas, cx: number, cy: number, su: number): void {
    const count = this.ghostPaths.length;
    if (count === 0) {
      return;
    }
    canvas.save();
    canvas.translate(cx, cy);
    canvas.scale(su, su);
    const t = this.clock * 2;
    const brush = this.fillBrush;
    for (let b = 0; b < count; b++) {
      const a = Math.round((0.16 + 0.1 * Math.sin(t + this.ghostPhases[b])) * 255);
      brush.setAlpha(a);
      canvas.attachBrush(brush);
      canvas.drawPath(this.ghostPaths[b]);
    }
    canvas.detachBrush();
    canvas.restore();
  }

  /** 拼完那一刻一团偏蓝的柔光从图标中心漾开（不画圆环）。 */
  private drawWaves(canvas: drawing.Canvas, cx: number, cy: number, vu: number): void {
    const t = this.elapsed - this.model.landedAt;
    if (t < 0 || t > 1100) {
      return;
    }
    const k = t / 1100;
    const inv = 1 - k;
    const eased = 1 - inv * inv * inv;
    const radius = 210 * vu * (0.4 + 1.9 * eased);
    const a = Math.round(0.85 * inv * 255);
    if (a > 0) {
      this.drawSoftGlow(canvas, cx, cy, radius, a);
    }
  }

  private drawSoftGlow(canvas: drawing.Canvas, x: number, y: number, radius: number, alpha: number): void {
    this.glowBrush.setAlpha(alpha);
    canvas.attachBrush(this.glowBrush);
    canvas.save();
    canvas.translate(x, y);
    canvas.scale(radius, radius);
    canvas.drawCircle(0, 0, 1);
    canvas.restore();
    canvas.detachBrush();
  }

  private drawAvatars(canvas: drawing.Canvas, cx: number, cy: number, vu: number): void {
    this.ensureLabels();
    const el = this.elapsed;
    const sel = this.selected;
    const dst = this.tmpDstRect;
    let lastImgAlpha = -1;

    for (let i = 0; i < this.personCount; i++) {
      const progress = this.avatarProgress[i];
      if (progress <= 0) {
        continue;
      }
      const rawFade = 1 - clamp((el - this.personLeaveAt[i]) / AVATAR_FADE_MS, 0, 1);
      if (rawFade <= 0.01) {
        continue;
      }
      const x = this.avatarX[i];
      const y = this.avatarY[i];
      const dim = sel >= 0 && sel !== i ? 0.3 : 1;
      const alpha = (progress * 2.5 < 1 ? progress * 2.5 : 1) * rawFade * dim;
      const alphaByte = Math.round(alpha * 255);
      if (alphaByte <= 0) {
        continue;
      }
      // 拆分开始后，头像随自己的方块被一块块取走而均匀缩小，放完淡出。
      let left = 1;
      if (el >= this.model.assembleAt) {
        const first = this.personFirstLaunchAt[i];
        left = 1 - clamp((el - first) / Math.max(1, this.personLeaveAt[i] - TILE_FLIGHT_MS * 0.2 - first), 0, 1);
      }
      const bumpT = this.clock - this.bumpAt[i];
      const bump = bumpT < 1.2 ? 0.4 * Math.exp(-5 * bumpT) * Math.cos(15 * bumpT) : 0;
      const lift = i === this.dragPerson ? AVATAR_DRAG_SCALE : 1;
      const r = this.personSize[i] * vu * (0.3 + 0.7 * this.avatarPop[i]) * (1 - 0.5 * (1 - rawFade)) * (0.5 + 0.5 * left) *
        (1 + bump) * lift * 0.5;

      // 弹出时身后漾开一团渐隐的柔光（叠几层半透明实心圆近似渐变）。
      if (progress < 1) {
        const inv = 1 - progress;
        const glowAlpha = 0.9 * inv * inv * alpha;
        const glowR = r * (1.5 + 1.1 * progress);
        const a = Math.round(glowAlpha * 255);
        if (a > 0) {
          this.drawSoftGlow(canvas, x, y, glowR, a);
        }
        lastImgAlpha = -1;
      }

      const sprite = this.avatarSprites[i];
      if (sprite !== undefined) {
        if (lastImgAlpha !== alphaByte) {
          this.imageBrush.setAlpha(alphaByte);
          canvas.attachBrush(this.imageBrush);
          lastImgAlpha = alphaByte;
        }
        const drawR = r * this.avatarDrawScale[i];
        dst.left = x - drawR;
        dst.top = y - drawR;
        dst.right = x + drawR;
        dst.bottom = y + drawR;
        canvas.drawImageRect(sprite, dst, LINEAR_SAMPLING);
      }

      // 仅选中态补画加粗外圈；默认 2vp 白圈（实线/虚线）已烘焙进 avatarSprites。
      if (sel === i) {
        canvas.detachBrush();
        lastImgAlpha = -1;
        const pen = this.personHasCode[i] === 1 ? this.solidPen : this.dashedPen;
        pen.setStrokeWidth(3);
        pen.setAlpha(alphaByte);
        canvas.attachPen(pen);
        canvas.drawCircle(x, y, r);
        canvas.detachPen();
      }

      if (progress >= 1 && this.personLabelLevel[i] > 0) {
        const label = this.labelSprites[i];
        if (label !== undefined) {
          if (lastImgAlpha !== alphaByte) {
            this.imageBrush.setAlpha(alphaByte);
            canvas.attachBrush(this.imageBrush);
            lastImgAlpha = alphaByte;
          }
          const halfW = LABEL_WIDTH_UNIT * vu * 0.5;
          const h = (this.personLabelLevel[i] === 2 ? LABEL_HEIGHT_BIG_UNIT : LABEL_HEIGHT_SMALL_UNIT) * vu;
          const top = y + r + 5 * vu;
          dst.left = x - halfW;
          dst.top = top;
          dst.right = x + halfW;
          dst.bottom = top + h;
          canvas.drawImageRect(label, dst, LINEAR_SAMPLING);
        }
      }
    }
    canvas.detachBrush();
  }

  /** 拖起头像或读名字时的名字气泡：拖起时贴在头像上方，读名字时跟着手指。 */
  private drawBubble(canvas: drawing.Canvas, vu: number): void {
    let person = -1;
    let anchorX = 0;
    let top = 0;
    const h = BUBBLE_HEIGHT_UNIT * this.unit;
    if (this.dragPerson >= 0) {
      person = this.dragPerson;
      anchorX = this.avatarX[person];
      top = this.avatarY[person] - this.personSize[person] * vu * AVATAR_DRAG_SCALE * 0.5 - 10 * this.unit - h;
    } else if (this.readPerson >= 0) {
      person = this.readPerson;
      anchorX = clamp(this.readX, 70 * this.unit, this.width - 70 * this.unit);
      top = this.readY - 76 * this.unit;
    }
    if (person < 0) {
      return;
    }
    const sprite = this.ensureBubble(person);
    if (sprite === undefined) {
      return;
    }
    const halfW = BUBBLE_WIDTH_UNIT * this.unit * 0.5;
    const dst = this.tmpDstRect;
    dst.left = anchorX - halfW;
    dst.top = top;
    dst.right = anchorX + halfW;
    dst.bottom = top + h;
    this.imageBrush.setAlpha(255);
    canvas.attachBrush(this.imageBrush);
    canvas.drawImageRect(sprite, dst, LINEAR_SAMPLING);
    canvas.detachBrush();
  }

  /** 名字气泡位图（白底圆角、蓝字：名字 + 贡献总数），第一次用到才画。 */
  private ensureBubble(person: number): image.PixelMap | undefined {
    const scale = this.unit * this.density;
    if (scale <= 0) {
      return undefined;
    }
    if (Math.abs(this.bubbleKey - scale) > scale * 0.005) {
      for (let i = 0; i < this.bubbleSprites.length; i++) {
        releasePixelMap(this.bubbleSprites[i]);
        this.bubbleSprites[i] = undefined;
      }
      this.bubbleKey = scale;
    }
    const cached = this.bubbleSprites[person];
    if (cached !== undefined) {
      return cached;
    }
    const wPx = Math.max(2, Math.ceil(BUBBLE_WIDTH_UNIT * scale));
    const hPx = Math.max(2, Math.ceil(BUBBLE_HEIGHT_UNIT * scale));
    const off = new OffscreenCanvas(wPx, hPx, LengthMetricsUnit.PX);
    const c = off.getContext('2d', this.monogramSettings);
    c.clearRect(0, 0, wPx, hPx);
    const radius = hPx * 0.4;
    const inset = 4 * scale;
    const pillW = wPx - inset * 2;
    const pillH = hPx - inset * 2;
    c.fillStyle = '#FFFFFF';
    c.beginPath();
    c.moveTo(inset + radius, inset);
    c.arcTo(inset + pillW, inset, inset + pillW, inset + pillH, radius);
    c.arcTo(inset + pillW, inset + pillH, inset, inset + pillH, radius);
    c.arcTo(inset, inset + pillH, inset, inset, radius);
    c.arcTo(inset, inset, inset + pillW, inset, radius);
    c.closePath();
    c.fill();
    const family = this.fontFamily !== '' ? this.fontFamily : 'sans-serif';
    const entry = this.model.people[person];
    c.textAlign = 'center';
    c.textBaseline = 'top';
    c.fillStyle = '#0A3FB0';
    c.font = `600 ${13 * scale}px ${family}`;
    c.fillText(entry.person.name, wPx / 2, inset + 3 * scale, pillW - 16 * scale);
    c.fillStyle = '#5B6574';
    c.font = `400 ${11 * scale}px ${family}`;
    c.fillText(`${entry.person.codeCount + entry.person.issueCount}`, wPx / 2, inset + 18 * scale, pillW - 16 * scale);
    const pm = c.getPixelMap(0, 0, wPx, hPx);
    this.bubbleSprites[person] = pm;
    return pm;
  }

  private drawOverlays(canvas: drawing.Canvas, atlas: image.PixelMap, count: number): void {
    const dst = this.tmpDstRect;
    let lastAlpha = -1;
    for (let k = 0; k < count; k++) {
      // 4 级量化透明度，视觉无差且大幅减少 attachBrush 次数。
      const rawA = this.ovAlpha[k];
      const qA = rawA >= 252 ? 255 : (rawA & 0xFC);
      if (qA <= 0) {
        continue;
      }
      if (lastAlpha !== qA) {
        this.imageBrush.setAlpha(qA);
        canvas.attachBrush(this.imageBrush);
        lastAlpha = qA;
      }
      const i = this.ovTile[k];
      const x = this.ovX[k];
      const y = this.ovY[k];
      const r = this.ovR[k];
      dst.left = x - r;
      dst.top = y - r;
      dst.right = x + r;
      dst.bottom = y + r;
      canvas.drawImageRectWithSrc(atlas, this.ovWhite[k] === 1 ? this.tileWhiteSrc[i] : this.tileBaseSrc[i],
        dst, LINEAR_SAMPLING, drawing.SrcRectConstraint.FAST);
    }
  }

  private drawTiles(canvas: drawing.Canvas, cx: number, cy: number, vu: number): void {
    const atlas = this.ensureTileAtlas();
    if (atlas === undefined) {
      return;
    }
    const el = this.elapsed;
    const model = this.model;
    const su = ICON_SCALE * vu;
    const sweep = this.sweepValue();
    const hasSweep = !Number.isNaN(sweep);
    const baseRadius = model.tileSize * 0.5 * vu;
    const ringW = RING_WIDTH * vu;
    const dst = this.tmpDstRect;
    const sel = this.selected >= 0 ? this.selected : this.preview;
    const shimmerOn = !this.reduceMotion;
    const clock11 = this.clock * 1.1;
    const invUnit = 1 / this.unit;
    const sweepOrigin = cx * invUnit * 0.8 + 388 * 0.6;
    const invSweepWidth = 1 / 46;

    // 快速路径 1：全部落位、无位移且未选中，整幅不可变拼图 1 次 blit，两遍批画少数 pop > 0.03 方块。
    if (el >= model.landedAt && !this.hasDisplacement && sel < 0 && this.camera < 0.001) {
      const mosaic = this.ensureMosaicCache(atlas);
      if (mosaic !== undefined) {
        this.imageBrush.setAlpha(255);
        canvas.attachBrush(this.imageBrush);
        dst.left = cx + this.mosaicLeftRel;
        dst.top = cy + this.mosaicTopRel;
        dst.right = dst.left + this.mosaicWidthVp;
        dst.bottom = dst.top + this.mosaicHeightVp;
        canvas.drawImageRect(mosaic, dst, LINEAR_SAMPLING);

        let ovCount = 0;
        for (let i = 0; i < this.tileCount; i++) {
          let pop = this.glow[i];
          if (hasSweep) {
            const diff = sweepOrigin + this.tileSweepBase[i] - sweep;
            if (diff > -115 && diff < 115) {
              const s = diff * invSweepWidth;
              const v = Math.exp(-s * s);
              if (v > pop) { pop = v; }
            }
          }
          if (shimmerOn) {
            const s = Math.sin(clock11 + this.tilePhase3[i]);
            if (s > 0.93) {
              const v = (s - 0.93) * 12;
              const cv = v > 1 ? 1 : v;
              if (cv > pop) { pop = cv; }
            }
          }
          if (pop <= 0.03) {
            continue;
          }
          const x = cx + this.tileIx[i] * su;
          const y = cy + this.tileIy[i] * su;
          const radius = baseRadius * (1 + 0.38 * pop) + ringW;
          dst.left = x - radius;
          dst.top = y - radius;
          dst.right = x + radius;
          dst.bottom = y + radius;
          canvas.drawImageRectWithSrc(atlas, this.tileBaseSrc[i], dst, LINEAR_SAMPLING, drawing.SrcRectConstraint.FAST);
          const popAlpha = Math.round(pop * 255);
          if (popAlpha > 0) {
            this.ovTile[ovCount] = i;
            this.ovX[ovCount] = x;
            this.ovY[ovCount] = y;
            this.ovR[ovCount] = radius;
            this.ovAlpha[ovCount] = popAlpha;
            this.ovWhite[ovCount] = 1;
            ovCount++;
          }
        }
        if (ovCount > 0) {
          this.drawOverlays(canvas, atlas, ovCount);
        }
        canvas.detachBrush();
        return;
      }
    }

    // 快速路径 2：选中某人且全部落位，单纹理两遍绘制（整帧仅 2 次 attachBrush）。
    if (sel >= 0 && el >= model.landedAt) {
      const dimRadius = baseRadius + ringW;
      this.imageBrush.setAlpha(71);
      canvas.attachBrush(this.imageBrush);
      for (let i = 0; i < this.tileCount; i++) {
        if (this.tilePerson[i] === sel) {
          continue;
        }
        const x = cx + this.tileIx[i] * su + this.offsetX[i];
        const y = cy + this.tileIy[i] * su + this.offsetY[i];
        dst.left = x - dimRadius;
        dst.top = y - dimRadius;
        dst.right = x + dimRadius;
        dst.bottom = y + dimRadius;
        canvas.drawImageRectWithSrc(atlas, this.tileBaseSrc[i], dst, LINEAR_SAMPLING, drawing.SrcRectConstraint.FAST);
      }
      const selRadius = baseRadius * 1.58 + ringW;
      this.imageBrush.setAlpha(255);
      canvas.attachBrush(this.imageBrush);
      for (let i = 0; i < this.tileCount; i++) {
        if (this.tilePerson[i] !== sel) {
          continue;
        }
        const x = cx + this.tileIx[i] * su + this.offsetX[i];
        const y = cy + this.tileIy[i] * su + this.offsetY[i];
        dst.left = x - selRadius;
        dst.top = y - selRadius;
        dst.right = x + selRadius;
        dst.bottom = y + selRadius;
        canvas.drawImageRectWithSrc(atlas, this.tileWhiteSrc[i], dst, LINEAR_SAMPLING, drawing.SrcRectConstraint.FAST);
      }
      canvas.detachBrush();
      return;
    }

    // 通用动态路径（飞行拼合 / 手指推开弹簧运动）：单纹理两遍批处理，先全量不透明底块，再补半透明叠层。
    const invFlight = 1 / TILE_FLIGHT_MS;
    const allLanded = el >= model.landedAt;
    this.imageBrush.setAlpha(255);
    canvas.attachBrush(this.imageBrush);
    let ovCount = 0;

    for (let i = 0; i < this.tileCount; i++) {
      let progress = 1;
      if (!allLanded) {
        const raw = (el - this.tileLaunchAt[i]) * invFlight;
        if (raw <= 0) {
          continue;
        }
        progress = raw >= 1 ? 1 : raw;
      }
      const owner = this.tilePerson[i];
      const tx = cx + this.tileIx[i] * su;
      const ty = cy + this.tileIy[i] * su;
      let x = tx;
      let y = ty;
      let scale = 1;
      let alpha = 1;
      const flying = progress < 1;
      if (flying) {
        // 三次贝塞尔：控制点沿飞行方向前 1/3、2/3 处各向同一侧偏一点，所有方块弧线同向，整体是一道整齐的幕。
        const e = (1 - Math.cos(Math.PI * progress)) * 0.5;
        const ox = this.avatarSlotX[owner];
        const oy = this.avatarSlotY[owner];
        const dx = tx - ox;
        const dy = ty - oy;
        const k = this.tileArc[i];
        const c1x = ox + dx * 0.33 - dy * k;
        const c1y = oy + dy * 0.33 + dx * k;
        const c2x = ox + dx * 0.68 - dy * k * 0.45;
        const c2y = oy + dy * 0.68 + dx * k * 0.45;
        const v = 1 - e;
        const b0 = v * v * v;
        const b1 = 3 * v * v * e;
        const b2 = 3 * v * e * e;
        const b3 = e * e * e;
        x = b0 * ox + b1 * c1x + b2 * c2x + b3 * tx;
        y = b0 * oy + b1 * c1y + b2 * c2y + b3 * ty;
        scale = 0.85 + 0.15 * e;
        alpha = progress < 0.11 ? progress * 9 : 1;
      } else {
        x += this.offsetX[i];
        y += this.offsetY[i];
      }
      const mine = sel === owner;
      let pop = 0;
      if (sel >= 0) {
        pop = mine ? 1 : 0;
      } else if (!flying) {
        pop = this.glow[i];
        if (hasSweep) {
          const px = x * invUnit;
          const py = (y - cy) * invUnit + 388;
          const diff = px * 0.8 + py * 0.6 - sweep;
          if (diff > -115 && diff < 115) {
            const s = diff * invSweepWidth;
            const v = Math.exp(-s * s);
            if (v > pop) { pop = v; }
          }
        }
        if (shimmerOn) {
          const s = Math.sin(clock11 + this.tilePhase3[i]);
          if (s > 0.93) {
            const v = (s - 0.93) * 12;
            const cv = v > 1 ? 1 : v;
            if (cv > pop) { pop = cv; }
          }
        }
      }
      if (!flying) {
        scale *= 1 + 0.38 * pop + (mine ? 0.2 : 0);
      }
      if (sel >= 0 && !mine) {
        alpha *= 0.28;
      }
      const radius = baseRadius * scale + ringW;
      const useWhite = mine;
      const alphaByte = Math.round(alpha * 255);
      if (alphaByte >= 255) {
        dst.left = x - radius;
        dst.top = y - radius;
        dst.right = x + radius;
        dst.bottom = y + radius;
        canvas.drawImageRectWithSrc(atlas, useWhite ? this.tileWhiteSrc[i] : this.tileBaseSrc[i],
          dst, LINEAR_SAMPLING, drawing.SrcRectConstraint.FAST);
      } else if (alphaByte > 0) {
        this.ovTile[ovCount] = i;
        this.ovX[ovCount] = x;
        this.ovY[ovCount] = y;
        this.ovR[ovCount] = radius;
        this.ovAlpha[ovCount] = alphaByte;
        this.ovWhite[ovCount] = useWhite ? 1 : 0;
        ovCount++;
      }
      if (!flying && !mine && pop > 0.03) {
        const popAlpha = Math.round(alpha * pop * 255);
        if (popAlpha > 0) {
          this.ovTile[ovCount] = i;
          this.ovX[ovCount] = x;
          this.ovY[ovCount] = y;
          this.ovR[ovCount] = radius;
          this.ovAlpha[ovCount] = popAlpha;
          this.ovWhite[ovCount] = 1;
          ovCount++;
        }
      }
    }
    if (ovCount > 0) {
      this.drawOverlays(canvas, atlas, ovCount);
    }
    canvas.detachBrush();
  }
}
