#![cfg(not(target_env = "ohos"))]
#![forbid(unsafe_code)]

use std::fs;

use ark_backup_core::store::STORE_MARKER;
use ark_geo::{
    Error, JSON_LIMIT, ResourceId, SettingsRequest, UpdateRequest, read_metadata, read_settings,
    resource_path, valid_url,
};
use serde_json::json;

#[test]
fn settings_follow_the_store_and_reject_malformed_json_without_leaking_the_source() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let defaults = read_settings(home).unwrap();
    assert!(defaults.auto_update);
    assert_eq!(defaults.interval_hours, 24);
    assert_eq!(defaults.revision, "default");
    let mut settings = defaults.clone();
    settings.auto_update = false;
    settings.urls.asn = "https://fixture.invalid/db?token=private".into();
    let legacy = home.join("geo-settings.json");
    fs::write(&legacy, serde_json::to_vec(&settings).unwrap()).unwrap();
    assert_eq!(read_settings(home).unwrap(), settings);
    assert!(!format!("{settings:?}").contains("private"));
    let store = home.join("profiles");
    fs::create_dir(&store).unwrap();
    fs::write(store.join(STORE_MARKER), b"generation").unwrap();
    assert_eq!(read_settings(home).unwrap(), defaults);
    let saved = store.join("geo-settings.json");
    let valid = serde_json::to_value(settings).unwrap();
    for (field, bad) in [
        ("version", json!(2)),
        ("revision", json!("")),
        ("autoUpdate", json!(null)),
        ("intervalHours", json!(0)),
        ("intervalHours", json!(-1)),
        ("intervalHours", json!(8761)),
        ("extra", json!(true)),
        ("urls", json!({"mmdb":"http://fixture.invalid/"})),
    ] {
        let mut value = valid.clone();
        value[field] = bad;
        fs::write(&saved, serde_json::to_vec(&value).unwrap()).unwrap();
        assert_eq!(read_settings(home), Err(Error::InvalidSettings));
    }
    let mut extra = valid.clone();
    extra["urls"]["unknown"] = json!(1);
    for data in [
        extra.to_string(),
        format!("{valid} {{}}"),
        format!("{}{valid}", " ".repeat(JSON_LIMIT)),
        "null".to_owned(),
    ] {
        fs::write(&saved, data).unwrap();
        assert_eq!(read_settings(home), Err(Error::InvalidSettings));
    }
    let mut unsafe_url = valid;
    unsafe_url["urls"]["asn"] = json!("https://user:password@fixture.invalid/db?token=private");
    fs::write(saved, unsafe_url.to_string()).unwrap();
    assert_eq!(
        read_settings(home).unwrap_err().to_string(),
        "geo_invalid_url"
    );
}

#[test]
fn urls_and_requests_reject_ambiguous_targets() {
    for good in [
        "https://fixture.invalid/file",
        "HTTP://[::1]:8080/a",
        "https://例子.测试/a?x=%zz#ok%20frag",
        "https://[fe80::1%25eth0]/",
        "http://fixture.invalid:999999/",
    ] {
        assert!(valid_url(good));
    }
    for bad in [
        "",
        "ftp://fixture.invalid/",
        "https://@fixture.invalid/",
        "https://a:b@fixture.invalid/",
        "http:///missing",
        "http:fixture.invalid",
        "http://a b/",
        "http://host\\path",
        "https://example.invalid/%xx",
        "http://host/#%zz",
        "https://ex%61mple.invalid/",
        "https://foo:bar/",
        "http:?://%",
    ] {
        assert!(!valid_url(bad));
    }
    assert!(!valid_url(&format!(
        "http://fixture.invalid/{}",
        "x".repeat(2049)
    )));
    for body in [
        r#"{"expectedBootId":"x","ids":["other"]}"#,
        r#"{"expectedBootId":"x","ids":["mmdb"],"path":"/other"}"#,
        r#"{"expectedBootId":"x","ids":["mmdb"]} {}"#,
    ] {
        assert!(serde_json::from_str::<UpdateRequest>(body).is_err());
    }
    assert!(
        serde_json::from_str::<SettingsRequest>(r#"{"expectedBootId":"boot","revision":null}"#)
            .is_err()
    );
}

#[test]
fn metadata_is_strict_and_legacy_aliases_match_the_active_database() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let meta = home.join("geo-asn.json");
    let legacy = json!({"version":1,"managed":true,"lastAttemptAt":1234});
    fs::write(&meta, legacy.to_string()).unwrap();
    let parsed = read_metadata(home, ResourceId::Asn).unwrap();
    assert_eq!(serde_json::to_value(parsed).unwrap(), legacy);
    for (key, bad) in [
        ("extra", json!(false)),
        ("lastAttemptAt", json!(-1)),
        ("lastUpdatedAt", json!(null)),
        ("etag", json!("z".repeat(513))),
        ("etagUrl", json!("x".repeat(2049))),
        ("sha256", json!("short")),
    ] {
        let mut body = legacy.clone();
        body[key] = bad;
        fs::write(&meta, body.to_string()).unwrap();
        assert!(matches!(
            read_metadata(home, ResourceId::Asn),
            Err(Error::InvalidMetadata)
        ));
    }
    for name in [
        "geoip.metadb",
        "geoip.db",
        "Country.mmdb",
        "gEoSiTe.DaT",
        "aSn.MmDb",
        "gEOiP.DAT",
    ] {
        fs::write(home.join(name), b"old").unwrap();
    }
    for (id, expected) in
        ResourceId::ALL
            .into_iter()
            .zip(["Country.mmdb", "aSn.MmDb", "gEOiP.DAT", "gEoSiTe.DaT"])
    {
        assert_eq!(resource_path(home, id).unwrap(), home.join(expected));
    }
    fs::remove_file(home.join("Country.mmdb")).unwrap();
    fs::create_dir(home.join("Country.mmdb")).unwrap();
    assert_eq!(
        resource_path(home, ResourceId::Mmdb).unwrap(),
        home.join("geoip.db")
    );
    #[cfg(unix)]
    {
        fs::remove_file(home.join("gEOiP.DAT")).unwrap();
        std::os::unix::fs::symlink(&meta, home.join("GeoIP.dat")).unwrap();
        assert_eq!(resource_path(home, ResourceId::GeoIp), Err(Error::Io));
    }
}
