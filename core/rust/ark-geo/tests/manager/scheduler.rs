use std::time::{SystemTime, UNIX_EPOCH};

use ark_geo::SettingsRequest;

use super::*;

fn recent_except_site(home: &Path) {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64;
    for id in ResourceId::ALL {
        let attempted = if id == SITE { now - 7_200_000 } else { now };
        let meta = serde_json::json!({ "version":1, "managed":true, "lastAttemptAt":attempted });
        fs::write(
            home.join(format!("geo-{}.json", id.as_str())),
            meta.to_string(),
        )
        .unwrap();
    }
}

#[tokio::test]
async fn only_due_resource_starts_after_guard_and_failure_backoff_survives_restart() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    recent_except_site(home);
    let server = listener().await;
    let mut config = settings(&server);
    let m = manager(home, config.clone()).await;
    config.auto_update = true;
    m.apply_settings(config.clone()).unwrap();
    advance(Duration::from_secs(8)).await;
    assert_eq!(m.snapshot().item(SITE).phase, Phase::Idle);
    advance(Duration::from_secs(3)).await;
    let (mut peer, request) = accept(&server).await;
    assert!(request.starts_with("get /geosite "));
    peer.write_all(b"HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\n\r\n")
        .await
        .unwrap();
    let snapshot = done(&m).await;
    assert_eq!(snapshot.item(SITE).error, "geo_http_503");
    for item in snapshot.items.iter().filter(|item| item.id != SITE) {
        assert_eq!(item.outcome, Outcome::None);
    }
    m.close();
    m.wait().await;
    let restarted = manager(home, config).await;
    let revision = restarted.snapshot().revision;
    advance(Duration::from_secs(59 * 60)).await;
    tokio::task::yield_now().await;
    assert_eq!(restarted.snapshot().revision, revision);
    advance(Duration::from_secs(90)).await;
    let _ = accept(&server).await;
    restarted.close();
    restarted.wait().await;
}

#[tokio::test]
async fn automatic_unchanged_waits_an_interval_from_success() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    recent_except_site(home);
    let original = site("unchanged.test");
    let path = home.join("geosite.dat");
    fs::write(&path, &original).unwrap();
    fs::File::options()
        .write(true)
        .open(path)
        .unwrap()
        .set_modified(SystemTime::now() - Duration::from_secs(7200))
        .unwrap();
    let server = listener().await;
    let mut config = settings(&server);
    config.auto_update = true;
    let m = manager(home, config).await;
    advance(Duration::from_secs(11)).await;
    let (peer, _) = accept(&server).await;
    ok(peer, &original).await;
    let snapshot = done(&m).await;
    assert_eq!(snapshot.item(SITE).outcome, Outcome::Unchanged);
    advance(Duration::from_secs(59 * 60)).await;
    tokio::task::yield_now().await;
    assert_eq!(m.snapshot().revision, snapshot.revision);
    m.close();
    m.wait().await;
}

