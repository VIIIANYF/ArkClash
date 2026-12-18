#![cfg(not(target_env = "ohos"))]

mod common;

use std::fs;
use std::os::unix::fs::symlink;
use std::time::Duration;

use ark_subfetch::{Error, Request, fetch, prefetch};
use common::{DEADLINE, DIRECT, Setup, receive, reply};
use mahoro_common::metadata::{InboundType, Metadata};
use mahoro_core::config::parse_and_validate_at;
use mahoro_core::tunnel::Tunnel;
use md5::{Digest, Md5};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::time::timeout;
use tokio_util::sync::CancellationToken;

#[tokio::test]
async fn missing_http_rules_only_are_prefetched_under_suspended_forwarding() {
    let app = Setup::new(DIRECT);
    app.tunnel.suspend_forwarding().wait().await;
    let view = app.view("stopped");
    let transport = app.transport();
    let cancel = CancellationToken::new();
    let home = app.home.path();
    let file = home.join("profiles/config.yaml");
    let existing = home.join("saved.yaml");
    let cache = home.join("prefetched-rules.yaml");
    fs::write(&existing, b"saved").unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let yaml = format!(
        r#"mode: rule
base: &d {{type: http, behavior: domain, format: yaml}}
proxy-providers:
  airport: {{type: http, url: '{url}/nodes', path: providers/nodes.yaml}}
rule-providers:
  first: {{<<: *d, url: '{url}/first', path: '{}', header: {{X-Test: ['one', 'two']}}}}
  second: {{<<: *d, url: '{url}/second'}}
  cached: {{<<: *d, url: '{url}/cached', path: saved.yaml}}
  inline: {{type: inline, behavior: domain, payload: [inside.test]}}
  file: {{type: file, behavior: domain, path: file.yaml}}
  broken: {{<<: *d, url: '{url}/broken', behavior: unsupported}}
  outside: {{<<: *d, url: '{url}/outside', path: ../outside.yaml}}
  escape: {{<<: *d, url: '{url}/escape', path: link/escape.yaml}}
rules: ['RULE-SET,first,DIRECT', 'MATCH,DIRECT']
"#,
        cache.display()
    );
    fs::write(&file, yaml).unwrap();
    let outside = tempfile::tempdir().unwrap();
    symlink(outside.path(), home.join("link")).unwrap();
    let payload = b"payload:\n  - 'prefetched.example.test'\n";
    let server = async {
        for _ in 0..2 {
            let (head, mut peer) = receive(&listener).await;
            if head.starts_with("get /first ") {
                assert!(head.contains("\r\nx-test: one\r\nx-test: two\r\n"));
            } else {
                assert!(head.starts_with("get /second "));
            }
            reply(&mut peer, "", payload).await;
        }
    };
    let ((), result) = timeout(DEADLINE, async {
        tokio::join!(server, prefetch(&file, &view, &transport, &cancel))
    })
    .await
    .unwrap();
    assert_eq!(result, Ok(2));
    assert_eq!(fs::read(cache).unwrap(), payload);
    let key = hex::encode(Md5::digest(format!("{url}/second").as_bytes()));
    assert_eq!(fs::read(home.join("rules").join(key)).unwrap(), payload);
    assert_eq!(fs::read(existing).unwrap(), b"saved");
    assert!(!home.join("providers").exists());
    assert!(!outside.path().join("escape.yaml").exists());
    drop(listener);
    assert_eq!(prefetch(&file, &view, &transport, &cancel).await, Ok(0));
    assert_eq!(app.tunnel.rules_info()[0].hit_count, 2);
}

#[tokio::test]
async fn invalid_over_limit_and_concurrently_populated_caches_are_not_published() {
    let app = Setup::new(DIRECT);
    let view = app.view("running");
    let transport = app.transport();
    let cancel = CancellationToken::new();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let home = app.home.path();
    let path = home.join("profiles/test");
    let url = format!("http://{}", listener.local_addr().unwrap());
    let yaml = format!(
        "rule-providers:\n  invalid: {{type: http, behavior: domain, url: '{url}/invalid', path: bad}}\n  limit: {{type: http, behavior: domain, format: text, size-limit: 7, url: '{url}/limit', path: large}}\n  race: {{type: http, behavior: domain, format: text, url: '{url}/race', path: race}}\n"
    );
    fs::write(&path, yaml).unwrap();
    let server = async {
        for _ in 0..3 {
            let (head, mut peer) = receive(&listener).await;
            let data = if head.starts_with("get /invalid ") {
                b"payload: [".as_slice()
            } else {
                if head.starts_with("get /race ") {
                    fs::write(home.join("race"), "current.test\n").unwrap();
                }
                b"a.test\n".as_slice()
            };
            reply(&mut peer, "", data).await;
        }
    };
    let ((), result) = timeout(DEADLINE, async {
        tokio::join!(server, prefetch(&path, &view, &transport, &cancel))
    })
    .await
    .unwrap();
    assert_eq!(result, Ok(0));
    assert!(!home.join("bad").exists());
    assert!(!home.join("large").exists());
    assert_eq!(fs::read(home.join("race")).unwrap(), b"current.test\n");
}

