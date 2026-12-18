use ark_config::dns::{self, DnsSettings};
use ark_config::general::{APPLY_FAILED, GeneralBaseline, INVALID};
use ark_config::{Authentication, CoreOverrides, GeneralSettings, Ports};
use mahoro_core::config::RawConfig;
use serde_json::{Value, json};

fn settings(fields: Value) -> GeneralSettings {
    let mut base = serde_json::to_value(GeneralSettings::initial()).unwrap();
    base.as_object_mut()
        .unwrap()
        .extend(fields.as_object().unwrap().clone());
    serde_json::from_value(base).unwrap()
}

#[test]
fn port_authentication_and_host_overrides_reach_mahoro_without_touching_unselected_fields() {
    let original = json!({
        "port":7891, "authentication":["old:value"], "skip-auth-prefixes":["192.0.2.0/24"],
        "hosts":{"One.test":"192.0.2.1", "other.test":"192.0.2.2"},
        "unified-delay":false, "tcp-concurrent":true, "global-ua":"original"
    });
    let mut doc = original.clone();
    GeneralSettings::initial()
        .apply(doc.as_object_mut().unwrap())
        .unwrap();
    for field in [
        "port",
        "authentication",
        "skip-auth-prefixes",
        "hosts",
        "tcp-concurrent",
        "global-ua",
    ] {
        assert_eq!(doc[field], original[field]);
    }
    assert_eq!(doc["unified-delay"], true);
    let mut s = settings(json!({
        "ports":{"mixed":7890, "socks":7893, "redir":7894, "tproxy":7895},
        "authentication":{"enabled":true,"username":"test","password":"a:b"},
        "hosts":{"one.test":["192.0.2.3","2001:db8::1"],"alias.test":["one.test"]},
        "logLevel":"warning", "userAgent":"custom", "coreOverrides":{"tcpConcurrent":false}
    }));
    s.apply(doc.as_object_mut().unwrap()).unwrap();
    assert_eq!(doc["hosts"].as_object().unwrap().len(), 3);
    assert_eq!(doc["hosts"]["other.test"], "192.0.2.2");
    assert_eq!(
        doc["hosts"]["one.test"],
        json!(["192.0.2.3", "2001:db8::1"])
    );
    let raw: RawConfig = serde_json::from_value(doc.clone()).unwrap();
    raw.validate_hosts(|_| panic!("invalid host")).unwrap();
    assert_eq!(
        [
            raw.mixed_port,
            raw.port,
            raw.socks_port,
            raw.redir_port,
            raw.tproxy_port
        ],
        [7890, 0, 7893, 7894, 7895]
    );
    assert!(raw.authentication == ["test:a:b"] && raw.skip_auth_prefixes.is_empty());
    assert!(!raw.tcp_concurrent && raw.unified_delay);
    assert_eq!(raw.global_ua, "custom");
    s.authentication = Some(Authentication::default());
    s.apply(doc.as_object_mut().unwrap()).unwrap();
    assert_eq!(doc["authentication"], json!([]));
}

#[test]
fn validation_rejects_collisions_loops_and_out_of_contract_values() {
    for fields in [
        json!({"revision":""}),
        json!({"revision":"界".repeat(33)}),
        json!({"userAgent":"ua\n"}),
        json!({"userAgents":["ua","ua"]}),
        json!({"userAgents":[""]}),
        json!({"userAgents":vec!["a";65]}),
        json!({"controllerSecret":"bad value"}),
        json!({"delayTimeout":4000}),
        json!({"logLevel":"trace"}),
        json!({"ports":{"mixed":0}}),
        json!({"ports":{"mixed":1023}}),
        json!({"ports":{"mixed":49152}}),
        json!({"ports":{"mixed":19090}}),
        json!({"ports":{"mixed":9090},"controllerSecret":"test"}),
        json!({"ports":{"mixed":7890,"http":7890}}),
        json!({"authentication":{"username":"a:b"}}),
        json!({"authentication":{"enabled":true,"username":"test"}}),
        json!({"coreOverrides":{"testUrl":""}}),
        json!({"coreOverrides":{"testUrl":"ftp://example.test"}}),
        json!({"coreOverrides":{"testUrl":"https://"}}),
        json!({"coreOverrides":{"geodataLoader":"fast"}}),
        json!({"hosts":{"a.test":["b.test"],"B.test":["A.test."]}}),
        json!({"hosts":{"a.test":["192.0.2.1"],"A.test":["192.0.2.2"]}}),
        json!({"hosts":{"a.test":["b.test","192.0.2.1"]}}),
        json!({"hosts":{"a.test":["fe80::1%eth0"]}}),
        json!({"hosts":{"a.test":["alias"]}}),
        json!({"hosts":{"a.test":[]}}),
        json!({"hosts":{"a..test":["192.0.2.1"]}}),
        json!({"hosts":{"a.+.test":["192.0.2.1"]}}),
    ] {
        assert_eq!(settings(fields).validate(), Err(INVALID));
    }
    for delay_timeout in [500, 1000, 2000, 3000, 5000, 8000, 10000] {
        let s = GeneralSettings {
            delay_timeout,
            ports: Some(Ports {
                mixed: 9090,
                http: 1024,
                socks: 49151,
                ..Ports::default()
            }),
            ..GeneralSettings::initial()
        };
        s.validate().unwrap();
    }
}

