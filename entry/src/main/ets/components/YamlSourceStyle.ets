import { LengthMetrics } from '@kit.ArkUI';
import { tokenizeYamlLine, YamlSourceLine, YamlTokenKind } from './YamlSourceModel';

// 所有只读源码查看器与可编辑源码编辑器共用同一套字号档位和偏好存储。
export const SOURCE_PREFS_NAME = 'script-editor';
export const SOURCE_FONT_SIZES: number[] = [13.5, 15.5, 18];
export const SOURCE_LINE_HEIGHTS: number[] = [21, 24, 28];
export const SOURCE_DEFAULT_FONT_INDEX = 0;

export interface YamlSyntaxPalette {
  readonly plain: string;
  readonly sectionKey: string;
  readonly key: string;
  readonly string: string;
  readonly number: string;
  readonly bool: string;
  readonly meta: string;
  readonly punct: string;
  readonly ruleType: string;
  readonly ruleDirect: string;
  readonly ruleReject: string;
  readonly comment: string;
  readonly matchFill: string;
  readonly activeMatchFill: string;
  readonly activeMatchInk: string;
}

export const SOURCE_LIGHT_PALETTE: YamlSyntaxPalette = {
  plain: '#1F2328',
  sectionKey: '#0550AE',
  key: '#A3371B',
  string: '#1B6B3A',
  number: '#B35300',
  bool: '#8250DF',
  meta: '#8250DF',
  punct: '#6E7781',
  ruleType: '#0969DA',
  ruleDirect: '#1A7F37',
  ruleReject: '#CF222E',
  comment: '#5C7267',
  matchFill: '#66FFD43B',
  activeMatchFill: '#FFF59E0B',
  activeMatchInk: '#111111'
};

export const SOURCE_DARK_PALETTE: YamlSyntaxPalette = {
  plain: '#E6EDF3',
  sectionKey: '#79C0FF',
  key: '#FFA198',
  string: '#98D98E',
  number: '#FFCA80',
  bool: '#D8A6FF',
  meta: '#D8A6FF',
  punct: '#8B949E',
  ruleType: '#79C0FF',
  ruleDirect: '#56D364',
  ruleReject: '#FF7B72',
  comment: '#8B9E93',
  matchFill: '#55FFB800',
  activeMatchFill: '#E6F59E0B',
  activeMatchInk: '#111111'
};

const LRU_CAPACITY = 256;
const LINE_HIGHLIGHT_CAP = 64;

/** 维护共享 TextStyle 与单行 LRU 缓存，确保每行仅渲染一个 Text 节点。 */
export class YamlStyledRenderer {
  private dark: boolean = false;
  private fontSize: number = SOURCE_FONT_SIZES[SOURCE_DEFAULT_FONT_INDEX];
  private lineHeight: number = SOURCE_LINE_HEIGHTS[SOURCE_DEFAULT_FONT_INDEX];
  private styles: Map<YamlTokenKind, TextStyle> = new Map<YamlTokenKind, TextStyle>();
  private baseStyle: TextStyle = new TextStyle({
    fontColor: SOURCE_LIGHT_PALETTE.plain,
    fontFamily: 'monospace',
    fontSize: LengthMetrics.fp(SOURCE_FONT_SIZES[SOURCE_DEFAULT_FONT_INDEX])
  });
  private activeMatchTextStyle: TextStyle = new TextStyle({
    fontColor: SOURCE_LIGHT_PALETTE.activeMatchInk,
    fontFamily: 'monospace',
    fontSize: LengthMetrics.fp(SOURCE_FONT_SIZES[SOURCE_DEFAULT_FONT_INDEX]),
    fontWeight: 600
  });
  private lineHeightStyle: LineHeightStyle = new LineHeightStyle(LengthMetrics.vp(SOURCE_LINE_HEIGHTS[SOURCE_DEFAULT_FONT_INDEX]));
  private matchBgStyle: BackgroundColorStyle = new BackgroundColorStyle({
    color: SOURCE_LIGHT_PALETTE.matchFill,
    radius: 3
  });
  private activeMatchBgStyle: BackgroundColorStyle = new BackgroundColorStyle({
    color: SOURCE_LIGHT_PALETTE.activeMatchFill,
    radius: 3
  });
  private readonly cache: Map<string, StyledString> = new Map<string, StyledString>();

  constructor() {
    this.rebuildStyles();
  }

  configure(dark: boolean, fontSize: number, lineHeight: number): boolean {
    if (this.dark === dark && this.fontSize === fontSize && this.lineHeight === lineHeight) {
      return false;
    }
    this.dark = dark;
    this.fontSize = fontSize;
    this.lineHeight = lineHeight;
    this.rebuildStyles();
    this.cache.clear();
    return true;
  }

  clearCache(): void {
    this.cache.clear();
  }

