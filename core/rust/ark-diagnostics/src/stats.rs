use std::sync::Arc;

use serde::Serialize;
use tokio::sync::watch;
use tokio::time::{Instant, sleep_until};
use tokio_util::sync::CancellationToken;

use crate::session::{INTERVAL, Lease};

#[derive(Clone, Debug, Default, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct StatsFrame {
    pub r#type: &'static str,
    pub boot_id: Arc<str>,
    pub config_revision: u64,
    pub live: usize,
    pub recent: usize,
    pub dns: usize,
    pub opened: u64,
    pub failed: usize,
    pub queried: u64,
    pub dns_cached: usize,
}

pub struct StatsSession {
    lease: Lease,
    dirty: watch::Receiver<()>,
    last: Option<StatsFrame>,
    pending: bool,
    due: Instant,
}

impl StatsSession {
    pub(crate) fn new(lease: Lease, dirty: watch::Receiver<()>) -> Self {
        Self {
            lease,
            dirty,
            last: None,
            pending: true,
            due: Instant::now(),
        }
    }

    pub fn cancellation(&self) -> CancellationToken {
        self.lease.cancel.clone()
    }

    /// 只读有界窗口和累计计数，不遍历记录，也不启动流量采样。
    pub async fn next_frame(&mut self) -> Option<StatsFrame> {
        loop {
            if !self.pending {
                tokio::select! {
                    _ = self.lease.cancel.cancelled() => return None,
                    changed = self.dirty.changed() => changed.ok()?,
                }
                self.pending = true;
            }
            if self.due > Instant::now() {
                tokio::select! {
                    _ = self.lease.cancel.cancelled() => return None,
                    _ = sleep_until(self.due) => (),
                }
            }
            self.pending = false;
            let hub = self.lease.hub.upgrade()?;
            let state = hub.lock();
            if self.lease.cancel.is_cancelled() {
                return None;
            }
            let boot = state.boot.as_ref()?;
            let data = boot.data.as_ref()?;
            self.dirty.borrow_and_update();
            let mut frame = StatsFrame {
                r#type: "stats",
                boot_id: boot.identity.boot_id.clone(),
                config_revision: boot.identity.config_revision,
                ..Default::default()
            };
            data.connections.as_ref().unwrap().lock().stats(&mut frame);
            data.dns.as_ref().unwrap().lock().stats(&mut frame);
            if self.last.as_ref() != Some(&frame) {
                self.last = Some(frame.clone());
                self.due = Instant::now() + INTERVAL;
                return Some(frame);
            }
        }
    }
}
