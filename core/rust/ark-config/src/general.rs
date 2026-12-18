use std::collections::{BTreeMap, HashMap, HashSet};
use std::net::IpAddr;
use std::sync::LazyLock;

use mahoro_core::config::{RawConfig, RawDns};
use mahoro_core::tunnel::Tunnel;
use serde::Deserialize;
use serde_json::{Map, Value, json};
use url::Url;

use crate::dns::{DnsSettings, has_system_dns, valid_pattern};
use crate::panel::{
    INTERNAL_CONTROLLER_PORT, PANEL_PORT, PanelEndpoint, resolve_panel, valid_secret,
};
use crate::{GeneralSettings, Ports};

pub const FILE_NAME: &str = "general-settings.json";
pub const INVALID: &str = "general_settings_invalid";
pub const APPLY_FAILED: &str = "general_settings_apply_failed";

type Hosts = BTreeMap<String, Vec<String>>;

impl Ports {
    pub fn values(&self) -> [i32; 5] {
        [self.mixed, self.http, self.socks, self.redir, self.tproxy]
    }
}

pub(crate) fn valid_text(value: &str, limit: usize) -> bool {
    value.len() <= limit && value.trim() == value && !value.chars().any(char::is_control)
}

fn valid_url(value: &str) -> bool {
    valid_text(value, 2048)
        && !value.contains([' ', '\\'])
        && value
            .split_once("://")
            .is_some_and(|(_, rest)| !rest.starts_with('/'))
        && Url::parse(value).is_ok_and(|u| matches!(u.scheme(), "http" | "https") && u.has_host())
}

fn valid_host(value: &str) -> bool {
    !value.is_empty() && valid_text(value, 512) && !value.contains([' ', '/', ':', '?', '#', '@'])
}

fn validate_hosts(hosts: &Hosts) -> Result<(), &'static str> {
    if hosts.len() > 256 {
        return Err(INVALID);
    }
    let mut aliases = HashMap::with_capacity(hosts.len());
    for (name, values) in hosts {
        if !valid_host(name) || !valid_pattern(name) || !(1..=32).contains(&values.len()) {
            return Err(INVALID);
        }
        let alias = match values.as_slice() {
            [value] if value.parse::<IpAddr>().is_err() => {
                let target = value.trim_matches('.');
                if !valid_host(value) || !target.contains('.') {
                    return Err(INVALID);
                }
                Some(target.to_lowercase())
            }
            [_] => None,
            _ if values.iter().all(|v| v.parse::<IpAddr>().is_ok()) => None,
            _ => return Err(INVALID),
        };
        if aliases.insert(name.to_lowercase(), alias).is_some() {
            return Err(INVALID);
        }
    }
    // 先沿当前路径查环，再标记整条路径，避免在长别名链上反复遍历。
    let mut visited = HashMap::new();
    for start in aliases.keys() {
        let mut current = start;
        while let Some(Some(next)) = aliases.get(current) {
            if let Some(previous) = visited.insert(current, start) {
                if previous == start {
                    return Err(INVALID);
                }
                break;
            }
            current = next;
        }
    }
    Ok(())
}

fn merge_hosts(base: &mut Map<String, Value>, overrides: &Hosts) {
    let names: HashSet<_> = overrides.keys().map(|s| s.to_lowercase()).collect();
    base.retain(|name, _| !names.contains(&name.to_lowercase()));
    base.extend(
        overrides
            .iter()
            .map(|(name, values)| (name.clone(), json!(values))),
    );
}

impl GeneralSettings {
    pub fn level(&self) -> &str {
        match self.log_level.as_str() {
            "debug" | "info" | "warning" | "error" | "silent" => &self.log_level,
            _ => "error",
        }
    }

