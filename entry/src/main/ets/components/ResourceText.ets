import { common } from '@kit.AbilityKit';
import { UIContext } from '@kit.ArkUI';

const CACHE_LIMIT = 256;
// 按 resourceManager 实例隔离缓存，避免同次渲染或高频滚动重复跨桥查询同一文案；语言变化时用语种前缀区分。
const TEXT_CACHE: WeakMap<Object, Map<string, string>> = new WeakMap<Object, Map<string, string>>();

function collectResourceArgs(params: Object[] | undefined, start: number): Array<string | number> {
  const args: Array<string | number> = [];
  if (params === undefined) {
    return args;
  }
  for (let index = start; index < params.length; index++) {
    const argument: Object = params[index];
    if (typeof argument === 'string' || typeof argument === 'number') {
      args.push(argument);
    }
  }
  return args;
}

function cacheFor(manager: Object): Map<string, string> {
  let map = TEXT_CACHE.get(manager);
  if (map === undefined) {
    map = new Map<string, string>();
    TEXT_CACHE.set(manager, map);
  }
  return map;
}

function buildKey(language: string, tag: string, args: Array<string | number>): string {
  if (args.length === 0) {
    return `${language}|${tag}`;
  }
  let key = `${language}|${tag}`;
  for (const arg of args) {
    key += `|${typeof arg === 'number' ? 'n' : 's'}:${arg}`;
  }
  return key;
}

export function uiResourceText(context: UIContext, text: ResourceStr): string {
  if (typeof text === 'string') {
    return text;
  }
  const host = context.getHostContext() as common.UIAbilityContext;
  const manager = host.resourceManager;
  const language: string = host.config?.language ?? '';
  const cache = cacheFor(manager as Object);
  // 动态 $r(expr, ...args) 编译后 id 为 -1，params[0] 是资源名，后续才是格式参数；
  // 静态 $r('app.string.xxx', ...args) 具有真实数字 id，params 从下标 0 起全是格式参数。
  if (text.id === -1) {
    const rawName = text.params !== undefined && text.params.length > 0 && typeof text.params[0] === 'string' ?
      text.params[0] : '';
    const dot = rawName.lastIndexOf('.');
    const name = dot >= 0 ? rawName.slice(dot + 1) : rawName;
    if (name === '') {
      return '';
    }
    const args = collectResourceArgs(text.params, 1);
    const key = buildKey(language, `n:${name}`, args);
    const hit = cache.get(key);
    if (hit !== undefined) {
      return hit;
    }
    const resolved = args.length > 0 ? manager.getStringByNameSync(name, ...args) : manager.getStringByNameSync(name);
    if (cache.size >= CACHE_LIMIT) {
      cache.clear();
    }
    cache.set(key, resolved);
    return resolved;
  }
  const args = collectResourceArgs(text.params, 0);
  const key = buildKey(language, `i:${text.id}`, args);
  const hit = cache.get(key);
  if (hit !== undefined) {
    return hit;
  }
  const resolved = args.length > 0 ? manager.getStringSync(text.id, ...args) : manager.getStringSync(text.id);
  if (cache.size >= CACHE_LIMIT) {
    cache.clear();
  }
  cache.set(key, resolved);
  return resolved;
}
