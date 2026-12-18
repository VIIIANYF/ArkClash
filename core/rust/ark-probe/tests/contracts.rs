use std::sync::Arc;

use ark_probe::{Handler, Request, RuleTestRequest, Runtime};
use axum::body::Body;
use axum::http::{Method, StatusCode};
use mahoro_core::{config::parse_and_validate, stats::ConnectionManager, tunnel::Tunnel};
use mahoro_dns::resolver::QueryInitiator;
use serde_json::json;
use tokio_util::sync::CancellationToken;

fn configured(yaml: &str) -> (Runtime, Arc<Tunnel>) {
    let config = parse_and_validate(yaml.as_bytes()).unwrap();
    let tunnel = Tunnel::from_validated_config(&config, None, ConnectionManager::new()).unwrap();
    let runtime = Runtime::new(tunnel.clone(), Arc::new(config.raw), "boot", 11);
    (runtime, tunnel)
}

#[tokio::test]
async fn validates_each_service_field_before_admission_without_echoing_values() {
    let valid =
        json!({"url":"http://local.test/", "timeout":10000, "method":"GET", "bodyMode":"none"});
    for (field, value, reason) in [
        ("url", json!("http://name:private@local.test/"), "url"),
        ("url", json!("https://@local.test/"), "url"),
        ("url", json!("file:///local"), "url"),
        ("url", json!("https:///local.test"), "url"),
        ("url", json!("http://local.test:0/"), "url"),
        ("url", json!("http://local.test/path\u{0}"), "url"),
        (
            "url",
            json!(format!("http://local.test/{}", "x".repeat(2048))),
            "url",
        ),
        ("method", json!("PUT"), "method"),
        ("timeout", json!(0), "timeout"),
        ("timeout", json!(10001), "timeout"),
        ("body", json!("界".repeat(2731)), "body"),
        ("headers", json!({"Accept":"x".repeat(16384)}), "request"),
        ("headers", json!({"Cookie":"private"}), "headers"),
        ("headers", json!({"Host":"private"}), "headers"),
        (
            "headers",
            json!({"Proxy-Authorization":"private"}),
            "headers",
        ),
        (
            "headers",
            json!({"Authorization":"private\r\nCookie: injected"}),
            "headers",
        ),
        ("headers", json!({"Accept":"private\u{7f}"}), "headers"),
        ("headers", json!({"accept":"a","Accept":"b"}), "headers"),
        ("bodyMode", json!("unbounded"), "body_mode"),
        ("bodyMode", json!("scan"), "scan_pattern"),
        ("scanPattern", json!("region"), "scan_pattern"),
        ("unexpected", json!(true), "request"),
    ] {
        let mut data = valid.clone();
        data[field] = value;
        let error = Request::decode(&Method::POST, Body::from(data.to_string()))
            .await
            .err()
            .unwrap();
        assert_eq!(error.status, StatusCode::BAD_REQUEST);
        assert_eq!(error.message, format!("invalid_probe_{reason}"));
    }
    for pattern in ["[", "region(?=US)", r"(US)\1", &"x".repeat(513)] {
        let mut data = valid.clone();
        data["bodyMode"] = json!("scan");
        data["scanPattern"] = json!(pattern);
        let error = Request::decode(&Method::POST, Body::from(data.to_string()))
            .await
            .err()
            .unwrap();
        assert_eq!(error.message, "invalid_probe_scan_pattern");
    }
    let trailing = Request::decode(&Method::POST, Body::from(format!("{valid} {{}}")))
        .await
        .err()
        .unwrap();
    assert_eq!(trailing.message, "invalid_probe_request");
    let legacy = Request::decode(&Method::GET, Body::empty())
        .await
        .err()
        .unwrap();
    assert_eq!(legacy.status, StatusCode::METHOD_NOT_ALLOWED);
    assert_eq!(legacy.message, "invalid_probe_method");
    let request = Request::decode(&Method::POST, Body::from(valid.to_string()))
        .await
        .unwrap();
    let stopped = Handler::default()
        .probe(None, request, &CancellationToken::new())
        .await
        .err()
        .unwrap();
    assert_eq!(stopped.status, StatusCode::CONFLICT);
    assert_eq!(stopped.message, "probe_runtime_changed");
}

