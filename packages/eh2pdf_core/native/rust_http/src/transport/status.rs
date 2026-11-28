use bytes::Bytes;
use hyper::ext::ReasonPhrase;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Mutex,
};

#[derive(Default)]
struct Lines {
    received_bytes: bool,
    disconnected: bool,
    partial: Vec<u8>,
    interim_header: Option<bool>,
    reason: Option<(u16, ReasonPhrase)>,
}

/// httparse accepts HTTP obs-text in a reason phrase but returns an empty
/// string for it. Keep its original bytes so Dart can decode the display text.
/// The HTTP codec still validates the entire response.
#[derive(Default)]
pub(super) struct StatusLine {
    reading: AtomicBool,
    lines: Mutex<Lines>,
}

impl StatusLine {
    pub(super) fn start(&self) {
        *self.lines.lock().unwrap() = Lines::default();
        self.reading.store(true, Ordering::Release);
    }

    pub(super) fn observe(&self, mut data: &[u8]) {
        if data.is_empty() || !self.reading.load(Ordering::Acquire) {
            return;
        }
        let mut lines = self.lines.lock().unwrap();
        lines.received_bytes = true;
        while !data.is_empty() {
            let newline = data.iter().position(|&b| b == b'\n');
            let (fragment, rest) = data.split_at(newline.unwrap_or(data.len()));
            if let Some(content) = &mut lines.interim_header {
                *content |= fragment.iter().any(|&b| b != b'\r');
                if newline.is_some() {
                    lines.interim_header = (*content).then_some(false);
                }
            } else {
                if lines.partial.len().saturating_add(fragment.len())
                    > super::super::MAX_HEADERS_SIZE
                {
                    lines.partial = Vec::new();
                    self.reading.store(false, Ordering::Release);
                    return;
                }
                if newline.is_none() {
                    lines.partial.extend_from_slice(fragment);
                    return;
                }
                let mut joined = std::mem::take(&mut lines.partial);
                let line = if joined.is_empty() {
                    fragment
                } else {
                    joined.extend_from_slice(fragment);
                    &joined
                };
                let (code, phrase) = split_status(line).unwrap_or((0, &[]));
                if (100..200).contains(&code) && code != 101 {
                    lines.interim_header = Some(false);
                } else {
                    if !phrase.is_ascii() {
                        lines.reason = ReasonPhrase::try_from(Bytes::copy_from_slice(phrase))
                            .ok()
                            .map(|reason| (code, reason));
                    }
                    self.reading.store(false, Ordering::Release);
                    return;
                }
            }
            data = rest.get(1..).unwrap_or_default();
        }
    }

    pub(super) fn disconnected(&self) {
        if self.reading.load(Ordering::Acquire) {
            self.lines.lock().unwrap().disconnected = true;
        }
    }

    pub(super) fn lost_before_response(&self) -> bool {
        let lines = self.lines.lock().unwrap();
        lines.disconnected && !lines.received_bytes
    }

    pub(super) fn restore<B>(&self, response: &mut http::Response<B>) {
        if response
            .extensions()
            .get::<ReasonPhrase>()
            .is_some_and(|p| p.as_bytes().is_empty())
        {
            if let Some((code, phrase)) = self.lines.lock().unwrap().reason.take() {
                if response.status().as_u16() == code {
                    response.extensions_mut().insert(phrase);
                }
            }
        }
    }
}

fn split_status(line: &[u8]) -> Option<(u16, &[u8])> {
    let line = line.strip_suffix(b"\r").unwrap_or(line);
    let status = line
        .strip_prefix(b"HTTP/1.1 ")
        .or_else(|| line.strip_prefix(b"HTTP/1.0 "))?;
    let (code, phrase) = status.trim_ascii_start().split_at_checked(3)?;
    let code = http::StatusCode::from_bytes(code).ok()?.as_u16();
    Some((code, phrase.strip_prefix(b" ").unwrap_or(phrase)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preserves_final_reason_after_split_informational_heads_without_reading_body() {
        let status = StatusLine::default();
        let message = "HTTP/1.1 103 提示\r\nX-Foo: prefetch\r\n\r\nHTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 201 已创建\r\nX-Test: a\r\n\r\nHTTP/1.1 201 忽略\r\n";
        for chunk in 1..message.len() {
            status.start();
            for piece in message.as_bytes().chunks(chunk) {
                status.observe(piece);
            }
            let mut response = http::Response::builder().status(201).body(()).unwrap();
            response
                .extensions_mut()
                .insert(ReasonPhrase::try_from(Bytes::new()).unwrap());
            status.restore(&mut response);
            assert_eq!(
                response
                    .extensions()
                    .get::<ReasonPhrase>()
                    .unwrap()
                    .as_bytes(),
                "已创建".as_bytes()
            );
        }
    }
}
