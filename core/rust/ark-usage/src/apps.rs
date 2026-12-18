use std::{net::SocketAddr, sync::Arc, time::Duration};

use ark_ctrl::Commands;
use http::StatusCode;
use mahoro_common::metadata::{InboundType, Metadata, Network};
use serde::{Deserialize, Serialize};
use tokio::{
    sync::mpsc,
    time::{Instant, sleep_until},
};
use uuid::Uuid;

use crate::Session;

const QUEUE_SIZE: usize = 32;
const TIMEOUT: Duration = Duration::from_millis(750);

#[derive(Serialize)]
struct Endpoint {
    address: std::net::IpAddr,
    family: u8,
    port: u16,
}

impl From<SocketAddr> for Endpoint {
    fn from(addr: SocketAddr) -> Self {
        let address = addr.ip().to_canonical();
        Self {
            address,
            family: if address.is_ipv4() { 1 } else { 2 },
            port: addr.port(),
        }
    }
}

#[derive(Serialize)]
struct Request {
    protocol: Network,
    local: Endpoint,
    remote: Endpoint,
}

#[derive(Default, Deserialize)]
#[serde(default)]
struct Reply {
    bundle: String,
    disabled: bool,
}

pub(crate) struct Lookup {
    id: Uuid,
    request: Request,
    deadline: Instant,
}

pub(crate) fn queue() -> (mpsc::Sender<Lookup>, mpsc::Receiver<Lookup>) {
    mpsc::channel(QUEUE_SIZE)
}

pub(crate) fn enqueue(queue: &mpsc::Sender<Lookup>, id: Uuid, metadata: &Metadata) -> bool {
    if metadata.inbound_type != InboundType::Tun
        || !matches!(metadata.network, Network::Tcp | Network::Udp)
    {
        return false;
    }
    // fake-ip 与嗅探都可能改写目标；必须交付入站时的原始四元组。
    let (Some(local), Some(remote)) = (metadata.raw_src_addr, metadata.raw_dst_addr) else {
        return false;
    };
    if local.port() == 0 || remote.port() == 0 {
        return false;
    }
    queue
        .try_send(Lookup {
            id,
            request: Request {
                protocol: metadata.network,
                local: local.into(),
                remote: remote.into(),
            },
            deadline: Instant::now() + TIMEOUT,
        })
        .is_ok()
}

async fn resolve(session: &Session, commands: &Commands, lookup: &Lookup) -> Option<Reply> {
    // Commands 自身的超时从投递时开始，排队时间也要计入这里的总时限。
    if Instant::now() >= lookup.deadline {
        return None;
    }
    let body = serde_json::to_string(&lookup.request).ok()?;
    let reply = tokio::select! {
        biased;
        _ = session.cancel.cancelled() => return None,
        _ = sleep_until(lookup.deadline) => return None,
        result = commands.invoke("usage/connection-app", &body, &session.cancel) => result.ok()?,
    };
    if reply.status != StatusCode::OK || Instant::now() >= lookup.deadline {
        return None;
    }
    serde_json::from_slice(&reply.body).ok()
}

pub(crate) async fn run(
    session: &Session,
    commands: Arc<Commands>,
    mut queue: mpsc::Receiver<Lookup>,
) {
    loop {
        let lookup = tokio::select! {
            biased;
            _ = session.cancel.cancelled() => return,
            next = queue.recv() => match next {
                Some(lookup) => lookup,
                None => return,
            },
        };
        let reply = resolve(session, &commands, &lookup)
            .await
            .unwrap_or_default();
        let mut ledger = session.ledger.lock().unwrap();
        if session.cancel.is_cancelled() {
            return;
        }
        ledger.resolve(lookup.id, reply.bundle);
        if reply.disabled {
            ledger.disable_lookups();
            return;
        }
    }
}
