#![cfg(not(target_env = "ohos"))]

use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use ark_config::options::stage_settings;
use ark_config::rules::{AddedRules, Rule};
use ark_config::rulesets::{
    PreparedRuleSets, RuleSetCatalog, RuleSetItem, RuleSetRequest, download_rule_set,
};
use ark_ruleset::{INPUT_LIMIT, LINE_LIMIT};
use ark_ruletunnel::RuleTransport;
use mahoro_common::metadata::{InboundType, Metadata};
use mahoro_core::config::{RawConfig, parse_and_validate, parse_and_validate_at};
use mahoro_core::stats::ConnectionManager;
use mahoro_core::tunnel::Tunnel;
use mahoro_rules::mrs::{RuleBehavior, RuleFormat, convert_to_mrs};
use serde_json::{Map, json};
use tempfile::tempdir;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::time::timeout;
use tokio_util::sync::CancellationToken;

fn running() -> (Arc<Tunnel>, RawConfig) {
    let config = parse_and_validate(
        br#"
mode: rule
find-process-mode: 'off'
rules: ['IP-CIDR,127.0.0.0/8,DIRECT,no-resolve', 'MATCH,REJECT']
"#,
    )
    .unwrap();
    let tunnel = Tunnel::from_validated_config(&config, None, ConnectionManager::new()).unwrap();
    (tunnel, config.raw)
}

fn request(expected: &str, revision: &str) -> RuleSetRequest {
    serde_json::from_value(json!({
        "bootId":"boot", "expectedRevision":expected, "revision":revision,
        "action":"save", "candidate":revision,
        "item":{"id":"demo", "name":"Demo", "format":"auto", "behavior":"auto"}
    }))
    .unwrap()
}

fn stored(id: &str) -> RuleSetItem {
    RuleSetItem {
        id: id.into(),
        name: id.into(),
        content: "v1".into(),
        format: "yaml".into(),
        behavior: "domain".into(),
        count: 1,
        updated_at: 1,
        ..Default::default()
    }
}

fn added() -> AddedRules {
    serde_json::from_value(json!({"revision":"rules", "rules":[
        {"id":"a", "kind":"RULE-SET", "payload":"demo", "target":"REJECT"},
        {"id":"b", "kind":"RULE-SET", "payload":"demo", "target":"DIRECT"}
    ]}))
    .unwrap()
}

async fn prepare(
    transport: &RuleTransport<'_>,
    home: &Path,
    current: &RuleSetCatalog,
    change: &RuleSetRequest,
) -> Result<PreparedRuleSets, &'static str> {
    current
        .prepare(home, "boot", change, transport, &CancellationToken::new())
        .await
}

fn publish(home: &Path, pending: PreparedRuleSets) -> RuleSetCatalog {
    let path = RuleSetCatalog::path(home);
    let staged = stage_settings(&path, pending.catalog()).unwrap();
    staged.persist(path).unwrap();
    pending.commit(home)
}

