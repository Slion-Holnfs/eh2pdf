mod continue_h2;
mod flush;
mod pool;
mod proxy;
mod socket;
mod socks;
mod spelling;
#[cfg(test)]
mod tests;
mod tls;

use crate::wire::Event;
use bytes::Bytes;
use http::{header, HeaderName, HeaderValue, Request, Response, Uri, Version};
use http_body::{Body, Frame, SizeHint};
use hyper::{
    body::Incoming,
    client::conn::{http1, http2},
};
use hyper_util::{
    client::legacy::connect::HttpConnector,
    rt::{TokioExecutor, TokioIo, TokioTimer},
};
use pool::{Channel, Driver, Pool, Route, H1, H2};
use proxy::{hostname, Proxies, Proxy};
use std::{
    error::Error,
    pin::Pin,
    sync::Arc,
    task::{Context, Poll},
};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    sync::OnceCell,
};
use url::{Position, Url};

pub(crate) type BoxError = Box<dyn Error + Send + Sync>;
pub(crate) type RequestBody = http_body_util::combinators::UnsyncBoxBody<Bytes, BoxError>;
trait Socket: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> Socket for T {}
type BoxIo = Box<dyn Socket>;

const MAX_HEADERS_SIZE: usize = 10 * 1024 * 1024;
const H1_READ: usize = 48 * 1024;
// Bound HTTP/2 flow-control windows so concurrent image downloads on one
// multiplexed connection are not throttled to h2's 64 KiB default while
// keeping in-flight buffering predictable on mobile devices.
const H2_STREAM_WINDOW: u32 = 512 * 1024;
const H2_CONNECTION_WINDOW: u32 = 4 * 1024 * 1024;
// http::HeaderMap stores at most 24,576 distinct keys. Stay inside its
// representable range even when every wire field has a different name.
const MAX_HEADERS: usize = 24_576;

pub(crate) struct Transport {
    proxies: Proxies,
    pool: Arc<Pool>,
    tcp: HttpConnector<socket::Resolver>,
    tls: OnceCell<tls::Settings>,
}

impl Transport {
    pub(crate) fn new(setting: &str) -> Result<Self, Event> {
        Ok(Self {
            proxies: Proxies::new(setting)?,
            pool: Arc::new(Pool::default()),
            tcp: socket::connector(),
            tls: OnceCell::new(),
        })
    }

    pub(crate) fn close_idle(&self) {
        self.pool.close();
    }

    async fn tls(&self) -> Result<&tls::Settings, Event> {
        self.tls
            .get_or_try_init(|| async {
                tokio::task::spawn_blocking(tls::Settings::system)
                    .await
                    .map_err(|_| Event::Tls)?
            })
            .await
    }

    pub(crate) async fn connect(
        &self,
        url: &Url,
        proxy_auth: Option<&HeaderValue>,
        persistent: bool,
        expect_continue: bool,
    ) -> Result<Connection, Event> {
        self.connect_mode(url, proxy_auth, persistent, expect_continue, true)
            .await
    }

    pub(crate) async fn reconnect(
        &self,
        url: &Url,
        proxy_auth: Option<&HeaderValue>,
        persistent: bool,
    ) -> Result<Connection, Event> {
        self.connect_mode(url, proxy_auth, persistent, false, false)
            .await
    }

    async fn connect_mode(
        &self,
        url: &Url,
        proxy_auth: Option<&HeaderValue>,
        persistent: bool,
        expect_continue: bool,
        use_pool: bool,
    ) -> Result<Connection, Event> {
        if !matches!(url.scheme(), "http" | "https") {
            return Err(Event::RequestError);
        }
        let proxy = self.proxies.for_url(url)?;
        let proxy_auth = proxy
            .filter(|p| p.is_http())
            .and_then(|p| p.basic.as_ref().or(proxy_auth))
            .cloned();
        let authority = &url[Position::BeforeHost..Position::AfterPort];
        let route = Arc::new(Route {
            scheme: url.scheme().to_owned(),
            authority: authority.to_owned(),
            proxy_auth,
        });
        let target = Uri::builder()
            .scheme(url.scheme())
            .authority(authority)
            .path_and_query(&url[Position::BeforePath..Position::AfterQuery])
            .build()
            .map_err(|_| Event::RequestError)?;
        let forward = url.scheme() == "http" && proxy.is_some_and(Proxy::is_http);
        let channel = self
            .acquire(url, proxy, &route, persistent, expect_continue, use_pool)
            .await?;
        Ok(Connection {
            channel,
            route,
            pool: self.pool.clone(),
            target,
            persistent,
            forward,
        })
    }

