use super::*;
use mahoro_rules::geodata::router::DomainMatcher;
use mahoro_rules::mrs::{RuleBehavior, RuleFormat, convert_to_mrs};
use std::fs;
use std::os::unix::fs::symlink;

const CONFIG: &str = r#"
find-process-mode: 'off'
proxy-providers:
  shared: {type: file, path: nodes}
  fixed: {type: inline, payload: [{name: inline, type: direct}]}
rule-providers:
  shared: {type: file, path: rules, behavior: domain, format: yaml}
  fixed: {type: inline, behavior: domain, payload: [inline.test]}
  __arkclash_ruleset_internal: {type: inline, behavior: domain, payload: [internal.test]}
proxy-groups:
  - {name: group, type: select, use: [shared, fixed], proxies: [DIRECT]}
rules: ['RULE-SET,shared,group', 'MATCH,DIRECT']
"#;

#[tokio::test]
async fn live_replacements_distinguish_same_name_and_preserve_last_good_files() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    fs::write(home.join("nodes"), ONE).unwrap();
    let original = "payload:\n  - old.test\n  - other.test\n";
    fs::write(home.join("rules"), original).unwrap();
    let tunnel = build(home, CONFIG);
    tunnel.initialize_providers().await;
    let hub = Hub::new();
    assert_eq!(hub.snapshot().unwrap_err(), Error::Unavailable);
    assert!(matches!(hub.events(), Err(Error::Unavailable)));
    hub.reset(identity(home, 1), tunnel.clone()).await;
    let initial = hub.snapshot().unwrap();
    assert_eq!(initial.profile, "profile-1");
    assert_eq!(
        initial
            .items
            .iter()
            .map(|item| (item.kind, item.name.as_str(), item.count))
            .collect::<Vec<_>>(),
        [
            (Kind::Proxy, "fixed", 1),
            (Kind::Proxy, "shared", 1),
            (Kind::Rule, "fixed", 1),
            (Kind::Rule, "shared", 2),
        ]
    );
    for item in &initial.items {
        assert!(!item.updatable);
        assert_eq!(item.replaceable, item.name == "shared");
        assert!(item.updated_at > 0);
        assert!(item.subscription_info.is_none());
    }
    assert_eq!(initial.items[3].behavior, "domain");
    assert_eq!(initial.items[3].format, "yaml");
    let cancel = CancellationToken::new();
    assert_eq!(
        hub.update(update(Kind::Proxy, "shared"), &cancel)
            .await
            .unwrap_err(),
        Error::NotUpdatable
    );
    let work = home.join("profile-work");
    fs::create_dir(&work).unwrap();
    let temp = work.join("candidate");
    for (name, error) in [
        ("fixed", Error::NotReplaceable),
        ("__arkclash_ruleset_internal", Error::NotFound),
    ] {
        assert_eq!(
            hub.replace(replace(Kind::Rule, name, &temp), &cancel)
                .await
                .unwrap_err(),
            error
        );
    }
    let mut slow = Box::pin(hub.events().unwrap());
    fs::write(&temp, "not: a-list\n").unwrap();
    let import = |kind| hub.replace(replace(kind, "shared", &temp), &cancel);
    assert_eq!(
        import(Kind::Proxy).await.unwrap_err(),
        Error::InvalidContent
    );
    assert_eq!(fs::read_to_string(home.join("nodes")).unwrap(), ONE);
    fs::write(&temp, TWO).unwrap();
    let changed = import(Kind::Proxy).await.unwrap();
    assert_eq!(changed.items[1].count, 2);
    assert_eq!(changed.items[1].outcome, Outcome::Updated);
    let first = tunnel.proxy_providers()["shared"].snapshot().proxies[0].id();
    assert_eq!(
        import(Kind::Proxy).await.unwrap().items[1].outcome,
        Outcome::Unchanged
    );
    assert_eq!(
        first,
        tunnel.proxy_providers()["shared"].snapshot().proxies[0].id()
    );
    assert_eq!(fs::read_to_string(home.join("nodes")).unwrap(), TWO);
    let rules = &tunnel.rule_providers()["shared"];
    for bad in ["bad\ntext\n", "payload:\n  - valid.test\n  - bad/domain\n"] {
        fs::write(&temp, bad).unwrap();
        assert_eq!(import(Kind::Rule).await.unwrap_err(), Error::InvalidContent);
        assert!(rules.apply_domain("old.test"));
        assert_eq!(fs::read_to_string(home.join("rules")).unwrap(), original);
    }
    let fresh = "payload:\n  - replaced.test\n";
    fs::write(&temp, fresh).unwrap();
    let done = import(Kind::Rule).await.unwrap();
    assert!(rules.apply_domain("replaced.test"));
    assert!(!rules.apply_domain("old.test"));
    assert_eq!(fs::read_to_string(home.join("rules")).unwrap(), fresh);
    assert_eq!(done.items[3].count, 1);
    assert_eq!(done.items[3].error, "");
    let latest = frame(&mut slow).await;
    assert_eq!(latest["items"][3]["outcome"], "updated");
    assert!(latest["revision"].as_u64().unwrap() >= done.revision);
    assert_eq!(initial.items[3].count, 2);
    hub.close().await;
    assert!(slow.next().await.is_none());
    tunnel.shutdown_providers().await;
}

