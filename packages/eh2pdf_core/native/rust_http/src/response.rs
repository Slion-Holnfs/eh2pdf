use crate::exchange::{timed, Exchange, CHUNK};
use crate::transport::ResponseBody;
use crate::wire::{response_metadata, small_packet, Event};
use async_compression::tokio::bufread::GzipDecoder;
use bytes::{Bytes, BytesMut};
use futures_util::stream;
use http::{header, Response, StatusCode, Version};
use http_body::Body;
use http_body_util::BodyExt;
use std::future::{poll_fn, Future};
use std::io;
use std::task::Poll;
use std::time::Duration;
use tokio::io::AsyncReadExt;
use tokio_util::io::StreamReader;

type Result<T> = std::result::Result<T, Event>;
const SMALL: usize = 4096;

async fn immediately<T>(future: impl Future<Output = T>) -> Poll<T> {
    let mut future = std::pin::pin!(future);
    poll_fn(|cx| Poll::Ready(future.as_mut().poll(cx))).await
}

struct Incoming<B = ResponseBody> {
    body: B,
    remaining: Option<u64>,
    pending: Bytes,
    error: Option<Event>,
    eof: bool,
}

impl<B: Body<Data = Bytes> + Unpin> Incoming<B> {
    fn complete(&self) -> bool {
        self.pending.is_empty()
            && self.error.is_none()
            && self.remaining.unwrap_or(0) == 0
            && (self.eof || self.body.is_end_stream())
    }

    async fn frame(&mut self) -> Result<Option<Bytes>> {
        if let Some(error) = self.error.take() {
            return Err(error);
        }
        while let Some(frame) = self.body.frame().await {
            let frame = frame.map_err(|_| Event::ResponseError)?;
            if let Ok(data) = frame.into_data() {
                // Empty HTTP/2 DATA and trailer frames are not body termination.
                if data.is_empty() {
                    continue;
                }
                if let Some(left) = &mut self.remaining {
                    *left = left
                        .checked_sub(data.len() as u64)
                        .ok_or(Event::ResponseError)?;
                }
                return Ok(Some(data));
            }
        }
        if self.remaining.unwrap_or(0) != 0 {
            return Err(Event::ResponseError);
        }
        self.eof = true;
        Ok(None)
    }

    async fn piece(&mut self, width: usize) -> Result<Option<Bytes>> {
        if self.pending.is_empty() {
            let Some(frame) = self.frame().await? else {
                return Ok(None);
            };
            self.pending = frame;
        }
        let n = width.min(self.pending.len());
        Ok(Some(self.pending.split_to(n)))
    }

    async fn packet(&mut self, width: usize) -> Result<Option<Bytes>> {
        let Some(first) = self.piece(width).await? else {
            return Ok(None);
        };
        let mut size = first.len();
        let mut joined = BytesMut::new();
        // Coalesce only frames which are already ready. Deliver a slow peer's
        // first bytes immediately and retain at most one frame across demands.
        while size < width && !self.complete() {
            match immediately(self.piece(width - size)).await {
                Poll::Ready(Ok(Some(next))) => {
                    if joined.is_empty() {
                        joined.reserve(width);
                        joined.extend_from_slice(&first);
                    }
                    joined.extend_from_slice(&next);
                    size += next.len();
                }
                Poll::Ready(Err(error)) => {
                    self.error = Some(error);
                    break;
                }
                _ => break,
            }
        }
        Ok(Some(if joined.is_empty() {
            first
        } else {
            joined.freeze()
        }))
    }
}

