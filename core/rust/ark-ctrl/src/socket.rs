use std::time::Duration;

use axum::{
    body::Body,
    extract::Request,
    http::{StatusCode, Version, header},
    response::Response,
};
use base64::{Engine, engine::general_purpose::STANDARD};
use futures_util::{SinkExt, Stream, StreamExt};
use hyper::upgrade::OnUpgrade;
use hyper_util::rt::TokioIo;
use tokio::time::timeout;
use tokio_tungstenite::{
    WebSocketStream,
    tungstenite::{
        Message, Utf8Bytes,
        handshake::server::create_response_with_body,
        protocol::{CloseFrame, Role, WebSocketConfig, frame::coding::CloseCode},
    },
};
use tokio_util::{sync::CancellationToken, task::TaskTracker};

use crate::ApiError;

const WRITE_TIMEOUT: Duration = Duration::from_secs(5);

pub struct SocketUpgrade {
    connection: OnUpgrade,
    response: Response,
}

impl SocketUpgrade {
    /// 鉴权后、登记订阅前调用。各路由可沿用自己的握手错误码。
    pub fn new(mut request: Request, invalid: &'static str) -> Result<Self, ApiError> {
        let invalid = || ApiError::new(StatusCode::BAD_REQUEST, invalid);
        // 协议栈只检查首个 Connection 字段，且不校验随机数长度。
        let upgrade = request
            .headers()
            .get_all(header::CONNECTION)
            .iter()
            .any(|value| {
                value
                    .as_bytes()
                    .split(|b| *b == b',')
                    .any(|token| token.trim_ascii().eq_ignore_ascii_case(b"upgrade"))
            });
        let key = request
            .headers()
            .get(header::SEC_WEBSOCKET_KEY)
            .ok_or_else(invalid)?;
        if request.version() != Version::HTTP_11
            || !upgrade
            || STANDARD.decode_slice(key.as_bytes(), &mut [0; 16]) != Ok(16)
        {
            return Err(invalid());
        }
        request.headers_mut().insert(
            header::CONNECTION,
            header::HeaderValue::from_static("upgrade"),
        );
        let response = create_response_with_body(&request, Body::empty).map_err(|_| invalid())?;
        let connection = request
            .extensions_mut()
            .remove::<OnUpgrade>()
            .ok_or_else(invalid)?;
        Ok(Self {
            connection,
            response,
        })
    }
}

/// 一个 controller 代次的推送任务。升级连接不再受 HTTP 服务的关闭流程管理。
#[derive(Default)]
pub struct SocketSessions {
    stop: CancellationToken,
    tasks: TaskTracker,
}

impl SocketSessions {
    /// 每次只拉取一帧；流负责定义自己的丢弃、合并或 reset 语义。
    pub fn serve(
        &self,
        upgrade: SocketUpgrade,
        frames: impl Stream<Item = Utf8Bytes> + Send + 'static,
    ) -> Result<Response, ApiError> {
        self.serve_cancellable(upgrade, frames, self.stop.clone())
    }

    /// 配置换代时即使写端正被慢客户端阻塞，也要释放这一代持有的订阅。
    pub fn serve_cancellable(
        &self,
        upgrade: SocketUpgrade,
        frames: impl Stream<Item = Utf8Bytes> + Send + 'static,
        cancel: CancellationToken,
    ) -> Result<Response, ApiError> {
        // 连等待 101 写出的阶段也要可取消，不能交给 axum 的独立 on_upgrade 任务。
        let stop = self.stop.clone();
        let task = self.tasks.track_future(async move {
            tokio::select! {
                biased;
                _ = stop.cancelled() => (),
                _ = cancel.cancelled() => (),
                _ = push(upgrade.connection, frames) => (),
            }
        });
        // 先登记再检查关闭标记，避免 shutdown 在检查与 spawn 之间漏掉任务。
        if self.tasks.is_closed() {
            return Err(ApiError::new(
                StatusCode::SERVICE_UNAVAILABLE,
                "controller stopped",
            ));
        }
        tokio::spawn(task);
        Ok(upgrade.response)
    }

    pub async fn shutdown(&self) {
        self.tasks.close();
        self.stop.cancel();
        self.tasks.wait().await;
    }
}

impl Drop for SocketSessions {
    fn drop(&mut self) {
        self.stop.cancel();
    }
}

async fn push(connection: OnUpgrade, frames: impl Stream<Item = Utf8Bytes>) {
    let Ok(Ok(connection)) = timeout(WRITE_TIMEOUT, connection).await else {
        return;
    };
    let config = WebSocketConfig::default()
        .read_buffer_size(4096)
        .write_buffer_size(0)
        .max_message_size(Some(4096))
        .max_frame_size(Some(4096));
    let mut socket =
        WebSocketStream::from_raw_socket(TokioIo::new(connection), Role::Server, Some(config))
            .await;
    let mut frames = std::pin::pin!(frames);
    loop {
        // 半个控制帧不能占住写端；完整 Ping/Close 的回复由协议栈排队，同样受写超时约束。
        let result = tokio::select! {
            message = socket.next() => match message {
                Some(Ok(Message::Ping(_))) => timeout(WRITE_TIMEOUT, socket.flush()).await,
                Some(Ok(Message::Close(_))) => {
                    let _ = timeout(WRITE_TIMEOUT, socket.flush()).await;
                    return;
                }
                Some(Ok(Message::Pong(_))) => continue,
                Some(Ok(_)) => {
                    let close = CloseFrame { code: CloseCode::Protocol, reason: Utf8Bytes::default() };
                    let _ = timeout(WRITE_TIMEOUT, socket.close(Some(close))).await;
                    return;
                }
                _ => return,
            },
            frame = frames.next() => {
                let Some(text) = frame else { return };
                timeout(WRITE_TIMEOUT, socket.send(Message::Text(text))).await
            }
        };
        if !matches!(result, Ok(Ok(()))) {
            return;
        }
    }
}
