use crate::transport::{BoxError, RequestBody, ResponseBody};
use crate::wire::{Event, RequestSpec};
use crate::{lock, response, Callbacks};
use bytes::Bytes;
use futures_util::stream;
use http::{header, Request, StatusCode};
use http_body::Frame;
use http_body_util::{BodyExt, Empty, StreamBody};
use std::future::Future;
use std::io;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc, Mutex, OnceLock,
};
use std::time::Duration;
use tokio::sync::{mpsc, oneshot, watch, Notify};

pub(crate) const CHUNK: usize = 64 * 1024;
type Result<T> = std::result::Result<T, Event>;

#[derive(Clone)]
pub(crate) struct ContinueGate(Arc<Mutex<Option<oneshot::Sender<()>>>>);

impl ContinueGate {
    pub(crate) fn new() -> (Self, oneshot::Receiver<()>) {
        let (tx, rx) = oneshot::channel();
        (Self(Arc::new(Mutex::new(Some(tx)))), rx)
    }

    pub(crate) fn allow(&self) {
        if let Some(ready) = lock(&self.0).take() {
            let _ = ready.send(());
        }
    }

    pub(crate) fn reject(&self) {
        lock(&self.0).take();
    }
}

#[derive(Clone)]
pub(crate) struct UploadFlush(Arc<FlushState>);

struct FlushState {
    source_done: AtomicBool,
    transmitted: Mutex<Option<oneshot::Sender<()>>>,
}

impl UploadFlush {
    pub(crate) fn new(notify: oneshot::Sender<()>) -> Self {
        Self(Arc::new(FlushState {
            source_done: AtomicBool::new(false),
            transmitted: Mutex::new(Some(notify)),
        }))
    }

    pub(crate) fn same(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.0, &other.0)
    }

    pub(crate) fn source_done(&self) {
        self.0.source_done.store(true, Ordering::Release);
    }

    pub(crate) fn flushed(&self) -> bool {
        if !self.0.source_done.load(Ordering::Acquire) {
            return false;
        }
        if let Some(notify) = lock(&self.0.transmitted).take() {
            let _ = notify.send(());
        }
        true
    }
}

enum Written {
    Source(oneshot::Sender<()>),
    Flushed(UploadFlush),
}

pub(crate) struct Timeouts {
    connect: Option<Duration>,
    send: Option<Duration>,
    read: Option<Duration>,
}

impl Timeouts {
    pub(crate) fn new(connect: i64, send: i64, read: i64) -> Self {
        fn duration(us: i64) -> Option<Duration> {
            (us > 0).then(|| Duration::from_micros(us as u64))
        }
        Self {
            connect: duration(connect),
            send: duration(send),
            read: duration(read),
        }
    }
}

pub(crate) async fn timed<T>(
    limit: Option<Duration>,
    error: Event,
    work: impl Future<Output = Result<T>>,
) -> Result<T> {
    match limit {
        Some(limit) => tokio::time::timeout(limit, work).await.map_err(|_| error)?,
        None => work.await,
    }
}

pub(crate) struct Exchange {
    port: i64,
    callbacks: Mutex<Option<Callbacks>>,
    demand: Notify,
    upload: OnceLock<mpsc::Sender<Bytes>>,
    stopped: watch::Sender<Option<Event>>,
}

impl Exchange {
    pub(crate) fn new(port: i64, callbacks: Callbacks) -> Self {
        Self {
            port,
            callbacks: Mutex::new(Some(callbacks)),
            demand: Notify::new(),
            upload: OnceLock::new(),
            stopped: watch::channel(None).0,
        }
    }

    pub(crate) fn post(&self, kind: Event, data: &[u8]) -> Result<()> {
        let mut attached = lock(&self.callbacks);
        let sent = attached
            .as_ref()
            .is_some_and(|callback| callback.send(self.port, kind, data));
        if !sent || kind.terminal() {
            attached.take();
        }
        if sent {
            Ok(())
        } else {
            Err(Event::Cancelled)
        }
    }

    // Called from the finalizer or after Dart receives the terminal event.
    // This waits only for a synchronous port copy, never for a socket or task.
    pub(crate) fn detach(&self) {
        lock(&self.callbacks).take();
    }

    pub(crate) fn stop(&self, reason: Event) {
        self.stopped.send_if_modified(|current| {
            if current.is_some() {
                return false;
            }
            *current = Some(reason);
            true
        });
    }

    pub(crate) fn stop_reason(&self) -> Option<Event> {
        *self.stopped.borrow()
    }

