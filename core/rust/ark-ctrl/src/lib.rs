#![forbid(unsafe_code)]

mod commands;
mod events;
mod socket;

pub use commands::{CommandReply, Commands, Dispatcher};
pub use events::{EventBus, Subscription};
pub use socket::{SocketSessions, SocketUpgrade};
pub use tokio_tungstenite::tungstenite::Utf8Bytes;

use std::borrow::Cow;

use axum::{
    Json,
    body::{Body, to_bytes},
    http::StatusCode,
    response::{IntoResponse, Response},
};
use serde::{Serialize, de::DeserializeOwned};

pub const SETTINGS_LIMIT: usize = 128 << 10;

#[derive(Debug, Serialize)]
pub struct ApiError {
    #[serde(skip)]
    pub status: StatusCode,
    pub message: Cow<'static, str>,
}

impl ApiError {
    pub fn new(status: StatusCode, message: impl Into<Cow<'static, str>>) -> Self {
        Self {
            status,
            message: message.into(),
        }
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        (self.status, Json(self)).into_response()
    }
}

/// 只接受一份完整的 JSON。设置请求的各层结构需声明 `#[serde(deny_unknown_fields)]`。
/// 读失败、超限和字段错误统一返回路由约定的错误码，不能把带凭据的解析错误返回给客户端。
pub async fn decode_json<T: DeserializeOwned>(
    body: Body,
    limit: usize,
    invalid: &'static str,
) -> Result<T, ApiError> {
    let bad_request = || ApiError::new(StatusCode::BAD_REQUEST, invalid);
    let bytes = to_bytes(body, limit).await.map_err(|_| bad_request())?;
    serde_json::from_slice(&bytes).map_err(|_| bad_request())
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{body::Bytes, http::header};
    use futures_util::stream;
    use serde::Deserialize;

    #[derive(Debug, Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Request {
        revision: String,
    }

    #[tokio::test]
    async fn typed_body_checks_streamed_bytes_and_never_echoes_input() {
        let valid = br#"{"revision":"9007199254740993"}"#;
        let decode = |body| decode_json::<Request>(body, valid.len(), "invalid_revision");
        let body =
            Body::from_stream(stream::iter(valid.iter().map(|byte| {
                Ok::<_, std::io::Error>(Bytes::from_static(std::slice::from_ref(byte)))
            })));
        assert_eq!(decode(body).await.unwrap().revision, "9007199254740993");

        let trailing = Body::from_stream(stream::iter([
            Ok::<_, std::io::Error>(Bytes::from_static(valid)),
            Ok(Bytes::from_static(b" ")),
        ]));
        let failed = Body::from_stream(stream::iter([
            Ok(Bytes::from_static(valid)),
            Err(std::io::Error::other("private")),
        ]));
        for body in [
            trailing,
            failed,
            Body::from(r#"{"revision":"x"} {}"#),
            Body::from(r#"{"revision":"x","secret":"x"}"#),
            Body::from(r#"{"revision":42}"#),
        ] {
            let response = decode(body).await.unwrap_err().into_response();
            assert_eq!(response.status(), StatusCode::BAD_REQUEST);
            assert_eq!(response.headers()[header::CONTENT_TYPE], "application/json");
            assert_eq!(
                to_bytes(response.into_body(), 128).await.unwrap(),
                r#"{"message":"invalid_revision"}"#
            );
        }
    }
}
