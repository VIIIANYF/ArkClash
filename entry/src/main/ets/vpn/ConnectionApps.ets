import { bundleManager } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { connection } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const CACHE_LIMIT = 128;
const CACHE_MS = 5 * 60 * 1000;
const MISSING_CACHE_MS = 30 * 1000;
const MAX_IN_FLIGHT = 2;
const LOG_DOMAIN = 0x0A11;
const LOG_TAG = 'ClashVpnAbility';

export interface ConnectionAppRequest {
  protocol: string;
  local: connection.NetAddress;
  remote: connection.NetAddress;
}

interface ConnectionAppResult {
  bundle: string;
  disabled: boolean;
}

interface CachedBundle {
  name: string;
  expires: number;
}

export class ConnectionAppResolver {
  private cache: Map<number, CachedBundle> = new Map<number, CachedBundle>();
  private pending: number = 0;
  private disabled: boolean = false;
  private uidConfirmed: boolean = false;
  private bundleConfirmed: boolean = false;
  private uidError: boolean = false;
  private bundleError: boolean = false;

  async resolve(request: ConnectionAppRequest): Promise<ConnectionAppResult> {
    if (this.disabled || this.pending >= MAX_IN_FLIGHT) {
      return { bundle: '', disabled: this.disabled };
    }
    if (!canIUse('SystemCapability.Communication.NetManager.Core')) {
      this.disabled = true;
      return { bundle: '', disabled: true };
    }
    this.pending++;
    try {
      const uid = await this.ownerUid(request);
      const bundle = uid >= 0 ? await this.bundleForUid(uid) : '';
      return { bundle: bundle, disabled: this.disabled };
    } finally {
      this.pending--;
    }
  }

  private async ownerUid(request: ConnectionAppRequest): Promise<number> {
    const protocol = request.protocol === 'udp' ? connection.ProtocolType.PROTO_TYPE_UDP :
      connection.ProtocolType.PROTO_TYPE_TCP;
    try {
      const uid = await connection.getConnectOwnerUid(protocol, request.local, request.remote);
      if (uid >= 0 && !this.uidConfirmed) {
        this.uidConfirmed = true;
        hilog.info(LOG_DOMAIN, LOG_TAG, 'traffic app attribution: owner UID available');
      }
      return uid;
    } catch (error) {
      const code = (error as BusinessError).code ?? -1;
      this.disabled = this.disabled || code === 201 || code === 202;
      if (!this.uidError) {
        this.uidError = true;
        hilog.warn(LOG_DOMAIN, LOG_TAG, 'traffic app attribution: owner UID lookup error %{public}d', code);
      }
      return -1;
    }
  }

  private async bundleForUid(uid: number): Promise<string> {
    const cached = this.cache.get(uid);
    if (cached !== undefined && cached.expires > Date.now()) {
      return cached.name;
    }
    let name = '';
    try {
      name = await bundleManager.getBundleNameByUid(uid);
      if (name !== '' && !this.bundleConfirmed) {
        this.bundleConfirmed = true;
        hilog.info(LOG_DOMAIN, LOG_TAG, 'traffic app attribution: bundle name available');
      }
    } catch (error) {
      const code = (error as BusinessError).code ?? -1;
      this.disabled = this.disabled || code === 201 || code === 202;
      if (!this.bundleError) {
        this.bundleError = true;
        hilog.warn(LOG_DOMAIN, LOG_TAG, 'traffic app attribution: bundle lookup error %{public}d', code);
      }
    }
    this.cache.delete(uid);
    this.cache.set(uid, { name: name, expires: Date.now() + (name === '' ? MISSING_CACHE_MS : CACHE_MS) });
    if (this.cache.size > CACHE_LIMIT) {
      const oldest = this.cache.keys().next();
      if (!oldest.done) {
        this.cache.delete(oldest.value);
      }
    }
    return name;
  }
}
