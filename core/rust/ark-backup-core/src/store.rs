use serde::Serialize;
use serde_json::value::RawValue;
use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{self, Read};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};

use crate::archive::{archive_file_digest, scan_files};
use crate::error::{StoreError, StoreResult};

pub const STORE_MARKER: &str = ".backup-store";
pub const MAX_FILE: u64 = 64 << 20;

pub const REQUIRED_FILES: [&str; 7] = [
    "list.json",
    "scripts.json",
    "local-proxies.json",
    "icon-sets.json",
    "proxy-filters.json",
    "added-rules.json",
    "rule-sets.json",
];

pub const SETTING_FILES: [&str; 6] = [
    "dns-overrides.json",
    "general-settings.json",
    "geo-settings.json",
    "dashboard.json",
    "backup-settings.json",
    "portable-preferences.json",
];

pub type JsonObject = BTreeMap<String, Box<RawValue>>;

pub fn default_content(name: &str) -> &'static str {
    match name {
        "list.json" => r#"{"version":1,"current":"","profiles":[],"subscriptions":[]}"#,
        "scripts.json" => r#"{"version":1,"scripts":[],"bindings":[]}"#,
        "local-proxies.json" => r#"{"version":1,"revision":"default","proxies":[]}"#,
        "icon-sets.json" => r#"{"revision":"default","sets":[]}"#,
        "proxy-filters.json" => r#"{"revision":"default","presets":[]}"#,
        "added-rules.json" => r#"{"revision":"default","rules":[],"profiles":[]}"#,
        "rule-sets.json" => r#"{"revision":"default","items":[]}"#,
        _ => "",
    }
}

pub fn valid_id(s: &str) -> bool {
    let bytes = s.as_bytes();
    !bytes.is_empty()
        && bytes.len() <= 120
        && bytes[0] != b'.'
        && bytes
            .iter()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'))
}

pub fn revision() -> StoreResult<String> {
    let mut id = [0u8; 12];
    getrandom::fill(&mut id).map_err(|_| StoreError::Io)?;
    Ok(format!("b{}", hex::encode(id)))
}

pub fn generation(home: &Path) -> String {
    fs::read_to_string(home.join("profiles").join(STORE_MARKER)).unwrap_or_default()
}

pub fn in_store(home: &Path) -> bool {
    fs::metadata(home.join("profiles").join(STORE_MARKER)).is_ok()
}

pub fn data_path(home: &Path, name: &str) -> PathBuf {
    if in_store(home) {
        home.join("profiles").join(name)
    } else {
        home.join(name)
    }
}

pub fn create_dir_all_0700(path: &Path) -> StoreResult<()> {
    DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(path)
        .map_err(|e| StoreError::os("mkdir", e))
}

pub fn write_file_0600(path: &Path, data: &[u8]) -> StoreResult<()> {
    let mut file = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(path)
        .map_err(|e| StoreError::os("open", e))?;
    io::Write::write_all(&mut file, data).map_err(|e| StoreError::os("write", e))
}

pub fn snapshot(home: &Path, target: &Path, settings: bool) -> StoreResult<String> {
    let live = home.join("profiles");
    create_dir_all_0700(target)?;
    let migrated = in_store(home);
    for (i, &name) in REQUIRED_FILES.iter().enumerate() {
        let base = if !migrated && i >= REQUIRED_FILES.len() - 2 {
            home
        } else {
            &live
        };
        capture(&base.join(name), &target.join(name), default_content(name))?;
    }
    let profiles = read_object(target, "list.json")?;
    let ids = entities(&profiles, "profiles", "id")?;
    for item in &ids {
        let id = json_str(item, "id");
        for suffix in [".yaml", ".selected.json"] {
            let file_name = format!("{id}{suffix}");
            capture(&live.join(&file_name), &target.join(&file_name), "")?;
        }
        if fs::metadata(target.join(format!("{id}.yaml"))).is_err() {
            return Err(StoreError::Invalid);
        }
    }
    let subs = entities(&profiles, "subscriptions", "id")?;
    for item in &subs {
        let name = format!("{}.state.json", json_str(item, "id"));
        capture(&live.join(&name), &target.join(&name), "")?;
    }
    let catalog = read_object(target, "rule-sets.json")?;
    let rules = entities(&catalog, "items", "id")?;
    let rule_home = if migrated { &live } else { home };
    for item in &rules {
        let name = rule_source(item)?;
        capture(&rule_home.join(&name), &target.join(&name), "")?;
        if fs::metadata(target.join(&name)).is_err() {
            return Err(StoreError::Invalid);
        }
    }
    if settings {
        for &name in &SETTING_FILES {
            capture(&data_path(home, name), &target.join(name), "")?;
        }
    }
    revision()
}

