use std::ffi::{CStr, CString};
use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;

use ark_backup_core::archive::{pack, unpack};
use ark_backup_core::dav::{DavSettings, dav, digest_md5, workspace_archive};
use ark_backup_core::error::StoreError;
use ark_backup_core::exchange::commit;
use ark_backup_core::store::{
    JsonObject, in_store, json_assign, json_str, plan, prepare_commit, read_object, seal, snapshot,
    write_object,
};
use arkstore_impl::{ArkStoreFree, ArkStoreRun, run_json};
use serde_json::{Value, json};
use tempfile::TempDir;
use tiny_http::{Header, Response as HttpResponse, Server, StatusCode};
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipArchive, ZipWriter};

fn place(root: &Path, name: &str, data: &str) {
    let target = root.join(name);
    if let Some(parent) = target.parent() {
        fs::create_dir_all(parent).unwrap();
    }
    fs::write(target, data).unwrap();
}

fn fixture(current: &str, names: &[&str]) -> TempDir {
    let home = TempDir::new().unwrap();
    let dir = home.path().join("profiles");
    fs::create_dir(&dir).unwrap();
    let mut profiles = Vec::new();
    for &name in names {
        profiles.push(json!({
            "id": name,
            "name": name,
            "nameEdited": true,
            "subscription": ""
        }));
        place(&dir, &format!("{name}.yaml"), "proxies: []\n");
        place(
            &dir,
            &format!("{name}.selected.json"),
            r#"{"Group":"DIRECT"}"#,
        );
    }
    let mut list = JsonObject::new();
    json_assign(&mut list, "version", &1).unwrap();
    json_assign(&mut list, "current", &current).unwrap();
    json_assign(&mut list, "profiles", &profiles).unwrap();
    json_assign(&mut list, "subscriptions", &Vec::<Value>::new()).unwrap();
    write_object(&dir, "list.json", &list).unwrap();
    place(
        home.path(),
        "dns-overrides.json",
        r#"{"revision":"source","entries":{}}"#,
    );
    place(home.path(), "runtime.json", "exclude");
    home
}

fn take_snapshot(root: &Path, work: &Path, name: &str) -> PathBuf {
    let target = work.join(name);
    snapshot(root, &target, true).unwrap();
    target
}

#[test]
fn archive_manifest_contract_matches_shared_contracts_json() {
    #[derive(serde::Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Contracts {
        backup_manifest: Box<serde_json::value::RawValue>,
    }
    let contracts_path =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../internal/testdata/contracts.json");
    let raw = fs::read_to_string(contracts_path).unwrap();
    let contracts: Contracts = serde_json::from_str(&raw).unwrap();
    let want: String = contracts
        .backup_manifest
        .get()
        .chars()
        .filter(|c| !c.is_whitespace())
        .collect();

    let input = TempDir::new().unwrap();
    place(input.path(), "fixture.yaml", "proxies: []\n");
    let work = TempDir::new().unwrap();
    let target = work.path().join("fixture.zip");
    pack(input.path(), &target, "9007199254740993").unwrap();

    let mut archive = ZipArchive::new(File::open(&target).unwrap()).unwrap();
    let mut manifest = archive.by_name("manifest.json").unwrap();
    let mut actual = String::new();
    manifest.read_to_string(&mut actual).unwrap();

    assert_eq!(actual, want);
}