    pub fn validate(&self) -> Result<(), &'static str> {
        if self.revision.is_empty()
            || !valid_text(&self.revision, 96)
            || !valid_text(&self.user_agent, 512)
            || self.user_agents.len() > 64
            || !matches!(
                self.delay_timeout,
                500 | 1000 | 2000 | 3000 | 5000 | 8000 | 10000
            )
            || self.level() != self.log_level
            || (!self.controller_secret.is_empty() && !valid_secret(&self.controller_secret))
        {
            return Err(INVALID);
        }
        let mut seen = HashSet::with_capacity(self.user_agents.len());
        for agent in &self.user_agents {
            if agent.is_empty() || !valid_text(agent, 512) || !seen.insert(agent) {
                return Err(INVALID);
            }
        }
        if let Some(ports) = &self.ports {
            let values = ports.values();
            if ports.mixed == 0 {
                return Err(INVALID);
            }
            for (index, &port) in values.iter().enumerate() {
                if port != 0
                    && (!(1024..=49151).contains(&port)
                        || values[..index].contains(&port)
                        || port == i32::from(INTERNAL_CONTROLLER_PORT)
                        || (!self.controller_secret.is_empty() && port == i32::from(PANEL_PORT)))
                {
                    return Err(INVALID);
                }
            }
        }
        if let Some(a) = &self.authentication
            && (!valid_text(&a.username, 128)
                || !valid_text(&a.password, 512)
                || a.username.contains(':')
                || (a.enabled && (a.username.is_empty() || a.password.is_empty())))
        {
            return Err(INVALID);
        }
        if let Some(o) = &self.core_overrides
            && (o.test_url.as_deref().is_some_and(|url| !valid_url(url))
                || o.geodata_loader
                    .as_deref()
                    .is_some_and(|s| !matches!(s, "standard" | "memconservative")))
        {
            return Err(INVALID);
        }
        if let Some(hosts) = &self.hosts {
            validate_hosts(hosts)?;
        }
        Ok(())
    }

    pub fn apply(&self, doc: &mut Map<String, Value>) -> Result<(), &'static str> {
        self.validate()?;
        if let Some(hosts) = self.hosts.as_ref().filter(|h| !h.is_empty()) {
            let base = doc.entry("hosts").or_insert(Value::Null);
            if base.is_null() {
                *base = Value::Object(Map::new());
            }
            merge_hosts(base.as_object_mut().ok_or(APPLY_FAILED)?, hosts);
        }
        doc.insert("log-level".into(), self.level().into());
        if !self.user_agent.is_empty() {
            doc.insert("global-ua".into(), self.user_agent.clone().into());
        }
        if let Some(ports) = &self.ports {
            let keys = [
                "mixed-port",
                "port",
                "socks-port",
                "redir-port",
                "tproxy-port",
            ];
            for (key, port) in keys.into_iter().zip(ports.values()) {
                doc.insert(key.into(), port.into());
            }
        }
        if let Some(auth) = &self.authentication {
            let entries = if auth.enabled {
                vec![Value::String(format!(
                    "{}:{}",
                    auth.username, auth.password
                ))]
            } else {
                Vec::new()
            };
            doc.insert("authentication".into(), Value::Array(entries));
            doc.insert("skip-auth-prefixes".into(), Value::Array(Vec::new()));
        }
        doc.insert(
            "unified-delay".into(),
            self.effective_unified_delay().into(),
        );
        if let Some(o) = &self.core_overrides {
            if let Some(value) = o.tcp_concurrent {
                doc.insert("tcp-concurrent".into(), value.into());
            }
            if let Some(value) = o.ipv6 {
                doc.insert("ipv6".into(), value.into());
            }
            if let Some(value) = &o.geodata_loader {
                doc.insert("geodata-loader".into(), value.clone().into());
            }
        }
        Ok(())
    }

    pub fn effective_unified_delay(&self) -> bool {
        self.core_overrides
            .as_ref()
            .and_then(|o| o.unified_delay)
            .unwrap_or(true)
    }
}

/// 脚本执行后、常规覆写前采集。只保留热更新需要的字段，不持有整份订阅或解析器缓存。
pub struct GeneralBaseline {
    global_ua: String,
    tcp_concurrent: bool,
    ipv6: bool,
    geodata_loader: String,
    hosts: Map<String, Value>,
    controller: String,
    controller_secret: String,
    pub store_fake_ip: bool,
    pub dns_already_has_system: bool,
    selected: bool,
    dns: Option<RawDns>,
}

