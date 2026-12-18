use std::collections::{HashMap, VecDeque};
use std::sync::{Arc, Weak};

use chrono::SecondsFormat;
use mahoro_common::metadata::Metadata as RawMetadata;
use mahoro_core::stats::{
    ConnectionManager, ConnectionObserver, ConnectionTracker, DialFailure, TrackerInfo,
};
use parking_lot::{Mutex, RwLock};
use serde::Serialize;
use tokio::sync::{Notify, watch};
use tokio::time::{Instant, sleep_until};
use tokio_util::{sync::CancellationToken, task::TaskTracker};
use uuid::Uuid;

use crate::session::{INTERVAL, Lease, Queue, Step};
use crate::{Header, Identity, RECENT_LIMIT, Session, StatsFrame, diagnostic_id};

// 不直接导出 TrackerInfo：其元数据还包含认证用户名、进程和原始地址。
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Metadata {
    pub network: &'static str,
    pub r#type: &'static str,
    #[serde(rename = "sourceIP")]
    pub source_ip: String,
    pub source_port: String,
    #[serde(rename = "destinationIP")]
    pub destination_ip: String,
    pub destination_port: String,
    pub host: String,
    pub dns_mode: &'static str,
    pub remote_destination: String,
    #[serde(rename = "sourceIPASN")]
    pub source_ip_asn: String,
    #[serde(rename = "destinationIPASN")]
    pub destination_ip_asn: String,
    pub special_proxy: String,
    pub special_rules: String,
    pub sniff_host: String,
    #[serde(rename = "sourceGeoIP")]
    pub source_geo_ip: Vec<String>,
    #[serde(rename = "destinationGeoIP")]
    pub destination_geo_ip: Vec<String>,
}

