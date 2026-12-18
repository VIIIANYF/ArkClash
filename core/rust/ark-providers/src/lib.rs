//! 绑定一个已激活的 Mahoro 隧道。手动操作、订阅和快照随配置退休；推送连接只随 boot 退休。

#![forbid(unsafe_code)]

mod candidate;
mod model;
mod operation;

pub use model::*;

use std::sync::{Arc, Mutex, Weak};

use ark_ctrl::{ApiError, SocketSessions, SocketUpgrade, Utf8Bytes};
use axum::{extract::Request, response::Response};
use futures_util::{Stream, StreamExt, stream};
use mahoro_core::tunnel::Tunnel;
use tokio::sync::{Semaphore, watch};
use tokio_util::{sync::CancellationToken, task::TaskTracker};

const CONCURRENCY: usize = 4;

type Shared = Arc<Mutex<State>>;

struct Generation {
    id: Identity,
    tunnel: Arc<Tunnel>,
    stop: CancellationToken,
    tasks: TaskTracker,
    slots: Semaphore,
}

struct State {
    epoch: u64,
    boot_id: String,
    active: Option<Arc<Generation>>,
    draining: Option<TaskTracker>,
    items: Vec<Arc<Item>>,
    revision: u64,
    latest: watch::Sender<Option<Arc<Snapshot>>>,
    boot_stop: CancellationToken,
}

impl State {
    fn publish(&mut self) -> Arc<Snapshot> {
        let id = &self.active.as_ref().unwrap().id;
        self.revision += 1;
        let snapshot = Arc::new(Snapshot {
            boot_id: id.boot_id.clone(),
            config_revision: id.config_revision,
            profile: id.profile.clone(),
            revision: self.revision,
            items: self.items.clone(),
            frame: Default::default(),
        });
        self.latest.send_replace(Some(snapshot.clone()));
        snapshot
    }

    fn snapshot(&mut self) -> Result<Arc<Snapshot>, Error> {
        let generation = self.active.as_ref().ok_or(Error::Unavailable)?;
        let mut changed = false;
        for item in &mut self.items {
            changed |= Item::refresh(item, &generation.tunnel);
        }
        if changed {
            Ok(self.publish())
        } else {
            self.latest.borrow().clone().ok_or(Error::Unavailable)
        }
    }

    fn end_boot(&mut self) {
        self.boot_stop.cancel();
        self.boot_stop = CancellationToken::new();
        self.latest = watch::Sender::new(None);
        self.boot_id.clear();
    }

    fn retire(&mut self, close: bool) -> (u64, Option<TaskTracker>) {
        self.epoch += 1;
        if let Some(active) = self.active.take() {
            active.tasks.close();
            active.stop.cancel();
            self.draining = Some(active.tasks.clone());
            self.items.clear();
            self.latest.send_replace(None);
        }
        if close {
            self.end_boot();
        }
        (self.epoch, self.draining.clone())
    }
}

async fn drain(tasks: Option<TaskTracker>) {
    if let Some(tasks) = tasks {
        tasks.wait().await;
    }
}

pub struct Hub {
    shared: Shared,
}

impl Default for Hub {
    fn default() -> Self {
        Self::new()
    }
}

impl Hub {
    pub fn new() -> Self {
        Self {
            shared: Arc::new(Mutex::new(State {
                epoch: 0,
                boot_id: String::new(),
                active: None,
                draining: None,
                items: Vec::new(),
                revision: 0,
                latest: watch::Sender::new(None),
                boot_stop: CancellationToken::new(),
            })),
        }
    }