impl GeneralBaseline {
    pub fn capture(
        doc: &Map<String, Value>,
        settings: &DnsSettings,
        selected: bool,
    ) -> Result<Self, &'static str> {
        static DEFAULT_UA: LazyLock<String> = LazyLock::new(|| RawConfig::default().global_ua);
        let hosts = match doc.get("hosts") {
            None | Some(Value::Null) => Map::new(),
            Some(Value::Object(hosts)) => hosts.clone(),
            _ => return Err(APPLY_FAILED),
        };
        let dns_already_has_system = if selected
            && settings.is_enabled()
            && let Some(servers) = &settings.entries.nameserver
        {
            has_system_dns(servers.iter().map(String::as_str))
        } else {
            let servers = doc
                .get("dns")
                .and_then(|d| d.get("nameserver"))
                .and_then(Value::as_array);
            has_system_dns(servers.into_iter().flatten().filter_map(Value::as_str))
        };
        let text = |key: &str| doc.get(key).and_then(Value::as_str);
        Ok(Self {
            global_ua: text("global-ua")
                .unwrap_or_else(|| DEFAULT_UA.as_str())
                .into(),
            tcp_concurrent: doc
                .get("tcp-concurrent")
                .and_then(Value::as_bool)
                .unwrap_or(false),
            ipv6: doc.get("ipv6").and_then(Value::as_bool).unwrap_or(true),
            geodata_loader: text("geodata-loader").unwrap_or("memconservative").into(),
            hosts,
            controller: text("external-controller").unwrap_or_default().into(),
            controller_secret: text("secret").unwrap_or_default().into(),
            store_fake_ip: doc
                .get("profile")
                .and_then(|p| p.get("store-fake-ip"))
                .and_then(Value::as_bool)
                .unwrap_or(false),
            dns_already_has_system,
            selected,
            dns: None,
        })
    }

    /// 传入合并后、内核按 IPv6 可用性裁剪前的 DNS；只移除本次自动追加的末项。
    pub fn finalize_dns(&mut self, composed: &RawDns, appended_system: bool) {
        let mut base = composed.clone();
        if self.selected
            && appended_system
            && !self.dns_already_has_system
            && base.nameserver.last().is_some_and(|s| s == "system://")
        {
            base.nameserver.pop();
        }
        self.dns = Some(base);
    }

    pub fn dns_config(&self) -> Option<&RawDns> {
        self.dns.as_ref()
    }

    pub fn live_dns(&self, settings: &GeneralSettings) -> Option<RawDns> {
        let mut dns = self.dns.clone()?;
        if self.selected && settings.append_system_dns && !self.dns_already_has_system {
            dns.nameserver.push("system://".into());
        }
        if !self.effective_ipv6(settings) || !dns.ipv6 {
            dns.fake_ip_range6.clear();
        }
        Some(dns)
    }

    /// 未挂载 TUN 时传 None。仅在双栈池上关掉合成 AAAA，保留真实 IPv6 应答和既有租约。
    pub fn sync_tun_fake_ipv6(&self, tunnel: &Tunnel, tun_ipv6: Option<bool>) {
        let dual_pool = self.dns.as_ref().is_some_and(|dns| {
            dns.enable
                && dns.uses_fake_ip()
                && dns.ipv6
                && !dns.fake_ip_range.is_empty()
                && !dns.fake_ip_range6.is_empty()
        });
        tunnel
            .resolver()
            .set_fake_ipv6_enabled(!dual_pool || tun_ipv6 != Some(false));
    }

    pub fn panel(&self, settings: &GeneralSettings) -> PanelEndpoint {
        resolve_panel(settings, &self.controller, &self.controller_secret)
    }

    pub fn effective_ua<'a>(&'a self, settings: &'a GeneralSettings) -> &'a str {
        if settings.user_agent.is_empty() {
            &self.global_ua
        } else {
            &settings.user_agent
        }
    }

    pub fn effective_tcp_concurrent(&self, settings: &GeneralSettings) -> bool {
        settings
            .core_overrides
            .as_ref()
            .and_then(|o| o.tcp_concurrent)
            .unwrap_or(self.tcp_concurrent)
    }

    pub fn effective_ipv6(&self, settings: &GeneralSettings) -> bool {
        settings
            .core_overrides
            .as_ref()
            .and_then(|o| o.ipv6)
            .unwrap_or(self.ipv6)
    }

    pub fn effective_geodata_loader<'a>(&'a self, settings: &'a GeneralSettings) -> &'a str {
        settings
            .core_overrides
            .as_ref()
            .and_then(|o| o.geodata_loader.as_deref())
            .unwrap_or(&self.geodata_loader)
    }

    pub fn merged_hosts(
        &self,
        settings: &GeneralSettings,
    ) -> Result<Map<String, Value>, &'static str> {
        let mut merged = self.hosts.clone();
        if let Some(hosts) = settings.hosts.as_ref().filter(|h| !h.is_empty()) {
            validate_hosts(hosts)?;
            merge_hosts(&mut merged, hosts);
        }
        Ok(merged)
    }

    /// 只在运行时准备候选配置；Mahoro 校验 lan 别名时可能读取本机接口，预览不走这里。
    pub fn prepare_live(
        &self,
        raw: &mut RawConfig,
        settings: &GeneralSettings,
    ) -> Result<(), &'static str> {
        settings.validate()?;
        let dns = self.live_dns(settings).ok_or(APPLY_FAILED)?;
        let hosts = Value::Object(self.merged_hosts(settings)?);
        let hosts = Deserialize::deserialize(hosts).map_err(|_| APPLY_FAILED)?;
        let previous = std::mem::replace(&mut raw.hosts, hosts);
        if raw.validate_hosts(|_| {}).is_err() {
            raw.hosts = previous;
            return Err(APPLY_FAILED);
        }
        raw.dns = dns;
        raw.ipv6 = self.effective_ipv6(settings);
        raw.tcp_concurrent = self.effective_tcp_concurrent(settings);
        raw.unified_delay = settings.effective_unified_delay();
        self.effective_ua(settings).clone_into(&mut raw.global_ua);
        self.effective_geodata_loader(settings)
            .clone_into(&mut raw.geodata_loader);
        Ok(())
    }
}
