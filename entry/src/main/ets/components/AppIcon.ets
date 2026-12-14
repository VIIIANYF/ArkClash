import { common } from '@kit.AbilityKit';
import { LengthMetricsUnit, UIContext } from '@kit.ArkUI';
import { AppearanceState, appAppearance } from './AppearanceState';
import { BOLD_ICONS, BoldIconDef } from './BoldIconData';

export interface IconStyle {
  base: number;   // 线性描边与实心里普通描边的粗细
  fillStroke: number; // 实心填充图层额外的描边
  ring: number;   // 实心里 ring / thick 图层的描边
  cut: number;    // 挖空线条的粗细
  gradient: string[] | undefined; // 渐变色（从左上到右下），没有则用传入的颜色
  filled: boolean; // 平时就用实心形态（圆润实心 / 通透玻璃 / 手绘贴纸）
}

// 各图标集的参数，数值来自设计稿「全套」各页的样式表。
const STYLES: Record<string, IconStyle> = {
  'line': { base: 1.5, fillStroke: 1.5, ring: 2.1, cut: 1.5, gradient: undefined, filled: false },
  'solid': { base: 2, fillStroke: 1.6, ring: 2.3, cut: 1.8, gradient: undefined, filled: true },
  'bold': { base: 2.2, fillStroke: 2.2, ring: 2.7, cut: 2, gradient: undefined, filled: false },
  'flow': { base: 1.6, fillStroke: 1.6, ring: 2.1, cut: 1.6, gradient: ['#18C8F0', '#0A4FE6'], filled: false },
  'glass': { base: 1.7, fillStroke: 1.7, ring: 2.3, cut: 1.6, gradient: ['#7CC8FF', '#3784FF', '#0A52E8'], filled: true },
  'sticker': { base: 2, fillStroke: 1.9, ring: 2.2, cut: 1.9, gradient: undefined, filled: true }
};
export const STICKER_INK: string = '#1F2633';
export const STICKER_EDGE: string = '#DCE1E8';
const CUT_WIDE: number = 4.6;
// 离屏光栅化留白（24×24 设计坐标）：普通图标避免圆头描边压边，贴纸留出外圈灰白边、旋转与投影空间。
const GLYPH_PAD: number = 2;
const STICKER_PAD: number = 5;
const BITMAP_CACHE_LIMIT: number = 256;
const COLOR_CACHE_LIMIT: number = 128;

const TOKEN = new RegExp('([MmLlHhVvCcSsQqTtAaZz])|(-?\\d*\\.?\\d+)', 'g');
const PATH2D_CACHE: Map<string, Path2D> = new Map<string, Path2D>();
const BITMAP_CACHE: Map<string, PixelMap> = new Map<string, PixelMap>();
const RESOURCE_COLOR_CACHE: Map<string, string> = new Map<string, string>();
let resourceColorGeneration: string = '';

interface RenderedIcon {
  pixelMap: PixelMap;
  pad: number;
}

// 路径指令按像素绘制（仅作回退路径）：把 24×24 坐标里的长度整体乘 scale。圆弧的旋转角和两个标志位保持原值。
function scalePath(d: string, scale: number): string {
  let out = '';
  let command = '';
  let index = 0;
  TOKEN.lastIndex = 0;
  let match: RegExpExecArray | null = TOKEN.exec(d);
  while (match !== null) {
    if (match[1] !== undefined) {
      command = match[1];
      index = 0;
      out += command;
    } else {
      const value = parseFloat(match[2]);
      const arcFlag = command.toLowerCase() === 'a' && (index % 7 === 2 || index % 7 === 3 || index % 7 === 4);
      out += (arcFlag ? `${value}` : `${Math.round(value * scale * 100) / 100}`) + ' ';
      index++;
    }
    match = TOKEN.exec(d);
  }
  return out;
}

function getCachedPath2D(d: string): Path2D {
  let path = PATH2D_CACHE.get(d);
  if (path === undefined) {
    path = new Path2D(d, LengthMetricsUnit.PX);
    PATH2D_CACHE.set(d, path);
  }
  return path;
}

function argbToCss(value: number): string {
  const a = (value >>> 24) & 0xFF;
  const r = (value >>> 16) & 0xFF;
  const g = (value >>> 8) & 0xFF;
  const b = value & 0xFF;
  if (a === 255) {
    return `rgb(${r},${g},${b})`;
  }
  return `rgba(${r},${g},${b},${Math.round(a * 1000 / 255) / 1000})`;
}

