//! Hyper's HTTP/2 client does not expose interim status codes. Requests
//! carrying Expect: 100-continue use h2's public informational-response API.
use super::{pool::Driver, BoxIo, RequestBody, MAX_HEADERS_SIZE};
use crate::{
    exchange::{ContinueGate, UploadFlush},
    wire::Event,
};
use bytes::Bytes;
use h2::client::{ResponseFuture, SendRequest};
use http::{Request, Response, StatusCode};
use http_body::{Body, Frame};
use http_body_util::BodyExt;
use std::future::{poll_fn, Future};
use std::pin::Pin;
use std::task::{Context, Poll};

pub(super) struct Connection {
    sender: SendRequest<Bytes>,
    driver: h2::client::Connection<BoxIo, Bytes>,
}

pub(super) async fn connect(io: BoxIo) -> Result<Connection, Event> {
    let (sender, mut driver) = h2::client::Builder::new()
        .enable_push(false)
        .max_header_list_size(MAX_HEADERS_SIZE as u32)
        .max_send_buffer_size(crate::exchange::CHUNK)
        .handshake(io)
        .await
        .map_err(|_| Event::ConnectError)?;
    let sender = tokio::select! {
        ready = sender.ready() => ready.map_err(|_| Event::ConnectError)?,
        _ = &mut driver => return Err(Event::ConnectError),
    };
    Ok(Connection { sender, driver })
}

impl Connection {
    pub(super) async fn send(
        mut self,
        request: Request<RequestBody>,
    ) -> Result<Response<ResponseBody>, Event> {
        let (mut parts, body) = request.into_parts();
        let gate = parts
            .extensions
            .remove::<ContinueGate>()
            .ok_or(Event::RequestError)?;
        let flush = parts.extensions.remove::<UploadFlush>();
        let (response, outgoing) = self
            .sender
            .send_request(Request::from_parts(parts, ()), false)
            .map_err(|_| Event::ResponseError)?;
        let response = receive(response, &gate);
        tokio::pin!(response);
        let mut upload = tokio::spawn(write_body(outgoing, body, flush));
        let upload_guard = Driver(upload.abort_handle());
        let headers = async {
            tokio::select! {
                biased;
                reply = &mut response => reply,
                written = &mut upload => {
                    written.map_err(|_| Event::ResponseError)??;
                    response.await
                }
            }
        };
        tokio::pin!(headers);
        // Drive inbound HTTP/2 frames on this task until the final HEADERS.
        // No other worker can enqueue an interim 100 between our
        // poll_informational and the final-response poll that skips 1xx.
        let mut driver = self.driver;
        let (reply, driver) = tokio::select! {
            reply = &mut headers => (reply?, Some(Driver(tokio::spawn(driver).abort_handle()))),
            _ = &mut driver => (headers.await?, None),
        };
        // An early refusal terminates the upload. A successful early reply
        // may be full duplex, so retain the writer until the response closes.
        if reply.status().as_u16() >= 300 {
            gate.reject();
            upload_guard.0.abort();
        }
        Ok(reply.map(|stream| ResponseBody {
            stream,
            data_done: false,
            finished: false,
            _upload: upload_guard,
            _driver: driver,
        }))
    }
}

async fn receive(
    mut response: ResponseFuture,
    gate: &ContinueGate,
) -> Result<Response<h2::RecvStream>, Event> {
    let mut interim_bytes = 0usize;
    poll_fn(|cx| {
        // A provisional 103 must not grant permission to read the Dart body.
        while let Poll::Ready(Some(result)) = response.poll_informational(cx) {
            let res = result.map_err(|_| Event::ResponseError)?;
            let weight = res.headers().iter().fold(42usize, |n, (name, value)| {
                n.saturating_add(32)
                    .saturating_add(name.as_str().len())
                    .saturating_add(value.len())
            });
            interim_bytes = interim_bytes.saturating_add(weight);
            if interim_bytes > MAX_HEADERS_SIZE {
                return Poll::Ready(Err(Event::ResponseError));
            }
            if res.status() == StatusCode::CONTINUE {
                gate.allow();
            }
        }
        Pin::new(&mut response)
            .poll(cx)
            .map_err(|_| Event::ResponseError)
    })
    .await
}

