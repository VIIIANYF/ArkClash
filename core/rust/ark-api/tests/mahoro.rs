use std::sync::Arc;

use ark_api::internal_router;
use axum::Router;
use axum::body::{Body, to_bytes};
use axum::http::{Method, Request, StatusCode};
use axum::response::Response;
use mahoro_api::RunningConfig;
use mahoro_common::metadata::{InboundType, Metadata, Network};
use mahoro_core::config::parse_and_validate;
use mahoro_core::stats::{ConnectionManager, ConnectionObserver, ConnectionTracker, DialFailure};
use mahoro_core::tunnel::Tunnel;
use serde_json::Value;
use tower::ServiceExt;

mod contracts;
mod subsystems;

fn running() -> RunningConfig {
    configured(
        br#"
mode: rule
find-process-mode: 'off'
profile:
  store-selected: false
rules:
  - IP-CIDR,127.0.0.0/8,DIRECT,no-resolve
  - MATCH,REJECT
"#,
    )
}

fn configured(yaml: &[u8]) -> RunningConfig {
    #[cfg(target_env = "ohos")]
    ark_platform::install_network_hooks();
    let config = parse_and_validate(yaml).unwrap();
    let tunnel = Tunnel::from_validated_config(&config, None, ConnectionManager::new()).unwrap();
    RunningConfig {
        raw: Arc::new(config.raw),
        tunnel,
    }
}

fn temporary_home() -> tempfile::TempDir {
    #[cfg(target_env = "ohos")]
    {
        ark_platform::install_network_hooks();
        tempfile::tempdir_in(".").unwrap()
    }
    #[cfg(not(target_env = "ohos"))]
    tempfile::tempdir().unwrap()
}

#[tokio::test]
async fn tailscale_login_fails_closed_and_releases_its_state_directory() {
    use mahoro_core::config::parse_and_validate_at;
    use mahoro_outbound::tailscale_network::set_tailscale_network_provider;
    use std::io::{Error, ErrorKind};

    let home = temporary_home();
    let config = parse_and_validate_at(
        br#"
find-process-mode: 'off'
proxies:
  - {name: overlay, type: tailscale, state-dir: session, control-url: 'http://127.0.0.1:1'}
rules: ['MATCH,REJECT']
"#,
        home.path(),
    )
    .unwrap();
    let tunnel =
        Tunnel::from_validated_config_at(&config, None, ConnectionManager::new(), home.path())
            .unwrap();
    let node = tunnel.get_proxy("overlay").unwrap();
    let ctx = tunnel.dial_context();
    let state = home.path().join("session");
    assert!(!state.exists());

    let previous = set_tailscale_network_provider(Some(Arc::new(|| {
        Err(Error::new(ErrorKind::NetworkDown, "private interface"))
    })));
    let result = node.tailscale_login(&ctx).await;
    set_tailscale_network_provider(previous.clone());
    let error = result.unwrap_err();
    assert_eq!(error.kind(), ErrorKind::NetworkDown);
    assert!(!error.to_string().contains("private interface"));

    #[cfg(target_env = "ohos")]
    {
        // 实验开关和 Network Kit 都可能拒绝，必须分别观测，不能把缺工厂误判成平台拒绝。
        let network = previous.expect("OHOS network provider")().unwrap();
        let (shutdown, watch) = tokio::sync::watch::channel(false);
        match network.monitor.watch(watch) {
            Ok((mut events, _handle)) => {
                (network.interface_addrs)().unwrap();
                shutdown.send(true).unwrap();
                tokio::time::timeout(std::time::Duration::from_secs(2), async {
                    while events.recv().await.is_some() {}
                })
                .await
                .unwrap();
            }
            Err(e) => {
                // 裸 shell 的注册接口可能只报内部错误。须独立验证查询确实无权限，
                // 不能让有权限设备上的注册故障通过，也不能把 2100003 映射为权限拒绝。
                match e.to_string().as_str() {
                    "OH_NetConn_RegisterDefaultNetConnCallback: 2100003" => {
                        assert_eq!(e.kind(), ErrorKind::Other);
                        let dns = mahoro_dns::system_dns_provider().unwrap();
                        let denial = dns.servers().await.unwrap_err();
                        assert_eq!(denial.kind(), ErrorKind::PermissionDenied, "{denial}");
                        assert!(matches!(
                            denial.to_string().as_str(),
                            "OH_NetConn_GetDefaultNet: 201" | "OH_NetConn_GetDefaultNet: 2100208"
                        ));
                    }
                    "OH_NetConn_RegisterDefaultNetConnCallback: 201"
                    | "OH_NetConn_RegisterDefaultNetConnCallback: 2100208"
                    | "OH_NetConn_GetDefaultNet: 201"
                    | "OH_NetConn_GetDefaultNet: 2100208" => {
                        assert_eq!(e.kind(), ErrorKind::PermissionDenied);
                    }
                    _ => panic!("unexpected network monitor error: {e}"),
                }
                assert_eq!(
                    (network.interface_addrs)().unwrap_err().kind(),
                    ErrorKind::NotConnected
                );
                println!("Network Kit refused Tailscale discovery: {e}");
            }
        }
        let error = node.tailscale_login(&ctx).await.unwrap_err();
        assert_eq!(error.kind(), ErrorKind::PermissionDenied);
        assert!(error.to_string().contains("TS_RS_EXPERIMENT"));
    }
    #[cfg(unix)]
    std::fs::File::open(state).unwrap().try_lock().unwrap();
}

