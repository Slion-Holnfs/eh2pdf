use base64::{engine::general_purpose::STANDARD, Engine};
use http::{header, HeaderMap, HeaderName, HeaderValue, Method, Version};
use percent_encoding::percent_decode_str;
use url::Url;

/// Values are the private event protocol consumed by the Dart adapter.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(i32)]
pub(crate) enum Event {
    Headers = 1,
    Data,
    Upload,
    Done,
    Cancelled,
    ConnectTimeout,
    SendTimeout,
    ReceiveTimeout,
    BadCertificate,
    EarlyTls,
    Tls,
    ConnectError,
    ResponseError,
    RequestError,
    PrefetchedHeaders,
    CompleteSmall,
    LastData,
    DnsError,
    RefusedError,
    UnreachableError,
    ResetError,
}

impl Event {
    pub(crate) fn terminal(self) -> bool {
        !matches!(
            self,
            Self::Headers | Self::PrefetchedHeaders | Self::Data | Self::Upload
        )
    }
}

pub(crate) struct RequestSpec {
    pub method: Method,
    pub url: Url,
    pub headers: HeaderMap,
    pub spellings: Vec<(HeaderName, String)>,
    pub has_body: bool,
    pub replayable_method: bool,
    pub persistent: bool,
    pub length: Option<u64>,
}

impl RequestSpec {
    pub(crate) fn parse(data: &[u8], flags: u8, agent: &[u8]) -> Result<Self, Event> {
        let invalid = Event::RequestError;
        if flags & !7 != 0 {
            return Err(invalid);
        }
        let wire = std::str::from_utf8(data).map_err(|_| invalid)?;
        let (method, rest) = wire.split_once('\0').ok_or(invalid)?;
        let (address, mut rest) = rest.split_once('\0').ok_or(invalid)?;
        let method = if method.is_empty() {
            Method::GET
        } else {
            Method::from_bytes(method.as_bytes()).map_err(|_| invalid)?
        };
        if address.bytes().any(|b| b.is_ascii_control()) {
            return Err(invalid);
        }
        let mut url = Url::parse(address).map_err(|_| invalid)?;
        if url.host().is_none() || !matches!(url.scheme(), "http" | "https") {
            return Err(invalid);
        }
        let mut headers = HeaderMap::new();
        let mut spellings = Vec::new();
        let mut agent_supplied = false;
        let mut encoding_supplied = false;
        let mut keyed = false;
        while !rest.is_empty() {
            let (record, tail) = rest.split_once('\x01').ok_or(invalid)?;
            rest = tail;
            let (name, mut values) = record.split_once('\0').ok_or(invalid)?;
            let key = HeaderName::from_bytes(name.as_bytes()).map_err(|_| invalid)?;
            // An empty value list still explicitly marks a keyed method as
            // replayable, without sending an idempotency header on the wire.
            keyed |= matches!(key.as_str(), "idempotency-key" | "x-idempotency-key");
            agent_supplied |= key == header::USER_AGENT;
            encoding_supplied |= key == header::ACCEPT_ENCODING;
            let preserve = flags & 4 != 0
                && !matches!(
                    key.as_str(),
                    "host"
                        | "content-length"
                        | "user-agent"
                        | "transfer-encoding"
                        | "trailer"
                        | "expect"
                        | "connection"
                        | "upgrade"
                        | "accept-encoding"
                        | "range"
                        | "proxy-authorization"
                        | "authorization"
                        | "idempotency-key"
                        | "x-idempotency-key"
                );
            while !values.is_empty() {
                let (value, tail) = values.split_once('\0').ok_or(invalid)?;
                values = tail;
                let value = HeaderValue::from_bytes(value.as_bytes()).map_err(|_| invalid)?;
                headers
                    .try_append(key.clone(), value)
                    .map_err(|_| invalid)?;
                if preserve {
                    spellings.push((key.clone(), name.to_owned()));
                }
            }
        }
        if !agent_supplied && !agent.is_empty() {
            headers
                .try_insert(
                    header::USER_AGENT,
                    HeaderValue::from_bytes(agent).map_err(|_| invalid)?,
                )
                .map_err(|_| invalid)?;
        }
        // Go's HTTP writer uses only the first Host and User-Agent. An
        // explicit empty agent suppresses the default on the wire.
        for key in [header::HOST, header::USER_AGENT] {
            if let Some(value) = headers.remove(&key) {
                if !value.is_empty() {
                    headers.try_insert(key, value).map_err(|_| invalid)?;
                }
            }
        }
        if !encoding_supplied {
            headers
                .try_insert(header::ACCEPT_ENCODING, HeaderValue::from_static("gzip"))
                .map_err(|_| invalid)?;
        }
        if (!url.username().is_empty() || url.password().is_some())
            && headers
                .get(header::AUTHORIZATION)
                .is_none_or(|v| v.is_empty())
        {
            let mut user = percent_decode_str(url.username()).collect::<Vec<_>>();
            user.push(b':');
            user.extend(percent_decode_str(url.password().unwrap_or("")));
            let basic = format!("Basic {}", STANDARD.encode(user));
            headers
                .try_insert(
                    header::AUTHORIZATION,
                    HeaderValue::from_str(&basic).map_err(|_| invalid)?,
                )
                .map_err(|_| invalid)?;
        }
        url.set_password(None).map_err(|_| invalid)?;
        url.set_username("").map_err(|_| invalid)?;
        url.set_fragment(None);
        let mut lengths = headers.get_all(header::CONTENT_LENGTH).iter();
        let length = lengths
            .next()
            .map(|v| {
                v.to_str()
                    .ok()
                    .and_then(|s| s.parse::<i64>().ok())
                    .and_then(|n| u64::try_from(n).ok())
                    .ok_or(invalid)
            })
            .transpose()?;
        let has_body = flags & 1 != 0;
        if lengths.next().is_some() || (!has_body && length.is_some_and(|n| n != 0)) {
            return Err(invalid);
        }
        // Framing belongs to the HTTP implementation. Supplying an independent
        // transfer-encoding or trailer header must never change the body boundary.
        headers.remove(header::TRANSFER_ENCODING);
        headers.remove(header::TRAILER);
        if let Some(length) = length {
            if has_body {
                headers.insert(header::CONTENT_LENGTH, HeaderValue::from(length));
            } else {
                headers.remove(header::CONTENT_LENGTH);
            }
        }
        if let Some(host) = headers.get(header::HOST) {
            let host = host.to_str().map_err(|_| invalid)?;
            if host.contains('@') || host.parse::<http::uri::Authority>().is_err() {
                return Err(invalid);
            }
        }
        let replayable_method = keyed
            || matches!(
                method,
                Method::GET | Method::HEAD | Method::OPTIONS | Method::TRACE
            );
        Ok(Self {
            replayable_method,
            method,
            url,
            has_body,
            persistent: flags & 2 != 0,
            headers,
            spellings,
            length,
        })
    }
}

