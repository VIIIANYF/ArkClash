#![forbid(unsafe_code)]

use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use ark_providers::{Error, Hub, Identity, Kind, Outcome, Phase, ReplaceRequest, UpdateRequest};
use futures_util::StreamExt;
use mahoro_core::config::parse_and_validate_at;
use mahoro_core::stats::ConnectionManager;
use mahoro_core::tunnel::Tunnel;
use serde_json::Value;
use tokio::time::timeout;
use tokio_util::sync::CancellationToken;

#[path = "runtime/local.rs"]
mod local;
#[path = "runtime/remote.rs"]
mod remote;
#[path = "runtime/socket.rs"]
mod socket;

const LIMIT: Duration = Duration::from_secs(5);
const ONE: &str = "proxies: [{name: one, type: direct}]\n";
const TWO: &str = "proxies: [{name: two, type: direct}, {name: three, type: direct}]\n";

fn identity(home: &Path, config_revision: u64) -> Identity {
    Identity {
        boot_id: "boot".into(),
        config_revision,
        profile: format!("profile-{config_revision}"),
        home_dir: home.to_owned(),
    }
}

fn build(home: &Path, yaml: &str) -> Arc<Tunnel> {
    let config = parse_and_validate_at(yaml.as_bytes(), home).unwrap();
    Tunnel::from_validated_config_at(&config, None, ConnectionManager::new(), home).unwrap()
}

fn update(kind: Kind, name: &str) -> UpdateRequest {
    UpdateRequest {
        boot_id: "boot".into(),
        config_revision: 1,
        kind,
        name: name.into(),
    }
}

fn replace(kind: Kind, name: &str, file: &Path) -> ReplaceRequest {
    ReplaceRequest {
        boot_id: "boot".into(),
        config_revision: 1,
        kind,
        name: name.into(),
        candidate: file.to_owned(),
    }
}

async fn frame(
    stream: &mut (impl futures_util::Stream<Item = ark_ctrl::Utf8Bytes> + Unpin),
) -> Value {
    let text = timeout(LIMIT, stream.next()).await.unwrap().unwrap();
    let mut event: Value = serde_json::from_str(text.as_str()).unwrap();
    assert_eq!(event["type"], "providers");
    event["snapshot"].take()
}