pub(crate) async fn deliver(
    exchange: &Exchange,
    response: Response<ResponseBody>,
    head_only: bool,
    timeout: Option<Duration>,
) -> Result<()> {
    let (parts, body) = response.into_parts();
    let metadata = response_metadata(&parts)?;
    let bodyless = head_only
        || parts.status == StatusCode::NO_CONTENT
        || parts.status == StatusCode::NOT_MODIFIED;
    if bodyless {
        exchange.post(Event::Headers, &metadata)?;
        return exchange.post(Event::Done, &[]);
    }
    let length = parts
        .headers
        .get(header::CONTENT_LENGTH)
        .map(|v| {
            v.to_str()
                .ok()
                .and_then(|s| s.parse::<u64>().ok())
                .ok_or(Event::ResponseError)
        })
        .transpose()?;
    let encoding = parts
        .headers
        .get(header::CONTENT_ENCODING)
        .map(|v| v.as_bytes())
        .unwrap_or_default();
    let mut input = Incoming {
        body,
        remaining: length,
        pending: Bytes::new(),
        error: None,
        eof: false,
    };
    if input.complete() {
        exchange.post(Event::Headers, &metadata)?;
        return exchange.post(Event::Done, &[]);
    }
    if encoding.eq_ignore_ascii_case(b"gzip") {
        exchange.post(Event::Headers, &metadata)?;
        return gzip(exchange, input, timeout).await;
    }

    let small = encoding.is_empty() && length.is_some_and(|n| (1..=8192).contains(&n));
    let mut prefetched = None;
    if small {
        if matches!(parts.version, Version::HTTP_10 | Version::HTTP_11) {
            let width = length.unwrap_or(0) as usize;
            let mut available = immediately(input.packet(width)).await;
            if available.is_pending() {
                // Hyper wakes the connection driver on the first incoming-body
                // poll. Give it a turn to deliver data already in its H1 buffer.
                tokio::task::yield_now().await;
                available = immediately(input.packet(width)).await;
            }
            match available {
                Poll::Ready(Ok(Some(data))) if input.complete() => {
                    return exchange.post(Event::CompleteSmall, &small_packet(&metadata, &data)?);
                }
                Poll::Ready(Ok(data)) => prefetched = data,
                Poll::Ready(Err(error)) => {
                    exchange.post(Event::PrefetchedHeaders, &metadata)?;
                    return Err(error);
                }
                Poll::Pending => {}
            }
        }
        exchange.post(Event::PrefetchedHeaders, &metadata)?;
    } else {
        exchange.post(Event::Headers, &metadata)?;
    }
    let mut first_prefetch = small;
    let mut width = if small {
        length.unwrap_or(1) as usize
    } else if length.is_none_or(|n| n <= SMALL as u64) {
        SMALL
    } else {
        CHUNK
    };
    loop {
        if !first_prefetch {
            exchange.requested().await;
        }
        first_prefetch = false;
        let data = match prefetched.take() {
            Some(data) => Some(data),
            None => timed(timeout, Event::ReceiveTimeout, input.packet(width)).await?,
        };
        let Some(data) = data else {
            return exchange.post(Event::Done, &[]);
        };
        if input.complete() {
            return exchange.post(Event::LastData, &data);
        }
        exchange.post(Event::Data, &data)?;
        if !small && data.len() == width {
            width = CHUNK;
        }
    }
}

async fn gzip(exchange: &Exchange, input: Incoming, timeout: Option<Duration>) -> Result<()> {
    let frames = stream::try_unfold(input, |mut input| async move {
        input
            .frame()
            .await
            .map(|frame| frame.map(|bytes| (bytes, input)))
            .map_err(|_| io::Error::other("compressed response interrupted"))
    });
    let reader = StreamReader::new(Box::pin(frames));
    let mut decoder = GzipDecoder::new(reader);
    // Each member's CRC and uncompressed size must be verified through EOF.
    decoder.multiple_members(true);
    let mut buffer = vec![0; SMALL];
    loop {
        exchange.requested().await;
        let size = timed(timeout, Event::ReceiveTimeout, async {
            decoder
                .read(&mut buffer)
                .await
                .map_err(|_| Event::ResponseError)
        })
        .await?;
        if size == 0 {
            return exchange.post(Event::Done, &[]);
        }
        exchange.post(Event::Data, &buffer[..size])?;
        if size == SMALL && buffer.len() == SMALL {
            buffer.resize(CHUNK, 0);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use http_body::Frame;
    use http_body_util::StreamBody;
    use tokio::sync::mpsc;

    #[tokio::test]
    async fn content_length_waits_for_real_end_after_empty_h2_frames() {
        let (tx, rx) = mpsc::channel::<Result<Frame<Bytes>>>(4);
        let frames = stream::unfold(rx, |mut rx| async move {
            rx.recv().await.map(|frame| (frame, rx))
        });
        let mut input = Incoming {
            body: StreamBody::new(Box::pin(frames)),
            remaining: Some(3),
            pending: Bytes::new(),
            error: None,
            eof: false,
        };
        tx.send(Ok(Frame::data(Bytes::new()))).await.unwrap();
        tx.send(Ok(Frame::data(Bytes::from_static(b"abc"))))
            .await
            .unwrap();
        assert_eq!(input.packet(3).await.unwrap().unwrap(), b"abc".as_slice());
        assert!(!input.complete());
        tx.send(Ok(Frame::trailers(http::HeaderMap::new())))
            .await
            .unwrap();
        assert!(immediately(input.packet(3)).await.is_pending());
        drop(tx);
        assert_eq!(input.packet(3).await.unwrap(), None);
        assert!(input.complete());
    }

    #[tokio::test]
    async fn returns_available_bytes_then_reports_a_truncated_body() {
        let materials = [Ok::<_, Event>(Frame::data(Bytes::from_static(b"abc")))];
        let mut input = Incoming {
            body: StreamBody::new(stream::iter(materials)),
            remaining: Some(12),
            pending: Bytes::new(),
            error: None,
            eof: false,
        };
        assert_eq!(input.packet(12).await.unwrap().unwrap(), b"abc".as_slice());
        assert_eq!(input.packet(12).await, Err(Event::ResponseError));
    }
}