    async fn acquire(
        &self,
        url: &Url,
        proxy: Option<&Proxy>,
        route: &Arc<Route>,
        persistent: bool,
        expect_continue: bool,
        use_pool: bool,
    ) -> Result<Sender, Event> {
        if persistent && use_pool {
            if let Some(channel) = self.cached(route, expect_continue).await {
                return Ok(Sender::Pooled(channel));
            }
        }
        // Handshakes have a large async state. Allocate it only on a pool miss.
        Box::pin(self.dial(url, proxy, route, persistent, expect_continue, use_pool)).await
    }

    async fn dial(
        &self,
        url: &Url,
        proxy: Option<&Proxy>,
        route: &Arc<Route>,
        persistent: bool,
        expect_continue: bool,
        use_pool: bool,
    ) -> Result<Sender, Event> {
        let secure = url.scheme() == "https";
        // HTTP/2 Expect requests use h2's public informational-response API.
        // An ordinary pooled Hyper H2 sender cannot expose interim statuses.
        let mut gate = None;
        if use_pool && persistent && secure && !expect_continue {
            if let Some(mutex) = self.pool.gate(route) {
                gate = Some(mutex.lock_owned().await);
                if let Some(channel) = self.cached(route, false).await {
                    return Ok(Sender::Pooled(channel));
                }
                if self.pool.known_http1(route) {
                    gate.take();
                }
            }
        }
        let (stream, h2) = self.open(url, proxy, route.proxy_auth.as_ref()).await?;
        if h2 && expect_continue {
            return continue_h2::connect(stream)
                .await
                .map(|connection| Sender::Expect(Box::new(connection)));
        }
        let mut channel = if h2 {
            self.http2(stream).await?
        } else {
            self.http1(stream).await?
        };
        channel.ready().await.map_err(|_| Event::ConnectError)?;
        if persistent && secure {
            match &channel {
                Channel::Two(c) => self.pool.put(route.clone(), Channel::Two(c.clone())),
                Channel::One(_) => self.pool.record_http1(route.clone()),
            }
        }
        drop(gate);
        Ok(Sender::Pooled(channel))
    }

    async fn cached(&self, route: &Route, http1_only: bool) -> Option<Channel> {
        while let Some(mut channel) = self.pool.take(route, http1_only) {
            if channel.ready().await.is_ok() {
                return Some(channel);
            }
        }
        None
    }

    async fn open(
        &self,
        url: &Url,
        proxy: Option<&Proxy>,
        auth: Option<&HeaderValue>,
    ) -> Result<(BoxIo, bool), Event> {
        let host = hostname(url).ok_or(Event::RequestError)?;
        let port = url.port_or_known_default().ok_or(Event::RequestError)?;
        let secure = url.scheme() == "https";
        let stream: BoxIo = match proxy {
            Some(p) if p.is_http() => {
                let tcp = socket::tcp(&self.tcp, &p.host, p.port).await?;
                let stream: BoxIo = if p.scheme == "https" {
                    self.tls()
                        .await?
                        .handshake(Box::new(tcp), &p.host, true)
                        .await?
                        .0
                } else {
                    Box::new(tcp)
                };
                if secure {
                    socket::tunnel(stream, host, port, auth).await?
                } else {
                    stream
                }
            }
            Some(p) => Box::new(socks::connect(&self.tcp, p, host, port).await?),
            None => Box::new(socket::tcp(&self.tcp, host, port).await?),
        };
        if secure {
            self.tls().await?.handshake(stream, host, false).await
        } else {
            Ok((stream, false))
        }
    }

    async fn http1(&self, stream: BoxIo) -> Result<Channel, Event> {
        let spellings = spelling::Spellings::default();
        let io = spelling::SpelledIo::new(socket::ReadBound::new(stream), spellings.clone());
        let writes = flush::Writes::default();
        let io = flush::FlushedIo::new(io, writes.clone());
        let (sender, driver) = http1::Builder::new()
            .writev(false)
            // Gallery archive servers expect the standard spelling of Range.
            // SpelledIo can then restore any explicitly cased source fields.
            .title_case_headers(true)
            .max_headers(MAX_HEADERS)
            .max_buf_size(MAX_HEADERS_SIZE)
            .max_header_size(MAX_HEADERS_SIZE)
            .handshake(TokioIo::new(io))
            .await
            .map_err(|_| Event::ConnectError)?;
        Ok(Channel::One(H1 {
            reused: false,
            sender,
            writes,
            spellings,
            _driver: Driver(tokio::spawn(driver).abort_handle()),
        }))
    }