#[tokio::test]
async fn named_provider_proxy_is_used_even_when_default_rules_reject() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let app = Setup::new(&format!(
        "proxies: [{{name: local, type: http, server: 127.0.0.1, port: {}}}]\nrules: ['MATCH,REJECT']",
        listener.local_addr().unwrap().port()
    ));
    let transport = app.transport();
    let view = app.view("stopped");
    let cancel = CancellationToken::new();
    let path = app.home.path().join("profiles/proxy");
    fs::write(&path, "rule-providers:\n  domain: {type: http, behavior: domain, format: text, url: 'http://rules.invalid:8080/list', proxy: local, path: list}\n").unwrap();
    let server = async {
        let (head, mut peer) = receive(&listener).await;
        assert!(head.starts_with("connect rules.invalid:8080 "));
        peer.write_all(b"HTTP/1.1 200 OK\r\n\r\n").await.unwrap();
        assert!(common::read_head(&mut peer).await.starts_with("get /list "));
        reply(&mut peer, "", b"fixture.test\n").await;
    };
    let ((), result) = timeout(DEADLINE, async {
        tokio::join!(server, prefetch(&path, &view, &transport, &cancel))
    })
    .await
    .unwrap();
    assert_eq!(result, Ok(1));
    assert_eq!(
        fs::read(app.home.path().join("list")).unwrap(),
        b"fixture.test\n"
    );
}

#[tokio::test]
async fn cancel_releases_the_four_live_requests_and_never_dials_queued_providers() {
    let app = Setup::new(DIRECT);
    let view = app.view("stopped");
    let transport = app.transport();
    let cancel = CancellationToken::new();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let path = app.home.path().join("profiles/test");
    let mut yaml = String::from("rule-providers:\n");
    for i in 0..9 {
        yaml.push_str(&format!(
            "  r{i}: {{type: http, behavior: domain, url: 'http://{}/{i}', path: r{i}}}\n",
            listener.local_addr().unwrap()
        ));
    }
    fs::write(&path, yaml).unwrap();
    let server = async {
        let mut peers = Vec::new();
        for _ in 0..4 {
            let (_, mut peer) = receive(&listener).await;
            peer.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 128\r\n\r\npartial")
                .await
                .unwrap();
            peers.push(peer);
        }
        assert_eq!(app.tunnel.stats().len(), 4);
        cancel.cancel();
        for mut peer in peers {
            match peer.read(&mut [0]).await {
                Ok(n) => assert_eq!(n, 0),
                Err(e) => assert_eq!(e.kind(), std::io::ErrorKind::ConnectionReset),
            }
        }
    };
    let ((), result) = timeout(DEADLINE, async {
        tokio::join!(server, prefetch(&path, &view, &transport, &cancel))
    })
    .await
    .unwrap();
    assert_eq!(result, Err(Error::Canceled));
    assert!(app.tunnel.stats().is_empty());
    assert_eq!(app.tunnel.rules_info()[0].hit_count, 4);
    for i in 0..9 {
        assert!(!app.home.path().join(format!("r{i}")).exists());
    }
}

