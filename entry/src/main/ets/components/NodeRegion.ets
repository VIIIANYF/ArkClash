import { i18n } from '@kit.LocalizationKit';

const NODE_FLAG: RegExp = new RegExp('\\p{Regional_Indicator}{2}', 'u');
const NODE_FLAG_GLOBAL: RegExp = new RegExp('\\p{Regional_Indicator}{2}', 'gu');
const ONLY_FLAGS_AND_SPACE: RegExp = new RegExp('^(?:\\p{Regional_Indicator}{2}|\\s)+$', 'u');
const REGIONAL_INDICATOR_A = 0x1F1E6;
// 鸿蒙中文系统字体不绘制台湾地区旗表情（显示为空白），仅在展示层替换为中国国旗，不改动原始节点名。
const TW_FLAG = '\uD83C\uDDF9\uD83C\uDDFC';
const CN_FLAG = '\uD83C\uDDE8\uD83C\uDDF3';

interface NodeRegionRule {
  code: string;
  pattern: RegExp;
}

interface NodeBracketSpan {
  start: number;
  end: number;
  innerStart: number;
  innerEnd: number;
}

interface NodeCutSpan {
  start: number;
  end: number;
}

interface NodeTokenSpan {
  start: number;
  end: number;
  text: string;
}

// 关键词兜底仅在节点名缺少国旗表情时生效；CN 放最末且只认回国/大陆，避免误伤香港/台湾、华北中转或 CN2。
const REGION_KEYWORD_RULES: NodeRegionRule[] = [
  { code: 'HK', pattern: /香港|港线|港線|hong\s*kong/i },
  { code: 'TW', pattern: /台湾|台灣|臺灣|台北|臺北|新北|高雄|彰化|台中|臺中|桃园|桃園|taiwan|taipei/i },
  { code: 'MO', pattern: /澳门|澳門|macau|macao/i },
  { code: 'JP', pattern: /日本|东京|東京|大阪|埼玉|横滨|橫濱|名古屋|福冈|福岡|japan|tokyo|osaka/i },
  { code: 'SG', pattern: /新加坡|狮城|獅城|singapore/i },
  {
    code: 'US',
    pattern: /美国|美國|洛杉矶|洛杉磯|圣何塞|聖何塞|硅谷|矽谷|西雅图|西雅圖|纽约|紐約|芝加哥|达拉斯|達拉斯|凤凰城|鳳凰城|圣克拉拉|波特兰|波特蘭|亚特兰大|亞特蘭大|迈阿密|邁阿密|弗吉尼亚|阿什本|华盛顿|華盛頓|旧金山|舊金山|united\s*states|america|los\s*angeles|san\s*jose|silicon\s*valley|seattle|new\s*york|chicago|dallas|phoenix|ashburn|miami/i
  },
  { code: 'KP', pattern: /朝鲜|朝鮮|北韩|北韓|north\s*korea/i },
  { code: 'KR', pattern: /韩国|韓國|首尔|首爾|春川|釜山|仁川|korea|seoul/i },
  { code: 'GB', pattern: /英国|英國|伦敦|倫敦|曼彻斯特|united\s*kingdom|britain|london/i },
  { code: 'DE', pattern: /德国|德國|法兰克福|法蘭克福|柏林|慕尼黑|germany|frankfurt/i },
  { code: 'FR', pattern: /法国|法國|巴黎|马赛|馬賽|france|paris/i },
  { code: 'NL', pattern: /荷兰|荷蘭|阿姆斯特丹|netherlands|amsterdam/i },
  { code: 'CA', pattern: /加拿大|多伦多|多倫多|温哥华|溫哥華|蒙特利尔|canada|toronto|vancouver/i },
  { code: 'AU', pattern: /澳大利亚|澳大利亞|澳洲|悉尼|雪梨|墨尔本|墨爾本|australia|sydney|melbourne/i },
  { code: 'NZ', pattern: /新西兰|新西蘭|紐西蘭|奥克兰|奧克蘭|new\s*zealand|auckland/i },
  { code: 'ID', pattern: /印度尼西亚|印度尼西亞|印尼|雅加达|雅加達|indonesia|jakarta/i },
  { code: 'IN', pattern: /印度|孟买|孟買|新德里|班加罗尔|india|mumbai/i },
  { code: 'RU', pattern: /俄罗斯|俄羅斯|莫斯科|圣彼得堡|伯力|新西伯利亚|russia|moscow/i },
  { code: 'MY', pattern: /马来西亚|馬來西亞|吉隆坡|柔佛|malaysia|kuala\s*lumpur/i },
  { code: 'TR', pattern: /土耳其|伊斯坦布尔|伊斯坦堡|turkey|türkiye|istanbul/i },
  { code: 'AR', pattern: /阿根廷|布宜诺斯艾利斯|argentina/i },
  { code: 'VN', pattern: /越南|河内|河內|胡志明|vietnam/i },
  { code: 'TH', pattern: /泰国|泰國|曼谷|thailand|bangkok/i },
  { code: 'PH', pattern: /菲律宾|菲律賓|马尼拉|馬尼拉|philippines|manila/i },
  { code: 'BR', pattern: /巴西|圣保罗|聖保羅|brazil|sao\s*paulo/i },
  { code: 'CH', pattern: /瑞士|苏黎世|蘇黎世|日内瓦|switzerland|zurich/i },
  { code: 'SE', pattern: /瑞典|斯德哥尔摩|斯德哥爾摩|sweden|stockholm/i },
  { code: 'PL', pattern: /波兰|波蘭|华沙|華沙|poland|warsaw/i },
  { code: 'IT', pattern: /意大利|義大利|米兰|米蘭|罗马|羅馬|italy|milan/i },
  { code: 'ES', pattern: /西班牙|马德里|馬德里|spain|madrid/i },
  { code: 'IE', pattern: /爱尔兰|愛爾蘭|都柏林|ireland|dublin/i },
  { code: 'FI', pattern: /芬兰|芬蘭|赫尔辛基|finland|helsinki/i },
  { code: 'NO', pattern: /挪威|奥斯陆|奧斯陸|norway|oslo/i },
  { code: 'AT', pattern: /奥地利|奧地利|维也纳|維也納|austria|vienna/i },
  { code: 'IL', pattern: /以色列|特拉维夫|israel/i },
  { code: 'AE', pattern: /阿联酋|阿聯酋|迪拜|杜拜|dubai/i },
  { code: 'UA', pattern: /乌克兰|烏克蘭|基辅|基輔|ukraine/i },
  { code: 'MX', pattern: /墨西哥|mexico/i },
  { code: 'CL', pattern: /智利|圣地亚哥|chile/i },
  { code: 'ZA', pattern: /南非|约翰内斯堡|south\s*africa/i },
  { code: 'BE', pattern: /比利时|比利時|布鲁塞尔|belgium/i },
  { code: 'DK', pattern: /丹麦|丹麥|哥本哈根|denmark/i },
  { code: 'CZ', pattern: /捷克|布拉格|czech/i },
  { code: 'HU', pattern: /匈牙利|布达佩斯|hungary/i },
  { code: 'RO', pattern: /罗马尼亚|羅馬尼亞|romania/i },
  { code: 'BG', pattern: /保加利亚|保加利亞|bulgaria/i },
  { code: 'GR', pattern: /希腊|希臘|雅典|greece/i },
  { code: 'PT', pattern: /葡萄牙|里斯本|portugal/i },
  { code: 'LU', pattern: /卢森堡|盧森堡|luxembourg/i },
  { code: 'IS', pattern: /冰岛|冰島|iceland/i },
  { code: 'NG', pattern: /尼日利亚|尼日利亞|拉各斯|nigeria/i },
  { code: 'EG', pattern: /埃及|开罗|開羅|egypt/i },
  { code: 'PK', pattern: /巴基斯坦|pakistan/i },
  { code: 'BD', pattern: /孟加拉|bangladesh/i },
  { code: 'KZ', pattern: /哈萨克斯坦|哈薩克斯坦|kazakhstan/i },
  { code: 'CO', pattern: /哥伦比亚|哥倫比亞|colombia/i },
  { code: 'PE', pattern: /秘鲁|秘魯|peru/i },
  { code: 'KH', pattern: /柬埔寨|金边|金邊|cambodia/i },
  { code: 'MM', pattern: /缅甸|緬甸|myanmar/i },
  { code: 'SA', pattern: /沙特|利雅得|saudi/i },
  { code: 'CN', pattern: /回国|回國|中国大陆|中國大陸|大陆直连|大陸直連/ }
];