pub fn capture(src: &Path, dst: &Path, fallback: &str) -> StoreResult<()> {
    let meta = match fs::symlink_metadata(src) {
        Ok(m) => m,
        Err(err) if err.kind() == io::ErrorKind::NotFound => {
            if fallback.is_empty() {
                return Ok(());
            }
            return write_file_0600(dst, fallback.as_bytes());
        }
        Err(err) => return Err(StoreError::os("lstat", err)),
    };
    if !meta.file_type().is_file() {
        return Err(StoreError::Invalid);
    }
    if meta.len() >= MAX_FILE {
        return Err(StoreError::Limit);
    }
    if let Some(parent) = dst.parent() {
        create_dir_all_0700(parent)?;
    }
    if fs::hard_link(src, dst).is_ok() {
        return Ok(());
    }
    // 沙箱拒绝硬链接时在写锁下复制，保持清单与内容一致。
    let mut input = File::open(src).map_err(|e| StoreError::os("open", e))?;
    let mut out = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(dst)
        .map_err(|e| StoreError::os("open", e))?;
    let n = io::copy(&mut (&mut input).take(MAX_FILE), &mut out)
        .map_err(|e| StoreError::os("write", e))?;
    if n >= MAX_FILE {
        return Err(StoreError::Limit);
    }
    Ok(())
}

#[derive(Debug, Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RestoreResult {
    pub current: String,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub removed_names: Vec<String>,
    pub changes: bool,
    pub removed: usize,
    pub profiles: usize,
    pub revision: String,
    pub settings: bool,
}

#[derive(Clone, Copy)]
struct Collection {
    file: &'static str,
    key: &'static str,
    id: &'static str,
    label: &'static str,
}

const COLLECTIONS: [Collection; 10] = [
    Collection {
        file: "list.json",
        key: "profiles",
        id: "id",
        label: "name",
    },
    Collection {
        file: "list.json",
        key: "subscriptions",
        id: "id",
        label: "",
    },
    Collection {
        file: "scripts.json",
        key: "scripts",
        id: "id",
        label: "name",
    },
    Collection {
        file: "scripts.json",
        key: "bindings",
        id: "profile",
        label: "",
    },
    Collection {
        file: "local-proxies.json",
        key: "proxies",
        id: "id",
        label: "name",
    },
    Collection {
        file: "icon-sets.json",
        key: "sets",
        id: "id",
        label: "name",
    },
    Collection {
        file: "proxy-filters.json",
        key: "presets",
        id: "id",
        label: "label",
    },
    Collection {
        file: "added-rules.json",
        key: "rules",
        id: "id",
        label: "",
    },
    Collection {
        file: "added-rules.json",
        key: "profiles",
        id: "profile",
        label: "",
    },
    Collection {
        file: "rule-sets.json",
        key: "items",
        id: "id",
        label: "name",
    },
];

pub fn read_object(root: &Path, file: &str) -> StoreResult<JsonObject> {
    let input = File::open(root.join(file)).map_err(|e| StoreError::os("open", e))?;
    let limit: u64 = match file {
        "scripts.json" | "icon-sets.json" => 16 << 20,
        "rule-sets.json" | "added-rules.json" | "dns-overrides.json" | "general-settings.json" => {
            128 << 10
        }
        _ => 4 << 20,
    };
    let mut data = Vec::new();
    input
        .take(limit + 1)
        .read_to_end(&mut data)
        .map_err(|e| StoreError::os("read", e))?;
    if data.len() as u64 > limit {
        return Err(StoreError::Limit);
    }
    serde_json::from_slice::<JsonObject>(&data).map_err(|_| StoreError::Invalid)
}

