use std::collections::HashSet;
use std::net::IpAddr;

use mahoro_core::config::RawDns;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};

use crate::panel::listen_address;

pub const FILE_NAME: &str = "dns-overrides.json";
pub const INVALID: &str = "dns_override_invalid";
pub const PROXY_SERVERS_REQUIRED: &str = "dns_override_proxy_servers_required";

#[derive(Clone, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(default, deny_unknown_fields)]
pub struct DnsSettings {
    pub revision: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
    pub entries: DnsEntries,
}

#[derive(Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct DnsPolicyRow {
    pub pattern: String,
    pub servers: Vec<String>,
}

// 未选中与显式 false、零、空列表的含义不同；持久化时也不能补齐未选中的字段。
#[derive(Clone, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "kebab-case", deny_unknown_fields)]
pub struct DnsEntries {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub listen: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ipv6: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ipv6_timeout: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub use_hosts: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub use_system_hosts: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub respect_rules: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub prefer_h3: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cache_algorithm: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cache_max_size: Option<i64>,
    #[serde(
        default,
        deserialize_with = "mode",
        skip_serializing_if = "Option::is_none"
    )]
    pub enhanced_mode: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fake_ip_range: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fake_ip_range6: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fake_ip_ttl: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fake_ip_filter: Option<Vec<String>>,
    #[serde(
        default,
        deserialize_with = "mode",
        skip_serializing_if = "Option::is_none"
    )]
    pub fake_ip_filter_mode: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub default_nameserver: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub nameserver: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub nameserver_policy: Option<Vec<DnsPolicyRow>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fallback: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fallback_lazy_query: Option<bool>,
    #[serde(
        rename = "fallback-filter.geoip",
        skip_serializing_if = "Option::is_none"
    )]
    pub fallback_geoip: Option<bool>,
    #[serde(
        rename = "fallback-filter.geoip-code",
        skip_serializing_if = "Option::is_none"
    )]
    pub fallback_geoip_code: Option<String>,
    #[serde(
        rename = "fallback-filter.geosite",
        skip_serializing_if = "Option::is_none"
    )]
    pub fallback_geosite: Option<Vec<String>>,
    #[serde(
        rename = "fallback-filter.ipcidr",
        skip_serializing_if = "Option::is_none"
    )]
    pub fallback_ipcidr: Option<Vec<String>>,
    #[serde(
        rename = "fallback-filter.domain",
        skip_serializing_if = "Option::is_none"
    )]
    pub fallback_domain: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub proxy_server_nameserver: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub proxy_server_nameserver_policy: Option<Vec<DnsPolicyRow>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub direct_nameserver: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub direct_nameserver_follow_policy: Option<bool>,
}

fn mode<'de, D: serde::Deserializer<'de>>(input: D) -> Result<Option<String>, D::Error> {
    let mut value = Option::<String>::deserialize(input)?;
    if let Some(text) = &mut value {
        text.make_ascii_lowercase();
    }
    Ok(value)
}

impl DnsSettings {
    pub fn initial() -> Self {
        Self {
            revision: "default".into(),
            ..Self::default()
        }
    }

    pub fn is_enabled(&self) -> bool {
        self.enabled.unwrap_or(true)
    }

