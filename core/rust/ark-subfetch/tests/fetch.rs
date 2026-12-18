#![cfg(not(target_env = "ohos"))]

mod common;

use std::fs;
use std::io::Write;
use std::os::unix::fs::symlink;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use ark_subfetch::{Error, Request, default_user_agent, fetch};
use base64::{Engine, engine::general_purpose::STANDARD};
use common::{DEADLINE, DIRECT, Setup, read_head, receive, reply};
use flate2::{Compression, write::GzEncoder};
use mahoro_crypto::age::{encrypt_bytes, gen_x25519_key_pair};
use mahoro_tls::ca::build_server_config;
use serde_json::json;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::time::timeout;
use tokio_rustls::TlsAcceptor;
use tokio_util::sync::CancellationToken;

#[tokio::test]
async fn local_candidates_require_a_matching_route_and_standby() {
    let app = Setup::new("rules: ['MATCH,REJECT']");
    let transport = app.transport();
    let cancel = CancellationToken::new();
    let path = app.home.path().join("profiles/config.yaml");
    let source = path.with_extension("yaml.download");
    let plain = b"proxies: []\n";
    for (forward, local, error) in [
        ("stopped", true, None),
        ("paused", true, None),
        ("stopped", false, Some(Error::Busy)),
        ("paused", false, Some(Error::Busy)),
        ("running", true, Some(Error::Busy)),
        ("running", false, Some(Error::Network)),
        ("preparing", false, Some(Error::Busy)),
    ] {
        let mut request = Request {
            path: path.clone(),
            url: "http://127.0.0.1:1/".to_owned(),
            route: Some(app.route.clone()),
            age_secret_key: Some(String::new()),
            ..Request::default()
        };
        if local {
            fs::write(&source, plain).unwrap();
            request.source_path = source.clone();
        }
        let response = fetch(request, &app.view(forward), &transport, &cancel).await;
        assert_eq!(response.error, error);
        if error.is_none() {
            assert_eq!(
                serde_json::to_value(response).unwrap(),
                json!({"status": 200})
            );
            assert_eq!(fs::read(&path).unwrap(), plain);
            assert!(!source.exists());
            fs::remove_file(&path).unwrap();
        } else {
            assert!(!path.exists());
        }
    }
    let request = || Request {
        path: path.clone(),
        source_path: source.clone(),
        age_secret_key: Some(String::new()),
        ..Request::default()
    };
    let view = app.view("stopped");
    assert_eq!(
        fetch(request(), &view, &transport, &cancel).await.error,
        Some(Error::InvalidProfilePath)
    );
    let mut old = request();
    old.route = Some(ark_subfetch::Route {
        forward_revision: 5,
        ..app.route.clone()
    });
    assert_eq!(
        fetch(old, &view, &transport, &cancel).await.error,
        Some(Error::Canceled)
    );
    let mut bad = request();
    bad.route = Some(app.route.clone());
    bad.source_path = app.home.path().join("profiles/unrelated");
    assert_eq!(
        fetch(bad, &view, &transport, &cancel).await.error,
        Some(Error::InvalidProfilePath)
    );
    assert!(!path.exists());
    assert_eq!(fs::read(&source).unwrap(), plain);
}