#[tokio::test]
async fn geo_updates_preserve_manual_choices_without_persisting_them_across_profiles() {
    use mahoro_core::Geodata;
    use mahoro_core::cache::CacheStore;
    use mahoro_core::config::parse_and_validate_at;

    let dir = temporary_home();
    let home = dir.path();
    // 单个 CN 列表，只有 192.0.2.1/32。
    let mut bytes = vec![
        10, 14, 10, 2, b'C', b'N', 18, 8, 10, 4, 192, 0, 2, 1, 16, 32,
    ];
    std::fs::write(home.join("GeoIP.dat"), &bytes).unwrap();
    let config = parse_and_validate_at(
        br#"
find-process-mode: 'off'
geodata-mode: true
profile: {store-selected: true}
proxy-groups: [{name: pick, type: select, proxies: [DIRECT, REJECT]}]
rules: ['GEOIP,cn,pick,no-resolve', 'MATCH,DIRECT']
"#,
        home,
    )
    .unwrap();
    let cache = Arc::new(CacheStore::in_memory().unwrap());
    let tunnel = Tunnel::from_validated_config_at(
        &config,
        Some(cache.clone()),
        ConnectionManager::new(),
        home,
    )
    .unwrap();
    tunnel
        .select_proxy_manually("pick", "REJECT")
        .await
        .unwrap();
    let target = |last| Metadata {
        dst_ip: Some(std::net::Ipv4Addr::new(192, 0, 2, last).into()),
        dst_port: 443,
        inbound_type: InboundType::Tun,
        ..Default::default()
    };
    let geo = tunnel.geo_runtime().unwrap();
    bytes[13] = 2;
    let update = geo.prepare_update(Geodata::GeoIp, bytes).await.unwrap();
    assert!(tunnel.dry_run_match(target(1)).await.unwrap().blocked);
    geo.install(update).unwrap();
    assert!(tunnel.dry_run_match(target(1)).await.unwrap().direct);
    assert!(tunnel.dry_run_match(target(2)).await.unwrap().blocked);

    let next = Tunnel::reload_validated_config_at(
        &config,
        Some(cache.clone()),
        &tunnel,
        &config.raw,
        home,
    )
    .unwrap();
    let preview = next.dry_run_match(target(2)).await.unwrap();
    assert_eq!(preview.adapter, "pick");
    assert!(preview.direct);
    assert!(!cache.store_selected());
    assert!(cache.selected_map().unwrap().is_empty());
}

