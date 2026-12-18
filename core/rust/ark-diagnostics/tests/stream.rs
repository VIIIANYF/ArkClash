use std::convert::Infallible;
use std::sync::Arc;
use std::time::Duration;

use ark_ctrl::SocketSessions;
use ark_diagnostics::{Feed, Hub, Identity, logs::LogLevel};
use axum::{body::Body, http::StatusCode, response::IntoResponse};
use hyper::{server::conn::http1, service::service_fn};
use hyper_util::rt::TokioIo;
use mahoro_common::metadata::Metadata;
use mahoro_core::config::parse_and_validate;
use mahoro_core::stats::{ConnectionManager, NewTrackerParams};
use mahoro_core::tunnel::Tunnel;
use serde_json::Value;
use tokio::io::{AsyncReadExt, AsyncWriteExt, DuplexStream, duplex};
use tokio::time::{advance, timeout};

const SECOND: Duration = Duration::from_secs(1);

fn runtime() -> (Hub, Arc<Tunnel>) {
    let config =
        parse_and_validate(b"find-process-mode: 'off'\nrules: ['MATCH,REJECT']\n").unwrap();
    let tunnel = Tunnel::from_validated_config(&config, None, ConnectionManager::new()).unwrap();
    let hub = Hub::new();
    hub.start(Identity::new("a", 1), &tunnel);
    (hub, tunnel)
}

async fn handshake(
    hub: &Hub,
    sockets: &SocketSessions,
    feed: Feed,
    query: &str,
    code: u16,
) -> DuplexStream {
    let (mut client, server) = duplex(1024);
    let request = format!(
        "GET /?{query} HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive, Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
    );
    client.write_all(request.as_bytes()).await.unwrap();
    let service = service_fn(|request| {
        let response = hub
            .serve(feed, request.map(Body::new), sockets)
            .into_response();
        std::future::ready(Ok::<_, Infallible>(response))
    });
    let connection = http1::Builder::new()
        .keep_alive(false)
        .serve_connection(TokioIo::new(server), service)
        .with_upgrades();
    timeout(SECOND, connection).await.unwrap().unwrap();
    let mut headers = Vec::new();
    while !headers.ends_with(b"\r\n\r\n") {
        headers.push(client.read_u8().await.unwrap());
    }
    assert!(
        String::from_utf8(headers)
            .unwrap()
            .starts_with(&format!("HTTP/1.1 {code} "))
    );
    client
}

async fn open(hub: &Hub, sockets: &SocketSessions, feed: Feed) -> DuplexStream {
    let query = match feed {
        Feed::Capture | Feed::Logs => "expectedBootId=a",
        _ => "expectedBootId=a&expectedConfigRevision=1",
    };
    handshake(hub, sockets, feed, query, 101).await
}

async fn text(client: &mut DuplexStream) -> Vec<u8> {
    timeout(SECOND * 2, async {
        assert_eq!(client.read_u8().await.unwrap(), 0x81);
        let size = match client.read_u8().await.unwrap() {
            126 => client.read_u16().await.unwrap() as usize,
            127 => client.read_u64().await.unwrap() as usize,
            n => n as usize,
        };
        let mut data = vec![0; size];
        client.read_exact(&mut data).await.unwrap();
        data
    })
    .await
    .unwrap()
}

async fn frame(client: &mut DuplexStream) -> Value {
    serde_json::from_slice(&text(client).await).unwrap()
}

async fn ping(client: &mut DuplexStream) {
    client
        .write_all(&[0x89, 0x81, 1, 2, 3, 4, b'x' ^ 1])
        .await
        .unwrap();
    let mut pong = [0; 3];
    timeout(SECOND, client.read_exact(&mut pong))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&pong, b"\x8a\x01x");
}

async fn eof(client: &mut DuplexStream) {
    assert_eq!(
        timeout(SECOND, client.read(&mut [0]))
            .await
            .unwrap()
            .unwrap(),
        0
    );
}

fn short(tunnel: &Tunnel, host: String) {
    tunnel
        .stats()
        .track(NewTrackerParams {
            metadata: Metadata {
                host,
                ..Default::default()
            },
            chains: vec![],
            provider_chains: vec![],
            rule: String::new(),
            rule_payload: String::new(),
            initial_upload: 3,
            initial_download: 5,
            push_to_manager: true,
        })
        .close();
}