async fn write_body(
    mut send: h2::SendStream<Bytes>,
    mut body: RequestBody,
    flush: Option<UploadFlush>,
) -> Result<(), Event> {
    while let Some(frame) = body.frame().await {
        let frame = frame.map_err(|_| Event::RequestError)?;
        let Ok(mut data) = frame.into_data() else {
            return Err(Event::RequestError);
        };
        while !data.is_empty() {
            send.reserve_capacity(data.len());
            let capacity = if send.capacity() != 0 {
                send.capacity()
            } else {
                poll_fn(|cx| send.poll_capacity(cx))
                    .await
                    .ok_or(Event::ResponseError)?
                    .map_err(|_| Event::ResponseError)?
            };
            if capacity == 0 {
                continue;
            }
            let chunk = data.split_to(capacity.min(data.len()));
            send.send_data(chunk, false)
                .map_err(|_| Event::ResponseError)?;
        }
    }
    send.send_data(Bytes::new(), true)
        .map_err(|_| Event::ResponseError)?;
    if let Some(flush) = flush {
        flush.flushed();
    }
    Ok(())
}

pub(super) struct ResponseBody {
    stream: h2::RecvStream,
    data_done: bool,
    finished: bool,
    // Aborting these tasks releases the socket and the stream on cancellation
    // before headers, during a paused response, and at normal end of body.
    _upload: Driver,
    _driver: Option<Driver>,
}

impl Body for ResponseBody {
    type Data = Bytes;
    type Error = h2::Error;

    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, h2::Error>>> {
        if self.finished {
            return Poll::Ready(None);
        }
        if !self.data_done {
            match std::task::ready!(self.stream.poll_data(cx)) {
                Some(Ok(data)) => {
                    if let Err(error) = self.stream.flow_control().release_capacity(data.len()) {
                        self.finished = true;
                        return Poll::Ready(Some(Err(error)));
                    }
                    return Poll::Ready(Some(Ok(Frame::data(data))));
                }
                Some(Err(error)) => {
                    self.finished = true;
                    return Poll::Ready(Some(Err(error)));
                }
                None => self.data_done = true,
            }
        }
        let trailers = std::task::ready!(self.stream.poll_trailers(cx));
        self.finished = true;
        Poll::Ready(trailers.map(|v| v.map(Frame::trailers)).transpose())
    }

    fn is_end_stream(&self) -> bool {
        self.finished || self.stream.is_end_stream()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use futures_util::stream;
    use http_body_util::StreamBody;
    use std::sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    };
    use std::time::Duration;
    use tokio::{io::DuplexStream, sync::oneshot};

    async fn server(
        io: DuplexStream,
        handler: impl AsyncFnOnce(Request<h2::RecvStream>, h2::server::SendResponse<Bytes>),
    ) {
        let mut conn = h2::server::Builder::new()
            .initial_window_size(1024)
            .handshake::<_, Bytes>(io)
            .await
            .unwrap();
        let (request, reply) = conn.accept().await.unwrap().unwrap();
        let work = handler(request, reply);
        tokio::pin!(work);
        tokio::select! { biased;
            () = &mut work => {}
            _ = conn.accept() => {work.await;return;}
        }
        // Continue driving the socket until the client consumes the response.
        while conn.accept().await.is_some() {}
    }

    fn request(data: Bytes, started: Arc<AtomicBool>) -> Request<RequestBody> {
        let (gate, ready) = ContinueGate::new();
        let frames = stream::once(async move {
            match tokio::time::timeout(Duration::from_secs(1), ready).await {
                Ok(Ok(())) | Err(_) => {
                    started.store(true, Ordering::Release);
                    Ok::<_, super::super::BoxError>(Frame::data(data))
                }
                Ok(Err(_)) => Err(std::io::Error::other("declined").into()),
            }
        });
        let mut request = Request::builder()
            .method("POST")
            .version(http::Version::HTTP_2)
            .uri("https://fixture.invalid/upload")
            .header("expect", "100-continue")
            .body(StreamBody::new(frames).boxed_unsync())
            .unwrap();
        request.extensions_mut().insert(gate);
        request
    }