function hexStringToCss(raw: string): string {
  const s = raw.trim();
  if (!s.startsWith('#')) {
    return s;
  }
  // ArkUI 8 位和 4 位十六进制按 #AARRGGBB / #ARGB 解释，Canvas 2D 则按 #RRGGBBAA，需转换。
  if (s.length === 9) {
    const num = parseInt(s.slice(1), 16);
    if (Number.isFinite(num)) {
      return argbToCss(num >>> 0);
    }
  } else if (s.length === 5) {
    const a = parseInt(s[1] + s[1], 16);
    const r = parseInt(s[2] + s[2], 16);
    const g = parseInt(s[3] + s[3], 16);
    const b = parseInt(s[4] + s[4], 16);
    if (Number.isFinite(a) && Number.isFinite(r) && Number.isFinite(g) && Number.isFinite(b)) {
      return `rgba(${r},${g},${b},${Math.round(a * 1000 / 255) / 1000})`;
    }
  }
  return s;
}

function resolveColorEnum(color: ResourceColor): string | undefined {
  if (color === Color.Transparent) { return 'rgba(0,0,0,0)'; }
  if (color === Color.White) { return 'rgb(255,255,255)'; }
  if (color === Color.Black) { return 'rgb(0,0,0)'; }
  if (color === Color.Red) { return 'rgb(255,0,0)'; }
  if (color === Color.Green) { return 'rgb(0,128,0)'; }
  if (color === Color.Blue) { return 'rgb(0,0,255)'; }
  if (color === Color.Gray) { return 'rgb(128,128,128)'; }
  if (color === Color.Orange) { return 'rgb(255,165,0)'; }
  if (color === Color.Yellow) { return 'rgb(255,255,0)'; }
  if (color === Color.Brown) { return 'rgb(165,42,42)'; }
  if (color === Color.Pink) { return 'rgb(255,192,203)'; }
  return undefined;
}

function resolveCssColor(context: UIContext, color: ResourceColor, themeKey: string): string | undefined {
  const enumColor = resolveColorEnum(color);
  if (enumColor !== undefined) {
    return enumColor;
  }
  if (typeof color === 'number') {
    return argbToCss(color >>> 0);
  }
  if (typeof color === 'string') {
    return hexStringToCss(color);
  }
  if (resourceColorGeneration !== themeKey) {
    resourceColorGeneration = themeKey;
    RESOURCE_COLOR_CACHE.clear();
  }
  const res = color as Resource;
  const rawName = res.id === -1 && res.params !== undefined && res.params.length > 0 &&
    typeof res.params[0] === 'string' ? res.params[0] : '';
  const cacheKey = res.id === -1 ? `n:${rawName}` : `i:${res.id}`;
  const cached = RESOURCE_COLOR_CACHE.get(cacheKey);
  if (cached !== undefined) {
    return cached;
  }
  try {
    const manager = (context.getHostContext() as common.Context).resourceManager;
    let value: number;
    if (res.id === -1) {
      const dot = rawName.lastIndexOf('.');
      const name = dot >= 0 ? rawName.slice(dot + 1) : rawName;
      if (name === '') { return undefined; }
      value = manager.getColorByNameSync(name);
    } else {
      value = manager.getColorSync(res.id);
    }
    const css = argbToCss(value >>> 0);
    if (RESOURCE_COLOR_CACHE.size >= COLOR_CACHE_LIMIT) {
      RESOURCE_COLOR_CACHE.clear();
    }
    RESOURCE_COLOR_CACHE.set(cacheKey, css);
    return css;
  } catch (_error) {
    return undefined;
  }
}

function strokeWidthOf(kind: string, style: IconStyle, solid: boolean): number {
  if (kind === 'dot' || kind === 'cutdot') { return 0; }
  if (kind === 'cut') { return style.cut; }
  if (kind === 'cutw') { return CUT_WIDE; }
  if (kind === 'fill' || kind === 'cutfill') { return style.fillStroke; }
  return solid && (kind === 'ring' || kind === 'thick') ? style.ring : style.base;
}

function isFilledKind(kind: string): boolean {
  return kind === 'fill' || kind === 'dot' || kind === 'cutdot' || kind === 'cutfill';
}

function isCutKind(kind: string): boolean {
  return kind.startsWith('cut');
}

function isStickerShapeKind(kind: string): boolean {
  return kind === 'fill' || kind === 'ring' || kind === 'thick' || kind === 'stroke' ||
    kind === 'cutfill' || kind === 'dot';
}

function putBitmapCache(key: string, bitmap: PixelMap): void {
  if (BITMAP_CACHE.size >= BITMAP_CACHE_LIMIT) {
    const oldest = BITMAP_CACHE.keys().next();
    if (!oldest.done) {
      BITMAP_CACHE.delete(oldest.value);
    }
  }
  BITMAP_CACHE.set(key, bitmap);
}

