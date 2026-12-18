#![forbid(unsafe_code)]

mod apps;
mod history;
mod ledger;
mod wire;

pub use wire::{
    AppUsage, BreakdownQuery, BreakdownResponse, DayBreakdown, Document, FILE_NAME, Hour,
    HourBreakdown, NamedUsage, UsageFrame,
};

use std::{
    fs::File,
    io::{self, BufReader, BufWriter, Read, Write},
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use ark_ctrl::{ApiError, Commands, Utf8Bytes};
use futures_util::{Stream, stream};
use http::StatusCode;
use mahoro_core::stats::{ConnectionManager, ConnectionObserver};
use tempfile::NamedTempFile;
use tokio::{
    sync::{Notify, watch},
    task::spawn_blocking,
    time::{Instant, MissedTickBehavior, interval, interval_at},
};
use tokio_util::sync::CancellationToken;

use crate::{history::History, ledger::Ledger};

const FLUSH_INTERVAL: Duration = Duration::from_secs(60);
const STREAM_INTERVAL: Duration = Duration::from_secs(2);
const MAX_DOCUMENT_BYTES: u64 = 64 << 20;

fn current_hour() -> i64 {
    (SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
        / 3600) as i64
}

fn not_ready() -> ApiError {
    ApiError::new(StatusCode::SERVICE_UNAVAILABLE, "usage_not_ready")
}

fn load(path: &Path, hour: i64) -> (History, bool) {
    // 数据仅供展示；丢失、损坏或版本不兼容都不能挡住启动。
    let doc = File::open(path).ok().and_then(|file| {
        if file.metadata().ok()?.len() > MAX_DOCUMENT_BYTES {
            return None;
        }
        serde_json::from_reader(BufReader::new(file.take(MAX_DOCUMENT_BYTES))).ok()
    });
    History::restore(doc.unwrap_or_default(), hour)
}

fn write(path: &Path, history: History) -> io::Result<()> {
    let document = history.document();
    let mut temp = NamedTempFile::new_in(path.parent().unwrap())?;
    {
        let mut writer = BufWriter::new(temp.as_file_mut());
        serde_json::to_writer(&mut writer, &document)?;
        writer.flush()?;
    }
    temp.persist(path).map_err(|error| error.error)?;
    Ok(())
}

struct Session {
    manager: Arc<ConnectionManager>,
    ledger: Mutex<Ledger>,
    rescan: AtomicBool,
    hour: Arc<dyn Fn() -> i64 + Send + Sync>,
    cancel: CancellationToken,
    flush: Notify,
}

impl Session {
    fn sample(&self, ledger: &mut Ledger) {
        ledger.sample(
            &self.manager,
            (self.hour)(),
            self.rescan.swap(false, Ordering::AcqRel),
        );
    }

    fn read<T>(&self, f: impl FnOnce(&History) -> T) -> Result<T, ApiError> {
        let mut ledger = self.ledger.lock().unwrap();
        if self.cancel.is_cancelled() {
            return Err(not_ready());
        }
        self.sample(&mut ledger);
        Ok(f(&ledger.history))
    }

    fn retire(&self) {
        let mut ledger = self.ledger.lock().unwrap();
        if !self.cancel.is_cancelled() {
            // 在当前 boot 结束前截断读数，不能让异步收尾采到下一轮的流量。
            self.cancel.cancel();
            ledger.disable_lookups();
            self.sample(&mut ledger);
        }
    }

    async fn save(&self, path: &Path) -> io::Result<()> {
        let history = {
            let mut ledger = self.ledger.lock().unwrap();
            if !self.cancel.is_cancelled() {
                self.sample(&mut ledger);
            }
            if !std::mem::take(&mut ledger.dirty) {
                return Ok(());
            }
            ledger.history.clone()
        };
        let path = path.to_owned();
        let result = spawn_blocking(move || write(&path, history))
            .await
            .map_err(io::Error::other)
            .and_then(|result| result);
        if result.is_err() {
            self.ledger.lock().unwrap().dirty = true;
        }
        result
    }

    async fn persist(&self, path: PathBuf, first_tick: Instant) -> io::Result<()> {
        let mut ticks = interval_at(first_tick, FLUSH_INTERVAL);
        ticks.set_missed_tick_behavior(MissedTickBehavior::Skip);
        loop {
            tokio::select! {
                biased;
                _ = self.cancel.cancelled() => break,
                _ = self.flush.notified() => (),
                _ = ticks.tick() => (),
            }
            // 临时写入失败保留脏标记；只在下一次采样、断开或停止时再试。
            let _ = self.save(&path).await;
        }
        self.save(&path).await
    }
}

/// 一个 boot 共用一个记录器；热切换和普通断开都不更换它。
pub struct Recorder {
    session: Arc<Session>,
    done: watch::Receiver<Option<Result<(), io::ErrorKind>>>,
}

impl Recorder {
    /// `authorized` 必须来自 VPN 进程的实际授权检查。启动后由引擎把 observer 接入
    /// 对应管理器的统一分发，避免覆盖诊断观察者。上一个 boot 必须已等待 stop 完成。
    pub async fn start(
        home: impl AsRef<Path>,
        manager: Arc<ConnectionManager>,
        authorized: bool,
        commands: Arc<Commands>,
    ) -> io::Result<Self> {
        Self::start_with_clock(
            home.as_ref().join(FILE_NAME),
            manager,
            authorized,
            commands,
            Arc::new(current_hour),
        )
        .await
    }

    async fn start_with_clock(
        path: PathBuf,
        manager: Arc<ConnectionManager>,
        authorized: bool,
        commands: Arc<Commands>,
        hour: Arc<dyn Fn() -> i64 + Send + Sync>,
    ) -> io::Result<Self> {
        let now = hour();
        let (path, history, dirty) = spawn_blocking(move || {
            let (history, dirty) = load(&path, now);
            (path, history, dirty)
        })
        .await
        .map_err(io::Error::other)?;
        let (queue, receiver) = if authorized && commands.has_dispatcher() {
            let (tx, rx) = apps::queue();
            (Some(tx), Some(rx))
        } else {
            (None, None)
        };
        let session = Arc::new(Session {
            ledger: Mutex::new(Ledger::new(history, dirty, &manager, queue)),
            manager,
            rescan: AtomicBool::new(true),
            hour,
            cancel: CancellationToken::new(),
            flush: Notify::new(),
        });
        let (finished, done) = watch::channel(None);
        let worker = Arc::clone(&session);
        let first_tick = Instant::now() + FLUSH_INTERVAL;
        tokio::spawn(async move {
            let attribution = async {
                if let Some(rx) = receiver {
                    apps::run(&worker, commands, rx).await;
                }
            };
            let (result, ()) = tokio::join!(worker.persist(path, first_tick), attribution);
            finished.send_replace(Some(result.map_err(|error| error.kind())));
        });
        if dirty {
            session.flush.notify_one();
        }
        Ok(Self { session, done })
    }

    pub fn observer(&self) -> Arc<dyn ConnectionObserver> {
        Arc::new(ledger::Observer(Arc::downgrade(&self.session)))
    }

    /// 普通断开立即请求一次合并写盘，不在引擎锁内等待 I/O。
    pub fn flush(&self) {
        self.session.flush.notify_one();
    }

    /// 关闭转发、移除观察者后调用。立即冻结采样，释放引擎锁后等待归因退出与最终写盘。
    pub fn stop(&self) -> impl Future<Output = io::Result<()>> + Send + 'static {
        self.session.retire();
        let mut done = self.done.clone();
        async move {
            let result = *done
                .wait_for(Option::is_some)
                .await
                .map_err(|_| io::Error::other("usage worker stopped"))?;
            result.unwrap().map_err(io::Error::from)
        }
    }

    pub fn snapshot(&self) -> Result<UsageFrame, ApiError> {
        self.session.read(History::frame)
    }

    pub fn breakdown(&self, query: BreakdownQuery) -> Result<BreakdownResponse, ApiError> {
        let query = query.validated()?;
        let history = self.session.read(History::clone)?;
        Ok(history.query(query))
    }

    /// 交给 `ark_ctrl::SocketSessions::serve`。慢读端只取最新值；无订阅时没有两秒采样任务。
    pub fn frames(&self) -> Result<impl Stream<Item = Utf8Bytes> + Send + 'static, ApiError> {
        if self.session.cancel.is_cancelled() {
            return Err(not_ready());
        }
        let mut ticks = interval(STREAM_INTERVAL);
        ticks.set_missed_tick_behavior(MissedTickBehavior::Skip);
        let state = (Arc::clone(&self.session), ticks, None);
        Ok(stream::unfold(
            state,
            |(session, mut ticks, mut last)| async move {
                loop {
                    tokio::select! {
                        biased;
                        _ = session.cancel.cancelled() => return None,
                        _ = ticks.tick() => (),
                    }
                    let frame = session
                        .read(|history| {
                            let stamp = history.stamp();
                            if last == Some(stamp) {
                                return None;
                            }
                            last = Some(stamp);
                            Some(history.frame())
                        })
                        .ok()?;
                    if let Some(frame) = frame {
                        let text = serde_json::to_string(&frame).ok()?;
                        return Some((Utf8Bytes::from(text), (session, ticks, last)));
                    }
                }
            },
        ))
    }
}

impl Drop for Recorder {
    fn drop(&mut self) {
        self.session.retire();
    }
}

#[cfg(test)]
mod tests;
