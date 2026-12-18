use std::net::Ipv4Addr;
use std::sync::Arc;
use std::time::{Duration, UNIX_EPOCH};

use ark_diagnostics::{DNS_LIMIT, DnsRecord, Hub, Identity};
use axum::http::StatusCode;
use hickory_proto::op::{Message, OpCode, Query, ResponseCode};
use hickory_proto::rr::{
    Name, RData, Record, RecordType,
    rdata::{CNAME, TXT},
};
use hickory_proto::serialize::binary::{BinDecodable, BinEncodable};
use mahoro_core::config::parse_and_validate;
use mahoro_core::stats::ConnectionManager;
use mahoro_core::tunnel::Tunnel;
use mahoro_dns::resolver::{QueryInitiator, QueryRecord, with_query_initiator};
use tokio::net::UdpSocket;
use tokio::time::timeout;

fn tunnel(upstream: &str) -> Arc<Tunnel> {
    let yaml = format!(
        "find-process-mode: 'off'\ndns:\n  enable: true\n  enhanced-mode: fake-ip\n  fake-ip-range: 198.18.0.1/16\n  nameserver: ['{upstream}']\nrules: ['MATCH,REJECT']\n"
    );
    let config = parse_and_validate(yaml.as_bytes()).unwrap();
    Tunnel::from_validated_config(&config, None, ConnectionManager::new()).unwrap()
}

fn request(domain: &str) -> Message {
    let mut request = Message::query();
    request.add_query(Query::query(
        Name::from_ascii(domain).unwrap(),
        RecordType::A,
    ));
    request
}

#[test]
fn records_own_answer_data_preserve_query_start_and_use_dns_mnemonics() {
    let name = Name::from_ascii("query.test.").unwrap();
    let query = Query::query(name.clone(), RecordType::A);
    let mut message = Message::response(1, OpCode::Query);
    for data in [
        RData::A(Ipv4Addr::new(192, 0, 2, 7).into()),
        RData::AAAA("2001:db8::7".parse().unwrap()),
        RData::CNAME(CNAME(Name::from_ascii("target.test.").unwrap())),
        RData::TXT(TXT::try_from("diagnostics".to_owned()).unwrap()),
    ] {
        message.add_answer(Record::from_rdata(name.clone(), 60, data));
    }
    let observed = DnsRecord::from(QueryRecord {
        question: &query,
        message: Some(&message),
        initiator: QueryInitiator::Direct,
        upstream: Some("tcp://127.0.0.1:15353"),
        cached: true,
        start: UNIX_EPOCH,
        elapsed: Duration::from_millis(8),
        error: None,
    });
    drop(message);
    assert_eq!(observed.domain, "query.test");
    assert_eq!(observed.rcode, "NOERROR");
    assert_eq!(observed.time, "1970-01-01T00:00:00Z");
    assert_eq!(observed.delay, 8);
    assert_eq!(observed.initiator, "direct");
    assert_eq!(
        observed.answers,
        ["192.0.2.7", "2001:db8::7", "target.test", "\"diagnostics\""]
    );
    let failed = DnsRecord::from(QueryRecord {
        question: &query,
        message: None,
        initiator: QueryInitiator::Other,
        upstream: None,
        cached: false,
        start: UNIX_EPOCH,
        elapsed: Duration::ZERO,
        error: Some("timeout"),
    });
    assert!(failed.answers.is_empty());
    assert_eq!(
        (failed.error, failed.rcode, failed.initiator),
        ("timeout", "", "other")
    );
}

#[tokio::test(start_paused = true)]
async fn queue_boundary_reset_and_late_snapshot_preserve_order_and_distinct_counters() {
    let tunnel = tunnel("rcode://success");
    let hub = Hub::new();
    hub.start(Identity::new("boot", 2), &tunnel);
    let mut page = hub.dns("boot", 2).unwrap();
    let first = page.next_frame().await.unwrap();
    assert!(first.records.is_empty() && first.added.is_empty());
    let mut stats = hub.stats("boot", 2).unwrap();
    for i in 0..256 {
        tunnel
            .resolver()
            .exchange_upstream(&request(&format!("q{i}.test.")))
            .await
            .unwrap();
    }
    let delta = page.next_frame().await.unwrap();
    assert_eq!(delta.header.kind, "delta");
    assert_eq!(delta.added.len(), 256);
    assert_eq!(delta.added[0].domain, "q0.test");
    let mut lagging = hub.dns("boot", 2).unwrap();
    for i in 256..DNS_LIMIT + 5 {
        tunnel
            .resolver()
            .exchange_upstream(&request(&format!("q{i}.test.")))
            .await
            .unwrap();
    }
    let initial = lagging.next_frame().await.unwrap();
    assert_eq!(initial.records.len(), 256);
    assert_eq!(initial.header.evicted, 0);
    let reset = page.next_frame().await.unwrap();
    assert_eq!(reset.header.kind, "reset");
    assert_eq!(reset.header.dropped, (DNS_LIMIT + 5 - 256) as u64);
    assert_eq!(reset.header.evicted, 5);
    assert_eq!(reset.records.len(), DNS_LIMIT);
    assert_eq!(reset.records.first().unwrap().domain, "q5.test");
    assert_eq!(reset.records.last().unwrap().domain, "q3004.test");
    let late = hub.dns("boot", 2).unwrap().next_frame().await.unwrap();
    assert_eq!(late.header.dropped, 0);
    assert_eq!(late.header.evicted, 5);
    assert_eq!(late.records[0].id, reset.records[0].id);
    assert_eq!(
        lagging.next_frame().await.unwrap().records[0].id,
        reset.records[0].id
    );
    let frame = stats.next_frame().await.unwrap();
    assert_eq!(frame.queried, (DNS_LIMIT + 5) as u64);
    assert_eq!(frame.dns, DNS_LIMIT);
    assert_eq!(frame.dns_cached, 0);
    hub.stop().wait().await;
    assert!(page.next_frame().await.is_none());
    assert!(stats.next_frame().await.is_none());
}