#[test]
fn live_changes_restore_original_profile_and_leave_the_baseline_intact() {
    let mut doc = json!({
        "global-ua":"original", "external-controller":"[::1]:9097", "secret":"profile",
        "tcp-concurrent":false, "unified-delay":false, "ipv6":true, "geodata-loader":"standard",
        "profile":{"store-fake-ip":true}, "hosts":{"profile.test":"192.0.2.1"},
        "dns":{"enable":true, "enhanced-mode":"fake-ip", "ipv6":true, "fake-ip-range6":"fd00::1/64",
            "respect-rules":true, "prefer-h3":true, "proxy-server-nameserver":["192.0.2.2"],
            "listen":"127.0.0.1:1053", "nameserver":["system://"]}
    });
    let overrides: DnsSettings = serde_json::from_value(
        json!({"revision":"r","entries":{"nameserver":["rcode://success"]}}),
    )
    .unwrap();
    let mut base = GeneralBaseline::capture(doc.as_object().unwrap(), &overrides, true).unwrap();
    assert!(!base.dns_already_has_system && base.store_fake_ip);
    dns::apply(
        doc.as_object_mut().unwrap(),
        &overrides,
        true,
        true,
        &Default::default(),
    )
    .unwrap();
    let mut raw: RawConfig = serde_json::from_value(doc).unwrap();
    base.finalize_dns(&raw.dns, true);
    let mut s = settings(json!({"userAgent":"custom", "appendSystemDns":true,
        "controllerFromProfile":true, "controllerSecret":"local",
        "hosts":{"profile.test":["192.0.2.2"],"extra.test":["192.0.2.3"]}}));
    s.core_overrides = Some(CoreOverrides {
        test_url: Some("https://example.test/204".into()),
        unified_delay: Some(false),
        tcp_concurrent: Some(true),
        ipv6: Some(false),
        geodata_loader: Some("memconservative".into()),
    });
    base.prepare_live(&mut raw, &s).unwrap();
    assert_eq!(base.panel(&s).port(), 9097);
    assert!(base.panel(&s).secret_from_profile);
    assert_eq!(raw.global_ua, "custom");
    assert!(
        !raw.ipv6 && raw.tcp_concurrent && !raw.unified_delay && raw.dns.fake_ip_range6.is_empty()
    );
    assert_eq!(raw.geodata_loader, "memconservative");
    assert_eq!(raw.dns.nameserver, ["rcode://success", "system://"]);
    assert!(raw.dns.prefer_h3 && raw.dns.respect_rules);
    assert_eq!(raw.dns.listen, "127.0.0.1:1053");
    assert!(raw.hosts.contains_key("extra.test"));
    let restored = GeneralSettings::initial();
    base.prepare_live(&mut raw, &restored).unwrap();
    assert_eq!(raw.global_ua, "original");
    assert!(raw.ipv6 && !raw.tcp_concurrent && raw.unified_delay);
    assert_eq!(raw.geodata_loader, "standard");
    assert_eq!(raw.dns.fake_ip_range6, "fd00::1/64");
    assert_eq!(raw.dns.nameserver, ["rcode://success"]);
    assert_eq!(
        base.merged_hosts(&restored).unwrap()["profile.test"],
        "192.0.2.1"
    );
    assert!(!raw.hosts.contains_key("extra.test"));
}

#[tokio::test]
async fn merged_aliases_resolve_through_the_real_tunnel_before_and_after_restore() {
    let doc = json!({
        "hosts":{"Alias.test":"target.test", "Target.test":"192.0.2.1"},
        "dns":{"enable":true, "use-system-hosts":false, "nameserver":["rcode://success"]},
        "rules":["MATCH,REJECT"]
    });
    let mut base =
        GeneralBaseline::capture(doc.as_object().unwrap(), &DnsSettings::initial(), true).unwrap();
    let mut raw: RawConfig = serde_json::from_value(doc).unwrap();
    base.finalize_dns(&raw.dns, false);
    for (next, expected) in [
        (
            settings(json!({"hosts":{"target.test":["192.0.2.2"]}})),
            "192.0.2.2",
        ),
        (GeneralSettings::initial(), "192.0.2.1"),
    ] {
        base.prepare_live(&mut raw, &next).unwrap();
        let tunnel = mahoro_core::tunnel::Tunnel::from_raw_config(&raw, None).unwrap();
        let answer = tunnel
            .resolver()
            .resolve_real_ip("alias.test")
            .await
            .unwrap();
        assert_eq!(answer.ips, [expected.parse::<std::net::IpAddr>().unwrap()]);
    }
}

#[test]
fn manual_system_is_never_removed_and_cross_source_host_cycle_is_transactional() {
    let doc = json!({"hosts":{"a.test":"b.test"},"dns":{"nameserver":["system://"]}});
    let mut base =
        GeneralBaseline::capture(doc.as_object().unwrap(), &DnsSettings::initial(), true).unwrap();
    let mut raw: RawConfig = serde_json::from_value(doc).unwrap();
    base.finalize_dns(&raw.dns, true);
    for append_system_dns in [false, true] {
        let s = GeneralSettings {
            append_system_dns,
            ..GeneralSettings::initial()
        };
        assert_eq!(base.live_dns(&s).unwrap().nameserver, ["system://"]);
    }
    let invalid = settings(json!({"hosts":{"b.test":["a.test"]}, "userAgent":"changed"}));
    let old = raw.global_ua.clone();
    assert_eq!(base.prepare_live(&mut raw, &invalid), Err(APPLY_FAILED));
    assert_eq!(raw.global_ua, old);
    assert!(!raw.hosts.contains_key("b.test"));
}
