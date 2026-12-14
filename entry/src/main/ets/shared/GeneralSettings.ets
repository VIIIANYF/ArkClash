import { fileIo as fs } from '@kit.CoreFileKit';
import { GENERAL_SETTINGS_FILE, GeneralSettings, validGeneralUserAgent } from './GeneralSettingsModel';
import { profileDataPath } from './profiles/Store';

export {
  GENERAL_SETTINGS_FILE, GENERAL_LEVELS, GENERAL_TIMEOUTS, GENERAL_GEODATA_LOADERS, DEFAULT_GENERAL_TEST_URL,
  defaultGeneralPorts, defaultGeneralSettings, checkedGeneralSettings, GENERAL_USER_AGENT_LIMIT,
  validGeneralUserAgent, validGeneralTestUrl, generalTestUrl, compactGeneralCoreOverrides, DEFAULT_CONTROLLER_ADDRESS
} from './GeneralSettingsModel';
export type {
  GeneralPorts, GeneralAuthentication, GeneralGeodataLoader, GeneralCoreOverrides, GeneralSettings
} from './GeneralSettingsModel';

export async function generalUserAgent(filesDir: string): Promise<string | undefined> {
  if (filesDir === '') { return undefined; }
  try {
    const saved = JSON.parse(await fs.readText(await profileDataPath(filesDir, GENERAL_SETTINGS_FILE))) as GeneralSettings;
    return validGeneralUserAgent(saved.userAgent) && saved.userAgent !== '' ? saved.userAgent : undefined;
  } catch (_error) {
    return undefined;
  }
}
