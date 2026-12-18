use std::fs::{self, File};
use std::io::{ErrorKind, Read};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use ark_ruletunnel::{RuleBody, RuleTransport};
use bytes::Bytes;
use http::{HeaderMap, Request, Response, StatusCode, header};
use http_body_util::{BodyExt, Empty};
use mahoro_core::GeoCandidate;
use sha2::{Digest, Sha256};
use tokio::task::spawn_blocking;
use tokio::time::{Instant, timeout_at};
use tokio_util::sync::CancellationToken;
use url::Url;

use crate::disk::valid_reference;
use crate::manager::Attempt;
use crate::{DOWNLOAD_LIMIT, Error, valid_url};

const IDLE: Duration = Duration::from_secs(30);
const MAX_RESUMES: usize = 2;
const MAX_REDIRECTS: usize = 10;

pub(super) struct Download {
    pub contents: Contents,
    pub etag: String,
    pub sha256: String,
    pub size: u64,
}

pub(super) enum Contents {
    Updated(GeoCandidate),
    Unchanged { path: PathBuf, info: fs::Metadata },
}

impl Contents {
    // 发出条件请求后，配置初始化仍可能换掉本地文件。304 不能给另一份文件记成功或写 ETag。
    pub fn check_local(&self) -> Result<(), Error> {
        if let Self::Unchanged { path, info } = self {
            let current = fs::symlink_metadata(path).map_err(|_| Error::Io)?;
            if !current.is_file()
                || current.len() != info.len()
                || current.modified().ok() != info.modified().ok()
            {
                return Err(Error::Io);
            }
            #[cfg(unix)]
            {
                use std::os::unix::fs::MetadataExt;
                if current.ino() != info.ino() || current.dev() != info.dev() {
                    return Err(Error::Io);
                }
            }
        }
        Ok(())
    }
}

struct LocalFile {
    hash: String,
    info: fs::Metadata,
}

fn local_file(task: &Attempt, path: &Path) -> Result<Option<LocalFile>, Error> {
    match fs::symlink_metadata(path) {
        Err(err) if err.kind() == ErrorKind::NotFound => return Ok(None),
        Ok(info) if info.is_file() => (),
        _ => return Err(Error::Io),
    }
    let mut file = File::open(path).map_err(|_| Error::Io)?;
    let info = file.metadata().map_err(|_| Error::Io)?;
    let mut hash = Sha256::new();
    let mut size = 0;
    let mut buf = [0; 32 << 10];
    loop {
        task.check()?;
        let count = file.read(&mut buf).map_err(|_| Error::Io)?;
        if count == 0 {
            break;
        }
        size += count as u64;
        if size > DOWNLOAD_LIMIT as u64 {
            return Ok(None);
        }
        hash.update(&buf[..count]);
    }
    Ok(Some(LocalFile {
        hash: hex::encode(hash.finalize()),
        info,
    }))
}

fn transport_error(err: ark_ruletunnel::Error) -> Error {
    match err {
        ark_ruletunnel::Error::Canceled => Error::Canceled,
        ark_ruletunnel::Error::InvalidUrl => Error::InvalidUrl,
        ark_ruletunnel::Error::HandshakeTimeout => Error::Timeout,
        _ => Error::DownloadFailed,
    }
}

fn number(input: &str) -> Option<usize> {
    if !input.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    input.parse().ok()
}

// 截断的 DAT 前缀也可能是合法 protobuf；续传必须证明拿到了原资源的完整尾段。
fn resume_total(header: &str, received: usize, known: usize) -> Option<usize> {
    let (range, size) = header.strip_prefix("bytes ")?.trim().split_once('/')?;
    let (start, end) = range.split_once('-')?;
    let total = if size == "*" { known } else { number(size)? };
    (total > received
        && total <= DOWNLOAD_LIMIT
        && (known == 0 || known == total)
        && number(start)? == received
        && number(end)? == total - 1)
        .then_some(total)
}

fn header_text(headers: &HeaderMap, name: header::HeaderName) -> Option<&str> {
    headers.get(name)?.to_str().ok().map(str::trim)
}

fn etag(headers: &HeaderMap) -> Option<&str> {
    header_text(headers, header::ETAG).filter(|tag| !tag.is_empty() && tag.len() <= 512)
}

#[derive(Default)]
struct Partial {
    // prepare_update 接收 Vec 所有权并把 MMDB 缓冲直接交给 reader，不再复制整份正文。
    bytes: Vec<u8>,
    hash: Sha256,
    total: usize,
    ranges: bool,
    tag: String,
}

impl Partial {
    fn resumable(&self) -> bool {
        self.ranges
            && !self.bytes.is_empty()
            && (self.total == 0 || self.bytes.len() < self.total)
            && self.tag.starts_with('"')
            && self.tag.ends_with('"')
    }

