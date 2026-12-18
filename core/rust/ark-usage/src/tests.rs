use std::fs;
use std::sync::atomic::AtomicI64;

use futures_util::{FutureExt, StreamExt};
use mahoro_common::metadata::{InboundType, Metadata, Network};
use mahoro_core::stats::{ConnectionTracker, NewTrackerParams};
use serde_json::{Value, json};
use tempfile::{TempDir, tempdir};
use tokio::{
    sync::mpsc,
    time::{advance, timeout},
};

use super::*;

const HOUR: i64 = 20500 * 24 + 16;
const SECOND: Duration = Duration::from_secs(1);

struct Boot {
    dir: TempDir,
    stats: Arc<ConnectionManager>,
    commands: Arc<Commands>,
    requests: mpsc::UnboundedReceiver<(i64, Value)>,
    hour: Arc<AtomicI64>,
    usage: Recorder,
}

impl Boot {
    async fn new(authorized: bool) -> Self {
        Self::at(tempdir().unwrap(), ConnectionManager::new(), authorized).await
    }

    async fn at(dir: TempDir, stats: Arc<ConnectionManager>, authorized: bool) -> Self {
        Self::start(dir, stats, authorized, HOUR).await
    }

    async fn start(
        dir: TempDir,
        stats: Arc<ConnectionManager>,
        authorized: bool,
        now: i64,
    ) -> Self {
        let commands = Arc::new(Commands::default());
        let (tx, requests) = mpsc::unbounded_channel();
        commands.set_dispatcher(Some(Arc::new(move |id, name, body| {
            assert_eq!(name, "usage/connection-app");
            tx.send((id, serde_json::from_str(body).unwrap())).unwrap();
        })));
        let hour = Arc::new(AtomicI64::new(now));
        let clock = hour.clone();
        let usage = Recorder::start_with_clock(
            dir.path().join(FILE_NAME),
            stats.clone(),
            authorized,
            commands.clone(),
            Arc::new(move || clock.load(Ordering::Relaxed)),
        )
        .await
        .unwrap();
        stats.set_observer(Some(usage.observer()));
        Self {
            dir,
            stats,
            commands,
            requests,
            hour,
            usage,
        }
    }

    fn path(&self) -> PathBuf {
        self.dir.path().join(FILE_NAME)
    }

    fn stored(&self) -> Value {
        serde_json::from_slice(&fs::read(self.path()).unwrap()).unwrap()
    }

    fn track(&self, host: &str, bytes: i64) -> Arc<ConnectionTracker> {
        self.stats.track(params(host, bytes))
    }

    fn query(&self, start: i64, end: i64) -> BreakdownResponse {
        self.usage
            .breakdown(BreakdownQuery::new(start, end))
            .unwrap()
    }

    async fn request(&mut self) -> (i64, Value) {
        timeout(SECOND, self.requests.recv())
            .await
            .unwrap()
            .unwrap()
    }

    async fn stop(&self) {
        self.stats.set_observer(None);
        self.usage.stop().await.unwrap();
    }
}

fn params(host: &str, bytes: i64) -> NewTrackerParams {
    NewTrackerParams {
        metadata: Metadata {
            host: host.to_owned(),
            inbound_type: InboundType::Tun,
            network: Network::Tcp,
            dst_ip: Some([192, 0, 2, 7].into()),
            raw_src_addr: Some("[::ffff:192.0.2.1]:5000".parse().unwrap()),
            raw_dst_addr: Some("[2001:db8::2]:443".parse().unwrap()),
            ..Metadata::default()
        },
        chains: vec![" ".into(), " exit ".into(), "group".into()],
        provider_chains: Vec::new(),
        rule: String::new(),
        rule_payload: String::new(),
        initial_upload: 0,
        initial_download: bytes,
        push_to_manager: true,
    }
}