// 不会与常见英文单词或协议缩写冲突的两位/三位地区缩写（大小写不敏感）。
const REGION_CODES_ANY_CASE: Map<string, string> = new Map<string, string>([
  ['HK', 'HK'], ['HKG', 'HK'], ['TW', 'TW'], ['TWN', 'TW'], ['JP', 'JP'], ['JPN', 'JP'],
  ['SG', 'SG'], ['SGP', 'SG'], ['KR', 'KR'], ['KOR', 'KR'], ['UK', 'GB'], ['GB', 'GB'], ['GBR', 'GB'],
  ['NL', 'NL'], ['NLD', 'NL'], ['RU', 'RU'], ['RUS', 'RU'], ['VN', 'VN'], ['VNM', 'VN'],
  ['TH', 'TH'], ['THA', 'TH'], ['PH', 'PH'], ['PHL', 'PH'], ['NZ', 'NZ'], ['NZL', 'NZ'],
  ['ZA', 'ZA'], ['ZAF', 'ZA'], ['MX', 'MX'], ['MEX', 'MX'], ['BR', 'BR'], ['BRA', 'BR'],
  ['PL', 'PL'], ['POL', 'PL'], ['TR', 'TR'], ['TUR', 'TR'], ['AE', 'AE'], ['UAE', 'AE'],
  ['FI', 'FI'], ['FIN', 'FI'], ['USA', 'US'], ['DEU', 'DE'], ['FRA', 'FR'], ['CAN', 'CA'],
  ['AUS', 'AU'], ['IND', 'IN'], ['MYS', 'MY'], ['ARG', 'AR'], ['IDN', 'ID'], ['CHE', 'CH'],
  ['SWE', 'SE'], ['ITA', 'IT'], ['ESP', 'ES'], ['IRL', 'IE'], ['NOR', 'NO'], ['AUT', 'AT'],
  ['ISR', 'IL'], ['UKR', 'UA'], ['CHL', 'CL'], ['MAC', 'MO']
]);