#[tokio::test]
async fn local_transform_rejects_truncation_overflow_and_links_without_replacing_saved_data() {
    let app = Setup::new(DIRECT);
    let transport = app.transport();
    let view = app.view("paused");
    let cancel = CancellationToken::new();
    let dir = app.home.path().join("profile-work");
    let path = dir.join("candidate");
    let source = dir.join("candidate.download");
    let (secret, public) = gen_x25519_key_pair();
    let request = |limit| {
        serde_json::from_value::<Request>(json!({
            "path": path, "sourcePath": source, "ageSecretKey": secret, "maxBytes": limit,
            "route": {"bootId":"boot", "forwardRevision":7}
        }))
        .unwrap()
    };
    let document = format!("proxies: []\n{}", "# fixture\n".repeat(8000));
    let mut cipher = encrypt_bytes(document.as_bytes(), &[&public]).unwrap();
    fs::write(&source, &cipher).unwrap();
    assert_eq!(
        fetch(request(0), &view, &transport, &cancel).await.status,
        200
    );
    assert_eq!(fs::read(&path).unwrap(), document.as_bytes());
    assert_eq!(
        fetch(request(5), &view, &transport, &cancel).await.error,
        Some(Error::TooLarge)
    );
    cipher.truncate(cipher.len() - 40);
    fs::write(&source, &cipher).unwrap();
    assert_eq!(
        fetch(request(0), &view, &transport, &cancel).await.error,
        Some(Error::AgeDecrypt)
    );
    assert_eq!(fs::read(&path).unwrap(), document.as_bytes());
    assert_eq!(fs::read_dir(&dir).unwrap().count(), 2);
    let link = b"trojan://fixture@192.0.2.51:443#test";
    for body in [link.to_vec(), encrypt_bytes(link, &[public]).unwrap()] {
        fs::write(&source, body).unwrap();
        assert_eq!(
            fetch(request(0), &view, &transport, &cancel).await.status,
            200
        );
        assert!(fs::read_to_string(&path).unwrap().contains("MATCH,PROXY"));
    }
    fs::remove_file(&source).unwrap();
    let outside = app.home.path().join("outside");
    fs::write(&outside, "not a profile").unwrap();
    symlink(&outside, &source).unwrap();
    assert_eq!(
        fetch(request(0), &view, &transport, &cancel).await.error,
        Some(Error::Io)
    );
    assert!(source.is_symlink());
    assert!(fs::read_to_string(&path).unwrap().contains("MATCH,PROXY"));
}

#[tokio::test]
async fn rule_get_follows_relative_redirects_strips_credentials_and_keeps_first_metadata() {
    let app = Setup::new(DIRECT);
    let transport = app.transport();
    let cancel = CancellationToken::new();
    let first = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let last = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let path = app.home.path().join("profiles/candidate");
    let req = serde_json::from_value::<Request>(json!({
        "path": path, "url":format!("http://{}/start?token=fixture", first.local_addr().unwrap()),
        "header":{"Authorization":"Bearer fixture", "X-Api-Key":"fixture", "Cookie":"session=fixture", "User-Agent":"Custom", "Proxy-Authorization":"blocked"},
        "timeoutMs":20000, "ageSecretKey":""
    })).unwrap();
    let server = async {
        let (head, mut stream) = receive(&first).await;
        assert!(head.contains("\r\nauthorization: bearer fixture\r\n"));
        assert!(head.contains("\r\nuser-agent: custom\r\n"));
        assert!(!head.contains("proxy-authorization"));
        stream
            .write_all(b"HTTP/1.1 302 Found\r\nLocation: /next\r\n\r\n")
            .await
            .unwrap();
        let (head, mut stream) = receive(&first).await;
        assert!(head.starts_with("get /next "));
        assert!(head.contains("\r\nauthorization: bearer fixture\r\n"));
        assert!(!head.contains("referer:"));
        stream
            .write_all(
                format!(
                    "HTTP/1.1 307 Temporary Redirect\r\nLocation: http://{}/final\r\n\r\n",
                    last.local_addr().unwrap()
                )
                .as_bytes(),
            )
            .await
            .unwrap();
        let (head, mut stream) = receive(&last).await;
        assert!(head.starts_with("get /final "));
        assert!(!head.contains("fixture"));
        assert!(head.contains(&default_user_agent().to_ascii_lowercase()));
        let mut encoder = GzEncoder::new(Vec::new(), Compression::fast());
        encoder
            .write_all(b"trojan://fixture@192.0.2.51:443#test")
            .unwrap();
        reply(&mut stream, "Content-Encoding: gzip\r\nSubscription-Userinfo: total=1\r\nSubscription-Userinfo: total=2\r\n", &encoder.finish().unwrap()).await;
    };
    let view = app.view("running");
    let ((), result) = timeout(DEADLINE, async {
        tokio::join!(server, fetch(req, &view, &transport, &cancel))
    })
    .await
    .unwrap();
    assert_eq!(result.status, 200);
    assert_eq!(result.header["subscription-userinfo"], "total=1");
    assert!(!result.header.contains_key("content-encoding"));
    assert!(!result.header.contains_key("content-length"));
    assert!(fs::read_to_string(path).unwrap().contains("MATCH,PROXY"));
    assert_eq!(app.tunnel.rules_info()[0].hit_count, 3);
}

