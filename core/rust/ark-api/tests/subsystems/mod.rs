use std::sync::Arc;

use ark_diagnostics::{Hub, Identity};
use ark_probe::{Handler, RuleTestRequest, Runtime};
use mahoro_common::metadata::{InboundType, Metadata, Network};
use tokio_util::sync::CancellationToken;

use super::{configured, running, temporary_home};

#[tokio::test]
async fn trial_match_is_inert_then_diagnostics_and_usage_share_a_tracker() {
    let home = temporary_home();
    let active = running();
    let tunnel = &active.tunnel;
    let stats = tunnel.stats();
    let usage = ark_usage::Recorder::start(
        home.path(),
        stats.clone(),
        false,
        Arc::new(ark_ctrl::Commands::default()),
    )
    .await
    .unwrap();
    let hub = Hub::with_observer(usage.observer());
    hub.start(Identity::new("boot", 1), tunnel).wait().await;
    let _lease = hub.capture("boot").unwrap();
    let runtime = Runtime::new(tunnel.clone(), active.raw.clone(), "boot", 1);
    let request = RuleTestRequest::parse("192.0.2.2:443", false).unwrap();
    let result = Handler::default()
        .rule_test(Some(&runtime), request, &CancellationToken::new())
        .await
        .unwrap();
    assert!(result.blocked);
    assert_eq!(result.rule_index, 2);
    assert_eq!(tunnel.rules_info()[1].hit_count, 0);
    let (peer, inbound) = tokio::io::duplex(128);
    drop(peer);
    tunnel
        .handle_tcp(
            inbound,
            Metadata {
                network: Network::Tcp,
                inbound_type: InboundType::Tun,
                dst_ip: Some([192, 0, 2, 2].into()),
                dst_port: 443,
                raw_src_addr: Some(([192, 0, 2, 1], 5000).into()),
                raw_dst_addr: Some(([192, 0, 2, 2], 443).into()),
                ..Default::default()
            },
        )
        .await
        .unwrap();
    let mut page = hub.connections("boot", 1).unwrap();
    let frame = page.next_frame().await.unwrap();
    assert_eq!(frame.recent.len(), 1);
    assert!(frame.live.is_empty());
    let mut counts = hub.stats("boot", 1).unwrap();
    assert_eq!(counts.next_frame().await.unwrap().opened, 1);
    stats.push_uploaded(123);
    assert_eq!(usage.snapshot().unwrap().hours.last().unwrap().upload, 123);
    let retired = hub.begin_reload();
    assert!(page.next_frame().await.is_none());
    assert!(counts.next_frame().await.is_none());
    retired.wait().await;
    hub.end_reload(Identity::new("boot", 2), tunnel)
        .wait()
        .await;
    let mut next = hub.connections("boot", 2).unwrap();
    assert!(next.next_frame().await.unwrap().recent.is_empty());
    hub.stop().wait().await;
    usage.stop().await.unwrap();
    let bytes = std::fs::read(home.path().join(ark_usage::FILE_NAME)).unwrap();
    let saved: ark_usage::Document = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(saved.hours.last().unwrap().upload, 123);
}

#[tokio::test]
async fn encrypted_share_links_and_provider_snapshots_work_offline() {
    let (secret, public) = mahoro_crypto::age::gen_x25519_key_pair();
    let encrypted =
        mahoro_crypto::age::encrypt_bytes(b"trojan://example@192.0.2.51:443#fixture", &[public])
            .unwrap();
    let yaml = ark_subfetch::prepare(&encrypted, &secret, ark_subfetch::LIMIT).unwrap();
    let imported = mahoro_core::config::parse_and_validate(&yaml).unwrap();
    assert_eq!(imported.raw.rules.last().unwrap(), "MATCH,PROXY");
    assert_eq!(imported.raw.proxies.len(), 1);
    let home = temporary_home();
    let active = configured(
        br#"
proxy-providers:
  offline: {type: inline, payload: [{name: local, type: direct}]}
rules: ['MATCH,REJECT']
"#,
    );
    active.tunnel.initialize_providers().await;
    let providers = ark_providers::Hub::new();
    providers
        .reset(
            ark_providers::Identity {
                boot_id: "boot".into(),
                config_revision: 7,
                profile: "test".into(),
                home_dir: home.path().into(),
            },
            active.tunnel.clone(),
        )
        .await;
    let snapshot = providers.snapshot().unwrap();
    let item = snapshot
        .items
        .iter()
        .find(|item| item.name == "offline")
        .unwrap();
    assert_eq!(item.count, 1);
    assert!(!item.updatable);
    let manager = ark_geo::Manager::new(
        home.path(),
        "boot",
        ark_geo::Settings {
            auto_update: false,
            ..Default::default()
        },
        active.tunnel.clone(),
        active.raw.clone(),
    )
    .await
    .unwrap();
    let snapshot = manager.snapshot();
    for id in ark_geo::ResourceId::ALL {
        assert!(!snapshot.item(id).exists);
    }
    manager.close();
    manager.wait().await;
    providers.close().await;
    active.tunnel.shutdown_providers().await;
}
