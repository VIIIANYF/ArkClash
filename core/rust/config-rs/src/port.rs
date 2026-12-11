//! The Rust port of `internal/config/`.

#![forbid(unsafe_code)]

use std::borrow::Cow;
use std::fs::{self, File};
use std::io::{self, Read};
use std::net::Ipv6Addr;

use serde_json::{Map, Value, json};

const PROFILES_DIR: &str = "profiles";
const PROFILE_WORK_DIR: &str = "profile-work";
const STORE_MARKER: &str = ".backup-store";

const PROFILE_LIST_LIMIT: usize = 8 << 20;
const SCRIPT_STORE_LIMIT: usize = 16 << 20;

const ERR_INVALID_PROFILE_PATH: &str = "invalid_profile_path";
const ERR_SETTINGS_INVALID: &str = "profile_settings_invalid";
const ERR_SETTINGS_IO: &str = "profile_settings_io";
const ERR_PREVIEW_NOT_FOUND: &str = "not_found";
const ERR_SCRIPT_STORE: &str = "script_store";
const ERR_SCRIPT_MISSING: &str = "script_missing";

// --- POSIX 词法路径（精确对齐 Go `path/filepath`）---

fn clean_segments(path: &str) -> (bool, Vec<&str>) {
    let rooted = path.starts_with('/');
    let mut stack: Vec<&str> = Vec::new();
    for seg in path.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." {
            if stack.last().is_some_and(|&top| top != "..") {
                stack.pop();
            } else if !rooted {
                stack.push("..");
            }
        } else {
            stack.push(seg);
        }
    }
    (rooted, stack)
}

fn join_segments(rooted: bool, segs: &[&str]) -> Cow<'static, str> {
    if rooted {
        if segs.is_empty() {
            return Cow::Borrowed("/");
        }
        let cap: usize = segs.iter().map(|s| s.len() + 1).sum();
        let mut out = String::with_capacity(cap);
        for seg in segs {
            out.push('/');
            out.push_str(seg);
        }
        Cow::Owned(out)
    } else if segs.is_empty() {
        Cow::Borrowed(".")
    } else {
        let cap: usize = segs.iter().map(|s| s.len()).sum::<usize>() + segs.len() - 1;
        let mut out = String::with_capacity(cap);
        for (i, seg) in segs.iter().enumerate() {
            if i > 0 {
                out.push('/');
            }
            out.push_str(seg);
        }
        Cow::Owned(out)
    }
}

fn posix_clean(path: &str) -> Cow<'static, str> {
    if path.is_empty() {
        return Cow::Borrowed(".");
    }
    let (rooted, stack) = clean_segments(path);
    join_segments(rooted, &stack)
}

fn posix_dir_of_clean(path: &str) -> Cow<'static, str> {
    if path.is_empty() {
        return Cow::Borrowed(".");
    }
    let (rooted, stack) = clean_segments(path);
    let parent_len = stack.len().saturating_sub(1);
    join_segments(rooted, &stack[..parent_len])
}

fn posix_join(elems: &[&str]) -> String {
    let Some(first) = elems.iter().position(|e| !e.is_empty()) else {
        return String::new();
    };
    posix_clean(&elems[first..].join("/")).into_owned()
}

fn backup_data_path(home: &str, name: &str) -> String {
    let marker = posix_join(&[home, PROFILES_DIR, STORE_MARKER]);
    if fs::metadata(marker).is_ok() {
        posix_join(&[home, PROFILES_DIR, name])
    } else {
        posix_join(&[home, name])
    }
}

// --- Go `net/url.Parse` 中 `scheme == "system"` 的判定 ---

#[inline]
fn is_hex(b: u8) -> bool {
    b.is_ascii_hexdigit()
}

#[inline]
fn unhex(b: u8) -> u8 {
    match b {
        b'0'..=b'9' => b - b'0',
        b'a'..=b'f' => b - b'a' + 10,
        b'A'..=b'F' => b - b'A' + 10,
        _ => 0,
    }
}

#[inline]
fn should_escape_host(c: u8) -> bool {
    !(c.is_ascii_alphanumeric()
        || matches!(
            c,
            b'!' | b'$'
                | b'&'
                | b'\''
                | b'('
                | b')'
                | b'*'
                | b'+'
                | b','
                | b';'
                | b'='
                | b':'
                | b'['
                | b']'
                | b'<'
                | b'>'
                | b'"'
                | b'-'
                | b'_'
                | b'.'
                | b'~'
        ))
}

