import { bundleManager, common } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { fileIo as fs, picker } from '@kit.CoreFileKit';
import { http } from '@kit.NetworkKit';
import {
  AppEvent, CoreCrashReport, EventValue, redactAppEvent, sanitizeDiagnosticText
} from '../shared/EventLog';
import { readListAsync } from '../shared/profiles/Store';
import { readHostEvidence } from '../shared/Runtime';
import { isTabletPcBundle } from './BundleVariant';
import { call } from './Controller';
import { ControllerSocket, ControllerSocketState } from '../shared/ControllerSocket';

export const LOG_LIMIT = 5000;

export interface LogRecord {
  id: string;
  time: number;
  level: string;
  message: string;
  event?: string;
  tag?: string;
  reason?: string;
  target?: string;
  source?: string;
  rule?: string;
  proxy?: string;
  detail?: string;
  appEvent?: AppEvent; // 仅界面本地的运行事件记录携带，用于详情逐字段排版；内核帧不得包含
}

interface LogClearBody {
  expectedBootId: string;
}

function optionalString(value: string | undefined): boolean {
  return value === undefined || typeof value === 'string';
}

function validLog(record: LogRecord): boolean {
  return record !== null && typeof record === 'object' &&
    typeof record.id === 'string' && record.id.length > 0 &&
    Number.isSafeInteger(record.time) && Math.abs(record.time) <= 8640000000000000 &&
    typeof record.level === 'string' && typeof record.message === 'string' &&
    optionalString(record.event) && optionalString(record.tag) && optionalString(record.reason) &&
    optionalString(record.target) && optionalString(record.source) && optionalString(record.rule) &&
    optionalString(record.proxy) && optionalString(record.detail) && record.appEvent === undefined;
}

export interface LogFrame {
  type: string;
  bootId: string;
  configRevision?: number;
  sessionId: string;
  seq: number;
  kind: string;
  dropped: number;
  evicted: number;
  logs: LogRecord[];
}

export function logStream(bootId: string, onFrame: (frame: LogFrame) => void,
  onState: (state: ControllerSocketState) => void): ControllerSocket {
  const path = `/arkclash/diagnostics/logs?expectedBootId=${encodeURIComponent(bootId)}`;
  const socket = new ControllerSocket(path, (text: string): void => {
    try {
      const frame = JSON.parse(text) as LogFrame;
      if (frame.type !== 'logs' || frame.bootId !== bootId ||
        (frame.configRevision !== undefined && (!Number.isSafeInteger(frame.configRevision) || frame.configRevision < 0)) ||
        !Number.isSafeInteger(frame.seq) || frame.seq <= 0 ||
        typeof frame.sessionId !== 'string' || frame.sessionId.length === 0 ||
        !['snapshot', 'delta', 'reset'].includes(frame.kind) ||
        !Number.isSafeInteger(frame.dropped) || frame.dropped < 0 ||
        !Number.isSafeInteger(frame.evicted) || frame.evicted < 0 ||
        !Array.isArray(frame.logs) || frame.logs.length > LOG_LIMIT || !frame.logs.every(validLog)) {
        throw new Error('invalid_log_frame');
      }
      onFrame(frame);
    } catch (_error) {
      socket.fail('invalid_log_frame');
    }
  }, onState);
  return socket;
}

/** 一次性拉取当前运行核心缓冲的内核日志快照；用于未保持日志页订阅时的诊断导出。 */
export function fetchDiagnosticLogSnapshot(filesDir: string, bootId: string,
  timeoutMs: number = 1500): Promise<LogRecord[]> {
  if (filesDir === '' || bootId.trim() === '') {
    return Promise.resolve([]);
  }
  return new Promise<LogRecord[]>((resolve: (logs: LogRecord[]) => void): void => {
    let settled = false;
    let timer = -1;
    let socket: ControllerSocket | undefined = undefined;
    const finish = (logs: LogRecord[]): void => {
      if (settled) {
        return;
      }
      settled = true;
      if (timer !== -1) {
        clearTimeout(timer);
        timer = -1;
      }
      socket?.stop();
      resolve(logs);
    };
    socket = logStream(bootId, (frame: LogFrame): void => {
      if (frame.kind === 'snapshot' || frame.kind === 'reset') {
        finish(frame.logs.slice());
      }
    }, (state: ControllerSocketState): void => {
      if (state === 'failed' || state === 'closed' || state === 'retrying') {
        finish([]);
      }
    });
    timer = setTimeout((): void => {
      finish([]);
    }, timeoutMs);
    socket.start(filesDir);
  });
}

