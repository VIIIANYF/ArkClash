use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::time::Duration;

use ark_diagnostics::crash::{CrashHostBuild, MUNIN_REPORT_LIMIT, MuninRelay};
use ark_diagnostics::events::{EventFields, EventLog};
use ark_diagnostics::logs::{LogCapture, LogLevel};
use ark_ruletunnel::RuleTransport;
use axum::body::Bytes;
use mahoro_core::logging::emit_log;
use mahoro_core::{config::parse_and_validate, stats::ConnectionManager, tunnel::Tunnel};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

// Mahoro 的进程级观察者也能看到同一测试进程中规则拨号产生的警告。
static LOGS: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

fn lines(home: &Path) -> Vec<Value> {
    fs::read_to_string(home.join("logs/core.jsonl"))
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect()
}

#[tokio::test]
async fn lifecycle_records_mask_credentials_keep_local_context_and_rotate() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let events = EventLog::new();
    events
        .record(LogLevel::Info, "before_bind", EventFields::default())
        .await;
    events.bind(home, "run-1", None).await;
    events.record(LogLevel::Error, "core_start_failed", EventFields {
        duration: Duration::from_millis(1500),
        message: format!("parse {}/profiles/test.yaml: fetch https://sub.test/path via 192.0.2.1:443 password=material", home.display()),
        values: BTreeMap::from([
            ("stage", json!("parse_config")), ("count", json!(3)), ("profile", json!(true)),
            ("float", json!(1.25)), ("nested", json!({"x":1})), ("controllerSecret", json!("material")),
        ]),
    }).await;
    events.bind(home, "run-2", None).await;
    events
        .record(
            LogLevel::Info,
            "core_started",
            EventFields {
                duration: Duration::from_micros(1),
                ..EventFields::default()
            },
        )
        .await;
    let rows = lines(home);
    assert_eq!(rows.len(), 2);
    assert_eq!(rows[0]["src"], "core");
    assert_eq!(rows[0]["lv"], "error");
    assert_eq!(rows[0]["pid"], std::process::id());
    assert_eq!(rows[0]["ev"], "core_start_failed");
    assert_eq!(rows[0]["run"], "run-1");
    assert_eq!(rows[0]["ms"], 1500);
    let msg = rows[0]["msg"].as_str().unwrap();
    assert!(msg.contains("~/profiles/test.yaml"));
    assert!(msg.contains("https://sub.test/path"));
    assert!(msg.contains("192.0.2.1:443"));
    assert!(!rows[0].to_string().contains("material"));
    assert_eq!(
        rows[0]["kv"],
        json!({"stage":"parse_config","count":3,"profile":true})
    );
    assert_eq!(rows[1]["run"], "run-2");
    assert_eq!(rows[1]["ms"], 0);
    assert!(rows[1].get("kv").is_none());
    assert!(rows[1].get("msg").is_none());

    for _ in 0..350 {
        events
            .record(
                LogLevel::Info,
                "core_stage",
                EventFields {
                    values: BTreeMap::from([("stage", Value::from("x".repeat(200)))]),
                    ..EventFields::default()
                },
            )
            .await;
    }
    let rotated = fs::metadata(home.join("logs/core.jsonl.1")).unwrap();
    assert!(rotated.len() >= 65536);
    assert_eq!(rotated.permissions().mode() & 0o777, 0o600);
    assert!(fs::metadata(home.join("logs/core.jsonl")).unwrap().len() < 65536);
    let current = lines(home);
    assert_eq!(
        current.last().unwrap()["kv"]["stage"],
        format!("{}…", "x".repeat(120))
    );
    events.bind("", "", None).await;
    events
        .record(LogLevel::Info, "after_unbind", EventFields::default())
        .await;
    assert_eq!(lines(home).len(), current.len());
}