    pub fn validate(&self) -> Result<(), &'static str> {
        let e = &self.entries;
        if self.revision.is_empty()
            || self.revision.len() > 80
            || e.listen
                .as_ref()
                .is_some_and(|a| !a.is_empty() && (a.len() > 320 || listen_address(a).is_none()))
            || e.cache_algorithm
                .as_deref()
                .is_some_and(|s| !matches!(s, "lru" | "arc"))
            || e.enhanced_mode
                .as_deref()
                .is_some_and(|s| !matches!(s, "normal" | "fake-ip" | "redir-host"))
            || e.fake_ip_filter_mode
                .as_deref()
                .is_some_and(|s| !matches!(s, "blacklist" | "whitelist" | "rule"))
            || [
                e.cache_max_size,
                e.fake_ip_ttl,
                e.ipv6_timeout.map(i64::from),
            ]
            .into_iter()
            .flatten()
            .any(|n| !(0..=i64::from(i32::MAX)).contains(&n))
            || e.fallback_geoip_code
                .as_deref()
                .is_some_and(|s| !valid_item(s, 64))
            || !valid_range(e.fake_ip_range.as_deref(), false)
            || !valid_range(e.fake_ip_range6.as_deref(), true)
            || e.default_nameserver.as_ref().is_some_and(Vec::is_empty)
            || e.nameserver.as_ref().is_some_and(Vec::is_empty)
        {
            return Err(INVALID);
        }
        for list in [
            &e.fake_ip_filter,
            &e.fallback_geosite,
            &e.fallback_ipcidr,
            &e.fallback_domain,
        ]
        .into_iter()
        .flatten()
        {
            if !valid_list(list) {
                return Err(INVALID);
            }
        }
        if e.fallback_ipcidr
            .iter()
            .flatten()
            .any(|s| prefix(s).is_none())
            || e.fallback_domain
                .iter()
                .flatten()
                .any(|s| !valid_pattern(s))
        {
            return Err(INVALID);
        }
        // 每批只保留一组地址。交给 Mahoro 的主上游解析器校验，不能将含域名的普通上游按引导 DNS 校验。
        let mut parser = None;
        let mut servers = |list: &Vec<String>| -> Result<(), &'static str> {
            if !valid_list(list) {
                return Err(INVALID);
            }
            if !list.is_empty() {
                let raw = parser.get_or_insert_with(RawDns::default);
                raw.nameserver.clone_from(list);
                raw.validate_nameservers().map_err(|_| INVALID)?;
            }
            Ok(())
        };
        for list in [
            &e.default_nameserver,
            &e.nameserver,
            &e.fallback,
            &e.proxy_server_nameserver,
            &e.direct_nameserver,
        ]
        .into_iter()
        .flatten()
        {
            servers(list)?;
        }
        for policy in [&e.nameserver_policy, &e.proxy_server_nameserver_policy]
            .into_iter()
            .flatten()
        {
            if policy.len() > 256 {
                return Err(INVALID);
            }
            let mut seen = HashSet::with_capacity(policy.len());
            for row in policy {
                if !valid_item(&row.pattern, 2048)
                    || !seen.insert(&row.pattern)
                    || row.servers.is_empty()
                {
                    return Err(INVALID);
                }
                servers(&row.servers)?;
            }
        }
        Ok(())
    }
}

fn valid_item(s: &str, limit: usize) -> bool {
    !s.is_empty() && s.len() <= limit && s.trim() == s && !s.contains(['\0', '\r', '\n'])
}

fn valid_list(list: &[String]) -> bool {
    list.len() <= 256 && list.iter().all(|s| valid_item(s, 2048))
}

pub(crate) fn valid_pattern(s: &str) -> bool {
    !s.is_empty()
        && s != "+"
        && s.split('.').enumerate().all(|(index, label)| {
            (index == 0 || !label.is_empty())
                && (!label.contains('+') || (index == 0 && label == "+"))
                && (!label.contains('*') || label == "*")
        })
}

fn prefix(s: &str) -> Option<(IpAddr, u8)> {
    let (address, bits) = s.split_once('/')?;
    if !bits.bytes().all(|b| b.is_ascii_digit()) || (bits.len() > 1 && bits.starts_with('0')) {
        return None;
    }
    let address = address.parse::<IpAddr>().ok()?;
    let width: u8 = if address.is_ipv4() { 32 } else { 128 };
    Some((address, width.checked_sub(bits.parse().ok()?)?))
}

fn valid_range(value: Option<&str>, ipv6: bool) -> bool {
    let Some(value) = value.filter(|s| !s.is_empty()) else {
        return true;
    };
    prefix(value).is_some_and(|(addr, host_bits)| {
        host_bits >= 3 && addr.is_ipv6() == ipv6 && addr.to_canonical() == addr
    })
}

pub fn has_system_dns<'a>(servers: impl IntoIterator<Item = &'a str>) -> bool {
    servers.into_iter().any(|s| {
        matches!(s, "system" | "dhcp://system")
            || s.split_once(':')
                .is_some_and(|(scheme, _)| scheme.eq_ignore_ascii_case("system"))
    })
}

fn section<'a>(
    doc: &'a mut Map<String, Value>,
    key: &str,
) -> Result<&'a mut Map<String, Value>, &'static str> {
    let value = doc.entry(key).or_insert(Value::Null);
    if value.is_null() {
        *value = Value::Object(Map::new());
    }
    value.as_object_mut().ok_or(INVALID)
}