export async function clearDiagnosticLogs(filesDir: string, bootId: string): Promise<void> {
  if (filesDir === '' || bootId.trim() === '') {
    throw new Error('diagnostics_invalid_request');
  }
  const body: LogClearBody = { expectedBootId: bootId };
  await call(filesDir, http.RequestMethod.POST, '/arkclash/diagnostics/logs/clear', JSON.stringify(body));
}

function logLine(row: LogRecord): string {
  return `${new Date(row.time).toISOString()} [${row.level}] ${row.message}\n`;
}

/** 开启「脱敏」后导出或复制已缓存的内核日志时补做脱敏，避免先前关闭开关期间采集的记录泄露链接、解析域名或地址。 */
export function redactLogRecord(record: LogRecord): LogRecord {
  const copy: LogRecord = {
    id: record.id,
    time: record.time,
    level: record.level,
    message: sanitizeDiagnosticText(record.message, '', Number.MAX_SAFE_INTEGER)
  };
  if (record.event !== undefined) { copy.event = record.event; }
  if (record.tag !== undefined) { copy.tag = record.tag; }
  if (record.reason !== undefined) { copy.reason = sanitizeDiagnosticText(record.reason, '', Number.MAX_SAFE_INTEGER); }
  if (record.target !== undefined) { copy.target = sanitizeDiagnosticText(record.target, '', Number.MAX_SAFE_INTEGER); }
  if (record.source !== undefined) { copy.source = sanitizeDiagnosticText(record.source, '', Number.MAX_SAFE_INTEGER); }
  if (record.rule !== undefined) { copy.rule = sanitizeDiagnosticText(record.rule, '', Number.MAX_SAFE_INTEGER); }
  if (record.proxy !== undefined) { copy.proxy = sanitizeDiagnosticText(record.proxy, '', Number.MAX_SAFE_INTEGER); }
  if (record.detail !== undefined) { copy.detail = sanitizeDiagnosticText(record.detail, '', Number.MAX_SAFE_INTEGER); }
  if (record.appEvent !== undefined) { copy.appEvent = redactAppEvent(record.appEvent); }
  return copy;
}

function formatEventValue(value: EventValue): string {
  return typeof value === 'string' ? value : `${value}`;
}

/** 导出与复制共用的一行文本，字段都是写入时已脱敏的值。 */
export function eventLine(event: AppEvent): string {
  const parts: string[] = [`${new Date(event.t).toISOString()} [${event.lv}] ${event.src}/${event.ev}`];
  if (event.run !== undefined && event.run !== '') { parts.push(`run=${event.run}`); }
  if (event.pid !== undefined) { parts.push(`pid=${event.pid}`); }
  if (event.ms !== undefined) { parts.push(`ms=${event.ms}`); }
  const values = event.kv;
  if (values !== undefined) {
    Object.keys(values).forEach((key: string): void => {
      parts.push(`${key}=${formatEventValue(values[key])}`);
    });
  }
  if (event.msg !== undefined && event.msg !== '') { parts.push(`| ${event.msg}`); }
  return `${parts.join(' ')}\n`;
}

export interface DiagnosticState {
  hostState: string;
  coreReady: boolean;
  forward: string;
  vpnCreated: boolean;
  tunAttached: boolean;
  coreVersion: string;
  captureLogs: boolean;
  logLevel: string;
}

