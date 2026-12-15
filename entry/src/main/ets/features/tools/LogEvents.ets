import { LogRecord } from '../../client/Logs';
import { AppEvent, EventValue } from '../../shared/EventLog';

// 运行事件按写入方显示来源标签，与内核日志的 [DNS]、[TCP] 等标签同列。
const EVENT_SOURCE_TAGS: Record<string, string> = { 'ui': 'App', 'vpn': 'VPN', 'core': 'Core' };
export const APP_EVENT_PREFIX = 'app.';

export function appEventDuration(ms: number): string {
  return ms < 1000 ? `${ms} ms` : `${(ms / 1000).toFixed(1)} s`;
}

function eventValueText(value: EventValue): string {
  return typeof value === 'string' ? value : `${value}`;
}

/** 键值、耗时与错误正文压成一行，作为卡片第二行和详情里的「详情」。 */
export function appEventDetail(event: AppEvent): string {
  const parts: string[] = [];
  const values = event.kv;
  if (values !== undefined) {
    Object.keys(values).forEach((key: string): void => {
      parts.push(`${key}=${eventValueText(values[key])}`);
    });
  }
  if (event.ms !== undefined) {
    parts.push(appEventDuration(event.ms));
  }
  if (event.msg !== undefined && event.msg !== '') {
    parts.push(event.msg);
  }
  return parts.join(' · ');
}

/** 映射成日志页的记录模型；同一写入方同一毫秒的多条按出现顺序编号，重新读取时编号稳定。 */
export function appEventRecords(events: AppEvent[]): LogRecord[] {
  const seen = new Map<string, number>();
  return events.map((event: AppEvent): LogRecord => {
    const base = `${event.src}-${event.pid ?? 0}-${event.t}`;
    const index = seen.get(base) ?? 0;
    seen.set(base, index + 1);
    const detail = appEventDetail(event);
    const runText = event.run !== undefined && event.run !== '' ? ` run=${event.run}` : '';
    return {
      id: `event:${base}-${index}`,
      time: event.t,
      level: event.lv,
      tag: EVENT_SOURCE_TAGS[event.src] ?? event.src,
      event: `${APP_EVENT_PREFIX}${event.ev}`,
      message: detail === '' ? `${event.ev}${runText}` : `${event.ev}${runText} · ${detail}`,
      detail: detail,
      appEvent: event
    };
  });
}

export function appEventLabel(code: string, fallback: string): ResourceStr {
  switch (code) {
    case 'app_launch': return $r('app.string.event_app_launch');
    case 'core_start_request': return $r('app.string.event_core_start_request');
    case 'core_start_reused': return $r('app.string.event_core_start_reused');
    case 'core_start_blocked': return $r('app.string.event_core_start_blocked');
    case 'host_recover_stop': return $r('app.string.event_host_recover_stop');
    case 'host_interrupted': return $r('app.string.event_host_interrupted');
    case 'extension_started': return $r('app.string.event_extension_started');
    case 'extension_start_failed': return $r('app.string.event_extension_start_failed');
    case 'core_ready': return $r('app.string.event_core_ready');
    case 'core_start_failed': return $r('app.string.event_core_start_failed');
    case 'core_start_timeout': return $r('app.string.event_core_start_timeout');
    case 'core_start_aborted': return $r('app.string.event_core_start_aborted');
    case 'host_stop_request': return $r('app.string.event_host_stop_request');
    case 'host_stopped': return $r('app.string.event_host_stopped');
    case 'host_stop_unconfirmed': return $r('app.string.event_host_stop_unconfirmed');
    case 'host_state': return $r('app.string.event_host_state');
    case 'host_lost': return $r('app.string.event_host_lost');
    case 'recover_start': return $r('app.string.event_recover_start');
    case 'recover_done': return $r('app.string.event_recover_done');
    case 'recover_failed': return $r('app.string.event_recover_failed');
    case 'recover_limited': return $r('app.string.event_recover_limited');
    case 'connect_done': return $r('app.string.event_connect_done');
    case 'connect_failed': return $r('app.string.event_connect_failed');
    case 'disconnect_escalate_stop': return $r('app.string.event_disconnect_escalate_stop');
    case 'profile_download': return $r('app.string.event_profile_download');
    case 'profile_auto_update': return $r('app.string.event_profile_auto_update');
    case 'profile_fetch': return $r('app.string.event_profile_fetch');
    case 'core_crash': return $r('app.string.event_core_crash');
    case 'core_crash_test': return $r('app.string.event_core_crash_test');
    case 'app_crash': return $r('app.string.event_app_crash');
    case 'app_freeze': return $r('app.string.event_app_freeze');
    case 'fault_watch_failed': return $r('app.string.event_fault_watch_failed');
    case 'vpn_create': return $r('app.string.event_vpn_create');
    case 'vpn_stage': return $r('app.string.event_vpn_stage');
    case 'vpn_core_ready': return $r('app.string.event_vpn_core_ready');
    case 'vpn_start_failed': return $r('app.string.event_vpn_start_failed');
    case 'vpn_destroy': return $r('app.string.event_vpn_destroy');
    case 'vpn_cleanup_done': return $r('app.string.event_vpn_cleanup_done');
    case 'vpn_exit': return $r('app.string.event_vpn_exit');
    case 'vpn_memory_pressure': return $r('app.string.event_vpn_memory_pressure');
    case 'vpn_connect_done': return $r('app.string.event_vpn_connect_done');
    case 'vpn_connect_failed': return $r('app.string.event_vpn_connect_failed');
    case 'vpn_disconnect_done': return $r('app.string.event_vpn_disconnect_done');
    case 'vpn_disconnect_failed': return $r('app.string.event_vpn_disconnect_failed');
    case 'vpn_tun_failed': return $r('app.string.event_vpn_tun_failed');
    case 'vpn_tunnel_visible': return $r('app.string.event_vpn_tunnel_visible');
    case 'vpn_tunnel_unobserved': return $r('app.string.event_vpn_tunnel_unobserved');
    case 'vpn_tunnel_lost': return $r('app.string.event_vpn_tunnel_lost');
    case 'vpn_forward_stalled': return $r('app.string.event_vpn_forward_stalled');
    case 'vpn_read_watch_unavailable': return $r('app.string.event_vpn_read_watch_unavailable');
    case 'core_start_begin': return $r('app.string.event_core_start_begin');
    case 'core_stage': return $r('app.string.event_core_stage');
    case 'core_started': return $r('app.string.event_core_started');
    case 'core_start_log': return $r('app.string.event_core_start_log');
    case 'core_reload_log': return $r('app.string.event_core_reload_log');
    case 'core_reloaded': return $r('app.string.event_core_reloaded');
    case 'core_reload_failed': return $r('app.string.event_core_reload_failed');
    case 'tun_attach': return $r('app.string.event_tun_attach');
    case 'tun_attach_failed': return $r('app.string.event_tun_attach_failed');
    case 'dns_listen_skipped': return $r('app.string.event_dns_listen_skipped');
    case 'mixed_port_skipped': return $r('app.string.event_mixed_port_skipped');
    case 'tun_detach': return $r('app.string.event_tun_detach');
    case 'tun_detach_failed': return $r('app.string.event_tun_detach_failed');
    case 'core_stop': return $r('app.string.event_core_stop');
    case 'core_stop_failed': return $r('app.string.event_core_stop_failed');
    default: return fallback;
  }
}
