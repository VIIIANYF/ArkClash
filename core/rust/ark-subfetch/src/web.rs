use std::io;
use std::sync::LazyLock;

use ark_ruletunnel::{RuleBody, RuleTransport};
use async_compression::tokio::bufread::GzipDecoder;
use base64::{Engine, engine::general_purpose::STANDARD};
use bytes::Bytes;
use futures::StreamExt;
use http::header::{self, HeaderMap, HeaderName, HeaderValue};
use http::{Request, Response, StatusCode};
use http_body_util::{BodyExt, Empty};
use percent_encoding::percent_decode_str;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWriteExt};
use tokio::task::spawn_blocking;
use tokio::time::Instant;
use tokio_util::{io::StreamReader, sync::CancellationToken};
use url::Url;

use crate::storage::{Stage, Target};
use crate::{Error, FetchResult};

pub fn default_user_agent() -> &'static str {
    static USER_AGENT: LazyLock<String> = LazyLock::new(|| {
        let version = mahoro_common::constant::VERSION.trim();
        let version = version.strip_prefix('v').unwrap_or(version);
        if version.is_empty() {
            "clash.meta ArkClash".to_owned()
        } else {
            format!("clash.meta/{version} ArkClash")
        }
    });
    &USER_AGENT
}

impl From<ark_ruletunnel::Error> for Error {
    fn from(error: ark_ruletunnel::Error) -> Self {
        use ark_ruletunnel::Error as Transport;
        match error {
            Transport::Canceled => Self::Canceled,
            Transport::InvalidUrl => Self::InvalidUrl,
            Transport::HandshakeTimeout | Transport::Dial(io::ErrorKind::TimedOut) => Self::Timeout,
            Transport::Tls => Self::Tls,
            Transport::Dial(io::ErrorKind::NotFound) => Self::Dns,
            Transport::Dial(_) | Transport::Http | Transport::Body => Self::Network,
        }
    }
}

pub(crate) fn add_header(map: &mut HeaderMap, name: &str, value: &str) -> Result<(), Error> {
    if map.len() >= 256 || name.len() > 8192 || value.len() > 65536 {
        return Err(Error::InvalidHeader);
    }
    let name = HeaderName::from_bytes(name.as_bytes()).map_err(|_| Error::InvalidHeader)?;
    if matches!(
        name.as_str(),
        "host"
            | "connection"
            | "content-length"
            | "transfer-encoding"
            | "upgrade"
            | "te"
            | "trailer"
            | "proxy-authorization"
            | "proxy-connection"
            | "keep-alive"
    ) {
        return Ok(());
    }
    let value = HeaderValue::from_str(value).map_err(|_| Error::InvalidHeader)?;
    map.try_append(name, value)
        .map_err(|_| Error::InvalidHeader)?;
    Ok(())
}

fn initial_url(raw: &str, headers: &mut HeaderMap) -> Result<Url, Error> {
    let mut url = Url::parse(raw).map_err(|_| Error::InvalidUrl)?;
    if !url.username().is_empty() || url.password().is_some() {
        if !headers.contains_key(header::AUTHORIZATION) {
            let mut credentials: Vec<u8> = percent_decode_str(url.username()).collect();
            credentials.push(b':');
            credentials.extend(percent_decode_str(url.password().unwrap_or_default()));
            let mut value =
                HeaderValue::from_str(&format!("Basic {}", STANDARD.encode(credentials)))
                    .map_err(|_| Error::InvalidHeader)?;
            value.set_sensitive(true);
            headers.insert(header::AUTHORIZATION, value);
        }
        url.set_password(None).map_err(|_| Error::InvalidUrl)?;
        url.set_username("").map_err(|_| Error::InvalidUrl)?;
    }
    Ok(url)
}