#[tokio::test]
async fn raw_standby_resources_propagate_http_status_and_reject_overflow_or_truncation() {
    let app = Setup::new(DIRECT);
    let transport = app.transport();
    let view = app.view("stopped");
    let cancel = CancellationToken::new();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let path = app.home.path().join("profiles/cache");
    fs::write(&path, "saved").unwrap();
    for (wire, limit, status, error) in [
        (
            "HTTP/1.1 403 Forbidden\r\nX-Reason: denied\r\n\r\n",
            5,
            403,
            None,
        ),
        (
            "HTTP/1.1 200 OK\r\nContent-Length: 20\r\n\r\n",
            5,
            0,
            Some(Error::TooLarge),
        ),
        (
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n6\r\nabcdef\r\n0\r\n\r\n",
            5,
            0,
            Some(Error::TooLarge),
        ),
        (
            "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nabc",
            5,
            0,
            Some(Error::Network),
        ),
        (
            "HTTP/1.1 302 Found\r\nLocation: file:///private\r\n\r\n",
            5,
            0,
            Some(Error::InvalidUrl),
        ),
        (
            "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n12345",
            5,
            200,
            None,
        ),
    ] {
        let req = Request {
            url: format!("http://{}/", listener.local_addr().unwrap()),
            path: path.clone(),
            max_bytes: limit,
            ..Request::default()
        };
        let server = async {
            let (_, mut peer) = receive(&listener).await;
            peer.write_all(wire.as_bytes()).await.unwrap();
        };
        let ((), result) = timeout(DEADLINE, async {
            tokio::join!(server, fetch(req, &view, &transport, &cancel))
        })
        .await
        .unwrap();
        assert_eq!(result.error, error);
        assert_eq!(result.status, status);
        if status == 403 {
            assert_eq!(result.header["x-reason"], "denied");
        }
        assert_eq!(
            fs::read_to_string(&path).unwrap(),
            if status == 200 { "12345" } else { "saved" }
        );
        assert_eq!(fs::read_dir(path.parent().unwrap()).unwrap().count(), 1);
    }
}

#[tokio::test]
async fn cyclic_redirect_and_gzip_expansion_have_independent_hard_limits() {
    let app = Setup::new(DIRECT);
    let transport = app.transport();
    let view = app.view("running");
    let cancel = CancellationToken::new();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let path = app.home.path().join("profiles/limited");
    let request = || Request {
        path: path.clone(),
        url: format!("http://{}/?token=fixture", listener.local_addr().unwrap()),
        max_bytes: 256,
        ..Request::default()
    };
    let redirect = async {
        for _ in 0..10 {
            let (_, mut peer) = receive(&listener).await;
            peer.write_all(b"HTTP/1.1 308 Permanent Redirect\r\nLocation: /loop\r\n\r\n")
                .await
                .unwrap();
        }
    };
    let ((), result) = timeout(DEADLINE, async {
        tokio::join!(redirect, fetch(request(), &view, &transport, &cancel))
    })
    .await
    .unwrap();
    assert_eq!(result.error, Some(Error::RedirectLimit));
    assert!(!serde_json::to_string(&result).unwrap().contains("fixture"));
    let gzip = async {
        let (_, mut peer) = receive(&listener).await;
        let mut encoder = GzEncoder::new(Vec::new(), Compression::fast());
        encoder.write_all(&[1; 8192]).unwrap();
        let body = encoder.finish().unwrap();
        assert!(body.len() < 256);
        reply(&mut peer, "Content-Encoding: gzip\r\n", &body).await;
    };
    let ((), result) = timeout(DEADLINE, async {
        tokio::join!(gzip, fetch(request(), &view, &transport, &cancel))
    })
    .await
    .unwrap();
    assert_eq!(result.error, Some(Error::TooLarge));
    assert_eq!(fs::read_dir(path.parent().unwrap()).unwrap().count(), 0);
}

