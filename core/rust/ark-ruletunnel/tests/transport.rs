#![cfg(not(target_env = "ohos"))]

use std::io::ErrorKind;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use ark_ruletunnel::{Error, HeaderDelay, RuleTransport};
use base64::{Engine, engine::general_purpose::STANDARD};
use http::{Request, Response, StatusCode, Version};
use http_body_util::{BodyExt, Empty, Full};
use hyper::body::Bytes;
use mahoro_core::{
    config::{RawConfig, parse_and_validate},
    stats::ConnectionManager,
    tunnel::Tunnel,
};
use mahoro_tls::ca::build_server_config;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::time::{Instant, timeout};
use tokio_rustls::TlsAcceptor;
use tokio_util::sync::CancellationToken;

const LIMIT: Duration = Duration::from_secs(5);
const DIRECT: &str = "rules: ['IP-CIDR,127.0.0.0/8,DIRECT,no-resolve', 'MATCH,REJECT']";
const TARGET: &str = "http://target.invalid:8080/path?q=one";

fn configured(yaml: &str) -> (Arc<Tunnel>, RawConfig) {
    let config =
        parse_and_validate(format!("mode: rule\nfind-process-mode: 'off'\n{yaml}").as_bytes())
            .unwrap();
    let tunnel = Tunnel::from_validated_config(&config, None, ConnectionManager::new()).unwrap();
    (tunnel, config.raw)
}

fn proxied(listener: &TcpListener) -> (Arc<Tunnel>, RawConfig) {
    configured(&format!(
        "proxies:\n  - name: local\n    type: http\n    server: 127.0.0.1\n    port: {}\nrules: ['DOMAIN,target.invalid,local', 'MATCH,REJECT']",
        listener.local_addr().unwrap().port()
    ))
}

fn get(url: &str) -> Request<Empty<Bytes>> {
    Request::get(url).body(Empty::new()).unwrap()
}

async fn read_head(stream: &mut (impl AsyncRead + Unpin)) -> String {
    let mut head = Vec::new();
    while !head.ends_with(b"\r\n\r\n") {
        assert!(head.len() < 4096);
        head.push(stream.read_u8().await.unwrap());
    }
    String::from_utf8(head).unwrap()
}

#[tokio::test]
async fn paused_forwarding_still_uses_the_matched_proxy_and_returns_redirects() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let (tunnel, raw) = proxied(&listener);
    let pause = tunnel.suspend_forwarding();
    pause.wait().await;
    let transport = RuleTransport::new(&tunnel, &raw, || true);
    let server = async {
        let (mut peer, _) = listener.accept().await.unwrap();
        let connect = read_head(&mut peer).await;
        assert!(connect.starts_with("CONNECT target.invalid:8080 HTTP/1.1\r\n"));
        assert!(!connect.contains("secret"));
        peer.write_all(b"HTTP/1.1 200 OK\r\n\r\n").await.unwrap();
        let head = read_head(&mut peer).await.to_ascii_lowercase();
        assert!(head.starts_with("post /path?q=one http/1.1\r\n"));
        assert!(head.contains("\r\nhost: target.invalid:8080\r\n"));
        assert!(head.contains("\r\nauthorization: bearer secret\r\n"));
        assert!(!head.contains("proxy-authorization"));
        let mut body = [0; 4];
        peer.read_exact(&mut body).await.unwrap();
        assert_eq!(&body, b"data");
        peer.write_all(
            b"HTTP/1.1 307 Temporary Redirect\r\nLocation: /other\r\nContent-Length: 2\r\n\r\nok",
        )
        .await
        .unwrap();
        assert_eq!(peer.read(&mut [0]).await.unwrap(), 0);
    };
    let client = async {
        let request = Request::post(TARGET)
            .header("host", "wrong.invalid")
            .header("authorization", "Bearer secret")
            .header("proxy-authorization", "Basic secret")
            .body(Full::new(Bytes::from_static(b"data")))
            .unwrap();
        let cancel = CancellationToken::new();
        let response = transport.request(request, &cancel).await.unwrap();
        assert_eq!(response.status(), StatusCode::TEMPORARY_REDIRECT);
        assert_eq!(response.headers()["location"], "/other");
        assert_eq!(
            response.into_body().collect().await.unwrap().to_bytes(),
            "ok"
        );
        assert!(tunnel.stats().is_empty());

        // 同一目标第二次请求改走 REJECT，不能借用旧出口或自行直连。
        tunnel.set_rules_disabled(&[(0, true)].into());
        assert!(matches!(
            transport.request(get(TARGET), &cancel).await,
            Err(Error::Http)
        ));
        assert_eq!(tunnel.rules_info()[0].hit_count, 1);
        assert_eq!(tunnel.rules_info()[1].hit_count, 1);
    };
    timeout(LIMIT, async { tokio::join!(server, client) })
        .await
        .unwrap();
}

