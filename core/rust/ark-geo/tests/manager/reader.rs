use std::sync::atomic::{AtomicUsize, Ordering};

use mahoro_common::metadata::{InboundType, Metadata};

use super::*;

const COUNTRY: &[u8] =
    include_bytes!("../../../../internal/geo/testdata/geo/GeoIP2-Country-Test.mmdb");
const ASN: &[u8] = include_bytes!("../../../../internal/geo/testdata/geo/GeoLite2-ASN-Test.mmdb");

async fn rule(tunnel: &Tunnel, host: &str, address: &str) -> usize {
    let metadata = Metadata {
        host: host.into(),
        dst_ip: Some(address.parse().unwrap()),
        dst_port: 443,
        inbound_type: InboundType::Tun,
        ..Default::default()
    };
    tunnel.dry_run_match(metadata).await.unwrap().rule_index
}

#[tokio::test]
async fn independent_resources_update_concurrently_and_commit_once_each() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    fs::write(home.join("gEoSiTe.dat"), site("old.test")).unwrap();
    fs::write(home.join("GeoIP.dat"), geoip(1)).unwrap();
    let (tunnel, raw) = runtime(
        home,
        "geodata-mode: true\nrules: ['GEOSITE,cn,REJECT', 'GEOIP,cn,REJECT,no-resolve', 'MATCH,DIRECT']",
    );
    assert_eq!(rule(&tunnel, "old.test", "192.0.2.1").await, 1);
    assert_eq!(rule(&tunnel, "new.test", "192.0.2.1").await, 2);
    let server = listener().await;
    let commits = Arc::new(AtomicUsize::new(0));
    let applied = commits.clone();
    let m = Manager::with_committer(
        home,
        BOOT,
        settings(&server),
        tunnel.clone(),
        raw,
        move |swap| {
            let outcome = swap()?;
            if outcome == Outcome::Updated {
                applied.fetch_add(1, Ordering::Relaxed);
            }
            Ok(outcome)
        },
    )
    .await
    .unwrap();
    let first = m.enqueue(BOOT, &ResourceId::ALL).unwrap();
    let mut peers = Vec::new();
    for _ in ResourceId::ALL {
        peers.push(accept(&server).await);
    }
    let second = m
        .enqueue(BOOT, &[SITE, ResourceId::Mmdb, ResourceId::GeoIp, SITE])
        .unwrap();
    for id in ResourceId::ALL {
        assert_eq!(first.item(id).operation_id, second.item(id).operation_id);
        assert_eq!(first.item(id).phase, Phase::Updating);
    }
    for (peer, request) in peers {
        match request.split_whitespace().nth(1).unwrap() {
            "/mmdb" => ok(peer, COUNTRY).await,
            "/asn" => ok(peer, ASN).await,
            "/geoip" => ok(peer, &geoip(2)).await,
            "/geosite" => ok(peer, &site("new.test")).await,
            _ => panic!("unexpected resource"),
        }
    }
    let terminal = done(&m).await;
    for item in &terminal.items {
        assert_eq!(item.outcome, Outcome::Updated, "{}", item.error);
        assert_eq!(
            item.size,
            fs::metadata(home.join(&item.file_name)).unwrap().len()
        );
        assert!(item.managed && item.exists);
    }
    assert_eq!(
        fs::read(home.join("gEoSiTe.dat")).unwrap(),
        site("new.test")
    );
    assert_eq!(rule(&tunnel, "new.test", "192.0.2.2").await, 1);
    assert_eq!(rule(&tunnel, "old.test", "192.0.2.2").await, 2);
    assert_eq!(rule(&tunnel, "old.test", "192.0.2.1").await, 3);
    m.close();
    m.wait().await;
    assert_eq!(commits.load(Ordering::Relaxed), 4);
}

fn string(text: &str) -> Vec<u8> {
    let mut bytes = vec![0x40 + text.len() as u8];
    bytes.extend_from_slice(text.as_bytes());
    bytes
}

