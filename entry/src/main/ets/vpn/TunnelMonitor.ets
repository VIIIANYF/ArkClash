import { BusinessError } from '@kit.BasicServicesKit';
import { connection } from '@kit.NetworkKit';
import { TUN_IPV4 } from '../shared/VpnNetwork';
import { logEvent } from '../shared/EventLog';

const CONFIRM_LOSS_MS = 1500;

// 本应用绕过 VPN，默认网络通常是 Wi-Fi 或蜂窝，不能用它判断隧道是否存在。
async function tunnelVisible(): Promise<boolean | undefined> {
  try {
    const nets = await connection.getAllNets();
    for (const net of nets) {
      const caps = await connection.getNetCapabilities(net);
      if (!caps.bearerTypes.includes(connection.NetBearType.BEARER_VPN)) { continue; }
      const props = await connection.getConnectionProperties(net);
      if (props.interfaceName === 'vpn-tun' && props.linkAddresses.some((link: connection.LinkAddress): boolean =>
        link.address.address === TUN_IPV4 && link.prefixLength === 30)) {
        return true;
      }
    }
    return false;
  } catch (_error) {
    // 网络枚举与读取属性之间，任一网络都可能消失。这一帧不能证明隧道丢失。
    return undefined;
  }
}

export class TunnelMonitor {
  private observer?: connection.NetConnection;
  private stopped: boolean = false;
  private seen: boolean = false;
  private checking: boolean = false;
  private queued: boolean = false;
  private timer: number = -1;
  private baselineChecks: number = 0;
  private onLost: (monitor: TunnelMonitor) => void;

  constructor(onLost: (monitor: TunnelMonitor) => void) {
    this.onLost = onLost;
  }

  start(): void {
    try {
      const observer = connection.createNetConnection({
        netCapabilities: { bearerTypes: [connection.NetBearType.BEARER_VPN] }
      });
      const changed = (): void => this.check();
      observer.on('netAvailable', changed);
      observer.on('netLost', changed);
      observer.on('netConnectionPropertiesChange', changed);
      observer.register((error: BusinessError): void => {
        if (!error) {
          this.observer = observer;
          if (this.stopped) {
            this.stop();
            return;
          }
        } else if (!this.stopped) {
          logEvent('warning', 'vpn_tunnel_unobserved');
        }
        this.check();
      });
    } catch (_error) {
      logEvent('warning', 'vpn_tunnel_unobserved');
      this.check();
    }
  }

  stop(): void {
    this.stopped = true;
    clearTimeout(this.timer);
    try {
      this.observer?.unregister((): void => {});
    } catch (_error) {
      // 系统网络服务退出时也不能阻塞 TUN 清理。
    }
    this.observer = undefined;
  }

  check(): void {
    if (this.stopped) { return; }
    if (this.checking) {
      this.queued = true;
      return;
    }
    clearTimeout(this.timer);
    this.checking = true;
    this.inspect(false);
  }

  private async inspect(confirming: boolean): Promise<void> {
    const visible = await tunnelVisible();
    this.checking = false;
    if (this.stopped) { return; }
    if (visible && !this.seen) {
      this.seen = true;
      logEvent('info', 'vpn_tunnel_visible');
    }
    if (this.queued) {
      this.queued = false;
      this.check();
      return;
    }
    // 部分系统从不向被排除的应用列出 VPN。只有本次连接先见过隧道，才接受之后的缺失证据。
    if (!this.seen) {
      if (this.observer === undefined) { return; }
      if (++this.baselineChecks === 1) {
        this.timer = setTimeout((): void => this.check(), CONFIRM_LOSS_MS);
      } else if (this.baselineChecks === 2) {
        logEvent('warning', 'vpn_tunnel_unobserved');
      }
      return;
    }
    if (visible !== false) { return; }
    if (confirming) {
      this.onLost(this);
      return;
    }
    this.timer = setTimeout((): void => {
      this.checking = true;
      this.inspect(true);
    }, CONFIRM_LOSS_MS);
  }
}