#[test]
fn archive_restore_matrix() {
    struct Case {
        all: bool,
        replace: bool,
        current: &'static str,
        dns: &'static str,
        profiles: usize,
        remove: usize,
    }
    let cases = [
        Case {
            all: false,
            replace: false,
            current: "local",
            dns: "local",
            profiles: 3,
            remove: 0,
        },
        Case {
            all: false,
            replace: true,
            current: "new",
            dns: "local",
            profiles: 2,
            remove: 1,
        },
        Case {
            all: true,
            replace: false,
            current: "new",
            dns: "archive",
            profiles: 3,
            remove: 0,
        },
        Case {
            all: true,
            replace: true,
            current: "new",
            dns: "archive",
            profiles: 2,
            remove: 1,
        },
    ];

    for tc in cases {
        let work = TempDir::new().unwrap();
        let local = fixture("local", &["local", "same"]);
        let source = fixture("new", &["new", "same"]);
        place(
            &source.path().join("profiles"),
            "same.yaml",
            "proxies: []\nrules: []\n",
        );
        place(
            local.path(),
            "dns-overrides.json",
            r#"{"revision":"local"}"#,
        );
        place(
            source.path(),
            "dns-overrides.json",
            r#"{"revision":"archive"}"#,
        );
        place(
            local.path(),
            "backup-settings.json",
            r#"{"policy":"replace"}"#,
        );

        let archive = work.path().join("test.zip");
        let src_snap = take_snapshot(source.path(), work.path(), "source");
        pack(&src_snap, &archive, "fixture").unwrap();

        let imported = work.path().join("import");
        unpack(&archive, &imported).unwrap();
        assert!(!imported.join("runtime.json").exists());

        let previous = take_snapshot(local.path(), work.path(), "previous");
        let target = work.path().join("target");
        let res = plan(&previous, &imported, &target, tc.all, tc.replace).unwrap();
        assert_eq!(res.current, tc.current);
        assert_eq!(res.profiles, tc.profiles);
        assert_eq!(res.removed, tc.remove);

        let settings = read_object(&target, "dns-overrides.json").unwrap();
        let expected_rev = if tc.all {
            res.revision.as_str()
        } else {
            tc.dns
        };
        assert_eq!(json_str(&settings, "revision"), expected_rev);
        assert!(target.join("backup-settings.json").exists());
        let staged = fs::read_to_string(target.join("same.yaml")).unwrap();
        assert!(staged.contains("rules:"));

        prepare_commit(local.path(), &previous, &work.path().join("fresh")).unwrap();
        seal(&target, &res.revision).unwrap();

        if cfg!(target_os = "linux") {
            commit(local.path(), &target).unwrap();
            let list = read_object(&local.path().join("profiles"), "list.json").unwrap();
            assert_eq!(json_str(&list, "current"), tc.current);
            assert!(in_store(local.path()));
        } else {
            assert!(matches!(commit(local.path(), &target), Err(StoreError::Io)));
        }
    }
}

#[test]
fn empty_archive_and_conflict_detection() {
    let work = TempDir::new().unwrap();
    let local = fixture("local", &["local"]);
    let previous = take_snapshot(local.path(), work.path(), "previous");
    let empty_home = fixture("", &[]);
    let empty = take_snapshot(empty_home.path(), work.path(), "empty");
    let target = work.path().join("target");

    let res = plan(&previous, &empty, &target, false, true).unwrap();
    assert!(!res.changes);
    assert_eq!(res.removed, 0);
    assert_eq!(res.current, "local");

    let updated = local.path().join("replacement");
    place(local.path(), "replacement", "proxies: []\nrules: []\n");
    fs::rename(&updated, local.path().join("profiles/local.yaml")).unwrap();

    let err = prepare_commit(local.path(), &previous, &work.path().join("fresh")).unwrap_err();
    assert!(matches!(err, StoreError::Changed));
}
fn write_raw_duplicate_zip(path: &Path, name: &str) {
    // 构造包含两条同名条目的合法原始 ZIP，验证 unpack 拒绝重复文件名。
    let name_bytes = name.as_bytes();
    let data = b"data";
    let crc: u32 = 0x1652212b; // CRC-32("data")
    let mut buf = Vec::new();
    let mut offsets = Vec::new();
    for _ in 0..2 {
        offsets.push(buf.len() as u32);
        buf.extend_from_slice(b"PK\x03\x04");
        buf.extend_from_slice(&20u16.to_le_bytes());
        buf.extend_from_slice(&0u16.to_le_bytes());
        buf.extend_from_slice(&0u16.to_le_bytes());
        buf.extend_from_slice(&0u16.to_le_bytes());
        buf.extend_from_slice(&0u16.to_le_bytes());
        buf.extend_from_slice(&crc.to_le_bytes());
        buf.extend_from_slice(&(data.len() as u32).to_le_bytes());
        buf.extend_from_slice(&(data.len() as u32).to_le_bytes());
        buf.extend_from_slice(&(name_bytes.len() as u16).to_le_bytes());
        buf.extend_from_slice(&0u16.to_le_bytes());
        buf.extend_from_slice(name_bytes);
        buf.extend_from_slice(data);
    }
    let cd_start = buf.len() as u32;
    for offset in offsets {
        buf.extend_from_slice(b"PK\x01\x02");
        buf.extend_from_slice(&0x0314u16.to_le_bytes());
        buf.extend_from_slice(&20u16.to_le_bytes());
        buf.extend_from_slice(&0u16.to_le_bytes());
        buf.extend_from_slice(&0u16.to_le_bytes());
        buf.extend_from_slice(&0u16.to_le_bytes());
        buf.extend_from_slice(&0u16.to_le_bytes());
        buf.extend_from_slice(&crc.to_le_bytes());
        buf.extend_from_slice(&(data.len() as u32).to_le_bytes());
        buf.extend_from_slice(&(data.len() as u32).to_le_bytes());
        buf.extend_from_slice(&(name_bytes.len() as u16).to_le_bytes());
        buf.extend_from_slice(&0u16.to_le_bytes());
        buf.extend_from_slice(&0u16.to_le_bytes());
        buf.extend_from_slice(&0u16.to_le_bytes());
        buf.extend_from_slice(&0u16.to_le_bytes());
        buf.extend_from_slice(&(0o100600u32 << 16).to_le_bytes());
        buf.extend_from_slice(&offset.to_le_bytes());
        buf.extend_from_slice(name_bytes);
    }
    let cd_size = buf.len() as u32 - cd_start;
    buf.extend_from_slice(b"PK\x05\x06");
    buf.extend_from_slice(&0u16.to_le_bytes());
    buf.extend_from_slice(&0u16.to_le_bytes());
    buf.extend_from_slice(&2u16.to_le_bytes());
    buf.extend_from_slice(&2u16.to_le_bytes());
    buf.extend_from_slice(&cd_size.to_le_bytes());
    buf.extend_from_slice(&cd_start.to_le_bytes());
    buf.extend_from_slice(&0u16.to_le_bytes());
    fs::write(path, buf).unwrap();
}