#[tokio::test]
async fn retired_forwarding_generation_cannot_publish_an_in_flight_subscription() {
    let app = Setup::new(DIRECT);
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let current = AtomicBool::new(true);
    let transport = app.transport();
    let check = || current.load(Ordering::Acquire);
    let mut view = app.view("running");
    view.still_current = &check;
    let cancel = CancellationToken::new();
    let path = app.home.path().join("profile-work/sub");
    let request = Request {
        path: path.clone(),
        url: format!("http://{}/pending", listener.local_addr().unwrap()),
        age_secret_key: Some(String::new()),
        ..Request::default()
    };
    let server = async {
        let (_, mut peer) = receive(&listener).await;
        current.store(false, Ordering::Release);
        reply(&mut peer, "", b"proxies: []\n").await;
    };
    let ((), result) = timeout(DEADLINE, async {
        tokio::join!(server, fetch(request, &view, &transport, &cancel))
    })
    .await
    .unwrap();
    assert_eq!(result.error, Some(Error::Canceled));
    assert_eq!(fs::read_dir(path.parent().unwrap()).unwrap().count(), 0);
}

#[tokio::test]
async fn deadline_closes_the_actual_rule_selected_proxy_handshake() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let app = Setup::new(&format!(
        "proxies: [{{name: slow, type: http, server: 127.0.0.1, port: {}}}]\nrules: ['MATCH,slow']",
        listener.local_addr().unwrap().port()
    ));
    let transport = app.transport();
    let view = app.view("running");
    let cancel = CancellationToken::new();
    let path = app.home.path().join("profile-work/download");
    let req = Request {
        url: "http://127.0.0.1:1/private".into(),
        path: path.clone(),
        timeout_ms: 1000,
        ..Request::default()
    };
    let server = async {
        let (head, mut peer) = receive(&listener).await;
        assert!(head.starts_with("connect 127.0.0.1:1 "));
        tokio::time::pause();
        tokio::time::advance(Duration::from_secs(2)).await;
        tokio::time::resume();
        assert_eq!(peer.read(&mut [0]).await.unwrap(), 0);
    };
    let ((), result) = timeout(DEADLINE, async {
        tokio::join!(server, fetch(req, &view, &transport, &cancel))
    })
    .await
    .unwrap();
    assert_eq!(result.error, Some(Error::Timeout));
    assert!(!path.exists());
    assert!(app.tunnel.stats().is_empty());
}

#[tokio::test]
async fn subscription_tls_uses_the_shared_deadline_and_current_roots() {
    let mut app = Setup::new(DIRECT);
    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let identity = rcgen::generate_simple_self_signed(vec!["127.0.0.1".to_owned()]).unwrap();
    let cert = format!(
        "-----BEGIN CERTIFICATE-----\n{}\n-----END CERTIFICATE-----\n",
        STANDARD.encode(identity.cert.der())
    );
    let key = format!(
        "-----BEGIN PRIVATE KEY-----\n{}\n-----END PRIVATE KEY-----\n",
        STANDARD.encode(identity.signing_key.serialize_der())
    );
    let tls = TlsAcceptor::from(
        build_server_config(cert.as_bytes(), key.as_bytes(), vec![b"http/1.1".to_vec()]).unwrap(),
    );
    app.raw.tls.custom_certificates.push(cert);
    let path = app.home.path().join("profiles/sub");
    let req = Request {
        url: format!("https://{}/", server.local_addr().unwrap()),
        path: path.clone(),
        age_secret_key: Some(String::new()),
        ..Request::default()
    };
    let transport = app.transport();
    let view = app.view("running");
    let cancel = CancellationToken::new();
    let serve = async {
        let (socket, _) = server.accept().await.unwrap();
        assert_ne!(socket.peek(&mut [0]).await.unwrap(), 0);
        tokio::time::pause();
        tokio::time::advance(Duration::from_secs(12)).await;
        tokio::time::resume();
        let mut stream = tls.accept(socket).await.unwrap();
        read_head(&mut stream).await;
        reply(&mut stream, "", b"proxies: []\n").await;
        stream.flush().await.unwrap();
    };
    let ((), result) = timeout(Duration::from_secs(25), async {
        tokio::join!(serve, fetch(req, &view, &transport, &cancel))
    })
    .await
    .unwrap();
    assert_eq!(result.status, 200);
    assert_eq!(fs::read(&path).unwrap(), b"proxies: []\n");
}