// HTTP/1 fields may contain opaque bytes. The Dart wire format represents
// each invalid UTF-8 byte by one replacement character, including partial tails.
fn put_text(out: &mut Vec<u8>, mut bytes: &[u8]) -> Result<(), Event> {
    let start = out.len();
    out.extend_from_slice(&[0; 4]);
    loop {
        match std::str::from_utf8(bytes) {
            Ok(_) => {
                out.extend_from_slice(bytes);
                break;
            }
            Err(e) => {
                let (valid, rest) = bytes.split_at(e.valid_up_to());
                out.extend_from_slice(valid);
                let bad = e.error_len().unwrap_or(rest.len());
                for _ in 0..bad {
                    out.extend_from_slice("�".as_bytes());
                }
                bytes = &rest[bad..];
            }
        }
    }
    let len = u32::try_from(out.len() - start - 4).map_err(|_| Event::ResponseError)?;
    out[start..start + 4].copy_from_slice(&len.to_le_bytes());
    Ok(())
}

pub(crate) fn response_metadata(parts: &http::response::Parts) -> Result<Vec<u8>, Event> {
    let version = match parts.version {
        Version::HTTP_09 => [0, 9],
        Version::HTTP_10 => [1, 0],
        Version::HTTP_11 => [1, 1],
        Version::HTTP_2 => [2, 0],
        Version::HTTP_3 => [3, 0],
        _ => return Err(Event::ResponseError),
    };
    let mut out = Vec::with_capacity(192);
    out.extend_from_slice(&parts.status.as_u16().to_le_bytes());
    out.extend_from_slice(&version);
    let reason = parts
        .extensions
        .get::<hyper::ext::ReasonPhrase>()
        .map(|r| r.as_bytes())
        .unwrap_or_else(|| parts.status.canonical_reason().unwrap_or("").as_bytes());
    put_text(&mut out, reason)?;
    for name in parts.headers.keys() {
        put_text(&mut out, name.as_str().as_bytes())?;
        let values = parts.headers.get_all(name);
        let count = u32::try_from(values.iter().count()).map_err(|_| Event::ResponseError)?;
        out.extend_from_slice(&count.to_le_bytes());
        for value in values {
            put_text(&mut out, value.as_bytes())?;
        }
    }
    Ok(out)
}