#[tokio::test]
async fn provider_files_publish_valid_snapshots_and_survive_reload() {
    use mahoro_core::config::parse_and_validate_at;
    use mahoro_outbound::adapter::url_test_delay_expected_cancellable;
    use std::time::Duration;
    use tokio_util::sync::CancellationToken;

    let dir = temporary_home();
    let home = dir.path();
    let config = parse_and_validate_at(
        br#"
find-process-mode: 'off'
proxy-providers:
  local: {type: http, path: nodes.yaml, url: 'http://127.0.0.1/nodes', override: {additional-prefix: 'local-'}}
proxy-groups:
  - {name: choose, type: select, use: [local], url: 'http://127.0.0.1/probe'}
rule-providers:
  deny: {type: http, behavior: domain, format: text, path: domains.txt, url: 'http://127.0.0.1/domains'}
rules: ['RULE-SET,deny,REJECT', 'MATCH,DIRECT']
"#,
        home,
    ).unwrap();
    let tunnel =
        Tunnel::from_validated_config_at(&config, None, ConnectionManager::new(), home).unwrap();
    let nodes = &tunnel.proxy_providers()["local"];
    let data = b"proxies: [{name: node, type: socks5, server: 192.0.2.1, port: 1080}]";
    assert!(nodes.replace_from_bytes(data.to_vec()).await.unwrap());
    let snapshot = nodes.snapshot();
    let node = &snapshot.proxies[0];
    let raw: Value = serde_json::from_slice(node.raw_definition().unwrap()).unwrap();
    assert_eq!(raw["name"], "local-node");
    assert_eq!(raw["port"], 1080);
    assert!(!nodes.replace_from_bytes(data.to_vec()).await.unwrap());
    assert_eq!(nodes.snapshot().proxies[0].id(), node.id());
    let group = tunnel.get_proxy("choose").unwrap();
    let url = group.health_check_url().unwrap();
    assert_eq!(url, "http://127.0.0.1/probe");
    let cancel = CancellationToken::new();
    cancel.cancel();
    let err = url_test_delay_expected_cancellable(
        node.as_ref(),
        &tunnel.dial_context(),
        url,
        Duration::from_secs(1),
        &[],
        &cancel,
    )
    .await
    .unwrap_err();
    assert_eq!(err.kind(), std::io::ErrorKind::Interrupted);
    assert!(node.delay_history().is_empty());
    let rules = &tunnel.rule_providers()["deny"];
    let contents = b"+.denied.test\n";
    assert!(rules.replace_from_bytes(contents.to_vec()).await.unwrap());
    assert!(rules.replace_from_bytes(Vec::new()).await.is_err());
    assert_eq!(std::fs::read(home.join("domains.txt")).unwrap(), contents);
    tunnel.initialize_providers().await;
    let next =
        Tunnel::reload_validated_config_at(&config, None, &tunnel, &config.raw, home).unwrap();
    next.initialize_providers().await;
    assert!(Arc::ptr_eq(&next.rule_providers()["deny"], rules));
    let preview = next
        .dry_run_match(Metadata {
            host: "sub.denied.test".to_owned(),
            dst_port: 443,
            inbound_type: InboundType::Tun,
            ..Default::default()
        })
        .await
        .unwrap();
    assert!(preview.blocked);
    assert_eq!(
        next.proxy_providers()["local"].snapshot().proxies[0].name(),
        "local-node"
    );
    next.shutdown_providers().await;
}

fn observe_tun(
    tunnel: &Tunnel,
) -> (
    Metadata,
    tokio::sync::mpsc::UnboundedReceiver<(String, bool)>,
) {
    struct Capture(tokio::sync::mpsc::UnboundedSender<(String, bool)>);
    impl ConnectionObserver for Capture {
        fn on_open(&self, tracker: &ConnectionTracker) {
            assert!(tracker.push_to_manager());
            assert_eq!(
                tracker.metadata().raw_src_addr,
                Some(([192, 0, 2, 1], 5000).into())
            );
            assert_eq!(
                tracker.metadata().raw_dst_addr,
                Some(([192, 0, 2, 2], 443).into())
            );
            self.0.send((tracker.id_string(), true)).unwrap();
        }

        fn on_close(&self, tracker: &ConnectionTracker) {
            self.0.send((tracker.id_string(), false)).unwrap();
        }

        fn on_dial_failure(&self, failure: DialFailure<'_>) {
            panic!("REJECT 不应报拨号失败：{}", failure.error);
        }
    }

    let (tx, events) = tokio::sync::mpsc::unbounded_channel();
    tunnel.stats().set_observer(Some(Arc::new(Capture(tx))));
    let metadata = Metadata {
        network: Network::Tcp,
        inbound_type: InboundType::Tun,
        dst_ip: Some([192, 0, 2, 2].into()),
        dst_port: 443,
        raw_src_addr: Some(([192, 0, 2, 1], 5000).into()),
        raw_dst_addr: Some(([192, 0, 2, 2], 443).into()),
        ..Default::default()
    };
    (metadata, events)
}

