use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::sync::{Arc, Mutex, PoisonError};

use mahoro_outbound::tailscale_network::{
    DEBOUNCE_MAX_WAIT, DEBOUNCE_SETTLE, InterfaceAddr, LinkChangeEvent, LinkMonitor,
    LinkMonitorHandle, TailscaleNetwork, debounce,
};
use tokio::sync::{mpsc, watch};

pub(crate) fn physical_bearers(bearers: &[i32]) -> bool {
    // API 26 NETCONN_BEARER_CELLULAR/WIFI/BLUETOOTH/ETHERNET；混有 VPN 或未知承载时不公布端点。
    !bearers.is_empty() && bearers.iter().all(|kind| matches!(kind, 0..=3))
}

pub(crate) fn physical_addresses<'a>(
    name: &str,
    addresses: impl Iterator<Item = (&'a str, u8)>,
) -> Vec<InterfaceAddr> {
    if name.is_empty()
        || name == "lo"
        || ["tun", "utun", "vpn", "tailscale"]
            .iter()
            .any(|prefix| name.starts_with(prefix))
    {
        return Vec::new();
    }
    let mut result = Vec::new();
    for (address, mut prefix_len) in addresses {
        let host = address.split_once('%').map_or(address, |(ip, _)| ip);
        let Ok(raw) = host.parse::<IpAddr>() else {
            continue;
        };
        let ip = raw.to_canonical();
        if ip.is_loopback() || ip.is_unspecified() || ip.is_multicast() {
            continue;
        }
        // 与 shared/VpnNetwork.ets 一致，整个 TUN 子网都不能用作物理端点。
        match ip {
            IpAddr::V4(v4) => {
                if raw.is_ipv6() && prefix_len >= 96 {
                    prefix_len -= 96;
                }
                if prefix_len > 32
                    || v4.is_broadcast()
                    || v4.to_bits() >> 2 == Ipv4Addr::new(172, 19, 0, 0).to_bits() >> 2
                {
                    continue;
                }
            }
            IpAddr::V6(v6) => {
                if prefix_len > 128
                    || v6.is_unicast_link_local()
                    || v6.to_bits() >> 2
                        == Ipv6Addr::new(0xfdfe, 0xdcba, 0x9876, 0, 0, 0, 0, 0).to_bits() >> 2
                {
                    continue;
                }
            }
        }
        result.push(InterfaceAddr {
            name: name.to_owned(),
            ip,
            prefix_len,
            up: true,
            loopback_iface: false,
        });
    }
    result
}

pub(crate) trait Platform: Send + Sync + 'static {
    fn register(&self) -> io::Result<u32>;
    fn unregister(&self, id: u32) -> io::Result<()>;
    fn addresses(&self) -> io::Result<Vec<InterfaceAddr>>;
}

pub(crate) struct Hub<P> {
    platform: P,
    registration: Mutex<Option<u32>>,
    listeners: Mutex<Vec<mpsc::Sender<()>>>,
}

impl<P: Platform> Hub<P> {
    pub(crate) fn new(platform: P) -> Self {
        Self {
            platform,
            registration: Mutex::new(None),
            listeners: Mutex::new(Vec::new()),
        }
    }

    pub(crate) fn network(self: &Arc<Self>) -> TailscaleNetwork {
        let snapshot = Arc::new(Mutex::new(None));
        TailscaleNetwork {
            monitor: Arc::new(Monitor {
                hub: self.clone(),
                snapshot: snapshot.clone(),
            }),
            // magicsock 在自身锁内同步调用；这里不能发起 Network Kit IPC。
            interface_addrs: Arc::new(move || {
                snapshot
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .clone()
                    .unwrap_or(Err(io::ErrorKind::NotConnected))
                    .map_err(io::Error::from)
            }),
        }
    }

