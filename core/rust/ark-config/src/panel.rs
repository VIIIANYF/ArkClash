use std::net::{IpAddr, Ipv6Addr};

use crate::{GeneralSettings, general::valid_text};

pub const PANEL_PORT: u16 = 9090;
pub const INTERNAL_CONTROLLER_PORT: u16 = 19090;
pub const DEFAULT_PANEL_ADDRESS: &str = "127.0.0.1:9090";

#[derive(Clone, Default, PartialEq, Eq)]
pub struct PanelEndpoint {
    pub address: String,
    pub secret: String,
    pub address_from_profile: bool,
    pub secret_from_profile: bool,
}

impl PanelEndpoint {
    /// 面板未开放时不预留端口。
    pub fn port(&self) -> u16 {
        listen_address(&self.address).map_or(0, |(_, port)| port)
    }
}

pub(crate) fn listen_address(address: &str) -> Option<(&str, u16)> {
    let (host, text) = address.rsplit_once(':')?;
    let port = text.parse::<u16>().ok().filter(|p| *p >= 1024)?;
    let host = if let Some(inner) = host.strip_prefix('[').and_then(|s| s.strip_suffix(']')) {
        if inner.contains(['[', ']']) {
            return None;
        }
        inner
    } else if host.contains(':') {
        return None;
    } else {
        host
    };
    if let Some((ip, zone)) = host.split_once('%') {
        if zone.is_empty() || ip.parse::<Ipv6Addr>().is_err() {
            return None;
        }
    } else if !matches!(host, "" | "localhost") && host.parse::<IpAddr>().is_err() {
        return None;
    }
    Some((host, port))
}

pub(crate) fn valid_secret(secret: &str) -> bool {
    !secret.is_empty() && valid_text(secret, 512) && !secret.contains([' ', '\t'])
}

/// 配置不能自行开启面板；地址、密钥分别回退，不能借用内部控制器密钥。
pub fn resolve_panel(
    settings: &GeneralSettings,
    profile_address: &str,
    profile_secret: &str,
) -> PanelEndpoint {
    if settings.controller_secret.is_empty() {
        return PanelEndpoint::default();
    }
    let address = settings
        .controller_from_profile
        .then(|| listen_address(profile_address.trim()))
        .flatten()
        .filter(|(_, p)| *p != INTERNAL_CONTROLLER_PORT);
    let secret_from_profile = settings.controller_from_profile && valid_secret(profile_secret);
    PanelEndpoint {
        address: match address {
            Some((host, port)) if host.contains(':') => format!("[{host}]:{port}"),
            Some((host, port)) => format!("{host}:{port}"),
            None => DEFAULT_PANEL_ADDRESS.into(),
        },
        secret: if secret_from_profile {
            profile_secret.to_owned()
        } else {
            settings.controller_secret.clone()
        },
        address_from_profile: address.is_some(),
        secret_from_profile,
    }
}
