//! 控制面请求只经当前 Mahoro 规则拨号。连接由请求和响应体独占，转发暂停时也可用。

#![forbid(unsafe_code)]

use std::error::Error as StdError;
use std::future::{Future, poll_fn};
use std::io::{self, ErrorKind};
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
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::time::{Instant, timeout_at};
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

/// 统一延迟不含代理拨号和 TLS 握手。HTTP/1 取最后一次写入到首字节；
/// HTTP/2 控制帧不代表目标响应，取提交请求到该流收到响应头。
#[derive(Clone, Copy, Debug)]
pub struct HeaderDelay(pub Duration);

#[derive(Default)]
struct Options<'a> {
    proxy: &'a str,
    deadline: Option<Instant>,
    timed: bool,
}

impl Options<'_> {
    fn handshake_deadline(&self) -> Instant {
        self.deadline
            .unwrap_or_else(|| Instant::now() + HANDSHAKE_TIMEOUT)
    }
}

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
        self.request_inner(request, cancel, Options::default())
            .await
    }

    /// 在响应扩展中附加 `HeaderDelay`，只为需要统一延迟的探测开启计时。
    pub async fn request_timed<B>(
        &self,
        request: Request<B>,
        cancel: &CancellationToken,
    ) -> Result<Response<RuleBody>, Error>
    where
        B: Body<Data = Bytes> + Send + Unpin + 'static,
        B::Error: Into<Box<dyn StdError + Send + Sync>>,
    {
        self.request_inner(
            request,
            cancel,
            Options {
                timed: true,
                ..Options::default()
            },
        )
        .await
    }

    /// 订阅和 Provider 可以指定出口；空串仍按规则。拨号、握手和响应头共享同一绝对期限，
    /// 不再提前触发默认握手超时。调用方还须用同一期限限制正文和后续跳转。
    pub async fn request_via<B>(
        &self,
        request: Request<B>,
        cancel: &CancellationToken,
        proxy: &str,
        deadline: Instant,
    ) -> Result<Response<RuleBody>, Error>
    where
        B: Body<Data = Bytes> + Send + Unpin + 'static,
        B::Error: Into<Box<dyn StdError + Send + Sync>>,
    {
        if deadline <= Instant::now() {
            return Err(Error::HandshakeTimeout);
        }
        let options = Options {
            proxy,
            deadline: Some(deadline),
            timed: false,
        };
        timeout_at(deadline, self.request_inner(request, cancel, options))
            .await
            .map_err(|_| Error::HandshakeTimeout)?
    }

    async fn request_inner<B>(
        &self,
        request: Request<B>,
        cancel: &CancellationToken,
        options: Options<'_>,
    ) -> Result<Response<RuleBody>, Error>
    where
        B: Body<Data = Bytes> + Send + Unpin + 'static,
        B::Error: Into<Box<dyn StdError + Send + Sync>>,
    {
        let mut guard = Guard {
            canceled: Box::pin(cancel.clone().cancelled_owned()),
            still_current: self.still_current.clone(),
        };
        // TLS 和两种 HTTP 握手状态较大。避免上层重试、超时和并发等待把它们展开到任务栈上。
        let mut send = Box::pin(self.send(request, cancel, options));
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
        options: Options<'_>,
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
        // 不在宿主解析域名，指定的出口也由同一内核查找。
        let mut stream = inner::dial_inner_tcp(self.tunnel, host, port, options.proxy, cancel)
            .await
            .map_err(|error| Error::Dial(error.kind()))?;
        let mut h2 = false;
        if secure {
            let tls = timeout_at(
                options.handshake_deadline(),
                self.tls()?.connect(stream, host),
            )
            .await
            .map_err(|_| Error::HandshakeTimeout)?
            .map_err(|_| Error::Tls)?;
            h2 = tls.get_ref().1.alpn_protocol() == Some(b"h2");
            stream = Box::new(tls);
        }
        if cancel.is_cancelled() || !(self.still_current)() {
            return Err(Error::Canceled);
        }

        let first_byte = (options.timed && !h2).then(|| Arc::new(OnceLock::new()));
        if let Some(delay) = &first_byte {
            stream = Box::new(TimedStream {
                stream,
                written: None,
                delay: delay.clone(),
            });
        }
        let io = TokioIo::new(stream);
        request.headers_mut().remove(PROXY_AUTHORIZATION);
        if h2 {
            *request.version_mut() = Version::HTTP_2;
            request.headers_mut().remove(HOST);
            let (tasks, queue) = mpsc::unbounded();
            let executor = ScopedExecutor(tasks);
            let (mut sender, connection) = timeout_at(
                options.handshake_deadline(),
                http2::handshake(executor.clone(), io),
            )
            .await
            .map_err(|_| Error::HandshakeTimeout)?
            .map_err(|_| Error::Http)?;
            executor.execute(async move {
                let _ = connection.await;
            });
            let driver = queue.for_each_concurrent(None, |task| task);
            read_head(sender.send_request(request), driver, options.timed, None).await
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
            read_head(
                sender.send_request(request),
                async move {
                    let _ = connection.await;
                },
                options.timed,
                first_byte,
            )
            .await
        }
    }
}