    pub(crate) async fn cancelled(&self) -> Event {
        let mut rx = self.stopped.subscribe();
        loop {
            if let Some(reason) = *rx.borrow_and_update() {
                return reason;
            }
            if rx.changed().await.is_err() {
                return Event::Cancelled;
            }
        }
    }

    pub(crate) fn read(&self) {
        self.demand.notify_one();
    }

    pub(crate) async fn requested(&self) {
        self.demand.notified().await;
    }

    pub(crate) fn supply(&self, data: Vec<u8>, valid: bool) {
        if !valid || data.len() > CHUNK {
            self.stop(Event::RequestError);
        } else if let Some(tx) = self.upload.get() {
            if let Ok(permit) = tx.try_reserve() {
                permit.send(Bytes::from(data));
            }
        }
    }

    pub(crate) async fn serve(
        self: &Arc<Self>,
        client: &crate::Client,
        metadata: Vec<u8>,
        flags: u8,
        limits: Timeouts,
    ) -> Result<()> {
        let transport = &client.transport;
        let spec = RequestSpec::parse(&metadata, flags, &client.agent)?;
        let bodyless_metadata = (!spec.has_body).then_some(metadata);
        let expect_continue = spec.has_body
            && spec.length != Some(0)
            && spec.headers.get_all(header::EXPECT).iter().any(|v| {
                v.as_bytes()
                    .split(|&b| b == b',')
                    .any(|token| token.trim_ascii().eq_ignore_ascii_case(b"100-continue"))
            });
        let connection = timed(
            limits.connect,
            Event::ConnectTimeout,
            transport.connect(
                &spec.url,
                spec.headers.get(header::PROXY_AUTHORIZATION),
                spec.persistent,
                expect_continue,
            ),
        )
        .await?;
        let mut continue_signal = None;
        let mut wait_for_continue = None;
        if expect_continue {
            let (gate, rx) = ContinueGate::new();
            continue_signal = Some(gate);
            wait_for_continue = Some(rx);
        }
        // The successful path never clones headers, the URL, or the upload.
        // Only a pooled H1 request without a Dart stream can need its original
        // owned wire record again. Release the record before receiving the body.
        let replay = if connection.reused_http1() {
            bodyless_metadata
        } else {
            None
        };
        let replayable_method = spec.replayable_method;
        let head_only = spec.method == http::Method::HEAD;
        let mut request = Request::builder()
            .method(spec.method)
            .uri(spec.url.as_str());
        *request.headers_mut().ok_or(Event::RequestError)? = spec.headers;
        let http1 = connection.is_http1();
        let mut written = None;
        let mut body = Empty::<Bytes>::new()
            .map_err(|never| match never {})
            .boxed_unsync();
        if spec.has_body {
            let (tx, rx) = mpsc::channel(1);
            self.upload.set(tx).map_err(|_| Event::RequestError)?;
            let (complete, end) = oneshot::channel();
            let complete = if spec.length != Some(0) && (http1 || expect_continue) {
                let progress = UploadFlush::new(complete);
                request
                    .extensions_mut()
                    .ok_or(Event::RequestError)?
                    .insert(progress.clone());
                Written::Flushed(progress)
            } else {
                Written::Source(complete)
            };
            let mut upload = Upload {
                exchange: self.clone(),
                chunks: rx,
                remaining: spec.length,
                wait_for_continue,
                complete: Some(complete),
            };
            if spec.length == Some(0) {
                // Hyper never polls an explicitly empty body. Check it only
                // after proxy negotiation and TLS have actually succeeded.
                timed(limits.send, Event::SendTimeout, upload.require_eof()).await?;
            } else {
                body = upload.into_body();
                written = Some(end);
            }
        }
        let mut request = request.body(body).map_err(|_| Event::RequestError)?;
        if let Some(signal) = &continue_signal {
            request.extensions_mut().insert(signal.clone());
            if http1 {
                let signal = signal.clone();
                hyper::ext::on_informational(&mut request, move |info| {
                    if info.status() == StatusCode::CONTINUE {
                        signal.allow();
                    }
                });
            }
        }
        // Keep both attempts inside the original response-header timeout and
        // the parent exchange cancellation. A retry opens one fresh connection.
        let send = async move {
            match (
                connection.send_detailed(request, spec.spellings).await,
                replay,
            ) {
                (Ok(reply), _) => Ok(reply),
                (Err(error), Some(raw)) if error.allows_replay(replayable_method) => {
                    // Reserve storage for a second dial only when a retry is needed.
                    Box::pin(self.retry_bodyless(client, raw, flags, limits.connect)).await
                }
                (Err(error), _) => Err(error.event()),
            }
        };
        tokio::pin!(send);
        let early = if let Some(written) = written {
            timed(limits.send, Event::SendTimeout, async {
                tokio::select! {
                    result = &mut send => result.map(Some),
                    _ = written => Ok(None),
                }
            })
            .await?
        } else {
            None
        };
        let response = match early {
            Some(response) => response,
            None => timed(limits.read, Event::ReceiveTimeout, send).await?,
        };
        // A final response can arrive before a 100. Close the gate while
        // processing its body so a late timer cannot subscribe to Dart.
        if let Some(signal) = &continue_signal {
            let closes = !spec.persistent
                || response
                    .headers()
                    .get_all(header::CONNECTION)
                    .iter()
                    .any(|v| {
                        v.as_bytes()
                            .split(|&b| b == b',')
                            .any(|part| part.trim_ascii().eq_ignore_ascii_case(b"close"))
                    });
            if response.status().as_u16() >= 300 || closes {
                signal.reject();
            } else if http1 {
                signal.allow();
            }
        }
        response::deliver(self, response, head_only, limits.read).await
    }

