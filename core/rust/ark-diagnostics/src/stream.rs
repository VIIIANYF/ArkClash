use std::sync::{Arc, Weak};

use ark_ctrl::{ApiError, SocketSessions, SocketUpgrade, Utf8Bytes};
use axum::{extract::Request, response::Response};
use futures_util::stream;
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use tokio_util::sync::CancellationToken;

use crate::logs::LogSession;
use crate::{
    Capture, ConnectionsFrame, DnsFrame, Hub, INVALID, Session, State, StatsSession, invalid, stale,
};

#[derive(Clone, Copy)]
pub enum Feed {
    Capture,
    Connections,
    Dns,
    Stats,
    Logs,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Query {
    expected_boot_id: String,
    expected_config_revision: Option<String>,
}

impl Feed {
    fn parse(self, raw: &str) -> Result<(String, u64), ApiError> {
        // serde_urlencoded 会原样接受非法百分号转义，不能因此忽略损坏的查询字段。
        let malformed = raw
            .as_bytes()
            .split(|&b| b == b'%')
            .skip(1)
            .any(|part| part.len() < 2 || !part[..2].iter().all(u8::is_ascii_hexdigit));
        if malformed || raw.contains(';') {
            return Err(invalid());
        }
        let query: Query = serde_urlencoded::from_str(raw).map_err(|_| invalid())?;
        if query.expected_boot_id.trim().is_empty() {
            return Err(invalid());
        }
        let revision = if matches!(self, Feed::Capture | Feed::Logs) {
            0
        } else {
            query
                .expected_config_revision
                .filter(|value| value.bytes().all(|byte| byte.is_ascii_digit()))
                .and_then(|value| value.parse::<u64>().ok())
                .filter(|&value| value != 0)
                .ok_or_else(invalid)?
        };
        Ok((query.expected_boot_id, revision))
    }
}

enum SocketFeed {
    Pending {
        state: Weak<Mutex<State>>,
        boot_id: String,
        cancel: CancellationToken,
    },
    Capture(Capture),
    Connections(Session<ConnectionsFrame>),
    Dns(Session<DnsFrame>),
    Stats(StatsSession),
    Logs(LogSession),
}

fn encode(frame: &impl Serialize) -> Option<Utf8Bytes> {
    serde_json::to_string(frame).ok().map(Into::into)
}

impl SocketFeed {
    fn cancellation(&self) -> CancellationToken {
        match self {
            Self::Pending { cancel, .. } => cancel.clone(),
            Self::Capture(lease) => lease.cancellation(),
            Self::Connections(page) => page.cancellation(),
            Self::Dns(page) => page.cancellation(),
            Self::Stats(page) => page.cancellation(),
            Self::Logs(page) => page.cancellation(),
        }
    }

    async fn next(&mut self) -> Option<Utf8Bytes> {
        match self {
            Self::Pending {
                state,
                boot_id,
                cancel,
            } => {
                // 升级成功后才首次拉帧。失败的握手不能挤掉仍在采集的接收端。
                let hub = Hub {
                    state: state.upgrade()?,
                };
                let mut state = hub.state.lock();
                let boot = state.boot(boot_id).ok()?;
                if cancel.is_cancelled() {
                    return None;
                }
                *self = Self::Capture(hub.acquire(boot, cancel.clone()));
                Some("ready".into())
            }
            Self::Capture(lease) => {
                lease.cancellation().cancelled().await;
                None
            }
            Self::Connections(page) => encode(&page.next_frame().await?),
            Self::Dns(page) => encode(&page.next_frame().await?),
            Self::Stats(page) => encode(&page.next_frame().await?),
            Self::Logs(page) => encode(&page.next_frame().await?),
        }
    }
}

impl Hub {
    /// controller 鉴权之后调用。每次仅在 socket 可写时取下一帧，序列化不持有采集锁。
    pub fn serve(
        &self,
        feed: Feed,
        request: Request,
        sockets: &SocketSessions,
    ) -> Result<Response, ApiError> {
        let (boot_id, revision) = feed.parse(request.uri().query().unwrap_or_default())?;
        let upgrade = SocketUpgrade::new(request, INVALID)?;
        let (guard, stop) = {
            let mut state = self.state.lock();
            let group = match feed {
                Feed::Capture => &state.boot(&boot_id)?.capture_group,
                Feed::Logs => &state.boot(&boot_id)?.log_group,
                _ => {
                    &state
                        .runtime(&boot_id, revision)?
                        .data
                        .as_ref()
                        .unwrap()
                        .group
                }
            };
            (group.tasks.token(), group.stop.clone())
        };
        let page = match feed {
            Feed::Capture => SocketFeed::Pending {
                state: Arc::downgrade(&self.state),
                boot_id,
                cancel: stop.child_token(),
            },
            Feed::Connections => SocketFeed::Connections(self.connections(&boot_id, revision)?),
            Feed::Dns => SocketFeed::Dns(self.dns(&boot_id, revision)?),
            Feed::Stats => SocketFeed::Stats(self.stats(&boot_id, revision)?),
            Feed::Logs => SocketFeed::Logs(self.logs(&boot_id)?),
        };
        if stop.is_cancelled() {
            return Err(stale());
        }
        let cancel = page.cancellation();
        let frames = stream::unfold((page, guard), |(mut page, guard)| async move {
            let text = page.next().await?;
            Some((text, (page, guard)))
        });
        sockets.serve_cancellable(upgrade, frames, cancel)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn malformed_query_and_ambiguous_identity_cannot_subscribe() {
        for query in [
            "expectedBootId=boot&expectedConfigRevision=1&expectedBootId=other",
            "expectedBootId=boot&expectedConfigRevision=1&expectedConfigRevision=1",
            "expectedBootId=boot&expectedConfigRevision=1&bad=%zz",
            "expectedBootId=boot&expectedConfigRevision=1;bad=1",
            "expectedBootId=%20%09&expectedConfigRevision=1",
            "expectedBootId=boot&expectedConfigRevision=%2b1",
            "expectedBootId=boot&expectedConfigRevision=0",
            "expectedBootId=boot&expectedConfigRevision=18446744073709551616",
            "expectedBootId=boot",
        ] {
            let rejected = Feed::Stats.parse(query).unwrap_err();
            assert_eq!(rejected.message, INVALID);
        }
        assert_eq!(
            Feed::Capture.parse("expectedBootId=pre%20warm").unwrap().0,
            "pre warm"
        );
    }
}
