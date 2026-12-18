use std::collections::HashMap;
use std::time::Duration;

use ark_ctrl::ApiError;
use ark_ruletunnel::{Error, HeaderDelay, RuleTransport};
use axum::body::{Body, Bytes};
use axum::http::header::{
    ACCEPT, ACCEPT_ENCODING, AUTHORIZATION, CONTENT_ENCODING, CONTENT_TYPE, HeaderName,
    HeaderValue, LOCATION, USER_AGENT,
};
use axum::http::{HeaderMap, Method, Request as HttpRequest, StatusCode};
use http_body_util::Full;
use serde::{Deserialize, Serialize};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;
use url::{Position, Url};

use crate::{Runtime, body::Mode, decode, expired, invalid};

#[derive(Default, Deserialize)]
#[serde(default, deny_unknown_fields, rename_all = "camelCase")]
struct WireRequest {
    url: String,
    method: String,
    body_mode: String,
    headers: Option<HashMap<String, String>>,
    body: String,
    no_redirect: bool,
    scan_pattern: String,
    timeout: i64,
}

/// 只从控制面正文提取目标请求；不接收控制面的请求头。
pub struct Request {
    url: Url,
    method: Method,
    mode: Mode,
    headers: HeaderMap,
    body: Bytes,
    no_redirect: bool,
    pub(super) timeout: Duration,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Response {
    pub status: u16,
    pub body: String,
    pub url: String,
    pub location: String,
    pub delay: u64,
    pub boot_id: String,
    pub revision: u64,
}

impl Request {
    pub async fn decode(method: &Method, body: Body) -> Result<Self, ApiError> {
        if method != Method::POST {
            return Err(ApiError::new(
                StatusCode::METHOD_NOT_ALLOWED,
                "invalid_probe_method",
            ));
        }
        let wire: WireRequest = decode(body, 16 << 10, "invalid_probe_request").await?;
        let url = target(&wire.url, None).ok_or_else(|| invalid("invalid_probe_url"))?;
        let method = match wire.method.as_str() {
            "GET" => Method::GET,
            "HEAD" => Method::HEAD,
            "POST" => Method::POST,
            _ => return Err(invalid("invalid_probe_method")),
        };
        if !(1..=10_000).contains(&wire.timeout) {
            return Err(invalid("invalid_probe_timeout"));
        }
        if wire.body.len() > 8192 {
            return Err(invalid("invalid_probe_body"));
        }
        let bad_header = || invalid("invalid_probe_headers");
        let mut headers = HeaderMap::new();
        for (key, value) in wire.headers.into_iter().flatten() {
            let name = HeaderName::from_bytes(key.as_bytes()).map_err(|_| bad_header())?;
            if name != ACCEPT && name != CONTENT_TYPE && name != USER_AGENT && name != AUTHORIZATION
            {
                return Err(bad_header());
            }
            let mut value = HeaderValue::try_from(value).map_err(|_| bad_header())?;
            value.set_sensitive(name == AUTHORIZATION);
            if headers.insert(name, value).is_some() {
                return Err(bad_header());
            }
        }
        Ok(Self {
            url,
            method,
            mode: Mode::parse(&wire.body_mode, &wire.scan_pattern)?,
            headers,
            body: wire.body.into(),
            no_redirect: wire.no_redirect,
            timeout: Duration::from_millis(wire.timeout as u64),
        })
    }