pub fn json_str(value: &JsonObject, field: &str) -> String {
    value
        .get(field)
        .and_then(|raw| serde_json::from_str::<String>(raw.get()).ok())
        .unwrap_or_default()
}

pub fn json_assign<T: Serialize>(value: &mut JsonObject, field: &str, v: &T) -> StoreResult<()> {
    let raw = serde_json::value::to_raw_value(v).map_err(|_| StoreError::Invalid)?;
    value.insert(field.to_string(), raw);
    Ok(())
}

fn entities(value: &JsonObject, field: &str, id: &str) -> StoreResult<Vec<JsonObject>> {
    let raw = value.get(field);
    if field == "profiles"
        && id == "profile"
        && raw.map(|r| r.get().trim()).unwrap_or("").is_empty()
    {
        return Ok(Vec::new());
    }
    let Some(raw) = raw else {
        return Err(StoreError::Invalid);
    };
    let out: Vec<JsonObject> = serde_json::from_str(raw.get()).map_err(|_| StoreError::Invalid)?;
    let mut seen = BTreeSet::new();
    for item in &out {
        let key = json_str(item, id);
        if !valid_id(&key) || !seen.insert(key) {
            return Err(StoreError::Invalid);
        }
    }
    Ok(out)
}

fn rule_source(item: &JsonObject) -> StoreResult<PathBuf> {
    let id = json_str(item, "id");
    let content = json_str(item, "content");
    if !valid_id(&id) || !valid_id(&content) {
        return Err(StoreError::Invalid);
    }
    Ok(Path::new("rule-sets").join(format!("{id}.{content}.source")))
}

pub fn write_object(root: &Path, file: &str, value: &JsonObject) -> StoreResult<()> {
    let data = serde_json::to_vec(value).map_err(|_| StoreError::Invalid)?;
    if data.len() as u64 >= MAX_FILE {
        return Err(StoreError::Limit);
    }
    write_file_0600(&root.join(file), &data)
}

type BusinessRecords = BTreeMap<String, JsonObject>;

fn read_business(root: &Path) -> StoreResult<BusinessRecords> {
    let mut out = BusinessRecords::new();
    for &name in &REQUIRED_FILES {
        let value = read_object(root, name)?;
        if matches!(name, "list.json" | "scripts.json" | "local-proxies.json")
            && value.get("version").map(|v| v.get().trim()) != Some("1")
        {
            return Err(StoreError::Version);
        }
        out.insert(name.to_string(), value);
    }
    Ok(out)
}

fn plan_inputs(
    previous: &Path,
    imported: &Path,
) -> StoreResult<(BusinessRecords, BusinessRecords, bool)> {
    let local = read_business(previous)?;
    let incoming = read_business(imported)?;
    let mut business = false;
    for c in COLLECTIONS {
        let items = entities(
            incoming.get(c.file).ok_or(StoreError::Invalid)?,
            c.key,
            c.id,
        )?;
        business = business || !items.is_empty();
    }
    check_references(imported, &incoming)?;
    Ok((local, incoming, business))
}