#[tokio::test(start_paused = true)]
async fn capture_transfers_without_gaps_and_outlives_only_configuration_bound_streams() {
    let (hub, tunnel) = runtime();
    let sockets = SocketSessions::default();
    let mut old = open(&hub, &sockets, Feed::Capture).await;
    assert_eq!(text(&mut old).await, b"ready");
    short(&tunnel, "first.test".into());
    advance(SECOND * 3).await;
    ping(&mut old).await;
    let mut lease = open(&hub, &sockets, Feed::Capture).await;
    assert_eq!(text(&mut lease).await, b"ready");
    eof(&mut old).await;
    let mut page = open(&hub, &sockets, Feed::Connections).await;
    let first = frame(&mut page).await;
    assert_eq!(first["kind"], "snapshot");
    assert_eq!(first["recent"][0]["metadata"]["host"], "first.test");
    assert_eq!(first["live"], serde_json::json!([]));
    let mut stats = open(&hub, &sockets, Feed::Stats).await;
    assert_eq!(frame(&mut stats).await["opened"], 1);
    let mut dns = open(&hub, &sockets, Feed::Dns).await;
    assert_eq!(frame(&mut dns).await["records"], serde_json::json!([]));
    short(&tunnel, "second.test".into());
    let next = frame(&mut page).await;
    assert_eq!(next["seq"], 2);
    assert_eq!(next["sessionId"], first["sessionId"]);
    assert_eq!(next["opened"][0]["id"], next["closed"][0]);
    assert_eq!(next["traffic"][0]["download"], 5);
    assert_eq!(frame(&mut stats).await["opened"], 2);
    advance(SECOND * 3).await;
    ping(&mut stats).await;
    timeout(SECOND, hub.begin_reload().wait()).await.unwrap();
    eof(&mut page).await;
    eof(&mut stats).await;
    eof(&mut dns).await;
    ping(&mut lease).await;
    hub.end_reload(Identity::new("a", 2), &tunnel);
    short(&tunnel, "fresh.test".into());
    let mut page = handshake(
        &hub,
        &sockets,
        Feed::Connections,
        "expectedBootId=a&expectedConfigRevision=2",
        101,
    )
    .await;
    let snap = frame(&mut page).await;
    assert_eq!(snap["recent"].as_array().unwrap().len(), 1);
    assert_eq!(snap["recent"][0]["metadata"]["host"], "fresh.test");
    timeout(SECOND, hub.stop().wait()).await.unwrap();
    eof(&mut page).await;
    eof(&mut lease).await;
    sockets.shutdown().await;
}

#[tokio::test(start_paused = true)]
async fn invalid_streams_cannot_attach_and_retirement_interrupts_a_blocked_snapshot() {
    let (hub, tunnel) = runtime();
    let sockets = SocketSessions::default();
    for (feed, query, status) in [
        (Feed::Capture, "expectedBootId=old", 409),
        (Feed::Capture, "expectedBootId=a&expectedBootId=a", 400),
        (Feed::Logs, "expectedBootId=a", 403),
        (Feed::Stats, "expectedBootId=a", 400),
        (Feed::Dns, "expectedBootId=a&expectedConfigRevision=0", 400),
        (
            Feed::Connections,
            "expectedBootId=a&expectedConfigRevision=2",
            409,
        ),
    ] {
        let mut client = handshake(&hub, &sockets, feed, query, status).await;
        let error = frame_body(&mut client).await;
        assert!(error["message"].as_str().unwrap().starts_with("diagnostic"));
    }
    short(&tunnel, "not-captured.test".into());
    let _capture = hub.capture("a").unwrap();
    let mut first = open(&hub, &sockets, Feed::Connections).await;
    assert_eq!(frame(&mut first).await["recent"], serde_json::json!([]));
    first.write_all(&[0x88, 0x80, 1, 2, 3, 4]).await.unwrap();
    let mut close = vec![];
    timeout(SECOND, first.read_to_end(&mut close))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(close, [0x88, 0]);
    short(&tunnel, "x".repeat(64 << 10));
    let mut blocked = open(&hub, &sockets, Feed::Connections).await;
    assert_eq!(blocked.read_u8().await.unwrap(), 0x81);
    timeout(SECOND, hub.begin_reload().wait()).await.unwrap();
    let mut tail = vec![];
    assert!(blocked.read_to_end(&mut tail).await.unwrap() < 64 << 10);
    hub.stop().wait().await;
    let mut stopped = handshake(&hub, &sockets, Feed::Capture, "expectedBootId=a", 503).await;
    assert_eq!(
        frame_body(&mut stopped).await["message"],
        "diagnostics_not_ready"
    );
    sockets.shutdown().await;
}

async fn frame_body(client: &mut DuplexStream) -> Value {
    let mut body = vec![];
    timeout(SECOND, client.read_to_end(&mut body))
        .await
        .unwrap()
        .unwrap();
    serde_json::from_slice(&body).unwrap()
}

#[tokio::test(start_paused = true)]
async fn boot_scoped_log_pages_survive_reload_but_not_disable_or_restart() {
    let (hub, tunnel) = runtime();
    let sockets = SocketSessions::default();
    hub.configure_logs(true, true, LogLevel::Silent);
    let mut logs = open(&hub, &sockets, Feed::Logs).await;
    let first = frame(&mut logs).await;
    assert_eq!(first["configRevision"], 0);
    hub.begin_reload().wait().await;
    let mut identity = Identity::new("a", 2);
    identity.capture_logs = true;
    identity.log_level = LogLevel::Silent;
    hub.end_reload(identity, &tunnel);
    ping(&mut logs).await;
    assert_eq!(
        hub.clear_logs("old").unwrap_err().status,
        StatusCode::CONFLICT
    );
    hub.clear_logs("a").unwrap();
    let reset = frame(&mut logs).await;
    assert_eq!(reset["kind"], "reset");
    assert_eq!(reset["sessionId"], first["sessionId"]);
    assert_eq!(reset["logs"], serde_json::json!([]));
    timeout(
        SECOND,
        hub.configure_logs(false, true, LogLevel::Silent).wait(),
    )
    .await
    .unwrap();
    eof(&mut logs).await;
    hub.configure_logs(true, false, LogLevel::Silent);
    let mut fresh = open(&hub, &sockets, Feed::Logs).await;
    assert_ne!(frame(&mut fresh).await["sessionId"], first["sessionId"]);
    hub.start(Identity::new("b", 1), &tunnel).wait().await;
    eof(&mut fresh).await;
    hub.stop().wait().await;
    sockets.shutdown().await;
}