    fn redirect(
        &mut self,
        status: StatusCode,
        location: &str,
        count: usize,
    ) -> Result<bool, ApiError> {
        if self.no_redirect || location.is_empty() {
            return Ok(false);
        }
        let replay = match status {
            StatusCode::MOVED_PERMANENTLY | StatusCode::FOUND | StatusCode::SEE_OTHER => false,
            StatusCode::TEMPORARY_REDIRECT | StatusCode::PERMANENT_REDIRECT => true,
            _ => return Ok(false),
        };
        if count >= 10 {
            return Err(failed());
        }
        let next = target(location, Some(&self.url)).ok_or_else(failed)?;
        if !same_origin(&self.url, &next) {
            if replay && !self.body.is_empty() {
                return Ok(false);
            }
            // 永久修改后续请求使用的头，跳回初始源也不能恢复凭据。
            self.headers.remove(AUTHORIZATION);
        }
        if !replay {
            if self.method != Method::HEAD {
                self.method = Method::GET;
            }
            self.body = Bytes::new();
            self.headers.remove(CONTENT_TYPE);
        }
        self.url = next;
        Ok(true)
    }
}

fn target(raw: &str, base: Option<&Url>) -> Option<Url> {
    if raw.len() > 2048
        || raw.trim() != raw
        || raw.bytes().any(|b| b == b'\\' || b.is_ascii_control())
    {
        return None;
    }
    // URL 标准化会吞掉空用户名和多余的斜杠；在标准化之前排除有歧义的授权段。
    let authority = if let Some((scheme, rest)) = raw.split_once("://")
        && !scheme.contains(['/', '?', '#'])
    {
        Some(rest)
    } else if base.is_some() {
        raw.strip_prefix("//")
    } else {
        return None;
    };
    if let Some(authority) = authority {
        let host = authority.split(['/', '?', '#']).next()?;
        if host.is_empty() || host.contains('@') {
            return None;
        }
    }
    let url = Url::options().base_url(base).parse(raw).ok()?;
    (matches!(url.scheme(), "http" | "https")
        && url.has_host()
        && url.username().is_empty()
        && url.password().is_none()
        && url.port() != Some(0)
        && url.as_str().len() <= 2048)
        .then_some(url)
}

fn same_origin(a: &Url, b: &Url) -> bool {
    a.scheme() == b.scheme()
        && a.host() == b.host()
        && a.port_or_known_default() == b.port_or_known_default()
}

#[cfg(test)]
#[test]
fn origin_uses_scheme_host_and_effective_port_not_subdomain_or_authority_suffix() {
    let base = target("https://example.test:443/path", None).unwrap();
    for valid in ["/other", "https://EXAMPLE.test/", "//example.test:443/"] {
        assert!(same_origin(&base, &target(valid, Some(&base)).unwrap()));
    }
    for other in [
        "http://example.test:443/",
        "https://sub.example.test/",
        "//example.test:444/",
    ] {
        assert!(!same_origin(&base, &target(other, Some(&base)).unwrap()));
    }
    for invalid in [
        "//user@example.test/",
        "//@example.test/",
        "ftp://example.test/",
    ] {
        assert!(target(invalid, Some(&base)).is_none());
    }
}

fn failed() -> ApiError {
    ApiError::new(StatusCode::SERVICE_UNAVAILABLE, "probe_failed")
}

fn transport_error(error: Error) -> ApiError {
    match error {
        Error::Tls => ApiError::new(StatusCode::SERVICE_UNAVAILABLE, "probe_tls_failed"),
        Error::HandshakeTimeout => expired(),
        _ => failed(),
    }
}

pub(super) async fn send(
    runtime: &Runtime,
    mut probe: Request,
    cancel: &CancellationToken,
) -> Result<Response, ApiError> {
    let generation = runtime.generation.clone();
    let route = runtime.route.clone();
    let transport = RuleTransport::new(&runtime.tunnel, &runtime.raw, move || {
        !generation.is_cancelled() && !route.is_cancelled()
    });
    let started = Instant::now();
    let mut count = 0;
    loop {
        count += 1;
        let mut request = HttpRequest::builder()
            .method(probe.method.clone())
            .uri(&probe.url[..Position::AfterQuery])
            .body(Full::new(probe.body.clone()))
            .map_err(|_| failed())?;
        request.headers_mut().clone_from(&probe.headers);
        if probe.method != Method::HEAD {
            request
                .headers_mut()
                .insert(ACCEPT_ENCODING, HeaderValue::from_static("gzip"));
        }
        let response = if runtime.raw.unified_delay {
            transport.request_timed(request, cancel).await
        } else {
            transport.request(request, cancel).await
        }
        .map_err(transport_error)?;
        let delay = response.extensions().get::<HeaderDelay>().map_or_else(
            || started.elapsed().as_millis() as u64,
            |delay| (delay.0.as_millis() as u64).max(1),
        );
        let status = response.status();
        let location = response
            .headers()
            .get(LOCATION)
            .map(|value| String::from_utf8_lossy(value.as_bytes()))
            .unwrap_or_default();
        if probe.redirect(status, &location, count)? {
            continue;
        }
        let location = location.into_owned();
        let body = if probe.method == Method::HEAD || matches!(probe.mode, Mode::None) {
            String::new()
        } else {
            let gzip = response
                .headers()
                .get(CONTENT_ENCODING)
                .is_some_and(|value| value.as_bytes().eq_ignore_ascii_case(b"gzip"));
            probe
                .mode
                .collect(response.into_body(), gzip)
                .await
                .map_err(|_| failed())?
        };
        return Ok(Response {
            status: status.as_u16(),
            body,
            url: probe.url.into(),
            location,
            delay,
            boot_id: runtime.boot_id.clone(),
            revision: runtime.revision,
        });
    }
}