// 小写形态易与日常介词/词根撞车（如 us/de/fr/ca/au/my），仅认全大写或紧跟编号（如 us-01、de02）。
const REGION_CODES_STRICT: Map<string, string> = new Map<string, string>([
  ['US', 'US'], ['DE', 'DE'], ['FR', 'FR'], ['CA', 'CA'], ['AU', 'AU'],
  ['MY', 'MY'], ['CH', 'CH'], ['SE', 'SE'], ['ES', 'ES'], ['AR', 'AR'], ['MO', 'MO']
]);

const ASCII_WORD_GLOBAL: RegExp = /[A-Za-z]+/g;

function isFollowedByNodeIndex(text: string, pos: number): boolean {
  if (pos >= text.length) {
    return false;
  }
  const ch = text[pos];
  if (ch >= '0' && ch <= '9') {
    return true;
  }
  if ((ch === '-' || ch === '_') && pos + 1 < text.length) {
    const next = text[pos + 1];
    return next >= '0' && next <= '9';
  }
  return false;
}

function matchRegionCodeToken(name: string): string {
  ASCII_WORD_GLOBAL.lastIndex = 0;
  let hit = ASCII_WORD_GLOBAL.exec(name);
  while (hit !== null) {
    const token = hit[0];
    if (token.length === 2 || token.length === 3) {
      const upper = token.toUpperCase();
      const anyCase = REGION_CODES_ANY_CASE.get(upper);
      if (anyCase !== undefined) {
        return anyCase;
      }
      const strict = REGION_CODES_STRICT.get(upper);
      if (strict !== undefined && (token === upper || isFollowedByNodeIndex(name, hit.index + token.length))) {
        return strict;
      }
    }
    hit = ASCII_WORD_GLOBAL.exec(name);
  }
  return '';
}

/** 规范化节点/代理组展示文本中的旗帜表情；按成对区域指示符匹配且保持 UTF-16 长度不变（不影响搜索高亮下标）。 */
export function displayNodeText(text: string): string {
  if (!text.includes(TW_FLAG)) {
    return text;
  }
  return text.replace(NODE_FLAG_GLOBAL, (flag: string): string => flag === TW_FLAG ? CN_FLAG : flag);
}

