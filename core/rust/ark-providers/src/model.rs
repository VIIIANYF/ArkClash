use std::fmt;
use std::path::PathBuf;
use std::sync::{Arc, OnceLock};

use ark_ctrl::{ApiError, Utf8Bytes};
use axum::http::StatusCode;
use mahoro_core::proxy_provider::ProxyProvider;
use mahoro_core::rule_provider::RuleProvider;
use mahoro_core::tunnel::Tunnel;
use serde::{Deserialize, Serialize};

pub const REQUEST_LIMIT: usize = 64 << 10;

pub struct Identity {
    pub boot_id: String,
    pub config_revision: u64,
    pub profile: String,
    pub home_dir: PathBuf,
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize, Eq, PartialEq, Ord, PartialOrd)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    Proxy,
    Rule,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateRequest {
    pub boot_id: String,
    pub config_revision: u64,
    pub kind: Kind,
    pub name: String,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ReplaceRequest {
    pub boot_id: String,
    pub config_revision: u64,
    pub kind: Kind,
    pub name: String,
    pub candidate: PathBuf,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Error {
    Unavailable,
    StaleConfig,
    NotFound,
    NotUpdatable,
    NotReplaceable,
    Busy,
    InvalidRequest,
    InvalidContent,
    Timeout,
    UpdateFailed,
    Cancelled,
    Io,
}

impl Error {
    pub fn code(self) -> &'static str {
        match self {
            Self::Unavailable => "provider_unavailable",
            Self::StaleConfig => "provider_stale_config",
            Self::NotFound => "provider_not_found",
            Self::NotUpdatable => "provider_not_updatable",
            Self::NotReplaceable => "provider_not_replaceable",
            Self::Busy => "provider_busy",
            Self::InvalidRequest => "provider_invalid_request",
            Self::InvalidContent => "provider_invalid_content",
            Self::Timeout => "provider_timeout",
            Self::UpdateFailed | Self::Cancelled => "provider_update_failed",
            Self::Io => "provider_io",
        }
    }

    pub fn status(self) -> StatusCode {
        match self {
            Self::Unavailable => StatusCode::SERVICE_UNAVAILABLE,
            Self::StaleConfig | Self::Busy => StatusCode::CONFLICT,
            Self::NotFound => StatusCode::NOT_FOUND,
            Self::NotUpdatable | Self::NotReplaceable | Self::InvalidRequest => {
                StatusCode::BAD_REQUEST
            }
            Self::InvalidContent => StatusCode::UNPROCESSABLE_ENTITY,
            Self::Timeout => StatusCode::GATEWAY_TIMEOUT,
            Self::UpdateFailed | Self::Cancelled => StatusCode::BAD_GATEWAY,
            Self::Io => StatusCode::INTERNAL_SERVER_ERROR,
        }
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.code())
    }
}

impl std::error::Error for Error {}

