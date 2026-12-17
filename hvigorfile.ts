import { getNode, HvigorNode } from '@ohos/hvigor';
import { appTasks, OhosAppContext, OhosPluginId } from '@ohos/hvigor-ohos-plugin';

const RELEASE_VERSION = /^(0|[1-9]\d?)\.(0|[1-9]\d?)\.(0|[1-9]\d{0,2})(?:-beta\.([1-9]\d?))?$/;

getNode(__filename).afterNodeEvaluate((node: HvigorNode) => {
  const appContext = node.getContext(OhosPluginId.OHOS_APP_PLUGIN) as OhosAppContext;
  const appJson = appContext.getAppJsonOpt();
  const version = process.env.ARKCLASH_RELEASE_VERSION || appJson.app.versionName;
  const match = RELEASE_VERSION.exec(version);
  if (match === null) {
    throw new Error(`构建版本必须是 x.y.z 或 x.y.z-beta.N：${version}`);
  }
  const [, major, minor, patch, beta] = match;
  const legacyCode = Number(major) * 1_000_000 + Number(minor) * 1_000 + Number(patch);
  const usesLegacyCode = legacyCode < 7003;
  if (beta !== undefined && (usesLegacyCode || Number(beta) > 98)) {
    throw new Error(`预发布版本从 0.7.3 开始，beta 编号限 1–98：${version}`);
  }
  // HarmonyOS 包使用数字版本名，版本号为同一 x.y.z 的 beta 保留 01–98，正式版占 99。
  appJson.app.versionName = beta === undefined ? version : `${major}.${minor}.${patch}.${beta}`;
  appJson.app.versionCode = usesLegacyCode ? legacyCode :
    Number(major) * 10_000_000 + Number(minor) * 100_000 + Number(patch) * 100 + Number(beta ?? 99);
  appContext.setAppJsonOpt(appJson);
});

export default {
  system: appTasks, /* Built-in plugin of Hvigor. It cannot be modified. */
  plugins: []       /* Custom plugin to extend the functionality of Hvigor. */
}