// 业务目标只命中内建 REJECT；无外网权限的 OHOS shell 也能走完整的 TCP 记账路径。
#[tokio::test]
async fn preview_is_inert_and_observed_tun_close_matches_open() {
    let tunnel = running().tunnel;
    let (metadata, mut events) = observe_tun(&tunnel);
    let preview = tunnel.dry_run_match(metadata.clone()).await.unwrap();
    assert_eq!((preview.rule_index, preview.rule_total), (2, 2));
    assert_eq!(preview.chain, ["REJECT"]);
    assert!(preview.blocked && !preview.direct);
    assert!(events.try_recv().is_err());
    assert!(
        tunnel
            .rules_info()
            .iter()
            .all(|rule| rule.hit_count == 0 && rule.miss_count == 0)
    );
    let (client, inbound) = tokio::io::duplex(128);
    drop(client);
    tunnel.handle_tcp(inbound, metadata).await.unwrap();
    let (id, opened) = events.try_recv().unwrap();
    assert!(opened);
    assert_eq!(events.try_recv().unwrap(), (id, false));
    assert!(events.try_recv().is_err());
    assert!(tunnel.stats().is_empty());
    assert_eq!(tunnel.rules_info()[1].hit_count, 1);
    tunnel.stats().set_observer(None);
}

#[tokio::test]
async fn disabling_fake_aaaa_preserves_fake_a_and_rule_lookback() {
    use hickory_proto::op::{Message, Query, ResponseCode};
    use hickory_proto::rr::{Name, RData, RecordType};
    use mahoro_dns::resolver::QueryInitiator;

    let state = configured(
        br#"
find-process-mode: 'off'
ipv6: true
dns:
  enable: true
  ipv6: true
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  fake-ip-range6: 'fc00::1/64'
  nameserver: ['rcode://success']
rules:
  - DOMAIN,preview.test,REJECT
  - MATCH,DIRECT
"#,
    );
    let resolver = state.tunnel.resolver();
    let (tx, mut queries) = tokio::sync::mpsc::unbounded_channel();
    resolver.set_query_observer(Some(Arc::new(move |event| {
        assert!(event.upstream.is_none() && event.error.is_none());
        tx.send((
            event.initiator,
            event.question.query_type(),
            event.message.unwrap().answers.len(),
        ))
        .unwrap();
    })));
    let request = |kind| {
        let mut request = Message::query();
        request.add_query(Query::query(
            Name::from_ascii("preview.test.").unwrap(),
            kind,
        ));
        request
    };
    let aaaa = request(RecordType::AAAA);
    let original = resolver.exchange(&aaaa).await.unwrap();
    assert!(matches!(original.answers[0].data, RData::AAAA(_)));
    resolver.set_fake_ipv6_enabled(false);
    let empty = resolver.exchange(&aaaa).await.unwrap();
    assert_eq!(empty.metadata.response_code, ResponseCode::NoError);
    assert!(empty.answers.is_empty());
    let a = resolver.exchange(&request(RecordType::A)).await.unwrap();
    let RData::A(ip) = a.answers[0].data else {
        panic!("缺少 FakeIP")
    };
    let result = state
        .tunnel
        .dry_run_match(Metadata {
            network: Network::Tcp,
            inbound_type: InboundType::Tun,
            dst_ip: Some(ip.0.into()),
            dst_port: 443,
            ..Default::default()
        })
        .await
        .unwrap();
    assert_eq!(result.rule_index, 1);
    assert!(result.blocked);
    resolver.set_fake_ipv6_enabled(true);
    assert_eq!(
        resolver.exchange(&aaaa).await.unwrap().answers,
        original.answers
    );
    resolver.set_query_observer(None);
    for (kind, count) in [
        (RecordType::AAAA, 1),
        (RecordType::AAAA, 0),
        (RecordType::A, 1),
        (RecordType::AAAA, 1),
    ] {
        assert_eq!(
            queries.try_recv().unwrap(),
            (QueryInitiator::App, kind, count)
        );
    }
    assert!(queries.try_recv().is_err());
}

