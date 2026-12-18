use std::io;
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};

// 高 32 位为切网代次，低 32 位为正数 netId，0 表示尚未查询。
const GENERATION: u64 = 1 << 32;
const ID_MASK: u64 = GENERATION - 1;

pub(crate) struct DefaultNetwork {
    entry: AtomicU64,
    refresh: Mutex<()>,
}

impl DefaultNetwork {
    pub(crate) const fn new() -> Self {
        Self {
            entry: AtomicU64::new(0),
            refresh: Mutex::new(()),
        }
    }

    pub(crate) fn invalidate(&self) {
        // 系统可在注册或查询期间同步回调；这里不能取锁或重入 Network Kit。
        self.entry
            .update(Ordering::AcqRel, Ordering::Acquire, |old| {
                (old & !ID_MASK).wrapping_add(GENERATION)
            });
    }

    pub(crate) fn protect(
        &self,
        watched: bool,
        read: impl Fn() -> io::Result<i32>,
        bind: impl Fn(i32) -> io::Result<()>,
    ) -> io::Result<()> {
        if !watched {
            return bind(positive_id(read()?)?);
        }
        let (entry, cached) = self.resolve(&read)?;
        let attempt = |entry: u64| {
            bind(entry as i32).inspect_err(|_| {
                // 慢返回的失败不能清掉新网络的句柄，即使系统复用了同一 netId。
                let _ = self.entry.compare_exchange(
                    entry,
                    entry & !ID_MASK,
                    Ordering::AcqRel,
                    Ordering::Acquire,
                );
            })
        };
        match attempt(entry) {
            Err(_) if cached => attempt(self.resolve(&read)?.0),
            result => result,
        }
    }

    fn resolve(&self, read: &impl Fn() -> io::Result<i32>) -> io::Result<(u64, bool)> {
        let entry = self.entry.load(Ordering::Acquire);
        if entry & ID_MASK != 0 {
            return Ok((entry, true));
        }
        let _guard = self.refresh.lock().unwrap_or_else(|e| e.into_inner());
        let generation = self.entry.load(Ordering::Acquire);
        if generation & ID_MASK != 0 {
            return Ok((generation, true));
        }
        let entry = generation | positive_id(read()?)? as u64;
        self.entry
            .compare_exchange(generation, entry, Ordering::AcqRel, Ordering::Acquire)
            .map_err(|_| io::Error::other("default network changed during lookup"))?;
        Ok((entry, false))
    }
}

fn positive_id(id: i32) -> io::Result<i32> {
    if id <= 0 {
        return Err(io::ErrorKind::NetworkUnreachable.into());
    }
    Ok(id)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;
    use std::sync::Barrier;
    use std::sync::atomic::AtomicUsize;

    #[test]
    fn concurrent_sockets_share_lookup_but_each_must_bind() {
        let network = DefaultNetwork::new();
        let start = Barrier::new(8);
        let queries = AtomicUsize::new(0);
        let binds = AtomicUsize::new(0);
        std::thread::scope(|scope| {
            for _ in 0..8 {
                scope.spawn(|| {
                    start.wait();
                    network
                        .protect(
                            true,
                            || {
                                queries.fetch_add(1, Ordering::Relaxed);
                                Ok(91)
                            },
                            |id| {
                                assert_eq!(id, 91);
                                binds.fetch_add(1, Ordering::Relaxed);
                                Ok(())
                            },
                        )
                        .unwrap();
                });
            }
        });
        assert_eq!(queries.into_inner(), 1);
        assert_eq!(binds.into_inner(), 8);
    }

    #[test]
    fn registration_failure_disables_reuse_and_missing_network_never_binds() {
        let network = DefaultNetwork::new();
        for id in [1, 2] {
            let bound = Cell::new(0);
            network
                .protect(
                    false,
                    || Ok(id),
                    |net| {
                        bound.set(net);
                        Ok(())
                    },
                )
                .unwrap();
            assert_eq!(bound.get(), id);
        }
        for watched in [true, false] {
            for id in [-1, 0] {
                assert!(network.protect(watched, || Ok(id), |_| panic!()).is_err());
            }
            let result = network.protect(
                watched,
                || Err(io::ErrorKind::PermissionDenied.into()),
                |_| panic!(),
            );
            assert_eq!(result.unwrap_err().kind(), io::ErrorKind::PermissionDenied);
        }
    }

    #[test]
    fn lookup_interrupted_by_network_change_is_not_used_or_published() {
        let network = DefaultNetwork::new();
        let result = network.protect(
            true,
            || {
                network.invalidate();
                Ok(1)
            },
            |_| panic!(),
        );
        assert!(result.is_err());
        let bound = Cell::new(0);
        network
            .protect(
                true,
                || Ok(2),
                |id| {
                    bound.set(id);
                    Ok(())
                },
            )
            .unwrap();
        assert_eq!(bound.get(), 2);
    }

    #[test]
    fn stale_handle_retries_once_and_never_allows_an_unbound_socket() {
        let network = DefaultNetwork::new();
        network.protect(true, || Ok(1), |_| Ok(())).unwrap();
        let calls = Cell::new(0);
        let result = network.protect(
            true,
            || Ok(2),
            |id| {
                calls.set(calls.get() + 1);
                assert_eq!(id, calls.get());
                Err(io::ErrorKind::PermissionDenied.into())
            },
        );
        assert_eq!(result.unwrap_err().kind(), io::ErrorKind::PermissionDenied);
        assert_eq!(calls.get(), 2);
        let bound = Cell::new(0);
        network
            .protect(
                true,
                || Ok(3),
                |id| {
                    bound.set(id);
                    Ok(())
                },
            )
            .unwrap();
        assert_eq!(bound.get(), 3);
    }

    #[test]
    fn late_failure_cannot_evict_a_reused_id_after_a_network_change() {
        let network = DefaultNetwork::new();
        network.protect(true, || Ok(7), |_| Ok(())).unwrap();
        let first = Cell::new(true);
        network
            .protect(
                true,
                || panic!(),
                |id| {
                    assert_eq!(id, 7);
                    if first.replace(false) {
                        network.invalidate();
                        network.protect(true, || Ok(7), |_| Ok(())).unwrap();
                        return Err(io::ErrorKind::NotConnected.into());
                    }
                    Ok(())
                },
            )
            .unwrap();
        assert!(!first.get());
    }
}
