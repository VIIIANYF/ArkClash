use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use ark_diagnostics::{Action, Close, Hub, Identity, RECENT_LIMIT};
use axum::{body::Body, http::StatusCode};
use mahoro_common::metadata::{InboundType, Metadata};
use mahoro_core::config::parse_and_validate;
use mahoro_core::stats::{
    ConnectionManager, ConnectionObserver, ConnectionTracker, DialFailure, NewTrackerParams,
};
use mahoro_core::tunnel::Tunnel;
use tokio::time::{advance, timeout};

const SECOND: Duration = Duration::from_secs(1);

fn tunnel() -> Arc<Tunnel> {
    let config =
        parse_and_validate(b"find-process-mode: 'off'\nrules: ['MATCH,REJECT']\n").unwrap();
    Tunnel::from_validated_config(&config, None, ConnectionManager::new()).unwrap()
}

fn track(tunnel: &Tunnel) -> Arc<ConnectionTracker> {
    tunnel.stats().track(NewTrackerParams {
        metadata: Metadata {
            host: "request.test".into(),
            inbound_type: InboundType::Tun,
            src_port: 43210,
            dst_port: 443,
            dst_ip: Some("2001:db8::1".parse().unwrap()),
            src_geo_ip: Some(vec!["ZZ".into()]),
            in_user: "private".into(),
            process: "private".into(),
            uid: 42,
            ..Default::default()
        },
        chains: vec!["REJECT".into()],
        provider_chains: vec![],
        rule: "Match".into(),
        rule_payload: String::new(),
        initial_upload: 0,
        initial_download: 3,
        push_to_manager: false,
    })
}

#[tokio::test(start_paused = true)]
async fn baseline_is_not_recent_and_short_lived_traffic_settles_twice() {
    let tunnel = tunnel();
    let hub = Hub::new();
    hub.start(Identity::new("a", 1), &tunnel);
    let baseline = track(&tunnel);
    let mut page = hub.connections("a", 1).unwrap();
    let snapshot = page.next_frame().await.unwrap();
    assert_eq!(snapshot.header.seq, 1);
    assert_eq!(snapshot.live.len(), 1);
    assert!(snapshot.recent.is_empty());
    let json = serde_json::to_value(snapshot).unwrap();
    assert_eq!(json["type"], "connections");
    assert_eq!(json["live"][0]["providerChains"], serde_json::json!([]));
    let metadata = &json["live"][0]["metadata"];
    assert_eq!(metadata["sourcePort"], "43210");
    assert_eq!(metadata["destinationIP"], "2001:db8::1");
    assert_eq!(metadata["destinationPort"], "443");
    assert_eq!(metadata["sourceGeoIP"][0], "ZZ");
    assert_eq!(metadata["destinationGeoIP"], serde_json::json!([]));
    assert!(!json.to_string().contains("private"));
    assert!(metadata.get("uid").is_none());
    let short = track(&tunnel);
    let id = short.id_string();
    short.record_upload(7);
    short.close();
    short.close();
    assert!(timeout(SECOND / 2, page.next_frame()).await.is_err());
    let delta = page.next_frame().await.unwrap();
    assert_eq!(delta.header.seq, 2);
    assert_eq!(delta.header.kind, "delta");
    assert_eq!(delta.opened.len(), 1);
    assert_eq!(delta.opened[0].id.as_ref(), id);
    assert_eq!(delta.traffic.len(), 1);
    assert_eq!(delta.traffic[0].upload, 7);
    assert_eq!(delta.closed.len(), 1);
    assert_eq!(delta.closed[0].as_ref(), id);
    short.record_upload(3);
    let weak = Arc::downgrade(&short);
    drop(short);
    let late = page.next_frame().await.unwrap();
    assert_eq!(late.traffic[0].upload, 10);
    let beat = page.next_frame().await.unwrap();
    assert!(beat.traffic.is_empty() && beat.opened.is_empty() && beat.closed.is_empty());
    assert!(weak.upgrade().is_some());
    page.next_frame().await.unwrap();
    assert!(weak.upgrade().is_none());
    baseline.close();
    assert_eq!(page.next_frame().await.unwrap().closed.len(), 1);
    hub.stop().wait().await;
    assert!(page.next_frame().await.is_none());
}

