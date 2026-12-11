//! The Rust port of `internal/diagnostics/`.

#![forbid(unsafe_code)]

use std::net::Ipv6Addr;
use std::sync::LazyLock;

use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::Value;

static LOG_TAG_PREFIX_PATTERN: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?s)^\[([^\]]+)\] (.+)$").unwrap());
static LOG_SAFE_TAG_PATTERN: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^[A-Za-z0-9 _.-]{1,24}$").unwrap());
static LOG_ROUTE_PATTERN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r"^((?:\[[^\]]+\]|[^\t\n\f\r \[\]()]+):[0-9]+|mihomo)(?:\((.*)\))? --> ([^\t\n\f\r ]+) (?:(?:match (.+?)|(doesn't match any rule)) )?using (.+)$",
    )
    .unwrap()
});
static LOG_DIAL_PATTERN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r"(?s)^dial (.+?) (?:\(match (.+?)\) )?((?:\[[^\]]+\]|[^\t\n\f\r \[\]()]+):[0-9]+|mihomo)(?:\((.*)\))? --> ([^\t\n\f\r ]+) error: (.+)$",
    )
    .unwrap()
});
static LOG_ICMP_PATTERN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^([^\t\n\f\r ]+) ([^\t\n\f\r ]+) --> ([^\t\n\f\r ]+) using (.+)$").unwrap()
});
static LOG_DNS_UDP_PATTERN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^\[DNS\] hijack udp:([^\t\n\f\r ]+) from ([^\t\n\f\r ]+)$").unwrap()
});
static LOG_DNS_TCP_PATTERN: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^\[DNS\] hijack tcp:([^\t\n\f\r ]+)$").unwrap());
static LOG_DNS_QUERY_PATTERN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^\[DNS\] resolve ([^\t\n\f\r ]+) ([^\t\n\f\r ]+) from (.+)$").unwrap()
});
static LOG_SNIFF_OK_PATTERN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r"^\[Sniffer\] Sniff ([^\t\n\f\r ]+) \[([^\]]+)\]-->\[([^\]]+)\] success, replace domain \[([^\]]*)\]-->\[([^\]]+)\]$",
    )
    .unwrap()
});
static LOG_WG_PATTERN: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?s)^\[WG\]\([^)]*\)[\t\n\f\r ]*(.+)$").unwrap());

static LOG_SECRET_KV_PATTERN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r"(?i)(?-u:\b)(authorization|token|password|passwd|pwd|secret|private_key|preshared_key|api[_-]?key|access[_-]?key|auth)[\t\n\f\r ]*[:=][\t\n\f\r ]*[^\t\n\f\r ]+",
    )
    .unwrap()
});
static LOG_BEARER_PATTERN: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)(?-u:\b)bearer[\t\n\f\r ]+[^\t\n\f\r ]+").unwrap());
static LOG_URL_PATTERN: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r#"([A-Za-z][A-Za-z0-9+.-]*)://[^\t\n\f\r "'<>)\]]+"#).unwrap());
static LOG_USER_INFO_PATTERN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"[^\t\n\f\r /@:]+:[^\t\n\f\r /@]+@[^\t\n\f\r "'<>)\]]+"#).unwrap()
});
static LOG_LOOKUP_HOST_PATTERN: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)(?-u:\b)lookup[\t\n\f\r ]+[^\t\n\f\r :]+").unwrap());
static LOG_IPV6_BRACKET_PATTERN: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"\[[0-9a-fA-F:]+(?:%[^\]]+)?\](?::[0-9]+)?").unwrap());
static LOG_IPV4_PATTERN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?-u:\b)(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?::[0-9]+)?(?-u:\b)").unwrap()
});
static LOG_IPV6_BARE_PATTERN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r"(?i)(?:(?:[0-9a-f]{1,4}:){3,}[0-9a-f:]*|[0-9a-f]{1,4}::[0-9a-f:]*|::[0-9a-f:]+)(?:%[a-z0-9_.-]+)?",
    )
    .unwrap()
});

static LOG_SENSITIVE_TEMPLATE_PATTERN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)secret|auth|key|passw|token|cert|private|uuid|userinfo|reality|psk").unwrap()
});
static LOG_AGE_KEY_PATTERN: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)AGE-SECRET-KEY-1[0-9A-Z]+").unwrap());

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct LogText {
    pub event: String,
    #[serde(skip_serializing_if = "String::is_empty", default)]
    pub tag: String,
    pub message: String,
    #[serde(skip_serializing_if = "String::is_empty", default)]
    pub reason: String,
    #[serde(skip_serializing_if = "String::is_empty", default)]
    pub target: String,
    #[serde(skip_serializing_if = "String::is_empty", default)]
    pub source: String,
    #[serde(skip_serializing_if = "String::is_empty", default)]
    pub rule: String,
    #[serde(skip_serializing_if = "String::is_empty", default)]
    pub proxy: String,
    #[serde(skip_serializing_if = "String::is_empty", default)]
    pub detail: String,
}

// 精确复刻 Go `strings.ToLower`（逐 rune Simple Lowercase：`'İ'` -> `'i'`，词尾 `'Σ'` 保持 `'σ'`）。
fn go_to_lower(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        if ch == '\u{0130}' {
            out.push('i');
        } else {
            for lower in ch.to_lowercase() {
                out.push(lower);
            }
        }
    }
    out
}

