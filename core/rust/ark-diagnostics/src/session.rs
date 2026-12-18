use std::mem;
use std::sync::{Arc, Weak};
use std::time::Duration;

use parking_lot::Mutex;
use serde::Serialize;
use tokio::sync::Notify;
use tokio::time::{Instant, sleep_until};
use tokio_util::sync::CancellationToken;

use crate::{Data, Hub, Identity, QUEUE_LIMIT, State, diagnostic_id, now_ms};

pub(crate) const INTERVAL: Duration = Duration::from_secs(1);

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Header {
    pub r#type: &'static str,
    pub kind: &'static str,
    pub boot_id: Arc<str>,
    pub config_revision: u64,
    pub session_id: Arc<str>,
    pub seq: u64,
    pub sampled_at: i64,
    pub dropped: u64,
    pub evicted: u64,
}

#[derive(Clone, Copy)]
pub(crate) enum Kind {
    Capture,
    Stats,
    Connections,
    Dns,
}

pub(crate) struct Lease {
    pub hub: Weak<Mutex<State>>,
    pub id: Arc<str>,
    pub cancel: CancellationToken,
    kind: Kind,
}

impl Lease {
    pub fn new(hub: &Hub, kind: Kind, cancel: CancellationToken) -> Self {
        Self {
            hub: Arc::downgrade(&hub.state),
            id: diagnostic_id().into(),
            cancel,
            kind,
        }
    }
}

impl Drop for Lease {
    fn drop(&mut self) {
        self.cancel.cancel();
        if let Some(state) = self.hub.upgrade()
            && let Some(boot) = state.lock().boot.as_mut()
        {
            boot.release(self.kind, &self.id);
        }
    }
}

/// 持有时保持两类采集。换手、停机或换 boot 会取消旧租约，旧租约析构不影响新持有者。
pub struct Capture(pub(crate) Lease);

impl Capture {
    pub fn cancellation(&self) -> CancellationToken {
        self.0.cancel.clone()
    }
}

pub(crate) enum Step<F> {
    Ready(F),
    Wait(Option<Instant>),
}

/// 每个订阅有独立的序号和背压计数；丢弃会话即退订。
pub struct Session<F> {
    lease: Lease,
    wake: Arc<Notify>,
    read: fn(&Data, &str) -> Step<F>,
}

impl<F> Session<F> {
    pub(crate) fn new(lease: Lease, wake: Arc<Notify>, read: fn(&Data, &str) -> Step<F>) -> Self {
        Self { lease, wake, read }
    }

    pub fn cancellation(&self) -> CancellationToken {
        self.lease.cancel.clone()
    }

    /// 只在存在待发增量时设定一次截止时间。等待中丢弃 future 不会消费队列。
    pub async fn next_frame(&mut self) -> Option<F> {
        loop {
            let step = {
                let state = self.lease.hub.upgrade()?;
                let state = state.lock();
                if self.lease.cancel.is_cancelled() {
                    return None;
                }
                let data = state.boot.as_ref()?.data.as_ref()?;
                (self.read)(data, &self.lease.id)
            };
            let deadline = match step {
                Step::Ready(frame) => return Some(frame),
                Step::Wait(deadline) => deadline,
            };
            tokio::select! {
                _ = self.lease.cancel.cancelled() => return None,
                _ = self.wake.notified() => (),
                _ = async { if let Some(t) = deadline { sleep_until(t).await } }, if deadline.is_some() => (),
            }
        }
    }
}

pub(crate) struct Queue<F, D> {
    pub wake: Arc<Notify>,
    header: Header,
    initial: Option<F>,
    delta: D,
    count: usize,
    pending: bool,
    reset: bool,
    due: Option<Instant>,
}

impl<F, D: Default> Queue<F, D> {
    pub fn new(
        identity: &Identity,
        lease: &Lease,
        feed: &'static str,
        evicted: u64,
        snapshot: impl FnOnce(Header) -> F,
    ) -> Self {
        let header = Header {
            r#type: feed,
            kind: "snapshot",
            boot_id: identity.boot_id.clone(),
            config_revision: identity.config_revision,
            session_id: lease.id.clone(),
            seq: 1,
            sampled_at: now_ms(),
            dropped: 0,
            evicted,
        };
        Self {
            wake: Arc::default(),
            initial: Some(snapshot(header.clone())),
            header,
            delta: D::default(),
            count: 0,
            pending: false,
            reset: false,
            due: None,
        }
    }

    pub fn signal(&mut self) {
        if !self.pending {
            self.pending = true;
            self.wake.notify_one();
        }
    }

    /// 同一连接的流量只占一格。达到上限后只累计合并数，下一帧直接从当前历史重建。
    pub fn push(&mut self, event: impl FnOnce(&mut D) -> bool) {
        if self.reset {
            self.header.dropped += 1;
            return;
        }
        if !event(&mut self.delta) {
            return;
        }
        self.count += 1;
        if self.count > QUEUE_LIMIT {
            self.header.dropped += self.count as u64;
            self.delta = D::default();
            self.reset = true;
        }
        self.signal();
    }

    pub fn clear(&mut self, snapshot: impl FnOnce(Header) -> F) {
        self.header.evicted = 0;
        self.header.dropped = 0;
        self.delta = D::default();
        self.count = 0;
        self.due = None;
        if self.initial.is_some() {
            self.header.sampled_at = now_ms();
            self.initial = Some(snapshot(self.header.clone()));
            self.pending = false;
            self.reset = false;
        } else {
            self.reset = true;
            self.pending = true;
        }
        self.wake.notify_one();
    }

    pub fn next(
        &mut self,
        evicted: u64,
        snapshot: impl FnOnce(Header) -> F,
        delta: impl FnOnce(Header, D) -> F,
    ) -> Step<F> {
        let now = Instant::now();
        if let Some(frame) = self.initial.take() {
            self.due = Some(now + INTERVAL);
            return Step::Ready(frame);
        }
        if !self.pending {
            return Step::Wait(None);
        }
        if self.due.is_some_and(|due| now < due) {
            return Step::Wait(self.due);
        }
        self.due = Some(now + INTERVAL);
        self.pending = false;
        self.count = 0;
        self.header.seq += 1;
        self.header.sampled_at = now_ms();
        self.header.evicted = evicted;
        if mem::take(&mut self.reset) {
            self.header.kind = "reset";
            Step::Ready(snapshot(self.header.clone()))
        } else {
            self.header.kind = "delta";
            Step::Ready(delta(self.header.clone(), mem::take(&mut self.delta)))
        }
    }
}
