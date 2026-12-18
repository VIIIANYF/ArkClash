use std::{
    collections::{HashMap, HashSet, VecDeque},
    net::IpAddr,
    sync::{Arc, Weak, atomic::Ordering},
    time::Duration,
};

use mahoro_core::stats::{ConnectionManager, ConnectionObserver, ConnectionTracker, DialFailure};
use tokio::{sync::mpsc, time::Instant};
use uuid::Uuid;

use crate::{
    Session,
    apps::{self, Lookup},
    history::{History, Traffic},
};

const GRACE: Duration = Duration::from_secs(60);
const MAX_RETIRED: usize = 8192;

pub(crate) struct Observer(pub Weak<Session>);

impl ConnectionObserver for Observer {
    fn on_open(&self, tracker: &ConnectionTracker) {
        if !tracker.push_to_manager() {
            return;
        }
        let Some(session) = self.0.upgrade() else {
            return;
        };
        // 不等统计锁；冲突时放弃这笔可选归因，下次采样从管理器补齐仍活跃的连接。
        let Ok(mut ledger) = session.ledger.try_lock() else {
            session.rescan.store(true, Ordering::Release);
            return;
        };
        if session.cancel.is_cancelled() {
            return;
        }
        let id = tracker.id();
        ledger.active.entry(id).or_default();
        if let Some(queue) = &ledger.queue
            && apps::enqueue(queue, id, tracker.metadata())
        {
            ledger.pending.insert(id, Vec::new());
        }
    }

    fn on_close(&self, tracker: &ConnectionTracker) {
        if !tracker.push_to_manager() {
            return;
        }
        if let Some(session) = self.0.upgrade() {
            let mut ledger = session.ledger.lock().unwrap();
            if !session.cancel.is_cancelled() {
                ledger.close(tracker, (session.hour)());
            }
        }
    }

    // 未拨通的连接没有字节计数。
    fn on_dial_failure(&self, _: DialFailure<'_>) {}
}

#[derive(Default)]
struct Seen {
    bytes: Traffic,
    names: Option<Names>,
    bundle: Option<String>,
    missing: Option<Instant>,
}

struct Names {
    outbound: String,
    domain: String,
}

impl Names {
    fn from_tracker(tracker: &ConnectionTracker) -> Self {
        // Mahoro 只在 info 中公开出口链。仅首笔非零增量提取一次，后续采样只读原子计数。
        let info = tracker.info();
        let outbound = info
            .chains
            .iter()
            .map(|name| name.trim())
            .find(|name| !name.is_empty())
            .unwrap_or("DIRECT")
            .to_owned();
        let host = info.metadata.host.trim();
        let domain = if host.is_empty() {
            info.metadata
                .dst_ip
                .map(|ip| ip.to_string())
                .unwrap_or_default()
        } else {
            normalize_domain(host)
        };
        Self { outbound, domain }
    }
}

fn normalize_domain(host: &str) -> String {
    let host = host.trim_matches(['[', ']']);
    let mut host = host.strip_suffix('.').unwrap_or(host).to_lowercase();
    if host.parse::<IpAddr>().is_ok() {
        return host;
    }
    let mut dots = host.rmatch_indices('.');
    let Some((second, _)) = dots.nth(1) else {
        return host;
    };
    let start = match &host[second + 1..] {
        "com.cn" | "net.cn" | "org.cn" | "gov.cn" | "edu.cn" | "co.uk" | "co.jp" | "ne.jp"
        | "or.jp" | "com.hk" | "com.tw" | "com.sg" => dots.next().map_or(0, |(i, _)| i + 1),
        _ => second + 1,
    };
    host.drain(..start);
    host
}

struct Charge {
    hour: i64,
    domain: String,
    traffic: Traffic,
}

impl Seen {
    fn record(
        &mut self,
        tracker: &ConnectionTracker,
        hour: i64,
        history: &mut History,
        pending: &mut HashMap<Uuid, Vec<Charge>>,
    ) -> bool {
        let (upload, download) = tracker.total();
        // 单条连接的计数不应回退，旧样本只会被忽略，不重置高水位。
        let delta = Traffic::new(
            upload.max(0) - self.bytes.upload,
            download.max(0) - self.bytes.download,
        );
        if delta.empty() {
            return false;
        }
        self.bytes.add(delta);
        let names = self
            .names
            .get_or_insert_with(|| Names::from_tracker(tracker));
        let bucket = Arc::make_mut(history.hourly.entry(hour).or_default());
        bucket.record(&names.outbound, &names.domain, delta);
        history.rev += 1;
        if !names.domain.is_empty() {
            if let Some(bundle) = &self.bundle {
                if bucket.reserve_domain(&names.domain) {
                    bucket.app(&names.domain, bundle, delta);
                }
            } else if let Some(charges) = pending.get_mut(&tracker.id())
                && bucket.reserve_domain(&names.domain)
            {
                if let Some(charge) = charges.iter_mut().find(|charge| charge.hour == hour) {
                    charge.traffic.add(delta);
                } else {
                    charges.push(Charge {
                        hour,
                        domain: names.domain.clone(),
                        traffic: delta,
                    });
                }
            }
        }
        true
    }
}

pub(crate) struct Ledger {
    pub history: History,
    pub dirty: bool,
    last: Traffic,
    active: HashMap<Uuid, Seen>,
    retired: HashSet<Uuid>,
    expiry: VecDeque<(Instant, Uuid)>,
    queue: Option<mpsc::Sender<Lookup>>,
    pending: HashMap<Uuid, Vec<Charge>>,
}

impl Ledger {
    pub fn new(
        history: History,
        dirty: bool,
        manager: &ConnectionManager,
        queue: Option<mpsc::Sender<Lookup>>,
    ) -> Self {
        let (upload, download) = manager.total();
        Self {
            history,
            dirty,
            last: Traffic::new(upload, download),
            active: HashMap::new(),
            retired: HashSet::new(),
            expiry: VecDeque::new(),
            queue,
            pending: HashMap::new(),
        }
    }