#[tokio::test]
async fn warning_window_and_continuous_capture_do_not_overwrite_each_other() {
    let _serial = LOGS.lock().await;
    let dir = tempfile::tempdir().unwrap();
    let events = EventLog::new();
    events.bind(dir.path(), "run", None).await;
    let window = events.capture_warnings("core_start_log");
    emit_log(LogLevel::Info, "{}", "ignored");
    emit_log(LogLevel::Warning, "{}", "first password=material");
    let capture = LogCapture::default();
    capture.configure("boot", true, true);
    for _ in 0..40 {
        emit_log(
            LogLevel::Warning,
            "{}",
            "fetch https://sub.test/path token=material",
        );
    }
    window.finish().await;
    emit_log(LogLevel::Error, "{}", "after window");
    capture.flush().await;
    assert_eq!(capture.len(), 1);
    let rows = lines(dir.path());
    assert_eq!(rows.len(), 32);
    assert!(rows[0]["msg"].as_str().unwrap().contains("first"));
    for row in &rows {
        assert_eq!(row["lv"], "warning");
        assert_eq!(row["ev"], "core_start_log");
        assert!(!row["msg"].as_str().unwrap().contains("material"));
    }
    assert!(rows[1]["msg"].as_str().unwrap().contains("sub.test/path"));
}

fn build(version: &str, api: u16) -> Option<CrashHostBuild> {
    Some(CrashHostBuild {
        app_version: version.to_owned(),
        os_api: api,
    })
}

#[tokio::test]
async fn crash_archives_keep_their_host_and_prune_both_files() {
    let dir = tempfile::tempdir().unwrap();
    let logs = dir.path().join("logs");
    let path = logs.join("core-crash.txt");
    let sidecar = path.with_added_extension("host.json");
    let events = EventLog::new();
    events.bind(dir.path(), "first", build("0.7.3.1", 26)).await;
    let original = fs::read(&sidecar).unwrap();
    let host: Value = serde_json::from_slice(&original).unwrap();
    assert_eq!(host["appVersion"], "0.7.3.1");
    assert_eq!(host["osApi"], 26);
    assert_eq!(host["pid"], std::process::id());
    assert!(host["startedAt"].as_i64().unwrap() > 0);
    assert!(matches!(host["abi"].as_str(), Some("arm64-v8a" | "x86_64")));
    let id = uuid::Uuid::parse_str(host["incidentId"].as_str().unwrap()).unwrap();
    assert_eq!(id.get_version_num(), 4);
    events
        .bind(dir.path(), "second", build("0.7.3.1", 26))
        .await;
    assert_eq!(fs::read(&sidecar).unwrap(), original);
    for ms in 1_000_000_000_000_u64..1_000_000_000_003 {
        let fixture = logs.join(format!("core-crash-{ms}.txt"));
        fs::write(&fixture, b"old").unwrap();
        fs::write(fixture.with_added_extension("host.json"), b"{}").unwrap();
    }
    drop(events);
    let mut crash = b"panic: fixture\n".to_vec();
    crash.resize(300 * 1024, b'x');
    fs::write(&path, crash).unwrap();
    let next = EventLog::new();
    next.bind(dir.path(), "third", build("0.7.4", 26)).await;
    let mut archives = fs::read_dir(&logs)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .filter(|p| p != &path && p.extension().is_some_and(|ext| ext == "txt"))
        .collect::<Vec<_>>();
    archives.sort();
    assert_eq!(archives.len(), 3);
    assert!(!logs.join("core-crash-1000000000000.txt.host.json").exists());
    let archived = archives.last().unwrap();
    assert_eq!(archived.metadata().unwrap().len(), 256 * 1024);
    assert!(fs::read(archived).unwrap().starts_with(b"panic: fixture\n"));
    assert_eq!(
        fs::read(archived.with_added_extension("host.json")).unwrap(),
        original
    );
    assert_eq!(path.metadata().unwrap().len(), 0);
    assert_ne!(fs::read(&sidecar).unwrap(), original);
    drop(next);
    EventLog::new()
        .bind(dir.path(), "", build("0.7.4", 256))
        .await;
    assert!(!sidecar.exists());
}

const REPORT: &str =
    r#"{"schema_version":1,"event_id":"fixture","occurred_at":"2024-01-01T00:00:00Z","frames":[]}"#;