pub fn plan(
    previous: &Path,
    imported: &Path,
    target: &Path,
    all: bool,
    replace: bool,
) -> StoreResult<RestoreResult> {
    let (mut local, incoming, business) = plan_inputs(previous, imported)?;
    create_dir_all_0700(target)?;
    let rev = revision()?;
    let mut result = RestoreResult {
        changes: business,
        revision: rev,
        ..RestoreResult::default()
    };
    for c in COLLECTIONS {
        let before = entities(local.get(c.file).ok_or(StoreError::Invalid)?, c.key, c.id)?;
        if !business {
            continue;
        }
        let mut after = entities(
            incoming.get(c.file).ok_or(StoreError::Invalid)?,
            c.key,
            c.id,
        )?;
        for item in &mut after {
            if c.file == "list.json" && c.key == "profiles" {
                json_assign(item, "contentRevision", &result.revision)?;
            }
            if item.contains_key("revision") {
                json_assign(item, "revision", &result.revision)?;
            }
        }
        let kept_ids = if replace && !c.label.is_empty() {
            id_set(&after, c.id)
        } else {
            BTreeSet::new()
        };
        let removed_candidates: Vec<String> = if replace && !c.label.is_empty() {
            before
                .iter()
                .filter_map(|item| {
                    let label = json_str(item, c.label);
                    if !label.is_empty() && !kept_ids.contains(&json_str(item, c.id)) {
                        Some(label)
                    } else {
                        None
                    }
                })
                .collect()
        } else {
            Vec::new()
        };
        let (items, removed) = merge(before, after, c, replace)?;
        let limit = collection_limit(c);
        if limit > 0 && items.len() > limit {
            return Err(StoreError::Limit);
        }
        result.removed += removed;
        if replace && !c.label.is_empty() && removed > 0 {
            for label in removed_candidates {
                if result.removed_names.len() >= 12 {
                    break;
                }
                result.removed_names.push(label);
            }
        }
        if let Some(doc) = local.get_mut(c.file) {
            json_assign(doc, c.key, &items)?;
        }
    }
    write_plan(
        previous,
        imported,
        target,
        all,
        business,
        &mut local,
        &incoming,
        &mut result,
    )?;
    Ok(result)
}

fn collection_limit(c: Collection) -> usize {
    match c.file {
        "rule-sets.json" => 100,
        "local-proxies.json" => 5000,
        "proxy-filters.json" => 500,
        "added-rules.json" => 500,
        _ => 0,
    }
}

fn merge(
    local: Vec<JsonObject>,
    incoming: Vec<JsonObject>,
    c: Collection,
    replace: bool,
) -> StoreResult<(Vec<JsonObject>, usize)> {
    let mut out = Vec::with_capacity(local.len() + incoming.len());
    let mut present = BTreeSet::new();
    for item in incoming {
        present.insert(json_str(&item, c.id));
        out.push(item);
    }
    let mut removed = 0usize;
    for item in local {
        if !present.contains(&json_str(&item, c.id)) {
            if replace {
                removed += 1;
            } else {
                out.push(item);
            }
        }
    }
    if !c.label.is_empty() {
        deduplicate_labels(&mut out, c.label)?;
    }
    Ok((out, removed))
}