#[tokio::test]
async fn disabling_auto_only_cancels_unclaimed_work_and_url_change_cancels_manual_work() {
    let dir = tempfile::tempdir().unwrap();
    let server = listener().await;
    let mut config = settings(&server);
    config.auto_update = true;
    let m = manager(dir.path(), config.clone()).await;
    advance(Duration::from_secs(11)).await;
    let mut manual = None;
    let mut automatic = Vec::new();
    for _ in ResourceId::ALL {
        let (peer, head) = accept(&server).await;
        if head.starts_with("get /geosite ") {
            manual = Some(peer);
        } else {
            automatic.push(peer);
        }
    }
    let op = m.snapshot().item(SITE).operation_id.clone();
    assert_eq!(
        m.enqueue(BOOT, &[SITE]).unwrap().item(SITE).operation_id,
        op
    );
    config.auto_update = false;
    config.revision = "disabled".into();
    m.apply_settings(config.clone()).unwrap();
    for peer in automatic {
        closed(peer).await;
    }
    ok(manual.unwrap(), &site("manual.test")).await;
    let snapshot = done(&m).await;
    for item in &snapshot.items {
        assert_eq!(
            item.outcome,
            if item.id == SITE {
                Outcome::Updated
            } else {
                Outcome::Canceled
            }
        );
    }
    m.enqueue(BOOT, &[SITE]).unwrap();
    let (peer, _) = accept(&server).await;
    assert!(!m.cancel(SITE, &op));
    config.urls.geosite.push_str("/new");
    config.revision = "changed".into();
    fs::write(
        dir.path().join("geo-settings.json"),
        serde_json::to_vec(&config).unwrap(),
    )
    .unwrap();
    let mut request = SettingsRequest {
        expected_boot_id: BOOT.into(),
        revision: "stale".into(),
    };
    assert_eq!(
        m.apply_saved_settings(&request).unwrap_err(),
        Error::StaleRevision
    );
    assert_eq!(m.snapshot().settings_revision, "disabled");
    request.revision = config.revision.clone();
    let (settings, snapshot) = m.apply_saved_settings(&request).unwrap();
    assert_eq!(settings, config);
    assert_eq!(snapshot.settings_revision, "changed");
    closed(peer).await;
    assert_eq!(done(&m).await.item(SITE).outcome, Outcome::Canceled);
    advance(Duration::from_secs(7200)).await;
    tokio::task::yield_now().await;
    assert_eq!(m.snapshot().item(SITE).phase, Phase::Idle);
    m.close();
    m.wait().await;
}

#[tokio::test]
async fn corrupt_metadata_protects_automatic_updates_but_can_be_repaired_manually() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    recent_except_site(home);
    fs::write(home.join("geo-geosite.json"), b"broken").unwrap();
    let owned = home.join("arkclash-geo-mmdb-crash.tmp");
    let other = home.join("arkclash-geo-unknown-crash.tmp");
    fs::write(&owned, b"owned").unwrap();
    fs::write(&other, b"other").unwrap();
    let server = listener().await;
    let mut config = settings(&server);
    config.auto_update = true;
    let m = manager(home, config).await;
    assert!(!owned.exists() && other.exists());
    advance(Duration::from_secs(11)).await;
    tokio::task::yield_now().await;
    assert_eq!(m.snapshot().item(SITE).error, "geo_metadata_invalid");
    m.enqueue(BOOT, &[SITE]).unwrap();
    let (peer, _) = accept(&server).await;
    ok(peer, &site("new.test")).await;
    assert_eq!(done(&m).await.item(SITE).outcome, Outcome::Updated);
    assert!(read_metadata(home, SITE).unwrap().managed);
    m.close();
    m.wait().await;
}

#[tokio::test]
async fn stop_joins_real_rule_proxy_dial_and_refuses_late_requests() {
    let dir = tempfile::tempdir().unwrap();
    let server = listener().await;
    let mut config = settings(&server);
    config.urls.geosite = "http://target.invalid:8080/file".into();
    let (tunnel, raw) = runtime(
        dir.path(),
        &format!(
            "proxies:\n  - name: local\n    type: http\n    server: 127.0.0.1\n    port: {}\nrules: ['DOMAIN,target.invalid,local', 'MATCH,REJECT']",
            server.local_addr().unwrap().port()
        ),
    );
    let pause = tunnel.suspend_forwarding();
    pause.wait().await;
    let m = Manager::new(dir.path(), BOOT, config, tunnel.clone(), raw)
        .await
        .unwrap();
    assert_eq!(m.enqueue("other", &[SITE]).unwrap_err(), Error::StaleBoot);
    assert_eq!(m.enqueue(BOOT, &[]).unwrap_err(), Error::InvalidSettings);
    assert_eq!(
        m.enqueue(BOOT, &[SITE; 5]).unwrap_err(),
        Error::InvalidSettings
    );
    m.enqueue(BOOT, &[SITE]).unwrap();
    let (peer, request) = accept(&server).await;
    assert!(request.starts_with("connect target.invalid:8080 "));
    m.close();
    timeout(LIMIT, m.wait()).await.unwrap();
    closed(peer).await;
    assert_eq!(m.snapshot().item(SITE).outcome, Outcome::Canceled);
    assert_eq!(m.enqueue(BOOT, &[SITE]).unwrap_err(), Error::Canceled);
    assert_eq!(m.current().unwrap_err(), Error::Canceled);
}