fn valid_percent_escapes(bytes: &[u8]) -> bool {
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            if i + 2 >= bytes.len() || !is_hex(bytes[i + 1]) || !is_hex(bytes[i + 2]) {
                return false;
            }
            i += 3;
        } else {
            i += 1;
        }
    }
    true
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum HostEscapeMode {
    Host,
    Zone,
}

fn unescape_host_bytes(bytes: &[u8], mode: HostEscapeMode) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        let b = bytes[i];
        if b == b'%' {
            if i + 2 >= bytes.len() || !is_hex(bytes[i + 1]) || !is_hex(bytes[i + 2]) {
                return None;
            }
            let hi = unhex(bytes[i + 1]);
            let lo = unhex(bytes[i + 2]);
            let val = (hi << 4) | lo;
            match mode {
                HostEscapeMode::Host => {
                    if hi < 8 && &bytes[i..i + 3] != b"%25" {
                        return None;
                    }
                }
                HostEscapeMode::Zone => {
                    if &bytes[i..i + 3] != b"%25" && val != b' ' && should_escape_host(val) {
                        return None;
                    }
                }
            }
            out.push(val);
            i += 3;
        } else {
            if b < 0x80 && should_escape_host(b) {
                return None;
            }
            out.push(b);
            i += 1;
        }
    }
    Some(out)
}

#[inline]
fn valid_optional_port(colon_port: &[u8]) -> bool {
    colon_port.is_empty()
        || (colon_port[0] == b':' && colon_port[1..].iter().all(u8::is_ascii_digit))
}

fn valid_userinfo(bytes: &[u8]) -> bool {
    let allowed = bytes.iter().all(|&b| {
        b.is_ascii_alphanumeric()
            || matches!(
                b,
                b'-' | b'.'
                    | b'_'
                    | b':'
                    | b'~'
                    | b'!'
                    | b'$'
                    | b'&'
                    | b'\''
                    | b'('
                    | b')'
                    | b'*'
                    | b'+'
                    | b','
                    | b';'
                    | b'='
                    | b'%'
                    | b'@'
            )
    });
    allowed && valid_percent_escapes(bytes)
}

fn valid_non_http_host(host: &[u8]) -> bool {
    if let Some(open_idx) = host.iter().rposition(|&b| b == b'[') {
        if open_idx > 0 {
            return false;
        }
        let Some(close_idx) = host.iter().rposition(|&b| b == b']') else {
            return false;
        };
        let colon_port = &host[close_idx + 1..];
        if !valid_optional_port(colon_port)
            || unescape_host_bytes(colon_port, HostEscapeMode::Host).is_none()
        {
            return false;
        }
        let inner = &host[1..close_idx];
        let unescaped = if let Some(zone_idx) = inner.windows(3).position(|w| w == b"%25") {
            let Some(mut host_part) = unescape_host_bytes(&inner[..zone_idx], HostEscapeMode::Host)
            else {
                return false;
            };
            let Some(zone_part) = unescape_host_bytes(&inner[zone_idx..], HostEscapeMode::Zone)
            else {
                return false;
            };
            host_part.extend_from_slice(&zone_part);
            host_part
        } else {
            let Some(host_part) = unescape_host_bytes(inner, HostEscapeMode::Host) else {
                return false;
            };
            host_part
        };
        let (ip_bytes, has_valid_zone) = match unescaped.iter().position(|&b| b == b'%') {
            Some(idx) => (&unescaped[..idx], idx + 1 < unescaped.len()),
            None => (unescaped.as_slice(), true),
        };
        has_valid_zone
            && std::str::from_utf8(ip_bytes)
                .ok()
                .and_then(|s| s.parse::<Ipv6Addr>().ok())
                .is_some()
    } else {
        if let Some(last_colon) = host.iter().rposition(|&b| b == b':')
            && !valid_optional_port(&host[last_colon..])
        {
            return false;
        }
        unescape_host_bytes(host, HostEscapeMode::Host).is_some()
    }
}