fn map(fields: &[(&str, Vec<u8>)]) -> Vec<u8> {
    let mut bytes = vec![0xe0 + fields.len() as u8];
    for (key, value) in fields {
        bytes.extend(string(key));
        bytes.extend(value);
    }
    bytes
}

// 单节点测试库，IPv4 高半区统一返回指定的国家代码或 ASN。
fn database(kind: &str, record: Vec<u8>) -> Vec<u8> {
    let mut bytes = vec![0, 0, 1, 0, 0, 17];
    bytes.extend([0; 16]);
    bytes.extend(record);
    bytes.extend(b"\xab\xcd\xefMaxMind.com");
    bytes.extend(map(&[
        ("binary_format_major_version", vec![0xa1, 2]),
        ("binary_format_minor_version", vec![0xa1, 0]),
        ("build_epoch", vec![1, 2, 1]),
        ("database_type", string(kind)),
        ("description", map(&[])),
        ("ip_version", vec![0xa1, 4]),
        ("languages", vec![0, 4]),
        ("node_count", vec![0xc1, 1]),
        ("record_size", vec![0xa1, 24]),
    ]));
    bytes
}

#[tokio::test]
async fn installed_readers_survive_file_removal_and_old_readers_keep_their_records() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let mmdb = home.join("Country.mmdb");
    let asn = home.join("ASN.mmdb");
    let country = |code| database("Meta-geoip0", string(code));
    let number = |id| {
        database(
            "GeoLite2-ASN",
            map(&[("autonomous_system_number", vec![0xc2, 0xfc, id])]),
        )
    };
    fs::write(&mmdb, country("cn")).unwrap();
    fs::write(&asn, number(0)).unwrap();
    let rules =
        "rules: ['GEOIP,cn,REJECT,no-resolve', 'IP-ASN,64512,REJECT,no-resolve', 'MATCH,DIRECT']";
    let (tunnel, raw) = runtime(home, rules);
    let (old, _) = runtime(home, rules);
    let address = "192.0.2.9";
    assert_eq!(rule(&old, "", address).await, 1);
    let server = listener().await;
    let m = Manager::new(home, BOOT, settings(&server), tunnel.clone(), raw)
        .await
        .unwrap();
    for (id, data, path, expected) in [
        (ResourceId::Mmdb, country("us"), mmdb, 2),
        (ResourceId::Asn, number(1), asn, 3),
    ] {
        m.enqueue(BOOT, &[id]).unwrap();
        let (peer, _) = accept(&server).await;
        ok(peer, &data).await;
        assert_eq!(done(&m).await.item(id).outcome, Outcome::Updated);
        assert_eq!(fs::read(&path).unwrap(), data);
        fs::remove_file(path).unwrap();
        assert_eq!(rule(&tunnel, "", address).await, expected);
        assert_eq!(rule(&old, "", address).await, 1);
    }
    m.close();
    m.wait().await;
}

#[tokio::test]
async fn invalid_candidates_and_metadata_failure_do_not_change_live_data() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let site_path = home.join("geosite.dat");
    fs::write(&site_path, site("old.test")).unwrap();
    let (tunnel, raw) = runtime(home, "rules: ['GEOSITE,cn,REJECT', 'MATCH,DIRECT']");
    let server = listener().await;
    let m = Manager::new(home, BOOT, settings(&server), tunnel.clone(), raw)
        .await
        .unwrap();
    let mut invalid_prefix = geoip(1);
    invalid_prefix[15] = 33;
    let mut regex = site("[");
    regex[9] = 1;
    let mut unknown = site("new.test");
    unknown[9] = 99;
    for (id, data) in [
        (ResourceId::GeoIp, invalid_prefix),
        (SITE, regex),
        (SITE, unknown),
        (ResourceId::Mmdb, b"invalid".to_vec()),
        (ResourceId::Asn, COUNTRY.to_vec()),
    ] {
        m.enqueue(BOOT, &[id]).unwrap();
        let (peer, _) = accept(&server).await;
        ok(peer, &data).await;
        assert_eq!(done(&m).await.item(id).error, "geo_invalid_data");
        assert!(!read_metadata(home, id).unwrap().managed);
    }
    m.enqueue(BOOT, &[SITE]).unwrap();
    let (peer, _) = accept(&server).await;
    let metadata = home.join("geo-geosite.json");
    fs::remove_file(&metadata).unwrap();
    fs::create_dir(metadata).unwrap();
    ok(peer, &site("new.test")).await;
    assert_eq!(done(&m).await.item(SITE).error, "geo_io");
    assert_eq!(fs::read(site_path).unwrap(), site("old.test"));
    assert_eq!(rule(&tunnel, "old.test", "192.0.2.1").await, 1);
    assert_eq!(rule(&tunnel, "new.test", "192.0.2.1").await, 2);
    m.close();
    m.wait().await;
    assert_eq!(home.read_dir().unwrap().count(), 5);
}