impl From<RawMetadata> for Metadata {
    fn from(raw: RawMetadata) -> Self {
        Self {
            network: raw.network.as_str(),
            r#type: raw.inbound_type.as_str(),
            source_ip: raw.src_ip.map_or_else(String::new, |ip| ip.to_string()),
            source_port: raw.src_port.to_string(),
            destination_ip: raw.dst_ip.map_or_else(String::new, |ip| ip.to_string()),
            destination_port: raw.dst_port.to_string(),
            host: raw.host,
            dns_mode: raw.dns_mode.as_str(),
            remote_destination: raw.remote_dst,
            source_ip_asn: raw.src_ip_asn,
            destination_ip_asn: raw.dst_ip_asn,
            special_proxy: raw.special_proxy,
            special_rules: raw.special_rules,
            sniff_host: raw.sniff_host,
            source_geo_ip: raw.src_geo_ip.unwrap_or_default(),
            destination_geo_ip: raw.dst_geo_ip.unwrap_or_default(),
        }
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ConnectionInfo {
    pub start: String,
    pub metadata: Metadata,
    pub chains: Vec<String>,
    pub provider_chains: Vec<String>,
    pub rule: String,
    pub rule_payload: String,
    pub error: String,
}

#[derive(Clone, Serialize)]
pub struct Connection {
    pub id: Arc<str>,
    #[serde(flatten)]
    pub info: Arc<ConnectionInfo>,
    pub upload: i64,
    pub download: i64,
}

impl From<TrackerInfo> for Connection {
    fn from(info: TrackerInfo) -> Self {
        Self {
            id: info.id.to_string().into(),
            upload: info.upload.max(0),
            download: info.download.max(0),
            info: Arc::new(ConnectionInfo {
                start: info.start.to_rfc3339_opts(SecondsFormat::AutoSi, true),
                metadata: info.metadata.into(),
                chains: info.chains,
                provider_chains: info.provider_chains,
                rule: info.rule,
                rule_payload: info.rule_payload,
                error: String::new(),
            }),
        }
    }
}

impl Connection {
    fn failure(failure: &DialFailure<'_>) -> Self {
        let message = failure.error.to_string();
        let message = message.trim();
        Self {
            id: format!("fail-{}", diagnostic_id()).into(),
            upload: 0,
            download: 0,
            info: Arc::new(ConnectionInfo {
                start: failure.start.to_rfc3339_opts(SecondsFormat::AutoSi, true),
                metadata: failure.metadata.clone().into(),
                chains: failure.chains(),
                provider_chains: vec![],
                rule: failure.rule.to_owned(),
                rule_payload: failure.rule_payload.to_owned(),
                error: if message.is_empty() {
                    "dial failed"
                } else {
                    message
                }
                .to_owned(),
            }),
        }
    }

    fn update(&mut self, tracker: &ConnectionTracker) -> bool {
        let (up, down) = tracker.total();
        let next = (up.max(0), down.max(0));
        let changed = (self.upload, self.download) != next;
        (self.upload, self.download) = next;
        changed
    }
}

#[derive(Serialize)]
pub struct Traffic {
    pub id: Arc<str>,
    pub upload: i64,
    pub download: i64,
}

#[derive(Serialize)]
pub struct ConnectionsFrame {
    #[serde(flatten)]
    pub header: Header,
    pub live: Vec<Connection>,
    pub recent: Vec<Connection>,
    pub opened: Vec<Connection>,
    pub traffic: Vec<Traffic>,
    pub closed: Vec<Arc<str>>,
}

#[derive(Default)]
struct Delta {
    opened: Vec<Connection>,
    traffic: Vec<Traffic>,
    index: HashMap<Arc<str>, usize>,
    closed: Vec<Arc<str>>,
}

impl Delta {
    fn traffic(&mut self, row: &Connection) -> bool {
        if let Some(&i) = self.index.get(&row.id) {
            self.traffic[i].upload = row.upload;
            self.traffic[i].download = row.download;
            return false;
        }
        self.index.insert(row.id.clone(), self.traffic.len());
        self.traffic.push(Traffic {
            id: row.id.clone(),
            upload: row.upload,
            download: row.download,
        });
        true
    }

    fn frame(self, header: Header) -> ConnectionsFrame {
        ConnectionsFrame {
            header,
            live: vec![],
            recent: vec![],
            opened: self.opened,
            traffic: self.traffic,
            closed: self.closed,
        }
    }
}

struct Tracked {
    row: Connection,
    // Open 回调前已入表，但允许并发移出。这时只靠随后的 Close 回调补齐计数。
    tracker: Option<Arc<ConnectionTracker>>,
    ordinal: u64,       // 0 是观察前的基线，不属于 recent
    stable: Option<u8>, // None 表示仍活跃
}

impl Tracked {
    fn snapshot(&self) -> Connection {
        let mut row = self.row.clone();
        if let Some(tracker) = &self.tracker {
            // 晚加入者需要当前累计量，但不能推进其他页面的增量基线。
            row.update(tracker);
        }
        row
    }
}

enum Recent {
    Tracked(Uuid),
    Final(Connection),
}

#[derive(Default)]
struct Records {
    tracked: HashMap<Uuid, Tracked>,
    recent: VecDeque<Recent>,
    live: usize,
    opened: u64,
    failed: usize,
    evicted: u64,
}

impl Records {
    fn append(&mut self, recent: Recent) {
        if self.recent.len() == RECENT_LIMIT {
            self.evicted += 1;
            match self.recent.pop_front().unwrap() {
                Recent::Tracked(id) => {
                    // 活跃连接不受历史容量限制，收尾中的连接则不再需要采样。
                    if self.tracked[&id].stable.is_some() {
                        self.tracked.remove(&id);
                    }
                }
                Recent::Final(row) => self.failed -= usize::from(!row.info.error.is_empty()),
            }
        }
        self.opened += 1;
        self.recent.push_back(recent);
    }

    fn snapshot(&self, header: Header) -> ConnectionsFrame {
        let mut live = Vec::with_capacity(self.live);
        for entry in self.tracked.values().filter(|e| e.stable.is_none()) {
            live.push(entry.snapshot());
        }
        live.sort_unstable_by(|a, b| {
            a.info
                .start
                .cmp(&b.info.start)
                .then_with(|| a.id.cmp(&b.id))
        });
        let recent = self
            .recent
            .iter()
            .map(|row| match row {
                Recent::Tracked(id) => self.tracked[id].snapshot(),
                Recent::Final(row) => row.clone(),
            })
            .collect();
        ConnectionsFrame {
            header,
            live,
            recent,
            opened: vec![],
            traffic: vec![],
            closed: vec![],
        }
    }
}

type ConnectionQueue = Queue<ConnectionsFrame, Delta>;

pub(crate) struct Connections {
    records: Records,
    pages: HashMap<Arc<str>, ConnectionQueue>,
    dirty: watch::Sender<()>,
    wake: Arc<Notify>,
    sampler: Option<CancellationToken>,
    due: Option<Instant>,
}

impl Connections {
    pub fn new(dirty: watch::Sender<()>) -> Self {
        Self {
            records: Records::default(),
            pages: HashMap::new(),
            dirty,
            wake: Arc::default(),
            sampler: None,
            due: None,
        }
    }

    pub fn baseline(&mut self, manager: &ConnectionManager) {
        // Mahoro 先入表再同步通知 Open。持采集锁取快照，随后等待的 Open 会把基线升级为 recent。
        for info in manager.snapshot().connections {
            let id = info.id;
            if self.records.tracked.contains_key(&id) {
                continue;
            }
            if let Some(tracker) = manager.get(&id) {
                self.records.tracked.insert(
                    id,
                    Tracked {
                        row: info.into(),
                        tracker: Some(tracker),
                        ordinal: 0,
                        stable: None,
                    },
                );
                self.records.live += 1;
            }
        }
    }

    fn open(&mut self, tracker: &ConnectionTracker, manager: &Weak<ConnectionManager>) {
        let id = tracker.id();
        let records = &mut self.records;
        let entry = records.tracked.entry(id).or_insert_with(|| {
            records.live += 1;
            Tracked {
                row: tracker.info().into(),
                tracker: manager.upgrade().and_then(|manager| manager.get(&id)),
                ordinal: 0,
                stable: None,
            }
        });
        if entry.ordinal != 0 {
            return;
        }
        entry.ordinal = records.opened + 1;
        for page in self.pages.values_mut() {
            page.push(|delta| {
                delta.opened.push(entry.row.clone());
                true
            });
        }
        records.append(Recent::Tracked(id));
        let _ = self.dirty.send(());
        self.schedule();
    }

    fn failed(&mut self, row: Connection) {
        self.records.failed += 1;
        for page in self.pages.values_mut() {
            page.push(|delta| {
                delta.opened.push(row.clone());
                true
            });
        }
        self.records.append(Recent::Final(row));
        let _ = self.dirty.send(());
    }

    fn close(&mut self, tracker: &ConnectionTracker) {
        let id = tracker.id();
        let records = &mut self.records;
        let Some(entry) = records.tracked.get_mut(&id) else {
            return;
        };
        if entry.stable.is_some() {
            return;
        }
        entry.row.update(tracker);
        records.live -= 1;
        for page in self.pages.values_mut() {
            page.push(|delta| delta.traffic(&entry.row));
            page.push(|delta| {
                delta.closed.push(entry.row.id.clone());
                true
            });
        }
        // 以单调序号定位环内槽，基线、已淘汰和清空前的连接都不会覆盖新记录。
        let first = records.opened - records.recent.len() as u64;
        if entry.ordinal <= first {
            records.tracked.remove(&id);
        } else if self.pages.is_empty() || entry.tracker.is_none() {
            let entry = records.tracked.remove(&id).unwrap();
            records.recent[(entry.ordinal - first - 1) as usize] = Recent::Final(entry.row);
        } else {
            entry.stable = Some(0);
        }
        let _ = self.dirty.send(());
    }

    pub fn stats(&self, frame: &mut StatsFrame) {
        frame.live = self.records.live;
        frame.recent = self.records.recent.len();
        frame.failed = self.records.failed;
        frame.opened = self.records.opened;
    }

    pub fn clear(&mut self) {
        let records = &mut self.records;
        records.tracked.retain(|_, entry| entry.stable.is_none());
        records.recent.clear();
        records.evicted = 0;
        records.failed = 0;
        for page in self.pages.values_mut() {
            page.clear(|header| records.snapshot(header));
        }
        let _ = self.dirty.send(());
    }

    pub fn visible(&self) -> bool {
        !self.pages.is_empty()
    }

    pub fn subscribe(
        owner: &Arc<Mutex<Self>>,
        identity: &Identity,
        lease: Lease,
        tasks: &TaskTracker,
        stop: &CancellationToken,
    ) -> Session<ConnectionsFrame> {
        let mut collector = owner.lock();
        let records = &collector.records;
        let queue = ConnectionQueue::new(identity, &lease, "connections", records.evicted, |h| {
            records.snapshot(h)
        });
        let wake = queue.wake.clone();
        if collector.pages.is_empty() {
            let cancel = stop.child_token();
            collector.sampler = Some(cancel.clone());
            tasks.spawn(Self::run(
                Arc::downgrade(owner),
                collector.wake.clone(),
                cancel,
            ));
        }
        collector.pages.insert(lease.id.clone(), queue);
        collector.schedule();
        Session::new(lease, wake, |data, id| {
            data.connections.as_ref().unwrap().lock().next(id)
        })
    }

    pub fn unsubscribe(&mut self, id: &str) {
        if self.pages.remove(id).is_some() && self.pages.is_empty() {
            self.sampler.take().unwrap().cancel();
            self.due = None;
            self.sample(true);
        }
    }

    fn next(&mut self, id: &str) -> Step<ConnectionsFrame> {
        self.sample_if_due();
        let records = &self.records;
        self.pages.get_mut(id).unwrap().next(
            records.evicted,
            |header| records.snapshot(header),
            |header, delta| delta.frame(header),
        )
    }

    fn schedule(&mut self) {
        if self.due.is_none() && !self.pages.is_empty() && !self.records.tracked.is_empty() {
            self.due = Some(Instant::now() + INTERVAL);
            self.wake.notify_one();
        }
    }

    async fn run(owner: Weak<Mutex<Self>>, wake: Arc<Notify>, cancel: CancellationToken) {
        loop {
            let due = {
                let Some(owner) = owner.upgrade() else { return };
                let mut collector = owner.lock();
                if cancel.is_cancelled() {
                    return;
                }
                collector.sample_if_due();
                collector.due
            };
            tokio::select! {
                _ = cancel.cancelled() => return,
                _ = async {
                    match due {
                        Some(deadline) => sleep_until(deadline).await,
                        None => wake.notified().await,
                    }
                } => (),
            }
        }
    }

    fn sample_if_due(&mut self) {
        let now = Instant::now();
        if self.due.is_some_and(|due| now >= due) {
            self.sample(false);
            self.due = (!self.records.tracked.is_empty()).then_some(now + INTERVAL);
        }
    }

    fn sample(&mut self, leaving: bool) {
        let records = &mut self.records;
        let first = records.opened - records.recent.len() as u64;
        records.tracked.retain(|_, entry| {
            if leaving && entry.stable.is_none() {
                return true;
            }
            let changed = entry.tracker.as_ref().is_some_and(|t| entry.row.update(t));
            if changed {
                for page in self.pages.values_mut() {
                    page.push(|delta| delta.traffic(&entry.row));
                }
            }
            let Some(stable) = &mut entry.stable else {
                return true;
            };
            *stable = if changed { 0 } else { *stable + 1 };
            if !leaving && *stable < 2 {
                return true;
            }
            records.recent[(entry.ordinal - first - 1) as usize] = Recent::Final(entry.row.clone());
            false
        });
        if records.live > 0 {
            for page in self.pages.values_mut() {
                page.signal();
            }
        }
    }
}

/// 一个管理器只有一个观察槽。用量观察者跟随内核，页面注册不替换它，避免漏记切换中的关闭事件。
pub(crate) struct Tap {
    manager: Weak<ConnectionManager>,
    downstream: Option<Arc<dyn ConnectionObserver>>,
    collector: RwLock<Option<Arc<Mutex<Connections>>>>,
}

impl Tap {
    pub fn new(
        manager: &Arc<ConnectionManager>,
        downstream: Option<Arc<dyn ConnectionObserver>>,
    ) -> Arc<Self> {
        let tap = Arc::new(Self {
            manager: Arc::downgrade(manager),
            downstream,
            collector: RwLock::default(),
        });
        if tap.downstream.is_some() {
            manager.set_observer(Some(tap.clone()));
        }
        tap
    }

    pub fn attach(
        self: &Arc<Self>,
        manager: &ConnectionManager,
        collector: Arc<Mutex<Connections>>,
    ) {
        *self.collector.write() = Some(collector.clone());
        if self.downstream.is_none() {
            manager.set_observer(Some(self.clone()));
        }
        collector.lock().baseline(manager);
    }

    pub fn detach(&self, manager: &ConnectionManager) {
        self.collector.write().take();
        if self.downstream.is_none() {
            manager.set_observer(None);
        }
    }

    pub fn stop(&self, manager: &ConnectionManager) {
        if self.downstream.is_some() {
            manager.set_observer(None);
        }
    }
}

impl ConnectionObserver for Tap {
    fn on_open(&self, tracker: &ConnectionTracker) {
        if let Some(collector) = &*self.collector.read() {
            collector.lock().open(tracker, &self.manager);
        }
        if let Some(observer) = &self.downstream {
            observer.on_open(tracker);
        }
    }

    fn on_close(&self, tracker: &ConnectionTracker) {
        if let Some(collector) = &*self.collector.read() {
            collector.lock().close(tracker);
        }
        if let Some(observer) = &self.downstream {
            observer.on_close(tracker);
        }
    }

    fn on_dial_failure(&self, failure: DialFailure<'_>) {
        if let Some(collector) = &*self.collector.read() {
            let row = Connection::failure(&failure);
            collector.lock().failed(row);
        }
        if let Some(observer) = &self.downstream {
            observer.on_dial_failure(failure);
        }
    }
}