/// 每一跳都重新匹配规则。不得生成可能包含原订阅 token 的 Referer。
pub(crate) async fn get(
    transport: &RuleTransport<'_>,
    cancel: &CancellationToken,
    raw: &str,
    mut headers: HeaderMap,
    proxy: Option<&str>,
    deadline: Instant,
) -> Result<Response<RuleBody>, Error> {
    let mut url = initial_url(raw, &mut headers)?;
    for _ in 0..10 {
        if !matches!(url.scheme(), "http" | "https") || !url.has_host() || url.port() == Some(0) {
            return Err(Error::InvalidUrl);
        }
        url.set_fragment(None);
        if headers
            .get(header::USER_AGENT)
            .is_none_or(HeaderValue::is_empty)
        {
            headers.insert(
                header::USER_AGENT,
                HeaderValue::from_static(default_user_agent()),
            );
        }
        if !headers.contains_key(header::ACCEPT_ENCODING) && !headers.contains_key(header::RANGE) {
            headers.insert(header::ACCEPT_ENCODING, HeaderValue::from_static("gzip"));
        }
        let mut request = Request::get(url.as_str())
            .body(Empty::<Bytes>::new())
            .map_err(|_| Error::InvalidUrl)?;
        request.headers_mut().clone_from(&headers);
        let response = match proxy {
            Some(name) => {
                transport
                    .request_via(request, cancel, name, deadline)
                    .await?
            }
            None => transport.request(request, cancel).await?,
        };
        let Some(location) = response
            .headers()
            .get(header::LOCATION)
            .filter(|v| !v.is_empty())
        else {
            return Ok(response);
        };
        if !matches!(response.status().as_u16(), 301 | 302 | 303 | 307 | 308) {
            return Ok(response);
        }
        let next = url
            .join(location.to_str().map_err(|_| Error::InvalidUrl)?)
            .map_err(|_| Error::InvalidUrl)?;
        if (url.scheme() == "https" && next.scheme() != "https")
            || !next.username().is_empty()
            || next.password().is_some()
        {
            return Err(Error::InvalidUrl);
        }
        // 自定义头也可能是凭据。离开原站点后，后续即使再跳回也不恢复这些头。
        if next.origin() != url.origin() {
            headers.clear();
        }
        url = next;
    }
    Err(Error::RedirectLimit)
}

pub(crate) fn read_error(error: io::Error) -> Error {
    if matches!(
        error.kind(),
        io::ErrorKind::InvalidData | io::ErrorKind::UnexpectedEof
    ) {
        return Error::Network;
    }
    error
        .get_ref()
        .and_then(|inner| inner.downcast_ref::<Error>())
        .copied()
        .unwrap_or(Error::Io)
}

pub(crate) async fn save(
    response: Response<RuleBody>,
    target: Target,
    limit: usize,
) -> Result<(FetchResult, Option<Stage>), Error> {
    let mut result = FetchResult {
        status: response.status().as_u16(),
        ..FetchResult::default()
    };
    for name in response.headers().keys() {
        let value = &response.headers()[name];
        result.header.insert(
            name.to_string(),
            String::from_utf8_lossy(value.as_bytes()).into_owned(),
        );
    }
    if response.status() != StatusCode::OK {
        return Ok((result, None));
    }
    if response
        .headers()
        .get(header::CONTENT_ENCODING)
        .is_some_and(|value| value.as_bytes().eq_ignore_ascii_case(b"gzip"))
    {
        result.header.remove("content-encoding");
        result.header.remove("content-length");
    }
    let mut body = reader(response, limit)?;
    let (stage, file) = spawn_blocking(move || target.stage())
        .await
        .map_err(|_| Error::Io)??;
    let mut file = tokio::fs::File::from_std(file);
    if tokio::io::copy(&mut body, &mut file)
        .await
        .map_err(read_error)?
        > limit as u64
    {
        return Err(Error::TooLarge);
    }
    file.flush().await.map_err(|_| Error::Io)?;
    Ok((result, Some(stage)))
}

pub(crate) fn reader(
    response: Response<RuleBody>,
    limit: usize,
) -> Result<Box<dyn AsyncRead + Send + Unpin>, Error> {
    if response
        .headers()
        .get(header::CONTENT_LENGTH)
        .and_then(|v| v.to_str().ok()?.parse::<u64>().ok())
        .is_some_and(|n| n > limit as u64)
    {
        return Err(Error::TooLarge);
    }
    let gzip = match response.headers().get(header::CONTENT_ENCODING) {
        Some(value) if value.as_bytes().eq_ignore_ascii_case(b"gzip") => true,
        Some(value) if !value.is_empty() && !value.as_bytes().eq_ignore_ascii_case(b"identity") => {
            return Err(Error::Network);
        }
        _ => false,
    };
    // 压缩前后分别限流；即使响应没有 Content-Length，也不能吞掉无限输入。
    let mut remaining = limit;
    let stream = response.into_body().into_data_stream().map(move |item| {
        let data = item.map_err(|e| io::Error::other(Error::from(e)))?;
        remaining = remaining
            .checked_sub(data.len())
            .ok_or_else(|| io::Error::other(Error::TooLarge))?;
        Ok::<_, io::Error>(data)
    });
    let input = StreamReader::new(stream);
    if !gzip {
        return Ok(Box::new(input));
    }
    let mut decoder = GzipDecoder::new(input);
    decoder.multiple_members(true);
    Ok(Box::new(decoder.take(limit as u64 + 1)))
}
