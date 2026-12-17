import { common } from '@kit.AbilityKit';
import { audio } from '@kit.AudioKit';
import { media } from '@kit.MediaKit';

const SOUND_DIR = 'replay-audio';
const NOTE_COUNT = 10;
const BASS_COUNT = 2;
const BED_COUNT = 4;
const TICK_COUNT = 3;
const PING_COUNT = 6;
// 等待 SoundPool 解码完成的上限，避免异常音频设备拖住开场播放。
const LOAD_WAIT_TIMEOUT_MS = 2000;

function soundNames(): string[] {
  // 开场最先用到的和弦、首音与低音排在前面，优先进入解码队列。
  const names: string[] = ['bed_0', 'note_0', 'bass_0', 'note_1', 'bass_1', 'blip'];
  for (let i = 2; i < NOTE_COUNT; i++) {
    names.push(`note_${i}`);
  }
  for (let i = 1; i < BED_COUNT; i++) {
    names.push(`bed_${i}`);
  }
  names.push('riser', 'finale', 'rustle');
  for (let i = 0; i < TICK_COUNT; i++) {
    names.push(`tick_${i}`);
  }
  for (let i = 0; i < PING_COUNT; i++) {
    names.push(`ping_${i}`);
  }
  return names;
}

/**
 * 贡献回顾的声音：预渲染的短音频（scripts/tools/gen-replay-audio.py 生成），用 SoundPool 低延迟播放。
 * 默认静音，用户点开喇叭才 prepare；用混音类用途，不打断正在播放的音乐。
 */
export class ReplaySound {
  private pool: media.SoundPool | undefined = undefined;
  private ids: Map<string, number> = new Map<string, number>();
  private loaded: Set<number> = new Set<number>();
  private rustleStream: number = -1;
  private rustleVolume: number = 0;
  private preparePromise: Promise<boolean> | undefined = undefined;
  private generation: number = 0;
  private onLoadProgress: (() => void) | undefined = undefined;

  isReady(): boolean {
    return this.pool !== undefined && this.loaded.size > 0;
  }

  prepare(context: common.Context): Promise<boolean> {
    if (this.preparePromise !== undefined) {
      return this.preparePromise;
    }
    if (this.pool !== undefined && this.loaded.size >= this.ids.size && this.ids.size > 0) {
      return Promise.resolve(true);
    }
    const gen = ++this.generation;
    const task = this.doPrepare(context, gen).finally((): void => {
      if (this.preparePromise === task) {
        this.preparePromise = undefined;
      }
    });
    this.preparePromise = task;
    return task;
  }

  private async doPrepare(context: common.Context, gen: number): Promise<boolean> {
    try {
      let pool = this.pool;
      if (pool === undefined) {
        const info: audio.AudioRendererInfo = { usage: audio.StreamUsage.STREAM_USAGE_AUDIOBOOK, rendererFlags: 0 };
        const created = await media.createSoundPool(16, info);
        if (gen !== this.generation) {
          created.release().catch((): void => {});
          return false;
        }
        created.on('loadComplete', (soundId: number): void => {
          this.loaded.add(soundId);
          this.onLoadProgress?.();
        });
        created.on('error', (): void => {
          this.onLoadProgress?.();
        });
        this.pool = created;
        pool = created;
      }
      const names = soundNames();
      const loadTasks: Array<Promise<void>> = names.map(async (name: string): Promise<void> => {
        if (this.ids.has(name) || gen !== this.generation || pool === undefined) {
          return;
        }
        const path = `${SOUND_DIR}/${name}.ogg`;
        let opened = false;
        try {
          const fd = await context.resourceManager.getRawFd(path);
          opened = true;
          if (gen !== this.generation) {
            return;
          }
          const id = await pool.load(fd.fd, fd.offset, fd.length);
          if (gen === this.generation) {
            this.ids.set(name, id);
          }
        } catch (_e) {
          // 个别文件读不到就缺这一个声音，不影响其余
        } finally {
          if (opened) {
            context.resourceManager.closeRawFd(path).catch((): void => {});
          }
        }
      });
      await Promise.all(loadTasks);
      if (gen !== this.generation) {
        return false;
      }
      await this.waitForDecode(gen);
      return gen === this.generation && this.pool !== undefined;
    } catch (_e) {
      if (gen === this.generation) {
        this.pool = undefined;
      }
      return false;
    }
  }

