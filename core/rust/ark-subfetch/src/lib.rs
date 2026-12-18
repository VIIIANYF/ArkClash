//! 订阅仅在转发中按规则下载。待机时由系统网络下载，内核只处理该代次的本地候选。

#![forbid(unsafe_code)]

mod prefetch;
mod prepare;
mod storage;
mod web;

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::time::Duration;

use ark_ruletunnel::RuleTransport;
use http::HeaderMap;
use serde::{Deserialize, Serialize, Serializer};
use tokio::task::spawn_blocking;
use tokio::time::{Instant, timeout_at};
use tokio_util::sync::CancellationToken;

pub use prefetch::prefetch;
pub use prepare::{decrypt_age, is_age_header, prepare};
pub use storage::check_profile_path;
pub use web::default_user_agent;

use storage::{Stage, Target};

pub const LIMIT: usize = 64 << 20;
const TIMEOUT: Duration = Duration::from_secs(20);

/// 仅向宿主交付稳定错误码，绝不附带 URL、文件名、请求头或身份解析错误。
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum Error {
    #[error("core is not running")]
    NotRunning,
    #[error("invalid_profile_path")]
    InvalidProfilePath,
    #[error("canceled")]
    Canceled,
    #[error("busy")]
    Busy,
    #[error("invalid_url")]
    InvalidUrl,
    #[error("invalid_header")]
    InvalidHeader,
    #[error("too many redirects")]
    RedirectLimit,
    #[error("timeout")]
    Timeout,
    #[error("tls")]
    Tls,
    #[error("dns")]
    Dns,
    #[error("network")]
    Network,
    #[error("io")]
    Io,
    #[error("response too large")]
    TooLarge,
    #[error("age_required")]
    AgeRequired,
    #[error("age_decrypt")]
    AgeDecrypt,
    #[error("invalid_yaml")]
    InvalidYaml,
}

impl Serialize for Error {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.collect_str(self)
    }
}

#[derive(Clone, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Route {
    pub boot_id: String,
    pub forward_revision: u64,
}

#[derive(Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Request {
    pub url: String,
    pub header: BTreeMap<String, String>,
    pub path: PathBuf,
    pub source_path: PathBuf,
    pub timeout_ms: i64,
    pub max_bytes: i64,
    /// 省略为原始资源，空串为普通订阅，非空为可解密订阅。
    pub age_secret_key: Option<String>,
    pub route: Option<Route>,
}

#[derive(Default, Serialize)]
pub struct FetchResult {
    pub status: u16,
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    pub header: BTreeMap<String, String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<Error>,
}

impl From<Error> for FetchResult {
    fn from(error: Error) -> Self {
        Self {
            error: Some(error),
            ..Self::default()
        }
    }
}

/// 与 RuleTransport 取自同一份只读快照。代次退休时宿主还须取消令牌，唤醒挂起的连接。
pub struct RuntimeView<'a> {
    pub running: bool,
    pub home_dir: &'a Path,
    pub forward: &'a str,
    pub route: &'a Route,
    pub still_current: &'a (dyn Fn() -> bool + Sync),
}

impl RuntimeView<'_> {
    fn check(&self, cancel: &CancellationToken) -> Result<(), Error> {
        if !self.running {
            Err(Error::NotRunning)
        } else if cancel.is_cancelled() || !(self.still_current)() {
            Err(Error::Canceled)
        } else {
            Ok(())
        }
    }
}

fn byte_limit(requested: i64) -> usize {
    if requested > 0 {
        requested.min(LIMIT as i64) as usize
    } else {
        LIMIT
    }
}

/// 返回 ArkClashFetch 信封。非 200 是目标站点的响应，不落盘也不伪装成内核错误。
pub async fn fetch(
    request: Request,
    view: &RuntimeView<'_>,
    transport: &RuleTransport<'_>,
    cancel: &CancellationToken,
) -> FetchResult {
    let result = fetch_candidate(request, view, transport, cancel).await;
    // 最后一次代次检查与原子改名之间不让出执行权，旧任务也不会删除新任务的文件。
    if let Err(error) = view.check(cancel) {
        return error.into();
    }
    match result {
        Ok((response, Some(stage))) => match stage.replace() {
            Ok(()) => response,
            Err(error) => error.into(),
        },
        Ok((response, None)) => response,
        Err(error) => error.into(),
    }
}

async fn fetch_candidate(
    request: Request,
    view: &RuntimeView<'_>,
    transport: &RuleTransport<'_>,
    cancel: &CancellationToken,
) -> Result<(FetchResult, Option<Stage>), Error> {
    view.check(cancel)?;
    if request
        .route
        .as_ref()
        .is_some_and(|route| route != view.route)
    {
        return Err(Error::Canceled);
    }
    check_profile_path(view.home_dir, &request.path)?;
    let limit = byte_limit(request.max_bytes);
    let local = !request.source_path.as_os_str().is_empty();
    if request.age_secret_key.is_some() {
        if local && matches!(view.forward, "stopped" | "paused") {
            let mut expected = request.path.as_os_str().to_owned();
            expected.push(".download");
            if request.route.is_none() || request.source_path.as_os_str() != expected {
                return Err(Error::InvalidProfilePath);
            }
        } else if local || view.forward != "running" {
            return Err(Error::Busy);
        }
    } else if local {
        return Err(Error::InvalidProfilePath);
    }
    let home = view.home_dir.to_owned();
    let path = request.path;
    let target = spawn_blocking(move || Target::profile(&home, &path))
        .await
        .map_err(|_| Error::Io)??;
    let (response, stage) = if local {
        (
            FetchResult {
                status: 200,
                ..FetchResult::default()
            },
            target.downloaded(),
        )
    } else {
        let duration = match request.timeout_ms {
            1..=20000 => Duration::from_millis(request.timeout_ms as u64),
            _ => TIMEOUT,
        };
        let deadline = Instant::now() + duration;
        let mut headers = HeaderMap::new();
        for (name, value) in request.header {
            web::add_header(&mut headers, &name, &value)?;
        }
        let proxy = request.age_secret_key.as_ref().map(|_| "");
        let (response, stage) = timeout_at(deadline, async {
            let response =
                web::get(transport, cancel, &request.url, headers, proxy, deadline).await?;
            web::save(response, target, limit).await
        })
        .await
        .map_err(|_| Error::Timeout)??;
        let Some(stage) = stage else {
            return Ok((response, None));
        };
        (response, stage)
    };
    let stage = if let Some(key) = request.age_secret_key {
        view.check(cancel)?;
        let token = cancel.clone();
        spawn_blocking(move || prepare::prepare_file(stage, &key, limit, &token))
            .await
            .map_err(|_| Error::Io)??
    } else {
        stage
    };
    Ok((response, Some(stage)))
}
