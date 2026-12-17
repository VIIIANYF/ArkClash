import { CLOUD_SYNC_ERROR_PREFIX, CloudSyncErrorKey } from '../../client/CloudBackup';
import { BackupPhase } from '../../shared/backup/BackupModel';

export function cloudSyncErrorText(key: CloudSyncErrorKey): ResourceStr {
  switch (key) {
    case 'switch_off': return $r('app.string.backup_cloud_err_switch_off');
    case 'network': return $r('app.string.backup_cloud_err_network');
    case 'wifi': return $r('app.string.backup_cloud_err_wifi');
    case 'battery': return $r('app.string.backup_cloud_err_battery');
    case 'storage_full': return $r('app.string.backup_cloud_err_storage_full');
    case 'local_full': return $r('app.string.backup_cloud_err_local_full');
    case 'overheat': return $r('app.string.backup_cloud_err_overheat');
    case 'server': return $r('app.string.backup_cloud_err_server');
    default: return $r('app.string.backup_error_io');
  }
}

export function extractCloudSyncError(message: string): CloudSyncErrorKey | '' {
  if (!message.startsWith(CLOUD_SYNC_ERROR_PREFIX)) {
    return '';
  }
  const key = message.slice(CLOUD_SYNC_ERROR_PREFIX.length);
  switch (key) {
    case 'switch_off':
    case 'network':
    case 'wifi':
    case 'battery':
    case 'storage_full':
    case 'local_full':
    case 'overheat':
    case 'server':
    case 'io':
      return key;
    default:
      return 'io';
  }
}

export function backupErrorText(message: string): ResourceStr {
  const cloudKey = extractCloudSyncError(message);
  if (cloudKey !== '') {
    return cloudSyncErrorText(cloudKey);
  }
  if (/^backup_dav_http_[0-9]{3}$/.test(message)) {
    return $r('app.string.backup_error_http', Number(message.slice(-3)));
  }
  switch (message) {
    case 'backup_invalid': return $r('app.string.backup_error_invalid');
    case 'backup_version': return $r('app.string.backup_error_version');
    case 'backup_limit': return $r('app.string.backup_error_limit');
    case 'backup_changed': return $r('app.string.backup_error_conflict');
    case 'backup_dav_settings': return $r('app.string.backup_error_dav_settings');
    case 'backup_dav_network': return $r('app.string.backup_error_dav_network');
    case 'backup_dav_response': return $r('app.string.backup_error_dav_response');
    case 'backup_cloud_empty': return $r('app.string.backup_cloud_err_empty');
    case 'backup_cloud_download': return $r('app.string.backup_cloud_err_download');
    case 'backup_cloud_unavailable': return $r('app.string.backup_cloud_unavailable');
    default: return $r('app.string.backup_error_io');
  }
}

export function backupPhaseText(phase: BackupPhase, restoring: boolean): ResourceStr {
  switch (phase) {
    case 'snapshot': return $r('app.string.backup_phase_snapshot');
    case 'pack': return $r('app.string.backup_phase_pack');
    case 'transfer': return restoring ? $r('app.string.backup_phase_read') : $r('app.string.backup_phase_write');
    case 'unpack': return $r('app.string.backup_phase_unpack');
    case 'validate': return $r('app.string.backup_phase_validate');
    case 'commit': return $r('app.string.backup_phase_commit');
    case 'apply': return $r('app.string.backup_phase_apply');
    default: return '';
  }
}