fn is_system_scheme_url(raw: &str) -> bool {
    let bytes = raw.as_bytes();
    let (u, frag) = match bytes.iter().position(|&b| b == b'#') {
        Some(idx) => (&bytes[..idx], &bytes[idx + 1..]),
        None => (bytes, &[][..]),
    };
    // Go `parse(u, false)` 仅对 `#` 之前的 `u` 执行 `stringContainsCTLByte`。
    if u.iter().any(|&b| b < b' ' || b == 0x7f) {
        return false;
    }
    let Some(colon_idx) = u.iter().position(|&b| b == b':') else {
        return false;
    };
    if !u[..colon_idx].eq_ignore_ascii_case(b"system") {
        return false;
    }
    let after_scheme = &u[colon_idx + 1..];
    let rest = match after_scheme.iter().position(|&b| b == b'?') {
        Some(idx) => &after_scheme[..idx],
        None => after_scheme,
    };
    if rest.starts_with(b"//") {
        let after_slashes = &rest[2..];
        let (authority, path) = match after_slashes.iter().position(|&b| b == b'/') {
            Some(idx) => (&after_slashes[..idx], &after_slashes[idx..]),
            None => (after_slashes, &[][..]),
        };
        let host = match authority.iter().rposition(|&b| b == b'@') {
            Some(at_idx) => {
                if !valid_userinfo(&authority[..at_idx]) {
                    return false;
                }
                &authority[at_idx + 1..]
            }
            None => authority,
        };
        if !valid_non_http_host(host) || !valid_percent_escapes(path) {
            return false;
        }
    } else if rest.starts_with(b"/") && !valid_percent_escapes(rest) {
        return false;
    }
    frag.is_empty() || valid_percent_escapes(frag)
}

// --- `dlclark/regexp2` (.NET 语法) 兼容校验 ---

fn is_true_brace_quantifier(after_open_brace: &[u8]) -> bool {
    let mut i = 0;
    while i < after_open_brace.len() && after_open_brace[i].is_ascii_digit() {
        i += 1;
    }
    if i == 0 || i >= after_open_brace.len() {
        return false;
    }
    if after_open_brace[i] == b'}' {
        return true;
    }
    if after_open_brace[i] != b',' {
        return false;
    }
    i += 1;
    while i < after_open_brace.len() && after_open_brace[i].is_ascii_digit() {
        i += 1;
    }
    i < after_open_brace.len() && after_open_brace[i] == b'}'
}

// `.NET` / `dlclark/regexp2` 在字符类外把不构成 `{n}` / `{n,}` / `{n,m}` 的 `{` 视为普通字面量。
fn normalize_regexp2_pattern(part: &str) -> Cow<'_, str> {
    if !part.contains('{') {
        return Cow::Borrowed(part);
    }
    let bytes = part.as_bytes();
    let mut out = String::with_capacity(part.len() + 8);
    let mut chars = part.char_indices().peekable();
    let mut in_class = false;
    let mut class_start_offset: Option<usize> = None;

    while let Some((idx, ch)) = chars.next() {
        if ch == '\\' {
            out.push('\\');
            if let Some((_, escaped)) = chars.next() {
                out.push(escaped);
                if !in_class
                    && matches!(escaped, 'p' | 'P' | 'x' | 'u' | 'k')
                    && chars.peek().is_some_and(|&(_, next)| next == '{')
                    && let Some((_, brace)) = chars.next()
                {
                    out.push(brace);
                }
            }
            continue;
        }
        if in_class {
            out.push(ch);
            if ch == ']' {
                let allow_literal_close = match class_start_offset {
                    Some(start) => {
                        idx == start + 1
                            || (idx == start + 2 && bytes.get(start + 1) == Some(&b'^'))
                    }
                    None => false,
                };
                if !allow_literal_close {
                    in_class = false;
                    class_start_offset = None;
                }
            }
        } else if ch == '[' {
            in_class = true;
            class_start_offset = Some(idx);
            out.push('[');
        } else if ch == '{' && !is_true_brace_quantifier(&bytes[idx + 1..]) {
            out.push_str("\\{");
        } else {
            out.push(ch);
        }
    }
    Cow::Owned(out)
}

fn valid_regexp2_part(part: &str) -> bool {
    let normalized = normalize_regexp2_pattern(part);
    fancy_regex::Regex::new(&normalized).is_ok()
}

// --- Unicode Simple Uppercase（对齐 Go `strings.ToUpper` / `strings.EqualFold`）---

fn go_simple_to_upper(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        let mut upper = ch.to_uppercase();
        let first = upper.next().unwrap_or(ch);
        if upper.next().is_some() {
            out.push(ch);
        } else {
            out.push(first);
        }
    }
    out
}