#[inline]
fn is_utf8_rune_start(b: u8) -> bool {
    (b & 0xC0) != 0x80
}

fn truncate_str(s: &str, max_bytes: i64) -> &str {
    let Ok(limit) = usize::try_from(max_bytes) else {
        return "";
    };
    if s.len() <= limit {
        return s;
    }
    if limit == 0 {
        return "";
    }
    let bytes = s.as_bytes();
    let mut end = limit;
    while end > 0 && !is_utf8_rune_start(bytes[end]) {
        end -= 1;
    }
    &s[..end]
}

fn map_controls_to_space(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for ch in raw.chars() {
        if ch.is_control() {
            out.push(' ');
        } else {
            out.push(ch);
        }
    }
    out
}

fn join_unicode_fields(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for (idx, word) in s
        .split(char::is_whitespace)
        .filter(|w| !w.is_empty())
        .enumerate()
    {
        if idx > 0 {
            out.push(' ');
        }
        out.push_str(word);
    }
    out
}

fn clean_log_field(raw: &str, max_bytes: i64) -> String {
    let cleaned = join_unicode_fields(&map_controls_to_space(raw));
    if i64::try_from(cleaned.len()).unwrap_or(i64::MAX) > max_bytes {
        let mut truncated = truncate_str(&cleaned, max_bytes).to_owned();
        truncated.push('…');
        truncated
    } else {
        cleaned
    }
}

fn wire_guard_config_dump(raw: &str) -> bool {
    let lower = go_to_lower(raw);
    lower.contains("private_key=")
        || lower.contains("preshared_key=")
        || lower.contains("wireguard ipc conf")
}

fn mask_credentials(text: &str) -> String {
    let t1 = LOG_AGE_KEY_PATTERN.replace_all(text, "AGE-SECRET-KEY-…");
    let t2 = LOG_BEARER_PATTERN.replace_all(&t1, "Bearer …");
    LOG_SECRET_KV_PATTERN
        .replace_all(&t2, "${1}=…")
        .into_owned()
}

fn plain_log_text_impl(raw: &str, max_bytes: i64) -> String {
    if wire_guard_config_dump(raw) {
        return "WireGuard IPC config updated".to_owned();
    }
    clean_log_field(&mask_credentials(raw), max_bytes)
}

#[inline]
fn is_log_ident_byte(b: u8) -> bool {
    b == b'_' || b.is_ascii_alphanumeric()
}

fn mask_bare_ipv6(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut out = String::new();
    let mut last = 0usize;
    let mut matched_any = false;
    for m in LOG_IPV6_BARE_PATTERN.find_iter(text) {
        if m.end() < bytes.len() && is_log_ident_byte(bytes[m.end()]) {
            continue;
        }
        if !matched_any {
            out.reserve(text.len());
            matched_any = true;
        }
        out.push_str(&text[last..m.start()]);
        out.push('…');
        last = m.end();
    }
    if !matched_any {
        return text.to_owned();
    }
    out.push_str(&text[last..]);
    out
}

fn mask_log_addresses(text: &str) -> String {
    let t1 = LOG_IPV6_BRACKET_PATTERN.replace_all(text, "…");
    let t2 = LOG_IPV4_PATTERN.replace_all(&t1, "…");
    mask_bare_ipv6(&t2)
}

fn sanitize_log_text_impl(raw: &str) -> String {
    if wire_guard_config_dump(raw) {
        return "WireGuard IPC config updated".to_owned();
    }
    let mapped = map_controls_to_space(raw);
    let t1 = LOG_AGE_KEY_PATTERN.replace_all(&mapped, "AGE-SECRET-KEY-…");
    let t2 = LOG_URL_PATTERN.replace_all(&t1, "${1}://…");
    let t3 = LOG_BEARER_PATTERN.replace_all(&t2, "Bearer …");
    let t4 = LOG_SECRET_KV_PATTERN.replace_all(&t3, "${1}=…");
    let t5 = LOG_USER_INFO_PATTERN.replace_all(&t4, "…");
    let t6 = LOG_LOOKUP_HOST_PATTERN.replace_all(&t5, "lookup …");
    let t7 = mask_log_addresses(&t6);
    let text = join_unicode_fields(&t7);
    if text.is_empty() || text == "…" {
        return String::new();
    }
    if text.len() > 256 {
        let mut truncated = truncate_str(&text, 256).to_owned();
        truncated.push('…');
        return truncated;
    }
    text
}

// --- Go 1.26 `net/url.Parse` 子集（提取 Scheme、Host、Path）---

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

fn go_bytes_to_utf8_lossy(bytes: &[u8]) -> String {
    if let Ok(s) = std::str::from_utf8(bytes) {
        return s.to_owned();
    }
    // Go `encoding/json` 对每个非法 UTF-8 字节逐字节替换为 U+FFFD。
    let mut out = String::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match std::str::from_utf8(&bytes[i..]) {
            Ok(valid) => {
                out.push_str(valid);
                break;
            }
            Err(err) => {
                let valid_len = err.valid_up_to();
                if valid_len > 0 {
                    // INFALLIBLE: `valid_up_to()` 保证该前缀是合法 UTF-8。
                    out.push_str(std::str::from_utf8(&bytes[i..i + valid_len]).unwrap_or_default());
                    i += valid_len;
                }
                out.push('\u{FFFD}');
                i += 1;
            }
        }
    }
    out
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