pub(crate) fn small_packet(headers: &[u8], body: &[u8]) -> Result<Vec<u8>, Event> {
    let size = u32::try_from(headers.len()).map_err(|_| Event::ResponseError)?;
    let mut packet = Vec::new();
    let capacity = headers
        .len()
        .checked_add(4)
        .and_then(|n| n.checked_add(body.len()))
        .ok_or(Event::ResponseError)?;
    packet
        .try_reserve_exact(capacity)
        .map_err(|_| Event::ResponseError)?;
    packet.extend_from_slice(&size.to_le_bytes());
    packet.extend_from_slice(headers);
    packet.extend_from_slice(body);
    Ok(packet)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn singleton_headers_and_empty_defaults_follow_the_wire_contract() {
        let fields = b"GET\0http://127.0.0.1/\0Host\0first.example\0second.example\0\x01USER-AGENT\0\0second\0\x01Accept-Encoding\0\x01x-Sig\0one\0\0\x01X-sIG\0two\0\x01";
        let spec = RequestSpec::parse(fields, 6, b"default").unwrap();
        assert_eq!(spec.headers.get_all(header::HOST).iter().count(), 1);
        assert_eq!(spec.headers[header::HOST], "first.example");
        assert!(!spec.headers.contains_key(header::USER_AGENT));
        assert!(!spec.headers.contains_key(header::ACCEPT_ENCODING));
        assert_eq!(
            spec.headers
                .get_all("x-sig")
                .iter()
                .map(HeaderValue::as_bytes)
                .collect::<Vec<_>>(),
            [b"one".as_slice(), b"", b"two"]
        );
        assert_eq!(
            spec.spellings
                .iter()
                .map(|v| v.1.as_str())
                .collect::<Vec<_>>(),
            ["x-Sig", "x-Sig", "X-sIG"]
        );
    }

    #[test]
    fn userinfo_is_removed_from_the_request_target_and_never_overwrites_auth() {
        let first = b"GET\0https://a%40b:%3A%2F@host.invalid/path?q=ok#local\0";
        let spec = RequestSpec::parse(first, 2, b"agent").unwrap();
        assert_eq!(spec.url.as_str(), "https://host.invalid/path?q=ok");
        assert_eq!(spec.headers[header::AUTHORIZATION], "Basic YUBiOjov");
        let mut explicit = first.to_vec();
        explicit.extend_from_slice(b"Authorization\0existing\0\x01");
        let spec = RequestSpec::parse(&explicit, 2, b"agent").unwrap();
        assert_eq!(spec.headers[header::AUTHORIZATION], "existing");
    }

    #[test]
    fn rejects_incomplete_metadata_and_ambiguous_request_lengths() {
        for data in [
            b"GET".as_slice(),
            b"GET\0http://host/\0X\0bad\x01",
            b"GET\0http://host/\0X Bad\0ok\0\x01",
            b"GET\0http://host/\0Content-Length\x001\0\x01",
            b"POST\0http://host/\0Content-Length\x000\x000\0\x01",
            b"GET\0http://a\nb/\0",
            b"GET\0http://host/\0Host\0a@b\0\x01",
        ] {
            assert!(matches!(
                RequestSpec::parse(data, 2, b"x"),
                Err(Event::RequestError)
            ));
        }
    }

    #[test]
    fn metadata_replaces_each_invalid_byte_without_consuming_valid_text() {
        let mut buf = Vec::new();
        put_text(&mut buf, &[b'a', 0xe2, 0x82, b'b', 0xef, 0xbb, 0xbf, 0xff]).unwrap();
        assert_eq!(&buf[4..], "a��b\u{feff}�".as_bytes());
        assert_eq!(
            u32::from_le_bytes(buf[..4].try_into().unwrap()) as usize,
            buf.len() - 4
        );
    }
}