// --- JSON 辅助（对齐 Go `encoding/json.Unmarshal` 非严格字段匹配与 `null` 行为）---

fn read_limited_file(path: &str, limit: usize) -> Result<Option<Vec<u8>>, io::Error> {
    let file = match File::open(path) {
        Ok(f) => f,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e),
    };
    let mut buf = Vec::new();
    file.take((limit as u64) + 1).read_to_end(&mut buf)?;
    Ok(Some(buf))
}

fn get_go_json_field<'a>(obj: &'a Map<String, Value>, key: &str) -> Option<&'a Value> {
    if let Some(exact) = obj.get(key) {
        return Some(exact);
    }
    obj.iter()
        .find(|(k, _)| k.eq_ignore_ascii_case(key))
        .map(|(_, v)| v)
}

fn extract_go_string(obj: &Map<String, Value>, key: &str) -> Result<String, ()> {
    match get_go_json_field(obj, key) {
        None | Some(Value::Null) => Ok(String::new()),
        Some(Value::String(s)) => Ok(s.clone()),
        Some(_) => Err(()),
    }
}

fn extract_go_i64(obj: &Map<String, Value>, key: &str) -> Result<i64, ()> {
    match get_go_json_field(obj, key) {
        None | Some(Value::Null) => Ok(0),
        Some(Value::Number(n)) => n.as_i64().ok_or(()),
        Some(_) => Err(()),
    }
}

#[derive(Default)]
struct ProfileEntry {
    id: String,
    kind: String,
    content_revision: String,
    updated_at: i64,
}

fn parse_profile_list(data: &[u8], with_meta: bool) -> Result<Vec<ProfileEntry>, ()> {
    let root: Value = serde_json::from_slice(data).map_err(|_| ())?;
    let obj = match root {
        Value::Null => return Ok(Vec::new()),
        Value::Object(m) => m,
        _ => return Err(()),
    };
    let arr = match get_go_json_field(&obj, "profiles") {
        None | Some(Value::Null) => return Ok(Vec::new()),
        Some(Value::Array(a)) => a,
        Some(_) => return Err(()),
    };
    let mut entries = Vec::with_capacity(arr.len());
    for item in arr {
        match item {
            Value::Null => entries.push(ProfileEntry::default()),
            Value::Object(m) => {
                let id = extract_go_string(m, "id")?;
                let kind = extract_go_string(m, "type")?;
                let (content_revision, updated_at) = if with_meta {
                    (
                        extract_go_string(m, "contentRevision")?,
                        extract_go_i64(m, "updatedAt")?,
                    )
                } else {
                    (String::new(), 0)
                };
                entries.push(ProfileEntry {
                    id,
                    kind,
                    content_revision,
                    updated_at,
                });
            }
            _ => return Err(()),
        }
    }
    Ok(entries)
}

#[inline]
fn is_valid_ruleset_id(id: &str) -> bool {
    let bytes = id.as_bytes();
    !bytes.is_empty()
        && bytes.len() <= 80
        && (bytes[0].is_ascii_lowercase() || bytes[0].is_ascii_digit())
        && bytes[1..]
            .iter()
            .all(|&b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}

#[inline]
fn is_builtin_rule_target(name: &str) -> bool {
    matches!(
        name,
        "DIRECT" | "REJECT" | "REJECT-DROP" | "PASS" | "PASS-RULE" | "COMPATIBLE" | "GLOBAL"
    )
}

#[inline]
fn is_valid_rule_target_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 1024
        && name.trim() == name
        && !name
            .bytes()
            .any(|b| matches!(b, b',' | b'\0' | b'\r' | b'\n'))
}

// --- 导出的 16 个端口函数 ---

/// Port of `HasSystemDNS` (`internal/config/dns.go:128`).
pub fn has_system_dns(servers: Vec<String>) -> Result<bool, String> {
    Ok(servers
        .iter()
        .any(|s| s == "system" || s == "dhcp://system" || is_system_scheme_url(s)))
}

/// Port of `DNSOverridesPath` (`internal/config/dns.go:251`).
pub fn dns_overrides_path(home: String) -> Result<String, String> {
    Ok(backup_data_path(&home, "dns-overrides.json"))
}