fn unescape_path_bytes(bytes: &[u8]) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            if i + 2 >= bytes.len() || !is_hex(bytes[i + 1]) || !is_hex(bytes[i + 2]) {
                return None;
            }
            out.push((unhex(bytes[i + 1]) << 4) | unhex(bytes[i + 2]));
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    Some(out)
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

fn parse_go_host(scheme: &str, host: &[u8]) -> Option<String> {
    if let Some(open_idx) = host.iter().rposition(|&b| b == b'[') {
        if open_idx > 0 {
            return None;
        }
        let close_idx = host.iter().rposition(|&b| b == b']')?;
        let colon_port = &host[close_idx + 1..];
        if !valid_optional_port(colon_port) {
            return None;
        }
        let unescaped_port = unescape_host_bytes(colon_port, HostEscapeMode::Host)?;
        let inner = &host[1..close_idx];
        let unescaped_inner = if let Some(zone_idx) = inner.windows(3).position(|w| w == b"%25") {
            let mut host_part = unescape_host_bytes(&inner[..zone_idx], HostEscapeMode::Host)?;
            let zone_part = unescape_host_bytes(&inner[zone_idx..], HostEscapeMode::Zone)?;
            host_part.extend_from_slice(&zone_part);
            host_part
        } else {
            unescape_host_bytes(inner, HostEscapeMode::Host)?
        };
        let (ip_bytes, has_valid_zone) = match unescaped_inner.iter().position(|&b| b == b'%') {
            Some(idx) => (&unescaped_inner[..idx], idx + 1 < unescaped_inner.len()),
            None => (unescaped_inner.as_slice(), true),
        };
        if !has_valid_zone {
            return None;
        }
        std::str::from_utf8(ip_bytes)
            .ok()
            .and_then(|s| s.parse::<Ipv6Addr>().ok())?;
        let mut combined = Vec::with_capacity(unescaped_inner.len() + unescaped_port.len() + 2);
        combined.push(b'[');
        combined.extend_from_slice(&unescaped_inner);
        combined.push(b']');
        combined.extend_from_slice(&unescaped_port);
        Some(go_bytes_to_utf8_lossy(&combined))
    } else {
        if let Some(first_colon) = host.iter().position(|&b| b == b':') {
            let last_colon = host.iter().rposition(|&b| b == b':').unwrap_or(first_colon);
            let port_idx = if last_colon != first_colon && (scheme == "http" || scheme == "https") {
                first_colon
            } else {
                last_colon
            };
            if !valid_optional_port(&host[port_idx..]) {
                return None;
            }
        }
        let unescaped = unescape_host_bytes(host, HostEscapeMode::Host)?;
        Some(go_bytes_to_utf8_lossy(&unescaped))
    }
}

struct ParsedGoUrl {
    scheme: String,
    host: String,
    path: String,
}

fn get_go_scheme(raw: &[u8]) -> Result<(String, &[u8]), ()> {
    for (i, &c) in raw.iter().enumerate() {
        if c.is_ascii_alphabetic() {
            continue;
        } else if c.is_ascii_digit() || matches!(c, b'+' | b'-' | b'.') {
            if i == 0 {
                return Ok((String::new(), raw));
            }
        } else if c == b':' {
            if i == 0 {
                return Err(());
            }
            let scheme = std::str::from_utf8(&raw[..i])
                .unwrap_or_default()
                .to_ascii_lowercase();
            return Ok((scheme, &raw[i + 1..]));
        } else {
            return Ok((String::new(), raw));
        }
    }
    Ok((String::new(), raw))
}

fn parse_go_url(raw: &str) -> Option<ParsedGoUrl> {
    let bytes = raw.as_bytes();
    let (u, frag) = match bytes.iter().position(|&b| b == b'#') {
        Some(idx) => (&bytes[..idx], &bytes[idx + 1..]),
        None => (bytes, &[][..]),
    };
    if u.iter().any(|&b| b < b' ' || b == 0x7f) || !valid_percent_escapes(frag) {
        return None;
    }
    if u.is_empty() {
        return Some(ParsedGoUrl {
            scheme: String::new(),
            host: String::new(),
            path: String::new(),
        });
    }
    let (scheme, after_scheme) = get_go_scheme(u).ok()?;
    let rest = if after_scheme == b"?" {
        &[][..]
    } else if let Some(q_idx) = after_scheme.iter().position(|&b| b == b'?') {
        &after_scheme[..q_idx]
    } else {
        after_scheme
    };

    if !rest.starts_with(b"/") {
        if !scheme.is_empty() {
            return Some(ParsedGoUrl {
                scheme,
                host: String::new(),
                path: String::new(),
            });
        }
        if let Some(first_seg) = rest.split(|&b| b == b'/').next()
            && first_seg.contains(&b':')
        {
            return None;
        }
    }

    let (host, path_bytes) = if (!scheme.is_empty() || !rest.starts_with(b"///"))
        && let Some(after_slashes) = rest.strip_prefix(b"//")
    {
        let (authority, rem) = match after_slashes.iter().position(|&b| b == b'/') {
            Some(idx) => (&after_slashes[..idx], &after_slashes[idx..]),
            None => (after_slashes, &[][..]),
        };
        let host_raw = match authority.iter().rposition(|&b| b == b'@') {
            Some(at_idx) => {
                if !valid_userinfo(&authority[..at_idx]) {
                    return None;
                }
                &authority[at_idx + 1..]
            }
            None => authority,
        };
        let parsed_host = parse_go_host(&scheme, host_raw)?;
        (parsed_host, rem)
    } else {
        (String::new(), rest)
    };

    let unescaped_path = unescape_path_bytes(path_bytes)?;
    Some(ParsedGoUrl {
        scheme,
        host,
        path: go_bytes_to_utf8_lossy(&unescaped_path),
    })
}

