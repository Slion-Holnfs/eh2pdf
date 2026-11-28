use super::{
    socket::{self, io_event, Resolver},
    Event, Proxy,
};
use hyper_util::client::legacy::connect::HttpConnector;
use std::net::IpAddr;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{lookup_host, TcpStream},
};

// RFC 1928 CONNECT and RFC 1929 authentication are byte protocols. In
// particular, a percent-encoded proxy login need not be valid UTF-8.
pub(super) async fn connect(
    connector: &HttpConnector<Resolver>,
    proxy: &Proxy,
    host: &str,
    port: u16,
) -> Result<TcpStream, Event> {
    let address = if proxy.scheme == "socks5" {
        let first = lookup_host((host, port))
            .await
            .map_err(|_| Event::DnsError)?
            .next()
            .ok_or(Event::DnsError)?;
        Some(first.ip().to_canonical())
    } else {
        host.parse::<IpAddr>().ok()
    };
    let mut request = vec![5, 1, 0];
    match address {
        Some(IpAddr::V4(v4)) => {
            request.push(1);
            request.extend_from_slice(&v4.octets());
        }
        Some(IpAddr::V6(v6)) => {
            request.push(4);
            request.extend_from_slice(&v6.octets());
        }
        None => {
            let len = u8::try_from(host.len()).map_err(|_| Event::ConnectError)?;
            request.extend_from_slice(&[3, len]);
            request.extend_from_slice(host.as_bytes());
        }
    }
    request.extend_from_slice(&port.to_be_bytes());

    let mut stream = socket::tcp(connector, &proxy.host, proxy.port).await?;
    let greeting: &[u8] = if proxy.login.is_some() {
        &[5, 2, 0, 2]
    } else {
        &[5, 1, 0]
    };
    match roundtrip(&mut stream, greeting).await? {
        [5, 0] => {}
        [5, 2] => {
            let (user, pass) = proxy.login.as_ref().ok_or(Event::ConnectError)?;
            let name_len = u8::try_from(user.len()).map_err(|_| Event::ConnectError)?;
            let pass_len = u8::try_from(pass.len()).map_err(|_| Event::ConnectError)?;
            let mut login = Vec::with_capacity(user.len() + pass.len() + 3);
            login.extend_from_slice(&[1, name_len]);
            login.extend_from_slice(user);
            login.push(pass_len);
            login.extend_from_slice(pass);
            if roundtrip::<2>(&mut stream, &login).await? != [1, 0] {
                return Err(Event::ConnectError);
            }
        }
        _ => return Err(Event::ConnectError),
    }
    let [version, result, reserved, kind] = roundtrip(&mut stream, &request).await?;
    if version != 5 || reserved != 0 {
        return Err(Event::ConnectError);
    }
    match result {
        0 => {}
        3 | 4 => return Err(Event::UnreachableError),
        5 => return Err(Event::RefusedError),
        _ => return Err(Event::ConnectError),
    }
    let len = match kind {
        1 => 4,
        4 => 16,
        3 => usize::from(stream.read_u8().await.map_err(|e| io_event(&e))?),
        _ => return Err(Event::ConnectError),
    };
    // Consume exactly BND.ADDR and BND.PORT, leaving application bytes intact.
    let mut bound = [0; 255 + 2];
    stream
        .read_exact(&mut bound[..len + 2])
        .await
        .map_err(|e| io_event(&e))?;
    Ok(stream)
}

async fn roundtrip<const N: usize>(
    stream: &mut TcpStream,
    packet: &[u8],
) -> Result<[u8; N], Event> {
    stream.write_all(packet).await.map_err(|e| io_event(&e))?;
    let mut response = [0; N];
    stream
        .read_exact(&mut response)
        .await
        .map_err(|e| io_event(&e))?;
    Ok(response)
}
