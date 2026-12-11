import BuildProfile from 'BuildProfile';
import { abilityAccessCtrl, bundleManager, Permissions } from '@kit.AbilityKit';

const APP_ATTRIBUTION_PERMISSION: Permissions = 'ohos.permission.GET_BUNDLE_INFO_PRIVILEGED';

export async function hasTrafficAppPermission(): Promise<boolean> {
  if (!BuildProfile.TRAFFIC_APP_ATTRIBUTION_ACL) {
    return false;
  }
  try {
    const info = await bundleManager.getBundleInfoForSelf(bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
    const grant = await abilityAccessCtrl.createAtManager().checkAccessToken(info.appInfo.accessTokenId,
      APP_ATTRIBUTION_PERMISSION);
    return grant === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
  } catch (_error) {
    return false;
  }
}