#[tokio::test]
async fn failed_rename_rolls_back_managed_metadata_and_keeps_the_loaded_matcher() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let path = home.join("geosite.dat");
    fs::write(&path, site("old.test")).unwrap();
    let server = listener().await;
    let (tunnel, raw) = runtime(home, "rules: ['GEOSITE,cn,REJECT', 'MATCH,DIRECT']");
    assert_eq!(rule(&tunnel, "old.test", "192.0.2.1").await, 1);
    let m = Manager::with_committer(
        home,
        BOOT,
        settings(&server),
        tunnel.clone(),
        raw,
        move |swap| {
            fs::rename(&path, path.with_extension("backup")).unwrap();
            fs::create_dir(&path).unwrap();
            swap()
        },
    )
    .await
    .unwrap();
    m.enqueue(BOOT, &[SITE]).unwrap();
    let (peer, _) = accept(&server).await;
    ok(peer, &site("new.test")).await;
    let terminal = done(&m).await;
    assert_eq!(terminal.item(SITE).error, "geo_io");
    assert!(!terminal.item(SITE).managed);
    let meta = read_metadata(home, SITE).unwrap();
    assert!(!meta.managed && meta.sha256.is_empty() && meta.last_updated_at == 0);
    assert!(meta.last_attempt_at > 0);
    assert_eq!(rule(&tunnel, "old.test", "192.0.2.1").await, 1);
    assert_eq!(rule(&tunnel, "new.test", "192.0.2.1").await, 2);
    assert_eq!(
        fs::read(home.join("geosite.backup")).unwrap(),
        site("old.test")
    );
    m.close();
    m.wait().await;
}

#[tokio::test]
async fn retired_candidate_cannot_cross_the_engine_commit_boundary() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let path = home.join("geosite.dat");
    fs::write(&path, site("old.test")).unwrap();
    let server = listener().await;
    let (tunnel, raw) = runtime(home, RULES);
    let (next, next_raw) = runtime(home, RULES);
    let ready = Arc::new(tokio::sync::Notify::new());
    let gate = ready.clone();
    let (release, released) = std::sync::mpsc::sync_channel(1);
    let released = std::sync::Mutex::new(released);
    let m = Manager::with_committer(home, BOOT, settings(&server), tunnel, raw, move |swap| {
        gate.notify_one();
        released.lock().unwrap().recv_timeout(LIMIT).unwrap();
        swap()
    })
    .await
    .unwrap();
    m.enqueue(BOOT, &[SITE]).unwrap();
    let (peer, _) = accept(&server).await;
    ok(peer, &site("new.test")).await;
    timeout(LIMIT, ready.notified()).await.unwrap();
    m.replace_runtime(next, next_raw).unwrap();
    release.send(()).unwrap();
    assert_eq!(done(&m).await.item(SITE).outcome, Outcome::Canceled);
    assert_eq!(fs::read(path).unwrap(), site("old.test"));
    assert!(!read_metadata(home, SITE).unwrap().managed);
    m.close();
    m.wait().await;
    assert_eq!(home.read_dir().unwrap().count(), 2);
}