  private rebuildStyles(): void {
    const palette = this.dark ? SOURCE_DARK_PALETTE : SOURCE_LIGHT_PALETTE;
    const size = LengthMetrics.fp(this.fontSize);
    // StyledString 省略 fontSize/fontFamily 时会回退到系统默认值，因此每个 TextStyle 都显式携带字体参数。
    const makeStyle = (color: string, weight: number = 400, italic: boolean = false): TextStyle => {
      return new TextStyle({
        fontColor: color,
        fontFamily: 'monospace',
        fontSize: size,
        fontWeight: weight,
        fontStyle: italic ? FontStyle.Italic : FontStyle.Normal
      });
    };

    this.baseStyle = makeStyle(palette.plain);
    this.activeMatchTextStyle = makeStyle(palette.activeMatchInk, 600);
    this.lineHeightStyle = new LineHeightStyle(LengthMetrics.vp(this.lineHeight));
    this.matchBgStyle = new BackgroundColorStyle({ color: palette.matchFill, radius: 3 });
    this.activeMatchBgStyle = new BackgroundColorStyle({ color: palette.activeMatchFill, radius: 3 });

    this.styles = new Map<YamlTokenKind, TextStyle>();
    this.styles.set('sectionKey', makeStyle(palette.sectionKey, 600));
    this.styles.set('key', makeStyle(palette.key));
    this.styles.set('string', makeStyle(palette.string));
    this.styles.set('number', makeStyle(palette.number));
    this.styles.set('bool', makeStyle(palette.bool, 600));
    this.styles.set('meta', makeStyle(palette.meta));
    this.styles.set('punct', makeStyle(palette.punct));
    this.styles.set('ruleType', makeStyle(palette.ruleType, 600));
    this.styles.set('ruleDirect', makeStyle(palette.ruleDirect, 600));
    this.styles.set('ruleReject', makeStyle(palette.ruleReject, 600));
    this.styles.set('comment', makeStyle(palette.comment, 400, true));
  }

  styledLine(line: YamlSourceLine, lowerQuery: string, activeMatchOffset: number, deferSyntax: boolean = false): StyledString {
    const cacheKey = `${line.index}:${activeMatchOffset}:${lowerQuery}`;
    const hit = this.cache.get(cacheKey);
    if (hit !== undefined) {
      this.cache.delete(cacheKey);
      this.cache.set(cacheKey, hit);
      return hit;
    }

    // 空行放入单个空格占位，防止行容器高度塌陷导致行号对齐错位。
    const displayText = line.text.length > 0 ? line.text : ' ';
    const styleOptions: StyleOptions[] = [
      { start: 0, length: displayText.length, styledKey: StyledStringKey.FONT, styledValue: this.baseStyle },
      { start: 0, length: displayText.length, styledKey: StyledStringKey.LINE_HEIGHT, styledValue: this.lineHeightStyle }
    ];

    // 快滑只为缓存未命中的行保留原字形和行高，停稳后再着色。简化结果不能进高亮缓存。
    if (deferSyntax) { return new StyledString(displayText, styleOptions); }

    if (line.text.length > 0) {
      const tokens = tokenizeYamlLine(line.text, line.inBlockScalar, line.inRulesSection, line.plainRule);
      for (let i = 0; i < tokens.length; i++) {
        const token = tokens[i];
        const textStyle = this.styles.get(token.kind);
        if (textStyle !== undefined) {
          styleOptions.push({
            start: token.start,
            length: token.length,
            styledKey: StyledStringKey.FONT,
            styledValue: textStyle
          });
        }
      }

      if (lowerQuery !== '' && line.text.length >= lowerQuery.length) {
        const lowerLine = line.text.toLowerCase();
        const needleLen = lowerQuery.length;
        let from = 0;
        let count = 0;
        while (from <= lowerLine.length - needleLen && count < LINE_HIGHLIGHT_CAP) {
          const idx = lowerLine.indexOf(lowerQuery, from);
          if (idx < 0) { break; }
          const isCurrent = idx === activeMatchOffset;
          styleOptions.push({
            start: idx,
            length: needleLen,
            styledKey: StyledStringKey.BACKGROUND_COLOR,
            styledValue: isCurrent ? this.activeMatchBgStyle : this.matchBgStyle
          });
          if (isCurrent) {
            styleOptions.push({
              start: idx,
              length: needleLen,
              styledKey: StyledStringKey.FONT,
              styledValue: this.activeMatchTextStyle
            });
          }
          count++;
          from = idx + needleLen;
        }
      }
    }

    const built = new StyledString(displayText, styleOptions);
    if (this.cache.size >= LRU_CAPACITY) {
      const oldest = this.cache.keys().next();
      if (!oldest.done) {
        this.cache.delete(oldest.value);
      }
    }
    this.cache.set(cacheKey, built);
    return built;
  }
}
