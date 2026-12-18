//! 探测与规则测试共用四个执行名额。调用方先解码，再取当前运行快照，不跨网络等待持有核心锁。

#![forbid(unsafe_code)]

mod body;
mod rules;
mod service;

use std::fmt;
use std::marker::PhantomData;
use std::sync::Arc;
use std::time::Duration;

use ark_ctrl::ApiError;
use axum::body::Body;
use axum::http::StatusCode;
use mahoro_core::{config::RawConfig, tunnel::Tunnel};
use serde::de::{DeserializeOwned, MapAccess, Visitor, value::MapAccessDeserializer};
use serde::{Deserialize, Deserializer};
use tokio::sync::{Semaphore, SemaphorePermit};
use tokio::time::{Instant, timeout_at};
use tokio_util::sync::CancellationToken;

pub use rules::{RuleTestRequest, RuleTestResponse};
pub use service::{Request, Response};

/// 一次发布的运行快照。替换 boot 或 revision 时取消旧 `generation`，
/// 自动选路标识或修订变化时取消旧 `route`。新快照不能复用已经退休的令牌。
#[derive(Clone)]
pub struct Runtime {
    tunnel: Arc<Tunnel>,
    raw: Arc<RawConfig>,
    boot_id: String,
    revision: u64,
    pub generation: CancellationToken,
    pub route: CancellationToken,
}

impl Runtime {
    pub fn new(
        tunnel: Arc<Tunnel>,
        raw: Arc<RawConfig>,
        boot_id: impl Into<String>,
        revision: u64,
    ) -> Self {
        Self {
            tunnel,
            raw,
            boot_id: boot_id.into(),
            revision,
            generation: CancellationToken::new(),
            route: CancellationToken::new(),
        }
    }

    fn current(&self) -> bool {
        !self.generation.is_cancelled() && !self.route.is_cancelled()
    }
}

/// 同一控制器的所有代次共享一个实例，退休中的请求仍占用自己的名额。
pub struct Handler {
    slots: Semaphore,
}

impl Default for Handler {
    fn default() -> Self {
        Self {
            slots: Semaphore::new(4),
        }
    }
}

impl Handler {
    fn acquire(&self) -> Result<SemaphorePermit<'_>, ApiError> {
        self.slots
            .try_acquire()
            .map_err(|_| ApiError::new(StatusCode::TOO_MANY_REQUESTS, "probe_capacity"))
    }

    /// `None` 表示未运行。单个控制面请求的所有跳转共享一个期限。
    pub async fn probe(
        &self,
        runtime: Option<&Runtime>,
        request: Request,
        cancel: &CancellationToken,
    ) -> Result<Response, ApiError> {
        self.batch(runtime.ok_or_else(changed)?, cancel)
            .probe(request)
            .await
    }

    /// 多步骤服务检查只创建一批；等待下一步骤的时间也计入整批预算。
    pub fn batch<'a>(&'a self, runtime: &'a Runtime, cancel: &'a CancellationToken) -> Batch<'a> {
        Batch {
            handler: self,
            runtime,
            cancel,
            deadline: Instant::now() + Duration::from_secs(60),
        }
    }
}

pub struct Batch<'a> {
    handler: &'a Handler,
    runtime: &'a Runtime,
    cancel: &'a CancellationToken,
    deadline: Instant,
}

impl Batch<'_> {
    pub async fn probe(&self, request: Request) -> Result<Response, ApiError> {
        let runtime = self.runtime;
        if !runtime.current() {
            return Err(changed());
        }
        let now = Instant::now();
        if now >= self.deadline {
            return Err(expired());
        }
        let deadline = self.deadline.min(now + request.timeout);
        // 网络 Future 和响应体在当前任务内执行；取消、超时或丢弃时先释放连接，再归还名额。
        let _slot = self.handler.acquire()?;
        let result = tokio::select! {
            biased;
            () = self.cancel.cancelled() => return Err(canceled()),
            () = runtime.generation.cancelled() => return Err(changed()),
            () = runtime.route.cancelled() => return Err(changed()),
            result = timeout_at(deadline, service::send(runtime, request, self.cancel)) => result,
        };
        if !runtime.current() {
            return Err(changed());
        }
        if Instant::now() >= deadline {
            return Err(expired());
        }
        result.map_err(|_| expired())?
    }
}

fn changed() -> ApiError {
    ApiError::new(StatusCode::CONFLICT, "probe_runtime_changed")
}

fn expired() -> ApiError {
    ApiError::new(StatusCode::GATEWAY_TIMEOUT, "probe_timeout")
}

fn canceled() -> ApiError {
    ApiError::new(StatusCode::REQUEST_TIMEOUT, "canceled")
}

fn invalid(message: &'static str) -> ApiError {
    ApiError::new(StatusCode::BAD_REQUEST, message)
}

// serde 派生的结构体也接受位置数组；控制面只能按字段名提交，不能绕过字段校验。
struct Object<T>(T);

impl<'de, T: Deserialize<'de>> Deserialize<'de> for Object<T> {
    fn deserialize<D: Deserializer<'de>>(decoder: D) -> Result<Self, D::Error> {
        struct Fields<T>(PhantomData<T>);

        impl<'de, T: Deserialize<'de>> Visitor<'de> for Fields<T> {
            type Value = Object<T>;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("JSON object")
            }

            fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<Self::Value, A::Error> {
                T::deserialize(MapAccessDeserializer::new(map)).map(Object)
            }
        }

        decoder.deserialize_map(Fields(PhantomData))
    }
}

async fn decode<T: DeserializeOwned>(
    body: Body,
    limit: usize,
    message: &'static str,
) -> Result<T, ApiError> {
    let Object(value) = ark_ctrl::decode_json(body, limit, message).await?;
    Ok(value)
}
