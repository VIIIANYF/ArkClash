use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use ark_ruletunnel::RuleTransport;
use futures::{StreamExt, stream};
use http::HeaderMap;
use mahoro_common::structure::{DynValue, StructureDecoder};
use md5::{Digest, Md5};
use serde::Deserialize;
use tokio::io::AsyncReadExt;
use tokio::task::spawn_blocking;
use tokio::time::{Instant, timeout_at};
use tokio_util::sync::CancellationToken;

use crate::storage::{Stage, Target};
use crate::{Error, LIMIT, RuntimeView, TIMEOUT, web};

const CONCURRENCY: usize = 4;

#[derive(Deserialize)]
struct Document {
    #[serde(rename = "rule-providers")]
    providers: Option<BTreeMap<String, DynValue>>,
}

struct Provider {
    path: PathBuf,
    url: String,
    headers: HeaderMap,
    proxy: String,
    behavior: String,
    format: String,
    limit: usize,
}

impl Provider {
    fn parse(raw: DynValue) -> Option<Self> {
        let DynValue::Map(map) = raw else { return None };
        let fields = StructureDecoder::new_weak(&map);
        if fields.get_string("type").ok()? != "http" {
            return None;
        }
        let behavior = fields.get_string("behavior").ok()?;
        let mut format = fields.get_string_opt("format").ok()?.unwrap_or_default();
        if format.is_empty() {
            format = "yaml".to_owned();
        }
        if !matches!(behavior.as_str(), "domain" | "ipcidr" | "classical")
            || !matches!(format.as_str(), "yaml" | "text" | "mrs")
            || (behavior == "classical" && format == "mrs")
        {
            return None;
        }
        let url = fields.get_string("url").ok()?;
        let path = fields.get_string_opt("path").ok()?.unwrap_or_default();
        let path = if path.is_empty() {
            // 与 Mahoro HttpResource 使用相同的缺省缓存键，不能把 URL 原文当文件名。
            PathBuf::from("rules").join(hex::encode(Md5::digest(url.as_bytes())))
        } else {
            PathBuf::from(path)
        };
        let mut headers = HeaderMap::new();
        match fields.get("header") {
            None | Some(DynValue::Null) => {}
            Some(DynValue::Map(map)) => {
                let values = StructureDecoder::new_weak(map);
                for name in map.keys() {
                    for value in values.get_string_slice_opt(name).ok()?.unwrap_or_default() {
                        web::add_header(&mut headers, name, &value).ok()?;
                    }
                }
            }
            _ => return None,
        }
        fields.get_i64_opt("interval").ok()?;
        fields.get_string_opt("path-in-bundle").ok()?;
        fields.get_string_slice_opt("payload").ok()?;
        // Provider 的 size-limit 是不含端点的上限，与订阅的 maxBytes 不同。
        let limit = match fields.get_i64_opt("size-limit").ok()? {
            Some(n) if n > 0 => (n - 1).min(LIMIT as i64) as usize,
            _ => LIMIT,
        };
        Some(Self {
            url,
            path,
            headers,
            behavior,
            format,
            proxy: fields.get_string_opt("proxy").ok()?.unwrap_or_default(),
            limit,
        })
    }
}

fn read_providers(home: &Path, path: &Path) -> Result<Vec<Provider>, Error> {
    let bytes = Target::profile(home, path)?.read(LIMIT)?;
    let doc: Document = mahoro_common::yaml::from_slice(&bytes).map_err(|_| Error::InvalidYaml)?;
    Ok(doc
        .providers
        .unwrap_or_default()
        .into_values()
        .filter_map(Provider::parse)
        .collect())
}

/// 只预下载 HTTP 规则集，不初始化代理集合、定时刷新或监听器。每项失败独立，返回实际新建的缓存数。
/// 宿主停机或切换配置时取消令牌并等待此调用返回，所有在途操作均由本次调用持有。
pub async fn prefetch(
    path: &Path,
    view: &RuntimeView<'_>,
    transport: &RuleTransport<'_>,
    cancel: &CancellationToken,
) -> Result<usize, Error> {
    view.check(cancel)?;
    let home = view.home_dir.to_owned();
    let path = path.to_owned();
    let providers = spawn_blocking(move || read_providers(&home, &path))
        .await
        .map_err(|_| Error::Io)??;
    let mut jobs = stream::iter(providers)
        .map(|provider| download(provider, view, transport, cancel))
        .buffer_unordered(CONCURRENCY);
    let mut downloaded = 0;
    let mut canceled = false;
    while let Some(result) = jobs.next().await {
        match result {
            Ok(true) => downloaded += 1,
            Err(Error::Canceled) => canceled = true,
            _ => {}
        }
    }
    view.check(cancel)?;
    if canceled {
        Err(Error::Canceled)
    } else {
        Ok(downloaded)
    }
}

async fn download(
    provider: Provider,
    view: &RuntimeView<'_>,
    transport: &RuleTransport<'_>,
    cancel: &CancellationToken,
) -> Result<bool, Error> {
    view.check(cancel)?;
    let home = view.home_dir.to_owned();
    let path = provider.path;
    let target = spawn_blocking(move || Target::missing_cache(&home, &path))
        .await
        .map_err(|_| Error::Io)??;
    let Some(target) = target else {
        return Ok(false);
    };
    view.check(cancel)?;
    let deadline = Instant::now() + TIMEOUT;
    let data = timeout_at(deadline, async {
        let response = web::get(
            transport,
            cancel,
            &provider.url,
            provider.headers,
            Some(&provider.proxy),
            deadline,
        )
        .await?;
        if !response.status().is_success() {
            return Err(Error::Network);
        }
        let mut data = Vec::new();
        web::reader(response, provider.limit)?
            .read_to_end(&mut data)
            .await
            .map_err(web::read_error)?;
        if data.len() > provider.limit {
            return Err(Error::TooLarge);
        }
        Ok(data)
    })
    .await
    .map_err(|_| Error::Timeout)??;
    view.check(cancel)?;
    let stage = spawn_blocking(move || {
        ark_ruleset::validate_provider(&data, &provider.behavior, &provider.format)
            .map_err(|_| Error::InvalidYaml)?;
        Stage::write(target, &data)
    })
    .await
    .map_err(|_| Error::Io)??;
    view.check(cancel)?;
    stage.publish_if_missing()
}
