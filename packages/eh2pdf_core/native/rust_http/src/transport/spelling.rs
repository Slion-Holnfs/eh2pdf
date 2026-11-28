use http::HeaderName;
use std::collections::{HashMap, VecDeque};
use std::io;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::task::{ready, Context, Poll};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};

#[path = "status.rs"]
mod status;

type Names = HashMap<HeaderName, VecDeque<String>>;

#[derive(Default)]
struct Fields {
    names: Mutex<Option<Names>>,
    status: status::StatusLine,
}

/// The HTTP/1 sender installs the spellings after taking exclusive ownership
/// of a ready connection. HTTP/2 always uses lowercase names.
#[derive(Clone, Default)]
pub(super) struct Spellings(Arc<Fields>);

impl Spellings {
    pub(super) fn set(&self, values: Vec<(HeaderName, String)>) {
        let mut names = Names::new();
        for (key, spelling) in values {
            // Hyper's default wire spelling here is title case. A caller can
            // explicitly request lowercase as well as mixed case.
            if key.as_str().eq_ignore_ascii_case(&spelling) {
                names.entry(key).or_default().push_back(spelling);
            }
        }
        *self.0.names.lock().unwrap() = (!names.is_empty()).then_some(names);
        self.0.status.start();
    }

    pub(super) fn lost_before_response(&self) -> bool {
        self.0.status.lost_before_response()
    }

    pub(super) fn restore_reason<B>(&self, response: &mut http::Response<B>) {
        self.0.status.restore(response);
    }
}

struct Head {
    names: Names,
    bytes: Vec<u8>,
    matched: usize,
}

impl Head {
    fn append(&mut self, buf: &[u8]) -> io::Result<(usize, bool)> {
        const END: &[u8; 4] = b"\r\n\r\n";
        let mut taken = buf.len();
        for (i, &b) in buf.iter().enumerate() {
            if b == END[self.matched] {
                self.matched += 1;
                if self.matched == END.len() {
                    taken = i + 1;
                    break;
                }
            } else {
                self.matched = usize::from(b == b'\r');
            }
        }
        self.bytes.try_reserve(taken).map_err(io::Error::other)?;
        self.bytes.extend_from_slice(&buf[..taken]);
        Ok((taken, self.matched == END.len()))
    }

    fn finish(mut self) -> Vec<u8> {
        for line in self.bytes.split_mut(|&b| b == b'\n').skip(1) {
            let Some(end) = line.iter().position(|&b| b == b':') else {
                continue;
            };
            let Ok(key) = HeaderName::from_bytes(&line[..end]) else {
                continue;
            };
            if let Some(names) = self.names.get_mut(&key) {
                if let Some(spelling) = names.front() {
                    line[..end].copy_from_slice(spelling.as_bytes());
                }
                if names.len() > 1 {
                    names.pop_front();
                }
            }
        }
        self.bytes
    }
}

/// Hyper validates and frames the HTTP message first. With flattened writes
/// its first buffer contains the complete head, sometimes followed by body
/// data. Only that head can be staged. Subsequent writes stream directly.
pub(super) struct SpelledIo<T> {
    io: T,
    spellings: Spellings,
    head: Option<Head>,
    pending: Vec<u8>,
    sent: usize,
}

impl<T> SpelledIo<T> {
    pub(super) fn new(io: T, spellings: Spellings) -> Self {
        Self {
            io,
            spellings,
            head: None,
            pending: Vec::new(),
            sent: 0,
        }
    }
}

impl<T: AsyncRead + Unpin> AsyncRead for SpelledIo<T> {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        let start = buf.filled().len();
        let space = buf.remaining();
        if let Err(error) = ready!(Pin::new(&mut this.io).poll_read(cx, buf)) {
            if matches!(
                error.kind(),
                io::ErrorKind::UnexpectedEof
                    | io::ErrorKind::ConnectionReset
                    | io::ErrorKind::ConnectionAborted
                    | io::ErrorKind::NotConnected
            ) {
                this.spellings.0.status.disconnected();
            }
            return Poll::Ready(Err(error));
        }
        let bytes = &buf.filled()[start..];
        if space > 0 && bytes.is_empty() {
            this.spellings.0.status.disconnected();
        } else {
            this.spellings.0.status.observe(bytes);
        }
        Poll::Ready(Ok(()))
    }
}