#[tokio::test]
async fn consent_is_project_scoped_and_reports_are_strictly_allowlisted() {
    let _serial = LOGS.lock().await;
    let dir = tempfile::tempdir().unwrap();
    let live = MuninRelay::new(dir.path(), false);
    let test = MuninRelay::new(dir.path(), true);
    let cancel = CancellationToken::new();
    let report = Bytes::from_static(REPORT.as_bytes());
    assert_eq!(
        live.send(None, report.clone(), &cancel)
            .await
            .err()
            .unwrap()
            .message,
        "munin_disabled"
    );
    fs::write(dir.path().join("munin-test-since"), b"1600000000000\n").unwrap();
    assert_eq!(
        live.send(None, report.clone(), &cancel)
            .await
            .err()
            .unwrap()
            .message,
        "munin_disabled"
    );
    assert_eq!(
        test.send(None, report.clone(), &cancel)
            .await
            .err()
            .unwrap()
            .message,
        "munin_route_unavailable"
    );
    let marker = dir.path().join("munin-since");
    for invalid in [
        "0",
        "9999999999999",
        "1600000000000                         ",
    ] {
        fs::write(&marker, invalid).unwrap();
        assert_eq!(
            live.send(None, report.clone(), &cancel)
                .await
                .err()
                .unwrap()
                .message,
            "munin_disabled"
        );
    }
    let cfg = parse_and_validate(b"mode: rule\nfind-process-mode: 'off'\nrules: ['MATCH,REJECT']")
        .unwrap();
    let tunnel = Tunnel::from_validated_config(&cfg, None, ConnectionManager::new()).unwrap();
    let route = RuleTransport::new(&tunnel, &cfg.raw, || true);
    fs::write(&marker, "1710000000000").unwrap();
    assert_eq!(
        live.send(Some(&route), report.clone(), &cancel)
            .await
            .err()
            .unwrap()
            .message,
        "munin_disabled"
    );
    fs::write(&marker, "1600000000000").unwrap();
    for invalid in [
        REPORT.replace("[]", "null"),
        REPORT.replace("[]", "[{\"message\":\"not allowed\"}]"),
        REPORT.replace("[]", &format!("[{}]", vec!["{}"; 65].join(","))),
        REPORT.replace("[]", "[],\"build\":{\"stack\":\"not allowed\"}"),
        REPORT.replace("2024-01-01T00:00:00Z", "yesterday"),
        REPORT.replace("fixture", ""),
        format!("{REPORT}{{}}"),
        "x".repeat(MUNIN_REPORT_LIMIT + 1),
    ] {
        let error = live
            .send(Some(&route), invalid.into(), &cancel)
            .await
            .err()
            .unwrap();
        assert_eq!(error.message, "munin_invalid_report");
    }
    cancel.cancel();
    assert_eq!(
        live.send(Some(&route), report, &cancel)
            .await
            .err()
            .unwrap()
            .message,
        "munin_request_failed"
    );
    assert_eq!(tunnel.rules_info()[0].hit_count, 0);
}

#[cfg(not(target_env = "ohos"))]
#[tokio::test]
async fn real_rule_dial_is_single_flight_and_cancellation_closes_the_socket() {
    use tokio::{io::AsyncReadExt, net::TcpListener, time::timeout};
    let _serial = LOGS.lock().await;
    let dir = tempfile::tempdir().unwrap();
    fs::write(dir.path().join("munin-test-since"), "1600000000000").unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let raw = format!(
        "mode: rule\nfind-process-mode: 'off'\nproxies:\n  - name: local\n    type: http\n    server: 127.0.0.1\n    port: {}\nrules: ['MATCH,local']",
        listener.local_addr().unwrap().port()
    );
    let cfg = parse_and_validate(raw.as_bytes()).unwrap();
    let tunnel = Tunnel::from_validated_config(&cfg, None, ConnectionManager::new()).unwrap();
    let route = RuleTransport::new(&tunnel, &cfg.raw, || true);
    let relay = MuninRelay::new(dir.path(), true);
    let cancel = CancellationToken::new();
    let body = Bytes::from_static(REPORT.as_bytes());
    let server = async {
        let (mut peer, _) = listener.accept().await.unwrap();
        let mut request = Vec::new();
        while !request.ends_with(b"\r\n\r\n") {
            assert!(request.len() < 4096);
            request.push(peer.read_u8().await.unwrap());
        }
        assert!(request.starts_with(b"CONNECT munin.rua.plus:443 HTTP/1.1\r\n"));
        let busy = relay
            .send(Some(&route), body.clone(), &cancel)
            .await
            .err()
            .unwrap();
        assert_eq!(busy.message, "munin_busy");
        cancel.cancel();
        assert_eq!(peer.read(&mut [0]).await.unwrap(), 0);
    };
    let send = relay.send(Some(&route), body.clone(), &cancel);
    let (_, result) = timeout(Duration::from_secs(3), async { tokio::join!(server, send) })
        .await
        .unwrap();
    assert_eq!(result.err().unwrap().message, "munin_request_failed");
    assert!(tunnel.stats().is_empty());
}