fn merge(dns: &mut Map<String, Value>, entries: &DnsEntries) -> Result<(), &'static str> {
    macro_rules! replace {
        ($($field:ident => $key:literal),+ $(,)?) => {
            $(if let Some(value) = &entries.$field {
                dns.insert($key.into(), json!(value));
            })+
        };
    }
    replace! {
        listen => "listen",
        ipv6 => "ipv6",
        ipv6_timeout => "ipv6-timeout",
        use_hosts => "use-hosts",
        use_system_hosts => "use-system-hosts",
        respect_rules => "respect-rules",
        prefer_h3 => "prefer-h3",
        cache_algorithm => "cache-algorithm",
        cache_max_size => "cache-max-size",
        enhanced_mode => "enhanced-mode",
        fake_ip_range => "fake-ip-range",
        fake_ip_range6 => "fake-ip-range6",
        fake_ip_ttl => "fake-ip-ttl",
        fake_ip_filter => "fake-ip-filter",
        fake_ip_filter_mode => "fake-ip-filter-mode",
        default_nameserver => "default-nameserver",
        nameserver => "nameserver",
        fallback => "fallback",
        fallback_lazy_query => "fallback-lazy-query",
        proxy_server_nameserver => "proxy-server-nameserver",
        direct_nameserver => "direct-nameserver",
        direct_nameserver_follow_policy => "direct-nameserver-follow-policy",
    }
    for (key, value) in [
        ("geoip", entries.fallback_geoip.map(Value::from)),
        (
            "geoip-code",
            entries.fallback_geoip_code.as_deref().map(Value::from),
        ),
        (
            "geosite",
            entries.fallback_geosite.as_ref().map(|v| json!(v)),
        ),
        ("ipcidr", entries.fallback_ipcidr.as_ref().map(|v| json!(v))),
        ("domain", entries.fallback_domain.as_ref().map(|v| json!(v))),
    ] {
        if let Some(value) = value {
            section(dns, "fallback-filter")?.insert(key.into(), value);
        }
    }
    for (key, rows) in [
        ("nameserver-policy", &entries.nameserver_policy),
        (
            "proxy-server-nameserver-policy",
            &entries.proxy_server_nameserver_policy,
        ),
    ] {
        if let Some(rows) = rows {
            let policy = rows
                .iter()
                .map(|row| (row.pattern.clone(), json!(row.servers)))
                .collect();
            dns.insert(key.into(), Value::Object(policy));
        }
    }
    Ok(())
}

pub fn apply(
    doc: &mut Map<String, Value>,
    settings: &DnsSettings,
    selected: bool,
    append_system: bool,
    reserved: &HashSet<u16>,
) -> Result<(), &'static str> {
    let active = selected && settings.is_enabled();
    if active {
        settings.validate()?;
    }
    let dns = section(doc, "dns")?;
    dns.insert("listen-routing-mark".into(), 0.into());
    if dns.get("enable").and_then(Value::as_bool) != Some(true) {
        dns.insert("enable".into(), true.into());
        dns.insert("enhanced-mode".into(), "fake-ip".into());
    }
    let e = &settings.entries;
    if active {
        merge(dns, e)?;
        if (e.respect_rules.is_some()
            || e.proxy_server_nameserver.is_some()
            || e.proxy_server_nameserver_policy.is_some())
            && dns
                .get("proxy-server-nameserver")
                .and_then(Value::as_array)
                .is_none_or(Vec::is_empty)
            && (dns.get("respect-rules").and_then(Value::as_bool) == Some(true)
                || dns
                    .get("proxy-server-nameserver-policy")
                    .and_then(Value::as_object)
                    .is_some_and(|p| !p.is_empty()))
        {
            return Err(PROXY_SERVERS_REQUIRED);
        }
    }
    if (!active || e.listen.is_none())
        && let Some(Value::String(addr)) = dns.get_mut("listen")
        && listen_address(addr).is_none_or(|(_, port)| reserved.contains(&port))
    {
        addr.clear();
    }
    for key in ["nameserver", "default-nameserver"] {
        let servers = dns.entry(key).or_insert(Value::Null);
        if servers.is_null() || servers.as_array().is_some_and(Vec::is_empty) {
            *servers = if key == "nameserver" {
                json!(["https://doh.pub/dns-query", "tls://223.5.5.5:853"])
            } else {
                json!(["114.114.114.114", "223.5.5.5", "8.8.8.8", "1.0.0.1"])
            };
        }
        let list = servers.as_array_mut().ok_or(INVALID)?;
        if key == "nameserver"
            && selected
            && append_system
            && !has_system_dns(list.iter().filter_map(Value::as_str))
        {
            list.push("system://".into());
        }
    }
    if dns
        .get("enhanced-mode")
        .and_then(Value::as_str)
        .is_some_and(|s| s.eq_ignore_ascii_case("fake-ip"))
        && ["fake-ip-range", "fake-ip-range6"].iter().all(|k| {
            dns.get(*k)
                .and_then(Value::as_str)
                .is_none_or(str::is_empty)
        })
    {
        dns.insert("fake-ip-range".into(), "198.18.0.1/16".into());
    }
    Ok(())
}