    fn accept(&mut self, response: &Response<RuleBody>) -> Result<(), Error> {
        if !matches!(
            response.status(),
            StatusCode::OK | StatusCode::PARTIAL_CONTENT
        ) {
            return Err(Error::Http(response.status().as_u16()));
        }
        let headers = response.headers();
        let length = headers
            .get(header::CONTENT_LENGTH)
            .map(|v| {
                v.to_str()
                    .ok()
                    .and_then(number)
                    .filter(|&n| n <= DOWNLOAD_LIMIT)
                    .ok_or(Error::InvalidData)
            })
            .transpose()?;
        if header_text(headers, header::CONTENT_ENCODING)
            .is_some_and(|value| !value.eq_ignore_ascii_case("identity"))
        {
            return Err(Error::InvalidData);
        }
        match response.status() {
            StatusCode::OK => {
                // If-Range 失配时服务器可以回退完整 200，旧前缀和摘要必须一起清掉。
                self.bytes.clear();
                self.hash = Sha256::new();
                self.total = length.unwrap_or_default();
                self.ranges = header_text(headers, header::ACCEPT_RANGES).is_some_and(|value| {
                    value
                        .split(',')
                        .any(|s| s.trim().eq_ignore_ascii_case("bytes"))
                });
                self.tag = etag(headers).unwrap_or_default().into();
            }
            StatusCode::PARTIAL_CONTENT if self.resumable() => {
                let total = header_text(headers, header::CONTENT_RANGE)
                    .and_then(|value| resume_total(value, self.bytes.len(), self.total))
                    .ok_or(Error::InvalidData)?;
                if length.is_some_and(|len| len != total - self.bytes.len())
                    || headers.contains_key(header::ETAG)
                        && etag(headers) != Some(self.tag.as_str())
                {
                    return Err(Error::InvalidData);
                }
                self.total = total;
            }
            other => return Err(Error::Http(other.as_u16())),
        }
        Ok(())
    }

    async fn read(&mut self, task: &Attempt, mut body: RuleBody) -> Result<(), Error> {
        let mut next = Instant::now() + Duration::from_secs(1);
        let mut idle = Instant::now() + IDLE;
        task.progress(self.bytes.len(), self.total);
        loop {
            task.check()?;
            if Instant::now() >= idle {
                return Err(Error::Timeout);
            }
            let frame = timeout_at(idle.min(task.deadline), body.frame())
                .await
                .map_err(|_| Error::Timeout)?;
            let Some(frame) = frame else { break };
            let Ok(bytes) = frame.map_err(transport_error)?.into_data() else {
                continue;
            };
            if bytes.is_empty() {
                continue;
            }
            let received = self.bytes.len() + bytes.len();
            if received > DOWNLOAD_LIMIT || self.total != 0 && received > self.total {
                return Err(Error::InvalidData);
            }
            if received > self.bytes.capacity() {
                let limit = if self.total == 0 {
                    DOWNLOAD_LIMIT
                } else {
                    self.total
                };
                let capacity = received.next_power_of_two().max(64 << 10).min(limit);
                self.bytes
                    .try_reserve_exact(capacity - self.bytes.len())
                    .map_err(|_| Error::Io)?;
            }
            self.bytes.extend_from_slice(&bytes);
            self.hash.update(&bytes);
            let now = Instant::now();
            idle = now + IDLE;
            if now >= next {
                task.progress(received, self.total);
                next = now + Duration::from_secs(1);
            }
        }
        if self.bytes.is_empty() || self.total != 0 && self.total != self.bytes.len() {
            return Err(Error::InvalidData);
        }
        Ok(())
    }
}

async fn request(
    task: &Attempt,
    transport: &RuleTransport<'_>,
    partial: &Partial,
    cached: bool,
    cancel: &CancellationToken,
) -> Result<Response<RuleBody>, Error> {
    let mut url = Url::parse(&task.source).map_err(|_| Error::InvalidUrl)?;
    let ua = task.runtime.raw.global_ua.trim();
    for _ in 0..=MAX_REDIRECTS {
        task.check()?;
        url.set_fragment(None);
        // 每一跳重新构造请求，只带资源协商头，不转发 controller 的鉴权或 Referer。
        let mut builder = Request::get(url.as_str())
            .header(
                header::USER_AGENT,
                if ua.is_empty() { "ArkClash" } else { ua },
            )
            .header(header::ACCEPT_ENCODING, "identity");
        if partial.resumable() {
            builder = builder
                .header(header::RANGE, format!("bytes={}-", partial.bytes.len()))
                .header(header::IF_RANGE, partial.tag.as_str());
        } else if cached {
            builder = builder.header(header::IF_NONE_MATCH, task.meta.etag.as_str());
        }
        let request = builder
            .body(Empty::<Bytes>::new())
            .map_err(|_| Error::InvalidUrl)?;
        let response = timeout_at(
            task.deadline.min(Instant::now() + IDLE),
            transport.request(request, cancel),
        )
        .await
        .map_err(|_| Error::Timeout)?
        .map_err(transport_error)?;
        if !matches!(response.status().as_u16(), 301 | 302 | 303 | 307 | 308) {
            return Ok(response);
        }
        let location =
            header_text(response.headers(), header::LOCATION).ok_or(Error::InvalidUrl)?;
        if !valid_reference(location) || location.starts_with("///") {
            return Err(Error::InvalidUrl);
        }
        if location.starts_with("//") {
            if !valid_url(&format!("{}:{location}", url.scheme())) {
                return Err(Error::InvalidUrl);
            }
        } else if Url::parse(location).is_ok() && !valid_url(location) {
            return Err(Error::InvalidUrl);
        }
        url = url.join(location).map_err(|_| Error::InvalidUrl)?;
        if !valid_url(url.as_str()) {
            return Err(Error::InvalidUrl);
        }
    }
    Err(Error::DownloadFailed)
}