#[tokio::test(start_paused = true)]
async fn snapshots_do_not_advance_sampling_and_last_hidden_page_releases_trackers() {
    let tunnel = tunnel();
    let hub = Hub::new();
    hub.start(Identity::new("a", 1), &tunnel);
    let lease = hub.capture("a").unwrap();
    let hidden = track(&tunnel);
    hidden.record_download(6);
    hidden.close();
    let weak = Arc::downgrade(&hidden);
    drop(hidden);
    assert!(weak.upgrade().is_none());
    let active = track(&tunnel);
    let mut first = hub.connections("a", 1).unwrap();
    let snap = first.next_frame().await.unwrap();
    assert_eq!(snap.recent[0].download, 9);
    active.record_upload(12);
    let mut late = hub.connections("a", 1).unwrap();
    let snap = late.next_frame().await.unwrap();
    assert_eq!(snap.live[0].upload, 12);
    assert_eq!(snap.recent[1].upload, 12);
    assert_eq!(first.next_frame().await.unwrap().traffic[0].upload, 12);
    drop(first);
    active.close();
    active.record_download(19);
    let weak = Arc::downgrade(&active);
    drop(active);
    assert!(weak.upgrade().is_some());
    drop(late);
    assert!(weak.upgrade().is_none());
    let mut reopened = hub.connections("a", 1).unwrap();
    let snap = reopened.next_frame().await.unwrap();
    assert_eq!(snap.recent[1].download, 22);
    assert!(snap.live.is_empty());
    drop(lease);
    let tracker = track(&tunnel);
    tracker.close();
    assert_eq!(
        reopened.next_frame().await.unwrap().opened[0].id.as_ref(),
        tracker.id_string()
    );
    drop(reopened);
    track(&tunnel).close();
    let mut after_gap = hub.connections("a", 1).unwrap();
    assert!(after_gap.next_frame().await.unwrap().recent.is_empty());
    hub.stop().wait().await;
}

#[tokio::test(start_paused = true)]
async fn overflow_restores_final_state_and_does_not_bound_all_live_connections() {
    let tunnel = tunnel();
    let hub = Hub::new();
    hub.start(Identity::new("a", 1), &tunnel);
    let mut slow = hub.connections("a", 1).unwrap();
    slow.next_frame().await.unwrap();
    let trackers: Vec<_> = (0..RECENT_LIMIT + 105).map(|_| track(&tunnel)).collect();
    let reset = slow.next_frame().await.unwrap();
    assert_eq!(reset.header.kind, "reset");
    assert_eq!(reset.header.dropped, trackers.len() as u64);
    assert_eq!(reset.header.evicted, 105);
    assert_eq!(reset.live.len(), trackers.len());
    assert_eq!(reset.recent.len(), RECENT_LIMIT);
    assert_eq!(reset.recent[0].id.as_ref(), trackers[105].id_string());
    let mut late = hub.connections("a", 1).unwrap();
    let fresh = late.next_frame().await.unwrap();
    assert_eq!(fresh.header.dropped, 0);
    assert_eq!(fresh.header.evicted, 105);
    assert_ne!(fresh.header.session_id, reset.header.session_id);
    for tracker in &trackers {
        tracker.record_upload(17);
    }
    hub.close("a", 1, Close::All).unwrap();
    for page in [&mut slow, &mut late] {
        let frame = page.next_frame().await.unwrap();
        assert_eq!(frame.header.kind, "reset");
        assert_eq!(frame.header.evicted, 105);
        assert!(frame.live.is_empty());
        assert_eq!(frame.recent.len(), RECENT_LIMIT);
        assert!(frame.recent.iter().all(|row| row.upload == 17));
    }
    hub.stop().wait().await;
}