#[tokio::test]
async fn malformed_rule_requests_are_distinct_from_bad_targets_and_stopped_state() {
    let invalid = RuleTestRequest::decode(&Method::GET, Body::empty())
        .await
        .err()
        .unwrap();
    assert_eq!(invalid.status, StatusCode::METHOD_NOT_ALLOWED);
    assert_eq!(invalid.message, "invalid_rule_test_method");
    for raw in [
        r#"["example.test",false]"#.to_owned(),
        r#"{"target":"example.test","private":true}"#.to_owned(),
        r#"{"target":"example.test"} {}"#.to_owned(),
        r#"{"target":"example.test","resolveDns":"false"}"#.to_owned(),
        format!("{}{{}}", " ".repeat(4096)),
    ] {
        let error = RuleTestRequest::decode(&Method::POST, Body::from(raw))
            .await
            .err()
            .unwrap();
        assert_eq!(error.message, "invalid_rule_test_request");
    }
    for target in [
        " ",
        "bad host",
        "bad\0host",
        "a.test:0",
        "a.test:65536",
        "https://",
        "http://bad.test:0/",
        ":80",
        &"x".repeat(513),
    ] {
        let error = RuleTestRequest::parse(target, false).err().unwrap();
        assert_eq!(error.message, "invalid_rule_test_target");
    }
    let request = RuleTestRequest::parse("example.test", false).unwrap();
    let error = Handler::default()
        .rule_test(None, request, &CancellationToken::new())
        .await
        .err()
        .unwrap();
    assert_eq!(error.status, StatusCode::CONFLICT);
    assert_eq!(error.message, "rule_test_not_ready");
}

#[tokio::test]
async fn metadata_preserves_target_port_ip_and_hosts_without_rule_or_traffic_accounting() {
    let (runtime, tunnel) = configured(
        "find-process-mode: 'off'\nhosts: {chosen.test: 192.0.2.7}\nrules: ['DST-PORT,80,REJECT', 'IP-CIDR,192.0.2.0/24,DIRECT,no-resolve', 'MATCH,REJECT']",
    );
    let handler = Handler::default();
    for (input, host, port, ip, position) in [
        (" plain.test./more ", "plain.test", 443, "", 3),
        ("name.test:1234", "name.test", 1234, "", 3),
        ("http://name.test/path", "name.test", 80, "", 1),
        ("https://name.test/path", "name.test", 443, "", 3),
        (
            "https://chosen.test:8443/path",
            "chosen.test",
            8443,
            "192.0.2.7",
            2,
        ),
        ("192.0.2.3:53", "192.0.2.3", 53, "192.0.2.3", 2),
        ("192.0.2.4", "192.0.2.4", 443, "192.0.2.4", 2),
        ("[2001:db8::7]:443", "2001:db8::7", 443, "2001:db8::7", 3),
        ("2001:db8::8", "2001:db8::8", 443, "2001:db8::8", 3),
    ] {
        let request = RuleTestRequest::parse(input, false).unwrap();
        let reply = handler
            .rule_test(Some(&runtime), request, &CancellationToken::new())
            .await
            .unwrap();
        assert_eq!(reply.target, input.trim());
        assert_eq!(reply.host, host);
        assert_eq!(reply.port, port);
        assert_eq!(reply.resolved_ip, ip);
        assert_eq!(reply.rule_index, position);
        assert_eq!(reply.direct, position == 2);
        assert_eq!(reply.blocked, position != 2);
        if host == "chosen.test" {
            assert_eq!(reply.dns_mode, "hosts");
            assert_eq!(reply.rule_type, "IPCIDR");
        }
    }
    assert!(tunnel.stats().is_empty());
    assert!(
        tunnel
            .rules_info()
            .iter()
            .all(|rule| rule.hit_count == 0 && rule.miss_count == 0)
    );
}