#[tokio::test(start_paused = true)]
async fn restart_uses_the_current_baseline_and_stop_freezes_it_before_join() {
    let stats = ConnectionManager::new();
    stats.push_uploaded(1000);
    stats.push_downloaded(5000);
    let boot = Boot::at(tempdir().unwrap(), stats.clone(), false).await;
    stats.push_uploaded(300);
    stats.push_downloaded(900);
    boot.usage.snapshot().unwrap();
    boot.hour.store(HOUR + 1, Ordering::Relaxed);
    stats.push_uploaded(100);
    stats.push_downloaded(100);
    stats.set_observer(None);
    let wait = boot.usage.stop();
    stats.push_uploaded(9000);
    assert_eq!(boot.usage.snapshot().unwrap_err().status, 503);
    assert!(
        boot.usage
            .frames()
            .is_err_and(|err| err.message == "usage_not_ready")
    );
    let (first, second) = tokio::join!(wait, boot.usage.stop());
    first.unwrap();
    second.unwrap();
    let restarted = Boot::start(boot.dir, stats.clone(), false, HOUR + 1).await;
    stats.push_uploaded(1);
    stats.push_downloaded(2);
    restarted.stop().await;
    assert_eq!(
        restarted.stored(),
        json!({
            "version": 1, "breakdownVersion": 2,
            "hours": [
                {"hour": HOUR, "upload": 300, "download": 900},
                {"hour": HOUR + 1, "upload": 101, "download": 102}
            ]
        })
    );
}

#[tokio::test(start_paused = true)]
async fn idle_does_not_write_corrupt_file_recovers_resets_and_old_buckets_expire() {
    let boot = Boot::new(false).await;
    boot.stop().await;
    assert!(!boot.path().exists());
    fs::write(boot.path(), b"{broken").unwrap();
    let boot = Boot::at(boot.dir, boot.stats, false).await;
    boot.track("old.test", 90).close();
    boot.stats.push_uploaded(100);
    boot.usage.snapshot().unwrap();
    boot.hour.store(HOUR + 744, Ordering::Relaxed);
    boot.stats.reset_statistic();
    boot.stats.push_uploaded(7);
    boot.stats.push_downloaded(8);
    let frame = boot.usage.snapshot().unwrap();
    assert_eq!(frame.breakdown_rev, 2);
    assert!(boot.query(HOUR, HOUR + 745).outbounds.is_empty());
    boot.stop().await;
    assert_eq!(
        boot.stored(),
        json!({
            "version": 1, "breakdownVersion": 2,
            "hours": [{"hour": HOUR + 744, "upload": 7, "download": 8}]
        })
    );
}

#[tokio::test(start_paused = true)]
async fn failed_atomic_replacement_keeps_dirty_bytes_and_final_io_errors_surface() {
    let boot = Boot::new(false).await;
    fs::create_dir(boot.path()).unwrap();
    boot.stats.push_uploaded(35);
    assert!(boot.usage.session.save(&boot.path()).await.is_err());
    assert_eq!(fs::read_dir(boot.dir.path()).unwrap().count(), 1);
    fs::remove_dir(boot.path()).unwrap();
    boot.stop().await;
    assert_eq!(boot.stored()["hours"][0]["upload"], 35);
    let boot = Boot::new(false).await;
    fs::create_dir(boot.path()).unwrap();
    boot.stats.push_downloaded(6);
    assert!(boot.usage.stop().await.is_err());
    assert!(boot.path().is_dir());
}

#[tokio::test(start_paused = true)]
async fn minute_timer_and_disconnect_account_before_the_next_hour() {
    let mut boot = Boot::new(true).await;
    boot.stats.push_uploaded(100);
    advance(Duration::from_secs(59)).await;
    assert!(!boot.path().exists());
    advance(SECOND).await;
    // 与写盘共用任务的单个归因 worker 是采样屏障，不假设阻塞文件线程已写完。
    boot.track("timer.test", 0).close();
    let (id, _) = boot.request().await;
    assert!(boot.commands.reply(id, 200, "{}"));
    boot.hour.store(HOUR + 1, Ordering::Relaxed);
    boot.stats.push_uploaded(12);
    boot.usage.flush();
    boot.usage.flush();
    boot.track("flush.test", 0).close();
    let (id, _) = boot.request().await;
    assert!(boot.commands.reply(id, 200, "{}"));
    boot.stop().await;
    assert_eq!(
        boot.stored()["hours"],
        json!([
            {"hour": HOUR, "upload": 100, "download": 0},
            {"hour": HOUR + 1, "upload": 12, "download": 0}
        ])
    );
}

