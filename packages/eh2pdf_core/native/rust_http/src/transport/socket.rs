use super::{BoxIo, Event, Proxy};
use bytes::Bytes;
use http::{header, HeaderValue, Method, Request};
use http_body_util::Empty;
use hyper::client::conn::http1;
use hyper_util::{
    client::legacy::connect::{dns::Name, HttpConnector},
    rt::TokioIo,
};
use std::{
    error::Error,
    fmt,
    future::Future,
    io,
    net::SocketAddr,
    pin::Pin,
    task::{Context, Poll},
    time::Duration,
};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, ReadBuf, Take};
use tokio::net::{lookup_host, TcpStream};
use tokio_socks::{tcp::Socks5Stream, IntoTargetAddr, TargetAddr};
use tower_service::Service;

#[derive(Debug)]
pub(super) struct DnsError;

impl fmt::Display for DnsError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("DNS lookup failed")
    }
}
impl Error for DnsError {}

#[derive(Clone)]
pub(super) struct Resolver;

impl Service<Name> for Resolver {
    type Response = std::vec::IntoIter<SocketAddr>;
    type Error = DnsError;
    type Future = Pin<Box<dyn Future<Output = Result<Self::Response, DnsError>> + Send>>;
    fn poll_ready(&mut self, _: &mut Context<'_>) -> Poll<Result<(), Self::Error>> {
        Poll::Ready(Ok(()))
    }
    fn call(&mut self, name: Name) -> Self::Future {
        Box::pin(async move {
            let addresses: Vec<_> = lookup_host((name.as_str(), 0))
                .await
                .map_err(|_| DnsError)?
                .collect();
            if addresses.is_empty() {
                Err(DnsError)
            } else {
                Ok(addresses.into_iter())
            }
        })
    }
}

pub(super) fn connector() -> HttpConnector<Resolver> {
    let mut connector = HttpConnector::new_with_resolver(Resolver);
    connector.set_nodelay(true);
    connector.set_keepalive(Some(Duration::from_secs(30)));
    connector
}

pub(super) fn authority(host: &str, port: u16) -> String {
    if host.contains(':') {
        format!("[{host}]:{port}")
    } else {
        format!("{host}:{port}")
    }
}

pub(super) async fn tcp(
    connector: &HttpConnector<Resolver>,
    host: &str,
    port: u16,
) -> Result<TcpStream, Event> {
    let uri = http::Uri::builder()
        .scheme("http")
        .authority(authority(host, port))
        .path_and_query("/")
        .build()
        .map_err(|_| Event::RequestError)?;
    let io = connector.clone().call(uri).await.map_err(|err| {
        let mut cause: Option<&(dyn Error + 'static)> = Some(&err);
        while let Some(error) = cause {
            if error.is::<DnsError>() {
                return Event::DnsError;
            }
            if let Some(error) = error.downcast_ref::<io::Error>() {
                return io_event(error);
            }
            cause = error.source();
        }
        Event::ConnectError
    })?;
    Ok(io.into_inner())
}

fn io_event(err: &io::Error) -> Event {
    match err.kind() {
        io::ErrorKind::ConnectionRefused => Event::RefusedError,
        io::ErrorKind::NetworkUnreachable | io::ErrorKind::HostUnreachable => {
            Event::UnreachableError
        }
        io::ErrorKind::ConnectionReset => Event::ResetError,
        _ => Event::ConnectError,
    }
}

pub(super) async fn socks(
    stream: TcpStream,
    proxy: &Proxy,
    host: &str,
    port: u16,
) -> Result<BoxIo, Event> {
    let target = if proxy.scheme == "socks5" {
        let address = lookup_host((host, port))
            .await
            .map_err(|_| Event::DnsError)?
            .next()
            .ok_or(Event::DnsError)?;
        TargetAddr::Ip(address)
    } else {
        (host, port)
            .into_target_addr()
            .map_err(|_| Event::RequestError)?
    };
    let result = match &proxy.login {
        Some((user, password)) => {
            Socks5Stream::connect_with_password_and_socket(stream, target, user, password).await
        }
        None => Socks5Stream::connect_with_socket(stream, target).await,
    };
    result
        .map(|s| Box::new(s.into_inner()) as BoxIo)
        .map_err(|err| match err {
            tokio_socks::Error::Io(io) => io_event(&io),
            tokio_socks::Error::ConnectionRefused => Event::RefusedError,
            tokio_socks::Error::NetworkUnreachable | tokio_socks::Error::HostUnreachable => {
                Event::UnreachableError
            }
            _ => Event::ConnectError,
        })
}

pub(super) async fn tunnel(
    stream: BoxIo,
    host: &str,
    port: u16,
    auth: Option<&HeaderValue>,
) -> Result<BoxIo, Event> {
    let dest = authority(host, port);
    let mut req = Request::builder()
        .method(Method::CONNECT)
        .uri(&dest)
        .header(header::HOST, &dest);
    if let Some(auth) = auth {
        req = req.header(header::PROXY_AUTHORIZATION, auth);
    }
    let req = req
        .body(Empty::<Bytes>::new())
        .map_err(|_| Event::RequestError)?;
    let (mut sender, conn) = http1::Builder::new()
        .max_buf_size(super::MAX_HEADERS_SIZE)
        .max_header_size(super::MAX_HEADERS_SIZE)
        .handshake(TokioIo::new(stream))
        .await
        .map_err(|_| Event::ConnectError)?;
    let driver = super::pool::Driver(tokio::spawn(conn.with_upgrades()).abort_handle());
    let response = sender
        .send_request(req)
        .await
        .map_err(|_| Event::ConnectError)?;
    if response.status() != http::StatusCode::OK {
        return Err(Event::ConnectError);
    }
    let upgraded = hyper::upgrade::on(response)
        .await
        .map_err(|_| Event::ConnectError)?;
    drop(driver);
    Ok(Box::new(TokioIo::new(upgraded)))
}

// Limit a single read without shrinking the HTTP parser's allowed header block.
// The adaptive HTTP/1 body buffer then stays small even on a fast local socket.
pub(super) struct ReadBound<T>(Take<T>);

impl<T: AsyncRead> ReadBound<T> {
    pub fn new(io: T) -> Self {
        Self(io.take(super::H1_READ as u64))
    }
}

impl<T: AsyncRead + Unpin> AsyncRead for ReadBound<T> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        self.0.set_limit(super::H1_READ as u64);
        Pin::new(&mut self.0).poll_read(cx, buf)
    }
}

impl<T: AsyncRead + AsyncWrite + Unpin> AsyncWrite for ReadBound<T> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bytes: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(self.0.get_mut()).poll_write(cx, bytes)
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(self.0.get_mut()).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(self.0.get_mut()).poll_shutdown(cx)
    }
}