pub(super) async fn fetch(task: &Arc<Attempt>, path: PathBuf) -> Result<Download, Error> {
    let local = if task.meta.etag_url == task.source
        && !task.meta.etag.is_empty()
        && !task.meta.sha256.is_empty()
    {
        let job = task.clone();
        let file = path.clone();
        spawn_blocking(move || local_file(&job, &file))
            .await
            .map_err(|_| Error::Io)??
            .filter(|old| old.hash == task.meta.sha256)
    } else {
        None
    };
    let active = task.cancel.clone();
    let transport = RuleTransport::new(&task.runtime.tunnel, &task.runtime.raw, move || {
        !active.is_cancelled()
    });
    let mut partial = Partial::default();
    for attempt in 0..=MAX_RESUMES {
        let cancel = task.cancel.child_token();
        let _guard = cancel.clone().drop_guard();
        let cached = attempt == 0 && local.is_some();
        let result = match request(task, &transport, &partial, cached, &cancel).await {
            Ok(response) if cached && response.status() == StatusCode::NOT_MODIFIED => {
                let old = local.ok_or(Error::InvalidData)?;
                return Ok(Download {
                    size: old.info.len(),
                    contents: Contents::Unchanged {
                        path,
                        info: old.info,
                    },
                    etag: etag(response.headers())
                        .unwrap_or(&task.meta.etag)
                        .to_owned(),
                    sha256: old.hash,
                });
            }
            Ok(response) => {
                partial.accept(&response)?;
                let result = partial.read(task, response.into_body()).await;
                task.progress(partial.bytes.len(), partial.total);
                result
            }
            Err(err) => Err(err),
        };
        match result {
            Ok(()) => break,
            Err(Error::DownloadFailed | Error::Timeout)
                if attempt < MAX_RESUMES && partial.resumable() =>
            {
                task.check()?
            }
            Err(err) => return Err(err),
        }
    }
    task.check()?;
    let geo = task.runtime.tunnel.geo_runtime().ok_or(Error::Canceled)?;
    let size = partial.bytes.len() as u64;
    let sha256 = hex::encode(partial.hash.finalize());
    // 即使字节相同也必须完整校验。上游在阻塞线程暂存并取得同目录同资源锁；
    // 取消时等待它返回以回收临时文件，绝不能让旧任务脱离 wait 继续写入。
    let candidate = geo
        .prepare_update(task.id.kind(), partial.bytes)
        .await
        .map_err(|_| Error::InvalidData)?;
    task.check()?;
    let local = if local.is_some() {
        local
    } else {
        let job = task.clone();
        let file = path.clone();
        spawn_blocking(move || local_file(&job, &file))
            .await
            .map_err(|_| Error::Io)??
    };
    let contents = match local {
        Some(old) if old.hash == sha256 => Contents::Unchanged {
            path,
            info: old.info,
        },
        _ => Contents::Updated(candidate),
    };
    Ok(Download {
        contents,
        etag: partial.tag,
        sha256,
        size,
    })
}

#[cfg(test)]
mod tests {
    use super::resume_total;

    #[test]
    fn resume_requires_a_complete_consistent_tail() {
        assert_eq!(resume_total("bytes 100-199/200", 100, 200), Some(200));
        assert_eq!(resume_total("bytes 100-199/*", 100, 200), Some(200));
        assert_eq!(resume_total("bytes 100-199/200", 100, 0), Some(200));
        assert_eq!(resume_total("bytes 100-199/*", 100, 0), None);
        for value in [
            "bytes 100-149/200",
            "bytes 100-299/300",
            "bytes 50-199/200",
            "bytes 100-200/200",
            "bytes 100-99/200",
            "items 100-199/200",
            "bytes 100-199/18446744073709551616",
        ] {
            assert_eq!(resume_total(value, 100, 200), None);
        }
    }
}