#[tokio::test]
async fn real_cache_hit_clear_and_stale_rejection_keep_history_and_fake_ip_leases() {
    let socket = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
    let upstream = format!("udp://{}", socket.local_addr().unwrap());
    let tunnel = tunnel(&upstream);
    let hub = Hub::new();
    hub.start(Identity::new("boot", 1), &tunnel);
    let mut stats = hub.stats("boot", 1).unwrap();
    let server = tokio::spawn(async move {
        let mut buf = [0; 1024];
        for _ in 0..2 {
            let (n, peer) = socket.recv_from(&mut buf).await.unwrap();
            let req = Message::from_bytes(&buf[..n]).unwrap();
            let q = &req.queries[0];
            let mut reply = Message::response(req.metadata.id, OpCode::Query);
            reply.add_query(q.clone());
            reply.add_answer(Record::from_rdata(
                q.name().clone(),
                90,
                RData::A(Ipv4Addr::new(192, 0, 2, 7).into()),
            ));
            socket
                .send_to(&reply.to_bytes().unwrap(), peer)
                .await
                .unwrap();
        }
    });
    let query = request("cache.test.");
    let resolver = tunnel.resolver();
    let lease = resolver.exchange(&request("fake.test.")).await.unwrap();
    let RData::A(ip) = lease.answers[0].data else {
        panic!("未分配虚拟地址")
    };
    let exchange =
        || with_query_initiator(QueryInitiator::Rule, resolver.exchange_upstream(&query));
    exchange().await.unwrap();
    exchange().await.unwrap();
    assert_eq!(
        hub.clear_dns_cache("boot", 2).unwrap_err().status,
        StatusCode::CONFLICT
    );
    exchange().await.unwrap();
    hub.clear_dns_cache("boot", 1).unwrap();
    exchange().await.unwrap();
    timeout(Duration::from_secs(2), server)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        resolver.lookup_fakeip_host(ip.0.into()).as_deref(),
        Some("fake.test")
    );
    let records = hub
        .dns("boot", 1)
        .unwrap()
        .next_frame()
        .await
        .unwrap()
        .records;
    assert_eq!(records.len(), 5);
    assert_eq!(records[0].initiator, "app");
    for (record, cached) in records[1..].iter().zip([false, true, true, false]) {
        assert_eq!(record.cached, cached);
        assert_eq!(record.answers, ["192.0.2.7"]);
        assert_eq!(record.initiator, "rule");
        assert_eq!(record.upstream, upstream);
    }
    let current = stats.next_frame().await.unwrap();
    assert_eq!(
        (current.dns, current.dns_cached, current.queried),
        (5, 2, 5)
    );
    for _ in 0..DNS_LIMIT {
        resolver.exchange(&request("another.test.")).await.unwrap();
    }
    let current = hub.stats("boot", 1).unwrap().next_frame().await.unwrap();
    assert_eq!(
        (current.dns, current.dns_cached, current.queried),
        (DNS_LIMIT, 0, 3005)
    );
    hub.stop().wait().await;
}

#[tokio::test]
async fn suspended_inflight_query_cannot_cross_reload_or_a_replaced_hook() {
    let socket = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
    let old = tunnel(&format!("udp://{}", socket.local_addr().unwrap()));
    let next = tunnel("rcode://success");
    let hub = Hub::new();
    hub.start(Identity::new("boot", 1), &old);
    let capture = hub.capture("boot").unwrap();
    let mut previous_page = hub.dns("boot", 1).unwrap();
    let resolver = old.resolver().clone();
    let request_task =
        tokio::spawn(async move { resolver.exchange_upstream(&request("old.test.")).await });
    let mut buf = [0; 1024];
    let (n, peer) = timeout(Duration::from_secs(2), socket.recv_from(&mut buf))
        .await
        .unwrap()
        .unwrap();
    let req = Message::from_bytes(&buf[..n]).unwrap();
    let mut reply = Message::response(req.metadata.id, OpCode::Query);
    reply.add_query(req.queries[0].clone());
    reply.metadata.response_code = ResponseCode::NXDomain;
    hub.begin_reload().wait().await;
    assert!(previous_page.next_frame().await.is_none());
    assert!(!capture.cancellation().is_cancelled());
    hub.end_reload(Identity::new("boot", 2), &old);
    socket
        .send_to(&reply.to_bytes().unwrap(), peer)
        .await
        .unwrap();
    let answer = request_task.await.unwrap().unwrap();
    assert_eq!(answer.metadata.response_code, ResponseCode::NXDomain);
    let mut new_page = hub.dns("boot", 2).unwrap();
    assert!(new_page.next_frame().await.unwrap().records.is_empty());
    hub.begin_reload().wait().await;
    hub.end_reload(Identity::new("boot", 3), &next);
    assert!(new_page.next_frame().await.is_none());
    old.resolver()
        .exchange(&request("old.test."))
        .await
        .unwrap();
    next.resolver()
        .exchange(&request("new.test."))
        .await
        .unwrap();
    let frame = hub.dns("boot", 3).unwrap().next_frame().await.unwrap();
    assert_eq!(frame.records.len(), 1);
    assert_eq!(frame.records[0].domain, "new.test");
    hub.start(Identity::new("replacement", 1), &old)
        .wait()
        .await;
    assert!(capture.cancellation().is_cancelled());
    assert_eq!(
        hub.capture("boot").err().unwrap().status,
        StatusCode::CONFLICT
    );
    hub.stop().wait().await;
}