fn sanitize_dns_upstream_impl(raw: &str) -> String {
    let trimmed = clean_log_field(raw, 192);
    if trimmed.is_empty() {
        return String::new();
    }
    if trimmed.contains("://") {
        let Some(parsed) = parse_go_url(&trimmed) else {
            return "…".to_owned();
        };
        if parsed.scheme.is_empty() {
            return "…".to_owned();
        }
        if parsed.scheme == "system" {
            return "system://".to_owned();
        }
        if parsed.host.is_empty() {
            return format!("{}://…", parsed.scheme);
        }
        let path = if !parsed.path.is_empty() && parsed.path != "/" && parsed.path != "/dns-query" {
            "/…"
        } else {
            parsed.path.as_str()
        };
        return format!("{}://{}{}", parsed.scheme, parsed.host, path);
    }
    LOG_USER_INFO_PATTERN
        .replace_all(&trimmed, "…")
        .into_owned()
}

#[derive(Clone, Copy)]
struct LogPolicy {
    redact: bool,
}

impl LogPolicy {
    fn free_text(self, raw: &str) -> String {
        if self.redact {
            sanitize_log_text_impl(raw)
        } else {
            plain_log_text_impl(raw, 512)
        }
    }

    fn address(self, raw: &str, max_bytes: i64) -> String {
        let text = clean_log_field(raw, max_bytes);
        if self.redact {
            mask_log_addresses(&text)
        } else {
            text
        }
    }

    fn dns_upstream(self, raw: &str) -> String {
        if self.redact {
            sanitize_dns_upstream_impl(raw)
        } else {
            plain_log_text_impl(raw, 192)
        }
    }
}

fn normalize_dial_rule(raw: &str) -> String {
    let cleaned = clean_log_field(raw, 160);
    if cleaned.is_empty() {
        return String::new();
    }
    if let Some((rule_type, payload)) = cleaned.split_once('/') {
        if payload.is_empty() {
            return rule_type.to_owned();
        }
        return format!("{rule_type}({payload})");
    }
    cleaned
}

fn diagnostic_log_cause(payload: &str) -> &'static str {
    let Some(idx) = payload.rfind(" error: ") else {
        return "dial error";
    };
    let tail = go_to_lower(&payload[idx + " error: ".len()..]);
    for cause in [
        "certificate",
        "connection refused",
        "timeout",
        "no such host",
        "network is unreachable",
        "authentication",
    ] {
        if tail.contains(cause) {
            return cause;
        }
    }
    if tail.contains("deadline exceeded") || tail.contains("timed out") {
        return "timeout";
    }
    "dial error"
}

fn parse_route_diagnostic_log(payload: &str, direct: bool, policy: LogPolicy) -> LogText {
    let (fallback_event, fallback_msg) = if direct {
        ("route_direct", "Connection established via DIRECT")
    } else {
        (
            "route_selected",
            "Connection established through selected route",
        )
    };
    let Some(tagged) = LOG_TAG_PREFIX_PATTERN.captures(payload) else {
        return LogText {
            event: fallback_event.to_owned(),
            message: fallback_msg.to_owned(),
            ..Default::default()
        };
    };
    let tag = clean_log_field(&tagged[1], 24);
    let Some(m) = LOG_ROUTE_PATTERN.captures(&tagged[2]) else {
        return LogText {
            event: fallback_event.to_owned(),
            tag,
            message: fallback_msg.to_owned(),
            ..Default::default()
        };
    };
    let source = policy.address(&m[1], 96);
    let target = policy.address(&m[3], 192);
    let mut rule = clean_log_field(m.get(4).map_or("", |g| g.as_str()), 160);
    if rule.is_empty() {
        rule = clean_log_field(m.get(5).map_or("", |g| g.as_str()), 160);
    }
    let proxy = clean_log_field(&m[6], 160);

    let mut msg = String::new();
    msg.push('[');
    msg.push_str(&tag);
    msg.push_str("] ");
    msg.push_str(&source);
    msg.push_str(" --> ");
    msg.push_str(&target);
    if !rule.is_empty() {
        if rule == "doesn't match any rule" {
            msg.push_str(" doesn't match any rule");
        } else {
            msg.push_str(" match ");
            msg.push_str(&rule);
        }
    }
    msg.push_str(" using ");
    msg.push_str(&proxy);

    LogText {
        event: fallback_event.to_owned(),
        tag,
        message: msg,
        target,
        source,
        rule,
        proxy,
        ..Default::default()
    }
}

