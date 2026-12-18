use ark_ctrl::ApiError;
use http::StatusCode;
use serde::{Deserialize, Serialize};

use crate::history::{HOUR_DOMAINS, HOUR_OUTBOUNDS, RETAIN_HOURS};

pub const FILE_NAME: &str = "traffic-usage.json";
pub(crate) const BREAKDOWN_VERSION: i64 = 2;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Hour {
    /// Unix 时间除以 3600；本地日期由界面确定。
    pub hour: i64,
    pub upload: i64,
    pub download: i64,
}

#[derive(Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct AppUsage {
    pub bundle: String,
    pub upload: i64,
    pub download: i64,
}

#[derive(Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct NamedUsage {
    pub name: String,
    pub upload: i64,
    pub download: i64,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub apps: Vec<AppUsage>,
}

#[derive(Debug, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct HourBreakdown {
    pub hour: i64,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub outbounds: Vec<NamedUsage>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub domains: Vec<NamedUsage>,
}

#[derive(Debug, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct DayBreakdown {
    pub day: i64,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub outbounds: Vec<NamedUsage>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub domains: Vec<NamedUsage>,
}

#[derive(Debug, Default, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Document {
    pub version: i64,
    pub breakdown_version: i64,
    pub hours: Vec<Hour>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub hour_breakdowns: Vec<HourBreakdown>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub days: Vec<DayBreakdown>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UsageFrame {
    pub r#type: &'static str,
    pub version: i64,
    pub hours: Vec<Hour>,
    pub breakdown_rev: u64,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BreakdownResponse {
    pub start_hour: i64,
    pub end_hour: i64,
    pub breakdown_rev: u64,
    pub outbounds: Vec<NamedUsage>,
    pub domains: Vec<NamedUsage>,
}

#[derive(Clone, Copy, Debug)]
pub struct BreakdownQuery {
    pub start_hour: i64,
    pub end_hour: i64,
    pub outbound_limit: usize,
    pub domain_limit: usize,
}

fn invalid() -> ApiError {
    ApiError::new(StatusCode::BAD_REQUEST, "usage_invalid_request")
}

impl BreakdownQuery {
    pub fn new(start_hour: i64, end_hour: i64) -> Self {
        Self {
            start_hour,
            end_hour,
            outbound_limit: HOUR_OUTBOUNDS,
            domain_limit: HOUR_DOMAINS,
        }
    }

    /// 传入 URL 解码后的四个参数，缺省参数传空串。空窗口合法，限制项为空时取默认值。
    pub fn parse(start: &str, end: &str, outbounds: &str, domains: &str) -> Result<Self, ApiError> {
        fn limit(raw: &str, fallback: usize) -> Result<usize, ApiError> {
            if raw.is_empty() {
                return Ok(fallback);
            }
            let n: i64 = raw.parse().map_err(|_| invalid())?;
            usize::try_from(n).map_err(|_| invalid())
        }
        Self {
            start_hour: start.parse().map_err(|_| invalid())?,
            end_hour: end.parse().map_err(|_| invalid())?,
            outbound_limit: limit(outbounds, HOUR_OUTBOUNDS)?,
            domain_limit: limit(domains, HOUR_DOMAINS)?,
        }
        .validated()
    }

    pub(crate) fn validated(mut self) -> Result<Self, ApiError> {
        if self.start_hour < 0
            || self.end_hour < self.start_hour
            || self.end_hour - self.start_hour > RETAIN_HOURS + 24
            || self.outbound_limit == 0
            || self.domain_limit == 0
        {
            return Err(invalid());
        }
        self.outbound_limit = self.outbound_limit.min(64);
        self.domain_limit = self.domain_limit.min(128);
        Ok(self)
    }
}