#[test]
fn catalog_requires_unique_options_and_a_valid_persisted_version() {
    let dir = tempdir().unwrap();
    let home = dir.path();
    let mut catalog = RuleSetCatalog::read(home).unwrap();
    assert_eq!(catalog.revision, "default");
    catalog.items = vec![stored("first"), stored("second")];
    catalog.validate().unwrap();
    let mut invalid = serde_json::to_value(&catalog).unwrap();
    for (name, value) in [
        ("id", json!("first")),
        ("name", json!("first")),
        ("name", json!(" two")),
        ("name", json!("two\nlines")),
        ("name", json!("名".repeat(86))),
        ("url", json!("https://user@invalid.test")),
        ("format", json!("auto")),
        ("content", json!("../v1")),
        ("count", json!(LINE_LIMIT + 1)),
        ("count", json!(0)),
        ("updatedAt", json!(0)),
        ("behavior", json!("auto")),
    ] {
        let field = &mut invalid["items"][1][name];
        let original = std::mem::replace(field, value);
        let decoded: RuleSetCatalog = serde_json::from_value(invalid.clone()).unwrap();
        assert_eq!(decoded.validate(), Err("rule_set_input"));
        invalid["items"][1][name] = original;
    }
    for item in &mut catalog.items {
        item.url = "https://example.test/source".into();
    }
    assert_eq!(catalog.validate(), Err("rule_set_input"));
    catalog.items.pop();
    catalog.items[0].format = "mrs".into();
    catalog.items[0].behavior = "classical".into();
    assert_eq!(catalog.validate(), Err("rule_set_input"));
    catalog.items = (0..101).map(|i| stored(&i.to_string())).collect();
    assert_eq!(catalog.validate(), Err("rule_set_input"));
    for bad in [
        r#"{"revision":"r"}"#,
        r#"{"revision":"r","items":null}"#,
        r#"{"revision":"r","items":[],"unknown":0}"#,
        r#"{"revision":"r","items":[]}{}"#,
    ] {
        fs::write(home.join("rule-sets.json"), bad).unwrap();
        assert_eq!(
            RuleSetCatalog::read(home).err(),
            Some("profile_settings_invalid")
        );
    }
    fs::create_dir(home.join("profiles")).unwrap();
    fs::write(home.join("profiles/.backup-store"), "store").unwrap();
    assert!(RuleSetCatalog::read(home).unwrap().items.is_empty());
}

#[test]
fn preview_verifies_source_and_cache_without_writes_or_partial_attachment() {
    let dir = tempdir().unwrap();
    let home = dir.path();
    let root = home.join("profiles/rule-sets");
    fs::create_dir_all(&root).unwrap();
    fs::write(home.join("profiles/.backup-store"), "restored").unwrap();
    fs::write(root.join("demo.v1.source"), "payload: [+.first.test]\n").unwrap();
    let cache = root.join("demo.v1.rules");
    let mut catalog = RuleSetCatalog {
        revision: "new".into(),
        items: vec![stored("demo"), stored("unused")],
    };
    let mut rules = added().rules;
    let mut doc = Map::new();
    catalog
        .attach(&mut doc, home, std::iter::empty::<&Rule>())
        .unwrap();
    assert!(!doc.contains_key("rule-providers"));
    let original = json!({"script":{"type":"inline","behavior":"domain","payload":["a.test"]}});
    doc.insert("rule-providers".into(), original.clone());
    catalog.attach(&mut doc, home, rules.iter()).unwrap();
    assert_eq!(doc["rule-providers"]["script"], original["script"]);
    assert_eq!(
        doc["rule-providers"]["__arkclash_ruleset_demo"],
        json!({
            "type":"file", "behavior":"domain", "format":"text", "path":cache
        })
    );
    assert_eq!(doc["rule-providers"].as_object().unwrap().len(), 2);
    assert!(!cache.exists());
    let collision = doc.clone();
    assert_eq!(
        catalog.attach_runtime(&mut doc, home, rules.iter()),
        Err("rule_set_input")
    );
    assert_eq!(doc, collision);
    assert!(!cache.exists());
    doc.insert("rule-providers".into(), original.clone());
    rules[1].payload = "missing".into();
    assert_eq!(
        catalog.attach(&mut doc, home, rules.iter()),
        Err("rule_set_in_use")
    );
    rules[1].payload = "unused".into();
    assert_eq!(
        catalog.attach(&mut doc, home, rules.iter()),
        Err("profile_settings_io")
    );
    assert_eq!(doc["rule-providers"], original);
    rules.pop();
    catalog.ensure_compiled(home, rules.iter()).unwrap();
    assert_eq!(fs::read_to_string(&cache).unwrap(), "+.first.test\n");
    fs::write(&cache, "+.other.test\n").unwrap();
    assert_eq!(
        catalog.attach(&mut doc, home, rules.iter()),
        Err("rule_set_content")
    );
    assert_eq!(fs::read_to_string(&cache).unwrap(), "+.other.test\n");
    catalog
        .attach_runtime(&mut doc, home, rules.iter())
        .unwrap();
    assert_eq!(fs::read_to_string(&cache).unwrap(), "+.first.test\n");
    catalog.items[0].count = 2;
    assert_eq!(
        catalog.ensure_compiled(home, rules.iter()),
        Err("rule_set_content")
    );
    fs::write(root.join("demo.v1.source"), "<html>Error</html>").unwrap();
    assert_eq!(
        catalog.ensure_compiled(home, rules.iter()),
        Err("rule_set_content")
    );
    assert_eq!(fs::read_to_string(cache).unwrap(), "+.first.test\n");
}

