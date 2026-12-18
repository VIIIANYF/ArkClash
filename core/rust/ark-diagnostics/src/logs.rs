use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, LazyLock};
use std::thread;
use std::time::Duration;

pub use mahoro_common::constant::LogLevel;
use mahoro_common::go_url;
use mahoro_core::logging::{self, LogObserver};
use parking_lot::Mutex;
use percent_encoding::percent_decode_str;
use regex::Regex;
use serde::Serialize;
use tokio::sync::{Notify, mpsc, oneshot};
use tokio::time::{Instant, sleep_until};
use tokio_util::sync::CancellationToken;

use crate::{Header, QUEUE_LIMIT, diagnostic_id, now_ms};

static LOG_TAG_PREFIX_PATTERN: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?s)^\[([^\]]+)\] (.+)$").unwrap());
static LOG_SAFE_TAG_PATTERN: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^[A-Za-z0-9 _.-]{1,24}$").unwrap());
static LOG_ROUTE_PATTERN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r"^((?:\[[^\]]+\]|[^\t\n\f\r \[\]()]+):[0-9]+|mihomo|Mahoro)(?:\((.*)\))? --> ([^\t\n\f\r ]+) (?:(?:match (.+?)|(doesn't match any rule)) )?using (.+)$",
    )
    .unwrap()
});
static LOG_DIAL_PATTERN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r"(?s)^dial (.+?) (?:\(match (.+?)\) )?((?:\[[^\]]+\]|[^\t\n\f\r \[\]()]+):[0-9]+|mihomo|Mahoro)(?:\((.*)\))? --> ([^\t\n\f\r ]+) error: (.+)$",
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
        r#"(?i)(?-u:\b)(authorization|(?:access[_-]?)?token|password|passwd|pwd|(?:controller[_-]?)?secret|private_key|preshared_key|api[_-]?key|access[_-]?key|auth)["']?\s*[:=]\s*(?:basic\s+)?(?:"(?:\\.|[^"\\])*"?|'(?:\\.|[^'\\])*'?|\S+)"#,
    )
    .unwrap()
});
static LOG_BEARER_PATTERN: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)(?-u:\b)bearer[\t\n\f\r ]+[^\t\n\f\r ]+").unwrap());
static LOG_URL_PATTERN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"([A-Za-z][A-Za-z0-9+.-]*)://(?:\[[^\]\s]*\]|[^\s"'<>)\]])+"#).unwrap()
});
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

#[derive(Clone, Default, PartialEq, Eq, Serialize)]
pub struct LogText {
    pub event: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub tag: String,
    pub message: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub reason: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub target: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub source: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub rule: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub proxy: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub detail: String,
}

/// 长度以字节计；截断位置向前对齐到完整码位。
pub fn truncate_log_utf8(text: &str, max_bytes: i64) -> &str {
    let limit = usize::try_from(max_bytes).unwrap_or_default();
    &text[..text.floor_char_boundary(limit)]
}

pub(crate) fn clean_log_field(raw: &str, limit: i64) -> String {
    let Ok(limit) = usize::try_from(limit) else {
        return "…".to_owned();
    };
    let mut text = String::with_capacity(raw.len().min(limit));
    for word in raw
        .split(|c: char| c.is_control() || c.is_whitespace())
        .filter(|s| !s.is_empty())
    {
        if !text.is_empty() && text.len() < limit {
            text.push(' ');
        }
        let remaining = limit - text.len();
        text.push_str(&word[..word.floor_char_boundary(remaining)]);
        if word.len() > remaining {
            text.push('…');
            break;
        }
    }
    text
}

// Go 的单字符小写把 İ 归入 i，正则的 Unicode 简单折叠不包含这对字符。
static WIREGUARD_DUMP: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)pr[iİ]vate_key=|preshared_key=|w[iİ]reguard [iİ]pc conf").unwrap()
});

pub(crate) fn is_credential_key(key: &str) -> bool {
    LOG_SENSITIVE_TEMPLATE_PATTERN.is_match(key)
        || key.eq_ignore_ascii_case("pwd")
        || key.eq_ignore_ascii_case("passwd")
}

pub fn plain_log_text(raw: &str, max_bytes: i64) -> String {
    if WIREGUARD_DUMP.is_match(raw) {
        return "WireGuard IPC config updated".to_owned();
    }
    let text = LOG_AGE_KEY_PATTERN.replace_all(raw, "AGE-SECRET-KEY-…");
    let text = LOG_BEARER_PATTERN.replace_all(&text, "Bearer …");
    let text = LOG_SECRET_KV_PATTERN.replace_all(&text, "${1}=…");
    clean_log_field(&text, max_bytes)
}

