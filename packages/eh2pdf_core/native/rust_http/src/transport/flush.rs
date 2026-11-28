//! A send timeout ends only after the last request bytes reach the underlying
//! HTTP/1 writer. A blocked socket can outlive Dart's final source frame.
use crate::{exchange::UploadFlush, lock};
use std::io;
use std::pin::Pin;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc, Mutex,
};
use std::task::{Context, Poll};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};

#[derive(Clone, Default)]
pub(super) struct Writes(Arc<State>);
#[derive(Default)]
struct State {
    active: AtomicBool,
    upload: Mutex<Option<UploadFlush>>,
}

impl Writes {
    pub(super) fn start(&self, upload: Option<UploadFlush>) -> Option<WriteLease> {
        let upload = upload?;
        let mut state = lock(&self.0.upload);
        *state = Some(upload.clone());
        self.0.active.store(true, Ordering::Release);
        Some(WriteLease {
            writes: self.clone(),
            upload,
        })
    }

    fn flushed(&self) {
        if !self.0.active.load(Ordering::Acquire) {
            return;
        }
        let mut state = lock(&self.0.upload);
        if state.as_ref().is_some_and(UploadFlush::flushed) {
            state.take();
            self.0.active.store(false, Ordering::Release);
        }
    }
}

pub(super) struct WriteLease {
    writes: Writes,
    upload: UploadFlush,
}

impl Drop for WriteLease {
    fn drop(&mut self) {
        if !self.writes.0.active.load(Ordering::Acquire) {
            return;
        }
        let mut state = lock(&self.writes.0.upload);
        if state
            .as_ref()
            .is_some_and(|upload| upload.same(&self.upload))
        {
            state.take();
            self.writes.0.active.store(false, Ordering::Release);
        }
    }
}

pub(super) struct FlushedIo<T> {
    inner: T,
    writes: Writes,
}

impl<T> FlushedIo<T> {
    pub(super) fn new(inner: T, writes: Writes) -> Self {
        Self { inner, writes }
    }
}

impl<T: AsyncRead + Unpin> AsyncRead for FlushedIo<T> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_read(cx, buf)
    }
}

impl<T: AsyncWrite + Unpin> AsyncWrite for FlushedIo<T> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.inner).poll_write(cx, buf)
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        std::task::ready!(Pin::new(&mut self.inner).poll_flush(cx))?;
        self.writes.flushed();
        Poll::Ready(Ok(()))
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use futures_util::FutureExt;
    use tokio::io::AsyncWriteExt;
    use tokio::sync::oneshot;

    struct Socket {
        writable: bool,
    }
    impl AsyncWrite for Socket {
        fn poll_write(
            self: Pin<&mut Self>,
            _: &mut Context<'_>,
            buf: &[u8],
        ) -> Poll<io::Result<usize>> {
            Poll::Ready(Ok(buf.len()))
        }
        fn poll_flush(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<io::Result<()>> {
            if self.writable {
                Poll::Ready(Ok(()))
            } else {
                Poll::Pending
            }
        }
        fn poll_shutdown(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<io::Result<()>> {
            Poll::Ready(Ok(()))
        }
    }

    #[tokio::test]
    async fn final_upload_waits_for_socket_and_earlier_leases_cannot_finish_it() {
        let writes = Writes::default();
        let mut socket = FlushedIo::new(Socket { writable: true }, writes.clone());
        let (tx, mut rx) = oneshot::channel();
        let progress = UploadFlush::new(tx);
        let old = writes.start(Some(progress.clone())).unwrap();
        socket.flush().await.unwrap();
        assert!(matches!(
            rx.try_recv(),
            Err(oneshot::error::TryRecvError::Empty)
        ));
        progress.source_done();
        socket.inner.writable = false;
        assert!(socket.flush().now_or_never().is_none());
        assert!(matches!(
            rx.try_recv(),
            Err(oneshot::error::TryRecvError::Empty)
        ));
        socket.inner.writable = true;
        socket.flush().await.unwrap();
        rx.await.unwrap();
        let (tx, rx) = oneshot::channel();
        let next = UploadFlush::new(tx);
        let current = writes.start(Some(next.clone())).unwrap();
        drop(old);
        next.source_done();
        socket.flush().await.unwrap();
        rx.await.unwrap();
        drop(current);
        assert!(!writes.0.active.load(Ordering::Acquire));
    }
}