    async fn retry_bodyless(
        &self,
        client: &crate::Client,
        metadata: Vec<u8>,
        flags: u8,
        connect_timeout: Option<Duration>,
    ) -> Result<http::Response<ResponseBody>> {
        if let Some(stopped) = self.stop_reason() {
            return Err(stopped);
        }
        let spec = RequestSpec::parse(&metadata, flags, &client.agent)?;
        drop(metadata);
        let connection = timed(
            connect_timeout,
            Event::ConnectTimeout,
            client.transport.reconnect(
                &spec.url,
                spec.headers.get(header::PROXY_AUTHORIZATION),
                spec.persistent,
            ),
        )
        .await?;
        if let Some(stopped) = self.stop_reason() {
            return Err(stopped);
        }
        let mut request = Request::builder()
            .method(spec.method)
            .uri(spec.url.as_str());
        *request.headers_mut().ok_or(Event::RequestError)? = spec.headers;
        let body = Empty::<Bytes>::new()
            .map_err(|never| match never {})
            .boxed_unsync();
        connection
            .send(
                request.body(body).map_err(|_| Event::RequestError)?,
                spec.spellings,
            )
            .await
    }
}

struct Upload {
    exchange: Arc<Exchange>,
    chunks: mpsc::Receiver<Bytes>,
    remaining: Option<u64>,
    wait_for_continue: Option<oneshot::Receiver<()>>,
    complete: Option<Written>,
}

impl Upload {
    async fn read(&mut self) -> Result<Bytes> {
        self.exchange.post(Event::Upload, &[])?;
        tokio::select! {
            biased;
            error = self.exchange.cancelled() => Err(error),
            data = self.chunks.recv() => data.ok_or(Event::Cancelled),
        }
    }

    async fn require_eof(&mut self) -> Result<()> {
        if !self.read().await?.is_empty() {
            return Err(Event::RequestError);
        }
        Ok(())
    }

    fn written(&mut self) {
        match self.complete.take() {
            Some(Written::Source(notify)) => {
                let _ = notify.send(());
            }
            Some(Written::Flushed(progress)) => progress.source_done(),
            None => {}
        }
    }

    async fn next(&mut self) -> Result<Option<Frame<Bytes>>> {
        if self.complete.is_none() {
            return Ok(None);
        }
        if let Some(continued) = self.wait_for_continue.take() {
            if let Ok(Err(_)) = tokio::time::timeout(Duration::from_secs(1), continued).await {
                // A final response closed the gate before the peer accepted the
                // upload. An elapsed timer, like a 100 Continue, leaves the
                // body available to send.
                self.written();
                return Ok(None);
            }
        }
        let bytes = self.read().await?;
        if bytes.is_empty() {
            if self.remaining.is_some_and(|n| n != 0) {
                return Err(Event::RequestError);
            }
            self.written();
            return Ok(None);
        }
        if let Some(left) = &mut self.remaining {
            *left = left
                .checked_sub(bytes.len() as u64)
                .ok_or(Event::RequestError)?;
            if *left == 0 {
                // An HTTP encoder may stop polling at Content-Length. Verify
                // the caller's EOF before handing its final frame to Hyper.
                self.require_eof().await?;
                self.written();
            }
        }
        Ok(Some(Frame::data(bytes)))
    }

    fn into_body(self) -> RequestBody {
        let frames = stream::try_unfold(self, |mut upload| async move {
            match upload.next().await {
                Ok(frame) => Ok(frame.map(|frame| (frame, upload))),
                Err(error) => {
                    upload.exchange.stop(error);
                    Err(BoxError::from(io::Error::other("upload interrupted")))
                }
            }
        });
        StreamBody::new(frames).boxed_unsync()
    }
}
