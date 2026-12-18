//! 设置由 UI 原子提交，在线管理器只写数据库和对应的更新元数据。错误不带源地址或底层错误链。

#![forbid(unsafe_code)]

mod disk;
mod download;
mod manager;

pub use disk::{Metadata, Settings, Urls, read_metadata, read_settings, resource_path, valid_url};
pub use manager::{Manager, Swap};

use ark_ctrl::ApiError;
use http::StatusCode;
use mahoro_core::Geodata;
use serde::{Deserialize, Serialize};

pub const JSON_LIMIT: usize = 16 << 10;
pub const DOWNLOAD_LIMIT: usize = 64 << 20;

#[derive(Clone, Copy, Debug, Eq, PartialEq, thiserror::Error)]
pub enum Error {
    #[error("geo_invalid_settings")]
    InvalidSettings,
    #[error("geo_invalid_url")]
    InvalidUrl,
    #[error("geo_metadata_invalid")]
    InvalidMetadata,
    #[error("geo_io")]
    Io,
    #[error("geo_stale_boot")]
    StaleBoot,
    #[error("geo_invalid_settings")]
    StaleRevision,
    #[error("geo_canceled")]
    Canceled,
    #[error("geo_timeout")]
    Timeout,
    #[error("geo_download_failed")]
    DownloadFailed,
    #[error("geo_http_{0:03}")]
    Http(u16),
    #[error("geo_invalid_data")]
    InvalidData,
}

impl From<Error> for ApiError {
    fn from(value: Error) -> Self {
        let status = match value {
            Error::StaleBoot | Error::StaleRevision => StatusCode::CONFLICT,
            Error::Canceled => StatusCode::SERVICE_UNAVAILABLE,
            _ => StatusCode::BAD_REQUEST,
        };
        Self::new(status, value.to_string())
    }
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, Hash, PartialEq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum ResourceId {
    Mmdb,
    Asn,
    GeoIp,
    GeoSite,
}

impl ResourceId {
    pub const ALL: [Self; 4] = [Self::Mmdb, Self::Asn, Self::GeoIp, Self::GeoSite];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Mmdb => "mmdb",
            Self::Asn => "asn",
            Self::GeoIp => "geoip",
            Self::GeoSite => "geosite",
        }
    }

    fn kind(self) -> Geodata {
        match self {
            Self::Mmdb => Geodata::Mmdb,
            Self::Asn => Geodata::Asn,
            Self::GeoIp => Geodata::GeoIp,
            Self::GeoSite => Geodata::GeoSite,
        }
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct UpdateRequest {
    pub expected_boot_id: String,
    pub ids: Vec<ResourceId>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct SettingsRequest {
    pub expected_boot_id: String,
    pub revision: String,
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
    Canceled,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Snapshot {
    pub boot_id: String,
    pub revision: u64,
    pub settings_revision: String,
    pub items: [ResourceStatus; 4],
}

impl Snapshot {
    pub fn item(&self, id: ResourceId) -> &ResourceStatus {
        &self.items[id as usize]
    }
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ResourceStatus {
    pub id: ResourceId,
    pub file_name: String,
    pub exists: bool,
    pub managed: bool,
    pub size: u64,
    pub modified_at: u64,
    pub phase: Phase,
    pub operation_id: String,
    pub outcome: Outcome,
    pub error: String,
    #[serde(skip_serializing_if = "zero")]
    pub received_bytes: u64,
    #[serde(skip_serializing_if = "zero")]
    pub total_bytes: u64,
}

fn zero(value: &u64) -> bool {
    *value == 0
}