/** 从节点名提取两位地区码：优先国旗表情，缺失时按常见地区词与标准缩写兜底，认不出返回空串。 */
export function nodeRegionCode(name: string): string {
  const flag = NODE_FLAG.exec(name);
  if (flag !== null) {
    let code = '';
    for (const symbol of flag[0]) {
      code += String.fromCharCode(65 + (symbol.codePointAt(0) ?? REGIONAL_INDICATOR_A) - REGIONAL_INDICATOR_A);
    }
    return code;
  }
  for (const rule of REGION_KEYWORD_RULES) {
    if (rule.pattern.test(name)) {
      return rule.code;
    }
  }
  return matchRegionCodeToken(name);
}

/** 节点名对应的地区名（按系统语言），认不出时返回空串。 */
export function nodeRegionName(name: string): string {
  const code = nodeRegionCode(name);
  if (code === '') {
    return '';
  }
  try {
    return i18n.System.getDisplayCountry(code, i18n.System.getSystemLocaleInstance().toString(), true);
  } catch (e) {
    return code;
  }
}

/** 节点名拆成展示名与倍率/前缀标签；cutStart/cutEnd 记录在原始名中移除的连续区间，供搜索高亮重映射。 */
export interface NodeNameParts {
  name: string;
  /** 提取出的标签展示文本（倍率统一规整为如 1.5x / 0.5x，非倍率保留原文）；没有为空串。 */
  tag: string;
  /** 标签是倍率时的数值（含 0x 的 0）；非倍率或无标签为 -1。 */
  multiplier: number;
  cutStart: number;
  cutEnd: number;
}

export interface NodeHitRange {
  start: number;
  length: number;
}

export const EMPTY_NODE_PARTS: NodeNameParts = {
  name: '',
  tag: '',
  multiplier: -1,
  cutStart: 0,
  cutEnd: 0
};

const MAX_MULTIPLIER = 50;
const MAX_PLAIN_PREFIX_TAG_LEN = 12;
const BRACKET_PAIRS: Map<string, string> = new Map<string, string>([
  ['【', '】'], ['[', ']'], ['［', '］'], ['(', ')'], ['（', '）'],
  ['「', '」'], ['『', '』'], ['{', '}'], ['〔', '〕'], ['〖', '〗']
]);
const LEGACY_PREFIX_TAG: RegExp = /^【([^】]+)】\s*/;
const RATE_CN_PREFIX: RegExp =
  /^(?:流量)?倍率\s*[:：=xX×✕✖ｘＸ]?\s*(0(?:\.\d{1,3})?|[1-9]\d?(?:\.\d{1,3})?)\s*(?:[xX×✕✖ｘＸ](?:\s*倍率)?|倍率?|倍流量)?$/;
const RATE_EN_PREFIX: RegExp = /^rate\s*[:：=]?\s*(0(?:\.\d{1,3})?|[1-9]\d?(?:\.\d{1,3})?)\s*[xX×✕]?$/i;
const RATE_SUFFIX_BRACKET: RegExp =
  /^(?:流量\s*[:：=]?\s*)?(0(?:\.\d{1,3})?|[1-9]\d?(?:\.\d{1,3})?)\s*(?:[xX×✕✖ｘＸ*](?:\s*倍率)?|倍率?|倍流量)$/;
const RATE_SUFFIX_PLAIN: RegExp =
  /^(0(?:\.\d{1,3})?|[1-9]\d?(?:\.\d{1,3})?)\s*(?:[xX×✕✖ｘＸ](?:\s*倍率)?|倍率?|倍流量)$/;
const RATE_SIGN_PREFIX_BRACKET: RegExp = /^[×✕✖*]\s*(0(?:\.\d{1,3})?|[1-9]\d?(?:\.\d{1,3})?)$/;
const RATE_SIGN_PREFIX_PLAIN: RegExp = /^[×✕✖]\s*(0(?:\.\d{1,3})?|[1-9]\d?(?:\.\d{1,3})?)$/;
const RATE_X_DECIMAL: RegExp = /^[xXｘＸ]\s*[:：=]?\s*(0\.\d{1,3}|[1-9]\d?\.\d{1,3})$/;
const RATE_X_LOWER_INT: RegExp = /^[xｘ]\s*[:：=]?\s*(0|[1-9]\d?)$/;
const RATE_X_UPPER_INT: RegExp = /^[XＸ]\s*[:：=]?\s*(0|[1-9]\d?)$/;

