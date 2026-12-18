#![cfg(not(target_env = "ohos"))]
#![forbid(unsafe_code)]

use std::fs;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use ark_geo::{Error, Manager, Outcome, Phase, ResourceId, Settings, Snapshot, read_metadata};
use mahoro_core::{
    config::{RawConfig, parse_and_validate_at},
    stats::ConnectionManager,
    tunnel::Tunnel,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::time::timeout;
use tokio_stream::StreamExt;

#[path = "manager/download.rs"]
mod download;
#[path = "manager/reader.rs"]
mod reader;
#[path = "manager/scheduler.rs"]
mod scheduler;

const SITE: ResourceId = ResourceId::GeoSite;
const BOOT: &str = "fixture-boot";
const LIMIT: Duration = Duration::from_secs(5);
const RULES: &str = "rules: ['IP-CIDR,127.0.0.0/8,DIRECT,no-resolve', 'MATCH,REJECT']";

fn runtime(home: &Path, yaml: &str) -> (Arc<Tunnel>, Arc<RawConfig>) {
    let yaml = format!("mode: rule\nfind-process-mode: 'off'\n{yaml}\n");
    let config = parse_and_validate_at(yaml.as_bytes(), home).unwrap();
    let tunnel =
        Tunnel::from_validated_config_at(&config, None, ConnectionManager::new(), home).unwrap();
    (tunnel, Arc::new(config.raw))
}

async fn manager(home: &Path, settings: Settings) -> Manager {
    let (tunnel, raw) = runtime(home, RULES);
    Manager::new(home, BOOT, settings, tunnel, raw)
        .await
        .unwrap()
}

async fn listener() -> TcpListener {
    TcpListener::bind("127.0.0.1:0").await.unwrap()
}

fn settings(server: &TcpListener) -> Settings {
    let base = format!("http://{}", server.local_addr().unwrap());
    Settings {
        auto_update: false,
        interval_hours: 1,
        urls: ark_geo::Urls {
            mmdb: format!("{base}/mmdb"),
            asn: format!("{base}/asn"),
            geoip: format!("{base}/geoip"),
            geosite: format!("{base}/geosite"),
        },
        ..Default::default()
    }
}

async fn accept(server: &TcpListener) -> (TcpStream, String) {
    timeout(LIMIT, async {
        let (mut peer, _) = server.accept().await.unwrap();
        let mut head = Vec::new();
        while !head.ends_with(b"\r\n\r\n") {
            assert!(head.len() < 8192);
            head.push(peer.read_u8().await.unwrap());
        }
        let head = String::from_utf8(head).unwrap().to_lowercase();
        assert!(!head.contains("authorization:") && !head.contains("referer:"));
        (peer, head)
    })
    .await
    .unwrap()
}

async fn ok(mut peer: TcpStream, data: &[u8]) {
    let head = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n", data.len());
    peer.write_all(head.as_bytes()).await.unwrap();
    peer.write_all(data).await.unwrap();
}

async fn closed(mut peer: TcpStream) {
    let end = timeout(LIMIT, peer.read(&mut [0])).await.unwrap().unwrap();
    assert_eq!(end, 0);
}

async fn until(manager: &Manager, condition: impl Fn(&Snapshot) -> bool) -> Arc<Snapshot> {
    let mut stream = manager.subscribe().unwrap();
    timeout(LIMIT, async {
        loop {
            let snapshot = stream.next().await.unwrap();
            if condition(&snapshot) {
                return snapshot;
            }
        }
    })
    .await
    .unwrap()
}

async fn done(manager: &Manager) -> Arc<Snapshot> {
    until(manager, |s| {
        s.items.iter().all(|item| item.phase == Phase::Idle)
    })
    .await
}

fn site(domain: &str) -> Vec<u8> {
    let len = u8::try_from(domain.len()).unwrap();
    let mut bytes = vec![10, len + 10, 10, 2, b'C', b'N', 18, len + 4, 8, 3, 18, len];
    bytes.extend_from_slice(domain.as_bytes());
    bytes
}

fn geoip(last: u8) -> Vec<u8> {
    vec![
        10, 14, 10, 2, b'C', b'N', 18, 8, 10, 4, 192, 0, 2, last, 16, 32,
    ]
}

async fn advance(duration: Duration) {
    tokio::time::pause();
    tokio::time::advance(duration).await;
    tokio::time::resume();
}