#[tokio::test]
async fn rule_test_uses_internal_tcp_metadata_and_keeps_mandatory_dns_enabled() {
    let (runtime, tunnel) = configured(
        r#"
find-process-mode: 'off'
ipv6: false
dns:
  enable: true
  ipv6: false
  nameserver: ['rcode://success']
rules:
  - IP-CIDR,192.0.2.0/24,DIRECT
  - AND,((IN-TYPE,INNER),(NETWORK,TCP),(PROCESS-NAME,mihomo)),REJECT
  - MATCH,DIRECT
"#,
    );
    let (tx, mut queries) = tokio::sync::mpsc::unbounded_channel();
    tunnel
        .resolver()
        .set_query_observer(Some(Arc::new(move |event| {
            tx.send(event.initiator).unwrap();
        })));
    let handler = Handler::default();
    let request = RuleTestRequest::parse("routing.test", false).unwrap();
    let result = handler
        .rule_test(Some(&runtime), request, &CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(result.rule_index, 2);
    assert!(result.blocked);
    assert_eq!(queries.try_recv().unwrap(), QueryInitiator::Rule);
    assert!(queries.try_recv().is_err());
    tunnel.resolver().set_query_observer(None);
}

#[tokio::test]
async fn dry_run_expands_the_live_chain_and_keeps_dns_failure_in_the_success_dto() {
    let (runtime, tunnel) = configured(
        r#"
find-process-mode: 'off'
ipv6: false
dns:
  enable: true
  ipv6: false
  nameserver: ['rcode://success']
proxy-groups:
  - {name: choice, type: select, proxies: [REJECT-DROP, DIRECT]}
rules: ['DOMAIN,sample.test,choice', 'DOMAIN,sample.test,choice', 'MATCH,DIRECT']
"#,
    );
    tunnel.set_rules_disabled(&[(0, true)].into());
    let (tx, mut queries) = tokio::sync::mpsc::unbounded_channel();
    tunnel
        .resolver()
        .set_query_observer(Some(Arc::new(move |event| {
            tx.send(event.initiator).unwrap();
        })));
    let handler = Handler::default();
    let cancel = CancellationToken::new();
    let run = |request| handler.rule_test(Some(&runtime), request, &cancel);
    let blocked = run(RuleTestRequest::parse("sample.test", true).unwrap())
        .await
        .unwrap();
    let mut dto = serde_json::to_value(blocked).unwrap();
    assert!(dto["delay"].is_u64());
    dto.as_object_mut().unwrap().remove("delay");
    assert_eq!(
        dto,
        json!({
            "target":"sample.test", "host":"sample.test", "port":443, "mode":"rule",
            "ruleType":"Domain", "rulePayload":"sample.test", "ruleIndex":2, "ruleTotal":3,
            "adapter":"choice", "chain":["choice","REJECT-DROP"], "resolvedIp":"", "dnsMode":"normal",
            "dnsError":"", "blocked":true, "direct":false, "bootId":"boot", "revision":11
        })
    );
    tunnel.select_proxy("choice", "DIRECT").unwrap();
    let direct = run(RuleTestRequest::parse("sample.test", false).unwrap())
        .await
        .unwrap();
    assert_eq!(direct.chain, ["choice", "DIRECT"]);
    assert!(direct.direct && !direct.blocked && direct.dns_error.is_empty());
    assert!(queries.try_recv().is_err());
    let default_dns =
        RuleTestRequest::decode(&Method::POST, Body::from(r#"{"target":"sample.test"}"#))
            .await
            .unwrap();
    let result = run(default_dns).await.unwrap();
    assert_eq!(queries.try_recv().unwrap(), QueryInitiator::Rule);
    assert_eq!(result.dns_error, "dns_resolve_failed");
    assert!(result.direct && result.resolved_ip.is_empty());
    tunnel.resolver().set_query_observer(None);
    assert!(
        tunnel
            .rules_info()
            .iter()
            .all(|rule| rule.hit_count == 0 && rule.miss_count == 0)
    );
    assert!(tunnel.stats().is_empty());
    runtime.generation.cancel();
    let retired = run(RuleTestRequest::parse("sample.test", false).unwrap())
        .await
        .err()
        .unwrap();
    assert_eq!(retired.message, "rule_test_runtime_changed");
}