// 无括号独立倍率拆成两轮扫描：先找中文「倍率」前缀（避免「节点21 倍率:0.5」被前面的编号抢先匹配），
// 再找紧贴数字的单位后缀或乘号前缀；不使用正则后行断言，边界统一由代码校验。
const INLINE_CN_PREFIX_SCAN: RegExp =
  /(?:流量)?倍率\s*[:：=xX×✕✖ｘＸ]?\s*(0(?:\.\d{1,3})?|[1-9]\d?(?:\.\d{1,3})?)\s*(?:[xX×✕✖ｘＸ](?:\s*倍率)?|倍率?|倍流量)?/g;
const INLINE_RATE_SCAN: RegExp =
  /(0(?:\.\d{1,3})?|[1-9]\d?(?:\.\d{1,3})?)(?:([xX×✕✖ｘＸ](?:\s*倍率)?)|(倍流量|倍率|倍))|[×✕✖]\s*(0(?:\.\d{1,3})?|[1-9]\d?(?:\.\d{1,3})?)|[xXｘＸ]\s*[:：=]?\s*(0\.\d{1,3}|[1-9]\d?\.\d{1,3})|[xｘ]\s*(0|[1-9]\d?)/g;

const HAN_CHAR: RegExp = new RegExp('\\p{Script=Han}', 'u');
const CHAIN_ARROW = ' → ';

function isSpaceChar(ch: string): boolean {
  return ch === ' ' || ch === '\t' || ch === '\r' || ch === '\n' || ch === '\u3000';
}