async fn matches(home: &Path, catalog: &RuleSetCatalog, first: bool) {
    let rules = added();
    let mut doc = json!({"mode":"rule", "find-process-mode":"off", "rules":["MATCH,DIRECT"]});
    let raw = doc.as_object_mut().unwrap();
    rules.prepend(raw, "active", false).unwrap();
    catalog
        .attach_runtime(raw, home, rules.rules.iter())
        .unwrap();
    let config = parse_and_validate_at(&serde_json::to_vec(&doc).unwrap(), home).unwrap();
    let tunnel =
        Tunnel::from_validated_config_at(&config, None, ConnectionManager::new(), home).unwrap();
    tunnel.initialize_providers().await;
    assert_eq!(tunnel.rule_providers().len(), 1);
    for (host, blocked) in [("sub.first.test", first), ("second.test", !first)] {
        let target = Metadata {
            host: host.into(),
            dst_port: 443,
            inbound_type: InboundType::Tun,
            ..Default::default()
        };
        assert_eq!(tunnel.dry_run_match(target).await.unwrap().blocked, blocked);
    }
    tunnel.shutdown_providers().await;
}

#[tokio::test]
async fn local_update_preserves_last_good_version_and_drives_real_rule_matching() {
    let dir = tempdir().unwrap();
    let home = dir.path();
    let (tunnel, raw) = running();
    let transport = RuleTransport::new(&tunnel, &raw, || true);
    fs::create_dir(home.join("profiles")).unwrap();
    fs::create_dir(home.join("profile-work")).unwrap();
    fs::write(
        home.join("profiles/v1.ruleset"),
        "payload: [+.first.test]\n",
    )
    .unwrap();
    let initial = RuleSetCatalog::default();
    let pending = prepare(&transport, home, &initial, &request("default", "v1"))
        .await
        .unwrap();
    assert!(pending.content_changed());
    let current = publish(home, pending);
    assert!(RuleSetCatalog::read(home).unwrap() == current);
    let cache = home.join("rule-sets/demo.v1.rules");
    assert_eq!(
        fs::metadata(&cache).unwrap().permissions().mode() & 0o777,
        0o600
    );
    matches(home, &current, true).await;
    let mut update = request("v1", "v2");
    update.item.name = "Renamed".into();
    let candidate = home.join("profile-work/v2.ruleset");
    fs::write(home.join("profiles/v2.ruleset"), "old.test").unwrap();
    fs::write(&candidate, "payload: [https://broken.test/path]\n").unwrap();
    assert_eq!(
        prepare(&transport, home, &current, &update).await.err(),
        Some("rule_set_content")
    );
    fs::write(&candidate, "payload: [+.first.test]\n").unwrap();
    let same = prepare(&transport, home, &current, &update).await.unwrap();
    assert!(!same.content_changed());
    assert_eq!(same.catalog().items[0].content, "v1");
    fs::write(&candidate, "payload: [second.test]\n").unwrap();
    let staged = prepare(&transport, home, &current, &update).await.unwrap();
    let updated = home.join("rule-sets/demo.v2.rules");
    assert_eq!(fs::read_to_string(&updated).unwrap(), "second.test\n");
    drop(staged);
    assert!(!updated.exists());
    assert!(!home.join("rule-sets/demo.v2.source").exists());
    matches(home, &RuleSetCatalog::read(home).unwrap(), true).await;
    let next = publish(
        home,
        prepare(&transport, home, &current, &update).await.unwrap(),
    );
    assert_eq!(next.items[0].name, "Renamed");
    assert!(!cache.exists());
    matches(home, &RuleSetCatalog::read(home).unwrap(), false).await;
    let mut delete = request("v2", "removed");
    delete.action = "delete".into();
    let pending = prepare(&transport, home, &next, &delete).await.unwrap();
    assert_eq!(
        pending.check_delete(added().rules.iter()),
        Err("rule_set_in_use")
    );
    drop(pending);
    assert!(updated.exists());
    let pending = prepare(&transport, home, &next, &delete).await.unwrap();
    pending.check_delete(std::iter::empty()).unwrap();
    assert!(publish(home, pending).items.is_empty());
    assert!(!updated.exists());
    assert!(!home.join("rule-sets/demo.v2.source").exists());
}