/// Port of `ValidProxyFilterExpression` (`internal/config/filters.go:41`).
pub fn valid_proxy_filter_expression(expression: String) -> Result<bool, String> {
    Ok(!expression.trim().is_empty()
        && expression.len() <= 4096
        && !expression
            .bytes()
            .any(|b| matches!(b, b'\0' | b'\r' | b'\n')))
}

/// Port of `InvalidProxyFilterPart` (`internal/config/filters.go:45`).
pub fn invalid_proxy_filter_part(expression: String) -> Result<i64, String> {
    for (index, part) in expression.split('`').enumerate() {
        if !valid_regexp2_part(part) {
            return Ok((index + 1) as i64);
        }
    }
    Ok(0)
}

/// Port of `GeneralSettingsPath` (`internal/config/general.go:232`).
pub fn general_settings_path(home: String) -> Result<String, String> {
    Ok(backup_data_path(&home, "general-settings.json"))
}

/// Port of `ValidProfileID` (`internal/config/options.go:70`).
pub fn valid_profile_id(id: String) -> Result<bool, String> {
    Ok(!id.is_empty()
        && id != "."
        && id != ".."
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-')))
}

/// Port of `CheckProfilePath` (`internal/config/options.go:75`).
pub fn check_profile_path(home: String, path: String) -> Result<(), String> {
    if home.is_empty() {
        return Err(ERR_INVALID_PROFILE_PATH.to_string());
    }
    let dir = posix_dir_of_clean(&path);
    let home_clean = posix_clean(&home);
    let matches_allowed = match home_clean.as_ref() {
        "/" => dir == "/profiles" || dir == "/profile-work",
        "." => dir == PROFILES_DIR || dir == PROFILE_WORK_DIR,
        base => dir
            .strip_prefix(base)
            .is_some_and(|rest| rest == "/profiles" || rest == "/profile-work"),
    };
    if !matches_allowed {
        return Err(ERR_INVALID_PROFILE_PATH.to_string());
    }
    Ok(())
}

/// Port of `ReadProfileTypes` (`internal/config/options.go:139`).
pub fn read_profile_types(home: String) -> Result<Value, String> {
    let path = posix_join(&[&home, PROFILES_DIR, "list.json"]);
    let Some(data) =
        read_limited_file(&path, PROFILE_LIST_LIMIT).map_err(|_| ERR_SETTINGS_IO.to_string())?
    else {
        return Ok(Value::Null);
    };
    if data.len() > PROFILE_LIST_LIMIT {
        return Err(ERR_SETTINGS_INVALID.to_string());
    }
    let entries = parse_profile_list(&data, false).map_err(|_| ERR_SETTINGS_INVALID.to_string())?;
    let mut map = Map::with_capacity(entries.len());
    for entry in entries {
        map.insert(entry.id, Value::String(entry.kind));
    }
    Ok(Value::Object(map))
}

/// Port of `ReadPreviewProfileMeta` (`internal/config/options.go:166`).
pub fn read_preview_profile_meta(home: String, profile: String) -> Result<Value, String> {
    let path = posix_join(&[&home, PROFILES_DIR, "list.json"]);
    let Some(data) =
        read_limited_file(&path, PROFILE_LIST_LIMIT).map_err(|_| ERR_SETTINGS_IO.to_string())?
    else {
        return Ok(json!({
            "Exists": false,
            "Kind": "",
            "ContentRevision": "",
            "UpdatedAt": 0,
        }));
    };
    if data.len() > PROFILE_LIST_LIMIT {
        return Err(ERR_SETTINGS_INVALID.to_string());
    }
    let entries = parse_profile_list(&data, true).map_err(|_| ERR_SETTINGS_INVALID.to_string())?;
    for entry in entries {
        if entry.id == profile {
            return Ok(json!({
                "Exists": true,
                "Kind": entry.kind,
                "ContentRevision": entry.content_revision,
                "UpdatedAt": entry.updated_at,
            }));
        }
    }
    Err(ERR_PREVIEW_NOT_FOUND.to_string())
}

/// Port of `BuiltinRuleTarget` (`internal/config/rules.go:220`).
pub fn builtin_rule_target(name: String) -> Result<bool, String> {
    Ok(is_builtin_rule_target(&name))
}

/// Port of `ValidRuleTargetName` (`internal/config/rules.go:229`).
pub fn valid_rule_target_name(name: String) -> Result<bool, String> {
    Ok(is_valid_rule_target_name(&name))
}

/// Port of `ValidExitName` (`internal/config/rules.go:233`).
pub fn valid_exit_name(name: String) -> Result<bool, String> {
    if !is_valid_rule_target_name(&name) {
        return Ok(false);
    }
    let upper = go_simple_to_upper(&name);
    Ok(!is_builtin_rule_target(&upper) && upper != "MATCH")
}

/// Port of `AddedRulesPath` (`internal/config/rules.go:252`).
pub fn added_rules_path(home: String) -> Result<String, String> {
    Ok(backup_data_path(&home, "added-rules.json"))
}

/// Port of `ValidRuleSetRevision` (`internal/config/rulesets.go:54`).
pub fn valid_rule_set_revision(revision: String) -> Result<bool, String> {
    Ok(is_valid_ruleset_id(&revision))
}

/// Port of `RuleSetCatalogPath` (`internal/config/rulesets.go:92`).
pub fn rule_set_catalog_path(home: String) -> Result<String, String> {
    Ok(backup_data_path(&home, "rule-sets.json"))
}

/// Port of `ReadProfileScript` (`internal/config/scripts.go:108`).
pub fn read_profile_script(home: String, profile: String) -> Result<Value, String> {
    let empty_script = || json!({ "Identity": "", "Source": "" });
    if profile.is_empty() {
        return Ok(empty_script());
    }
    let path = posix_join(&[&home, PROFILES_DIR, "scripts.json"]);
    let Some(data) =
        read_limited_file(&path, SCRIPT_STORE_LIMIT).map_err(|_| ERR_SCRIPT_STORE.to_string())?
    else {
        return Ok(empty_script());
    };
    if data.len() > SCRIPT_STORE_LIMIT {
        return Err(ERR_SCRIPT_STORE.to_string());
    }
    let root: Value = serde_json::from_slice(&data).map_err(|_| ERR_SCRIPT_STORE.to_string())?;
    let Value::Object(obj) = root else {
        return Err(ERR_SCRIPT_STORE.to_string());
    };
    let version = extract_go_i64(&obj, "version").map_err(|_| ERR_SCRIPT_STORE.to_string())?;
    if version != 1 {
        return Err(ERR_SCRIPT_STORE.to_string());
    }
    let Some(Value::Array(scripts_arr)) = get_go_json_field(&obj, "scripts") else {
        return Err(ERR_SCRIPT_STORE.to_string());
    };
    let Some(Value::Array(bindings_arr)) = get_go_json_field(&obj, "bindings") else {
        return Err(ERR_SCRIPT_STORE.to_string());
    };

    let mut scripts = Vec::with_capacity(scripts_arr.len());
    for item in scripts_arr {
        match item {
            Value::Null => scripts.push((String::new(), String::new(), String::new())),
            Value::Object(m) => {
                let id = extract_go_string(m, "id").map_err(|_| ERR_SCRIPT_STORE.to_string())?;
                let rev =
                    extract_go_string(m, "revision").map_err(|_| ERR_SCRIPT_STORE.to_string())?;
                let src =
                    extract_go_string(m, "source").map_err(|_| ERR_SCRIPT_STORE.to_string())?;
                scripts.push((id, rev, src));
            }
            _ => return Err(ERR_SCRIPT_STORE.to_string()),
        }
    }

    let mut bindings = Vec::with_capacity(bindings_arr.len());
    for item in bindings_arr {
        match item {
            Value::Null => bindings.push((String::new(), String::new(), String::new())),
            Value::Object(m) => {
                let prof =
                    extract_go_string(m, "profile").map_err(|_| ERR_SCRIPT_STORE.to_string())?;
                let mode =
                    extract_go_string(m, "mode").map_err(|_| ERR_SCRIPT_STORE.to_string())?;
                let sid =
                    extract_go_string(m, "scriptId").map_err(|_| ERR_SCRIPT_STORE.to_string())?;
                bindings.push((prof, mode, sid));
            }
            _ => return Err(ERR_SCRIPT_STORE.to_string()),
        }
    }

    for (b_profile, b_mode, b_script_id) in bindings {
        if b_profile != profile || b_mode == "standard" {
            continue;
        }
        if b_mode != "script" {
            return Err(ERR_SCRIPT_STORE.to_string());
        }
        if b_script_id.is_empty() {
            return Ok(json!({ "Identity": "script", "Source": "" }));
        }
        for (s_id, s_rev, s_src) in &scripts {
            if *s_id == b_script_id && !s_rev.is_empty() {
                return Ok(json!({
                    "Identity": format!("script:{s_id}:{s_rev}"),
                    "Source": s_src,
                }));
            }
        }
        return Err(ERR_SCRIPT_MISSING.to_string());
    }
    Ok(empty_script())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicU64, Ordering};

    static NEXT_ID: AtomicU64 = AtomicU64::new(0);

    struct TempHome(PathBuf);

    impl TempHome {
        fn new() -> Self {
            let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
            let dir = std::env::temp_dir()
                .join(format!("arkclash-config-rs-{}-{id}", std::process::id()));
            let _ = fs::remove_dir_all(&dir);
            fs::create_dir_all(dir.join("profiles")).expect("create profiles dir");
            Self(dir)
        }

        fn home(&self) -> String {
            self.0.to_string_lossy().into_owned()
        }
    }

    impl Drop for TempHome {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn validates_dns_filters_and_targets() {
        assert_eq!(has_system_dns(vec!["system://".into()]), Ok(true));
        assert_eq!(has_system_dns(vec!["dhcp://system".into()]), Ok(true));
        assert_eq!(
            has_system_dns(vec!["https://1.1.1.1/dns-query".into()]),
            Ok(false)
        );

        assert_eq!(
            invalid_proxy_filter_part("(?i)🇭🇰|(?<![a-z])hk(?![a-z])`^東京".into()),
            Ok(0)
        );
        assert_eq!(invalid_proxy_filter_part("(?i)hk`(`ok".into()), Ok(2));
        assert_eq!(invalid_proxy_filter_part("{literal_brace}".into()), Ok(0));

        assert_eq!(valid_exit_name("Streaming".into()), Ok(true));
        assert_eq!(valid_exit_name("paſs".into()), Ok(false));
        assert_eq!(valid_exit_name("dırect".into()), Ok(false));
        assert_eq!(valid_exit_name("match".into()), Ok(false));
        assert_eq!(valid_rule_set_revision("rev-1".into()), Ok(true));
        assert_eq!(valid_rule_set_revision("bad.dot".into()), Ok(false));
    }

    #[test]
    fn reads_profile_list_scripts_and_store_paths() {
        let tmp = TempHome::new();
        let home = tmp.home();
        assert_eq!(
            dns_overrides_path(home.clone()),
            Ok(format!("{home}/dns-overrides.json"))
        );

        fs::write(tmp.0.join("profiles/.backup-store"), "gen1").expect("write marker");
        assert_eq!(
            general_settings_path(home.clone()),
            Ok(format!("{home}/profiles/general-settings.json"))
        );
        assert_eq!(
            added_rules_path(home.clone()),
            Ok(format!("{home}/profiles/added-rules.json"))
        );
        assert_eq!(
            rule_set_catalog_path(home.clone()),
            Ok(format!("{home}/profiles/rule-sets.json"))
        );

        fs::write(
            tmp.0.join("profiles/list.json"),
            r#"{"profiles":[{"id":"p1","type":"remote","contentRevision":"r9","updatedAt":1234}]}"#,
        )
        .expect("write list.json");
        assert_eq!(
            read_profile_types(home.clone()),
            Ok(json!({ "p1": "remote" }))
        );
        assert_eq!(
            read_preview_profile_meta(home.clone(), "p1".into()),
            Ok(json!({
                "Exists": true,
                "Kind": "remote",
                "ContentRevision": "r9",
                "UpdatedAt": 1234,
            }))
        );
        assert_eq!(
            read_preview_profile_meta(home.clone(), "missing".into()),
            Err("not_found".into())
        );

        fs::write(
            tmp.0.join("profiles/scripts.json"),
            r#"{"version":1,"scripts":[{"id":"s1","revision":"v2","source":"function main(c){return c;}"}],"bindings":[{"profile":"p1","mode":"script","scriptId":"s1"},{"profile":"p2","mode":"script","scriptId":"gone"}]}"#,
        )
        .expect("write scripts.json");
        assert_eq!(
            read_profile_script(home.clone(), "p1".into()),
            Ok(json!({
                "Identity": "script:s1:v2",
                "Source": "function main(c){return c;}",
            }))
        );
        assert_eq!(
            read_profile_script(home, "p2".into()),
            Err("script_missing".into())
        );
    }
}