function isAsciiAlphaNum(ch: string): boolean {
  return (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9');
}

function isTagSepChar(ch: string): boolean {
  return ch === '|' || ch === '｜' || ch === '丨' || ch === '-' || ch === '–' || ch === '—' ||
    ch === '/' || ch === '·' || ch === '•' || ch === '_' || ch === ':' || ch === '：' ||
    ch === ',' || ch === '，' || ch === ';' || ch === '；';
}

function isStrongInnerSepChar(ch: string): boolean {
  return ch === '|' || ch === '｜' || ch === '丨' || ch === '/' || ch === '·' || ch === '•' ||
    ch === ',' || ch === '，' || ch === ';' || ch === '；';
}

function isSoftPrefixDelim(ch: string): boolean {
  return isSpaceChar(ch) || ch === '|' || ch === '｜' || ch === '丨' || ch === '/' || ch === '·' || ch === '•';
}

function parseRateValue(numText: string): number {
  const value = Number(numText);
  return Number.isFinite(value) && value >= 0 && value <= MAX_MULTIPLIER ? value : -1;
}

function formatRateTag(value: number): string {
  const rounded = Math.round(value * 1000) / 1000;
  return `${rounded}x`;
}

function parseRateToken(rawToken: string, bracketed: boolean): number {
  const token = rawToken.trim();
  if (token === '') {
    return -1;
  }
  const cn = RATE_CN_PREFIX.exec(token);
  if (cn !== null) {
    return parseRateValue(cn[1]);
  }
  if (bracketed) {
    const en = RATE_EN_PREFIX.exec(token);
    if (en !== null) {
      return parseRateValue(en[1]);
    }
  }
  const suffix = (bracketed ? RATE_SUFFIX_BRACKET : RATE_SUFFIX_PLAIN).exec(token);
  if (suffix !== null) {
    return parseRateValue(suffix[1]);
  }
  const sign = (bracketed ? RATE_SIGN_PREFIX_BRACKET : RATE_SIGN_PREFIX_PLAIN).exec(token);
  if (sign !== null) {
    return parseRateValue(sign[1]);
  }
  const xDec = RATE_X_DECIMAL.exec(token);
  if (xDec !== null) {
    return parseRateValue(xDec[1]);
  }
  const xLower = RATE_X_LOWER_INT.exec(token);
  if (xLower !== null) {
    return parseRateValue(xLower[1]);
  }
  if (bracketed) {
    const xUpper = RATE_X_UPPER_INT.exec(token);
    if (xUpper !== null) {
      return parseRateValue(xUpper[1]);
    }
  }
  return -1;
}

function skipSpacesBackward(text: string, pos: number, minPos: number): number {
  let cursor = pos;
  while (cursor > minPos && isSpaceChar(text[cursor - 1])) {
    cursor -= 1;
  }
  return cursor;
}

function skipSpacesForward(text: string, pos: number, maxPos: number): number {
  let cursor = pos;
  while (cursor < maxPos && isSpaceChar(text[cursor])) {
    cursor += 1;
  }
  return cursor;
}

// 扩张删除区间并清理孤立分隔符与多余空格，始终保持单个连续切片以便搜索高亮精确重映射。
function expandCutInBounds(text: string, boundStart: number, boundEnd: number, start: number, end: number): NodeCutSpan {
  const leftWs = skipSpacesBackward(text, start, boundStart);
  const rightWs = skipSpacesForward(text, end, boundEnd);
  if (leftWs === boundStart) {
    let cutEnd = rightWs;
    if (cutEnd < boundEnd && isTagSepChar(text[cutEnd])) {
      cutEnd = skipSpacesForward(text, cutEnd + 1, boundEnd);
    }
    return { start: boundStart, end: cutEnd };
  }
  if (rightWs === boundEnd) {
    let cutStart = leftWs;
    if (cutStart > boundStart && isTagSepChar(text[cutStart - 1])) {
      cutStart = skipSpacesBackward(text, cutStart - 1, boundStart);
    }
    return { start: cutStart, end: boundEnd };
  }
  const leftHasSep = isTagSepChar(text[leftWs - 1]);
  const rightHasSep = isTagSepChar(text[rightWs]);
  if (leftHasSep && rightHasSep) {
    return { start: start, end: skipSpacesForward(text, rightWs + 1, boundEnd) };
  }
  if (boundStart === 0 && rightHasSep && ONLY_FLAGS_AND_SPACE.test(text.slice(0, leftWs))) {
    return { start: start, end: skipSpacesForward(text, rightWs + 1, boundEnd) };
  }
  if (leftHasSep) {
    return { start: start, end: rightWs };
  }
  if (rightHasSep) {
    return { start: leftWs, end: end };
  }
  if (leftWs < start && rightWs > end) {
    return { start: start, end: rightWs };
  }
  return { start: start, end: end };
}

function buildParts(raw: string, cut: NodeCutSpan, tag: string, multiplier: number): NodeNameParts | null {
  const name = raw.slice(0, cut.start) + raw.slice(cut.end);
  if (name.trim() === '') {
    return null;
  }
  return { name: name, tag: tag, multiplier: multiplier, cutStart: cut.start, cutEnd: cut.end };
}

function findBracketSpans(raw: string): NodeBracketSpan[] {
  const spans: NodeBracketSpan[] = [];
  let index = 0;
  while (index < raw.length) {
    const closer = BRACKET_PAIRS.get(raw[index]);
    if (closer !== undefined) {
      const closeIndex = raw.indexOf(closer, index + 1);
      if (closeIndex > index + 1) {
        spans.push({ start: index, end: closeIndex + 1, innerStart: index + 1, innerEnd: closeIndex });
        index = closeIndex + 1;
        continue;
      }
    }
    index += 1;
  }
  return spans;
}

function splitTokensInRange(raw: string, start: number, end: number, isDelim: (ch: string) => boolean): NodeTokenSpan[] {
  const tokens: NodeTokenSpan[] = [];
  let cursor = start;
  while (cursor < end) {
    while (cursor < end && (isDelim(raw[cursor]) || isSpaceChar(raw[cursor]))) {
      cursor += 1;
    }
    if (cursor >= end) {
      break;
    }
    const tokStart = cursor;
    while (cursor < end && !isDelim(raw[cursor])) {
      cursor += 1;
    }
    let tokEnd = cursor;
    while (tokEnd > tokStart && isSpaceChar(raw[tokEnd - 1])) {
      tokEnd -= 1;
    }
    if (tokEnd > tokStart) {
      tokens.push({ start: tokStart, end: tokEnd, text: raw.slice(tokStart, tokEnd) });
    }
  }
  return tokens;
}

function extractCompoundBracketRate(raw: string, span: NodeBracketSpan): NodeNameParts | null {
  const strongTokens = splitTokensInRange(raw, span.innerStart, span.innerEnd, isStrongInnerSepChar);
  if (strongTokens.length > 1) {
    for (const tok of strongTokens) {
      const rate = parseRateToken(tok.text, true);
      if (rate >= 0) {
        const cut = expandCutInBounds(raw, span.innerStart, span.innerEnd, tok.start, tok.end);
        const parts = buildParts(raw, cut, formatRateTag(rate), rate);
        if (parts !== null) {
          return parts;
        }
      }
    }
  }
  const softTokens = splitTokensInRange(raw, span.innerStart, span.innerEnd,
    (ch: string): boolean => isSpaceChar(ch) || isTagSepChar(ch));
  if (softTokens.length > 1) {
    for (const tok of softTokens) {
      const rate = parseRateToken(tok.text, true);
      if (rate >= 0) {
        const cut = expandCutInBounds(raw, span.innerStart, span.innerEnd, tok.start, tok.end);
        const parts = buildParts(raw, cut, formatRateTag(rate), rate);
        if (parts !== null) {
          return parts;
        }
      }
    }
  }
  return null;
}

function extractInlineRate(raw: string): NodeNameParts | null {
  INLINE_CN_PREFIX_SCAN.lastIndex = 0;
  let cnHit = INLINE_CN_PREFIX_SCAN.exec(raw);
  while (cnHit !== null) {
    const start = cnHit.index;
    const end = start + cnHit[0].length;
    const prev = start > 0 ? raw[start - 1] : '';
    const next = end < raw.length ? raw[end] : '';
    const rate = parseRateValue(cnHit[1]);
    const prevIsAsciiAlpha = (prev >= 'a' && prev <= 'z') || (prev >= 'A' && prev <= 'Z');
    const boundaryOk = (prev === '' || !prevIsAsciiAlpha) &&
      (next === '' || (!isAsciiAlphaNum(next) && next !== '.'));
    if (rate >= 0 && boundaryOk) {
      const cut = expandCutInBounds(raw, 0, raw.length, start, end);
      const parts = buildParts(raw, cut, formatRateTag(rate), rate);
      if (parts !== null) {
        return parts;
      }
    }
    INLINE_CN_PREFIX_SCAN.lastIndex = start + 1;
    cnHit = INLINE_CN_PREFIX_SCAN.exec(raw);
  }
  INLINE_RATE_SCAN.lastIndex = 0;
  let hit = INLINE_RATE_SCAN.exec(raw);
  while (hit !== null) {
    const start = hit.index;
    const end = start + hit[0].length;
    const prev = start > 0 ? raw[start - 1] : '';
    const next = end < raw.length ? raw[end] : '';
    let rate = -1;
    let boundaryOk = false;
    if (hit[1] !== undefined) {
      // 数字 + 单位后缀（如 1.5x、0.5X、2×、2倍、1.5倍率、0.5倍流量）；单字「倍」后不接汉字以避开「倍速/倍数」。
      rate = parseRateValue(hit[1]);
      const leftOk = prev === '' || (!isAsciiAlphaNum(prev) && prev !== '.');
      const rightOk = hit[3] === '倍' ?
        (next === '' || (!isAsciiAlphaNum(next) && next !== '.' && !HAN_CHAR.test(next))) :
        (next === '' || (!isAsciiAlphaNum(next) && next !== '.'));
      boundaryOk = leftOk && rightOk;
    } else if (hit[4] !== undefined) {
      // 乘号前缀（如 ×2、×0.5）。
      rate = parseRateValue(hit[4]);
      boundaryOk = (prev === '' || (!isAsciiAlphaNum(prev) && prev !== '.')) &&
        (next === '' || (!isAsciiAlphaNum(next) && next !== '.'));
    } else if (hit[5] !== undefined) {
      // x/X + 小数（如 x0.5、X1.5）。
      rate = parseRateValue(hit[5]);
      boundaryOk = (prev === '' || (!isAsciiAlphaNum(prev) && prev !== '.')) &&
        (next === '' || (!isAsciiAlphaNum(next) && next !== '.'));
    } else if (hit[6] !== undefined) {
      // 小写 x + 整数要求左侧为开头/空白/竖线/斜杠，避免把 hk-x1 / node_x2 这类编号误当倍率。
      rate = parseRateValue(hit[6]);
      boundaryOk = (prev === '' || isSoftPrefixDelim(prev)) &&
        (next === '' || (!isAsciiAlphaNum(next) && next !== '.'));
    }
    if (rate >= 0 && boundaryOk) {
      const cut = expandCutInBounds(raw, 0, raw.length, start, end);
      const parts = buildParts(raw, cut, formatRateTag(rate), rate);
      if (parts !== null) {
        return parts;
      }
    }
    INLINE_RATE_SCAN.lastIndex = start + 1;
    hit = INLINE_RATE_SCAN.exec(raw);
  }
  return null;
}

/** 从节点名提取倍率（任意位置与常见括号/分隔写法）或非倍率前缀「【...】」标签。 */
export function splitNodeTag(raw: string): NodeNameParts {
  if (raw === '') {
    return EMPTY_NODE_PARTS;
  }
  const spans = findBracketSpans(raw);
  // 第一优先：整组括号本身就是倍率（如 【1.5x】、【倍率0.5】、[2x]、(0.5倍)）。
  for (const span of spans) {
    const rate = parseRateToken(raw.slice(span.innerStart, span.innerEnd), true);
    if (rate >= 0) {
      const cut = expandCutInBounds(raw, 0, raw.length, span.start, span.end);
      const parts = buildParts(raw, cut, formatRateTag(rate), rate);
      if (parts !== null) {
        return parts;
      }
    }
  }
  // 第二优先：复合括号里包含倍率项（如 [IPLC | 2x]、(流媒体 0.5x)）。
  for (const span of spans) {
    const compound = extractCompoundBracketRate(raw, span);
    if (compound !== null) {
      return compound;
    }
  }
  // 第三优先：无括号的独立倍率（如 香港 01 | 2x、美国 01 - 0.5倍、东京 ×1.5）。
  const inline = extractInlineRate(raw);
  if (inline !== null) {
    return inline;
  }
  // 第四优先：兼容开头非倍率「【...】」标签（如 【IPLC】香港 01），但不把整行公告节点拆空。
  const legacy = LEGACY_PREFIX_TAG.exec(raw);
  if (legacy !== null) {
    const tag = legacy[1].trim();
    if (tag !== '' && tag.length <= MAX_PLAIN_PREFIX_TAG_LEN) {
      const parts = buildParts(raw, { start: 0, end: legacy[0].length }, tag, -1);
      if (parts !== null) {
        return parts;
      }
    }
  }
  return { name: raw, tag: '', multiplier: -1, cutStart: 0, cutEnd: 0 };
}

/** 拆解「代理组 → 出口节点」链路中的出口标签；无箭头时等价于 splitNodeTag。 */
export function splitChainTag(chain: string): NodeNameParts {
  const arrow = chain.lastIndexOf(CHAIN_ARROW);
  if (arrow < 0) {
    return splitNodeTag(chain);
  }
  const leafOffset = arrow + CHAIN_ARROW.length;
  const leafParts = splitNodeTag(chain.slice(leafOffset));
  if (leafParts.tag === '') {
    return { name: chain, tag: '', multiplier: -1, cutStart: 0, cutEnd: 0 };
  }
  return {
    name: chain.slice(0, leafOffset) + leafParts.name,
    tag: leafParts.tag,
    multiplier: leafParts.multiplier,
    cutStart: leafOffset + leafParts.cutStart,
    cutEnd: leafOffset + leafParts.cutEnd
  };
}

/** 将原始节点名上的搜索命中区间映射到移除标签后的展示名上。 */
export function mapNodeHitRange(parts: NodeNameParts, hitStart: number, hitLength: number): NodeHitRange {
  if (hitStart < 0 || hitLength <= 0) {
    return { start: -1, length: 0 };
  }
  const cutLen = parts.cutEnd - parts.cutStart;
  if (cutLen <= 0) {
    return { start: hitStart, length: hitLength };
  }
  const origEnd = hitStart + hitLength;
  const mappedStart = hitStart <= parts.cutStart ? hitStart :
    (hitStart >= parts.cutEnd ? hitStart - cutLen : parts.cutStart);
  const mappedEnd = origEnd <= parts.cutStart ? origEnd :
    (origEnd >= parts.cutEnd ? origEnd - cutLen : parts.cutStart);
  const mappedLength = mappedEnd - mappedStart;
  return mappedLength > 0 ? { start: mappedStart, length: mappedLength } : { start: -1, length: 0 };
}
