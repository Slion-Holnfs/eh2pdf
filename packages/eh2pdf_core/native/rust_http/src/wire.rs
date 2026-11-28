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
        let mut url = Url::parse(address).map_err(|_| invalid)?;
        if url.host().is_none() || !matches!(url.scheme(), "http" | "https") {
            return Err(invalid);
        }
        let mut headers = HeaderMap::new();
        let mut spellings = Vec::new();
        let mut agent_supplied = false;
        let mut encoding_supplied = false;
        while !rest.is_empty() {
            let (record, tail) = rest.split_once('\x01').ok_or(invalid)?;
            rest = tail;
            let (name, mut values) = record.split_once('\0').ok_or(invalid)?;
            let key = HeaderName::from_bytes(name.as_bytes()).map_err(|_| invalid)?;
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
            if host.is_empty() {
                headers.remove(header::HOST);
            } else {
                let host = host.to_str().map_err(|_| invalid)?;
                if host.contains('@') || host.parse::<http::uri::Authority>().is_err() {
                    return Err(invalid);
                }
            }
        }
        Ok(Self {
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