fn parse_dial_diagnostic_log(payload: &str, policy: LogPolicy) -> LogText {
    let reason = diagnostic_log_cause(payload);
    let Some(tagged) = LOG_TAG_PREFIX_PATTERN.captures(payload) else {
        return LogText {
            event: "dial_failed".to_owned(),
            message: format!("Connection failed: {reason}"),
            reason: reason.to_owned(),
            ..Default::default()
        };
    };
    let tag = clean_log_field(&tagged[1], 24);
    let Some(m) = LOG_DIAL_PATTERN.captures(&tagged[2]) else {
        return LogText {
            event: "dial_failed".to_owned(),
            tag,
            message: format!("Connection failed: {reason}"),
            reason: reason.to_owned(),
            ..Default::default()
        };
    };
    let proxy = clean_log_field(&m[1], 160);
    let rule = normalize_dial_rule(m.get(2).map_or("", |g| g.as_str()));
    let source = policy.address(&m[3], 96);
    let target = policy.address(&m[5], 192);
    let mut detail = policy.free_text(&m[6]);
    if detail.is_empty() {
        detail = reason.to_owned();
    }

    let mut msg = String::new();
    msg.push('[');
    msg.push_str(&tag);
    msg.push_str("] dial ");
    msg.push_str(&proxy);
    if !rule.is_empty() {
        msg.push_str(" (match ");
        msg.push_str(&rule);
        msg.push(')');
    }
    msg.push(' ');
    msg.push_str(&source);
    msg.push_str(" --> ");
    msg.push_str(&target);
    msg.push_str(" error: ");
    msg.push_str(&detail);

    LogText {
        event: "dial_failed".to_owned(),
        tag,
        message: msg,
        reason: reason.to_owned(),
        target,
        source,
        rule,
        proxy,
        detail,
    }
}

fn parse_dns_diagnostic_log(template: &str, payload: &str, policy: LogPolicy) -> Option<LogText> {
    match template {
        "[DNS] hijack udp:%s from %s" => {
            if let Some(m) = LOG_DNS_UDP_PATTERN.captures(payload) {
                let target = format!("udp:{}", policy.address(&m[1], 128));
                let source = policy.address(&m[2], 96);
                return Some(LogText {
                    event: "dns_udp".to_owned(),
                    tag: "DNS".to_owned(),
                    message: format!("[DNS] hijack {target} from {source}"),
                    target,
                    source,
                    ..Default::default()
                });
            }
            Some(LogText {
                event: "dns_udp".to_owned(),
                tag: "DNS".to_owned(),
                message: "[DNS] hijack udp:… from …".to_owned(),
                ..Default::default()
            })
        }
        "[DNS] hijack tcp:%s" => {
            if let Some(m) = LOG_DNS_TCP_PATTERN.captures(payload) {
                let target = format!("tcp:{}", policy.address(&m[1], 128));
                return Some(LogText {
                    event: "dns_tcp".to_owned(),
                    tag: "DNS".to_owned(),
                    message: format!("[DNS] hijack {target}"),
                    target,
                    ..Default::default()
                });
            }
            Some(LogText {
                event: "dns_tcp".to_owned(),
                tag: "DNS".to_owned(),
                message: "[DNS] hijack tcp:…".to_owned(),
                ..Default::default()
            })
        }
        "[DNS] cache hit %s --> %s, expire at %s" => {
            if let Some(body) = payload.strip_prefix("[DNS] cache hit ")
                && let Some((domain_raw, rest)) = body.split_once(" --> ")
            {
                let answers_raw = rest.split_once(", expire at ").map_or(rest, |(a, _)| a);
                let domain = clean_log_field(domain_raw, 192);
                let answers = policy.address(answers_raw, 192);
                if !domain.is_empty() {
                    return Some(LogText {
                        event: "dns_cache".to_owned(),
                        tag: "DNS".to_owned(),
                        message: format!("[DNS] cache hit {domain} --> {answers}"),
                        target: domain,
                        detail: answers,
                        ..Default::default()
                    });
                }
            }
            Some(LogText {
                event: "dns_cache".to_owned(),
                tag: "DNS".to_owned(),
                message: "[DNS] cache hit …".to_owned(),
                ..Default::default()
            })
        }
        "[DNS] resolve %s %s from %s" => {
            if let Some(m) = LOG_DNS_QUERY_PATTERN.captures(payload) {
                let domain = clean_log_field(&m[1], 192);
                let qtype = clean_log_field(&m[2], 24);
                let upstream = policy.dns_upstream(&m[3]);
                let detail = if upstream.is_empty() {
                    qtype.clone()
                } else {
                    format!("{qtype} · {upstream}")
                };
                return Some(LogText {
                    event: "dns_query".to_owned(),
                    tag: "DNS".to_owned(),
                    message: format!("[DNS] resolve {domain} {qtype} from {upstream}"),
                    target: domain,
                    detail,
                    ..Default::default()
                });
            }
            Some(LogText {
                event: "dns_query".to_owned(),
                tag: "DNS".to_owned(),
                message: "[DNS] resolve … from …".to_owned(),
                ..Default::default()
            })
        }
        "[DNS] %s --> %s" | "[DNS] %s --> %s from %s" => {
            if let Some(body) = payload.strip_prefix("[DNS] ")
                && let Some((domain_raw, rest)) = body.split_once(" --> ")
            {
                let domain = clean_log_field(domain_raw, 192);
                let (answers_raw, upstream_opt) = match rest.split_once(" from ") {
                    Some((a, u)) => (a, Some(u)),
                    None => (rest, None),
                };
                let answers = policy.address(answers_raw, 192);
                let mut detail = answers.clone();
                let mut msg = format!("[DNS] {domain} --> {answers}");
                if let Some(upstream_raw) = upstream_opt {
                    let safe_upstream = policy.dns_upstream(upstream_raw);
                    if !safe_upstream.is_empty() {
                        detail = format!("{answers} · {safe_upstream}");
                        msg.push_str(" from ");
                        msg.push_str(&safe_upstream);
                    }
                }
                if !domain.is_empty() {
                    return Some(LogText {
                        event: "dns_answer".to_owned(),
                        tag: "DNS".to_owned(),
                        message: msg,
                        target: domain,
                        detail,
                        ..Default::default()
                    });
                }
            }
            Some(LogText {
                event: "dns_answer".to_owned(),
                tag: "DNS".to_owned(),
                message: "[DNS] query answered".to_owned(),
                ..Default::default()
            })
        }
        "[DNS] resolve %s error: %s" => {
            if let Some(body) = payload.strip_prefix("[DNS] resolve ")
                && let Some((domain_raw, err_text)) = body.split_once(" error: ")
            {
                let domain = clean_log_field(domain_raw, 192);
                let safe_err = policy.free_text(err_text);
                let msg = if safe_err.is_empty() {
                    format!("[DNS] resolve {domain} failed")
                } else {
                    format!("[DNS] resolve {domain} error: {safe_err}")
                };
                if !domain.is_empty() {
                    return Some(LogText {
                        event: "dns_failed".to_owned(),
                        tag: "DNS".to_owned(),
                        message: msg,
                        target: domain,
                        detail: safe_err,
                        ..Default::default()
                    });
                }
            }
            Some(LogText {
                event: "dns_failed".to_owned(),
                tag: "DNS".to_owned(),
                message: "[DNS] resolve failed".to_owned(),
                ..Default::default()
            })
        }
        _ => None,
    }
}