pub fn sanitize_event_field(raw: &str, home_dir: &str, limit: i64) -> String {
    if raw.is_empty() {
        String::new()
    } else if !home_dir.is_empty() && raw.contains(home_dir) {
        plain_log_text(&raw.replace(home_dir, "~"), limit)
    } else {
        plain_log_text(raw, limit)
    }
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

pub fn sanitize_log_text(raw: &str) -> String {
    if WIREGUARD_DUMP.is_match(raw) {
        return "WireGuard IPC config updated".to_owned();
    }
    let mapped = if raw.chars().any(char::is_control) {
        std::borrow::Cow::Owned(raw.replace(char::is_control, " "))
    } else {
        std::borrow::Cow::Borrowed(raw)
    };
    let t1 = LOG_AGE_KEY_PATTERN.replace_all(&mapped, "AGE-SECRET-KEY-…");
    let t2 = LOG_URL_PATTERN.replace_all(&t1, "${1}://…");
    let t3 = LOG_BEARER_PATTERN.replace_all(&t2, "Bearer …");
    let t4 = LOG_SECRET_KV_PATTERN.replace_all(&t3, "${1}=…");
    let t5 = LOG_USER_INFO_PATTERN.replace_all(&t4, "…");
    let t6 = LOG_LOOKUP_HOST_PATTERN.replace_all(&t5, "lookup …");
    let t7 = mask_log_addresses(&t6);
    if t7.trim() == "…" {
        return String::new();
    }
    clean_log_field(&t7, 256)
}

/// DNS 只显示协议、主机和公共路径，解析失败时不能回退到带凭据的原文。
pub fn sanitize_dns_upstream(raw: &str) -> String {
    let trimmed = clean_log_field(raw, 192);
    if !trimmed.contains("://") {
        let stripped = LOG_USER_INFO_PATTERN.replace_all(&trimmed, "…");
        return plain_log_text(&stripped, 192);
    }
    if trimmed.ends_with('…') {
        // 截断点可能在 userinfo 与 @ 之间，不能把凭据前缀误当成主机名。
        return "…".to_owned();
    }
    let Ok(parts) = go_url::parse(&trimmed) else {
        return "…".to_owned();
    };
    let scheme = parts.scheme;
    if scheme.is_empty() {
        return "…".to_owned();
    }
    if scheme == "system" {
        return "system://".to_owned();
    }
    if parts.host.is_empty() {
        return format!("{scheme}://…");
    }
    let host = percent_decode_str(parts.host).decode_utf8_lossy();
    let path = percent_decode_str(parts.path).decode_utf8_lossy();
    let path = match path.as_ref() {
        "" | "/" | "/dns-query" => path.as_ref(),
        _ => "/…",
    };
    format!("{scheme}://{host}{path}")
}

#[derive(Clone, Copy)]
struct LogPolicy {
    redact: bool,
}

impl LogPolicy {
    fn free_text(self, raw: &str) -> String {
        if self.redact {
            sanitize_log_text(raw)
        } else {
            plain_log_text(raw, 512)
        }
    }

    fn address(self, raw: &str, max_bytes: i64) -> String {
        let text = plain_log_text(raw, max_bytes);
        if self.redact {
            mask_log_addresses(&text)
        } else {
            text
        }
    }

    fn dns_upstream(self, raw: &str) -> String {
        if self.redact {
            sanitize_dns_upstream(raw)
        } else {
            plain_log_text(raw, 192)
        }
    }
}

fn normalize_dial_rule(raw: &str) -> String {
    let cleaned = plain_log_text(raw, 160);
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
    let tail = payload[idx + " error: ".len()..].to_ascii_lowercase();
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
    let tag = plain_log_text(&tagged[1], 24);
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
    let mut rule = plain_log_text(m.get(4).map_or("", |g| g.as_str()), 160);
    if rule.is_empty() {
        rule = clean_log_field(m.get(5).map_or("", |g| g.as_str()), 160);
    }
    let proxy = plain_log_text(&m[6], 160);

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
    let tag = plain_log_text(&tagged[1], 24);
    let Some(m) = LOG_DIAL_PATTERN.captures(&tagged[2]) else {
        return LogText {
            event: "dial_failed".to_owned(),
            tag,
            message: format!("Connection failed: {reason}"),
            reason: reason.to_owned(),
            ..Default::default()
        };
    };
    let proxy = plain_log_text(&m[1], 160);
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
    let mut text = if policy.redact && LOG_SENSITIVE_TEMPLATE_PATTERN.is_match(template) {
        String::new()
    } else {
        policy.free_text(payload)
    };
    if text.is_empty() {
        text.push_str(literal);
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

pub fn describe_log_text(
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

// Mahoro 只接受一个进程级观察者。生命周期告警窗口与 boot 采集共用它，
// 换手时只替换不可变分发表；同步回调不取注册锁，不做正则、磁盘或阻塞投递。
#[derive(Clone)]
struct Sink {
    level: LogLevel,
    callback: Arc<LogObserver>,
}

static SINKS: Mutex<Vec<Sink>> = Mutex::new(Vec::new());

pub(crate) struct Registration(Arc<LogObserver>);

impl Registration {
    pub(crate) fn new(level: LogLevel, callback: Arc<LogObserver>) -> Self {
        let mut sinks = SINKS.lock();
        sinks.push(Sink {
            level,
            callback: callback.clone(),
        });
        install(&sinks);
        Self(callback)
    }

    fn replace(&mut self, level: LogLevel, callback: Arc<LogObserver>) {
        let mut sinks = SINKS.lock();
        let entry = sinks
            .iter_mut()
            .find(|s| Arc::ptr_eq(&s.callback, &self.0))
            .unwrap();
        entry.level = level;
        entry.callback = callback.clone();
        self.0 = callback;
        install(&sinks);
    }
}

impl Drop for Registration {
    fn drop(&mut self) {
        let mut sinks = SINKS.lock();
        sinks.retain(|s| !Arc::ptr_eq(&s.callback, &self.0));
        install(&sinks);
    }
}

fn install(sinks: &[Sink]) {
    let Some(minimum) = sinks.iter().map(|sink| sink.level).min_by_key(|l| *l as u8) else {
        logging::set_log_observer(LogLevel::Silent, None);
        return;
    };
    let sinks = sinks.to_vec();
    logging::set_log_observer(
        minimum,
        Some(Arc::new(move |item| {
            for sink in &sinks {
                if item.level as u8 >= sink.level as u8 {
                    (sink.callback)(item);
                }
            }
        })),
    );
}

static FORMAT_ARGUMENT: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"\{[^{}]*\}|%[-+0-9.#]*[a-zA-Z]").unwrap());

/// 仅接收编译期模板。自由正文应使用 Mahoro 的 "{}"，绝不能把正文当作安全字面量。
pub fn describe_log(template: &'static str, payload: &str) -> LogText {
    describe_record(template, payload, true)
}

pub(crate) fn describe_record(template: &'static str, payload: &str, redact: bool) -> LogText {
    if matches!(template, "" | "{}" | "%s" | "%v" | "dynamic") {
        return describe_component_log(payload, LogPolicy { redact });
    }
    let template = if template.contains('{') {
        FORMAT_ARGUMENT.replace_all(template, "%s")
    } else {
        std::borrow::Cow::Borrowed(template)
    };
    let mut literal = FORMAT_ARGUMENT.replace_all(&template, "…");
    if literal.contains("://") || LOG_SECRET_KV_PATTERN.is_match(&literal) {
        literal = std::borrow::Cow::Owned(sanitize_log_text(&literal));
    }
    describe_log_text(&template, payload, &literal, redact)
}

pub(crate) struct RawLog {
    pub level: LogLevel,
    pub template: &'static str,
    pub message: String,
}

impl From<logging::LogRecord<'_>> for RawLog {
    fn from(item: logging::LogRecord<'_>) -> Self {
        Self {
            level: item.level,
            template: if item.template.len() <= 512 {
                item.template
            } else {
                ""
            },
            message: truncate_log_utf8(item.message, 1024).to_owned(),
        }
    }
}

pub const LOG_LIMIT: usize = 5000;

#[derive(Serialize)]
pub struct LogRecord {
    pub id: String,
    pub time: i64,
    pub level: &'static str,
    #[serde(flatten)]
    pub text: LogText,
}

#[derive(Serialize)]
pub struct LogFrame {
    #[serde(flatten)]
    pub header: Header,
    pub logs: Vec<Arc<LogRecord>>,
}

#[derive(Default)]
struct History {
    epoch: u64,
    count: u64,
    records: VecDeque<Arc<LogRecord>>,
    dropped: Arc<AtomicU64>,
    // 尚未读走的首帧由采集器持有，清空或停机时可立即释放。
    initial: HashMap<Arc<str>, LogFrame>,
}

struct Ring {
    boot: Arc<str>,
    state: Mutex<History>,
    changed: Notify,
    stopped: CancellationToken,
}

impl Ring {
    fn collect(&self, mut rx: mpsc::Receiver<Input>) {
        while let Some(input) = rx.blocking_recv() {
            if self.stopped.is_cancelled() {
                return;
            }
            let (epoch, redact, item) = match input {
                Input::Log(epoch, redact, item) => (epoch, redact, item),
                Input::Stop => return,
                Input::Flush(tx) => {
                    let _ = tx.send(());
                    continue;
                }
            };
            let record = Arc::new(LogRecord {
                id: diagnostic_id(),
                time: now_ms(),
                level: item.level.as_str(),
                text: describe_record(item.template, &item.message, redact),
            });
            let mut history = self.state.lock();
            if epoch != history.epoch || self.stopped.is_cancelled() {
                continue;
            }
            if history.records.len() == LOG_LIMIT {
                history.records.pop_front();
            }
            history.records.push_back(record);
            history.count += 1;
            drop(history);
            self.changed.notify_waiters();
        }
    }

    fn subscribe(self: &Arc<Self>) -> LogSession {
        let id: Arc<str> = diagnostic_id().into();
        let mut history = self.state.lock();
        let session = LogSession {
            ring: self.clone(),
            id: id.clone(),
            epoch: history.epoch,
            cursor: history.count,
            seq: 0,
            dropped: 0,
            next: Instant::now(),
        };
        let initial = session.frame(&history, "snapshot", 0);
        history.initial.insert(id, initial);
        session
    }
}

enum Input {
    Log(u64, bool, RawLog),
    Flush(oneshot::Sender<()>),
    Stop,
}

struct Collector {
    ring: Arc<Ring>,
    tx: mpsc::Sender<Input>,
    registration: Registration,
    worker: thread::JoinHandle<()>,
    redact: bool,
}

fn observer(
    tx: mpsc::Sender<Input>,
    epoch: u64,
    dropped: Arc<AtomicU64>,
    redact: bool,
) -> Arc<LogObserver> {
    Arc::new(move |item| {
        if let Ok(permit) = tx.try_reserve() {
            permit.send(Input::Log(epoch, redact, item.into()));
        } else {
            dropped.fetch_add(1, Ordering::Relaxed);
        }
    })
}

impl Collector {
    fn start(boot: &str, level: LogLevel, redact: bool) -> Self {
        let ring = Arc::new(Ring {
            boot: boot.into(),
            state: Mutex::default(),
            changed: Notify::new(),
            stopped: CancellationToken::new(),
        });
        let (tx, rx) = mpsc::channel(QUEUE_LIMIT);
        let sink = ring.clone();
        let worker = thread::spawn(move || sink.collect(rx));
        let callback = observer(tx.clone(), 0, ring.state.lock().dropped.clone(), redact);
        Self {
            registration: Registration::new(level, callback),
            worker,
            ring,
            tx,
            redact,
        }
    }

    fn update(&mut self, level: LogLevel, redact: bool, clear: bool) {
        let mut history = self.ring.state.lock();
        if clear {
            *history = History {
                epoch: history.epoch + 1,
                ..History::default()
            };
        }
        self.redact = redact;
        let sink = observer(
            self.tx.clone(),
            history.epoch,
            history.dropped.clone(),
            redact,
        );
        self.registration.replace(level, sink);
        drop(history);
        if clear {
            self.ring.changed.notify_waiters();
        }
    }

    fn stop(self) {
        self.ring.stopped.cancel();
        drop(self.registration);
        // flush 可能还持有发送端；即使通道不断开也须唤醒空闲消费者。
        let _ = self.tx.try_send(Input::Stop);
        drop(self.tx);
        let _ = self.worker.join();
        *self.ring.state.lock() = History::default();
    }
}

struct Settings {
    level: LogLevel,
    collector: Option<Collector>,
}

pub struct LogCapture(Mutex<Settings>);

impl Default for LogCapture {
    fn default() -> Self {
        Self(Mutex::new(Settings {
            level: LogLevel::Error,
            collector: None,
        }))
    }
}

impl Drop for LogCapture {
    fn drop(&mut self) {
        self.stop();
    }
}

impl LogCapture {
    /// 同一 boot 热切换仅更新后续投递的策略，离页不影响采集。
    pub fn configure(&self, boot_id: &str, capture: bool, redact: bool) {
        let mut settings = self.0.lock();
        let level = settings.level;
        if capture
            && let Some(c) = &mut settings.collector
            && c.ring.boot.as_ref() == boot_id
        {
            if c.redact != redact {
                c.update(level, redact, false);
            }
            return;
        }
        if let Some(old) = settings.collector.take() {
            old.stop();
        }
        if capture {
            settings.collector = Some(Collector::start(boot_id, level, redact));
        }
    }

    pub fn set_level(&self, level: LogLevel) {
        let mut settings = self.0.lock();
        if settings.level != level {
            settings.level = level;
            if let Some(c) = &mut settings.collector {
                c.update(level, c.redact, false);
            }
        }
    }

    pub fn clear(&self) {
        let mut settings = self.0.lock();
        let level = settings.level;
        if let Some(c) = &mut settings.collector {
            c.update(level, c.redact, true);
        }
    }

    pub fn stop(&self) {
        if let Some(c) = self.0.lock().collector.take() {
            c.stop();
        }
    }

    pub fn subscribe(&self) -> Option<LogSession> {
        self.0.lock().collector.as_ref().map(|c| c.ring.subscribe())
    }

    pub fn len(&self) -> usize {
        self.0
            .lock()
            .collector
            .as_ref()
            .map_or(0, |c| c.ring.state.lock().records.len())
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// 等待已接收的记录入环；采集退休也会唤醒等待者。
    pub async fn flush(&self) {
        let queue = self.0.lock().collector.as_ref().map(|c| c.tx.clone());
        if let Some(queue) = queue {
            let (tx, rx) = oneshot::channel();
            if queue.send(Input::Flush(tx)).await.is_ok() {
                let _ = rx.await;
            }
        }
    }
}

pub struct LogSession {
    ring: Arc<Ring>,
    id: Arc<str>,
    epoch: u64,
    cursor: u64,
    seq: u64,
    dropped: u64,
    next: Instant,
}

impl Drop for LogSession {
    fn drop(&mut self) {
        if self.seq == 0 {
            self.ring.state.lock().initial.remove(&self.id);
        }
    }
}

impl LogSession {
    pub fn cancellation(&self) -> CancellationToken {
        self.ring.stopped.child_token()
    }

    fn frame(&self, history: &History, kind: &'static str, skip: usize) -> LogFrame {
        LogFrame {
            header: Header {
                r#type: "logs",
                kind,
                boot_id: self.ring.boot.clone(),
                config_revision: 0,
                session_id: self.id.clone(),
                seq: self.seq + 1,
                sampled_at: now_ms(),
                dropped: self.dropped + history.dropped.load(Ordering::Relaxed),
                evicted: history.count - history.records.len() as u64,
            },
            logs: history.records.range(skip..).cloned().collect(),
        }
    }

    /// 每个订阅只持有自己的游标；落后超过队列上限时回到同一份有界快照。
    pub async fn next_frame(&mut self) -> Option<LogFrame> {
        loop {
            let changed = self.ring.changed.notified();
            let due = {
                let mut history = self.ring.state.lock();
                if self.ring.stopped.is_cancelled() {
                    return None;
                }
                let now = Instant::now();
                let cleared = self.epoch != history.epoch;
                if self.seq == 0 || cleared || (self.cursor != history.count && now >= self.next) {
                    let frame = if cleared {
                        self.epoch = history.epoch;
                        self.dropped = 0;
                        self.cursor = history.count;
                        self.frame(
                            &history,
                            if self.seq == 0 { "snapshot" } else { "reset" },
                            0,
                        )
                    } else if self.seq == 0 {
                        history.initial.remove(&self.id)?
                    } else {
                        let pending = history.count - self.cursor;
                        self.cursor = history.count;
                        if pending > QUEUE_LIMIT as u64 {
                            self.dropped += pending;
                            self.frame(&history, "reset", 0)
                        } else {
                            self.frame(&history, "delta", history.records.len() - pending as usize)
                        }
                    };
                    self.seq += 1;
                    self.next = now + Duration::from_secs(1);
                    return Some(frame);
                }
                self.cursor != history.count
            };
            tokio::select! {
                biased;
                _ = self.ring.stopped.cancelled() => return None,
                _ = changed => {},
                _ = sleep_until(self.next), if due => {},
            }
        }
    }
}