async fn request(router: &Router, method: Method, path: &str, token: &str) -> Response {
    let mut request = Request::builder().method(method).uri(path);
    if !token.is_empty() {
        request = request.header("Authorization", format!("Bearer {token}"));
    }
    router
        .clone()
        .oneshot(request.body(Body::empty()).unwrap())
        .await
        .unwrap()
}

async fn get(router: &Router, path: &str) -> Value {
    let response = request(router, Method::GET, path, "internal").await;
    assert_eq!(response.status(), StatusCode::OK);
    let body = to_bytes(response.into_body(), 64 << 10).await.unwrap();
    serde_json::from_slice(&body).unwrap()
}

#[tokio::test]
async fn profile_cannot_override_authentication_or_mount_public_endpoints() {
    let mut state = running();
    let raw = Arc::get_mut(&mut state.raw).unwrap();
    raw.secret = "panel".into();
    raw.external_ui = ".".into();
    raw.external_doh_server = "/public-dns".into();
    assert!(internal_router("", || panic!("empty secret accepted")).is_err());
    let router = internal_router("internal", move || state.clone()).unwrap();
    for token in ["", "panel"] {
        let response = request(&router, Method::GET, "/configs", token).await;
        assert_eq!(response.status(), StatusCode::UNAUTHORIZED);
    }
    for path in ["/ui", "/public-dns"] {
        let response = request(&router, Method::GET, path, "").await;
        assert_eq!(response.status(), StatusCode::NOT_FOUND);
    }
    let config = get(&router, "/configs").await;
    assert_eq!(config["find-process-mode"], "off");
    assert!(config.get("secret").is_none());
    let version = get(&router, "/version").await;
    assert_eq!(
        version["version"],
        format!("mahoro-{}", mahoro_common::constant::VERSION)
    );
}

#[tokio::test]
async fn embedded_controller_rejects_daemon_mutations_while_detached() {
    let state = running();
    let tunnel = state.tunnel.clone();
    let pause = tunnel.suspend_forwarding();
    pause.wait().await;
    pause.allow_internal();
    assert!(!tunnel.allows_inbound(InboundType::Tun));
    assert!(tunnel.allows_inbound(InboundType::Inner));
    let router = internal_router("internal", move || state.clone()).unwrap();
    for method in [Method::PATCH, Method::PUT] {
        let response = request(&router, method, "/configs", "internal").await;
        assert_eq!(response.status(), StatusCode::METHOD_NOT_ALLOWED);
    }
    for path in ["/restart", "/upgrade", "/configs/geo"] {
        let response = request(&router, Method::POST, path, "internal").await;
        assert_eq!(response.status(), StatusCode::NOT_FOUND);
    }
    assert_eq!(get(&router, "/rules").await["rules"][1]["proxy"], "REJECT");
    assert!(!tunnel.allows_inbound(InboundType::Tun));
    drop(pause);
    assert!(tunnel.allows_inbound(InboundType::Tun));
}

