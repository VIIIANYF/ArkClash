use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
    time::Duration,
};

use axum::{
    body::{Bytes, to_bytes},
    extract::Request,
    http::{Method, StatusCode, header},
    response::{IntoResponse, Response},
};
use tokio::{sync::oneshot, time::sleep};
use tokio_util::sync::CancellationToken;

use crate::ApiError;

// 订阅操作除了下载，还要等待校验、持久化和热切换。
const COMMAND_TIMEOUT: Duration = Duration::from_secs(150);
const COMMAND_LIMIT: usize = 1 << 20;

/// 只负责非阻塞投递到 TSFN。投递失败时允许在返回前同步调用 `Commands::reply`。
pub type Dispatcher = Arc<dyn Fn(i64, &str, &str) + Send + Sync>;

pub struct CommandReply {
    pub status: StatusCode,
    pub body: Bytes,
}

impl IntoResponse for CommandReply {
    fn into_response(self) -> Response {
        (
            self.status,
            [(header::CONTENT_TYPE, "application/json")],
            self.body,
        )
            .into_response()
    }
}

#[derive(Default)]
struct State {
    dispatcher: Option<Dispatcher>,
    next_id: i64,
    pending: HashMap<i64, oneshot::Sender<Result<CommandReply, ApiError>>>,
    stopped: CancellationToken,
}

/// 同一进程重启内核时复用此实例和递增的命令 ID，避免迟到的 ArkTS 回复唤醒新请求。
pub struct Commands {
    state: Mutex<State>,
    timeout: Duration,
}

impl Default for Commands {
    fn default() -> Self {
        Self::new(COMMAND_TIMEOUT)
    }
}

fn unavailable() -> ApiError {
    ApiError::new(
        StatusCode::SERVICE_UNAVAILABLE,
        "command handler is not ready",
    )
}

fn bad_request() -> ApiError {
    ApiError::new(StatusCode::BAD_REQUEST, "invalid command request")
}

// HTTP 断开会直接丢弃 handler future，不能只在 await 正常结束时清理。
struct Pending<'a> {
    commands: &'a Commands,
    id: i64,
    timeout: Duration,
    receiver: oneshot::Receiver<Result<CommandReply, ApiError>>,
}

impl Pending<'_> {
    async fn wait(mut self, cancel: &CancellationToken) -> Result<CommandReply, ApiError> {
        tokio::select! {
            biased;
            _ = cancel.cancelled() => Err(unavailable()),
            _ = sleep(self.timeout) => Err(ApiError::new(StatusCode::GATEWAY_TIMEOUT, "command timed out")),
            reply = &mut self.receiver => reply.unwrap_or_else(|_| Err(unavailable())),
        }
    }
}

impl Drop for Pending<'_> {
    fn drop(&mut self) {
        self.commands.state.lock().unwrap().pending.remove(&self.id);
    }
}

impl Commands {
    pub fn new(timeout: Duration) -> Self {
        Self {
            state: Mutex::default(),
            timeout: if timeout.is_zero() {
                COMMAND_TIMEOUT
            } else {
                timeout
            },
        }
    }

    pub fn set_dispatcher(&self, dispatcher: Option<Dispatcher>) {
        let previous = std::mem::replace(&mut self.state.lock().unwrap().dispatcher, dispatcher);
        drop(previous);
    }

    pub fn has_dispatcher(&self) -> bool {
        self.state.lock().unwrap().dispatcher.is_some()
    }

    /// 退休当前代次，唤醒正在读取请求体或等待回复的调用。下一次启用须重新设置 dispatcher。
    pub fn shutdown(&self) {
        let mut state = self.state.lock().unwrap();
        let dispatcher = state.dispatcher.take();
        let pending = std::mem::take(&mut state.pending);
        let stopped = std::mem::take(&mut state.stopped);
        stopped.cancel();
        drop(state);
        drop(pending);
        drop(dispatcher);
    }