    pub fn disable_lookups(&mut self) {
        self.queue = None;
        self.pending.clear();
    }

    pub fn resolve(&mut self, id: Uuid, bundle: String) {
        let Some(charges) = self.pending.remove(&id) else {
            return;
        };
        if bundle.is_empty() || bundle.len() > 256 {
            return;
        }
        // 短连接可能已移出活跃表；补记到原小时，不能重建已淘汰的桶。
        for charge in charges {
            if let Some(bucket) = self.history.hourly.get_mut(&charge.hour)
                && Arc::make_mut(bucket).app(&charge.domain, &bundle, charge.traffic)
            {
                self.history.rev += 1;
                self.dirty = true;
            }
        }
        if let Some(state) = self.active.get_mut(&id) {
            state.bundle = Some(bundle);
        }
    }

    fn retire_old(&mut self, now: Instant) {
        while self.expiry.len() > MAX_RETIRED
            || self
                .expiry
                .front()
                .is_some_and(|(expiry, _)| *expiry <= now)
        {
            let (_, id) = self.expiry.pop_front().unwrap();
            self.retired.remove(&id);
        }
    }

    fn close(&mut self, tracker: &ConnectionTracker, hour: i64) {
        let id = tracker.id();
        if !self.retired.insert(id) {
            return;
        }
        let now = Instant::now();
        self.expiry.push_back((now + GRACE, id));
        self.retire_old(now);
        let mut state = self.active.remove(&id).unwrap_or_default();
        self.dirty |= state.record(tracker, hour, &mut self.history, &mut self.pending);
    }

    pub fn sample(&mut self, manager: &ConnectionManager, hour: i64, rescan: bool) {
        let (upload, download) = manager.total();
        let total = Traffic::new(upload, download);
        // 管理器可能单独清零；重置后的读数全部计入本轮，两个方向独立判断。
        let delta = |new, old| if new < old { new } else { new - old };
        self.dirty |= self.history.sample(
            hour,
            Traffic::new(
                delta(total.upload, self.last.upload),
                delta(total.download, self.last.download),
            ),
        );
        self.last = total;
        if rescan && !manager.is_empty() {
            for entry in manager.snapshot().connections {
                if !self.retired.contains(&entry.id)
                    && manager.get(&entry.id).is_some_and(|t| t.push_to_manager())
                {
                    self.active.entry(entry.id).or_default();
                }
            }
        }
        let now = Instant::now();
        self.retire_old(now);
        self.active.retain(|id, state| {
            if let Some(tracker) = manager.get(id) {
                state.missing = None;
                self.dirty |= state.record(&tracker, hour, &mut self.history, &mut self.pending);
                true
            } else {
                // manager.leave 先删表再通知，不能在这段窗口丢掉已采样字节。
                now.duration_since(*state.missing.get_or_insert(now)) < GRACE
            }
        });
    }
}