    pub(crate) fn changed(&self) {
        // 注册与注销均可同步重入回调。只投递信号，不拿管理注册的锁，也不查询属性。
        for tx in self
            .listeners
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .iter()
        {
            let _ = tx.try_send(());
        }
    }

    fn subscribe(&self, tx: &mpsc::Sender<()>) -> io::Result<()> {
        let mut registration = self
            .registration
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        self.listeners
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(tx.clone());
        if registration.is_none() {
            match self.platform.register() {
                Ok(id) => *registration = Some(id),
                Err(error) => {
                    self.listeners
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .pop();
                    return Err(error);
                }
            }
        }
        Ok(())
    }

    fn unsubscribe(&self, tx: &mpsc::Sender<()>) {
        let mut registration = self
            .registration
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let mut listeners = self
            .listeners
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        listeners.retain(|listener| !listener.same_channel(tx));
        if !listeners.is_empty() {
            return;
        }
        drop(listeners);
        // 注销失败时系统可能仍持有回调。下次复用该注册，最后一个设备退出时再注销。
        if let Some(id) = *registration
            && self.platform.unregister(id).is_ok()
        {
            *registration = None;
        }
    }
}

type Snapshot = Arc<Mutex<Option<Result<Vec<InterfaceAddr>, io::ErrorKind>>>>;

struct Monitor<P> {
    hub: Arc<Hub<P>>,
    snapshot: Snapshot,
}

struct Subscription<P: Platform> {
    hub: Arc<Hub<P>>,
    snapshot: Snapshot,
    tx: mpsc::Sender<()>,
}

impl<P: Platform> Drop for Subscription<P> {
    fn drop(&mut self) {
        *self.snapshot.lock().unwrap_or_else(PoisonError::into_inner) = None;
        self.hub.unsubscribe(&self.tx);
    }
}