function drawStickerPath(ctx: OffscreenCanvasRenderingContext2D, d: string, fillColor: string,
  strokeColor: string, strokeWidth: number): void {
  const path = getCachedPath2D(d);
  if (fillColor !== '') {
    ctx.fillStyle = fillColor;
    ctx.fill(path);
  }
  if (strokeColor !== '' && strokeWidth > 0) {
    ctx.strokeStyle = strokeColor;
    ctx.lineWidth = strokeWidth;
    ctx.stroke(path);
  }
}

function rasterizeSticker(def: BoldIconDef, iconPx: number, density: number): PixelMap {
  const scale = iconPx / 24;
  const padPx = STICKER_PAD * scale;
  const canvasPx = Math.max(4, Math.ceil(iconPx + padPx * 2));
  const settings = new RenderingContextSettings(true);
  const baseCtx = new OffscreenCanvasRenderingContext2D(canvasPx, canvasPx, settings, LengthMetricsUnit.PX);
  baseCtx.save();
  baseCtx.translate(padPx, padPx);
  baseCtx.scale(scale, scale);
  baseCtx.lineCap = 'round';
  baseCtx.lineJoin = 'round';
  for (const layer of def.f) {
    if (isStickerShapeKind(layer[0])) {
      drawStickerPath(baseCtx, layer[1], STICKER_EDGE, STICKER_EDGE, 6.6);
    }
  }
  for (const layer of def.f) {
    if (isStickerShapeKind(layer[0])) {
      drawStickerPath(baseCtx, layer[1], '#FFFFFF', '#FFFFFF', 5.2);
    }
  }
  baseCtx.restore();

  // 内层单独合成主色偏移高光，与旧 Stack(OFFSCREEN)+SRC_ATOP 一致，不污染外圈白边。
  const innerCtx = new OffscreenCanvasRenderingContext2D(canvasPx, canvasPx, settings, LengthMetricsUnit.PX);
  innerCtx.save();
  innerCtx.translate(padPx, padPx);
  innerCtx.scale(scale, scale);
  innerCtx.lineCap = 'round';
  innerCtx.lineJoin = 'round';
  for (const layer of def.f) {
    const kind = layer[0];
    if (kind === 'cut' || kind === 'cutdot' || kind === 'cutw') { continue; }
    const fill = kind === 'cutfill' ? '#FFFFFF' : ((kind === 'fill' || kind === 'ring') ? def.sh : '');
    drawStickerPath(innerCtx, layer[1], fill, STICKER_INK, kind === 'thick' ? 2.2 : 1.9);
  }
  innerCtx.globalCompositeOperation = 'source-atop';
  innerCtx.translate(-1.3, -1.3);
  for (const layer of def.f) {
    if (layer[0] === 'fill' || layer[0] === 'ring') {
      drawStickerPath(innerCtx, layer[1], def.c, '', 0);
    }
  }
  innerCtx.restore();
  const innerBmp = innerCtx.transferToImageBitmap();
  baseCtx.drawImage(innerBmp, 0, 0, canvasPx, canvasPx);
  innerBmp.close();

  baseCtx.save();
  baseCtx.translate(padPx, padPx);
  baseCtx.scale(scale, scale);
  baseCtx.lineCap = 'round';
  baseCtx.lineJoin = 'round';
  for (const layer of def.f) {
    const kind = layer[0];
    const fill = kind === 'cutdot' ? STICKER_INK : (kind === 'cutfill' ? '#FFFFFF' : '');
    const stroke = kind === 'dot' || kind === 'cutdot' ? '' : STICKER_INK;
    drawStickerPath(baseCtx, layer[1], fill, stroke, kind === 'thick' ? 2.2 : 1.9);
  }
  baseCtx.restore();

  const stickerBmp = baseCtx.transferToImageBitmap();
  const outCtx = new OffscreenCanvasRenderingContext2D(canvasPx, canvasPx, settings, LengthMetricsUnit.PX);
  outCtx.save();
  outCtx.shadowColor = 'rgba(20,30,60,0.259)';
  outCtx.shadowBlur = Math.max(1, 1.6 * density * 1.5);
  outCtx.shadowOffsetY = 1.5 * density;
  outCtx.translate(canvasPx / 2, canvasPx / 2);
  outCtx.rotate(def.rot * Math.PI / 180);
  outCtx.drawImage(stickerBmp, -canvasPx / 2, -canvasPx / 2, canvasPx, canvasPx);
  outCtx.restore();
  stickerBmp.close();
  return outCtx.getPixelMap(0, 0, canvasPx, canvasPx);
}