#[tokio::test]
async fn forwarding_drain_closes_untracked_tcp_but_allows_owned_rule_dials() {
    use std::io::ErrorKind;
    use std::time::Duration;

    use mahoro_core::inner::{dial_inner_tcp, dial_inner_udp};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio_util::sync::CancellationToken;

    tokio::time::timeout(Duration::from_secs(3), async {
        let tunnel = configured(
            br#"
find-process-mode: 'off'
rules:
  - IP-CIDR,192.0.2.2/32,REJECT-DROP,no-resolve
  - MATCH,REJECT
"#,
        )
        .tunnel;
        let (metadata, mut events) = observe_tun(&tunnel);
        let (mut client, inbound) = tokio::io::duplex(16);
        let relay = tunnel.clone();
        let active = tokio::spawn(async move { relay.handle_tcp(inbound, metadata).await });
        let (id, opened) = events.recv().await.unwrap();
        assert!(opened);
        assert_eq!(tunnel.stats().len(), 1);
        // REJECT-DROP 在收到首包时移除统计，另一半仍在等待延迟 EOF。
        client.write_all(b"payload").await.unwrap();
        assert_eq!(events.recv().await.unwrap(), (id, false));
        assert!(tunnel.stats().is_empty());
        assert!(!active.is_finished());
        tunnel.stats().set_observer(None);
        let pause = tunnel.suspend_forwarding();
        pause.wait().await;
        assert_eq!(client.read(&mut [0]).await.unwrap(), 0);
        active.await.unwrap().unwrap();
        assert!(!tunnel.allows_inbound(InboundType::Inner));
        assert!(tunnel.admit_forwarding(InboundType::Tun).is_none());

        // 只有显式规则拨号绕过暂停。全程命中 REJECT，不依赖设备 shell 的公网权限。
        let token = CancellationToken::new();
        let mut tcp = dial_inner_tcp(&tunnel, "192.0.2.1", 443, "", &token)
            .await
            .unwrap();
        assert_eq!(tcp.read(&mut [0]).await.unwrap(), 0);
        let (udp, peer) = dial_inner_udp(&tunnel, "192.0.2.1", 443, "", &token)
            .await
            .unwrap();
        assert_eq!(peer, ([192, 0, 2, 1], 443).into());
        assert_eq!(udp.send_to(b"test", peer).await.unwrap(), 4);
        assert_eq!(tunnel.stats().len(), 2);
        token.cancel();
        let failure = dial_inner_tcp(&tunnel, "192.0.2.1", 443, "", &token)
            .await
            .err()
            .unwrap();
        assert_eq!(failure.kind(), ErrorKind::Interrupted);
        let failure = dial_inner_udp(&tunnel, "192.0.2.1", 443, "", &token)
            .await
            .err()
            .unwrap();
        assert_eq!(failure.kind(), ErrorKind::Interrupted);
        assert_eq!(tunnel.rules_info()[1].hit_count, 2);
        drop((tcp, udp));
        assert!(tunnel.stats().is_empty());
        drop(pause);
        assert!(tunnel.admit_forwarding(InboundType::Tun).is_some());
    })
    .await
    .unwrap();
}