fn deduplicate_labels(items: &mut [JsonObject], label: &str) -> StoreResult<()> {
    let mut seen = BTreeSet::new();
    for item in items {
        let base = json_str(item, label);
        if base.is_empty() {
            continue;
        }
        let mut name = base.clone();
        let mut n = 1usize;
        while seen.contains(&name) {
            let suffix = format!("({n})");
            let max_chars = 64usize.saturating_sub(suffix.len());
            let prefix: String = base.chars().take(max_chars).collect();
            name = format!("{prefix}{suffix}");
            n += 1;
        }
        if name != base {
            json_assign(item, label, &name)?;
        }
        seen.insert(name);
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn write_plan(
    previous: &Path,
    imported: &Path,
    target: &Path,
    all: bool,
    business: bool,
    local: &mut BTreeMap<String, JsonObject>,
    incoming: &BTreeMap<String, JsonObject>,
    result: &mut RestoreResult,
) -> StoreResult<()> {
    let list_doc = local.get("list.json").ok_or(StoreError::Invalid)?;
    let profiles = entities(list_doc, "profiles", "id")?;
    let mut current = json_str(list_doc, "current");
    if all && business {
        current = json_str(
            incoming.get("list.json").ok_or(StoreError::Invalid)?,
            "current",
        );
    }
    if current.is_empty() || !contains_id(&profiles, &current) {
        current = profiles
            .first()
            .map(|item| json_str(item, "id"))
            .unwrap_or_default();
    }
    result.current = current.clone();
    result.profiles = profiles.len();
    if business && let Some(list_mut) = local.get_mut("list.json") {
        json_assign(list_mut, "current", &current)?;
    }
    for &name in &REQUIRED_FILES {
        if let Some(doc) = local.get_mut(name) {
            if business && (doc.contains_key("revision") || name == "list.json") {
                json_assign(doc, "revision", &result.revision)?;
            }
            write_object(target, name, doc)?;
        }
    }
    stage_blobs(previous, imported, target, business, local, incoming)?;
    for &name in &SETTING_FILES {
        let mut from = previous;
        if all {
            match fs::metadata(imported.join(name)) {
                Ok(_) => {
                    from = imported;
                    result.settings = true;
                }
                Err(err) if err.kind() == io::ErrorKind::NotFound => {
                    if name != "backup-settings.json" && name != "portable-preferences.json" {
                        continue;
                    }
                }
                Err(err) => return Err(StoreError::os("stat", err)),
            }
        }
        if from == imported {
            let mut document = read_object(from, name)?;
            match name {
                "dashboard.json" => {
                    document.remove("legacyPreferences");
                }
                "portable-preferences.json" => {
                    json_assign(&mut document, "revision", &result.revision)?;
                }
                _ => {
                    if document.contains_key("revision") {
                        json_assign(&mut document, "revision", &result.revision)?;
                    }
                }
            }
            write_object(target, name, &document)?;
        } else {
            capture(&from.join(name), &target.join(name), "")?;
        }
    }
    check_references(target, local)
}

fn stage_blobs(
    previous: &Path,
    imported: &Path,
    target: &Path,
    business: bool,
    local: &BTreeMap<String, JsonObject>,
    incoming: &BTreeMap<String, JsonObject>,
) -> StoreResult<()> {
    let groups: [(&str, &str, Option<&[&str]>); 3] = [
        ("list.json", "profiles", Some(&[".yaml", ".selected.json"])),
        ("list.json", "subscriptions", Some(&[".state.json"])),
        ("rule-sets.json", "items", None),
    ];
    for (file, key, suffixes) in groups {
        let items = entities(local.get(file).ok_or(StoreError::Invalid)?, key, "id")?;
        let other = entities(incoming.get(file).ok_or(StoreError::Invalid)?, key, "id")?;
        let in_ids = id_set(&other, "id");
        for item in &items {
            let id = json_str(item, "id");
            let from = if business && in_ids.contains(&id) {
                imported
            } else {
                previous
            };
            match suffixes {
                None => {
                    let name = rule_source(item)?;
                    capture(&from.join(&name), &target.join(&name), "")?;
                }
                Some(list) => {
                    for suffix in list {
                        let name = format!("{id}{suffix}");
                        capture(&from.join(&name), &target.join(&name), "")?;
                    }
                }
            }
        }
    }
    Ok(())
}

fn contains_id(items: &[JsonObject], id: &str) -> bool {
    items.iter().any(|item| json_str(item, "id") == id)
}

fn id_set(items: &[JsonObject], field: &str) -> BTreeSet<String> {
    items.iter().map(|item| json_str(item, field)).collect()
}

fn check_references(root: &Path, records: &BTreeMap<String, JsonObject>) -> StoreResult<()> {
    let list = records.get("list.json").ok_or(StoreError::Invalid)?;
    let profiles = entities(list, "profiles", "id")?;
    let profile_ids = id_set(&profiles, "id");
    let subs = entities(list, "subscriptions", "id")?;
    let sub_ids = id_set(&subs, "id");
    let current = json_str(list, "current");
    if !current.is_empty() && !profile_ids.contains(&current) {
        return Err(StoreError::Invalid);
    }
    for item in &profiles {
        let sub = json_str(item, "subscription");
        let name_ok = item
            .get("name")
            .and_then(|v| serde_json::from_str::<String>(v.get()).ok())
            .is_some();
        let edited_ok = item
            .get("nameEdited")
            .and_then(|v| serde_json::from_str::<bool>(v.get()).ok())
            .is_some();
        let sub_ok = item
            .get("subscription")
            .and_then(|v| serde_json::from_str::<String>(v.get()).ok())
            .is_some();
        if (!sub.is_empty() && !sub_ids.contains(&sub)) || !name_ok || !edited_ok || !sub_ok {
            return Err(StoreError::Invalid);
        }
        let id = json_str(item, "id");
        if fs::metadata(root.join(format!("{id}.yaml"))).is_err() {
            return Err(StoreError::Invalid);
        }
        match fs::read(root.join(format!("{id}.selected.json"))) {
            Ok(data) => {
                if serde_json::from_slice::<BTreeMap<String, String>>(&data).is_err() {
                    return Err(StoreError::Invalid);
                }
            }
            Err(err) if err.kind() == io::ErrorKind::NotFound => {}
            Err(err) => return Err(StoreError::os("open", err)),
        }
    }
    let rules = entities(
        records.get("rule-sets.json").ok_or(StoreError::Invalid)?,
        "items",
        "id",
    )?;
    let rule_ids = id_set(&rules, "id");
    let mut rule_urls = BTreeSet::new();
    for item in &rules {
        let name = rule_source(item)?;
        let url = json_str(item, "url");
        if !url.is_empty() && !rule_urls.insert(url) {
            return Err(StoreError::Invalid);
        }
        if fs::metadata(root.join(&name)).is_err() {
            return Err(StoreError::Invalid);
        }
    }
    let rule_sets = records.get("added-rules.json").ok_or(StoreError::Invalid)?;
    let mut items = entities(rule_sets, "rules", "id")?;
    let attachments = entities(rule_sets, "profiles", "profile")?;
    for attachment in &attachments {
        if !profile_ids.contains(&json_str(attachment, "profile")) {
            return Err(StoreError::Invalid);
        }
        let mut attached = entities(attachment, "rules", "id")?;
        items.append(&mut attached);
    }
    for rule in &items {
        if json_str(rule, "kind") == "RULE-SET" && !rule_ids.contains(&json_str(rule, "payload")) {
            return Err(StoreError::Invalid);
        }
    }
    let bindings = entities(
        records.get("scripts.json").ok_or(StoreError::Invalid)?,
        "bindings",
        "profile",
    )?;
    for item in &bindings {
        if !profile_ids.contains(&json_str(item, "profile")) {
            return Err(StoreError::Invalid);
        }
    }
    Ok(())
}

fn unchanged(previous: &Path, fresh: &Path) -> StoreResult<bool> {
    let before = scan_files(previous)?;
    let after = scan_files(fresh)?;
    if before != after {
        return Ok(false);
    }
    for name in &before {
        let a = fs::metadata(previous.join(name)).map_err(|e| StoreError::os("stat", e))?;
        let b = fs::metadata(fresh.join(name)).map_err(|e| StoreError::os("stat", e))?;
        if a.dev() == b.dev() && a.ino() == b.ino() {
            continue;
        }
        if a.len() != b.len() {
            return Ok(false);
        }
        let before_hash = archive_file_digest(previous, name)?;
        let after_hash = archive_file_digest(fresh, name)?;
        if before_hash != after_hash {
            return Ok(false);
        }
    }
    Ok(true)
}

pub fn prepare_commit(home: &Path, previous: &Path, fresh: &Path) -> StoreResult<()> {
    let _ = snapshot(home, fresh, true)?;
    if !unchanged(previous, fresh)? {
        return Err(StoreError::Changed);
    }
    Ok(())
}

pub fn seal(target: &Path, rev: &str) -> StoreResult<()> {
    if !valid_id(rev) {
        return Err(StoreError::Invalid);
    }
    write_file_0600(&target.join(STORE_MARKER), rev.as_bytes())?;
    sync_tree(target)
}

fn sync_tree(root: &Path) -> StoreResult<()> {
    sync_entry(root)?;
    let mut entries: Vec<PathBuf> = fs::read_dir(root)
        .map_err(|e| StoreError::os("open", e))?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| StoreError::os("read", e))?
        .into_iter()
        .map(|entry| entry.path())
        .collect();
    entries.sort();
    for path in entries {
        let meta = fs::symlink_metadata(&path).map_err(|e| StoreError::os("lstat", e))?;
        if meta.is_dir() {
            sync_tree(&path)?;
        } else {
            sync_entry(&path)?;
        }
    }
    Ok(())
}

fn sync_entry(path: &Path) -> StoreResult<()> {
    let file = File::open(path).map_err(|e| StoreError::os("open", e))?;
    file.sync_all().map_err(|e| StoreError::os("sync", e))
}