impl From<Error> for ApiError {
    fn from(error: Error) -> Self {
        Self::new(error.status(), error.code())
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Phase {
    Idle,
    Updating,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Outcome {
    None,
    Updated,
    Unchanged,
    Failed,
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize)]
pub struct SubscriptionInfo {
    pub upload: i64,
    pub download: i64,
    pub total: i64,
    pub expire: i64,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Item {
    pub kind: Kind,
    pub name: String,
    pub vehicle_type: &'static str,
    pub count: usize,
    pub updated_at: i64,
    #[serde(skip_serializing_if = "is_zero")]
    pub interval_seconds: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub subscription_info: Option<SubscriptionInfo>,
    #[serde(skip_serializing_if = "str::is_empty")]
    pub behavior: &'static str,
    #[serde(skip_serializing_if = "str::is_empty")]
    pub format: &'static str,
    pub updatable: bool,
    pub replaceable: bool,
    pub phase: Phase,
    pub outcome: Outcome,
    pub error: &'static str,
}

fn is_zero(value: &u64) -> bool {
    *value == 0
}

impl Item {
    fn new(name: String, kind: Kind, vehicle: &str, interval_seconds: u64) -> Option<Self> {
        let vehicle_type = match vehicle {
            "HTTP" => "http",
            "File" => "file",
            "Inline" => "inline",
            _ => return None,
        };
        Some(Self {
            kind,
            name,
            vehicle_type,
            count: 0,
            updated_at: 0,
            interval_seconds,
            subscription_info: None,
            behavior: "",
            format: "",
            updatable: vehicle_type == "http",
            replaceable: vehicle_type != "inline",
            phase: Phase::Idle,
            outcome: Outcome::None,
            error: "",
        })
    }

    pub(super) fn proxy(provider: &ProxyProvider) -> Option<Self> {
        let mut item = Self::new(
            provider.name().to_owned(),
            Kind::Proxy,
            provider.vehicle_type(),
            provider.interval().as_secs(),
        )?;
        (item.count, item.updated_at, item.subscription_info) = item.proxy_state(provider);
        Some(item)
    }

    fn proxy_state(&self, provider: &ProxyProvider) -> (usize, i64, Option<SubscriptionInfo>) {
        let snapshot = provider.snapshot();
        let subscription = snapshot
            .subscription_info
            .filter(|_| self.updatable)
            .and_then(|info| {
                let usage = SubscriptionInfo {
                    upload: info.upload.max(0),
                    download: info.download.max(0),
                    total: info.total.max(0),
                    expire: info.expire.max(0),
                };
                (usage != SubscriptionInfo::default()).then_some(usage)
            });
        (
            snapshot.proxies.len(),
            snapshot.updated_at.timestamp_millis().max(0),
            subscription,
        )
    }

    pub(super) fn refresh(item: &mut Arc<Self>, tunnel: &Tunnel) -> bool {
        // Inline 的内容不会变；Mahoro 的 info() 还会复制整份内联 payload。
        if !item.replaceable {
            return false;
        }
        let live = match item.kind {
            Kind::Proxy => item.proxy_state(&tunnel.proxy_providers()[&item.name]),
            Kind::Rule => {
                let info = tunnel.rule_providers()[&item.name].info();
                (
                    info.rule_count,
                    info.updated_at.timestamp_millis().max(0),
                    None,
                )
            }
        };
        if live == (item.count, item.updated_at, item.subscription_info) {
            return false;
        }
        let item = Arc::make_mut(item);
        (item.count, item.updated_at, item.subscription_info) = live;
        true
    }

    pub(super) fn rule(provider: &RuleProvider) -> Option<Self> {
        let info = provider.info();
        let mut item = Self::new(
            info.name,
            Kind::Rule,
            info.vehicle_type,
            provider.interval().as_secs(),
        )?;
        item.count = info.rule_count;
        item.updated_at = info.updated_at.timestamp_millis().max(0);
        item.behavior = match info.behavior {
            "Domain" => "domain",
            "IPCIDR" => "ipcidr",
            "Classical" => "classical",
            _ => return None,
        };
        item.format = match info.format {
            "YamlRule" => "yaml",
            "TextRule" => "text",
            "MrsRule" => "mrs",
            "" => "",
            _ => return None,
        };
        Some(item)
    }
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Snapshot {
    pub boot_id: String,
    pub config_revision: u64,
    pub profile: String,
    pub revision: u64,
    pub items: Vec<Arc<Item>>,
    #[serde(skip)]
    pub(super) frame: OnceLock<Utf8Bytes>,
}

impl Snapshot {
    pub(super) fn frame(&self) -> Utf8Bytes {
        #[derive(Serialize)]
        struct Frame<'a> {
            r#type: &'static str,
            snapshot: &'a Snapshot,
        }
        self.frame
            .get_or_init(|| {
                serde_json::to_string(&Frame {
                    r#type: "providers",
                    snapshot: self,
                })
                .expect("资源快照仅含 JSON 基本类型")
                .into()
            })
            .clone()
    }
}

pub struct BatchEntry {
    pub kind: Kind,
    pub name: String,
    pub result: Result<Outcome, Error>,
}

pub struct BatchResult {
    pub snapshot: Arc<Snapshot>,
    pub entries: Vec<BatchEntry>,
}
