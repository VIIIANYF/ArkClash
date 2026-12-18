use std::sync::Arc;

use ark_api::internal_router;
use axum::Router;
use axum::body::{Body, to_bytes};
use axum::http::{Method, Request, StatusCode};
use axum::response::Response;
use mahoro_api::RunningConfig;
use mahoro_common::metadata::InboundType;
use mahoro_core::config::parse_and_validate;
use mahoro_core::stats::ConnectionManager;
use mahoro_core::tunnel::Tunnel;
use serde_json::Value;
use tower::ServiceExt;

fn running() -> RunningConfig {
    #[cfg(target_env = "ohos")]
    ark_platform::install_network_hooks();
    let config = parse_and_validate(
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
    .unwrap();
    let tunnel = Tunnel::from_validated_config(&config, None, ConnectionManager::new()).unwrap();
    RunningConfig {
        raw: Arc::new(config.raw),
        tunnel,
    }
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
        let server = tokio::spawn(mixed.serve());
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
        server.abort();
        assert!(server.await.unwrap_err().is_cancelled());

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