#[cfg(all(unix, not(target_env = "ohos")))]
#[tokio::test]
async fn mixed_proxy_and_udp_require_protected_outbound_sockets() {
    use std::io;
    use std::net::Ipv4Addr;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::Duration;

    use mahoro_core::inner;
    use mahoro_inbound::mixed::MixedListener;
    use mahoro_net::dialer::{Dialer, set_socket_protector};
    use mahoro_transport::socks5::{CMD_CONNECT, SocksAddr, client_handshake};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::{TcpListener, TcpStream, UdpSocket};
    use tokio::time::timeout;

    // 只有本用例在宿主进程安装全局钩子。仅放行实际在回环上发起的两次转发。
    let calls = Arc::new(AtomicUsize::new(0));
    let seen = calls.clone();
    let previous = set_socket_protector(Some(Arc::new(move |_| {
        if seen.fetch_add(1, Ordering::Relaxed) < 2 {
            Ok(())
        } else {
            Err(io::ErrorKind::PermissionDenied.into())
        }
    })));
    timeout(Duration::from_secs(5), async {
        let tunnel = running().tunnel;
        let target = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let tcp = target.local_addr().unwrap();
        let mixed = MixedListener::bind(
            (Ipv4Addr::LOCALHOST, 0).into(),
            "mixed".into(),
            None,
            tunnel.clone(),
        )
        .await
        .unwrap();
        let address = mixed.local_addr();
        let server = mixed.start();
        let mut client = TcpStream::connect(address).await.unwrap();
        client_handshake(
            &mut client,
            &SocksAddr::from_socket_addr(tcp),
            CMD_CONNECT,
            None,
        )
        .await
        .unwrap();
        client.write_all(b"tcp").await.unwrap();
        let (mut stream, _) = target.accept().await.unwrap();
        let mut payload = [0; 3];
        stream.read_exact(&mut payload).await.unwrap();
        assert_eq!(&payload, b"tcp");
        assert_eq!(calls.load(Ordering::Relaxed), 1);
        server.close().await.unwrap();
        assert!(tunnel.stats().is_empty());
        assert_eq!(stream.read(&mut payload).await.unwrap(), 0);
        assert_eq!(client.read(&mut payload).await.unwrap(), 0);
        let rebound = MixedListener::bind(address, "rebound".into(), None, tunnel.clone())
            .await
            .unwrap();
        rebound.start().close().await.unwrap();

        let udp = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let local = udp.local_addr().unwrap();
        let (sender, mut replies) = inner::connect_udp(&tunnel, "", |_: &u8| {});
        sender
            .send(&SocksAddr::from_socket_addr(local), b"udp".to_vec(), 1)
            .unwrap();
        let (size, peer) = udp.recv_from(&mut payload).await.unwrap();
        assert_eq!(&payload[..size], b"udp");
        udp.send_to(b"reply", peer).await.unwrap();
        assert_eq!(replies.recv().await, Some((1, local, b"reply".to_vec())));
        assert_eq!(calls.load(Ordering::Relaxed), 2);

        let dialer = Dialer::default();
        let Err(error) = dialer.dial_tcp(tcp, None).await else {
            panic!("unprotected TCP connection");
        };
        assert_eq!(error.kind(), io::ErrorKind::PermissionDenied);
        let error = dialer.connect_udp(local, None).await.unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::PermissionDenied);
    })
    .await
    .unwrap();
    set_socket_protector(previous);
}