#[tokio::test]
async fn cannot_forge_versions_or_overwrite_another_staged_pair() {
    let dir = tempdir().unwrap();
    let home = dir.path();
    let (tunnel, raw) = running();
    let transport = RuleTransport::new(&tunnel, &raw, || true);
    let mut current = RuleSetCatalog::default();
    current.items.extend([stored("demo"), stored("other")]);
    let mut rename = request("default", "rename");
    rename.candidate.clear();
    rename.item = stored("demo");
    rename.item.content = "../../outside".into();
    rename.item.count = 7;
    rename.item.name = "Renamed".into();
    let pending = prepare(&transport, home, &current, &rename).await.unwrap();
    assert!(!pending.content_changed());
    assert_eq!(pending.catalog().items[0].content, "v1");
    assert_eq!(pending.catalog().items[0].count, 1);
    rename.item.name = "other".into();
    assert_eq!(
        prepare(&transport, home, &current, &rename).await.err(),
        Some("rule_set_input")
    );
    let mut reorder: RuleSetRequest = serde_json::from_value(json!({
        "bootId":"boot", "expectedRevision":"default", "revision":"new", "action":"reorder",
        "order":["other","demo"]
    }))
    .unwrap();
    let pending = prepare(&transport, home, &current, &reorder).await.unwrap();
    assert_eq!(pending.catalog().items[0].id, "other");
    reorder.order[0] = "demo".into();
    assert_eq!(
        prepare(&transport, home, &current, &reorder).await.err(),
        Some("rule_set_input")
    );
    let root = home.join("rule-sets");
    fs::create_dir(&root).unwrap();
    fs::create_dir(home.join("profile-work")).unwrap();
    let candidate = home.join("profile-work/v2.ruleset");
    fs::write(&candidate, "second.test\n").unwrap();
    let mut change = request("default", "v2");
    let cache = root.join("demo.v2.rules");
    fs::write(&cache, "previous.test\n").unwrap();
    assert_eq!(
        prepare(&transport, home, &current, &change).await.err(),
        Some("profile_settings_io")
    );
    assert!(!root.join("demo.v2.source").exists());
    assert_eq!(fs::read_to_string(&cache).unwrap(), "previous.test\n");
    fs::remove_file(&cache).unwrap();
    let staged = prepare(&transport, home, &current, &change).await.unwrap();
    fs::rename(&root, home.join("old")).unwrap();
    fs::create_dir(&root).unwrap();
    fs::write(&cache, "restored.test\n").unwrap();
    drop(staged);
    assert_eq!(fs::read_to_string(&cache).unwrap(), "restored.test\n");
    assert!(!home.join("old/demo.v2.rules").exists());
    change.candidate = "../v2".into();
    assert_eq!(
        prepare(&transport, home, &current, &change).await.err(),
        Some("rule_set_input")
    );
    change.revision = "../v2".into();
    change.candidate = "v2".into();
    assert_eq!(
        prepare(&transport, home, &current, &change).await.err(),
        Some("rule_set_input")
    );
    let mut wrong_boot = request("default", "new");
    wrong_boot.boot_id.clear();
    for stale in [
        request("old", "new"),
        request("default", "default"),
        wrong_boot,
    ] {
        assert_eq!(
            prepare(&transport, home, &current, &stale).await.err(),
            Some("profile_settings_conflict")
        );
    }
}

