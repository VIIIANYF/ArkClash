use std::{convert::Infallible, sync::Arc, time::Duration};

use ark_ctrl::{EventBus, SocketSessions, SocketUpgrade};
use axum::{body::Body, response::IntoResponse};
use hyper::{server::conn::http1, service::service_fn};
use hyper_util::rt::TokioIo;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt, DuplexStream, duplex},
    time::{advance, timeout},
};
use tokio_util::sync::CancellationToken;

#[tokio::test]
async fn saturation_drops_new_events_only_for_the_slow_subscriber() {
    let bus = EventBus::default();
    let mut slow = bus.subscribe(1);
    let mut fast = bus.subscribe(1);
    for n in 0..32 {
        bus.emit(&serde_json::json!({"sequence": n}));
        assert_eq!(
            fast.recv().await.unwrap().as_str(),
            format!(r#"{{"sequence":{n}}}"#)
        );
    }
    assert_eq!(slow.recv().await.unwrap().as_str(), r#"{"sequence":0}"#);
    bus.emit_raw(" {\"raw\":true} ");
    assert_eq!(slow.recv().await.unwrap().as_str(), " {\"raw\":true} ");
    bus.shutdown().await;
    assert!(fast.recv().await.is_none());
    assert!(slow.recv().await.is_none());
    assert!(bus.subscribe(1).recv().await.is_none());
}

const KEY: &str = "dGhlIHNhbXBsZSBub25jZQ==";

#[tokio::test(start_paused = true)]
async fn shutdown_can_retire_a_subscription_while_http_still_owns_the_socket() {
    let bus = EventBus::default();
    let (mut client, server) = duplex(512);
    let request = format!(
        "GET /arkclash/events HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {KEY}\r\n\r\n"
    );
    client.write_all(request.as_bytes()).await.unwrap();
    let service = service_fn(|request| async {
        let response = bus.serve(request.map(Body::new)).unwrap();
        // 尚未返回握手响应，等待 hyper 交接 socket 会死锁。
        timeout(Duration::from_secs(1), bus.shutdown())
            .await
            .unwrap();
        Ok::<_, Infallible>(response)
    });
    let connection = http1::Builder::new()
        .serve_connection(TokioIo::new(server), service)
        .with_upgrades();
    timeout(Duration::from_secs(2), connection)
        .await
        .unwrap()
        .unwrap();
    let mut response = String::new();
    timeout(Duration::from_secs(1), client.read_to_string(&mut response))
        .await
        .unwrap()
        .unwrap();
    assert!(response.starts_with("HTTP/1.1 101 "));
}

async fn handshake(bus: &Arc<EventBus>, connection: &str, key: &str) -> DuplexStream {
    exchange(connection, key, |req| bus.serve(req).into_response()).await
}

async fn exchange(
    connection: &str,
    key: &str,
    route: impl Fn(axum::extract::Request) -> axum::response::Response,
) -> DuplexStream {
    // 走真实 HTTP/1.1 升级，不绑定端口；512 字节的传输窗口可以确定性制造写背压。
    let (mut client, server) = duplex(512);
    let request = format!(
        "GET /arkclash/events HTTP/1.1\r\nHost: localhost\r\nConnection: {connection}\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {key}\r\n\r\n"
    );
    client.write_all(request.as_bytes()).await.unwrap();
    let service = service_fn(|request| {
        let response = route(request.map(Body::new));
        std::future::ready(Ok::<_, Infallible>(response))
    });
    let connection = http1::Builder::new()
        .keep_alive(false)
        .serve_connection(TokioIo::new(server), service)
        .with_upgrades();
    timeout(Duration::from_secs(1), connection)
        .await
        .unwrap()
        .unwrap();
    client
}

async fn open(bus: &Arc<EventBus>) -> DuplexStream {
    let mut client = handshake(bus, "keep-alive, Upgrade", KEY).await;
    let mut headers = Vec::new();
    while !headers.ends_with(b"\r\n\r\n") {
        headers.push(client.read_u8().await.unwrap());
    }
    let headers = String::from_utf8(headers).unwrap();
    assert!(headers.starts_with("HTTP/1.1 101 "));
    assert!(headers.contains("s3pPLMBiTxaQ9kYGzzhZRbK+xOo="));
    client
}

#[tokio::test(start_paused = true)]
async fn handshake_failures_use_controller_json() {
    let bus = Arc::new(EventBus::default());
    for (connection, key) in [
        ("Upgrade", "bad!"),
        ("Upgrade", "c2hvcnQ="),
        ("not-upgrade", KEY),
    ] {
        let mut client = handshake(&bus, connection, key).await;
        let mut response = String::new();
        client.read_to_string(&mut response).await.unwrap();
        assert!(response.starts_with("HTTP/1.1 400 "));
        assert!(response.contains(r#"{"message":"websocket handshake required"}"#));
    }
}

#[tokio::test(start_paused = true)]
async fn text_frame_lengths_and_partial_ping_do_not_block_push() {
    let bus = Arc::new(EventBus::default());
    let mut client = open(&bus).await;
    client
        .write_all(&[0x89, 0x82, 1, 2, 3, 4, b'o' ^ 1])
        .await
        .unwrap();
    tokio::task::yield_now().await;
    for size in [125, 126, 65535, 65536] {
        bus.emit_raw("x".repeat(size));
        assert_eq!(client.read_u8().await.unwrap(), 0x81);
        let length = client.read_u8().await.unwrap();
        match size {
            125 => assert_eq!(length, 125),
            126 | 65535 => {
                assert_eq!(length, 126);
                assert_eq!(client.read_u16().await.unwrap() as usize, size);
            }
            _ => {
                assert_eq!(length, 127);
                assert_eq!(client.read_u64().await.unwrap() as usize, size);
            }
        }
        let mut body = vec![0; size];
        client.read_exact(&mut body).await.unwrap();
        assert!(body.iter().all(|b| *b == b'x'));
    }
    client.write_all(&[b'k' ^ 2]).await.unwrap();
    let mut pong = [0; 4];
    client.read_exact(&mut pong).await.unwrap();
    assert_eq!(&pong, b"\x8a\x02ok");
    client.write_all(&[0x88, 0x80, 1, 2, 3, 4]).await.unwrap();
    let mut close = Vec::new();
    client.read_to_end(&mut close).await.unwrap();
    assert_eq!(close, [0x88, 0]);
    bus.shutdown().await;
}

#[tokio::test(start_paused = true)]
async fn data_frames_close_push_only_streams_with_protocol_error() {
    let bus = Arc::new(EventBus::default());
    for op in [0x81, 0x82] {
        let mut client = open(&bus).await;
        client
            .write_all(&[op, 0x81, 1, 2, 3, 4, b'x' ^ 1])
            .await
            .unwrap();
        let mut close = Vec::new();
        client.read_to_end(&mut close).await.unwrap();
        assert_eq!(close, [0x88, 2, 3, 234]);
    }
    bus.shutdown().await;
}

#[tokio::test(start_paused = true)]
async fn retiring_a_generation_interrupts_just_its_blocked_writer() {
    let sessions = SocketSessions::default();
    let old = CancellationToken::new();
    let mut client = exchange("Upgrade", KEY, |req| {
        let frames = futures_util::stream::iter(["x".repeat(64 << 10).into()]);
        sessions
            .serve_cancellable(
                SocketUpgrade::new(req, "invalid").unwrap(),
                frames,
                old.clone(),
            )
            .unwrap()
    })
    .await;
    let mut data = Vec::new();
    while !data.ends_with(b"\r\n\r\n") {
        data.push(client.read_u8().await.unwrap());
    }
    assert_eq!(client.read_u8().await.unwrap(), 0x81);
    old.cancel();
    let n = timeout(Duration::from_secs(1), client.read_to_end(&mut data))
        .await
        .unwrap()
        .unwrap();
    assert!(n < 64 << 10);
    let mut current = exchange("Upgrade", KEY, |req| {
        let frames = futures_util::stream::iter(["current".into()]);
        sessions
            .serve(SocketUpgrade::new(req, "invalid").unwrap(), frames)
            .unwrap()
    })
    .await;
    data.clear();
    current.read_to_end(&mut data).await.unwrap();
    assert!(data.ends_with(b"\x81\x07current"));
    sessions.shutdown().await;
}

#[tokio::test(start_paused = true)]
async fn write_timeout_retires_a_stalled_socket_without_stopping_other_readers() {
    let bus = Arc::new(EventBus::default());
    let mut slow = open(&bus).await;
    let mut fast = bus.subscribe(1);
    bus.emit_raw("x".repeat(64 << 10));
    assert_eq!(slow.read_u8().await.unwrap(), 0x81);
    assert_eq!(fast.recv().await.unwrap().len(), 64 << 10);
    advance(Duration::from_secs(6)).await;
    let mut tail = Vec::new();
    timeout(Duration::from_secs(1), slow.read_to_end(&mut tail))
        .await
        .unwrap()
        .unwrap();
    assert!(tail.len() < 64 << 10);
    bus.emit_raw("next");
    assert_eq!(fast.recv().await.unwrap().as_str(), "next");
    bus.shutdown().await;
}

#[tokio::test(start_paused = true)]
async fn shutdown_joins_idle_and_blocked_upgrades_before_the_write_deadline() {
    let bus = Arc::new(EventBus::default());
    let mut blocked = open(&bus).await;
    bus.emit_raw("x".repeat(64 << 10));
    assert_eq!(blocked.read_u8().await.unwrap(), 0x81);
    let mut idle = open(&bus).await;
    timeout(Duration::from_secs(1), bus.shutdown())
        .await
        .unwrap();
    let mut data = Vec::new();
    assert_eq!(idle.read_to_end(&mut data).await.unwrap(), 0);
    assert!(blocked.read_to_end(&mut data).await.unwrap() < 64 << 10);
    let mut retired = handshake(&bus, "Upgrade", KEY).await;
    let mut response = String::new();
    retired.read_to_string(&mut response).await.unwrap();
    assert!(response.starts_with("HTTP/1.1 503 "));
}