    /// 只交付第一份回复。超时、断开或重复的回复不再复制正文。
    pub fn reply(&self, id: i64, status: i32, body: impl Into<Bytes>) -> bool {
        let Some(sender) = self.state.lock().unwrap().pending.remove(&id) else {
            return false;
        };
        let reply = u16::try_from(status)
            .ok()
            .filter(|code| (200..=599).contains(code))
            .and_then(|code| StatusCode::from_u16(code).ok())
            .map(|status| CommandReply {
                status,
                body: body.into(),
            })
            .ok_or_else(|| ApiError::new(StatusCode::BAD_GATEWAY, "invalid command reply"));
        sender.send(reply).is_ok()
    }

    /// 请求经上层鉴权后调用。只转发 UI 的三个命令入口，不向 HTTP 开放内核主动发起的命令。
    pub async fn forward(&self, request: Request) -> Result<CommandReply, ApiError> {
        let (parts, body) = request.into_parts();
        if parts.method != Method::POST {
            return Err(ApiError::new(
                StatusCode::METHOD_NOT_ALLOWED,
                "POST required",
            ));
        }
        let path = parts.uri.path();
        let name = path
            .strip_prefix("/arkclash/")
            .unwrap_or_else(|| path.trim_start_matches('/'));
        if !matches!(name, "vpn/connect" | "vpn/disconnect")
            && !name
                .strip_prefix("profiles/")
                .is_some_and(|op| !op.is_empty() && !op.contains('/'))
        {
            return Err(ApiError::new(StatusCode::NOT_FOUND, "unknown command"));
        }
        let stopped = {
            let state = self.state.lock().unwrap();
            if state.dispatcher.is_none() {
                return Err(unavailable());
            }
            state.stopped.clone()
        };
        // 超限不能只转发前缀，否则前缀恰好是一份完整 JSON 时会执行部分请求。
        let bytes = stopped
            .run_until_cancelled(to_bytes(body, COMMAND_LIMIT))
            .await
            .ok_or_else(unavailable)?
            .map_err(|_| bad_request())?;
        let body = std::str::from_utf8(&bytes).map_err(|_| bad_request())?;
        let pending = self.dispatch(name, body, &stopped)?;
        // TSFN 已经复制了正文，等待热切换时不再持有请求头和订阅数据。
        drop(bytes);
        drop(parts);
        pending.wait(&stopped).await
    }

    /// 取消和超时只停止等待，不撤销已经交给 VPN 扩展的操作。排队的归因请求还要由调用方
    /// 根据入队时间限制剩余等待时间。
    pub async fn invoke(
        &self,
        name: &str,
        body: &str,
        cancel: &CancellationToken,
    ) -> Result<CommandReply, ApiError> {
        self.dispatch(name, body, cancel)?.wait(cancel).await
    }

    fn dispatch(
        &self,
        name: &str,
        body: &str,
        cancel: &CancellationToken,
    ) -> Result<Pending<'_>, ApiError> {
        // C 回调用 NUL 结尾的字符串，拒绝会被截断的载荷。
        if name.contains('\0') || body.contains('\0') {
            return Err(bad_request());
        }
        let (dispatcher, id, receiver) = {
            let mut state = self.state.lock().unwrap();
            if cancel.is_cancelled() {
                return Err(unavailable());
            }
            let dispatcher = state.dispatcher.clone().ok_or_else(unavailable)?;
            state.next_id += 1;
            let id = state.next_id;
            let (sender, receiver) = oneshot::channel();
            state.pending.insert(id, sender);
            (dispatcher, id, receiver)
        };
        let timeout = match name {
            "usage/connection-app" => self.timeout.min(Duration::from_millis(750)),
            "vpn/stalled" | "vpn/proxy-health" => self.timeout.min(Duration::from_secs(3)),
            _ => self.timeout,
        };
        let pending = Pending {
            commands: self,
            id,
            timeout,
            receiver,
        };
        dispatcher(id, name, body);
        Ok(pending)
    }
}
