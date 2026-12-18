#![forbid(unsafe_code)]

mod actions;
mod connections;
pub mod crash;
mod dns;
pub mod events;
pub mod logs;
mod session;
mod stats;
mod stream;

use std::collections::HashSet;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use ark_ctrl::ApiError;
use axum::http::StatusCode;
use mahoro_core::stats::{ConnectionManager, ConnectionObserver};
use mahoro_core::tunnel::Tunnel;
use mahoro_dns::resolver::DnsResolver;
use parking_lot::Mutex;
use tokio::sync::watch;
use tokio_util::{sync::CancellationToken, task::TaskTracker};

use connections::{Connections, Tap};
use dns::Queries;
use logs::{LogCapture, LogLevel, LogSession};
use session::{Kind, Lease};

pub use actions::{Action, Close};
pub use connections::{Connection, ConnectionInfo, ConnectionsFrame, Metadata, Traffic};
pub use dns::{DnsFrame, DnsRecord};
pub use session::{Capture, Header, Session};
pub use stats::{StatsFrame, StatsSession};
pub use stream::Feed;

pub const RECENT_LIMIT: usize = 2000;
pub const DNS_LIMIT: usize = 3000;
pub(crate) const QUEUE_LIMIT: usize = 256;
const INVALID: &str = "diagnostics_invalid_request";

pub(crate) fn diagnostic_id() -> String {
    static IDS: AtomicU64 = AtomicU64::new(1);
    format!("{:x}", IDS.fetch_add(1, Ordering::Relaxed))
}

pub(crate) fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as i64
}

fn invalid() -> ApiError {
    ApiError::new(StatusCode::BAD_REQUEST, INVALID)
}