function rasterizeGlyph(layers: string[][], style: IconStyle, solid: boolean, iconPx: number,
  cssColor: string): PixelMap {
  const scale = iconPx / 24;
  const padPx = GLYPH_PAD * scale;
  const canvasPx = Math.max(4, Math.ceil(iconPx + padPx * 2));
  const ctx = new OffscreenCanvasRenderingContext2D(canvasPx, canvasPx,
    new RenderingContextSettings(true), LengthMetricsUnit.PX);
  ctx.save();
  ctx.translate(padPx, padPx);
  ctx.scale(scale, scale);
  ctx.lineCap = 'round';
  ctx.lineJoin = 'round';
  const ink = style.gradient === undefined ? cssColor : '#000000';
  for (const layer of layers) {
    const kind = layer[0];
    const cut = isCutKind(kind);
    const path = getCachedPath2D(layer[1]);
    ctx.globalCompositeOperation = cut ? 'destination-out' : 'source-over';
    const color = cut ? '#000000' : ink;
    if (isFilledKind(kind)) {
      ctx.fillStyle = color;
      ctx.fill(path);
    }
    const sw = strokeWidthOf(kind, style, solid);
    if (sw > 0) {
      ctx.strokeStyle = color;
      ctx.lineWidth = sw;
      ctx.stroke(path);
    }
  }
  if (style.gradient !== undefined && style.gradient.length > 0) {
    ctx.globalCompositeOperation = 'source-in';
    const grad = ctx.createLinearGradient(0, 0, 24, 24);
    const colors = style.gradient;
    for (let i = 0; i < colors.length; i++) {
      grad.addColorStop(colors.length === 1 ? 0 : i / (colors.length - 1), colors[i]);
    }
    ctx.fillStyle = grad;
    ctx.fillRect(-GLYPH_PAD, -GLYPH_PAD, 24 + GLYPH_PAD * 2, 24 + GLYPH_PAD * 2);
  }
  ctx.restore();
  return ctx.getPixelMap(0, 0, canvasPx, canvasPx);
}

// 设计稿图标集：24×24 坐标系，圆头圆角；实心态用挖空图层做出内部细节，流光/玻璃带渐变，贴纸带外边与投影。
// 静态图标通过 OffscreenCanvas 离屏光栅化为全局缓存的 PixelMap，以单张 Image 绘制：
// 避免每帧几十个 Path 节点、BlendApplyType.OFFSCREEN 离屏通道和未设 strokeMiterLimit 导致的超大绘制边界。
@ComponentV2
export struct AppIcon {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param name: string = 'search';
  @Param iconSize: number = 24;
  @Param iconColor: ResourceColor = $r('sys.color.icon_primary');
  @Param solid: boolean = false;
  // 空表示用设置里选的图标集。
  @Param iconSet: string = '';

  @Computed
  get setKey(): string {
    return this.iconSet !== '' ? this.iconSet : this.appStyle.config.iconSet;
  }

  @Computed
  get style(): IconStyle {
    return STYLES[this.setKey] ?? STYLES['bold'];
  }

  @Computed
  get layers(): string[][] {
    const def: BoldIconDef | undefined = BOLD_ICONS[this.name];
    if (def === undefined) { return []; }
    // 线性态没有挖空，cutw 本来就隐藏。
    return this.isSolid() ? def.f : def.l.filter((layer: string[]): boolean => layer[0] !== 'cutw');
  }

  // 圆润实心 / 通透玻璃 / 手绘贴纸平时就是实心；其余套只在选中时换实心。
  private isSolid(): boolean {
    return this.solid || this.style.filled;
  }

  @Computed
  get def(): BoldIconDef | undefined {
    return BOLD_ICONS[this.name];
  }

  private sticker(): boolean {
    return this.setKey === 'sticker';
  }