#[tokio::test(start_paused = true)]
async fn active_deltas_duplicate_close_and_internal_trackers_do_not_inflate_rankings() {
    let mut boot = Boot::new(false).await;
    let outer = boot.track("  Api.Video.Example.COM.CN. ", 800);
    outer.record_upload(120);
    let mut inner = params("internal.test", 900);
    inner.push_to_manager = false;
    let internal = boot.stats.track(inner);
    let first = boot.query(HOUR, HOUR + 1);
    assert_eq!(first.breakdown_rev, 1);
    assert_eq!(first.outbounds[0].name, "exit");
    assert_eq!(first.domains[0].name, "example.com.cn");
    outer.record_upload(30);
    outer.record_download(200);
    outer.close();
    internal.close();
    let observer = boot.usage.observer();
    observer.on_close(&outer);
    observer.on_close(&internal);
    assert!(boot.requests.try_recv().is_err());
    boot.stop().await;
    assert_eq!(
        boot.stored(),
        json!({
            "version": 1, "breakdownVersion": 2,
            "hours": [{"hour": HOUR, "upload": 150, "download": 1000}],
            "hourBreakdowns": [{
                "hour": HOUR,
                "outbounds": [{"name": "exit", "upload": 150, "download": 1000}],
                "domains": [{"name": "example.com.cn", "upload": 150, "download": 1000}]
            }]
        })
    );
}

#[tokio::test(start_paused = true)]
async fn manager_leave_preceding_close_keeps_the_prior_watermark_even_after_rescan() {
    let boot = Boot::new(false).await;
    boot.usage.snapshot().unwrap();
    let tracker = {
        let _lock = boot.usage.session.ledger.lock().unwrap();
        boot.track("race.test", 1000)
    };
    let before = boot.query(HOUR, HOUR + 1);
    assert_eq!(before.domains[0].download, 1000);
    boot.stats.set_observer(None);
    tracker.record_download(250);
    boot.stats.leave(&tracker.id());
    boot.usage.snapshot().unwrap();
    let observer = boot.usage.observer();
    observer.on_close(&tracker);
    observer.on_close(&tracker);
    assert_eq!(boot.query(HOUR, HOUR + 1).domains[0].download, 1250);
    boot.stop().await;
}

#[tokio::test(start_paused = true)]
async fn legacy_clamp_partial_days_and_empty_ranges_respect_hour_boundaries() {
    let dir = tempdir().unwrap();
    let seed = json!({
        "version": 1,
        "hours": [
            {"hour": HOUR, "download": 1000},
            {"hour": HOUR - 1, "download": 300},
            {"hour": HOUR - 2, "download": 100},
            {"hour": HOUR - 2, "upload": 5000},
            {"hour": HOUR - 3, "upload": -20}
        ],
        "hourBreakdowns": [{"hour": HOUR, "outbounds": [
            {"name": "b", "upload": 200, "download": 1800},
            {"name": "a", "upload": 200, "download": 1800}
        ]}],
        "days": [
            {"day": HOUR / 24, "domains": [{"name": "legacy.test", "download": 800}]},
            {"day": HOUR / 24 - 2, "domains": [{"name": "older.test", "download": 23}]}
        ]
    });
    fs::write(
        dir.path().join(FILE_NAME),
        serde_json::to_vec(&seed).unwrap(),
    )
    .unwrap();
    let boot = Boot::at(dir, ConnectionManager::new(), false).await;
    let today = boot.query(HOUR, HOUR + 24);
    assert!(today.domains.is_empty());
    assert_eq!(today.outbounds[0].name, "a");
    assert_eq!(today.outbounds[0].download, 450);
    assert_eq!(today.outbounds[0].upload, 50);
    assert_eq!(boot.query(HOUR - 1, HOUR).domains[0].download, 300);
    assert_eq!(boot.query(HOUR - 72, HOUR + 24).domains[1].download, 23);
    let empty = boot.query(HOUR, HOUR);
    assert_eq!(
        serde_json::to_value(empty).unwrap(),
        json!({
            "startHour": HOUR, "endHour": HOUR, "breakdownRev": 1,
            "outbounds": [], "domains": []
        })
    );
    boot.stop().await;
    let stored = boot.stored();
    assert_eq!(stored["breakdownVersion"], 2);
    assert_eq!(stored["hours"].as_array().unwrap().len(), 3);
    assert_eq!(stored["days"][1]["domains"][0]["download"], 400);
    assert_eq!(stored["hourBreakdowns"][0]["outbounds"][0]["download"], 450);
}