#[tokio::test]
async fn canceled_or_retired_generation_does_not_start_a_dial() {
    let (tunnel, raw) = configured(DIRECT);
    let cancel = CancellationToken::new();
    let retired = RuleTransport::new(&tunnel, &raw, || false);
    assert!(matches!(
        retired.request(get(TARGET), &cancel).await,
        Err(Error::Canceled)
    ));
    let transport = RuleTransport::new(&tunnel, &raw, || true);
    for invalid in [
        "/local",
        "ftp://host/",
        "http://a:secret@host/",
        "http://host:0/",
        "http://host:70000/",
    ] {
        assert!(matches!(
            transport.request(get(invalid), &cancel).await,
            Err(Error::InvalidUrl)
        ));
    }
    cancel.cancel();
    assert!(matches!(
        transport.request(get(TARGET), &cancel).await,
        Err(Error::Canceled)
    ));
    assert!(tunnel.rules_info().iter().all(|rule| rule.hit_count == 0));
}

#[tokio::test]
async fn cancel_during_connect_closes_the_real_proxy_socket() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let (tunnel, raw) = proxied(&listener);
    let transport = RuleTransport::new(&tunnel, &raw, || true);
    let cancel = CancellationToken::new();
    let server = async {
        let (mut peer, _) = listener.accept().await.unwrap();
        assert!(read_head(&mut peer).await.starts_with("CONNECT "));
        cancel.cancel();
        assert_eq!(peer.read(&mut [0]).await.unwrap(), 0);
    };
    timeout(LIMIT, async {
        let ((), result) = tokio::join!(server, transport.request(get(TARGET), &cancel));
        assert!(matches!(result, Err(Error::Canceled)));
    })
    .await
    .unwrap();
    assert!(tunnel.stats().is_empty());
}

#[tokio::test]
async fn generation_retired_during_dial_cannot_send_target_credentials() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let (tunnel, raw) = proxied(&listener);
    let active = Arc::new(AtomicBool::new(true));
    let check = active.clone();
    let transport = RuleTransport::new(&tunnel, &raw, move || check.load(Ordering::Acquire));
    let server = async {
        let (mut peer, _) = listener.accept().await.unwrap();
        assert!(read_head(&mut peer).await.starts_with("CONNECT "));
        active.store(false, Ordering::Release);
        peer.write_all(b"HTTP/1.1 200 OK\r\n\r\n").await.unwrap();
        // 取消时可能尚未读走 CONNECT 响应，此时 TCP 会复位而非发送 FIN。
        match peer.read(&mut [0]).await {
            Ok(n) => assert_eq!(n, 0),
            Err(error) => assert_eq!(error.kind(), ErrorKind::ConnectionReset),
        }
    };
    let mut request = get(TARGET);
    request
        .headers_mut()
        .insert("authorization", "Bearer secret".parse().unwrap());
    let cancel = CancellationToken::new();
    timeout(LIMIT, async {
        let ((), result) = tokio::join!(server, transport.request(request, &cancel));
        assert!(matches!(result, Err(Error::Canceled)));
    })
    .await
    .unwrap();
    assert!(tunnel.stats().is_empty());
}

#[tokio::test]
async fn stopping_a_partial_body_releases_the_connection_without_drain() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let (tunnel, raw) = configured(DIRECT);
    let transport = RuleTransport::new(&tunnel, &raw, || true);
    let url = format!("http://{}/", listener.local_addr().unwrap());
    for cancel_read in [true, false] {
        let cancel = CancellationToken::new();
        let (started, reading) = tokio::sync::oneshot::channel();
        let server = async {
            let (mut peer, _) = listener.accept().await.unwrap();
            read_head(&mut peer).await;
            peer.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 99999999\r\n\r\nx")
                .await
                .unwrap();
            reading.await.unwrap();
            if cancel_read {
                cancel.cancel();
            }
            assert_eq!(peer.read(&mut [0]).await.unwrap(), 0);
        };
        let client = async {
            let mut body = transport
                .request(get(&url), &cancel)
                .await
                .unwrap()
                .into_body();
            assert_eq!(
                body.frame().await.unwrap().unwrap().into_data().unwrap(),
                "x"
            );
            assert_eq!(tunnel.stats().len(), 1);
            started.send(()).unwrap();
            if cancel_read {
                assert!(matches!(body.frame().await, Some(Err(Error::Canceled))));
                assert!(tunnel.stats().is_empty());
                assert!(body.frame().await.is_none());
            }
            drop(body);
            assert!(tunnel.stats().is_empty());
        };
        timeout(LIMIT, async { tokio::join!(server, client) })
            .await
            .unwrap();
    }
}