  @Computed
  get renderedIcon(): RenderedIcon | undefined {
    const def = this.def;
    if (def === undefined || this.iconSize <= 0) {
      return undefined;
    }
    const ui = this.getUIContext();
    const iconPx = Math.round(ui.vp2px(this.iconSize));
    if (iconPx <= 0) {
      return undefined;
    }
    if (this.sticker()) {
      const density = ui.vp2px(1);
      const key = `s:${this.name}:${iconPx}:${Math.round(density * 100)}`;
      let pm = BITMAP_CACHE.get(key);
      if (pm === undefined) {
        pm = rasterizeSticker(def, iconPx, density);
        putBitmapCache(key, pm);
      }
      return { pixelMap: pm, pad: STICKER_PAD };
    }
    const style = this.style;
    const solid = this.isSolid();
    let key: string;
    let cssColor = '#000000';
    if (style.gradient !== undefined) {
      key = `g:${this.setKey}:${this.name}:${solid ? 1 : 0}:${iconPx}`;
    } else {
      // 订阅深浅色与系统配置代次，系统颜色资源切换时重新解析颜色并命中对应缓存。
      const themeKey = `${this.appStyle.configEpoch}:${this.appStyle.isDark ? 1 : 0}`;
      const resolved = resolveCssColor(ui, this.iconColor, themeKey);
      if (resolved === undefined) {
        return undefined;
      }
      cssColor = resolved;
      key = `m:${this.setKey}:${this.name}:${solid ? 1 : 0}:${iconPx}:${cssColor}`;
    }
    let pm = BITMAP_CACHE.get(key);
    if (pm === undefined) {
      pm = rasterizeGlyph(this.layers, style, solid, iconPx, cssColor);
      putBitmapCache(key, pm);
    }
    return { pixelMap: pm, pad: GLYPH_PAD };
  }

  private strokeOf(kind: string): number {
    return strokeWidthOf(kind, this.style, this.isSolid());
  }

  private filled(kind: string): boolean {
    return isFilledKind(kind);
  }

  private isCut(kind: string): boolean {
    return isCutKind(kind);
  }

  // 渐变图标先用不透明黑色画形状，最后由渐变层覆盖。
  private ink(): ResourceColor {
    return this.style.gradient === undefined ? this.iconColor : Color.Black;
  }

  private gradientStops(): Array<[ResourceColor, number]> {
    const colors = this.style.gradient ?? [];
    return colors.map((color: string, index: number): [ResourceColor, number] =>
      [color, colors.length === 1 ? 0 : index / (colors.length - 1)]);
  }

  private needsOffscreen(): boolean {
    if (this.style.gradient !== undefined) {
      return true;
    }
    for (const layer of this.layers) {
      if (this.isCut(layer[0])) {
        return true;
      }
    }
    return false;
  }

  @Builder
  Layer(layer: string[]) {
    Path()
      .width(this.iconSize)
      .height(this.iconSize)
      .commands(scalePath(layer[1], this.px() / 24))
      .fill(this.filled(layer[0]) ? this.ink() : Color.Transparent)
      .stroke(this.strokeOf(layer[0]) > 0 ? this.ink() : Color.Transparent)
      .strokeWidth(this.strokeOf(layer[0]) * this.iconSize / 24)
      .strokeLineCap(LineCapStyle.Round)
      .strokeLineJoin(LineJoinStyle.Round)
      .strokeMiterLimit(4)
      .blendMode(this.isCut(layer[0]) ? BlendMode.DST_OUT : BlendMode.NONE)
  }

  // 图标边长对应的像素数。
  private px(): number {
    return this.getUIContext().vp2px(this.iconSize);
  }

  @Builder
  BitmapBody(icon: RenderedIcon) {
    Stack({ alignContent: Alignment.Center }) {
      Image(icon.pixelMap)
        .width(this.iconSize * (24 + icon.pad * 2) / 24)
        .height(this.iconSize * (24 + icon.pad * 2) / 24)
        .objectFit(ImageFit.Contain)
        .draggable(false)
        .syncLoad(true)
        .interpolation(ImageInterpolation.Medium)
    }
    .width(this.iconSize)
    .height(this.iconSize)
  }

  build() {
    if (this.renderedIcon !== undefined) {
      this.BitmapBody(this.renderedIcon)
    } else {
      this.GlyphBody()
    }
  }

  @Builder
  GlyphBody() {
    Stack() {
      ForEach(this.layers, (layer: string[], index: number) => {
        this.Layer(layer)
      }, (layer: string[], index: number): string => `${index}:${layer[0]}`)
      if (this.style.gradient !== undefined) {
        Column()
          .width(this.iconSize)
          .height(this.iconSize)
          .linearGradient({ angle: 135, colors: this.gradientStops() })
          .blendMode(BlendMode.SRC_IN)
      }
    }
    .width(this.iconSize)
    .height(this.iconSize)
    .blendMode(this.needsOffscreen() ? BlendMode.SRC_OVER : BlendMode.NONE,
      this.needsOffscreen() ? BlendApplyType.OFFSCREEN : BlendApplyType.FAST)
  }
}

export function iconStyleOf(set: string): IconStyle {
  return STYLES[set] ?? STYLES['bold'];
}
