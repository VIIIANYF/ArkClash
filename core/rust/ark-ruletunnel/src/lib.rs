//! 控制面请求只经当前 Mahoro 规则拨号。连接由请求和响应体独占，转发暂停时也可用。

#![forbid(unsafe_code)]

use std::error::Error as StdError;
use std::future::{Future, poll_fn};
use std::io::ErrorKind;
use std::pin::{Pin, pin};
use std::sync::{Arc, OnceLock};
use std::task::{Context, Poll, ready};
use std::time::Duration;

use futures::channel::mpsc;
use futures::future::{BoxFuture, Fuse, FutureExt};
use futures::stream::StreamExt;
use http::header::{CONNECTION, HOST, HeaderValue, PROXY_AUTHORIZATION};
use http::{Method, Request, Response, Uri, Version};
use hyper::body::{Body, Bytes, Frame, Incoming, SizeHint};
use hyper::client::conn::{http1, http2};
use hyper::rt::Executor;
use hyper_util::rt::TokioIo;
use mahoro_core::{config::RawConfig, inner, tunnel::Tunnel};
use mahoro_tls::{ca::global_trust_roots, client::TlsClient};
use tokio::time::timeout;
use tokio_util::sync::CancellationToken;

const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);

/// 底层错误可能包含订阅地址、证书名或代理返回的任意文本，不保留原文和错误链。
#[derive(Clone, Copy, Debug, Eq, PartialEq, thiserror::Error)]
pub enum Error {
    #[error("canceled")]
    Canceled,
    #[error("invalid_url")]
    InvalidUrl,
    #[error("dial_failed: {0}")]
    Dial(ErrorKind),
    #[error("tls")]
    Tls,
    #[error("handshake_timeout")]
    HandshakeTimeout,
    #[error("http_failed")]
    Http,
    #[error("response_body_failed")]
    Body,
}

type RouteCheck = Arc<dyn Fn() -> bool + Send + Sync>;

pub struct RuleTransport<'a> {
    tunnel: &'a Tunnel,
    certificates: &'a [String],
    tls: OnceLock<Result<TlsClient, Error>>,
    still_current: RouteCheck,
}

impl<'a> RuleTransport<'a> {
    /// `tunnel` 和 `raw` 必须来自同一运行快照。`still_current` 在拨号和收发时同步检查，不能阻塞。
    /// 代次退休时还应取消在途请求的令牌，唤醒等待网络的任务。
    pub fn new(
        tunnel: &'a Tunnel,
        raw: &'a RawConfig,
        still_current: impl Fn() -> bool + Send + Sync + 'static,
    ) -> Self {
        Self {
            tunnel,
            certificates: &raw.tls.custom_certificates,
            tls: OnceLock::new(),
            still_current: Arc::new(still_current),
        }
    }

    fn tls(&self) -> Result<&TlsClient, Error> {
        self.tls
            .get_or_init(|| {
                let roots = global_trust_roots(self.certificates);
                let mut config =
                    TlsClient::rustls_config_with_trust_roots(roots).map_err(|_| Error::Tls)?;
                config.alpn_protocols = vec![b"h2".to_vec(), b"http/1.1".to_vec()];
                Ok(TlsClient::from_rustls_config(config, None))
            })
            .as_ref()
            .map_err(|error| *error)
    }

    /// 单次绝对 HTTP(S) 请求，不跟随重定向，不解压或积存正文。请求头只应包含目标站点的凭据。
    /// 调用方控制总期限和读取上限；丢弃 Future 或响应体会同步释放本次连接。
    pub async fn request<B>(
        &self,
        request: Request<B>,
        cancel: &CancellationToken,
    ) -> Result<Response<RuleBody>, Error>
    where
        B: Body<Data = Bytes> + Send + Unpin + 'static,
        B::Error: Into<Box<dyn StdError + Send + Sync>>,
    {
        let mut guard = Guard {
            canceled: Box::pin(cancel.clone().cancelled_owned()),
            still_current: self.still_current.clone(),
        };
        let mut send = pin!(self.send(request, cancel));
        let response = poll_fn(|cx| {
            guard.check(cx)?;
            let result = ready!(send.as_mut().poll(cx));
            guard.check(cx)?;
            Poll::Ready(result)
        })
        .await?;
        Ok(response.map(|(incoming, driver)| RuleBody {
            stream: (!incoming.is_end_stream()).then_some(Stream {
                incoming,
                driver,
                guard,
            }),
        }))
    }

