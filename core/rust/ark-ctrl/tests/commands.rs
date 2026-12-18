use std::{sync::Arc, time::Duration};

use ark_ctrl::{ApiError, Commands};
use axum::{
    body::{Body, Bytes, to_bytes},
    extract::Request,
    http::{StatusCode, header},
    response::IntoResponse,
};
use futures_util::stream;
use tokio::{sync::mpsc, time::Instant};
use tokio_util::sync::CancellationToken;

fn post(path: &str, body: impl Into<Body>) -> Request {
    Request::post(path).body(body.into()).unwrap()
}

async fn check_error(
    result: Result<ark_ctrl::CommandReply, ApiError>,
    status: StatusCode,
    message: &str,
) {
    let response = result.into_response();
    assert_eq!(response.status(), status);
    assert_eq!(response.headers()[header::CONTENT_TYPE], "application/json");
    let bytes = to_bytes(response.into_body(), 128).await.unwrap();
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&bytes).unwrap(),
        serde_json::json!({"message": message})
    );
}

#[tokio::test(start_paused = true)]
async fn http_forwards_exact_body_and_allows_synchronous_napi_reply() {
    let commands = Arc::new(Commands::default());
    check_error(
        commands.forward(post("/arkclash/vpn/connect", "{}")).await,
        StatusCode::SERVICE_UNAVAILABLE,
        "command handler is not ready",
    )
    .await;
    let weak = Arc::downgrade(&commands);
    commands.set_dispatcher(Some(Arc::new(move |id, name, body| {
        let commands = weak.upgrade().unwrap();
        assert_eq!(name, "profiles/update");
        assert_eq!(body, " { \"revision\": \"9007199254740993\" }\n");
        commands.set_dispatcher(None);
        assert!(commands.reply(id, 202, r#"{"done":true}"#));
        assert!(!commands.reply(id, 503, "{}"));
    })));
    let response = commands
        .forward(post(
            "/arkclash/profiles/update?ignored=yes",
            " { \"revision\": \"9007199254740993\" }\n",
        ))
        .await
        .into_response();
    assert_eq!(response.status(), StatusCode::ACCEPTED);
    assert_eq!(response.headers()[header::CONTENT_TYPE], "application/json");
    assert_eq!(
        to_bytes(response.into_body(), 64).await.unwrap(),
        r#"{"done":true}"#
    );
    assert!(!commands.has_dispatcher());
}

#[tokio::test(start_paused = true)]
async fn rejects_oversized_or_truncated_commands_and_internal_paths_before_dispatch() {
    let commands = Arc::new(Commands::default());
    let weak = Arc::downgrade(&commands);
    commands.set_dispatcher(Some(Arc::new(move |id, name, body| {
        assert_eq!(name, "vpn/connect");
        assert_eq!(body.len(), 1 << 20);
        assert!(weak.upgrade().unwrap().reply(id, 204, ""));
    })));
    let mut valid = vec![b' '; 1 << 20];
    valid[..2].copy_from_slice(b"{}");
    let valid = Bytes::from(valid);
    let reply = commands
        .forward(post("/vpn/connect", valid.clone()))
        .await
        .unwrap();
    assert_eq!(reply.status, StatusCode::NO_CONTENT);
    let oversized = Body::from_stream(stream::iter([
        Ok::<_, std::io::Error>(valid),
        Ok(Bytes::from_static(b"!")),
    ]));
    for body in [oversized, Body::from("{}\0private"), Body::from(vec![0xff])] {
        check_error(
            commands
                .forward(post("/arkclash/vpn/disconnect", body))
                .await,
            StatusCode::BAD_REQUEST,
            "invalid command request",
        )
        .await;
    }
    for path in [
        "/arkclash/vpn/stalled",
        "/arkclash/vpn/proxy-health",
        "/usage/connection-app",
        "/profiles/a/b",
    ] {
        assert!(
            commands
                .forward(post(path, "{}"))
                .await
                .is_err_and(|e| e.status == StatusCode::NOT_FOUND)
        );
    }
}

fn tracked_commands() -> (Arc<Commands>, mpsc::UnboundedReceiver<i64>) {
    let commands = Arc::new(Commands::default());
    let (tx, rx) = mpsc::unbounded_channel();
    commands.set_dispatcher(Some(Arc::new(move |id, _, _| tx.send(id).unwrap())));
    (commands, rx)
}

#[tokio::test(start_paused = true)]
async fn deadlines_expire_independently_and_discard_late_replies() {
    let (commands, mut ids) = tracked_commands();
    let token = CancellationToken::new();
    for (name, millis) in [
        ("usage/connection-app", 750),
        ("vpn/stalled", 3000),
        ("vpn/proxy-health", 3000),
        ("profiles/add", 150_000),
    ] {
        let start = Instant::now();
        let result = if name == "profiles/add" {
            commands.forward(post("/arkclash/profiles/add", "{}")).await
        } else {
            commands.invoke(name, "{}", &token).await
        };
        let expected = Duration::from_millis(millis);
        assert!((expected..=expected + Duration::from_millis(1)).contains(&start.elapsed()));
        check_error(result, StatusCode::GATEWAY_TIMEOUT, "command timed out").await;
        assert!(!commands.reply(ids.try_recv().unwrap(), 200, "late"));
    }
}

#[tokio::test(start_paused = true)]
async fn cancellation_and_http_disconnect_retire_only_their_own_waiter() {
    let (commands, mut ids) = tracked_commands();
    let cancel = CancellationToken::new();
    let first = commands.invoke("usage/connection-app", "{}", &cancel);
    let second = commands.forward(post("/arkclash/vpn/disconnect", "{}"));
    let (first, second, ()) = tokio::join!(biased; first, second, async {
        let id1 = ids.recv().await.unwrap();
        let id2 = ids.recv().await.unwrap();
        cancel.cancel();
        assert!(commands.reply(id2, 409, "conflict"));
        assert_ne!(id1, id2);
    });
    assert!(first.is_err());
    assert_eq!(second.unwrap().status, StatusCode::CONFLICT);
    assert!(commands.invoke("vpn/stalled", "{}", &cancel).await.is_err());
    assert!(ids.try_recv().is_err());

    let request = tokio::spawn({
        let commands = commands.clone();
        async move {
            commands
                .forward(post("/arkclash/profiles/update", "{}"))
                .await
        }
    });
    let id = ids.recv().await.unwrap();
    request.abort();
    assert!(request.await.is_err_and(|e| e.is_cancelled()));
    assert!(!commands.reply(id, 200, "late"));
}

#[tokio::test(start_paused = true)]
async fn stopping_interrupts_body_and_reply_waits_and_isolates_next_boot() {
    let (commands, mut ids) = tracked_commands();
    let body = Body::from_stream(stream::pending::<Result<Bytes, std::io::Error>>());
    let (upload, reply, id) = tokio::join!(biased;
        commands.forward(post("/profiles/add", body)),
        commands.forward(post("/vpn/connect", "{}")),
        async {
            let id = ids.recv().await.unwrap();
            commands.shutdown();
            id
        }
    );
    for result in [upload, reply] {
        check_error(
            result,
            StatusCode::SERVICE_UNAVAILABLE,
            "command handler is not ready",
        )
        .await;
    }
    let weak = Arc::downgrade(&commands);
    commands.set_dispatcher(Some(Arc::new(move |next, _, _| {
        let commands = weak.upgrade().unwrap();
        assert!(!commands.reply(id, 200, "stale"));
        assert!(commands.reply(next, -1, "private"));
    })));
    check_error(
        commands.forward(post("/vpn/connect", "{}")).await,
        StatusCode::BAD_GATEWAY,
        "invalid command reply",
    )
    .await;
}