    async fn http2(&self, stream: BoxIo) -> Result<Channel, Event> {
        let (sender, driver) = http2::Builder::new(TokioExecutor::new())
            // A peer can deliver a full Dart read in one DATA frame while
            // bounded stream and connection windows sustain concurrent fetches.
            .max_frame_size(crate::exchange::CHUNK as u32)
            .initial_stream_window_size(H2_STREAM_WINDOW)
            .initial_connection_window_size(H2_CONNECTION_WINDOW)
            .timer(TokioTimer::new())
            .max_header_list_size(MAX_HEADERS_SIZE as u32)
            .handshake(TokioIo::new(stream))
            .await
            .map_err(|_| Event::ConnectError)?;
        Ok(Channel::Two(H2 {
            sender,
            _driver: Arc::new(Driver(tokio::spawn(driver).abort_handle())),
        }))
    }
}

enum Sender {
    Pooled(Channel),
    Expect(Box<continue_h2::Connection>),
}

pub(crate) struct Connection {
    channel: Sender,
    route: Arc<Route>,
    pool: Arc<Pool>,
    target: Uri,
    persistent: bool,
    forward: bool,
}

pub(crate) enum SendFailure {
    Error(Event),
    NotDispatched,
    NoResponse,
}

impl From<Event> for SendFailure {
    fn from(error: Event) -> Self {
        Self::Error(error)
    }
}

impl SendFailure {
    pub(crate) fn event(self) -> Event {
        match self {
            Self::Error(error) => error,
            Self::NotDispatched | Self::NoResponse => Event::ResponseError,
        }
    }

    pub(crate) fn allows_replay(&self, replayable_method: bool) -> bool {
        matches!(self, Self::NotDispatched)
            || (replayable_method && matches!(self, Self::NoResponse))
    }
}

impl Connection {
    pub(crate) fn reused_http1(&self) -> bool {
        matches!(&self.channel, Sender::Pooled(Channel::One(h1)) if h1.reused)
    }

    pub(crate) fn is_http1(&self) -> bool {
        matches!(self.channel, Sender::Pooled(Channel::One(_)))
    }
    pub(crate) async fn send(
        self,
        request: Request<RequestBody>,
        spellings: Vec<(HeaderName, String)>,
    ) -> Result<Response<ResponseBody>, Event> {
        self.send_detailed(request, spellings)
            .await
            .map_err(SendFailure::event)
    }

    pub(crate) async fn send_detailed(
        self,
        mut request: Request<RequestBody>,
        spellings: Vec<(HeaderName, String)>,
    ) -> Result<Response<ResponseBody>, SendFailure> {
        let host = request
            .headers_mut()
            .remove(header::HOST)
            .map(|v| {
                v.to_str()
                    .ok()
                    .and_then(|s| s.parse::<http::uri::Authority>().ok())
                    .filter(|a| !a.as_str().contains('@'))
                    .ok_or(Event::RequestError)
            })
            .transpose()?
            .unwrap_or_else(|| self.target.authority().unwrap().clone());
        request.headers_mut().remove(header::PROXY_AUTHORIZATION);
        if self.forward {
            if let Some(auth) = &self.route.proxy_auth {
                request
                    .headers_mut()
                    .insert(header::PROXY_AUTHORIZATION, auth.clone());
            }
        }
        let (response, owner) = match self.channel {
            Sender::Pooled(Channel::One(mut conn)) => {
                let _write_lease = conn.writes.start(
                    request
                        .extensions_mut()
                        .remove::<crate::exchange::UploadFlush>(),
                );
                conn.spellings.set(spellings);
                request.headers_mut().insert(
                    header::HOST,
                    HeaderValue::from_str(host.as_str()).map_err(|_| Event::RequestError)?,
                );
                if !self.persistent {
                    request
                        .headers_mut()
                        .insert(header::CONNECTION, HeaderValue::from_static("close"));
                }
                *request.uri_mut() = if self.forward {
                    let mut parts = self.target.into_parts();
                    parts.authority = Some(host);
                    Uri::from_parts(parts).map_err(|_| Event::RequestError)?
                } else {
                    Uri::builder()
                        .path_and_query(self.target.path_and_query().unwrap().clone())
                        .build()
                        .map_err(|_| Event::RequestError)?
                };
                let mut response =
                    conn.sender
                        .try_send_request(request)
                        .await
                        .map_err(|error| {
                            if conn.reused && error.message().is_some() {
                                SendFailure::NotDispatched
                            } else if conn.reused && conn.spellings.lost_before_response() {
                                SendFailure::NoResponse
                            } else {
                                SendFailure::Error(Event::ResponseError)
                            }
                        })?;
                conn.reused = true;
                conn.spellings.restore_reason(&mut response);
                (
                    response,
                    Owner::Http1 {
                        channel: Channel::One(conn),
                        pool: self.pool,
                        route: self.route,
                        persistent: self.persistent,
                    },
                )
            }
            sender => {
                let mut parts = self.target.into_parts();
                parts.authority = Some(host);
                *request.uri_mut() = Uri::from_parts(parts).map_err(|_| Event::RequestError)?;
                *request.version_mut() = Version::HTTP_2;
                match sender {
                    Sender::Pooled(Channel::Two(mut conn)) => {
                        let response = conn
                            .sender
                            .send_request(request)
                            .await
                            .map_err(|_| Event::ResponseError)?;
                        (response, Owner::Http2(Channel::Two(conn)))
                    }
                    Sender::Expect(conn) => {
                        strip_h2_connection_headers(request.headers_mut());
                        // Keep the HTTP/2 informational-response state out of
                        // every ordinary HTTP/1 and HTTP/2 request task.
                        return Box::pin(conn.send(request))
                            .await
                            .map_err(SendFailure::from)
                            .map(|response| {
                                response.map(|body| ResponseBody {
                                    body: Source::Expect(body),
                                    owner: None,
                                })
                            });
                    }
                    Sender::Pooled(Channel::One(_)) => unreachable!(),
                }
            }
        };
        let (parts, body) = response.into_parts();
        let mut body = ResponseBody {
            body: Source::Hyper(body),
            owner: Some(owner),
        };
        if body.is_end_stream() {
            body.finished();
        }
        Ok(Response::from_parts(parts, body))
    }
}

