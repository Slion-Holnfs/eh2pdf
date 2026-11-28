mod pool;
mod proxy;
mod socket;
mod spelling;
mod tls;
#[cfg(test)]
mod tests;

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
const H1_READ: usize = 16 * 1024;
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
    ) -> Result<Connection, Event> {
        if !matches!(url.scheme(), "http" | "https") {
            return Err(Event::RequestError);
        }
        let host = hostname(url).ok_or(Event::RequestError)?;
        let port = url.port_or_known_default().ok_or(Event::RequestError)?;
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
        let mut channel = if persistent {
            self.cached(&route).await
        } else {
            None
        };
        if channel.is_none() {
            let secure = url.scheme() == "https";
            let mut gate = None;
            if persistent && secure {
                if let Some(mutex) = self.pool.gate(&route) {
                    gate = Some(mutex.lock_owned().await);
                    channel = self.cached(&route).await;
                    if self.pool.known_http1(&route) {
                        gate.take();
                    }
                }
            }
            if channel.is_none() {
                let (stream, h2) = self
                    .open(proxy, host, port, secure, route.proxy_auth.as_ref())
                    .await?;
                let mut fresh = if h2 {
                    self.http2(stream).await?
                } else {
                    self.http1(stream).await?
                };
                fresh.ready().await.map_err(|_| Event::ConnectError)?;
                if persistent && secure {
                    match &fresh {
                        Channel::Two(c) => self.pool.put(route.clone(), Channel::Two(c.clone())),
                        Channel::One(_) => self.pool.record_http1(route.clone()),
                    }
                }
                channel = Some(fresh);
            }
            drop(gate);
        }
        let channel = channel.ok_or(Event::ConnectError)?;
        Ok(Connection {
            channel,
            route,
            pool: self.pool.clone(),
            target,
            persistent,
            forward,
        })
    }

    async fn cached(&self, route: &Route) -> Option<Channel> {
        while let Some(mut channel) = self.pool.take(route) {
            if channel.ready().await.is_ok() {
                return Some(channel);
            }
        }
        None
    }

    async fn open(
        &self,
        proxy: Option<&Proxy>,
        host: &str,
        port: u16,
        secure: bool,
        auth: Option<&HeaderValue>,
    ) -> Result<(BoxIo, bool), Event> {
        let (dial_host, dial_port) = proxy.map_or((host, port), |p| (p.host.as_str(), p.port));
        let tcp = socket::tcp(&self.tcp, dial_host, dial_port).await?;
        let stream: BoxIo = match proxy {
            Some(p) if p.is_http() => {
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
            Some(p) => socket::socks(tcp, p, host, port).await?,
            None => Box::new(tcp),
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
        let (sender, driver) = http1::Builder::new()
            .writev(false)
            .max_headers(MAX_HEADERS)
            .max_buf_size(MAX_HEADERS_SIZE)
            .max_header_size(MAX_HEADERS_SIZE)
            .handshake(TokioIo::new(io))
            .await
            .map_err(|_| Event::ConnectError)?;
        Ok(Channel::One(H1 {
            sender,
            spellings,
            _driver: Driver(tokio::spawn(driver).abort_handle()),
        }))
    }

    async fn http2(&self, stream: BoxIo) -> Result<Channel, Event> {
        let (sender, driver) = http2::Builder::new(TokioExecutor::new())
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

pub(crate) struct Connection {
    channel: Channel,
    route: Arc<Route>,
    pool: Arc<Pool>,
    target: Uri,
    persistent: bool,
    forward: bool,
}

impl Connection {
    pub(crate) fn is_http1(&self) -> bool {
        matches!(self.channel, Channel::One(_))
    }
    pub(crate) async fn send(
        mut self,
        mut request: Request<RequestBody>,
        spellings: Vec<(HeaderName, String)>,
    ) -> Result<Response<ResponseBody>, Event> {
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
            Channel::One(ref mut conn) => {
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
                    self.target
                } else {
                    Uri::builder()
                        .path_and_query(self.target.path_and_query().unwrap().clone())
                        .build()
                        .map_err(|_| Event::RequestError)?
                };
                let response = conn
                    .sender
                    .send_request(request)
                    .await
                    .map_err(|_| Event::ResponseError)?;
                (
                    response,
                    Owner::Http1 {
                        channel: self.channel,
                        pool: self.pool,
                        route: self.route,
                        persistent: self.persistent,
                    },
                )
            }
            Channel::Two(ref mut conn) => {
                let mut parts = self.target.into_parts();
                parts.authority = Some(host);
                *request.uri_mut() = Uri::from_parts(parts).map_err(|_| Event::RequestError)?;
                *request.version_mut() = Version::HTTP_2;
                // The HTTP/2 encoder strips fixed connection-specific fields.
                // Remove fields additionally nominated by Connection, before
                // the encoder removes the list naming them.
                let nominated: Vec<_> = request
                    .headers()
                    .get_all(header::CONNECTION)
                    .iter()
                    .filter_map(|v| v.to_str().ok())
                    .flat_map(|v| v.split(','))
                    .filter_map(|v| HeaderName::from_bytes(v.trim().as_bytes()).ok())
                    .collect();
                for name in nominated {
                    request.headers_mut().remove(name);
                }
                let response = conn
                    .sender
                    .send_request(request)
                    .await
                    .map_err(|_| Event::ResponseError)?;
                (response, Owner::Http2(self.channel))
            }
        };
        let (parts, body) = response.into_parts();
        let mut body = ResponseBody {
            body,
            owner: Some(owner),
        };
        if body.body.is_end_stream() {
            body.finished();
        }
        Ok(Response::from_parts(parts, body))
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

pub(crate) struct ResponseBody {
    body: Incoming,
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
    type Error = hyper::Error;
    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, hyper::Error>>> {
        let frame = Pin::new(&mut self.body).poll_frame(cx);
        match &frame {
            Poll::Ready(Some(Err(_))) => {
                self.owner.take();
            }
            Poll::Ready(None) => self.finished(),
            Poll::Ready(Some(Ok(_))) if self.body.is_end_stream() => self.finished(),
            _ => {}
        }
        frame
    }
    fn is_end_stream(&self) -> bool {
        self.body.is_end_stream()
    }
    fn size_hint(&self) -> SizeHint {
        self.body.size_hint()
    }
}