struct TimedStream<S> {
    stream: S,
    written: Option<Instant>,
    delay: Arc<OnceLock<Duration>>,
}

impl<S: AsyncRead + Unpin> AsyncRead for TimedStream<S> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let before = buf.filled().len();
        ready!(Pin::new(&mut self.stream).poll_read(cx, buf))?;
        if buf.filled().len() > before
            && let Some(written) = self.written.take()
        {
            let _ = self.delay.set(written.elapsed());
        }
        Poll::Ready(Ok(()))
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for TimedStream<S> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        let n = ready!(Pin::new(&mut self.stream).poll_write(cx, buf))?;
        if n > 0 && self.delay.get().is_none() {
            self.written = Some(Instant::now());
        }
        Poll::Ready(Ok(n))
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_shutdown(cx)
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
    timed: bool,
    first_byte: Option<Arc<OnceLock<Duration>>>,
) -> Result<Response<(Incoming, Driver)>, Error> {
    let submitted = timed.then(Instant::now);
    let mut response = pin!(response);
    let mut driver = driver.boxed().fuse();
    let mut head = poll_fn(|cx| {
        // 对端可能发完立即关连接，驱动退出时仍要取出已经入队的响应或错误。
        let _ = Pin::new(&mut driver).poll(cx);
        response.as_mut().poll(cx)
    })
    .await
    .map_err(|_| Error::Http)?;
    if let Some(submitted) = submitted {
        let delay = first_byte
            .and_then(|sample| sample.get().copied())
            .unwrap_or_else(|| submitted.elapsed());
        head.extensions_mut().insert(HeaderDelay(delay));
    }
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

#[cfg(all(test, not(target_env = "ohos")))]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt, duplex};

    #[tokio::test(start_paused = true)]
    async fn unified_delay_uses_last_write_and_first_byte_not_end_of_headers() {
        let (stream, mut peer) = duplex(128);
        let delay = Arc::new(OnceLock::new());
        let mut client = TimedStream {
            stream,
            written: None,
            delay: delay.clone(),
        };
        client.write_all(b"first").await.unwrap();
        tokio::time::advance(Duration::from_secs(1)).await;
        client.write_all(b"last").await.unwrap();
        tokio::time::advance(Duration::from_millis(11)).await;
        peer.write_all(b"H").await.unwrap();
        assert_eq!(client.read_u8().await.unwrap(), b'H');
        tokio::time::advance(Duration::from_secs(2)).await;
        peer.write_all(b"T").await.unwrap();
        assert_eq!(client.read_u8().await.unwrap(), b'T');
        assert_eq!(delay.get(), Some(&Duration::from_millis(11)));
    }
}