impl<P: Platform> LinkMonitor for Monitor<P> {
    fn watch(
        &self,
        mut shutdown: watch::Receiver<bool>,
    ) -> io::Result<(mpsc::Receiver<LinkChangeEvent>, LinkMonitorHandle)> {
        if *shutdown.borrow() || shutdown.has_changed().is_err() {
            return Err(io::ErrorKind::NotConnected.into());
        }
        let runtime = tokio::runtime::Handle::try_current().map_err(io::Error::other)?;
        let (tx, raw) = mpsc::channel(1);
        {
            let mut snapshot = self.snapshot.lock().unwrap_or_else(PoisonError::into_inner);
            if snapshot.is_some() {
                return Err(io::ErrorKind::AlreadyExists.into());
            }
            self.hub.subscribe(&tx)?;
            *snapshot = Some(Err(io::ErrorKind::WouldBlock));
        }
        let subscription = Subscription {
            hub: self.hub.clone(),
            snapshot: self.snapshot.clone(),
            tx,
        };
        // 第一份快照必须在首次绑定前可读。先注册可保留查询中途到达的切网信号。
        let initial = self.hub.platform.addresses()?;
        *self.snapshot.lock().unwrap_or_else(PoisonError::into_inner) = Some(Ok(initial));
        let (out, events) = mpsc::channel(1);
        let task = runtime.spawn(async move {
            let (settled, mut changes) = mpsc::channel(1);
            // 在外层统一处理取消，覆盖消费端退出、关闭信号发送端销毁和阻塞查询期间的关闭。
            let (_keep_alive, stop) = watch::channel(false);
            tokio::select! {
                biased;
                _ = shutdown.wait_for(|v| *v) => {},
                _ = out.closed() => {},
                _ = debounce(raw, settled, DEBOUNCE_SETTLE, DEBOUNCE_MAX_WAIT, stop) => {},
                _ = async {
                    while let Some(change) = changes.recv().await {
                        let hub = subscription.hub.clone();
                        let result = tokio::task::spawn_blocking(move || hub.platform.addresses()).await
                            .map_err(|_| io::ErrorKind::Other)
                            .and_then(|result| result.map_err(|error| error.kind()));
                        // 查询失败也要替换旧快照；先发布结果，再让设备重绑和刷新端点。
                        *subscription.snapshot.lock().unwrap_or_else(PoisonError::into_inner) = Some(result);
                        if out.send(change).await.is_err() { break; }
                    }
                } => {},
            }
        });
        Ok((events, LinkMonitorHandle::new(task)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Weak;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    #[test]
    fn vpn_and_malformed_addresses_never_become_underlay_endpoints() {
        assert!(physical_bearers(&[0, 1]));
        for bearers in [&[][..], &[1, 4], &[8], &[-1]] {
            assert!(!physical_bearers(bearers));
        }
        for name in ["", "lo", "tun0", "utun9", "vpn0", "tailscale0"] {
            assert!(physical_addresses(name, [("192.0.2.1", 24)].into_iter()).is_empty());
        }
        let addresses = physical_addresses(
            "wlan0",
            [
                ("", 0),
                ("bad", 16),
                ("::", 0),
                ("::1", 128),
                ("127.0.0.2", 8),
                ("224.0.0.1", 4),
                ("ff02::1", 16),
                ("255.255.255.255", 32),
                ("172.19.0.1", 30),
                ("::ffff:172.19.0.2", 126),
                ("fdfe:dcba:9876::1%3", 126),
                ("fdfe:dcba:9876::2", 126),
                ("fe80::1%wlan0", 64),
                ("192.0.2.4", 33),
                ("2001:db8::4", 129),
                ("::ffff:192.0.2.6", 120),
                ("2001:db8::6%wlan0", 64),
            ]
            .into_iter(),
        );
        assert_eq!(
            addresses
                .iter()
                .map(|a| (a.ip, a.prefix_len))
                .collect::<Vec<_>>(),
            [
                ("192.0.2.6".parse().unwrap(), 24),
                ("2001:db8::6".parse().unwrap(), 64)
            ]
        );
        assert!(
            addresses
                .iter()
                .all(|a| a.name == "wlan0" && a.up && !a.loopback_iface)
        );
    }

    struct Link {
        hub: Weak<Hub<Self>>,
        registrations: AtomicUsize,
        releases: AtomicUsize,
        reject_registration: AtomicBool,
        reject_release: AtomicBool,
        name: Mutex<io::Result<&'static str>>,
    }

    impl Link {
        fn hub() -> Arc<Hub<Link>> {
            Arc::new_cyclic(|hub| {
                Hub::new(Self {
                    hub: hub.clone(),
                    registrations: AtomicUsize::new(0),
                    releases: AtomicUsize::new(0),
                    reject_registration: AtomicBool::new(false),
                    reject_release: AtomicBool::new(false),
                    name: Mutex::new(Ok("")),
                })
            })
        }
    }

    impl Platform for Link {
        fn register(&self) -> io::Result<u32> {
            self.registrations.fetch_add(1, Ordering::Relaxed);
            self.hub.upgrade().unwrap().changed();
            if self.reject_registration.swap(false, Ordering::Relaxed) {
                return Err(io::ErrorKind::PermissionDenied.into());
            }
            Ok(0)
        }

        fn unregister(&self, id: u32) -> io::Result<()> {
            assert_eq!(id, 0);
            self.releases.fetch_add(1, Ordering::Relaxed);
            self.hub.upgrade().unwrap().changed();
            if self.reject_release.swap(false, Ordering::Relaxed) {
                return Err(io::ErrorKind::NotConnected.into());
            }
            Ok(())
        }

        fn addresses(&self) -> io::Result<Vec<InterfaceAddr>> {
            let name = self.name.lock().unwrap();
            let name = name.as_ref().map_err(io::Error::kind)?;
            Ok(physical_addresses(name, [("192.0.2.3", 24)].into_iter()))
        }
    }

    #[tokio::test(start_paused = true)]
    async fn devices_share_registration_but_have_independent_coalesced_events_and_teardown() {
        let hub = Link::hub();
        let first = hub.network();
        let second = hub.network();
        let (shutdown, first_stop) = watch::channel(false);
        let (second_shutdown, second_stop) = watch::channel(false);
        assert_eq!(hub.platform.registrations.load(Ordering::Relaxed), 0);
        let (mut first_events, _first_handle) = first.monitor.watch(first_stop).unwrap();
        let (mut second_events, second_handle) = second.monitor.watch(second_stop).unwrap();
        assert_eq!(hub.platform.registrations.load(Ordering::Relaxed), 1);
        assert!((first.interface_addrs)().unwrap().is_empty());
        assert!(first_events.recv().await.is_some());
        for name in ["wlan0", "rmnet0", ""] {
            *hub.platform.name.lock().unwrap() = Ok(name);
            for _ in 0..20 {
                hub.changed();
            }
            assert!(first_events.recv().await.is_some());
            assert!(second_events.recv().await.is_some());
            for network in [&first, &second] {
                let addresses = (network.interface_addrs)().unwrap();
                assert_eq!(
                    addresses
                        .first()
                        .map(|a| a.name.as_str())
                        .unwrap_or_default(),
                    name
                );
            }
            assert!(first_events.try_recv().is_err());
            assert!(second_events.try_recv().is_err());
        }
        drop(second_handle);
        assert!(second_events.recv().await.is_none());
        assert!((second.interface_addrs)().is_err());
        assert_eq!(hub.platform.releases.load(Ordering::Relaxed), 0);
        drop(second_shutdown);
        *hub.platform.name.lock().unwrap() = Ok("wlan0");
        hub.changed();
        assert!(first_events.recv().await.is_some());
        assert!(!(first.interface_addrs)().unwrap().is_empty());
        *hub.platform.name.lock().unwrap() = Err(io::ErrorKind::PermissionDenied.into());
        hub.changed();
        assert!(first_events.recv().await.is_some());
        assert_eq!(
            (first.interface_addrs)().unwrap_err().kind(),
            io::ErrorKind::PermissionDenied
        );
        shutdown.send(true).unwrap();
        assert!(first_events.recv().await.is_none());
        assert_eq!(hub.platform.releases.load(Ordering::Relaxed), 1);
    }

    #[tokio::test(start_paused = true)]
    async fn startup_failure_rolls_back_and_failed_unregistration_reuses_same_id() {
        let hub = Link::hub();
        let network = hub.network();
        let (shutdown, stop) = watch::channel(false);
        hub.platform
            .reject_registration
            .store(true, Ordering::Relaxed);
        assert_eq!(
            network.monitor.watch(stop.clone()).unwrap_err().kind(),
            io::ErrorKind::PermissionDenied
        );
        assert_eq!(hub.platform.releases.load(Ordering::Relaxed), 0);
        *hub.platform.name.lock().unwrap() = Err(io::ErrorKind::NetworkDown.into());
        hub.platform.reject_release.store(true, Ordering::Relaxed);
        assert_eq!(
            network.monitor.watch(stop.clone()).unwrap_err().kind(),
            io::ErrorKind::NetworkDown
        );
        assert_eq!(hub.platform.releases.load(Ordering::Relaxed), 1);

        *hub.platform.name.lock().unwrap() = Ok("rmnet0");
        let (mut events, _handle) = network.monitor.watch(stop.clone()).unwrap();
        assert_eq!(
            network.monitor.watch(stop).unwrap_err().kind(),
            io::ErrorKind::AlreadyExists
        );
        assert_eq!((network.interface_addrs)().unwrap()[0].name, "rmnet0");
        assert_eq!(hub.platform.registrations.load(Ordering::Relaxed), 2);
        drop(shutdown);
        assert!(events.recv().await.is_none());
        assert_eq!(hub.platform.releases.load(Ordering::Relaxed), 2);
    }
}
