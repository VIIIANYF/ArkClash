use std::path::PathBuf;
use std::sync::Arc;

use futures_util::{StreamExt, future::BoxFuture, stream};
use tokio_util::sync::CancellationToken;

use crate::{
    BatchEntry, BatchResult, CONCURRENCY, Error, Generation, Hub, Item, Kind, Outcome, Phase,
    ReplaceRequest, Shared, Snapshot, UpdateRequest, candidate,
};

impl Hub {
    fn current(&self, boot_id: &str, config_revision: u64) -> Result<Arc<Generation>, Error> {
        if boot_id.is_empty() || config_revision == 0 {
            return Err(Error::InvalidRequest);
        }
        let state = self.shared.lock().unwrap();
        let active = state.active.as_ref().ok_or(Error::Unavailable)?;
        if active.id.boot_id != boot_id || active.id.config_revision != config_revision {
            return Err(Error::StaleConfig);
        }
        Ok(active.clone())
    }

    pub async fn update(
        &self,
        request: UpdateRequest,
        cancel: &CancellationToken,
    ) -> Result<Arc<Snapshot>, Error> {
        if request.name.is_empty() {
            return Err(Error::InvalidRequest);
        }
        let generation = self.current(&request.boot_id, request.config_revision)?;
        self.operate(&generation, request.kind, &request.name, None, cancel)
            .await
            .map(|(_, snapshot)| snapshot)
    }

    pub async fn replace(
        &self,
        request: ReplaceRequest,
        cancel: &CancellationToken,
    ) -> Result<Arc<Snapshot>, Error> {
        if request.name.is_empty() || request.candidate.as_os_str().is_empty() {
            return Err(Error::InvalidRequest);
        }
        let generation = self.current(&request.boot_id, request.config_revision)?;
        self.operate(
            &generation,
            request.kind,
            &request.name,
            Some(request.candidate),
            cancel,
        )
        .await
        .map(|(_, snapshot)| snapshot)
    }

    /// 单项失败不影响其余集合，结果按快照顺序排列。整批固定使用同一代隧道和并发池。
    pub async fn update_all(
        &self,
        boot_id: &str,
        config_revision: u64,
        cancel: &CancellationToken,
    ) -> Result<BatchResult, Error> {
        let generation = self.current(boot_id, config_revision)?;
        let targets: Vec<_> = {
            let state = self.shared.lock().unwrap();
            generation.check(cancel)?;
            state
                .items
                .iter()
                .filter(|item| item.updatable)
                .cloned()
                .collect()
        };
        let active = &generation;
        let mut entries = stream::iter(targets)
            .map(|item| async move {
                let result = self
                    .operate(active, item.kind, &item.name, None, cancel)
                    .await
                    .map(|(outcome, _)| outcome);
                BatchEntry {
                    kind: item.kind,
                    name: item.name.clone(),
                    result,
                }
            })
            .buffer_unordered(CONCURRENCY)
            .collect::<Vec<_>>()
            .await;
        entries.sort_unstable_by(|a, b| (a.kind, &a.name).cmp(&(b.kind, &b.name)));
        let mut state = self.shared.lock().unwrap();
        generation.check(cancel)?;
        Ok(BatchResult {
            snapshot: state.snapshot()?,
            entries,
        })
    }

    async fn operate(
        &self,
        generation: &Arc<Generation>,
        kind: Kind,
        name: &str,
        candidate: Option<PathBuf>,
        cancel: &CancellationToken,
    ) -> Result<(Outcome, Arc<Snapshot>), Error> {
        let (_guard, job) = {
            let mut state = self.shared.lock().unwrap();
            generation.check(cancel)?;
            let index = state
                .items
                .binary_search_by(|item| (item.kind, item.name.as_str()).cmp(&(kind, name)))
                .map_err(|_| Error::NotFound)?;
            let item = &mut state.items[index];
            if let Some(path) = &candidate {
                if !item.replaceable {
                    return Err(Error::NotReplaceable);
                }
                candidate::check_path(&generation.id.home_dir, path)?;
            } else if !item.updatable {
                return Err(Error::NotUpdatable);
            }
            if item.phase == Phase::Updating {
                return Err(Error::Busy);
            }
            let item = Arc::make_mut(item);
            item.phase = Phase::Updating;
            item.outcome = Outcome::None;
            item.error = "";
            let snapshot = state.publish();
            let flight = Flight {
                shared: self.shared.clone(),
                generation: generation.clone(),
                item: snapshot.items[index].clone(),
                index,
                finished: false,
            };
            // 即使 HTTP 调用方被丢弃，也必须等工作真正退出才可再次更新同一项。
            let cancel = cancel.child_token();
            let guard = cancel.clone().drop_guard();
            let job = generation.tasks.spawn(async move {
                let result = flight.run(candidate, &cancel).await;
                flight.finish(result)
            });
            (guard, job)
        };
        job.await.map_err(|_| Error::UpdateFailed)?
    }
}