#[tokio::test]
async fn candidate_limits_and_auto_detection_include_binary_mrs() {
    let dir = tempdir().unwrap();
    let home = dir.path();
    let (tunnel, raw) = running();
    let transport = RuleTransport::new(&tunnel, &raw, || true);
    let current = RuleSetCatalog::default();
    let change = request("default", "v1");
    fs::create_dir(home.join("profile-work")).unwrap();
    let file = home.join("profile-work/v1.ruleset");
    let outside = home.join("outside");
    fs::write(&outside, "outside.test\n").unwrap();
    symlink(&outside, &file).unwrap();
    assert_eq!(
        prepare(&transport, home, &current, &change).await.err(),
        Some("profile_settings_io")
    );
    fs::remove_file(&file).unwrap();
    fs::File::create(&file)
        .unwrap()
        .set_len(INPUT_LIMIT as u64 + 1)
        .unwrap();
    assert_eq!(
        prepare(&transport, home, &current, &change).await.err(),
        Some("rule_set_content")
    );
    let mut mrs = Vec::new();
    convert_to_mrs(
        b"192.0.2.1/25\n192.0.2.200/25\n",
        RuleBehavior::IpCidr,
        RuleFormat::Text,
        &mut mrs,
    )
    .unwrap();
    for (source, format, behavior, expected) in [
        (mrs.as_slice(), "mrs", "ipcidr", "192.0.2.0/24\n"),
        (
            b"DOMAIN,example.test\n".as_slice(),
            "text",
            "classical",
            "DOMAIN,example.test\n",
        ),
    ] {
        fs::write(&file, source).unwrap();
        let candidate = prepare(&transport, home, &current, &change).await.unwrap();
        let item = &candidate.catalog().items[0];
        assert_eq!(item.format, format);
        assert_eq!(item.behavior, behavior);
        assert_eq!(item.count, 1);
        assert_eq!(
            fs::read(home.join("rule-sets/demo.v1.source")).unwrap(),
            source
        );
        assert_eq!(
            fs::read_to_string(home.join("rule-sets/demo.v1.rules")).unwrap(),
            expected
        );
    }
}

async fn accept(listener: &TcpListener) -> TcpStream {
    let (mut peer, _) = listener.accept().await.unwrap();
    let mut head = Vec::new();
    while !head.ends_with(b"\r\n\r\n") {
        head.push(peer.read_u8().await.unwrap());
    }
    assert!(head.starts_with(b"GET /"));
    peer
}