#[tokio::test(start_paused = true)]
async fn strict_actions_preserve_current_generation_and_clear_only_the_window() {
    let tunnel = tunnel();
    let hub = Hub::new();
    hub.start(Identity::new("a", 1), &tunnel);
    let mut stats = hub.stats("a", 1).unwrap();
    let mut page = hub.connections("a", 1).unwrap();
    page.next_frame().await.unwrap();
    let one = track(&tunnel);
    let other = track(&tunnel);
    let mut pending = hub.connections("a", 1).unwrap();
    let json = |fields: &str| {
        Body::from(format!(
            r#"{{"expectedBootId":"a","expectedConfigRevision":1,{fields}}}"#
        ))
    };
    for fields in [
        r#""scope":"one""#,
        r#""scope":"one","id":"""#,
        r#""scope":"one","id":17"#,
        r#""scope":"all","id":null"#,
        r#""scope":"all","id":"x""#,
        r#""scope":"all","extra":true"#,
        r#""scope":"all","scope":"one""#,
    ] {
        let err = hub
            .apply(Action::CloseConnections, json(fields))
            .await
            .unwrap_err();
        assert_eq!(err.status, StatusCode::BAD_REQUEST);
        assert_eq!(err.message, "diagnostics_invalid_request");
    }
    assert_eq!(
        hub.apply(Action::CloseConnections, Body::from(r#"["a",1,"all"]"#))
            .await
            .unwrap_err()
            .status,
        StatusCode::BAD_REQUEST
    );
    let oversized = format!(r#""scope":"all"{}"#, " ".repeat(4096));
    assert_eq!(
        hub.apply(Action::CloseConnections, json(&oversized))
            .await
            .unwrap_err()
            .status,
        StatusCode::BAD_REQUEST
    );
    for action in [Action::ClearConnections, Action::ClearDnsCache] {
        assert_eq!(
            hub.apply(action, json(r#""scope":"all""#))
                .await
                .unwrap_err()
                .status,
            StatusCode::BAD_REQUEST
        );
    }
    assert_eq!(
        hub.close("a", 2, Close::All).unwrap_err().status,
        StatusCode::CONFLICT
    );
    assert_eq!(
        hub.clear_connections("old", 1).unwrap_err().status,
        StatusCode::CONFLICT
    );
    assert_eq!(tunnel.stats().len(), 2);
    let initial = stats.next_frame().await.unwrap();
    assert_eq!((initial.live, initial.recent), (2, 2));
    let fields = format!(r#""scope":"one","id":"{}""#, one.id_string());
    for _ in 0..2 {
        hub.apply(Action::CloseConnections, json(&fields))
            .await
            .unwrap();
    }
    assert!(one.is_closed() && !other.is_closed());
    hub.apply(
        Action::ClearConnections,
        Body::from(r#"{"expectedBootId":"a","expectedConfigRevision":1}"#),
    )
    .await
    .unwrap();
    let reset = timeout(SECOND / 2, page.next_frame())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(reset.header.kind, "reset");
    assert!(reset.recent.is_empty());
    assert_eq!(reset.live[0].id.as_ref(), other.id_string());
    let snapshot = pending.next_frame().await.unwrap();
    assert_eq!(snapshot.header.kind, "snapshot");
    assert!(snapshot.recent.is_empty());
    assert_eq!(snapshot.live.len(), 1);
    let after = stats.next_frame().await.unwrap();
    assert_eq!((after.opened, after.recent, after.live), (2, 0, 1));
    other.close();
    assert_eq!(
        page.next_frame().await.unwrap().closed[0].as_ref(),
        other.id_string()
    );
    assert!(
        hub.connections("a", 1)
            .unwrap()
            .next_frame()
            .await
            .unwrap()
            .recent
            .is_empty()
    );
    hub.stop().wait().await;
    assert_eq!(
        hub.close("a", 1, Close::All).unwrap_err().status,
        StatusCode::SERVICE_UNAVAILABLE
    );
}

#[tokio::test(start_paused = true)]
async fn simultaneous_hook_handoffs_never_resurrect_closed_baselines() {
    let tunnel = tunnel();
    let hub = Hub::new();
    hub.start(Identity::new("a", 1), &tunnel);
    let baseline = track(&tunnel);
    let start = std::sync::Barrier::new(3);
    std::thread::scope(|scope| {
        for _ in 0..2 {
            scope.spawn(|| {
                start.wait();
                for _ in 0..128 {
                    let tracker = track(&tunnel);
                    tracker.record_download(12);
                    tracker.close();
                }
            });
        }
        start.wait();
        for _ in 0..64 {
            let lease = hub.capture("a").unwrap();
            let successor = hub.capture("a").unwrap();
            drop(lease);
            drop(successor);
        }
    });
    let mut stats = hub.stats("a", 1).unwrap();
    let transient = track(&tunnel);
    let weak = Arc::downgrade(&transient);
    transient.close();
    drop(transient);
    assert!(weak.upgrade().is_none());
    let counts = stats.next_frame().await.unwrap();
    assert_eq!((counts.opened, counts.live, counts.recent), (1, 1, 1));
    let mut page = hub.connections("a", 1).unwrap();
    let snapshot = page.next_frame().await.unwrap();
    assert_eq!(snapshot.live[0].id.as_ref(), baseline.id_string());
    baseline.close();
    assert_eq!(page.next_frame().await.unwrap().closed.len(), 1);
    hub.stop().wait().await;
}

#[derive(Default)]
struct Counts {
    open: AtomicUsize,
    close: AtomicUsize,
    failures: AtomicUsize,
}

impl ConnectionObserver for Counts {
    fn on_open(&self, tracker: &ConnectionTracker) {
        self.open.fetch_add(1, Ordering::Relaxed);
        tracker.close();
    }

    fn on_close(&self, _: &ConnectionTracker) {
        self.close.fetch_add(1, Ordering::Relaxed);
    }

    fn on_dial_failure(&self, _: DialFailure<'_>) {
        self.failures.fetch_add(1, Ordering::Relaxed);
    }
}

#[tokio::test(start_paused = true)]
async fn independent_observer_can_close_inside_open_and_survives_pages_and_reload() {
    let counts = Arc::new(Counts::default());
    let hub = Hub::with_observer(counts.clone());
    let tunnel = tunnel();
    hub.start(Identity::new("a", 1), &tunnel);
    assert!(track(&tunnel).is_closed());
    let old = hub.capture("a").unwrap();
    track(&tunnel);
    let current = hub.capture("a").unwrap();
    assert!(old.cancellation().is_cancelled());
    drop(old);
    let mut page = hub.connections("a", 1).unwrap();
    let first = page.next_frame().await.unwrap();
    assert!(first.live.is_empty());
    assert_eq!(first.recent.len(), 1);
    let mut stats = hub.stats("a", 1).unwrap();
    assert_eq!(stats.next_frame().await.unwrap().opened, 1);
    drop(current);
    drop(page);
    track(&tunnel);
    assert_eq!(stats.next_frame().await.unwrap().opened, 2);
    assert!(timeout(SECOND * 3, stats.next_frame()).await.is_err());
    hub.begin_reload().wait().await;
    assert!(stats.next_frame().await.is_none());
    assert_eq!(
        hub.close("a", 1, Close::All).unwrap_err().status,
        StatusCode::CONFLICT
    );
    track(&tunnel);
    let retained = hub.capture("a").unwrap();
    hub.end_reload(Identity::new("a", 2), &tunnel);
    assert!(!retained.cancellation().is_cancelled());
    track(&tunnel);
    let mut new_page = hub.connections("a", 2).unwrap();
    assert_eq!(new_page.next_frame().await.unwrap().recent.len(), 1);
    drop(new_page);
    drop(retained);
    track(&tunnel);
    assert_eq!(counts.open.load(Ordering::Relaxed), 6);
    assert_eq!(counts.close.load(Ordering::Relaxed), 6);
    assert_eq!(counts.failures.load(Ordering::Relaxed), 0);
    hub.stop().wait().await;
    let after = track(&tunnel);
    assert!(!after.is_closed());
    after.close();
}

#[tokio::test(start_paused = true)]
async fn real_failed_dial_is_history_only_and_failure_count_expires_with_it() {
    // 在本地保留一个未监听端口。拨号必定失败，既不依赖外网，也不和其他测试争用端口。
    let reserved = tokio::net::TcpSocket::new_v4().unwrap();
    reserved.bind(([127, 0, 0, 1], 0).into()).unwrap();
    let config =
        parse_and_validate(b"find-process-mode: 'off'\nrules: ['MATCH,DIRECT']\n").unwrap();
    let tunnel = Tunnel::from_validated_config(&config, None, ConnectionManager::new()).unwrap();
    let hub = Hub::new();
    hub.start(Identity::new("a", 1), &tunnel);
    let mut stats = hub.stats("a", 1).unwrap();
    let (client, inbound) = tokio::io::duplex(64);
    drop(client);
    let metadata = Metadata {
        dst_ip: Some(reserved.local_addr().unwrap().ip()),
        inbound_type: InboundType::Tun,
        dst_port: reserved.local_addr().unwrap().port(),
        ..Default::default()
    };
    assert!(tunnel.handle_tcp(inbound, metadata).await.is_err());
    let first = stats.next_frame().await.unwrap();
    assert_eq!(
        (first.live, first.opened, first.failed, first.recent),
        (0, 1, 1, 1)
    );
    let mut page = hub.connections("a", 1).unwrap();
    let snap = page.next_frame().await.unwrap();
    let failure = &snap.recent[0];
    assert!(failure.id.starts_with("fail-"));
    assert!(!failure.info.error.is_empty());
    assert_eq!(failure.info.metadata.destination_ip, "127.0.0.1");
    assert_eq!(failure.info.chains, ["DIRECT"]);
    drop(page);
    for _ in 0..RECENT_LIMIT {
        track(&tunnel).close();
    }
    advance(SECOND).await;
    let last = stats.next_frame().await.unwrap();
    assert_eq!(last.failed, 0);
    assert_eq!(last.recent, RECENT_LIMIT);
    assert_eq!(last.opened, RECENT_LIMIT as u64 + 1);
    hub.stop().wait().await;
}