// Hyper removes hop-by-hop fields on ordinary H2 requests; the lower-level
// h2 sender expects its caller to apply the same RFC 9113 rules.
fn strip_h2_connection_headers(headers: &mut http::HeaderMap) {
    let mut nominated = Vec::new();
    for value in headers.get_all(header::CONNECTION) {
        if let Ok(names) = value.to_str() {
            nominated.extend(
                names
                    .split(',')
                    .filter_map(|s| HeaderName::from_bytes(s.trim().as_bytes()).ok()),
            );
        }
    }
    for key in nominated {
        headers.remove(key);
    }
    for key in [
        "connection",
        "keep-alive",
        "proxy-connection",
        "transfer-encoding",
        "upgrade",
    ] {
        headers.remove(key);
    }
    if headers.get_all(header::TE).iter().any(|v| v != "trailers") {
        headers.remove(header::TE);
    }
}

enum Owner {
    Http1 {
        channel: Channel,
        pool: Arc<Pool>,
        route: Arc<Route>,
        persistent: bool,
    },
    // An active stream keeps its driver alive after a pool eviction/close.
    Http2(Channel),
}

enum Source {
    Hyper(Incoming),
    Expect(continue_h2::ResponseBody),
}

pub(crate) struct ResponseBody {
    body: Source,
    owner: Option<Owner>,
}

impl ResponseBody {
    fn finished(&mut self) {
        match self.owner.take() {
            Some(Owner::Http1 {
                channel,
                pool,
                route,
                persistent: true,
            }) => pool.put(route, channel),
            Some(Owner::Http2(channel)) => drop(channel),
            _ => {}
        }
    }
}

impl Body for ResponseBody {
    type Data = Bytes;
    type Error = BoxError;
    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, BoxError>>> {
        let frame = match &mut self.body {
            Source::Hyper(body) => Pin::new(body)
                .poll_frame(cx)
                .map(|f| f.map(|r| r.map_err(BoxError::from))),
            Source::Expect(body) => Pin::new(body)
                .poll_frame(cx)
                .map(|f| f.map(|r| r.map_err(BoxError::from))),
        };
        match &frame {
            Poll::Ready(Some(Err(_))) => {
                self.owner.take();
            }
            Poll::Ready(None) => self.finished(),
            Poll::Ready(Some(Ok(_))) if self.is_end_stream() => self.finished(),
            _ => {}
        }
        frame
    }
    fn is_end_stream(&self) -> bool {
        match &self.body {
            Source::Hyper(b) => b.is_end_stream(),
            Source::Expect(b) => b.is_end_stream(),
        }
    }
    fn size_hint(&self) -> SizeHint {
        match &self.body {
            Source::Hyper(b) => b.size_hint(),
            Source::Expect(b) => b.size_hint(),
        }
    }
}
