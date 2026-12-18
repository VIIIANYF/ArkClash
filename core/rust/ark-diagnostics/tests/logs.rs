use std::time::Duration;

use ark_diagnostics::logs::{
    LOG_LIMIT, LogCapture, LogLevel, describe_log, describe_log_text, plain_log_text,
    sanitize_dns_upstream, sanitize_event_field, sanitize_log_text, truncate_log_utf8,
};
use mahoro_core::logging::emit_log;
use serde_json::Value;
use tokio::time::{advance, timeout};

#[test]
fn recorded_go_diagnostics_cases() {
    for (index, line) in include_str!("../../diagnostics-rs/cases.jsonl")
        .lines()
        .enumerate()
    {
        let case: Value = serde_json::from_str(line).unwrap();
        let args = &case["args"];
        let text = |i: usize| args[i].as_str().unwrap();
        let limit = |i: usize| args[i].as_i64().unwrap();
        let result = match case["fn"].as_str().unwrap() {
            "TruncateLogUTF8" => Value::from(truncate_log_utf8(text(0), limit(1))),
            "PlainLogText" => Value::from(plain_log_text(text(0), limit(1))),
            "SanitizeEventField" => Value::from(sanitize_event_field(text(0), text(1), limit(2))),
            "SanitizeLogText" => Value::from(sanitize_log_text(text(0))),
            "SanitizeDNSUpstream" => Value::from(sanitize_dns_upstream(text(0))),
            "DescribeLogText" => serde_json::to_value(describe_log_text(
                text(0),
                text(1),
                text(2),
                args[3].as_bool().unwrap(),
            ))
            .unwrap(),
            _ => panic!("unknown diagnostics corpus entry"),
        };
        assert!(result == case["ok"], "Go diagnostics case {}", index + 1);
    }
}

#[test]
fn structured_mahoro_templates_and_credentials_are_not_free_text() {
    let dial = describe_log(
        "[{}] dial {} (match {}/{}) {} --> {} error: {error}",
        "[TCP] dial Route (match DomainSuffix/test) Mahoro --> target.test:443 error: dial 192.0.2.1:443: connection refused",
    );
    assert_eq!(dial.event, "dial_failed");
    assert_eq!(dial.reason, "connection refused");
    assert_eq!(dial.rule, "DomainSuffix(test)");
    assert_eq!(dial.source, "Mahoro");
    assert_eq!(dial.target, "target.test:443");
    assert!(!dial.detail.contains("192.0.2.1"));
    let fallback = describe_log(
        "Auth success from %s -> %s",
        "Auth success from 127.0.0.1 -> private",
    );
    assert_eq!(fallback.message, "Auth success from … -> …");
    let malformed = describe_log(
        "[%s] dial %s %s --> %s error: %s",
        "private error: context deadline exceeded",
    );
    assert_eq!(malformed.reason, "timeout");
    assert!(!malformed.message.contains("private"));

    for raw in [
        "Authorization: Basic material",
        "Authorization: Bearer material",
        "{\"controllerSecret\":\"long material\"}",
        "password='long material'",
        "access_token=material",
        "AGE-SECRET-KEY-1MATERIAL",
        "[WG](fixture) private_key=material",
    ] {
        for safe in [plain_log_text(raw, 512), sanitize_log_text(raw)] {
            assert!(!safe.to_ascii_lowercase().contains("material"));
        }
    }
    let scope = sanitize_log_text(
        "OHOS::AppExecFwk::EventQueueBase::GetEvent() 20:05:12 [fe80::1%en0]:443",
    );
    assert_eq!(
        scope,
        "OHOS::AppExecFwk::EventQueueBase::GetEvent() 20:05:12 …"
    );
    assert_eq!(
        sanitize_dns_upstream("https://user:pass@[::bad/private"),
        "…"
    );
    assert_eq!(
        sanitize_dns_upstream("https://u:p@dns.test/dns%2Dquery?x=1#profile"),
        "https://dns.test/dns-query"
    );
    assert_eq!(
        sanitize_log_text("via https://[2001:db8::1]/private?x=1"),
        "via https://…"
    );
}