  private waitForDecode(gen: number): Promise<void> {
    if (this.ids.size === 0 || this.loaded.size >= this.ids.size) {
      return Promise.resolve();
    }
    return new Promise<void>((resolve: () => void): void => {
      let done = false;
      let timer: number = -1;
      const finish = (): void => {
        if (done) {
          return;
        }
        done = true;
        if (timer >= 0) {
          clearTimeout(timer);
          timer = -1;
        }
        if (this.onLoadProgress === check) {
          this.onLoadProgress = undefined;
        }
        resolve();
      };
      const check = (): void => {
        if (gen !== this.generation || this.loaded.size >= this.ids.size) {
          finish();
        }
      };
      this.onLoadProgress = check;
      timer = setTimeout(finish, LOAD_WAIT_TIMEOUT_MS);
      check();
    });
  }

  private play(name: string, volume: number, pan: number): boolean {
    const id = this.ids.get(name);
    if (this.pool === undefined || id === undefined || !this.loaded.has(id)) {
      return false;
    }
    const left = volume * (pan > 0 ? 1 - pan : 1);
    const right = volume * (pan < 0 ? 1 + pan : 1);
    this.pool.play(id, {
      loop: 0,
      rate: audio.AudioRendererRate.RENDER_RATE_NORMAL,
      leftVolume: left,
      rightVolume: right,
      priority: 0
    }).catch((): void => {});
    return true;
  }

  // 每位贡献者登场一个音，按到达顺序在五声音阶里一路上行；大户再叠一个低音。
  arrive(order: number, pan: number, major: boolean): void {
    this.play(`note_${order % NOTE_COUNT}`, major ? 0.75 : 0.55, pan);
    if (major) {
      this.play(`bass_${order % BASS_COUNT}`, 0.7, 0);
    }
  }

  assemble(): void {
    this.play('riser', 0.8, 0);
  }

  // 方块每落 5 块响一声细玻璃
  land(count: number): void {
    if (count % 5 === 0) {
      this.play(`tick_${Math.floor(count / 5) % TICK_COUNT}`, 0.35, Math.sin(count * 2.3));
    }
  }

  finish(): void {
    this.play('finale', 0.9, 0);
  }

  bed(slot: number): boolean {
    return this.play(`bed_${slot % BED_COUNT}`, 0.6, 0);
  }

  ping(index: number, pan: number, major: boolean): void {
    this.play(`ping_${index % PING_COUNT}`, 0.8, pan);
    if (major) {
      this.play('bass_0', 0.6, 0);
    }
  }

  scrubTick(order: number, pan: number): void {
    this.play(`note_${order % NOTE_COUNT}`, 0.25, pan);
  }

  blip(): void {
    this.play('blip', 0.6, 0);
  }

  // 手指划过图标的沙沙声：一直开着循环，音量跟手速走，停手即静。
  setRustle(level: number): void {
    const pool = this.pool;
    const id = this.ids.get('rustle');
    if (pool === undefined || id === undefined || !this.loaded.has(id)) {
      return;
    }
    const volume = Math.round(level * 0.5 * 20) / 20;
    if (this.rustleStream < 0) {
      if (volume <= 0) {
        return;
      }
      this.rustleStream = -2;
      pool.play(id, {
        loop: -1,
        rate: audio.AudioRendererRate.RENDER_RATE_NORMAL,
        leftVolume: volume,
        rightVolume: volume,
        priority: 0
      }).then((stream: number): void => {
        this.rustleStream = stream;
        this.rustleVolume = volume;
      }).catch((): void => {
        this.rustleStream = -1;
      });
      return;
    }
    if (this.rustleStream >= 0 && volume !== this.rustleVolume) {
      this.rustleVolume = volume;
      pool.setVolume(this.rustleStream, volume, volume).catch((): void => {});
    }
  }

  hush(): void {
    this.stopRustle();
  }

  private stopRustle(): void {
    if (this.pool !== undefined && this.rustleStream >= 0) {
      this.pool.stop(this.rustleStream).catch((): void => {});
    }
    this.rustleStream = -1;
    this.rustleVolume = 0;
  }

  release(): void {
    ++this.generation;
    const progress = this.onLoadProgress;
    this.onLoadProgress = undefined;
    progress?.();
    this.preparePromise = undefined;
    this.stopRustle();
    const pool = this.pool;
    this.pool = undefined;
    this.ids.clear();
    this.loaded.clear();
    if (pool !== undefined) {
      pool.off('loadComplete');
      pool.off('error');
      pool.release().catch((): void => {});
    }
  }
}