#[test]
fn reject_unsafe_zip() {
    for name in [
        "../escape.yaml",
        "/tmp/escape.yaml",
        "list.json",
        "alias.yaml",
    ] {
        let dir = TempDir::new().unwrap();
        let bad = dir.path().join("bad.zip");
        if name == "list.json" {
            write_raw_duplicate_zip(&bad, name);
        } else {
            let file = File::create(&bad).unwrap();
            let mut writer = ZipWriter::new(file);
            let mut opts =
                SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
            if name == "alias.yaml" {
                opts = opts.unix_permissions(0o120777);
            }
            writer.start_file(name, opts).unwrap();
            writer.write_all(b"data").unwrap();
            writer.finish().unwrap();
        }

        let err = unpack(&bad, &dir.path().join("target")).unwrap_err();
        assert!(matches!(err, StoreError::Invalid), "{name}: got {err:?}");
    }
}

#[test]
fn pack_sanitizes_dashboard_and_subscription_state() {
    let input = TempDir::new().unwrap();
    place(
        input.path(),
        "dashboard.json",
        r#"{"legacyPreferences":true,"cards":["traffic"]}"#,
    );
    place(
        input.path(),
        "sub1.state.json",
        r#"{"error":"boom","failedAt":123,"failures":5,"updatedAt":999}"#,
    );
    let work = TempDir::new().unwrap();
    let archive_path = work.path().join("sanitized.zip");
    pack(input.path(), &archive_path, "rev1").unwrap();

    let mut archive = ZipArchive::new(File::open(&archive_path).unwrap()).unwrap();
    let mut dash = String::new();
    archive
        .by_name("dashboard.json")
        .unwrap()
        .read_to_string(&mut dash)
        .unwrap();
    let dash_val: Value = serde_json::from_str(&dash).unwrap();
    assert!(dash_val.get("legacyPreferences").is_none());
    assert_eq!(dash_val["cards"], json!(["traffic"]));

    let mut state = String::new();
    archive
        .by_name("sub1.state.json")
        .unwrap()
        .read_to_string(&mut state)
        .unwrap();
    let state_val: Value = serde_json::from_str(&state).unwrap();
    assert!(state_val.get("error").is_none());
    assert!(state_val.get("failedAt").is_none());
    assert_eq!(state_val["failures"], json!(0));
    assert_eq!(state_val["updatedAt"], json!(999));
}