// Mahoro 的观察者槽是进程级的；在同一测试里覆盖所有切换，避免并行测试互相投递。
#[tokio::test(start_paused = true)]
async fn boot_capture_threshold_clear_cursors_overflow_and_retirement() {
    let capture = LogCapture::default();
    assert!(capture.subscribe().is_none());
    capture.configure("boot", true, false);
    emit_log(LogLevel::Info, "{}", "below threshold");
    const DNS: &str = "[DNS] resolve %s error: %s";
    const MESSAGE: &str =
        "[DNS] resolve target.test error: https://provider.test/link?token=material";
    emit_log(LogLevel::Error, DNS, MESSAGE);
    capture.flush().await;
    let mut a = capture.subscribe().unwrap();
    capture.configure("boot", true, true);
    emit_log(LogLevel::Error, DNS, MESSAGE);
    capture.flush().await;
    let initial = a.next_frame().await.unwrap();
    assert_eq!(initial.header.kind, "snapshot");
    assert_eq!(initial.header.seq, 1);
    assert_eq!(initial.header.config_revision, 0);
    assert_eq!(initial.logs.len(), 1);
    assert!(initial.logs[0].text.detail.contains("provider.test"));
    assert!(!initial.logs[0].text.detail.contains("material"));
    let wire = serde_json::to_value(&initial).unwrap();
    assert_eq!(wire["logs"][0]["event"], "dns_failed");
    assert_eq!(wire["logs"][0]["target"], "target.test");
    assert_eq!(wire["type"], "logs");
    assert_eq!(wire["bootId"], "boot");
    assert!(
        timeout(Duration::from_millis(500), a.next_frame())
            .await
            .is_err()
    );
    let delta = a.next_frame().await.unwrap();
    assert_eq!(delta.header.kind, "delta");
    assert_eq!(delta.header.seq, 2);
    assert_eq!(delta.logs.len(), 1);
    assert!(!delta.logs[0].text.detail.contains("provider.test"));
    assert_ne!(initial.logs[0].id, delta.logs[0].id);
    capture.set_level(LogLevel::Info);
    capture.configure("boot", true, true);
    emit_log(
        LogLevel::Info,
        "[ArkClash] reloaded profile %s",
        "[ArkClash] reloaded profile hidden",
    );
    capture.flush().await;
    let reload = a.next_frame().await.unwrap();
    assert_eq!(reload.logs[0].text.event, "profile_reloaded");
    assert_eq!(reload.header.session_id, initial.header.session_id);
    let mut b = capture.subscribe().unwrap();
    emit_log(LogLevel::Error, "{}", "pending before clear");
    capture.clear();
    capture.flush().await;
    assert!(capture.is_empty());
    let reset = timeout(Duration::from_millis(1), a.next_frame())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(reset.header.kind, "reset");
    assert!(reset.logs.is_empty());
    let first = b.next_frame().await.unwrap();
    assert_eq!(first.header.kind, "snapshot");
    assert!(first.logs.is_empty());

    for i in 0..=LOG_LIMIT {
        emit_log(LogLevel::Info, "{}", &format!("row {i}"));
        if i % 128 == 127 {
            capture.flush().await;
        }
    }
    capture.flush().await;
    let overflow = a.next_frame().await.unwrap();
    assert_eq!(overflow.header.kind, "reset");
    assert_eq!(overflow.header.dropped, LOG_LIMIT as u64 + 1);
    assert_eq!(overflow.header.evicted, 1);
    assert_eq!(overflow.logs.len(), LOG_LIMIT);
    assert_eq!(overflow.logs[0].text.message, "row 1");
    assert_eq!(
        overflow.logs.last().unwrap().text.message,
        format!("row {LOG_LIMIT}")
    );
    drop(b);
    capture.clear();
    let reset = a.next_frame().await.unwrap();
    assert_eq!((reset.header.dropped, reset.header.evicted), (0, 0));
    capture.set_level(LogLevel::Silent);
    emit_log(LogLevel::Error, "{}", "disabled");
    capture.flush().await;
    assert!(capture.is_empty());
    drop(a);
    capture.set_level(LogLevel::Debug);
    emit_log(LogLevel::Debug, "{}", "after page closed");
    capture.flush().await;
    let mut old = capture.subscribe().unwrap();
    assert_eq!(
        old.next_frame().await.unwrap().logs[0].text.message,
        "after page closed"
    );
    let stopped = old.cancellation();
    capture.configure("new-boot", true, false);
    assert!(stopped.is_cancelled());
    assert!(old.next_frame().await.is_none());
    let mut new = capture.subscribe().unwrap();
    assert!(new.next_frame().await.unwrap().logs.is_empty());
    advance(Duration::from_secs(10)).await;
    assert!(
        timeout(Duration::from_secs(2), new.next_frame())
            .await
            .is_err()
    );
    capture.configure("new-boot", false, false);
    assert!(new.next_frame().await.is_none());
    assert!(capture.subscribe().is_none());
}
