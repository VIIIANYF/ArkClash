use std::net::IpAddr;
use std::time::Duration;

use ark_ctrl::ApiError;
use axum::body::Body;
use axum::http::{Method, StatusCode};
use mahoro_common::metadata::{InboundType, Metadata, Network};
use mahoro_dns::resolver::{IpFamily, QueryInitiator, isolated_request, with_query_initiator};
use serde::{Deserialize, Serialize};
use tokio::time::{Instant, timeout_at};
use tokio_util::sync::CancellationToken;
use url::Url;

use crate::{Handler, Runtime, canceled, decode, invalid};

#[derive(Default, Deserialize)]
#[serde(default, deny_unknown_fields, rename_all = "camelCase")]
struct WireRequest {
    target: String,
    resolve_dns: Option<bool>,
}

pub struct RuleTestRequest {
    target: String,
    host: String,
    ip: Option<IpAddr>,
    port: u16,
    resolve_dns: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RuleTestResponse {
    pub target: String,
    pub host: String,
    pub port: u16,
    pub mode: &'static str,
    pub rule_type: String,
    pub rule_payload: String,
    pub rule_index: usize,
    pub rule_total: usize,
    pub adapter: String,
    pub chain: Vec<String>,
    pub resolved_ip: String,
    pub dns_mode: &'static str,
    pub dns_error: &'static str,
    pub blocked: bool,
    pub direct: bool,
    pub delay: u64,
    pub boot_id: String,
    pub revision: u64,
}

impl RuleTestRequest {
    pub async fn decode(method: &Method, body: Body) -> Result<Self, ApiError> {
        if method != Method::POST {
            return Err(ApiError::new(
                StatusCode::METHOD_NOT_ALLOWED,
                "invalid_rule_test_method",
            ));
        }
        let wire: WireRequest = decode(body, 4 << 10, "invalid_rule_test_request").await?;
        Self::parse(&wire.target, wire.resolve_dns.unwrap_or(true))
    }

    pub fn parse(raw: &str, resolve_dns: bool) -> Result<Self, ApiError> {
        let bad = || invalid("invalid_rule_test_target");
        let target = raw.trim();
        if target.is_empty() || target.len() > 512 || target.bytes().any(|b| b <= b' ' || b == 127)
        {
            return Err(bad());
        }
        let parsed;
        let (host, port) = if target.contains("://") {
            parsed = Url::parse(target).map_err(|_| bad())?;
            let port = parsed
                .port()
                .unwrap_or(if parsed.scheme() == "http" { 80 } else { 443 });
            (parsed.host_str().ok_or_else(bad)?, port)
        } else {
            let authority = target.split_once('/').map_or(target, |(host, _)| host);
            if authority.parse::<IpAddr>().is_ok() || authority.ends_with(']') {
                (authority, 443)
            } else if let Some((host, port)) = authority.rsplit_once(':') {
                if !port.bytes().all(|b| b.is_ascii_digit()) {
                    return Err(bad());
                }
                (host, port.parse::<u16>().map_err(|_| bad())?)
            } else {
                (authority, 443)
            }
        };
        let host = host.strip_suffix('.').unwrap_or(host);
        let bracketed = host
            .strip_prefix('[')
            .and_then(|name| name.strip_suffix(']'));
        let host = bracketed.unwrap_or(host);
        let ip = host.parse::<IpAddr>().ok();
        if port == 0
            || host.is_empty()
            || (ip.is_none() && (bracketed.is_some() || host.contains([':', '[', ']', '@'])))
        {
            return Err(bad());
        }
        Ok(Self {
            target: target.to_owned(),
            host: if ip.is_some() {
                String::new()
            } else {
                host.to_owned()
            },
            ip,
            port,
            resolve_dns,
        })
    }
}

fn changed() -> ApiError {
    ApiError::new(StatusCode::CONFLICT, "rule_test_runtime_changed")
}

fn failed() -> ApiError {
    ApiError::new(StatusCode::SERVICE_UNAVAILABLE, "rule_test_failed")
}

impl Handler {
    /// 只验证 boot 和运行修订；自动选路通知不改变匹配使用的配置。
    pub async fn rule_test(
        &self,
        runtime: Option<&Runtime>,
        request: RuleTestRequest,
        cancel: &CancellationToken,
    ) -> Result<RuleTestResponse, ApiError> {
        let runtime =
            runtime.ok_or_else(|| ApiError::new(StatusCode::CONFLICT, "rule_test_not_ready"))?;
        let _slot = self.acquire()?;
        let result = tokio::select! {
            biased;
            () = cancel.cancelled() => return Err(canceled()),
            () = runtime.generation.cancelled() => return Err(changed()),
            result = isolated_request(dry_run(runtime, request)) => result,
        };
        if runtime.generation.is_cancelled() {
            return Err(changed());
        }
        result
    }
}

async fn dry_run(
    runtime: &Runtime,
    request: RuleTestRequest,
) -> Result<RuleTestResponse, ApiError> {
    let metadata = Metadata {
        network: Network::Tcp,
        inbound_type: InboundType::Inner,
        host: request.host.clone(),
        dst_ip: request.ip,
        dst_port: request.port,
        // 与 Mahoro 的 inner::dial_inner_tcp 一致，不能填宿主应用名。
        process: "mihomo".to_owned(),
        skip_mitm: true,
        ..Default::default()
    };
    let started = Instant::now();
    let deadline = started + Duration::from_secs(5);
    let matched = timeout_at(deadline, runtime.tunnel.dry_run_match(metadata))
        .await
        .map_err(|_| failed())?
        .map_err(|_| failed())?;
    let mut resolved = matched.resolved_ip;
    let mut dns_error = "";
    // resolveDns 只控制匹配后的额外解析，不跳过 IP 规则本身需要的 DNS 查询。
    if request.resolve_dns && !matched.blocked && resolved.is_none() && !request.host.is_empty() {
        let lookup = with_query_initiator(
            QueryInitiator::Rule,
            runtime.tunnel.resolver().resolve_real_ip(&request.host),
        );
        let dns_deadline = deadline.min(Instant::now() + Duration::from_millis(2500));
        match timeout_at(dns_deadline, lookup).await {
            Ok(Ok(answer)) => resolved = answer.choose_ip(IpFamily::V4),
            Ok(Err(_)) => dns_error = "dns_resolve_failed",
            Err(_) => dns_error = "dns_timeout",
        }
    }
    Ok(RuleTestResponse {
        target: request.target,
        host: request.ip.map_or(request.host, |ip| ip.to_string()),
        port: request.port,
        mode: matched.mode.as_str(),
        rule_type: matched.rule_type,
        rule_payload: matched.rule_payload,
        rule_index: matched.rule_index,
        rule_total: matched.rule_total,
        adapter: matched.adapter,
        chain: matched.chain,
        resolved_ip: resolved.map(|ip| ip.to_string()).unwrap_or_default(),
        dns_mode: matched.dns_mode.as_str(),
        dns_error,
        blocked: matched.blocked,
        direct: matched.direct,
        delay: started.elapsed().as_millis() as u64,
        boot_id: runtime.boot_id.clone(),
        revision: runtime.revision,
    })
}