/** 诊断头只含版本、运行状态和计数，不含订阅链接、配置名称或节点信息。 */
export async function diagnosticHeader(context: common.UIAbilityContext, state: DiagnosticState): Promise<string[]> {
  const lines: string[] = ['# ArkClash diagnostics', `exported: ${new Date().toISOString()}`];
  try {
    const bundle = await bundleManager.getBundleInfoForSelf(bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION |
      bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_HAP_MODULE);
    lines.push(`app: ${bundle.versionName} (${bundle.versionCode})`);
    // 对应发布页的哪个安装包：通用或平板/PC，调试签名或自签，应用市场或侧载。
    lines.push(`package: ${isTabletPcBundle(bundle) ? 'tablet-pc' : 'default'} ` +
      `signing=${bundle.appInfo.appProvisionType} distribution=${bundle.appInfo.appDistributionType}`);
  } catch (_error) {
    lines.push('app: unknown');
  }
  lines.push(`os: ${deviceInfo.osFullName} (api ${deviceInfo.sdkApiVersion}) abi=${deviceInfo.abiList}`);
  lines.push(`core: ${state.coreVersion === '' ? 'unknown' : state.coreVersion}`);
  lines.push(`host: ${state.hostState} coreReady=${state.coreReady} forward=${state.forward} ` +
    `vpnCreated=${state.vpnCreated} tunAttached=${state.tunAttached}`);
  try {
    const evidence = await readHostEvidence(context.filesDir);
    lines.push(`processes: others=${evidence.others} instance=${evidence.instance} receipt=${evidence.receipt}`);
  } catch (_error) {
    lines.push('processes: unknown');
  }
  try {
    const list = await readListAsync(context.filesDir);
    lines.push(`profiles: ${list.profiles.length} subscriptions=${list.subscriptions.length} ` +
      `current=${list.current === '' ? 'none' : 'set'}`);
  } catch (_error) {
    lines.push('profiles: unreadable');
  }
  lines.push(`logs: capture=${state.captureLogs} level=${state.logLevel}`);
  return lines;
}

async function writeExport(context: common.UIAbilityContext, fileName: string, chunks: string[]): Promise<boolean> {
  const options = new picker.DocumentSaveOptions();
  options.newFileNames = [fileName];
  const targets = await new picker.DocumentViewPicker(context).save(options);
  if (targets.length === 0) { return false; }
  const file = await fs.open(targets[0], fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
  try {
    try {
      for (const chunk of chunks) {
        const written = await fs.write(file.fd, chunk, { encoding: 'utf-8' });
        if (written !== new util.TextEncoder().encodeInto(chunk).byteLength) { throw new Error('log_export_incomplete'); }
      }
      await fs.fsync(file.fd);
    } finally {
      await fs.close(file);
    }
  } catch (error) {
    try { await fs.unlink(targets[0]); } catch (_cleanup) {}
    throw error as Error;
  }
  return true;
}

function chunkLines(lines: string[]): string[] {
  const chunks: string[] = [];
  for (let start = 0; start < lines.length; start += 64) {
    chunks.push(lines.slice(start, start + 64).join(''));
  }
  return chunks;
}

export async function exportLogs(context: common.UIAbilityContext, records: LogRecord[]): Promise<boolean> {
  const day = new Date().toISOString().slice(0, 10);
  return writeExport(context, `ArkClash-${day}.log`, chunkLines(records.map(logLine)));
}

/** 诊断包：诊断头、落盘运行事件、内核崩溃原文和当前内核日志快照写进同一个文件。 */
export async function exportDiagnostics(context: common.UIAbilityContext, header: string[], events: AppEvent[],
  records: LogRecord[], crashes: CoreCrashReport[]): Promise<boolean> {
  const day = new Date().toISOString().slice(0, 10);
  const lines: string[] = header.map((line: string): string => `${line}\n`);
  lines.push(`\n## events (${events.length})\n`);
  events.forEach((event: AppEvent): void => { lines.push(eventLine(event)); });
  crashes.forEach((crash: CoreCrashReport): void => {
    lines.push(`\n## core crash ${crash.name} (${new Date(crash.t).toISOString()})\n`);
    lines.push(crash.text.endsWith('\n') ? crash.text : `${crash.text}\n`);
  });
  lines.push(`\n## core logs (${records.length})\n`);
  records.forEach((record: LogRecord): void => { lines.push(logLine(record)); });
  return writeExport(context, `ArkClash-diagnostics-${day}.log`, chunkLines(lines));
}