impl<T: AsyncWrite + Unpin> SpelledIo<T> {
    fn write_pending(&mut self, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        while self.sent < self.pending.len() {
            let n = ready!(Pin::new(&mut self.io).poll_write(cx, &self.pending[self.sent..]))?;
            if n == 0 {
                return Poll::Ready(Err(io::ErrorKind::WriteZero.into()));
            }
            self.sent += n;
        }
        if self.sent > 0 {
            // Release this request's headers, including credentials, before
            // returning the connection to its account's pool.
            self.pending = Vec::new();
            self.sent = 0;
        }
        Poll::Ready(Ok(()))
    }
}

impl<T: AsyncWrite + Unpin> AsyncWrite for SpelledIo<T> {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        let this = self.get_mut();
        ready!(this.write_pending(cx))?;
        if buf.is_empty() {
            return Poll::Ready(Ok(0));
        }
        if this.head.is_none() {
            this.head = this
                .spellings
                .0
                .names
                .lock()
                .unwrap()
                .take()
                .map(|names| Head {
                    names,
                    bytes: Vec::new(),
                    matched: 0,
                });
        }
        let Some(head) = this.head.as_mut() else {
            return Pin::new(&mut this.io).poll_write(cx, buf);
        };
        let (taken, complete) = head.append(buf)?;
        if complete {
            this.pending = this.head.take().unwrap().finish();
        }
        Poll::Ready(Ok(taken))
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        ready!(this.write_pending(cx))?;
        if this.head.is_some() {
            return Poll::Ready(Err(io::ErrorKind::InvalidData.into()));
        }
        Pin::new(&mut this.io).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        ready!(self.as_mut().poll_flush(cx))?;
        Pin::new(&mut self.get_mut().io).poll_shutdown(cx)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{duplex, AsyncReadExt, AsyncWriteExt};

    #[tokio::test]
    async fn explicitly_lowercase_field_keeps_its_spelling() {
        let spellings = Spellings::default();
        spellings.set(vec![(HeaderName::from_static("x-test"), "x-test".into())]);
        let mut io = SpelledIo::new(Vec::new(), spellings);
        io.write_all(b"GET / HTTP/1.1\r\nX-Test: a\r\n\r\n")
            .await
            .unwrap();
        io.flush().await.unwrap();
        assert_eq!(io.io, b"GET / HTTP/1.1\r\nx-test: a\r\n\r\n");
    }

    #[tokio::test]
    async fn split_fields_and_backpressure_keep_upload_bytes_and_per_request_spelling() {
        let spellings = Spellings::default();
        let (out, mut peer) = duplex(3);
        let mut io = SpelledIo::new(out, spellings.clone());
        let task = tokio::spawn(async move {
            let mut bytes = Vec::new();
            peer.read_to_end(&mut bytes).await.unwrap();
            bytes
        });
        let key = HeaderName::from_static("x-sig");
        spellings.set(vec![
            (key.clone(), "x-Sig".into()),
            (key.clone(), "X-SIG".into()),
        ]);
        io.write_all(b"POST /x-sig: HTTP/1.1\r\nx-").await.unwrap();
        io.write_all(b"sig: a\r\nx-sig: x-sig: value\r\ncontent-length: 12\r")
            .await
            .unwrap();
        io.write_all(b"\n\r").await.unwrap();
        io.write_all(b"\n\r\nx-sig: a\r\n").await.unwrap();
        io.flush().await.unwrap();
        spellings.set(vec![(key, "x-sig\r\nother:".into())]);
        io.write_all(b"GET / HTTP/1.1\r\nx-sig: b\r\n\r\n")
            .await
            .unwrap();
        io.shutdown().await.unwrap();
        assert_eq!(task.await.unwrap(), b"POST /x-sig: HTTP/1.1\r\nx-Sig: a\r\nX-SIG: x-sig: value\r\ncontent-length: 12\r\n\r\n\r\nx-sig: a\r\nGET / HTTP/1.1\r\nx-sig: b\r\n\r\n");
    }
}
