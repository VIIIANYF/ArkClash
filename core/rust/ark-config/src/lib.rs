//! 与 ArkTS 和 Go 共用的持久化配置及控制面请求格式。
#![forbid(unsafe_code)]

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

pub mod compose;
pub mod dns;
mod document;
pub mod filters;
pub mod general;
pub mod options;
pub mod panel;
pub mod rules;
pub mod rulesets;
pub mod scripts;

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SettingsRequest<T> {
    pub boot_id: String,
    pub expected_revision: String,
    pub settings: T,
}

#[derive(Clone, Default, PartialEq, Eq, Deserialize, Serialize)]
#[serde(default, deny_unknown_fields)]
pub struct Ports {
    pub mixed: i32,
    pub http: i32,
    pub socks: i32,
    pub redir: i32,
    pub tproxy: i32,
}

#[derive(Clone, Default, PartialEq, Eq, Deserialize, Serialize)]
#[serde(default, deny_unknown_fields)]
pub struct Authentication {
    pub enabled: bool,
    pub username: String,
    pub password: String,
}

#[derive(Clone, Default, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct CoreOverrides {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub test_url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub unified_delay: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tcp_concurrent: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ipv6: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub geodata_loader: Option<String>,
}

#[derive(Clone, Default, PartialEq, Eq, Deserialize, Serialize)]
#[serde(default, rename_all = "camelCase", deny_unknown_fields)]
pub struct GeneralSettings {
    pub revision: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ports: Option<Ports>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub authentication: Option<Authentication>,
    pub controller_secret: String,
    pub user_agent: String,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub user_agents: Vec<String>,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub append_system_dns: bool,
    pub hosts: Option<BTreeMap<String, Vec<String>>>,
    pub delay_timeout: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub close_connections: Option<bool>,
    pub log_level: String,
    pub capture_logs: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub notify_proxy_down: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub redact_logs: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub core_overrides: Option<CoreOverrides>,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub controller_from_profile: bool,
}

impl GeneralSettings {
    /// 仅文件不存在时采用初始值，不能用它填补损坏请求中缺失的字段。
    pub fn initial() -> Self {
        Self {
            revision: "default".into(),
            delay_timeout: 8000,
            log_level: "error".into(),
            ..Self::default()
        }
    }
}