#[test]
fn dav_protocol_digest_redirect_and_partial_206() {
    assert_eq!(digest_md5(""), "d41d8cd98f00b204e9800998ecf8427e");
    assert_eq!(digest_md5("abc"), "900150983cd24fb0d6963f7d28e17f72");

    let work = TempDir::new().unwrap();
    let source = work.path().join("source.zip");
    let download = work.path().join("target.zip");
    fs::write(&source, b"archive").unwrap();

    let other_server = Server::http("127.0.0.1:0").unwrap();
    let other_addr = format!("http://{}", other_server.server_addr().to_ip().unwrap());
    let other_ok = Arc::new(AtomicBool::new(true));
    let other_ok_bg = Arc::clone(&other_ok);
    let other_thread = thread::spawn(move || {
        if let Ok(mut req) = other_server.recv() {
            let has_auth = req.headers().iter().any(|h| h.field.equiv("Authorization"));
            let ct = req
                .headers()
                .iter()
                .find(|h| h.field.equiv("Content-Type"))
                .map(|h| h.value.as_str().to_string())
                .unwrap_or_default();
            let method = req.method().as_str().to_string();
            let mut body = Vec::new();
            let _ = req.as_reader().read_to_end(&mut body);
            if method != "PUT" || has_auth || body != b"archive" || ct != "application/octet-stream"
            {
                other_ok_bg.store(false, Ordering::SeqCst);
            }
            let _ = req.respond(HttpResponse::empty(StatusCode(201)));
        }
    });

    let main_server = Server::http("127.0.0.1:0").unwrap();
    let main_addr = format!("http://{}", main_server.server_addr().to_ip().unwrap());
    let other_url = format!("{other_addr}/archive");
    let main_ok = Arc::new(AtomicBool::new(true));
    let main_ok_bg = Arc::clone(&main_ok);
    let main_thread = thread::spawn(move || {
        // 预期收到 6 次请求：OPTIONS(401) -> OPTIONS(Digest 204) -> MKCOL(405) -> PUT(303) -> GET(206 完整) -> GET(206 不完整)
        for _ in 0..6 {
            let Ok(req) = main_server.recv() else {
                break;
            };
            let method = req.method().as_str().to_string();
            let url = req.url().to_string();
            let auth = req
                .headers()
                .iter()
                .find(|h| h.field.equiv("Authorization"))
                .map(|h| h.value.as_str().to_string())
                .unwrap_or_default();
            match method.as_str() {
                "OPTIONS" => {
                    if !auth.starts_with("Digest ") {
                        let resp = HttpResponse::empty(StatusCode(401)).with_header(
                            Header::from_bytes(
                                &b"WWW-Authenticate"[..],
                                &b"Digest realm=\"backup\", nonce=\"test\", qop=\"auth\", algorithm=MD5"[..],
                            )
                            .unwrap(),
                        );
                        let _ = req.respond(resp);
                    } else {
                        if !auth.contains(r#"uri="/dav%20root""#) {
                            main_ok_bg.store(false, Ordering::SeqCst);
                        }
                        let _ = req.respond(HttpResponse::empty(StatusCode(204)));
                    }
                }
                "MKCOL" => {
                    let _ = req.respond(HttpResponse::empty(StatusCode(405)));
                }
                "PUT" => {
                    if url != "/dav%20root/ArkClash/my%20file.zip" {
                        main_ok_bg.store(false, Ordering::SeqCst);
                    }
                    let resp = HttpResponse::empty(StatusCode(303)).with_header(
                        Header::from_bytes(&b"Location"[..], other_url.as_bytes()).unwrap(),
                    );
                    let _ = req.respond(resp);
                }
                "GET" => {
                    let range = if url.ends_with("partial.zip") {
                        "bytes 1-6/7"
                    } else {
                        "bytes 0-6/7"
                    };
                    let resp = HttpResponse::from_data(b"archive".to_vec())
                        .with_status_code(StatusCode(206))
                        .with_header(
                            Header::from_bytes(&b"Content-Range"[..], range.as_bytes()).unwrap(),
                        );
                    let _ = req.respond(resp);
                }
                _ => {
                    let _ = req.respond(HttpResponse::empty(StatusCode(500)));
                }
            }
        }
    });

    let mut settings = DavSettings {
        address: format!("{main_addr}/dav%20root"),
        username: "test".to_string(),
        password: "pw".to_string(),
        file_name: "my file.zip".to_string(),
    };
    dav(&settings, "probe", Path::new("")).unwrap();
    dav(&settings, "upload", &source).unwrap();
    dav(&settings, "download", &download).unwrap();
    assert_eq!(fs::read(&download).unwrap(), b"archive");

    settings.file_name = "partial.zip".to_string();
    let err = dav(&settings, "download", &work.path().join("partial.zip")).unwrap_err();
    assert!(matches!(err, StoreError::DavResponse));

    other_thread.join().unwrap();
    main_thread.join().unwrap();
    assert!(other_ok.load(Ordering::SeqCst));
    assert!(main_ok.load(Ordering::SeqCst));
}

