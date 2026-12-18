use super::*;
use std::convert::Infallible;

use ark_ctrl::SocketSessions;
use axum::body::Body;
use hyper::{server::conn::http1, service::service_fn};
use hyper_util::rt::TokioIo;
use tokio::io::duplex;
use tokio_tungstenite::client_async;

#[tokio::test]
async fn websocket_delivers_first_frame_crosses_reload_and_stops_at_boot_boundary() {
    timeout(LIMIT, async {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path();
        let hub = Hub::new();
        let sessions = SocketSessions::default();
        let empty = build(home, "rules: ['MATCH,DIRECT']");
        hub.reset(identity(home, 1), empty.clone()).await;
        let (client, server) = duplex(1024);
        let service = service_fn(|req| {
            let response = hub.serve(&sessions, req.map(Body::new)).unwrap();
            std::future::ready(Ok::<_, Infallible>(response))
        });
        let connection = http1::Builder::new()
            .serve_connection(TokioIo::new(server), service)
            .with_upgrades();
        let (handshake, served) = tokio::join!(
            client_async("ws://localhost/arkclash/providers/events", client),
            connection
        );
        served.unwrap();
        let (mut ws, response) = handshake.unwrap();
        assert_eq!(response.status(), 101);
        let first = ws.next().await.unwrap().unwrap();
        let event: Value = serde_json::from_str(first.to_text().unwrap()).unwrap();
        assert_eq!(event["type"], "providers");
        assert_eq!(event["snapshot"]["bootId"], "boot");
        assert_eq!(event["snapshot"]["items"], serde_json::json!([]));
        hub.invalidate().await;
        let next = build(
            home,
            "rule-providers:\n  set: {type: inline, behavior: domain, payload: [now.test]}\n",
        );
        hub.reset(identity(home, 2), next).await;
        let second = ws.next().await.unwrap().unwrap();
        let event: Value = serde_json::from_str(second.to_text().unwrap()).unwrap();
        assert_eq!(event["snapshot"]["profile"], "profile-2");
        assert_eq!(event["snapshot"]["items"][0]["count"], 1);
        hub.close().await;
        hub.reset(identity(home, 3), empty).await;
        assert!(!matches!(ws.next().await, Some(Ok(message)) if message.is_text()));
        sessions.shutdown().await;
        hub.close().await;
    })
    .await
    .unwrap();
}