    async fn send<B>(
        &self,
        mut request: Request<B>,
        cancel: &CancellationToken,
    ) -> Result<Response<(Incoming, Driver)>, Error>
    where
        B: Body<Data = Bytes> + Send + Unpin + 'static,
        B::Error: Into<Box<dyn StdError + Send + Sync>>,
    {
        let uri = request.uri();
        let (secure, host, port) = destination(uri)?;
        if request.method() == Method::CONNECT {
            return Err(Error::InvalidUrl);
        }
        // 不指定代理、不在宿主解析域名。空代理名让内核执行当前模式、规则和节点选择。
        let mut stream = inner::dial_inner_tcp(self.tunnel, host, port, "", cancel)
            .await
            .map_err(|error| Error::Dial(error.kind()))?;
        let mut h2 = false;
        if secure {
            let tls = timeout(HANDSHAKE_TIMEOUT, self.tls()?.connect(stream, host))
                .await
                .map_err(|_| Error::HandshakeTimeout)?
                .map_err(|_| Error::Tls)?;
            h2 = tls.get_ref().1.alpn_protocol() == Some(b"h2");
            stream = Box::new(tls);
        }
        if cancel.is_cancelled() || !(self.still_current)() {
            return Err(Error::Canceled);
        }

        let io = TokioIo::new(stream);
        request.headers_mut().remove(PROXY_AUTHORIZATION);
        if h2 {
            *request.version_mut() = Version::HTTP_2;
            request.headers_mut().remove(HOST);
            let (tasks, queue) = mpsc::unbounded();
            let executor = ScopedExecutor(tasks);
            let (mut sender, connection) =
                timeout(HANDSHAKE_TIMEOUT, http2::handshake(executor.clone(), io))
                    .await
                    .map_err(|_| Error::HandshakeTimeout)?
                    .map_err(|_| Error::Http)?;
            executor.execute(async move {
                let _ = connection.await;
            });
            let driver = queue.for_each_concurrent(None, |task| task);
            read_head(sender.send_request(request), driver).await
        } else {
            *request.version_mut() = Version::HTTP_11;
            let parts = std::mem::take(request.uri_mut()).into_parts();
            let host = HeaderValue::from_str(parts.authority.ok_or(Error::InvalidUrl)?.as_str())
                .map_err(|_| Error::InvalidUrl)?;
            request.headers_mut().insert(HOST, host);
            request
                .headers_mut()
                .insert(CONNECTION, HeaderValue::from_static("close"));
            *request.uri_mut() = Uri::from(parts.path_and_query.ok_or(Error::InvalidUrl)?);
            let (mut sender, connection) = http1::handshake(io).await.map_err(|_| Error::Http)?;
            read_head(sender.send_request(request), async move {
                let _ = connection.await;
            })
            .await
        }
    }
}

fn destination(uri: &Uri) -> Result<(bool, &str, u16), Error> {
    let secure = match uri.scheme_str() {
        Some("https") => true,
        Some("http") => false,
        _ => return Err(Error::InvalidUrl),
    };
    let authority = uri.authority().ok_or(Error::InvalidUrl)?;
    let host = authority.host();
    // 显式端口越界时 port_u16 也会返回 None，不能因此改拨默认端口。
    let port = if authority.as_str() == host {
        if secure { 443 } else { 80 }
    } else {
        authority.port_u16().ok_or(Error::InvalidUrl)?
    };
    let host = host.trim_matches(['[', ']']);
    if host.is_empty() || port == 0 || authority.as_str().contains('@') {
        return Err(Error::InvalidUrl);
    }
    Ok((secure, host, port))
}

struct Guard {
    canceled: BoxFuture<'static, ()>,
    still_current: RouteCheck,
}

impl Guard {
    fn check(&mut self, cx: &mut Context<'_>) -> Result<(), Error> {
        if self.canceled.as_mut().poll(cx).is_ready() || !(self.still_current)() {
            return Err(Error::Canceled);
        }
        Ok(())
    }
}

// Hyper 的 H2 握手会另派连接、上传、响应任务。每条连接只发一次请求，队列只收这几项
// Future，不收数据帧。由本次请求驱动，不能交给 TokioExecutor 留在后台。
#[derive(Clone)]
struct ScopedExecutor(mpsc::UnboundedSender<BoxFuture<'static, ()>>);

impl<F: Future<Output = ()> + Send + 'static> Executor<F> for ScopedExecutor {
    fn execute(&self, future: F) {
        let _ = self.0.unbounded_send(Box::pin(future));
    }
}

type Driver = Fuse<BoxFuture<'static, ()>>;

async fn read_head(
    response: impl Future<Output = Result<Response<Incoming>, hyper::Error>>,
    driver: impl Future<Output = ()> + Send + 'static,
) -> Result<Response<(Incoming, Driver)>, Error> {
    let mut response = pin!(response);
    let mut driver = driver.boxed().fuse();
    let head = poll_fn(|cx| {
        // 对端可能发完立即关连接，驱动退出时仍要取出已经入队的响应或错误。
        let _ = Pin::new(&mut driver).poll(cx);
        response.as_mut().poll(cx)
    })
    .await
    .map_err(|_| Error::Http)?;
    Ok(head.map(|incoming| (incoming, driver)))
}

struct Stream {
    incoming: Incoming,
    driver: Driver,
    guard: Guard,
}

/// 只在调用方读取时推进连接。到达流末尾、取消或读取失败后不再持有连接和缓冲区。
pub struct RuleBody {
    stream: Option<Stream>,
}

impl Body for RuleBody {
    type Data = Bytes;
    type Error = Error;

    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, Error>>> {
        let Some(stream) = self.stream.as_mut() else {
            return Poll::Ready(None);
        };
        if let Err(error) = stream.guard.check(cx) {
            self.stream = None;
            return Poll::Ready(Some(Err(error)));
        }
        let _ = Pin::new(&mut stream.driver).poll(cx);
        let frame = ready!(Pin::new(&mut stream.incoming).poll_frame(cx));
        if !matches!(frame, Some(Ok(_))) || stream.incoming.is_end_stream() {
            self.stream = None;
        }
        Poll::Ready(frame.map(|frame| frame.map_err(|_| Error::Body)))
    }

    fn is_end_stream(&self) -> bool {
        self.stream.is_none()
    }

    fn size_hint(&self) -> SizeHint {
        self.stream
            .as_ref()
            .map_or_else(|| SizeHint::with_exact(0), |s| s.incoming.size_hint())
    }
}
