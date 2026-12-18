#![cfg(not(target_env = "ohos"))]

use std::io::Write;
use std::sync::Arc;
use std::time::Duration;

use ark_probe::{Handler, Request, RuleTestRequest, Runtime};
use axum::body::Body;
use axum::http::{Method, StatusCode};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use flate2::{Compression, write::GzEncoder};
use hickory_proto::op::{Message, OpCode};
use hickory_proto::rr::{RData, Record};
use mahoro_core::{config::parse_and_validate, stats::ConnectionManager, tunnel::Tunnel};
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::time::{advance, pause, resume, timeout};
use tokio_util::sync::CancellationToken;

const LOCAL: &str = "rules: ['IP-CIDR,127.0.0.0/8,DIRECT,no-resolve', 'MATCH,REJECT']";
const LIMIT: Duration = Duration::from_secs(5);

fn configured(yaml: &str) -> (Runtime, Arc<Tunnel>) {
    let config =
        parse_and_validate(format!("find-process-mode: 'off'\n{yaml}").as_bytes()).unwrap();
    let tunnel = Tunnel::from_validated_config(&config, None, ConnectionManager::new()).unwrap();
    (
        Runtime::new(tunnel.clone(), Arc::new(config.raw), "boot", 17),
        tunnel,
    )
}

async fn listener() -> TcpListener {
    TcpListener::bind("127.0.0.1:0").await.unwrap()
}

fn url(listener: &TcpListener, path: &str) -> String {
    format!("http://{}{}", listener.local_addr().unwrap(), path)
}

async fn request(url: &str, options: Value) -> Request {
    let mut wire = json!({"url":url,"method":"GET","timeout":3000,"bodyMode":"small"});
    for (key, value) in options.as_object().unwrap() {
        wire[key] = value.clone();
    }
    Request::decode(&Method::POST, Body::from(wire.to_string()))
        .await
        .unwrap()
}

async fn accept(listener: &TcpListener) -> (TcpStream, String, Vec<u8>) {
    let (mut stream, _) = listener.accept().await.unwrap();
    let mut head = Vec::new();
    while !head.ends_with(b"\r\n\r\n") {
        assert!(head.len() < 16 << 10);
        head.push(stream.read_u8().await.unwrap());
    }
    let head = String::from_utf8(head).unwrap().to_ascii_lowercase();
    let size = head
        .lines()
        .find_map(|line| line.strip_prefix("content-length: "))
        .map_or(0, |n| n.parse().unwrap());
    let mut body = vec![0; size];
    stream.read_exact(&mut body).await.unwrap();
    (stream, head, body)
}

async fn redirect(stream: &mut TcpStream, code: u16, target: &str) {
    let head =
        format!("HTTP/1.1 {code} Redirect\r\nLocation: {target}\r\nContent-Length: 4\r\n\r\nhere");
    stream.write_all(head.as_bytes()).await.unwrap();
}

fn proxied(proxy: &TcpListener, unified: bool) -> (Runtime, Arc<Tunnel>) {
    configured(&format!(
        "unified-delay: {unified}\nproxies:\n  - {{name: local, type: http, server: 127.0.0.1, port: {}}}\nrules: ['DOMAIN,origin.test,local','MATCH,REJECT']",
        proxy.local_addr().unwrap().port()
    ))
}