fn parse_sniffer_diagnostic_log(
    template: &str,
    payload: &str,
    policy: LogPolicy,
) -> Option<LogText> {
    if template != "[Sniffer] Sniff %s [%s]-->[%s] success, replace domain [%s]-->[%s]" {
        return None;
    }
    if let Some(m) = LOG_SNIFF_OK_PATTERN.captures(payload) {
        let proto = clean_log_field(&m[1], 32);
        let source = policy.address(&m[2], 96);
        let old_domain = policy.address(&m[4], 192);
        let new_domain = clean_log_field(&m[5], 192);
        let detail = if !old_domain.is_empty() && old_domain != new_domain {
            format!("{proto} · {old_domain} → {new_domain}")
        } else {
            proto.clone()
        };
        return Some(LogText {
            event: "sniffer".to_owned(),
            tag: "Sniffer".to_owned(),
            message: format!("[Sniffer] {proto} {old_domain} --> {new_domain}"),
            target: new_domain,
            source,
            detail,
            ..Default::default()
        });
    }
    Some(LogText {
        event: "sniffer".to_owned(),
        tag: "Sniffer".to_owned(),
        message: "[Sniffer] Sniff success".to_owned(),
        ..Default::default()
    })
}

fn parse_icmp_diagnostic_log(template: &str, payload: &str, policy: LogPolicy) -> Option<LogText> {
    match template {
        "[ICMP] %s %s --> %s using fake ping echo" | "[ICMP] %s %s --> %s using DIRECT" => {
            if let Some(body) = payload.strip_prefix("[ICMP] ")
                && let Some(m) = LOG_ICMP_PATTERN.captures(body)
            {
                let source = policy.address(&m[2], 96);
                let target = policy.address(&m[3], 192);
                let proxy = clean_log_field(&m[4], 64);
                return Some(LogText {
                    event: "route_direct".to_owned(),
                    tag: "ICMP".to_owned(),
                    message: format!("[ICMP] {source} --> {target} using {proxy}"),
                    target,
                    source,
                    proxy,
                    ..Default::default()
                });
            }
            Some(LogText {
                event: "route_direct".to_owned(),
                tag: "ICMP".to_owned(),
                message: "Connection established via DIRECT".to_owned(),
                ..Default::default()
            })
        }
        _ => None,
    }
}

