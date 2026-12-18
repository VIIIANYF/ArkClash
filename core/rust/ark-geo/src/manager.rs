use std::fs;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime};

use ark_ctrl::Utf8Bytes;
use mahoro_core::{config::RawConfig, tunnel::Tunnel};
use parking_lot::Mutex;
use serde::Serialize;
use tokio::sync::{Notify, watch};
use tokio::task::spawn_blocking;
use tokio::time::Instant;
use tokio_stream::{Stream, StreamExt, wrappers::WatchStream};
use tokio_util::{sync::CancellationToken, task::TaskTracker};

use crate::disk::{clean_temps, millis, write_metadata};
use crate::download::{self, Contents, Download};
use crate::{
    Error, Metadata, Outcome, Phase, ResourceId, ResourceStatus, Settings, SettingsRequest,
    Snapshot, read_metadata, read_settings, resource_path,
};

/// 核心在状态锁内调用一次，只有 Updated 需要推进运行快照代次。校验和网络不进入该锁。
pub type Swap<'a> = Box<dyn FnOnce() -> Result<Outcome, Error> + 'a>;
type Committer = dyn Fn(Swap<'_>) -> Result<Outcome, Error> + Send + Sync;

pub struct Manager {
    shared: Arc<Shared>,
}

struct Shared {
    home: PathBuf,
    state: Mutex<State>,
    latest: watch::Receiver<Arc<Snapshot>>,
    wake: Notify,
    tasks: TaskTracker,
    commit: Box<Committer>,
    started: Instant,
    epoch: u64,
}

struct State {
    settings: Settings,
    runtime: Arc<Runtime>,
    entries: [Entry; 4],
    sequence: u64,
    tx: Option<watch::Sender<Arc<Snapshot>>>,
}

pub(super) struct Runtime {
    pub tunnel: Arc<Tunnel>,
    pub raw: Arc<RawConfig>,
}

impl Runtime {
    fn new(tunnel: Arc<Tunnel>, raw: Arc<RawConfig>) -> Result<Arc<Self>, Error> {
        tunnel.geo_runtime().ok_or(Error::Canceled)?;
        Ok(Arc::new(Self { tunnel, raw }))
    }
}

struct Entry {
    item: ResourceStatus,
    path_ok: bool,
    metadata: Metadata,
    metadata_ok: bool,
    job: Option<Job>,
}

struct Job {
    automatic: bool,
    cancel: CancellationToken,
}

impl Entry {
    fn load(home: &Path, id: ResourceId) -> Self {
        let path = resource_path(home, id).ok();
        let mut item = ResourceStatus {
            id,
            file_name: path
                .as_deref()
                .and_then(Path::file_name)
                .and_then(|n| n.to_str())
                .unwrap_or(id.names()[0])
                .to_owned(),
            exists: false,
            managed: false,
            size: 0,
            modified_at: 0,
            phase: Phase::Idle,
            operation_id: String::new(),
            outcome: Outcome::None,
            error: String::new(),
            received_bytes: 0,
            total_bytes: 0,
        };
        if let Some(file) = &path {
            match fs::symlink_metadata(file) {
                Ok(info) if info.is_file() => {
                    item.exists = true;
                    item.size = info.len();
                    item.modified_at = info.modified().map(millis).unwrap_or_default();
                }
                Err(err) if err.kind() == ErrorKind::NotFound => (),
                _ => item.error = Error::Io.to_string(),
            }
        } else {
            item.error = Error::Io.to_string();
        }
        let meta = read_metadata(home, id);
        match &meta {
            Ok(meta) => {
                item.managed = meta.managed;
                if item.exists && meta.managed {
                    item.modified_at = item.modified_at.max(meta.last_updated_at);
                }
            }
            Err(err) => item.error = err.to_string(),
        }
        Self {
            item,
            path_ok: path.is_some(),
            metadata_ok: meta.is_ok(),
            metadata: meta.unwrap_or_default(),
            job: None,
        }
    }

    fn finish(&mut self, result: Result<Outcome, Error>) {
        self.job = None;
        self.item.phase = Phase::Idle;
        self.item.outcome = match result {
            Ok(outcome) => outcome,
            Err(Error::Canceled) => Outcome::Canceled,
            Err(_) => Outcome::Failed,
        };
        self.item.error = result.err().map(|err| err.to_string()).unwrap_or_default();
    }
}

impl Manager {
    pub async fn new(
        home: &Path,
        boot_id: &str,
        settings: Settings,
        tunnel: Arc<Tunnel>,
        raw: Arc<RawConfig>,
    ) -> Result<Self, Error> {
        Self::with_committer(home, boot_id, settings, tunnel, raw, |swap| swap()).await
    }

    /// commit 在阻塞线程、未持有管理器锁时运行；引擎若持有管理器，应通过弱引用回调。
    pub async fn with_committer(
        home: &Path,
        boot_id: &str,
        settings: Settings,
        tunnel: Arc<Tunnel>,
        raw: Arc<RawConfig>,
        commit: impl Fn(Swap<'_>) -> Result<Outcome, Error> + Send + Sync + 'static,
    ) -> Result<Self, Error> {
        settings.validate()?;
        let runtime = Runtime::new(tunnel, raw)?;
        let home = home.to_owned();
        let (home, entries) = spawn_blocking(move || {
            clean_temps(&home);
            let entries = ResourceId::ALL.map(|id| Entry::load(&home, id));
            (home, entries)
        })
        .await
        .map_err(|_| Error::Io)?;
        let (tx, latest) = watch::channel(Arc::new(Snapshot {
            boot_id: boot_id.to_owned(),
            revision: 1,
            settings_revision: settings.revision.clone(),
            items: entries.each_ref().map(|entry| entry.item.clone()),
        }));
        let shared = Arc::new(Shared {
            home,
            state: Mutex::new(State {
                settings,
                runtime,
                entries,
                sequence: 0,
                tx: Some(tx),
            }),
            latest,
            wake: Notify::new(),
            tasks: TaskTracker::new(),
            commit: Box::new(commit),
            started: Instant::now(),
            epoch: millis(SystemTime::now()),
        });
        shared.tasks.spawn(shared.clone().schedule());
        Ok(Self { shared })
    }

    pub fn home(&self) -> &Path {
        &self.shared.home
    }

    pub fn snapshot(&self) -> Arc<Snapshot> {
        self.shared.latest.borrow().clone()
    }

    pub fn current(&self) -> Result<Arc<Snapshot>, Error> {
        if self.shared.tasks.is_closed() {
            return Err(Error::Canceled);
        }
        Ok(self.snapshot())
    }

    /// 登记与初始值共用 watch；慢连接只取下一次拉取时的最新完整快照。
    pub fn subscribe(&self) -> Result<WatchStream<Arc<Snapshot>>, Error> {
        let state = self.shared.state.lock();
        let tx = state.tx.as_ref().ok_or(Error::Canceled)?;
        Ok(WatchStream::new(tx.subscribe()))
    }

    /// 与 ark_ctrl::SocketSessions::serve 配对。页面退订不取消下载。
    pub fn events(&self) -> Result<impl Stream<Item = Utf8Bytes> + Send + use<>, Error> {
        #[derive(Serialize)]
        struct Event<'a> {
            r#type: &'static str,
            snapshot: &'a Snapshot,
        }
        Ok(self.subscribe()?.map(|snapshot| {
            serde_json::to_string(&Event {
                r#type: "geo",
                snapshot: &snapshot,
            })
            .expect("Geo 快照只包含 JSON 标量和数组")
            .into()
        }))
    }

    pub fn enqueue(
        &self,
        expected_boot_id: &str,
        ids: &[ResourceId],
    ) -> Result<Arc<Snapshot>, Error> {
        if expected_boot_id.is_empty() || !(1..=4).contains(&ids.len()) {
            return Err(Error::InvalidSettings);
        }
        let mut state = self.shared.state.lock();
        self.shared.check_boot(expected_boot_id)?;
        let mut changed = false;
        for &id in ids {
            changed |= self.shared.start(&mut state, id, false);
        }
        if changed {
            self.shared.publish(&state);
            self.shared.wake.notify_one();
        }
        Ok(self.snapshot())
    }

    /// 只取消同一操作号的任务，避免迟到的取消误伤下一次下载。
    pub fn cancel(&self, id: ResourceId, operation_id: &str) -> bool {
        let state = self.shared.state.lock();
        let entry = &state.entries[id as usize];
        if let Some(job) = &entry.job
            && entry.item.operation_id == operation_id
        {
            job.cancel.cancel();
            return true;
        }
        false
    }

    /// 由引擎在配置提交边界调用；先读 UI 已提交的版本，成功后同时交回引擎更新当前配置。
    pub fn apply_saved_settings(
        &self,
        request: &SettingsRequest,
    ) -> Result<(Settings, Arc<Snapshot>), Error> {
        if request.expected_boot_id.is_empty() || request.revision.is_empty() {
            return Err(Error::InvalidSettings);
        }
        self.shared.check_boot(&request.expected_boot_id)?;
        let settings = read_settings(self.home())?;
        if settings.revision != request.revision {
            return Err(Error::StaleRevision);
        }
        let snapshot = self.apply_settings(settings.clone())?;
        Ok((settings, snapshot))
    }

    pub fn apply_settings(&self, settings: Settings) -> Result<Arc<Snapshot>, Error> {
        settings.validate()?;
        let mut state = self.shared.state.lock();
        if state.tx.is_none() {
            return Err(Error::Canceled);
        }
        for entry in &state.entries {
            let id = entry.item.id;
            if let Some(job) = &entry.job
                && (settings.source(id) != state.settings.source(id)
                    || job.automatic && !settings.auto_update)
            {
                job.cancel.cancel();
            }
        }
        state.settings = settings;
        self.shared.publish(&state);
        self.shared.wake.notify_one();
        Ok(self.snapshot())
    }

    /// 热切换在核心锁内换入同代的隧道与证书；旧候选即便已经校验完成也不能跨代提交。
    pub fn replace_runtime(&self, tunnel: Arc<Tunnel>, raw: Arc<RawConfig>) -> Result<(), Error> {
        let runtime = Runtime::new(tunnel, raw)?;
        let mut state = self.shared.state.lock();
        if state.tx.is_none() {
            return Err(Error::Canceled);
        }
        for entry in &state.entries {
            if let Some(job) = &entry.job {
                job.cancel.cancel();
            }
        }
        state.runtime = runtime;
        Ok(())
    }

    /// 停止接收任务、退休所有连接。引擎释放核心锁后再 wait，不能带锁等待提交回调。
    pub fn close(&self) {
        let mut state = self.shared.state.lock();
        if state.tx.is_none() {
            return;
        }
        self.shared.tasks.close();
        for entry in &mut state.entries {
            if let Some(job) = &entry.job {
                job.cancel.cancel();
                entry.finish(Err(Error::Canceled));
            }
        }
        self.shared.publish(&state);
        state.tx = None;
        self.shared.wake.notify_one();
    }

    pub async fn wait(&self) {
        self.shared.tasks.wait().await;
    }
}

impl Drop for Manager {
    fn drop(&mut self) {
        self.close();
    }
}

impl Shared {
    fn check_boot(&self, boot: &str) -> Result<(), Error> {
        if self.tasks.is_closed() {
            return Err(Error::Canceled);
        }
        if self.latest.borrow().boot_id != boot {
            return Err(Error::StaleBoot);
        }
        Ok(())
    }

    fn publish(&self, state: &State) {
        if let Some(tx) = &state.tx {
            tx.send_modify(|snapshot| {
                let snapshot = Arc::make_mut(snapshot);
                snapshot.revision += 1;
                snapshot
                    .settings_revision
                    .clone_from(&state.settings.revision);
                for (item, entry) in snapshot.items.iter_mut().zip(&state.entries) {
                    item.clone_from(&entry.item);
                }
            });
        }
    }

    fn now(&self) -> u64 {
        self.epoch + self.started.elapsed().as_millis() as u64
    }

    async fn schedule(self: Arc<Self>) {
        loop {
            let delay = {
                let mut state = self.state.lock();
                if state.tx.is_none() {
                    return;
                }
                state
                    .settings
                    .auto_update
                    .then(|| self.schedule_due(&mut state))
                    .flatten()
            };
            if let Some(delay) = delay {
                tokio::select! {
                    _ = tokio::time::sleep(delay) => (),
                    _ = self.wake.notified() => (),
                }
            } else {
                self.wake.notified().await;
            }
        }
    }

    // 全部资源只用一个定时器；失败和相同内容同样从本次尝试开始退避。
    fn schedule_due(self: &Arc<Self>, state: &mut State) -> Option<Duration> {
        let now = self.now();
        let mut next = None;
        let mut changed = false;
        let interval = u64::from(state.settings.interval_hours) * 3_600_000;
        for id in ResourceId::ALL {
            let entry = &state.entries[id as usize];
            if entry.job.is_some() || !entry.metadata_ok || !entry.path_ok {
                continue;
            }
            let base = entry.item.modified_at.max(entry.metadata.last_attempt_at);
            let due = (base + interval).max(self.epoch + 10_000);
            if due <= now {
                changed |= self.start(state, id, true);
            } else {
                next = Some(next.map_or(due, |previous: u64| previous.min(due)));
            }
        }
        if changed {
            self.publish(state);
        }
        next.map(|due| Duration::from_millis(due - now))
    }

    fn start(self: &Arc<Self>, state: &mut State, id: ResourceId, automatic: bool) -> bool {
        let entry = &mut state.entries[id as usize];
        if let Some(job) = &mut entry.job {
            // 手动接管后，关闭自动更新不应中断这次请求。
            job.automatic &= automatic;
            return false;
        }
        state.sequence += 1;
        let item = &mut entry.item;
        item.phase = Phase::Updating;
        item.operation_id = format!("{}-{:x}", self.latest.borrow().boot_id, state.sequence);
        item.outcome = Outcome::None;
        item.error.clear();
        item.received_bytes = 0;
        item.total_bytes = 0;
        let cancel = CancellationToken::new();
        entry.job = Some(Job {
            automatic,
            cancel: cancel.clone(),
        });
        entry.metadata.last_attempt_at = self.now();
        let task = Attempt {
            manager: self.clone(),
            id,
            runtime: state.runtime.clone(),
            source: state.settings.source(id).to_owned(),
            meta: entry.metadata.clone(),
            cancel,
            deadline: Instant::now() + Duration::from_secs(600),
        };
        self.tasks.spawn(task.run());
        true
    }
}

pub(super) struct Attempt {
    manager: Arc<Shared>,
    pub id: ResourceId,
    pub runtime: Arc<Runtime>,
    pub source: String,
    pub meta: Metadata,
    pub cancel: CancellationToken,
    pub deadline: Instant,
}

impl Attempt {
    pub fn check(&self) -> Result<(), Error> {
        if self.cancel.is_cancelled() {
            return Err(Error::Canceled);
        }
        if Instant::now() >= self.deadline {
            return Err(Error::Timeout);
        }
        Ok(())
    }

    pub fn progress(&self, received: usize, total: usize) {
        let mut state = self.manager.state.lock();
        if self.cancel.is_cancelled() {
            return;
        }
        let item = &mut state.entries[self.id as usize].item;
        if item.received_bytes != received as u64 || item.total_bytes != total as u64 {
            item.received_bytes = received as u64;
            item.total_bytes = total as u64;
            self.manager.publish(&state);
        }
    }

    async fn run(self) {
        let task = Arc::new(self);
        if let Err(err) = task.update().await {
            let mut state = task.manager.state.lock();
            if state.tx.is_some() {
                let entry = &mut state.entries[task.id as usize];
                entry.finish(Err(task.check().err().unwrap_or(err)));
                task.manager.publish(&state);
            }
        }
        task.manager.wake.notify_one();
    }

    async fn update(self: &Arc<Self>) -> Result<(), Error> {
        let task = self.clone();
        let path = spawn_blocking(move || {
            task.check()?;
            let path = resource_path(&task.manager.home, task.id)?;
            write_metadata(&task.manager.home, task.id, &task.meta)?;
            Ok::<_, Error>(path)
        })
        .await
        .map_err(|_| Error::Io)??;
        {
            let mut state = self.manager.state.lock();
            self.check()?;
            let entry = &mut state.entries[self.id as usize];
            entry.metadata_ok = true;
            entry.path_ok = true;
            if let Some(name) = path.file_name().and_then(|n| n.to_str()) {
                name.clone_into(&mut entry.item.file_name);
            }
        }
        let download = download::fetch(self, path).await?;
        self.check()?;
        let task = self.clone();
        spawn_blocking(move || (task.manager.commit)(Box::new(|| task.install(download))))
            .await
            .map_err(|_| Error::Io)??;
        Ok(())
    }

    fn install(&self, download: Download) -> Result<Outcome, Error> {
        let mut state = self.manager.state.lock();
        self.check()?;
        let geo = state.runtime.tunnel.geo_runtime().ok_or(Error::Canceled)?;
        download.contents.check_local()?;
        let now = self.manager.now();
        let mut meta = self.meta.clone();
        meta.managed = true;
        meta.last_updated_at = now;
        meta.sha256 = download.sha256;
        if !download.etag.is_empty()
            || self.meta.sha256 != meta.sha256
            || self.meta.etag_url != self.source
        {
            meta.etag = download.etag;
            meta.etag_url = if meta.etag.is_empty() {
                String::new()
            } else {
                self.source.clone()
            };
        }
        // 先持久化接管标志，防止安装后崩溃导致下次包升级覆盖用户数据。
        write_metadata(&self.manager.home, self.id, &meta)?;
        let outcome = match download.contents {
            Contents::Updated(candidate) => {
                if geo.install(candidate).is_err() {
                    write_metadata(&self.manager.home, self.id, &self.meta)?;
                    return Err(Error::Io);
                }
                Outcome::Updated
            }
            Contents::Unchanged { .. } => Outcome::Unchanged,
        };
        let entry = &mut state.entries[self.id as usize];
        entry.metadata = meta;
        entry.item.managed = true;
        entry.item.exists = true;
        entry.item.size = download.size;
        entry.item.modified_at = if outcome == Outcome::Updated {
            now
        } else {
            now.max(entry.item.modified_at)
        };
        entry.finish(Ok(outcome));
        self.manager.publish(&state);
        Ok(outcome)
    }
}