    /// 在引擎锁下同步撤销旧代次；释放锁后、下一代 initialize_providers 前等待手动写入退出。
    pub fn invalidate(&self) -> impl Future<Output = ()> + Send + 'static + use<> {
        drain(self.shared.lock().unwrap().retire(false).1)
    }

    /// 关闭订阅者和手动操作；隧道自己的后台任务仍由引擎调用 shutdown_providers 回收。
    pub fn close(&self) -> impl Future<Output = ()> + Send + 'static + use<> {
        drain(self.shared.lock().unwrap().retire(true).1)
    }

    /// 调用前隧道应已完成本地初始化。订阅先于快照读取，以免漏掉后台首次下载。
    pub async fn reset(&self, id: Identity, tunnel: Arc<Tunnel>) {
        let (epoch, tasks) = self.shared.lock().unwrap().retire(false);
        drain(tasks).await;
        let mut signals = Vec::new();
        let mut items = Vec::new();
        for provider in tunnel.proxy_providers().values() {
            match provider.vehicle_type() {
                "HTTP" => {
                    signals.push(provider.subscription_updates());
                    signals.push(provider.content_updates());
                }
                "File" => signals.push(provider.content_updates()),
                "Inline" => (),
                _ => continue,
            }
            if let Some(item) = Item::proxy(provider) {
                items.push(Arc::new(item));
            }
        }
        if !tunnel.rule_providers().is_empty() {
            signals.push(tunnel.rule_provider_updates());
        }
        for (name, provider) in tunnel.rule_providers() {
            if !ark_ruleset::is_managed_name(name)
                && let Some(item) = Item::rule(provider)
            {
                items.push(Arc::new(item));
            }
        }
        items.sort_unstable_by(|a, b| (a.kind, &a.name).cmp(&(b.kind, &b.name)));
        let mut state = self.shared.lock().unwrap();
        if state.epoch != epoch {
            return;
        }
        if state.boot_id != id.boot_id {
            if !state.boot_id.is_empty() {
                state.end_boot();
            }
            state.boot_id.clone_from(&id.boot_id);
        }
        let generation = Arc::new(Generation {
            id,
            tunnel,
            stop: CancellationToken::new(),
            tasks: TaskTracker::new(),
            slots: Semaphore::new(CONCURRENCY),
        });
        if !signals.is_empty() {
            generation.tasks.spawn(observe(
                Arc::downgrade(&self.shared),
                epoch,
                generation.stop.clone(),
                signals,
            ));
        }
        state.draining = None;
        state.active = Some(generation);
        state.revision = 0;
        state.items = items;
        state.publish();
    }

    pub fn snapshot(&self) -> Result<Arc<Snapshot>, Error> {
        self.shared.lock().unwrap().snapshot()
    }

    /// 单个 watch 槽保存最新值，慢连接只会跳过中间帧。序列化在锁外按需完成。
    pub fn events(&self) -> Result<impl Stream<Item = Utf8Bytes> + Send + 'static + use<>, Error> {
        Self::subscribe(&mut self.shared.lock().unwrap())
    }

    fn subscribe(
        state: &mut State,
    ) -> Result<impl Stream<Item = Utf8Bytes> + Send + 'static + use<>, Error> {
        state.snapshot()?;
        let mut receiver = state.latest.subscribe();
        receiver.mark_changed();
        Ok(stream::unfold(receiver, |mut rx| async move {
            loop {
                rx.changed().await.ok()?;
                let current = rx.borrow_and_update().clone();
                if let Some(snapshot) = current {
                    return Some((snapshot.frame(), rx));
                }
            }
        }))
    }

    pub fn serve(&self, sessions: &SocketSessions, request: Request) -> Result<Response, ApiError> {
        let upgrade = SocketUpgrade::new(request, Error::InvalidRequest.code())?;
        let mut state = self.shared.lock().unwrap();
        sessions.serve_cancellable(
            upgrade,
            Self::subscribe(&mut state)?,
            state.boot_stop.clone(),
        )
    }
}

impl Drop for Hub {
    fn drop(&mut self) {
        self.shared.lock().unwrap().retire(true);
    }
}

async fn observe(
    shared: Weak<Mutex<State>>,
    epoch: u64,
    stop: CancellationToken,
    signals: Vec<watch::Receiver<()>>,
) {
    let signals = signals.into_iter().map(|receiver| {
        Box::pin(stream::unfold(receiver, |mut rx| async move {
            rx.changed().await.ok()?;
            Some(((), rx))
        }))
    });
    let mut updates = stream::select_all(signals);
    loop {
        tokio::select! {
            biased;
            _ = stop.cancelled() => return,
            next = updates.next() => if next.is_none() { return },
        }
        let Some(shared) = shared.upgrade() else {
            return;
        };
        let mut state = shared.lock().unwrap();
        if state.epoch != epoch {
            return;
        }
        let _ = state.snapshot();
    }
}