#[tokio::test]
async fn path_boundaries_hold_while_other_configurations_are_constructed() {
    let app = Setup::new(DIRECT);
    let transport = app.transport();
    let view = app.view("stopped");
    let cancel = CancellationToken::new();
    let home = app.home.path();
    let good = home.join("profiles/valid");
    let bad = home.join("outside");
    fs::write(&good, DIRECT).unwrap();
    fs::write(&bad, DIRECT).unwrap();
    let reload = async {
        for rules in [DIRECT, "rules: ['MATCH,REJECT']"] {
            let next = parse_and_validate_at(rules.as_bytes(), home).unwrap();
            let loaded =
                Tunnel::reload_validated_config_at(&next, None, &app.tunnel, &app.raw, home)
                    .unwrap();
            loaded.initialize_providers().await;
            loaded.shutdown_providers().await;
        }
    };
    let paths = async {
        for _ in 0..4 {
            let request = Request {
                path: bad.clone(),
                url: "http://127.0.0.1:1/".into(),
                ..Request::default()
            };
            assert_eq!(
                fetch(request, &view, &transport, &cancel).await.error,
                Some(Error::InvalidProfilePath)
            );
            assert_eq!(
                prefetch(&bad, &view, &transport, &cancel).await,
                Err(Error::InvalidProfilePath)
            );
            assert_eq!(prefetch(&good, &view, &transport, &cancel).await, Ok(0));
        }
    };
    tokio::join!(reload, paths);
    assert_eq!(fs::read_to_string(bad).unwrap(), DIRECT);
}

#[tokio::test]
async fn standby_import_reloads_before_downloads_then_proxy_first_and_shutdown_cancels_stalled_rule()
 {
    timeout(DEADLINE, async {
        let app = Setup::new(DIRECT);
        let transport = app.transport();
        let view = app.view("stopped");
        let cancel = CancellationToken::new();
        let home = app.home.path();
        let path = home.join("profiles/gist.yaml");
        let source = path.with_extension("yaml.download");
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let yaml = format!(
            r#"mode: rule
find-process-mode: 'off'
base: &d {{type: http, behavior: domain, format: yaml, interval: 86400}}
proxy-providers:
  airport: {{type: http, url: '{url}/nodes', path: ./providers/airport.yaml, interval: 3600}}
rule-providers:
  fast: {{<<: *d, url: '{url}/fast', path: ./rules/fast.yaml}}
  slow: {{<<: *d, url: '{url}/slow', path: ./rules/slow.yaml}}
proxy-groups:
  - {{name: Group, type: select, proxies: [DIRECT], use: [airport]}}
rules: ['RULE-SET,fast,REJECT', 'RULE-SET,slow,Group', 'MATCH,DIRECT']
"#
        );
        fs::write(&source, &yaml).unwrap();
        let request = Request {
            path: path.clone(),
            source_path: source.clone(),
            age_secret_key: Some(String::new()),
            route: Some(app.route.clone()),
            ..Request::default()
        };
        assert_eq!(fetch(request, &view, &transport, &cancel).await.status, 200);
        assert!(!source.exists());
        let next = parse_and_validate_at(&fs::read(path).unwrap(), home).unwrap();
        let tunnel =
            Tunnel::reload_validated_config_at(&next, None, &app.tunnel, &app.raw, home).unwrap();
        timeout(Duration::from_secs(2), tunnel.initialize_providers())
            .await
            .unwrap();
        let (head, mut nodes) = receive(&listener).await;
        assert!(head.starts_with("get /nodes "));
        reply(
            &mut nodes,
            "Connection: close\r\n",
            b"proxies: [{name: a, type: direct}, {name: b, type: direct}]\n",
        )
        .await;
        let mut updates = tunnel.rule_provider_updates();
        let mut rules = [receive(&listener).await, receive(&listener).await];
        rules.sort_unstable_by(|a, b| a.0.cmp(&b.0));
        let [(fast, mut first), (slow, mut hanging)] = rules;
        assert!(fast.starts_with("get /fast "));
        assert!(slow.starts_with("get /slow "));
        assert_eq!(
            tunnel.proxy_providers()["airport"].snapshot().proxies.len(),
            2
        );
        reply(
            &mut first,
            "Connection: close\r\n",
            b"payload:\n  - 'gist.example.test'\n",
        )
        .await;
        updates.changed().await.unwrap();
        assert!(
            tunnel
                .dry_run_match(Metadata {
                    host: "gist.example.test".into(),
                    dst_port: 443,
                    inbound_type: InboundType::Tun,
                    ..Metadata::default()
                })
                .await
                .unwrap()
                .blocked
        );
        timeout(Duration::from_secs(2), tunnel.shutdown_providers())
            .await
            .unwrap();
        assert_eq!(hanging.read(&mut [0]).await.unwrap(), 0);
        assert!(!home.join("rules/slow.yaml").exists());
    })
    .await
    .unwrap();
}
