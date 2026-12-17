import { PROXY_ALERT_ACTION } from '../shared/Runtime';

@ObservedV2
export class ProxyAlertLink {
  @Trace pending: boolean = false;

  accept(action: string | undefined): void {
    if (action === PROXY_ALERT_ACTION) { this.pending = true; }
  }
}

export const proxyAlertLink: ProxyAlertLink = new ProxyAlertLink();