fn describe_static_template(
    template: &str,
    literal: &str,
    payload: &str,
    policy: LogPolicy,
) -> LogText {
    let mut text = literal.to_owned();
    if !policy.redact || !LOG_SENSITIVE_TEMPLATE_PATTERN.is_match(template) {
        let safe = policy.free_text(payload);
        if !safe.is_empty() {
            text = safe;
        }
    }
    if let Some(tagged) = LOG_TAG_PREFIX_PATTERN.captures(&text)
        && LOG_SAFE_TAG_PATTERN.is_match(&tagged[1])
    {
        return LogText {
            event: "template".to_owned(),
            tag: tagged[1].to_owned(),
            message: text,
            ..Default::default()
        };
    }
    LogText {
        event: "template".to_owned(),
        message: text,
        ..Default::default()
    }
}

fn describe_component_log(payload: &str, policy: LogPolicy) -> LogText {
    if payload.is_empty() {
        return LogText {
            event: "other".to_owned(),
            message: "Core event".to_owned(),
            ..Default::default()
        };
    }
    if let Some(wg) = LOG_WG_PATTERN.captures(payload) {
        let safe = policy.free_text(&wg[1]);
        if safe.is_empty() {
            return LogText {
                event: "other".to_owned(),
                tag: "WG".to_owned(),
                message: "Core event".to_owned(),
                ..Default::default()
            };
        }
        return LogText {
            event: "component".to_owned(),
            tag: "WG".to_owned(),
            message: safe,
            ..Default::default()
        };
    }
    if payload.starts_with("Hopped to ") {
        return LogText {
            event: "port_hop".to_owned(),
            tag: "QUIC".to_owned(),
            message: "Hopped to …".to_owned(),
            ..Default::default()
        };
    }
    let mut tag = String::new();
    let mut body = payload;
    if let Some(tagged) = LOG_TAG_PREFIX_PATTERN.captures(payload)
        && LOG_SAFE_TAG_PATTERN.is_match(&tagged[1])
    {
        tag = tagged[1].to_owned();
        body = tagged.get(2).map_or("", |g| g.as_str());
    }
    let safe = policy.free_text(body);
    if safe.is_empty() {
        return LogText {
            event: "other".to_owned(),
            tag,
            message: "Core event".to_owned(),
            ..Default::default()
        };
    }
    LogText {
        event: "component".to_owned(),
        tag,
        message: safe,
        ..Default::default()
    }
}

fn describe_log_text_impl(
    template: &str,
    payload: &str,
    static_literal: &str,
    redact: bool,
) -> LogText {
    let policy = LogPolicy { redact };
    match template {
        "[ArkClash] core started" => {
            return LogText {
                event: "core_started".to_owned(),
                tag: "ArkClash".to_owned(),
                message: template.to_owned(),
                ..Default::default()
            };
        }
        "[ArkClash] external controller port unavailable" => {
            return LogText {
                event: "controller_unavailable".to_owned(),
                tag: "ArkClash".to_owned(),
                message: template.to_owned(),
                ..Default::default()
            };
        }
        "[ArkClash] core stopped with pending VPN resources: %s" => {
            let detail = match payload.split_once(": ") {
                Some((_, rest)) => policy.free_text(rest),
                None => String::new(),
            };
            return LogText {
                event: "vpn_cleanup".to_owned(),
                tag: "ArkClash".to_owned(),
                message: "[ArkClash] core stopped with pending VPN resources".to_owned(),
                detail,
                ..Default::default()
            };
        }
        "[ArkClash] reloaded profile %s" => {
            return LogText {
                event: "profile_reloaded".to_owned(),
                tag: "ArkClash".to_owned(),
                message: "[ArkClash] profile reloaded".to_owned(),
                ..Default::default()
            };
        }
        "[%s] %s --> %s using DIRECT" => {
            return parse_route_diagnostic_log(payload, true, policy);
        }
        "[%s] %s --> %s using GLOBAL"
        | "[%s] %s --> %s using %s"
        | "[%s] %s --> %s match %s using %s"
        | "[%s] %s --> %s doesn't match any rule using %s" => {
            return parse_route_diagnostic_log(payload, false, policy);
        }
        "[%s] dial %s %s --> %s error: %s" | "[%s] dial %s (match %s/%s) %s --> %s error: %s" => {
            return parse_dial_diagnostic_log(payload, policy);
        }
        "[Rule] use default rules" => {
            return LogText {
                event: "default_rules".to_owned(),
                tag: "Rule".to_owned(),
                message: template.to_owned(),
                ..Default::default()
            };
        }
        "[Rule] use %s rules" => {
            return LogText {
                event: "named_rules".to_owned(),
                tag: "Rule".to_owned(),
                message: "[Rule] use named rules".to_owned(),
                ..Default::default()
            };
        }
        "XTLS Vision direct read start" | "XTLS Vision direct write start" => {
            return LogText {
                event: "vision_direct".to_owned(),
                tag: "XTLS".to_owned(),
                message: template.to_owned(),
                ..Default::default()
            };
        }
        _ => {}
    }
    if let Some(dns_log) = parse_dns_diagnostic_log(template, payload, policy) {
        return dns_log;
    }
    if let Some(sniff_log) = parse_sniffer_diagnostic_log(template, payload, policy) {
        return sniff_log;
    }
    if let Some(icmp_log) = parse_icmp_diagnostic_log(template, payload, policy) {
        return icmp_log;
    }
    if !static_literal.is_empty() {
        return describe_static_template(template, static_literal, payload, policy);
    }
    describe_component_log(payload, policy)
}