#[test]
fn rejects_negative_or_oversized_windows_and_caps_positive_limits() {
    for (start, end, outbounds, domains) in [
        ("-1", "5", "", ""),
        ("5", "4", "", ""),
        ("0", "769", "", ""),
        ("0", "", "", ""),
        ("1", "2", "0", ""),
        ("1", "2", "", "bad"),
        ("1", "2", "-4", ""),
        ("1", "2", "9223372036854775808", ""),
    ] {
        let err = BreakdownQuery::parse(start, end, outbounds, domains).unwrap_err();
        assert_eq!(err.status, 400);
        assert_eq!(err.message, "usage_invalid_request");
    }
    let query = BreakdownQuery::parse("0", "768", "999", "999").unwrap();
    assert_eq!((query.outbound_limit, query.domain_limit), (64, 128));
}

#[tokio::test(start_paused = true)]
async fn stream_skips_unchanged_and_intermediate_snapshots_and_ends_at_stop() {
    let boot = Boot::new(false).await;
    let mut frames = std::pin::pin!(boot.usage.frames().unwrap());
    let first = frames.next().await.unwrap();
    assert_eq!(
        serde_json::from_str::<Value>(first.as_str()).unwrap(),
        json!({
            "type": "usage", "version": 1, "breakdownRev": 0,
            "hours": [{"hour": HOUR, "upload": 0, "download": 0}]
        })
    );
    advance(STREAM_INTERVAL).await;
    assert!(frames.next().now_or_never().is_none());
    for _ in 0..5 {
        boot.track("details.test", 10).close();
        advance(STREAM_INTERVAL).await;
    }
    let latest = frames.next().await.unwrap();
    assert_eq!(
        serde_json::from_str::<Value>(latest.as_str()).unwrap(),
        json!({
            "type": "usage", "version": 1, "breakdownRev": 5,
            "hours": [{"hour": HOUR, "upload": 0, "download": 50}]
        })
    );
    boot.hour.store(HOUR + 1, Ordering::Relaxed);
    advance(STREAM_INTERVAL).await;
    let rollover = frames.next().await.unwrap();
    let value: Value = serde_json::from_str(rollover.as_str()).unwrap();
    assert_eq!(value["hours"][1]["hour"], HOUR + 1);
    boot.stop().await;
    assert!(frames.next().await.is_none());
}