#[tokio::test]
async fn four_real_proxy_handshakes_block_both_apis_until_cancel_and_can_be_reused() {
    let proxy = listener().await;
    let (runtime, tunnel) = proxied(&proxy, false);
    let handler = Arc::new(Handler::default());
    timeout(LIMIT, async {
        for _ in 0..2 {
            let cancel = CancellationToken::new();
            let mut probes = tokio::task::JoinSet::new();
            let mut connections = Vec::new();
            for _ in 0..4 {
                let request = request("http://origin.test/", json!({})).await;
                let handler = handler.clone();
                let runtime = runtime.clone();
                let cancel = cancel.clone();
                probes.spawn(async move {
                    handler
                        .probe(Some(&runtime), request, &cancel)
                        .await
                        .err()
                        .unwrap()
                });
                let (peer, head, _) = accept(&proxy).await;
                assert!(head.starts_with("connect origin.test:80 "));
                connections.push(peer);
            }
            let request = request("http://origin.test/", json!({})).await;
            let full = handler
                .probe(Some(&runtime), request, &cancel)
                .await
                .err()
                .unwrap();
            assert_eq!(full.status, StatusCode::TOO_MANY_REQUESTS);
            let rule = RuleTestRequest::parse("origin.test", false).unwrap();
            let full = handler
                .rule_test(Some(&runtime), rule, &cancel)
                .await
                .err()
                .unwrap();
            assert_eq!(full.message, "probe_capacity");
            cancel.cancel();
            while let Some(reply) = probes.join_next().await {
                assert_eq!(reply.unwrap().message, "canceled");
            }
            for mut peer in connections {
                assert_eq!(peer.read(&mut [0]).await.unwrap(), 0);
            }
            assert!(tunnel.stats().is_empty());
        }
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn probe_delay_stops_at_headers_and_unified_delay_excludes_proxy_handshakes() {
    let proxy = listener().await;
    let handler = Handler::default();
    let cancel = CancellationToken::new();
    for unified in [false, true] {
        let (runtime, _) = proxied(&proxy, unified);
        let request = request("http://origin.test/", json!({"timeout":10000})).await;
        let origin = async {
            let (mut peer, _, _) = accept(&proxy).await;
            pause();
            advance(Duration::from_secs(1)).await;
            resume();
            peer.write_all(b"HTTP/1.1 200 OK\r\n\r\n").await.unwrap();
            let mut head = Vec::new();
            while !head.ends_with(b"\r\n\r\n") {
                head.push(peer.read_u8().await.unwrap());
            }
            peer.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\no")
                .await
                .unwrap();
            // 收到第一个正文字节时，响应头计时应已结束。
            tokio::task::yield_now().await;
            peer.write_all(b"k").await.unwrap();
        };
        let ((), result) = timeout(LIMIT, async {
            tokio::join!(origin, handler.probe(Some(&runtime), request, &cancel))
        })
        .await
        .unwrap();
        let reply = result.unwrap();
        assert_eq!(reply.body, "ok");
        if unified {
            assert!((1..1000).contains(&reply.delay));
        } else {
            assert!(reply.delay >= 1000);
        }
    }
}

#[tokio::test]
async fn route_and_revision_retirement_discard_partial_bodies_and_wake_idle_connections() {
    let server = listener().await;
    let handler = Handler::default();
    let cancel = CancellationToken::new();
    for change_route in [true, false] {
        let (runtime, tunnel) = configured(LOCAL);
        let request = request(&url(&server, "/"), json!({})).await;
        let origin = async {
            let (mut stream, _, _) = accept(&server).await;
            stream
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 80\r\n\r\nstale")
                .await
                .unwrap();
            if change_route {
                runtime.route.cancel();
            } else {
                runtime.generation.cancel();
            }
            match stream.read(&mut [0]).await {
                Ok(0) => {}
                Err(error) if error.kind() == std::io::ErrorKind::ConnectionReset => {}
                _ => panic!("旧代次连接未关闭"),
            }
        };
        let ((), reply) = timeout(LIMIT, async {
            tokio::join!(origin, handler.probe(Some(&runtime), request, &cancel))
        })
        .await
        .unwrap();
        let error = reply.err().unwrap();
        assert_eq!(error.status, StatusCode::CONFLICT);
        assert_eq!(error.message, "probe_runtime_changed");
        assert!(tunnel.stats().is_empty());
    }
}

#[tokio::test]
async fn deadlines_cancel_actual_dials_and_batch_time_is_not_reset_per_step() {
    let proxy = listener().await;
    let (runtime, tunnel) = proxied(&proxy, false);
    let handler = Handler::default();
    let cancel = CancellationToken::new();
    let batch = handler.batch(&runtime, &cancel);
    for advance_before_step in [0, 52] {
        pause();
        advance(Duration::from_secs(advance_before_step)).await;
        resume();
        let request = request(
            "http://origin.test/",
            json!({"timeout":if advance_before_step == 0 { 1000 } else { 10000 }}),
        )
        .await;
        let origin = async {
            let (mut stream, _, _) = accept(&proxy).await;
            pause();
            advance(Duration::from_secs(if advance_before_step == 0 {
                2
            } else {
                7
            }))
            .await;
            resume();
            assert_eq!(stream.read(&mut [0]).await.unwrap(), 0);
        };
        let ((), result) = timeout(Duration::from_secs(12), async {
            tokio::join!(origin, batch.probe(request))
        })
        .await
        .unwrap();
        let error = result.err().unwrap();
        assert_eq!(error.status, StatusCode::GATEWAY_TIMEOUT);
        assert_eq!(error.message, "probe_timeout");
        assert!(tunnel.stats().is_empty());
    }
    let request = request("http://origin.test/", json!({})).await;
    let error = batch.probe(request).await.err().unwrap();
    assert_eq!(error.status, StatusCode::GATEWAY_TIMEOUT);
    assert_eq!(tunnel.rules_info()[0].hit_count, 2);
}

async fn dns_question(stream: &mut TcpStream) -> Message {
    let mut data = Vec::new();
    while !data.ends_with(b"\r\n\r\n") {
        assert!(data.len() < 4096);
        data.push(stream.read_u8().await.unwrap());
    }
    let head = std::str::from_utf8(&data).unwrap();
    let encoded = head
        .split_once("?dns=")
        .unwrap()
        .1
        .split_once(' ')
        .unwrap()
        .0;
    Message::from_vec(&URL_SAFE_NO_PAD.decode(encoded).unwrap()).unwrap()
}

async fn dns_reply(stream: &mut TcpStream, query: Message) {
    let mut reply = Message::response(query.metadata.id, OpCode::Query);
    let question = &query.queries[0];
    reply.add_query(question.clone());
    reply.add_answer(Record::from_rdata(
        question.name().clone(),
        60,
        RData::A(std::net::Ipv4Addr::new(192, 0, 2, 7).into()),
    ));
    let bytes = reply.to_vec().unwrap();
    let head = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: application/dns-message\r\nContent-Length: {}\r\n\r\n",
        bytes.len()
    );
    stream.write_all(head.as_bytes()).await.unwrap();
    stream.write_all(&bytes).await.unwrap();
}

#[tokio::test]
async fn canceling_a_probe_does_not_join_or_destroy_an_ordinary_dns_pool() {
    let dns = listener().await;
    let (runtime, tunnel) = configured(&format!(
        "ipv6: false\ndns:\n  enable: true\n  ipv6: false\n  nameserver: ['http://{}']\nrules: ['IP-CIDR,192.0.2.0/24,REJECT','MATCH,REJECT']",
        dns.local_addr().unwrap()
    ));
    let handler = Handler::default();
    let cancel = CancellationToken::new();
    let (start, ready) = tokio::sync::oneshot::channel();
    let server = async {
        let (mut pooled, _) = dns.accept().await.unwrap();
        let ordinary = dns_question(&mut pooled).await;
        start.send(()).unwrap();
        let (mut private, _) = dns.accept().await.unwrap();
        let probe = dns_question(&mut private).await;
        assert_eq!(probe.queries, ordinary.queries);
        cancel.cancel();
        assert_eq!(private.read(&mut [0]).await.unwrap(), 0);
        dns_reply(&mut pooled, ordinary).await;
        let next = dns_question(&mut pooled).await;
        dns_reply(&mut pooled, next).await;
    };
    let client = async {
        ready.await.unwrap();
        let request = request("http://shared.test/", json!({})).await;
        let result = handler.probe(Some(&runtime), request, &cancel).await;
        assert_eq!(result.err().unwrap().message, "canceled");
    };
    let ordinary = async {
        for host in ["shared.test", "next.test"] {
            let result = tunnel.resolver().resolve_real_ip(host).await.unwrap();
            assert_eq!(result.ips[0].to_string(), "192.0.2.7");
        }
    };
    timeout(LIMIT, async { tokio::join!(ordinary, client, server) })
        .await
        .unwrap();
}

#[tokio::test]
async fn canceling_an_ip_rule_releases_its_dns_socket_and_supplemental_dns_has_a_subdeadline() {
    let dns = listener().await;
    let handler = Handler::default();
    for service in [true, false] {
        let rules = if service {
            "'IP-CIDR,192.0.2.0/24,DIRECT','MATCH,REJECT'"
        } else {
            "'MATCH,DIRECT'"
        };
        let (runtime, tunnel) = configured(&format!(
            "ipv6: false\ndns:\n  enable: true\n  ipv6: false\n  nameserver: ['tcp://{}']\nrules: [{rules}]",
            dns.local_addr().unwrap()
        ));
        let cancel = CancellationToken::new();
        let server = async {
            let (mut stream, _) = dns.accept().await.unwrap();
            let len = stream.read_u16().await.unwrap();
            stream
                .read_exact(&mut vec![0; usize::from(len)])
                .await
                .unwrap();
            if service {
                cancel.cancel();
            } else {
                pause();
                advance(Duration::from_secs(3)).await;
                resume();
            }
            assert_eq!(stream.read(&mut [0]).await.unwrap(), 0);
        };
        let client = async {
            if service {
                let request = request("http://cancel.test/", json!({})).await;
                let result = handler.probe(Some(&runtime), request, &cancel).await;
                assert_eq!(result.err().unwrap().message, "canceled");
            } else {
                let request = RuleTestRequest::parse("lookup.test", true).unwrap();
                let result = handler
                    .rule_test(Some(&runtime), request, &cancel)
                    .await
                    .unwrap();
                assert!(result.direct);
                assert_eq!(result.dns_error, "dns_timeout");
                assert!(result.resolved_ip.is_empty());
            }
        };
        timeout(LIMIT, async { tokio::join!(server, client) })
            .await
            .unwrap();
        assert!(tunnel.stats().is_empty());
    }
}

#[tokio::test]
async fn target_method_and_credentials_are_independent_of_controller_and_target_403_is_success() {
    let server = listener().await;
    let (runtime, tunnel) = configured(LOCAL);
    let pause = tunnel.suspend_forwarding();
    pause.wait().await;
    let handler = Handler::default();
    let cancel = CancellationToken::new();
    let target = url(&server, "/path?q=1");
    for method in ["POST", "HEAD", "GET"] {
        let data = if method == "POST" { "key=value" } else { "" };
        let options = json!({"method":method,"body":data,"bodyMode":"json", "headers":{
            "aCCepT":"application/json", "Content-Type":"application/x-www-form-urlencoded",
            "user-agent":"probe", "aUthorization":"Bearer fixture"
        }});
        let request = request(&target, options).await;
        let origin = async {
            let (mut stream, head, body) = accept(&server).await;
            assert!(head.starts_with(&format!("{} /path?q=1 http/1.1", method.to_lowercase())));
            assert_eq!(body, data.as_bytes());
            assert!(head.contains("\r\naccept: application/json\r\n"));
            assert!(head.contains("\r\ncontent-type: application/x-www-form-urlencoded\r\n"));
            assert!(head.contains("\r\nuser-agent: probe\r\n"));
            assert!(head.contains("\r\nauthorization: bearer fixture\r\n"));
            assert!(!head.contains("cookie") && !head.contains("proxy-authorization"));
            stream
                .write_all(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 4\r\n\r\n")
                .await
                .unwrap();
            if method != "HEAD" {
                stream.write_all(b"deny").await.unwrap();
            }
        };
        let ((), reply) = timeout(LIMIT, async {
            tokio::join!(origin, handler.probe(Some(&runtime), request, &cancel))
        })
        .await
        .unwrap();
        let reply = reply.unwrap();
        assert_eq!(reply.status, 403);
        assert_eq!(reply.body, if method == "HEAD" { "" } else { "deny" });
        assert_eq!(reply.url, target);
        assert_eq!(reply.boot_id, "boot");
        assert_eq!(reply.revision, 17);
        assert!(tunnel.stats().is_empty());
    }
}

#[tokio::test]
async fn redirects_never_restore_authorization_or_body_even_on_return_to_the_initial_origin() {
    let source = listener().await;
    let other = listener().await;
    let (runtime, _) = configured(LOCAL);
    let handler = Handler::default();
    let cancel = CancellationToken::new();
    let target = url(&source, "/start");
    let post = json!({"method":"POST", "body":"token=fixture", "headers":{"Authorization":"Bearer fixture"}});
    for code in [307, 308] {
        let request = request(&target, post.clone()).await;
        let origin = async {
            let (mut first, _, _) = accept(&source).await;
            redirect(&mut first, code, "/relay").await;
            let (mut relay, head, body) = accept(&source).await;
            assert!(
                head.starts_with("post /relay ") && head.contains("authorization: bearer fixture")
            );
            assert_eq!(body, b"token=fixture");
            redirect(&mut relay, code, &url(&other, "/private")).await;
        };
        let ((), result) = timeout(LIMIT, async {
            tokio::join!(origin, handler.probe(Some(&runtime), request, &cancel))
        })
        .await
        .unwrap();
        let reply = result.unwrap();
        assert_eq!(reply.status, code);
        assert_eq!(reply.url, url(&source, "/relay"));
        assert_eq!(reply.location, url(&other, "/private"));
        assert_eq!(reply.body, "here");
    }
    let request = request(&target, post).await;
    let origin = async {
        let (mut first, _, _) = accept(&source).await;
        redirect(&mut first, 302, &url(&other, "/away")).await;
        for (listener, path, next) in [
            (&other, "/away", "/same".to_owned()),
            (&other, "/same", url(&source, "/returned")),
            (&source, "/returned", String::new()),
        ] {
            let (mut stream, head, body) = accept(listener).await;
            assert!(head.starts_with(&format!("get {path} ")));
            assert!(!head.contains("authorization") && body.is_empty());
            if next.is_empty() {
                stream
                    .write_all(b"HTTP/1.1 204 No Content\r\n\r\n")
                    .await
                    .unwrap();
            } else {
                redirect(&mut stream, 307, &next).await;
            }
        }
    };
    let ((), result) = timeout(LIMIT, async {
        tokio::join!(origin, handler.probe(Some(&runtime), request, &cancel))
    })
    .await
    .unwrap();
    let reply = result.unwrap();
    assert_eq!(reply.url, url(&source, "/returned"));
    assert_eq!(reply.status, 204);
}

#[tokio::test]
async fn explicit_no_redirect_preserves_raw_location_and_loops_stop_after_ten_requests() {
    let source = listener().await;
    let (runtime, tunnel) = configured(LOCAL);
    let handler = Handler::default();
    let cancel = CancellationToken::new();
    let target = url(&source, "/start");
    let origin = async {
        for _ in 0..11 {
            let (mut stream, _, _) = accept(&source).await;
            redirect(&mut stream, 302, "?again").await;
        }
        let (mut stream, _, _) = accept(&source).await;
        redirect(&mut stream, 302, "http://u:fixture@invalid.test/").await;
    };
    let client = async {
        let controlled = request(&target, json!({"noRedirect":true})).await;
        let reply = handler
            .probe(Some(&runtime), controlled, &cancel)
            .await
            .unwrap();
        assert_eq!(reply.url, target);
        assert_eq!(reply.body, "here");
        assert_eq!(reply.location, "?again");
        for expected in [11, 12] {
            let follow = request(&target, json!({})).await;
            let error = handler
                .probe(Some(&runtime), follow, &cancel)
                .await
                .err()
                .unwrap();
            assert_eq!(error.status, StatusCode::SERVICE_UNAVAILABLE);
            assert_eq!(error.message, "probe_failed");
            assert_eq!(tunnel.rules_info()[0].hit_count, expected);
        }
    };
    timeout(LIMIT, async { tokio::join!(origin, client) })
        .await
        .unwrap();
}

#[tokio::test]
async fn incomplete_responses_stop_at_headers_or_first_scan_evidence_and_gzip_limits_are_decoded() {
    let source = listener().await;
    let (runtime, tunnel) = configured(LOCAL);
    let handler = Handler::default();
    let cancel = CancellationToken::new();
    let target = url(&source, "/");
    for mode in ["none", "scan", "json", "html"] {
        let options = if mode == "scan" {
            json!({"bodyMode":mode,"scanPattern":"MARKER"})
        } else {
            json!({"bodyMode":mode})
        };
        let request = request(&target, options).await;
        let origin = async {
            let (mut stream, head, _) = accept(&source).await;
            assert!(head.contains("accept-encoding: gzip"));
            if matches!(mode, "none" | "scan") {
                stream
                    .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 990000\r\n\r\n")
                    .await
                    .unwrap();
                if mode == "scan" {
                    let mut page = vec![b'a'; (32 << 10) - 3];
                    page.extend_from_slice(b"MARKER");
                    stream.write_all(&page).await.unwrap();
                }
                assert_eq!(stream.read(&mut [0]).await.unwrap(), 0);
            } else {
                let mut gzip = GzEncoder::new(Vec::new(), Compression::fast());
                gzip.write_all(&vec![b'x'; (512 << 10) + 1]).unwrap();
                let body = gzip.finish().unwrap();
                let head = format!(
                    "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: {}\r\n\r\n",
                    body.len()
                );
                stream.write_all(head.as_bytes()).await.unwrap();
                stream.write_all(&body).await.unwrap();
            }
        };
        let ((), result) = timeout(LIMIT, async {
            tokio::join!(origin, handler.probe(Some(&runtime), request, &cancel))
        })
        .await
        .unwrap();
        match mode {
            "none" => assert!(result.unwrap().body.is_empty()),
            "scan" => assert_eq!(result.unwrap().body, "MARKER"),
            "json" => assert_eq!(result.err().unwrap().message, "probe_failed"),
            _ => assert_eq!(result.unwrap().body, "x".repeat(512 << 10)),
        }
        assert!(tunnel.stats().is_empty());
    }
}