#[tokio::test]
async fn rejects_non_regular_outside_symlink_and_large_candidates_before_commit() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let work = home.join("profile-work");
    fs::create_dir(&work).unwrap();
    let outside = home.join("outside");
    fs::write(&outside, ONE).unwrap();
    symlink(&outside, work.join("link")).unwrap();
    symlink(home, home.join("profiles")).unwrap();
    fs::create_dir(work.join("directory")).unwrap();
    fs::write(work.join("empty"), "").unwrap();
    fs::File::create(work.join("large"))
        .unwrap()
        .set_len(16 * 1024 * 1024 + 1)
        .unwrap();
    let tunnel = build(
        home,
        "proxy-providers:\n  shared: {type: file, path: nodes}\n",
    );
    let hub = Hub::new();
    hub.reset(identity(home, 1), tunnel).await;
    for (path, expected) in [
        (outside, Error::InvalidRequest),
        (work.join("../outside"), Error::InvalidRequest),
        (work.join("link"), Error::InvalidRequest),
        (home.join("profiles/outside"), Error::InvalidRequest),
        (work.join("directory"), Error::InvalidRequest),
        (work.join("empty"), Error::InvalidContent),
        (work.join("large"), Error::InvalidContent),
        (work.join("missing"), Error::Io),
    ] {
        let request = replace(Kind::Proxy, "shared", &path);
        let error = hub
            .replace(request, &CancellationToken::new())
            .await
            .unwrap_err();
        assert_eq!(error, expected);
        assert!(!home.join("nodes").exists());
    }
    hub.close().await;
}

#[tokio::test]
async fn binary_rule_replacement_requires_the_right_behavior_and_writable_destination() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let tunnel = build(
        home,
        "rule-providers:\n  set: {type: file, path: target, format: mrs, behavior: domain, payload: [old.test]}\n",
    );
    let rules = &tunnel.rule_providers()["set"];
    let hub = Hub::new();
    hub.reset(identity(home, 1), tunnel.clone()).await;
    fs::create_dir(home.join("profiles")).unwrap();
    let path = home.join("profiles/list.mrs");
    let cancel = CancellationToken::new();
    let apply = || hub.replace(replace(Kind::Rule, "set", &path), &cancel);
    let mut bytes = Vec::new();
    convert_to_mrs(
        b"192.0.2.0/24\n",
        RuleBehavior::IpCidr,
        RuleFormat::Text,
        &mut bytes,
    )
    .unwrap();
    fs::write(&path, &bytes).unwrap();
    assert_eq!(apply().await.unwrap_err(), Error::InvalidContent);
    assert!(rules.apply_domain("old.test"));
    bytes.clear();
    convert_to_mrs(
        b"new.test\n",
        RuleBehavior::Domain,
        RuleFormat::Text,
        &mut bytes,
    )
    .unwrap();
    fs::write(&path, &bytes).unwrap();
    fs::create_dir(home.join("target")).unwrap();
    assert_eq!(apply().await.unwrap_err(), Error::InvalidContent);
    assert!(rules.apply_domain("old.test"));
    fs::remove_dir(home.join("target")).unwrap();
    let result = apply().await.unwrap();
    assert_eq!(result.items[0].outcome, Outcome::Updated);
    assert!(rules.apply_domain("new.test"));
    assert!(!rules.apply_domain("old.test"));
    assert_eq!(fs::read(home.join("target")).unwrap(), bytes);
    hub.close().await;
}