#[cfg(target_env = "ohos")]
#[tokio::test]
async fn system_dns_uses_network_kit_without_public_fallback() {
    ark_platform::install_network_hooks();
    let provider = mahoro_dns::system_dns_provider().unwrap();
    match provider.servers().await {
        Ok(servers) => {
            assert!(!servers.is_empty());
            assert!(servers.iter().all(|server| server.port() == 53));
        }
        Err(error) => {
            let detail = error.to_string();
            assert!(
                matches!(
                    detail.as_str(),
                    "OH_NetConn_GetDefaultNet: 201" | "OH_NetConn_GetDefaultNet: 2100208"
                ),
                "{detail}"
            );
            println!("Network Kit refused DNS discovery: {detail}");
        }
    }
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn embedded_tun_echoes_ip_packets_and_releases_only_its_duplicate() {
    use std::io::Read;
    use std::os::fd::AsFd;
    use std::time::Duration;

    use mahoro_inbound::tun::{
        TunFdOptions, TunHealthCounters, TunListener, TunOptions, UdpSessions,
    };
    use socket2::{Domain, Socket, Type};
    use tokio::io::Interest;
    use tokio::io::unix::AsyncFd;
    use tokio::time::timeout;

    // OHOS shell 禁止 Unix 数据报收发。SEQPACKET 保留 IP 包边界，不需要系统 VPN 权限。
    let echo = [
        0x45, 0, 0, 32, 0, 0, 0, 0, 64, 1, 0x0c, 0x4e, 172, 19, 0, 1, 192, 0, 2, 123, 8, 0, 0x06,
        0xfa, 0x12, 0x34, 0, 1, b'p', b'i', b'n', b'g',
    ];
    let options = TunOptions {
        device: "vpn".into(),
        mtu: 1500,
        gso: false,
        inet4_address: vec!["172.19.0.1/30".parse().unwrap()],
        inet6_address: vec![],
        loopback_addresses: vec![],
        dns_hijack: vec![],
        disable_icmp_forwarding: true,
        icmp_timeout: Duration::from_secs(1),
        congestion: None,
        route: Default::default(),
    };
    let tunnel = running().tunnel;
    timeout(Duration::from_secs(5), async {
        for _ in 0..20 {
            let (mut original, host) = Socket::pair(Domain::UNIX, Type::SEQPACKET, None).unwrap();
            host.set_nonblocking(true).unwrap();
            // SAFETY: AsyncFd 独占 host，传给 Mahoro 的是另一端的副本。
            let host = unsafe { AsyncFd::register(host) }.unwrap();
            let health = Arc::new(TunHealthCounters::new(Duration::from_secs(8), || {
                panic!("healthy queue reported a write stall");
            }));
            let current = tunnel.clone();
            let listener = TunListener::start_from_fd_with_options(
                &options,
                Arc::new(move || current.clone()),
                original.as_fd().try_clone_to_owned().unwrap(),
                TunFdOptions {
                    allow_io_uring: false,
                    health: Some(health.clone()),
                },
                UdpSessions::default(),
            )
            .unwrap();
            assert_eq!(host.get_ref().send(&echo).unwrap(), echo.len());
            let mut reply = [0; 1500];
            let n = host
                .async_io(Interest::READABLE, |mut fd| fd.read(&mut reply))
                .await
                .unwrap();
            assert_eq!(&reply[12..16], &echo[16..20]);
            assert_eq!(&reply[16..20], &echo[12..16]);
            assert_eq!(reply[20], 0);
            assert_eq!(&reply[24..n], &echo[24..]);
            assert_eq!(health.read_packets(), 1);
            listener.close().await;
            assert_eq!(host.get_ref().send(b"owner").unwrap(), 5);
            let n = original.read(&mut reply).unwrap();
            assert_eq!(&reply[..n], b"owner");
            drop(original);
            assert_eq!(
                host.get_ref().read(&mut reply).unwrap(),
                0,
                "TUN duplicate leaked"
            );
        }
    })
    .await
    .unwrap();
}

#[cfg(target_env = "ohos")]
#[tokio::test]
async fn network_kit_protects_or_refuses_the_socket_before_binding() {
    use std::io::ErrorKind;
    use std::os::fd::OwnedFd;
    use std::os::unix::net::UnixDatagram;

    use mahoro_net::dialer::{DialOptions, apply_listener_socket_options, underlay_hooks_active};
    use mahoro_net::loopback::LoopbackDetector;
    use socket2::{Domain, Protocol, Socket, Type};

    ark_platform::install_network_hooks();
    assert!(underlay_hooks_active());
    assert!(LoopbackDetector::from_environment().is_none());
    // 在裸 hdc shell 中，socket(AF_INET) 本身就可能被拒绝，尚未进入 Mahoro 钩子。
    // 此时用本地 socket 触发同一钩子，必须收到 Network Kit 的权限拒绝，不能把 EACCES 算成保护成功。
    let (socket, internet) = match Socket::new(Domain::IPV4, Type::DGRAM, Some(Protocol::UDP)) {
        Ok(socket) => (socket, true),
        Err(error) if error.kind() == ErrorKind::PermissionDenied => {
            let (local, _) = UnixDatagram::pair().unwrap();
            (Socket::from(OwnedFd::from(local)), false)
        }
        Err(error) => panic!("{error}"),
    };
    match apply_listener_socket_options(&socket, &DialOptions::default(), None, None) {
        Ok(()) => {
            assert!(internet, "unprotected local socket");
            socket
                .bind(&std::net::SocketAddr::from(([0; 4], 0)).into())
                .unwrap();
            assert_ne!(socket.local_addr().unwrap().as_socket().unwrap().port(), 0);
        }
        Err(error) => {
            let detail = error.to_string();
            assert!(
                matches!(
                    detail.as_str(),
                    "OH_NetConn_GetDefaultNet: 201" | "OH_NetConn_GetDefaultNet: 2100208"
                ),
                "{detail}"
            );
            println!("Network Kit refused the socket: {detail}");
        }
    }
}