#[tokio::test]
async fn tls_handshake_has_its_own_deadline() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let (tunnel, raw) = configured(DIRECT);
    let transport = RuleTransport::new(&tunnel, &raw, || true);
    let cancel = CancellationToken::new();
    let request = get(&format!("https://{}/", listener.local_addr().unwrap()));
    let server = async {
        let (mut peer, _) = listener.accept().await.unwrap();
        let mut hello = [0; 5];
        peer.read_exact(&mut hello).await.unwrap();
        assert_eq!(hello[0], 22);
        tokio::time::pause();
        tokio::time::advance(Duration::from_secs(11)).await;
        tokio::time::resume();
        assert!(peer.read_to_end(&mut Vec::new()).await.unwrap() > 0);
    };
    timeout(Duration::from_secs(20), async {
        let ((), result) = tokio::join!(server, transport.request(request, &cancel));
        assert!(matches!(result, Err(Error::HandshakeTimeout)));
    })
    .await
    .unwrap();
    assert!(tunnel.stats().is_empty());
}

#[tokio::test]
async fn explicit_proxy_overrides_reject_and_shares_the_subscription_deadline() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let (tunnel, raw) = proxied(&listener);
    tunnel.set_rules_disabled(&[(0, true)].into());
    let transport = RuleTransport::new(&tunnel, &raw, || true);
    let cancel = CancellationToken::new();
    let deadline = Instant::now() + Duration::from_secs(20);
    let server = async {
        let (mut peer, _) = listener.accept().await.unwrap();
        assert!(
            read_head(&mut peer)
                .await
                .starts_with("CONNECT target.invalid:8080 ")
        );
        peer.write_all(b"HTTP/1.1 200 OK\r\n\r\n").await.unwrap();
        let mut hello = [0; 5];
        peer.read_exact(&mut hello).await.unwrap();
        assert_eq!(hello[0], 22);
        tokio::time::pause();
        tokio::time::advance(Duration::from_secs(12)).await;
        tokio::task::yield_now().await;
        assert_eq!(tunnel.stats().len(), 1);
        tokio::time::advance(Duration::from_secs(9)).await;
        tokio::time::resume();
        peer.read_to_end(&mut Vec::new()).await.unwrap();
    };
    let request = get("https://target.invalid:8080/");
    let ((), result) = timeout(Duration::from_secs(25), async {
        tokio::join!(
            server,
            transport.request_via(request, &cancel, "local", deadline)
        )
    })
    .await
    .unwrap();
    assert!(matches!(result, Err(Error::HandshakeTimeout)));
    assert!(tunnel.stats().is_empty());
    assert!(tunnel.rules_info().iter().all(|rule| rule.hit_count == 0));
}

#[tokio::test]
async fn tls_uses_current_custom_roots_and_negotiates_h2() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let identity = rcgen::generate_simple_self_signed(vec!["127.0.0.1".to_owned()]).unwrap();
    let cert = format!(
        "-----BEGIN CERTIFICATE-----\n{}\n-----END CERTIFICATE-----\n",
        STANDARD.encode(identity.cert.der())
    );
    let key = format!(
        "-----BEGIN PRIVATE KEY-----\n{}\n-----END PRIVATE KEY-----\n",
        STANDARD.encode(identity.signing_key.serialize_der())
    );
    let acceptor = TlsAcceptor::from(
        build_server_config(cert.as_bytes(), key.as_bytes(), vec![b"h2".to_vec()]).unwrap(),
    );
    let (tunnel, mut raw) = configured(DIRECT);
    let cancel = CancellationToken::new();
    let url = format!("https://{address}/tls?query=1");
    let server = async {
        let (peer, _) = listener.accept().await.unwrap();
        assert!(acceptor.accept(peer).await.is_err());
        let (peer, _) = listener.accept().await.unwrap();
        let tls = acceptor.accept(peer).await.unwrap();
        assert_eq!(tls.get_ref().1.alpn_protocol(), Some(&b"h2"[..]));
        let mut connection = h2::server::handshake(tls).await.unwrap();
        let (request, mut response) = connection.accept().await.unwrap().unwrap();
        assert_eq!(request.uri().to_string(), url);
        let mut body = response.send_response(Response::new(()), false).unwrap();
        body.send_data(Bytes::from_static(b"secure"), true).unwrap();
        assert!(!matches!(connection.accept().await, Some(Ok(_))));
    };
    let client = async {
        let untrusted = RuleTransport::new(&tunnel, &raw, || true);
        assert!(matches!(
            untrusted.request(get(&url), &cancel).await,
            Err(Error::Tls)
        ));
        assert!(tunnel.stats().is_empty());
        drop(untrusted);
        raw.tls.custom_certificates.push(cert);
        let trusted = RuleTransport::new(&tunnel, &raw, || true);
        let response = trusted.request_timed(get(&url), &cancel).await.unwrap();
        assert!(response.extensions().get::<HeaderDelay>().is_some());
        assert_eq!(response.version(), Version::HTTP_2);
        assert_eq!(
            response.into_body().collect().await.unwrap().to_bytes(),
            "secure"
        );
        assert!(tunnel.stats().is_empty());
    };
    timeout(LIMIT, async { tokio::join!(server, client) })
        .await
        .unwrap();
}