#[tokio::test]
async fn remote_sync_rejects_bad_content_before_publishing() {
    let dir = tempdir().unwrap();
    let home = dir.path();
    let (tunnel, raw) = running();
    let pause = tunnel.suspend_forwarding();
    pause.wait().await;
    let transport = RuleTransport::new(&tunnel, &raw, || true);
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut change = request("default", "initial");
    change.candidate.clear();
    change.item.url = format!("http://{}/start", listener.local_addr().unwrap());
    let server = async {
        for body in [
            "payload: [first.test]\n",
            "<html>Error</html>",
            "payload: [second.test]\n",
        ] {
            accept(&listener)
                .await
                .write_all(b"HTTP/1.1 302 Found\r\nLocation: /rules\r\nContent-Length: 0\r\n\r\n")
                .await
                .unwrap();
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}",
                body.len()
            );
            accept(&listener)
                .await
                .write_all(response.as_bytes())
                .await
                .unwrap();
        }
    };
    let client = async {
        let initial = prepare(&transport, home, &RuleSetCatalog::default(), &change)
            .await
            .unwrap();
        let current = publish(home, initial);
        let mut sync = request("initial", "bad");
        sync.action = "sync".into();
        sync.item.url = "https://untrusted.invalid/override".into();
        assert_eq!(
            prepare(&transport, home, &current, &sync).await.err(),
            Some("rule_set_content")
        );
        assert!(RuleSetCatalog::read(home).unwrap() == current);
        sync.revision = "good".into();
        let next = publish(
            home,
            prepare(&transport, home, &current, &sync).await.unwrap(),
        );
        assert_eq!(next.items[0].content, "good");
        assert_eq!(next.items[0].url, change.item.url);
        assert_eq!(
            fs::read_to_string(home.join("rule-sets/demo.good.rules")).unwrap(),
            "second.test\n"
        );
    };
    timeout(Duration::from_secs(5), async {
        tokio::join!(server, client);
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn redirects_body_limit_and_cancellation_release_real_connections() {
    let (tunnel, raw) = running();
    let transport = RuleTransport::new(&tunnel, &raw, || true);
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let source = format!("http://{}/rules", listener.local_addr().unwrap());
    let cancel = CancellationToken::new();
    let server = async {
        for _ in 0..10 {
            accept(&listener)
                .await
                .write_all(
                    b"HTTP/1.1 307 Redirect\r\nLocation: /again\r\nContent-Length: 0\r\n\r\n",
                )
                .await
                .unwrap();
        }
        accept(&listener)
            .await
            .write_all(b"HTTP/1.1 302 Redirect\r\nLocation: http://user@127.0.0.1/private\r\n\r\n")
            .await
            .unwrap();
        accept(&listener)
            .await
            .write_all(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n")
            .await
            .unwrap();
        let mut peer = accept(&listener).await;
        peer.write_all(b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n800001\r\n")
            .await
            .unwrap();
        let chunk = vec![b'a'; 65536];
        for _ in 0..INPUT_LIMIT / chunk.len() {
            peer.write_all(&chunk).await.unwrap();
        }
        peer.write_all(b"x").await.unwrap();
        assert_eq!(peer.read(&mut [0]).await.unwrap(), 0);
        let mut peer = accept(&listener).await;
        peer.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\na")
            .await
            .unwrap();
        cancel.cancel();
        // 对端尚未读走响应头就取消时，TCP 会复位而非发送 FIN。
        match peer.read(&mut [0]).await {
            Ok(n) => assert_eq!(n, 0),
            Err(err) => assert_eq!(err.kind(), std::io::ErrorKind::ConnectionReset),
        }
    };
    let client = async {
        for err in [
            "rule_set_download",
            "rule_set_download",
            "rule_set_download",
            "rule_set_content",
            "rule_set_download",
        ] {
            assert_eq!(
                download_rule_set(&transport, &source, &cancel).await.err(),
                Some(err)
            );
        }
    };
    timeout(Duration::from_secs(5), async {
        tokio::join!(server, client);
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn stalled_request_releases_the_connection_at_the_total_deadline() {
    let (tunnel, raw) = running();
    let transport = RuleTransport::new(&tunnel, &raw, || true);
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let source = format!("http://{}/rules", listener.local_addr().unwrap());
    let cancel = CancellationToken::new();
    let server = async {
        let mut peer = accept(&listener).await;
        tokio::time::pause();
        tokio::time::advance(Duration::from_secs(21)).await;
        assert_eq!(peer.read(&mut [0]).await.unwrap(), 0);
    };
    timeout(Duration::from_secs(30), async {
        let (_, result) = tokio::join!(server, download_rule_set(&transport, &source, &cancel));
        assert_eq!(result.err(), Some("rule_set_download"));
    })
    .await
    .unwrap();
}