    #[tokio::test]
    async fn only_100_releases_upload_and_flow_control_preserves_bytes() {
        let (local, remote) = tokio::io::duplex(4096);
        let subscribed = Arc::new(AtomicBool::new(false));
        let observer = subscribed.clone();
        let payload = Bytes::from((0..98_431).map(|i| (i % 239) as u8).collect::<Vec<_>>());
        let expected = payload.clone();
        let peer = tokio::spawn(server(remote, async move |req, mut reply| {
            reply
                .send_informational(Response::builder().status(103).body(()).unwrap())
                .unwrap();
            tokio::time::sleep(Duration::from_millis(30)).await;
            assert!(!observer.load(Ordering::Acquire));
            reply
                .send_informational(Response::builder().status(100).body(()).unwrap())
                .unwrap();
            let mut input = req.into_body();
            let mut bytes = Vec::new();
            tokio::time::timeout(Duration::from_millis(800), async {
                while let Some(bytes_part) = input.data().await {
                    let part = bytes_part.unwrap();
                    input.flow_control().release_capacity(part.len()).unwrap();
                    bytes.extend_from_slice(&part);
                }
            })
            .await
            .expect("100 must release upload before the one-second fallback");
            assert_eq!(bytes, expected);
            let mut out = reply
                .send_response(Response::builder().status(200).body(()).unwrap(), false)
                .unwrap();
            out.send_data(Bytes::from_static(b"ok"), true).unwrap();
        }));
        let conn = connect(Box::new(local)).await.unwrap();
        let reply = conn.send(request(payload, subscribed)).await.unwrap();
        assert_eq!(
            reply.into_body().collect().await.unwrap().to_bytes(),
            b"ok".as_slice()
        );
        peer.await.unwrap();
    }

    #[tokio::test]
    async fn early_417_suppresses_source_while_response_stream_stays_readable() {
        let (local, remote) = tokio::io::duplex(4096);
        let subscribed = Arc::new(AtomicBool::new(false));
        let peer = tokio::spawn(server(remote, async move |_req, mut reply| {
            let mut out = reply
                .send_response(Response::builder().status(417).body(()).unwrap(), false)
                .unwrap();
            tokio::time::sleep(Duration::from_millis(30)).await;
            out.send_data(Bytes::from_static(b"denied"), true).unwrap();
        }));
        let conn = connect(Box::new(local)).await.unwrap();
        let reply = conn
            .send(request(Bytes::from_static(b"private"), subscribed.clone()))
            .await
            .unwrap();
        assert_eq!(reply.status(), 417);
        assert_eq!(
            reply.into_body().collect().await.unwrap().to_bytes(),
            b"denied".as_slice()
        );
        assert!(!subscribed.load(Ordering::Acquire));
        peer.await.unwrap();
    }

    #[tokio::test]
    async fn cancellation_while_waiting_for_continue_closes_socket_and_source() {
        let (local, remote) = tokio::io::duplex(4096);
        let subscribed = Arc::new(AtomicBool::new(false));
        let seen = subscribed.clone();
        let (entered, ready) = oneshot::channel();
        let peer = tokio::spawn(async move {
            let mut conn = h2::server::handshake(remote).await.unwrap();
            let (request, reply) = conn.accept().await.unwrap().unwrap();
            entered.send(()).unwrap();
            let next = conn.accept().await;
            assert!(next.is_none() || matches!(next, Some(Err(_))));
            drop((request, reply));
        });
        let client = tokio::spawn(async move {
            let connection = connect(Box::new(local)).await.unwrap();
            connection
                .send(request(Bytes::from_static(b"private"), seen))
                .await
        });
        ready.await.unwrap();
        client.abort();
        assert!(matches!(client.await,Err(error) if error.is_cancelled()));
        tokio::time::timeout(Duration::from_secs(2), peer)
            .await
            .unwrap()
            .unwrap();
        assert!(!subscribed.load(Ordering::Acquire));
    }
}