/// Port of `TruncateLogUTF8` (`internal/diagnostics/logs.go:76`).
pub fn truncate_log_utf8(s: String, max_bytes: i64) -> Result<String, String> {
    Ok(truncate_str(&s, max_bytes).to_owned())
}

/// Port of `PlainLogText` (`internal/diagnostics/logs.go:121`).
pub fn plain_log_text(raw: String, max_bytes: i64) -> Result<String, String> {
    Ok(plain_log_text_impl(&raw, max_bytes))
}

/// Port of `SanitizeEventField` (`internal/diagnostics/logs.go:133`).
pub fn sanitize_event_field(raw: String, home_dir: String, limit: i64) -> Result<String, String> {
    if raw.is_empty() {
        return Ok(String::new());
    }
    let replaced = if home_dir.is_empty() {
        raw
    } else {
        raw.replace(&home_dir, "~")
    };
    Ok(plain_log_text_impl(&replaced, limit))
}

/// Port of `SanitizeLogText` (`internal/diagnostics/logs.go:144`).
pub fn sanitize_log_text(raw: String) -> Result<String, String> {
    Ok(sanitize_log_text_impl(&raw))
}

/// Port of `SanitizeDNSUpstream` (`internal/diagnostics/logs.go:206`).
pub fn sanitize_dns_upstream(raw: String) -> Result<String, String> {
    Ok(sanitize_dns_upstream_impl(&raw))
}

/// Port of `DescribeLogText` (`internal/diagnostics/logs.go:588`).
pub fn describe_log_text(
    template: String,
    payload: String,
    static_literal: String,
    redact: bool,
) -> Result<Value, String> {
    let out = describe_log_text_impl(&template, &payload, &static_literal, redact);
    serde_json::to_value(out).map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn utf8_truncation_respects_boundaries_and_negative_limits() {
        assert_eq!(truncate_log_utf8("日本語".into(), 4).unwrap(), "日");
        assert_eq!(truncate_log_utf8("日本語".into(), 6).unwrap(), "日本");
        assert_eq!(truncate_log_utf8("abc".into(), -5).unwrap(), "");
        assert_eq!(plain_log_text("".into(), -1).unwrap(), "…");
    }

    #[test]
    fn sanitize_log_preserves_cpp_scopes_and_times_while_masking_ips_and_secrets() {
        let got = sanitize_log_text(
            "abort in OHOS::AppExecFwk::EventQueueBase::GetEvent() at 20:05:12 via fe80::1%eth0 and ::1 Bearer secret123".into(),
        )
        .unwrap();
        assert!(got.contains("OHOS::AppExecFwk::EventQueueBase::GetEvent()"));
        assert!(got.contains("20:05:12"));
        assert!(!got.contains("fe80::1"));
        assert!(!got.contains("::1"));
        assert!(!got.contains("secret123"));
    }

    #[test]
    fn turkish_dotted_i_matches_go_single_rune_lowercase() {
        assert_eq!(
            plain_log_text("PRİVATE_KEY=topsecret".into(), 128).unwrap(),
            "WireGuard IPC config updated"
        );
    }

    #[test]
    fn dns_upstream_strips_credentials_and_private_paths() {
        assert_eq!(
            sanitize_dns_upstream("https://user:pass@dns.example.net/secret-id?token=abc".into())
                .unwrap(),
            "https://dns.example.net/…"
        );
        assert_eq!(
            sanitize_dns_upstream("https://dns.google/dns%2dquery".into()).unwrap(),
            "https://dns.google/dns-query"
        );
        assert_eq!(
            sanitize_dns_upstream("https://dns.google/%2fdns-query".into()).unwrap(),
            "https://dns.google/…"
        );
    }

    #[test]
    fn structured_route_and_dial_logs_match_redaction_policy() {
        let redacted = describe_log_text_impl(
            "[%s] %s --> %s match %s using %s",
            "[TCP] 198.18.0.1:54321(proc, uid=100) --> www.example.com:443 match DOMAIN-SUFFIX(example.com) using Proxy[HK-01]",
            "",
            true,
        );
        assert_eq!(redacted.event, "route_selected");
        assert_eq!(redacted.tag, "TCP");
        assert_eq!(redacted.source, "…");
        assert_eq!(redacted.target, "www.example.com:443");
        assert_eq!(redacted.rule, "DOMAIN-SUFFIX(example.com)");
        assert_eq!(redacted.proxy, "Proxy[HK-01]");

        let plain = describe_log_text_impl(
            "[%s] dial %s (match %s/%s) %s --> %s error: %s",
            "[TCP] dial HK (match DomainSuffix/example.com) 198.18.0.1:5000 --> example.com:443 error: connect: connection refused token=abc",
            "",
            false,
        );
        assert_eq!(plain.event, "dial_failed");
        assert_eq!(plain.reason, "connection refused");
        assert_eq!(plain.rule, "DomainSuffix(example.com)");
        assert_eq!(plain.source, "198.18.0.1:5000");
        assert!(!plain.detail.contains("token=abc"));
    }
}