#[test]
fn c_abi_round_trip_and_workspace_validation() {
    assert!(matches!(
        workspace_archive("/tmp", "bad-id"),
        Err(StoreError::Io)
    ));
    assert!(matches!(
        workspace_archive("/tmp", "../backup-1"),
        Err(StoreError::Io)
    ));
    assert_eq!(
        workspace_archive("/tmp/home", "backup-123").unwrap(),
        PathBuf::from("/tmp/home/backup-123/archive.zip")
    );

    let home = fixture("local", &["local"]);
    let req = json!({
        "action": "snapshot",
        "home": home.path().to_str().unwrap(),
        "work": "backup-cabi-1",
        "all": true
    })
    .to_string();

    let c_req = CString::new(req).unwrap();
    // SAFETY: c_req 是有效 C 字符串，返回值通过 ArkStoreFree 释放。
    let raw_ptr = unsafe { ArkStoreRun(c_req.as_ptr()) };
    assert!(!raw_ptr.is_null());
    // SAFETY: 非空返回值在下面释放前为有效的 C 字符串。
    let resp_str = unsafe { CStr::from_ptr(raw_ptr) }
        .to_str()
        .unwrap()
        .to_string();
    // SAFETY: 内容已复制，只释放本次调用的返回值一次。
    unsafe { ArkStoreFree(raw_ptr) };

    let resp: Value = serde_json::from_str(&resp_str).unwrap();
    assert!(resp.get("error").is_none(), "unexpected error: {resp}");
    let rev = resp["revision"].as_str().unwrap();
    assert!(rev.starts_with('b') && rev.len() == 25);

    let pack_resp: Value = serde_json::from_str(&run_json(
        &json!({
            "action": "pack",
            "home": home.path().to_str().unwrap(),
            "work": "backup-cabi-1",
            "revision": rev
        })
        .to_string(),
    ))
    .unwrap();
    assert!(pack_resp.get("error").is_none());
    assert!(home.path().join("backup-cabi-1/archive.zip").exists());

    // SAFETY: ArkStoreRun 显式接受空指针并返回错误信封。
    let null_ptr = unsafe { ArkStoreRun(std::ptr::null()) };
    assert!(!null_ptr.is_null());
    // SAFETY: 错误信封的所有权和成功结果一致，读取期间未释放。
    let null_resp = unsafe { CStr::from_ptr(null_ptr) }
        .to_str()
        .unwrap()
        .to_string();
    // SAFETY: 该结果只在此处释放一次。
    unsafe { ArkStoreFree(null_ptr) };
    assert_eq!(null_resp, r#"{"error":"backup_invalid"}"#);
    // SAFETY: ArkStoreFree 明确接受空指针。
    unsafe { ArkStoreFree(std::ptr::null_mut()) };
}

#[test]
fn reject_bad_version_and_tampered_sha256() {
    let work = TempDir::new().unwrap();
    let src = fixture("p1", &["p1"]);
    let snap = take_snapshot(src.path(), work.path(), "snap");
    let good_zip = work.path().join("good.zip");
    pack(&snap, &good_zip, "rev").unwrap();

    // 1. formatVersion != 1 -> ErrVersion
    let bad_ver_zip = work.path().join("bad-ver.zip");
    {
        let mut reader = ZipArchive::new(File::open(&good_zip).unwrap()).unwrap();
        let mut writer = ZipWriter::new(File::create(&bad_ver_zip).unwrap());
        let opts = SimpleFileOptions::default()
            .compression_method(CompressionMethod::Stored)
            .unix_permissions(0o600);
        for i in 0..reader.len() {
            let mut entry = reader.by_index(i).unwrap();
            let mut data = Vec::new();
            entry.read_to_end(&mut data).unwrap();
            if entry.name() == "manifest.json" {
                let mut v: Value = serde_json::from_slice(&data).unwrap();
                v["formatVersion"] = json!(2);
                data = serde_json::to_vec(&v).unwrap();
            }
            writer.start_file(entry.name(), opts).unwrap();
            writer.write_all(&data).unwrap();
        }
        writer.finish().unwrap();
    }
    assert!(matches!(
        unpack(&bad_ver_zip, &work.path().join("out-ver")),
        Err(StoreError::Version)
    ));

    // 2. 篡改文件内容使 SHA-256 不匹配 -> ErrInvalid
    let bad_hash_zip = work.path().join("bad-hash.zip");
    {
        let mut reader = ZipArchive::new(File::open(&good_zip).unwrap()).unwrap();
        let mut writer = ZipWriter::new(File::create(&bad_hash_zip).unwrap());
        let opts = SimpleFileOptions::default()
            .compression_method(CompressionMethod::Stored)
            .unix_permissions(0o600);
        for i in 0..reader.len() {
            let mut entry = reader.by_index(i).unwrap();
            let mut data = Vec::new();
            entry.read_to_end(&mut data).unwrap();
            if entry.name() == "p1.yaml" {
                data = b"proxies: [1]\n".to_vec(); // 与原长度不同或篡改字节
                if data.len() != 12 {
                    data = b"proxies: []!".to_vec();
                }
            }
            writer.start_file(entry.name(), opts).unwrap();
            writer.write_all(&data).unwrap();
        }
        writer.finish().unwrap();
    }
    assert!(matches!(
        unpack(&bad_hash_zip, &work.path().join("out-hash")),
        Err(StoreError::Invalid)
    ));
}

#[test]
fn label_deduplication_and_rule_set_references() {
    let work = TempDir::new().unwrap();
    let local = fixture("a", &["a"]);
    let incoming = fixture("b", &["b"]);
    // 让两边配置拥有相同 64 字符中文名，验证按 Unicode 标量截断并追加 (1)
    let long_name = "中".repeat(64);
    for (home, id) in [(&local, "a"), (&incoming, "b")] {
        let dir = home.path().join("profiles");
        let mut list = read_object(&dir, "list.json").unwrap();
        json_assign(
            &mut list,
            "profiles",
            &vec![json!({
                "id": id,
                "name": long_name,
                "nameEdited": true,
                "subscription": ""
            })],
        )
        .unwrap();
        write_object(&dir, "list.json", &list).unwrap();
    }
    // incoming 带一个合法 rule-set 与对应的 RULE-SET 附加规则
    place(
        incoming.path(),
        "rule-sets/rs1.c1.source",
        "DOMAIN,example.test\n",
    );
    place(
        incoming.path(),
        "rule-sets.json",
        r#"{"revision":"r1","items":[{"id":"rs1","name":"Rule1","content":"c1","url":"https://example.test/rs1"}]}"#,
    );
    place(
        incoming.path(),
        "added-rules.json",
        r#"{"revision":"r1","rules":[{"id":"ar1","kind":"RULE-SET","payload":"rs1"}],"profiles":[{"profile":"b","rules":[]}]}"#,
    );

    let prev = take_snapshot(local.path(), work.path(), "prev");
    let imp = take_snapshot(incoming.path(), work.path(), "imp");
    let next = work.path().join("next");
    let res = plan(&prev, &imp, &next, false, false).unwrap();
    assert_eq!(res.profiles, 2);
    assert!(next.join("rule-sets/rs1.c1.source").exists());

    let merged_list = read_object(&next, "list.json").unwrap();
    let profiles: Vec<Value> = serde_json::from_str(merged_list["profiles"].get()).unwrap();
    let names: Vec<&str> = profiles
        .iter()
        .map(|p| p["name"].as_str().unwrap())
        .collect();
    assert_eq!(names[0], long_name);
    assert_eq!(names[1], format!("{}(1)", "中".repeat(61)));
    assert_eq!(names[1].chars().count(), 64);
}