impl Generation {
    fn check(&self, cancel: &CancellationToken) -> Result<(), Error> {
        if self.stop.is_cancelled() {
            Err(Error::StaleConfig)
        } else if cancel.is_cancelled() {
            Err(Error::Cancelled)
        } else {
            Ok(())
        }
    }
}

struct Flight {
    shared: Shared,
    generation: Arc<Generation>,
    item: Arc<Item>,
    index: usize,
    finished: bool,
}

impl Flight {
    async fn run(
        &self,
        candidate: Option<PathBuf>,
        cancel: &CancellationToken,
    ) -> Result<bool, Error> {
        let generation = &self.generation;
        let _permit = tokio::select! {
            biased;
            _ = generation.stop.cancelled() => return Err(Error::StaleConfig),
            _ = cancel.cancelled() => return Err(Error::Cancelled),
            permit = generation.slots.acquire() => permit.unwrap(),
        };
        let bytes = if let Some(path) = candidate {
            let home = generation.id.home_dir.clone();
            let item = self.item.clone();
            // 读文件和严格解析不能占用异步工作线程；阻塞任务结束前不归还并发槽。
            let data = tokio::task::spawn_blocking(move || {
                candidate::read(&home, &path, item.behavior, item.format)
            })
            .await
            .map_err(|_| Error::Io)??;
            Some(data)
        } else {
            None
        };
        tokio::select! {
            biased;
            _ = generation.stop.cancelled() => Err(Error::StaleConfig),
            _ = cancel.cancelled() => Err(Error::Cancelled),
            result = self.apply(bytes) => result,
        }
    }

    async fn apply(&self, bytes: Option<Vec<u8>>) -> Result<bool, Error> {
        let tunnel = &self.generation.tunnel;
        let name = self.item.name.as_str();
        // 在提供者边界擦除协议栈的 Future 类型，四条路径只分配当前选择的一条。
        let replacing = bytes.is_some();
        let update: BoxFuture<'_, Result<bool, String>> = match (self.item.kind, bytes) {
            (Kind::Proxy, Some(data)) => {
                Box::pin(tunnel.proxy_providers()[name].replace_from_bytes(data))
            }
            (Kind::Rule, Some(data)) => {
                Box::pin(tunnel.rule_providers()[name].replace_from_bytes(data))
            }
            (Kind::Proxy, None) => {
                Box::pin(tunnel.proxy_providers()[name].update_with_changed(tunnel))
            }
            (Kind::Rule, None) => {
                Box::pin(tunnel.rule_providers()[name].update_with_changed(tunnel))
            }
        };
        update.await.map_err(|message| {
            if replacing {
                return Error::InvalidContent;
            }
            // Mahoro 的错误是字符串，可能包含 URL 和响应正文，绝不保留原文。
            if matches!(
                message.as_str(),
                "context deadline exceeded" | "operation timed out" | "connection timed out"
            ) || (message.starts_with("Get ")
                && message.ends_with(": net/http: TLS handshake timeout"))
            {
                Error::Timeout
            } else {
                Error::UpdateFailed
            }
        })
    }

    fn finish(mut self, result: Result<bool, Error>) -> Result<(Outcome, Arc<Snapshot>), Error> {
        let mut state = self.shared.lock().unwrap();
        self.finished = true;
        if self.generation.stop.is_cancelled() {
            return Err(Error::StaleConfig);
        }
        let (outcome, error) = match result {
            Ok(true) => (Outcome::Updated, ""),
            Ok(false) => (Outcome::Unchanged, ""),
            Err(Error::Cancelled) => (Outcome::None, ""),
            Err(error) => (Outcome::Failed, error.code()),
        };
        let item = &mut state.items[self.index];
        Item::refresh(item, &self.generation.tunnel);
        let item = Arc::make_mut(item);
        item.phase = Phase::Idle;
        item.outcome = outcome;
        item.error = error;
        let snapshot = state.publish();
        result.map(|_| (outcome, snapshot))
    }
}

impl Drop for Flight {
    fn drop(&mut self) {
        if !self.finished {
            let mut state = self.shared.lock().unwrap();
            if !self.generation.stop.is_cancelled() {
                let item = Arc::make_mut(&mut state.items[self.index]);
                item.phase = Phase::Idle;
                item.outcome = Outcome::Failed;
                item.error = Error::UpdateFailed.code();
                state.publish();
            }
        }
    }
}