fn stale() -> ApiError {
    ApiError::new(StatusCode::CONFLICT, "diagnostics_stale_runtime")
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Identity {
    pub boot_id: Arc<str>,
    pub config_revision: u64,
    pub capture_logs: bool,
    pub redact_logs: bool,
    pub log_level: LogLevel,
}

impl Identity {
    pub fn new(boot_id: impl Into<Arc<str>>, config_revision: u64) -> Self {
        Self {
            boot_id: boot_id.into(),
            config_revision,
            capture_logs: false,
            redact_logs: true,
            log_level: LogLevel::Error,
        }
    }
}

/// 退休时同步断开观察者、取消会话。等核心事务解锁后再等待网络写入和采样任务退出。
#[derive(Default)]
pub struct Retired(Vec<TaskTracker>);

impl Retired {
    pub async fn wait(self) {
        for tasks in self.0 {
            tasks.wait().await;
        }
    }
}

#[derive(Default)]
struct Group {
    stop: CancellationToken,
    tasks: TaskTracker,
}

impl Group {
    fn retire(self, retired: &mut Retired) {
        self.tasks.close();
        self.stop.cancel();
        if !self.tasks.is_empty() {
            retired.0.push(self.tasks);
        }
    }
}

struct Data {
    group: Group,
    connections: Option<Arc<Mutex<Connections>>>,
    dns: Option<Arc<Mutex<Queries>>>,
    stats: HashSet<Arc<str>>,
    dirty: watch::Sender<()>,
}

impl Data {
    fn new() -> Self {
        Self {
            group: Group::default(),
            connections: None,
            dns: None,
            stats: HashSet::new(),
            dirty: watch::channel(()).0,
        }
    }
}

struct Boot {
    identity: Identity,
    manager: Arc<ConnectionManager>,
    tap: Arc<Tap>,
    resolver: Arc<DnsResolver>,
    data: Option<Data>, // 解析成功、业务入口已暂停，到应用新配置之间为 None
    capture: Option<(Arc<str>, CancellationToken)>,
    capture_group: Group,
    log_group: Group,
}

impl Boot {
    fn new(
        identity: Identity,
        tunnel: &Tunnel,
        observer: Option<Arc<dyn ConnectionObserver>>,
    ) -> Self {
        Self {
            identity,
            manager: tunnel.stats().clone(),
            tap: Tap::new(tunnel.stats(), observer),
            resolver: tunnel.resolver().clone(),
            data: Some(Data::new()),
            capture: None,
            capture_group: Group::default(),
            log_group: Group::default(),
        }
    }

    fn ensure(&mut self, want_connections: bool, want_dns: bool) {
        let Some(data) = &mut self.data else { return };
        if want_connections && data.connections.is_none() {
            let connections = Arc::new(Mutex::new(Connections::new(data.dirty.clone())));
            self.tap.attach(&self.manager, connections.clone());
            data.connections = Some(connections);
        }
        if want_dns && data.dns.is_none() {
            let queries = Arc::new(Mutex::new(Queries::new(data.dirty.clone())));
            let target = Arc::downgrade(&queries);
            self.resolver
                .set_query_observer(Some(Arc::new(move |query| {
                    if let Some(target) = target.upgrade() {
                        let record = Arc::new(DnsRecord::from(query));
                        target.lock().record(record);
                    }
                })));
            data.dns = Some(queries);
        }
    }

    fn release(&mut self, kind: Kind, id: &str) {
        if matches!(kind, Kind::Capture) {
            if self
                .capture
                .as_ref()
                .is_none_or(|(active, _)| active.as_ref() != id)
            {
                return;
            }
            self.capture = None;
        }
        let Some(data) = &mut self.data else { return };
        match kind {
            Kind::Stats => {
                data.stats.remove(id);
            }
            Kind::Connections => {
                if let Some(c) = &data.connections {
                    c.lock().unsubscribe(id);
                }
            }
            Kind::Dns => {
                if let Some(c) = &data.dns {
                    c.lock().unsubscribe(id);
                }
            }
            Kind::Capture => (),
        }
        if self.capture.is_some() || !data.stats.is_empty() {
            return;
        }
        // 撤钩会等待已进入的回调。必须先释放回调所需的采集锁，不能用 if let 的临时守卫跨过撤钩。
        if data
            .connections
            .as_ref()
            .is_some_and(|c| !c.lock().visible())
        {
            self.tap.detach(&self.manager);
            data.connections = None;
        }
        if data.dns.as_ref().is_some_and(|c| !c.lock().visible()) {
            self.resolver.set_query_observer(None);
            data.dns = None;
        }
    }

    fn retire_data(&mut self, retired: &mut Retired) {
        if let Some(data) = self.data.take() {
            data.group.retire(retired);
            if data.connections.is_some() {
                self.tap.detach(&self.manager);
            }
            if data.dns.is_some() {
                self.resolver.set_query_observer(None);
            }
        }
    }
}

#[derive(Default)]
struct State {
    boot: Option<Boot>,
    logs: LogCapture,
    observer: Option<Arc<dyn ConnectionObserver>>,
}

impl State {
    fn boot(&mut self, expected: &str) -> Result<&mut Boot, ApiError> {
        if expected.trim().is_empty() {
            return Err(invalid());
        }
        let boot = self.boot.as_mut().ok_or_else(|| {
            ApiError::new(StatusCode::SERVICE_UNAVAILABLE, "diagnostics_not_ready")
        })?;
        if boot.identity.boot_id.as_ref() != expected {
            return Err(stale());
        }
        Ok(boot)
    }

    fn runtime(&mut self, expected: &str, revision: u64) -> Result<&mut Boot, ApiError> {
        if revision == 0 {
            return Err(invalid());
        }
        let boot = self.boot(expected)?;
        if boot.data.is_none() || boot.identity.config_revision != revision {
            return Err(stale());
        }
        Ok(boot)
    }

    fn stop(&mut self) -> Retired {
        let mut retired = Retired::default();
        if let Some(mut boot) = self.boot.take() {
            boot.retire_data(&mut retired);
            boot.tap.stop(&boot.manager);
            boot.capture_group.retire(&mut retired);
            boot.log_group.retire(&mut retired);
            self.logs.stop();
        }
        retired
    }

    fn configure_logs(&mut self) {
        let identity = &self.boot.as_ref().unwrap().identity;
        self.logs.set_level(identity.log_level);
        self.logs.configure(
            &identity.boot_id,
            identity.capture_logs,
            identity.redact_logs,
        );
    }

    fn start(&mut self, identity: Identity, tunnel: &Tunnel) -> Retired {
        let retired = self.stop();
        self.boot = Some(Boot::new(identity, tunnel, self.observer.clone()));
        self.configure_logs();
        retired
    }
}

impl Drop for State {
    fn drop(&mut self) {
        self.stop();
    }
}

/// 核心单向下推运行身份。锁序为核心事务、Hub、观察者、采集器；回调不取 Hub 或核心锁。
#[derive(Default, Clone)]
pub struct Hub {
    state: Arc<Mutex<State>>,
}

impl Hub {
    pub fn new() -> Self {
        Self::default()
    }

    /// Hub 独占 Mahoro 的两个观察槽；需要独立用量记账时在这里传入观察者。
    /// 观察者不可阻塞、重入 Hub 或修改观察槽；它不随页面、采集租约或同管理器热切换而卸载。
    pub fn with_observer(observer: Arc<dyn ConnectionObserver>) -> Self {
        let hub = Self::new();
        hub.state.lock().observer = Some(observer);
        hub
    }

    pub fn identity(&self) -> Option<Identity> {
        self.state.lock().boot.as_ref().map(|b| b.identity.clone())
    }

    pub fn start(&self, identity: Identity, tunnel: &Tunnel) -> Retired {
        self.state.lock().start(identity, tunnel)
    }

    /// 仅在解析和暂停入口都成功后调用。普通 VPN 断开不调用此方法。
    pub fn begin_reload(&self) -> Retired {
        let mut retired = Retired::default();
        if let Some(boot) = &mut self.state.lock().boot {
            boot.retire_data(&mut retired);
        }
        retired
    }

    /// 在恢复业务转发之前同步安装新观察者。换 boot 时同时退休旧租约和日志。
    pub fn end_reload(&self, identity: Identity, tunnel: &Tunnel) -> Retired {
        let mut state = self.state.lock();
        let observer = state.observer.clone();
        let Some(boot) = state
            .boot
            .as_mut()
            .filter(|b| b.identity.boot_id == identity.boot_id)
        else {
            return state.start(identity, tunnel);
        };
        let mut retired = Retired::default();
        boot.retire_data(&mut retired);
        if !Arc::ptr_eq(&boot.manager, tunnel.stats()) {
            boot.tap.stop(&boot.manager);
            boot.manager = tunnel.stats().clone();
            boot.tap = Tap::new(&boot.manager, observer);
        }
        boot.resolver = tunnel.resolver().clone();
        boot.data = Some(Data::new());
        if boot.identity.capture_logs && !identity.capture_logs {
            std::mem::take(&mut boot.log_group).retire(&mut retired);
        }
        boot.identity = identity;
        if boot.capture.is_some() {
            boot.ensure(true, true);
        }
        state.configure_logs();
        retired
    }

    pub fn stop(&self) -> Retired {
        self.state.lock().stop()
    }

    pub fn capture(&self, boot_id: &str) -> Result<Capture, ApiError> {
        let mut state = self.state.lock();
        let boot = state.boot(boot_id)?;
        let cancel = boot.capture_group.stop.child_token();
        Ok(self.acquire(boot, cancel))
    }

    fn acquire(&self, boot: &mut Boot, cancel: CancellationToken) -> Capture {
        let lease = Lease::new(self, Kind::Capture, cancel);
        if let Some((_, previous)) = boot
            .capture
            .replace((lease.id.clone(), lease.cancel.clone()))
        {
            previous.cancel();
        }
        boot.ensure(true, true);
        Capture(lease)
    }

    /// 首个连接页在当前 Tokio 运行时注册共享采样任务；最后一页退出立即取消。
    pub fn connections(
        &self,
        boot_id: &str,
        revision: u64,
    ) -> Result<Session<ConnectionsFrame>, ApiError> {
        let mut state = self.state.lock();
        let boot = state.runtime(boot_id, revision)?;
        tokio::runtime::Handle::try_current()
            .map_err(|_| ApiError::new(StatusCode::SERVICE_UNAVAILABLE, "diagnostics_not_ready"))?;
        boot.ensure(true, false);
        let data = boot.data.as_ref().unwrap();
        let lease = Lease::new(self, Kind::Connections, data.group.stop.child_token());
        Ok(Connections::subscribe(
            data.connections.as_ref().unwrap(),
            &boot.identity,
            lease,
            &data.group.tasks,
            &data.group.stop,
        ))
    }

    pub fn dns(&self, boot_id: &str, revision: u64) -> Result<Session<DnsFrame>, ApiError> {
        let mut state = self.state.lock();
        let boot = state.runtime(boot_id, revision)?;
        boot.ensure(false, true);
        let data = boot.data.as_ref().unwrap();
        let lease = Lease::new(self, Kind::Dns, data.group.stop.child_token());
        Ok(data
            .dns
            .as_ref()
            .unwrap()
            .lock()
            .subscribe(&boot.identity, lease))
    }

    pub fn stats(&self, boot_id: &str, revision: u64) -> Result<StatsSession, ApiError> {
        let mut state = self.state.lock();
        let boot = state.runtime(boot_id, revision)?;
        boot.ensure(true, true);
        let data = boot.data.as_mut().unwrap();
        let lease = Lease::new(self, Kind::Stats, data.group.stop.child_token());
        data.stats.insert(lease.id.clone());
        Ok(StatsSession::new(lease, data.dirty.subscribe()))
    }

    pub fn logs(&self, boot_id: &str) -> Result<LogSession, ApiError> {
        let mut state = self.state.lock();
        state.boot(boot_id)?;
        state
            .logs
            .subscribe()
            .ok_or_else(|| ApiError::new(StatusCode::FORBIDDEN, "diagnostic_logs_disabled"))
    }

    pub fn configure_logs(&self, capture: bool, redact: bool, level: LogLevel) -> Retired {
        let mut state = self.state.lock();
        let mut retired = Retired::default();
        if let Some(boot) = &mut state.boot {
            if !capture && boot.identity.capture_logs {
                std::mem::take(&mut boot.log_group).retire(&mut retired);
            }
            boot.identity.capture_logs = capture;
            boot.identity.redact_logs = redact;
            boot.identity.log_level = level;
            state.configure_logs();
        }
        retired
    }
}