#[tokio::test(start_paused = true)]
async fn lookup_uses_raw_endpoints_and_backfills_the_original_hour_after_close() {
    let mut boot = Boot::new(true).await;
    let mut udp = params("Api.Page.Example.test", 17);
    udp.metadata.network = Network::Udp;
    let tracker = boot.stats.track(udp);
    let (id, body) = boot.request().await;
    assert_eq!(
        body,
        json!({
            "protocol": "udp",
            "local": {"address":"192.0.2.1", "family":1, "port":5000},
            "remote": {"address":"2001:db8::2", "family":2, "port":443}
        })
    );
    let before = boot.query(HOUR, HOUR + 1);
    assert!(before.domains[0].apps.is_empty());
    boot.hour.store(HOUR + 1, Ordering::Relaxed);
    tracker.record_upload(7);
    tracker.close();
    assert!(boot.commands.reply(id, 200, r#"{"bundle":"app.alpha"}"#));
    let second = boot.track("another.example.test", 11);
    let (id, body) = boot.request().await;
    assert_eq!(body["protocol"], "tcp");
    assert!(boot.commands.reply(id, 200, r#"{"bundle":"app.beta"}"#));
    boot.track("barrier.test", 0).close();
    let (id, _) = boot.request().await;
    second.close();
    let first_hour = boot.query(HOUR, HOUR + 1);
    assert_eq!(first_hour.domains[0].apps[0].bundle, "app.alpha");
    assert_eq!(first_hour.domains[0].apps[0].download, 17);
    assert_eq!(first_hour.domains[0].apps[0].upload, 0);
    let both = boot.query(HOUR, HOUR + 2);
    assert_eq!(both.domains[0].apps[0].upload, 7);
    assert_eq!(both.domains[0].apps[1].bundle, "app.beta");
    assert_eq!(both.domains[0].apps[1].download, 11);
    assert!(both.breakdown_rev > before.breakdown_rev);
    boot.stop().await;
    assert!(!boot.commands.reply(id, 200, r#"{"bundle":"app.late"}"#));
    let stored = boot.stored();
    assert_eq!(
        stored["hourBreakdowns"][1]["domains"][0]["apps"],
        json!([
            {"bundle":"app.beta", "upload":0, "download":11},
            {"bundle":"app.alpha", "upload":7, "download":0}
        ])
    );
    assert!(!stored.to_string().contains("192.0.2."));
    let next = Boot::start(boot.dir, boot.stats, false, HOUR + 1).await;
    let restored = next.query(HOUR, HOUR + 2);
    assert_eq!(restored.domains, both.domains);
    next.stop().await;
}

#[tokio::test(start_paused = true)]
async fn permission_denial_discards_the_queue_but_preserves_unattributed_bytes() {
    let mut boot = Boot::new(true).await;
    let mut skipped = params("skip.test", 6);
    skipped.metadata.inbound_type = InboundType::Http;
    boot.stats.track(skipped.clone()).close();
    skipped.metadata.inbound_type = InboundType::Tun;
    skipped.metadata.raw_src_addr = None;
    boot.stats.track(skipped.clone()).close();
    skipped.metadata.raw_src_addr = Some(([192, 0, 2, 1], 0).into());
    boot.stats.track(skipped).close();
    boot.track("allowed.test", 5).close();
    let (id, _) = boot.request().await;
    boot.track("next.test", 3).close();
    assert!(boot.commands.reply(id, 200, r#"{"disabled":true}"#));
    advance(SECOND).await;
    boot.track("later.test", 4).close();
    advance(SECOND).await;
    assert!(boot.requests.try_recv().is_err());
    let result = boot.query(HOUR, HOUR + 1);
    assert_eq!(result.domains.len(), 4);
    assert!(result.domains.iter().all(|d| d.apps.is_empty()));
    assert_eq!(result.outbounds[0].download, 30);
    boot.stop().await;
}

#[tokio::test(start_paused = true)]
async fn malformed_replies_and_http_errors_do_not_disable_future_lookups() {
    let mut boot = Boot::new(true).await;
    for (status, body) in [
        (503, r#"{"disabled":true}"#.to_owned()),
        (200, "{".to_owned()),
        (200, json!({"bundle": "x".repeat(257)}).to_string()),
        (200, r#"{"bundle":"app.ok"}"#.to_owned()),
    ] {
        boot.track("example.test", 5).close();
        let (id, _) = boot.request().await;
        assert!(boot.commands.reply(id, status, body));
    }
    boot.track("barrier.test", 0).close();
    boot.request().await;
    let result = boot.query(HOUR, HOUR + 1);
    assert_eq!(result.domains[0].download, 20);
    assert_eq!(
        result.domains[0].apps,
        [AppUsage {
            bundle: "app.ok".into(),
            upload: 0,
            download: 5,
        }]
    );
    boot.stop().await;
}

#[tokio::test(start_paused = true)]
async fn queue_keeps_32_waiters_and_expires_from_enqueue_not_dispatch() {
    let mut boot = Boot::new(true).await;
    boot.track("first.test", 7).close();
    let (first, _) = boot.request().await;
    for _ in 0..33 {
        boot.track("busy.test", 1).close();
    }
    assert!(boot.requests.try_recv().is_err());
    assert!(boot.commands.reply(first, 200, "{}"));
    for _ in 0..32 {
        let (id, _) = boot.request().await;
        assert!(boot.commands.reply(id, 200, r#"{"bundle":"app.test"}"#));
    }
    boot.track("deadline.test", 1).close();
    let (in_flight, _) = boot.request().await;
    assert_eq!(boot.query(HOUR, HOUR + 1).domains[0].apps[0].download, 32);
    advance(Duration::from_millis(100)).await;
    boot.track("queued.test", 2).close();
    advance(Duration::from_millis(651)).await;
    let (queued, _) = boot.request().await;
    assert!(!boot.commands.reply(in_flight, 200, r#"{"bundle":"late"}"#));
    advance(Duration::from_millis(100)).await;
    boot.track("barrier.test", 0).close();
    let (last, _) = boot.request().await;
    assert!(!boot.commands.reply(queued, 200, r#"{"bundle":"too.late"}"#));
    let response = boot.query(HOUR, HOUR + 1);
    assert_eq!(response.domains[0].download, 33);
    assert!(response.domains[1..].iter().all(|v| v.apps.is_empty()));
    boot.stop().await;
    assert!(!boot.commands.reply(last, 200, "{}"));
}

#[tokio::test(start_paused = true)]
async fn persisted_rankings_are_bounded_and_ties_are_lexicographic() {
    let mut boot = Boot::new(true).await;
    for n in (0..18).rev() {
        boot.track("top.test", 100).close();
        let (id, _) = boot.request().await;
        assert!(boot.commands.reply(
            id,
            200,
            json!({"bundle": format!("app.{n:02}")}).to_string()
        ));
    }
    boot.track("barrier.test", 0).close();
    boot.request().await;
    for i in 0..100 {
        let mut p = params(&format!("d{i:02}.test"), i + 1);
        p.metadata.inbound_type = InboundType::Http;
        p.chains = vec![format!("c{i:02}")];
        boot.stats.track(p).close();
    }
    let query = boot.query(HOUR, HOUR + 1);
    assert_eq!(query.domains[0].apps.len(), 8);
    assert_eq!(query.domains[0].apps[0].bundle, "app.00");
    assert_eq!(query.domains[0].apps[7].bundle, "app.07");
    boot.stop().await;
    let stored = boot.stored();
    let bucket = &stored["hourBreakdowns"][0];
    assert_eq!(bucket["outbounds"].as_array().unwrap().len(), 12);
    assert_eq!(bucket["outbounds"][11]["name"], "c89");
    assert_eq!(bucket["domains"].as_array().unwrap().len(), 16);
    assert_eq!(bucket["domains"][15]["name"], "d85.test");
    assert_eq!(bucket["domains"][0]["apps"].as_array().unwrap().len(), 8);
}

#[tokio::test(start_paused = true)]
async fn direct_and_ip_fallbacks_preserve_addresses_without_treating_them_as_domains() {
    let boot = Boot::new(false).await;
    for (host, bytes) in [("", 3), ("[2001:DB8::4]", 2), ("192.0.2.10", 1)] {
        let mut p = params(host, bytes);
        p.chains.clear();
        boot.stats.track(p).close();
    }
    let result = boot.query(HOUR, HOUR + 1);
    assert_eq!(result.outbounds[0].name, "DIRECT");
    assert_eq!(result.outbounds[0].download, 6);
    assert_eq!(result.domains[0].name, "192.0.2.7");
    assert_eq!(result.domains[1].name, "2001:db8::4");
    assert_eq!(result.domains[2].name, "192.0.2.10");
    boot.stop().await;
}

#[tokio::test]
async fn concurrent_close_and_active_samples_share_one_byte_watermark() {
    let boot = Boot::new(false).await;
    let tracker = boot.track("active.test", 13);
    let barrier = std::sync::Barrier::new(2);
    std::thread::scope(|scope| {
        scope.spawn(|| {
            barrier.wait();
            for _ in 0..256 {
                tracker.record_upload(3);
                tracker.record_download(7);
            }
            tracker.close();
        });
        barrier.wait();
        for _ in 0..32 {
            boot.usage.snapshot().unwrap();
        }
    });
    let frame = boot.usage.snapshot().unwrap();
    assert_eq!(frame.hours[0].upload, 768);
    assert_eq!(frame.hours[0].download, 1805);
    let breakdown = boot.query(HOUR, HOUR + 1);
    assert_eq!(breakdown.outbounds[0].upload, 768);
    assert_eq!(breakdown.domains[0].download, 1805);
    boot.stop().await;
}
