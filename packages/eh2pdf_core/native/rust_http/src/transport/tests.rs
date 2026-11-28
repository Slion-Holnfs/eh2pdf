use super::*;
use futures_util::future;
use http_body_util::{BodyExt, Empty, Full};
use hyper::service::service_fn;
use rustls::{
    pki_types::{CertificateDer, PrivatePkcs8KeyDer},
    ClientConfig, RootCertStore, ServerConfig,
};
use std::{
    convert::Infallible,
    net::SocketAddr,
    sync::atomic::{AtomicUsize, Ordering},
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
    sync::{mpsc, Notify},
};
use tokio_rustls::TlsAcceptor;

fn empty() -> RequestBody {
    Empty::<Bytes>::new()
        .map_err(|never| match never {})
        .boxed_unsync()
}

async fn get(
    tr: &Transport,
    address: &str,
    auth: Option<&str>,
) -> Result<Response<ResponseBody>, Event> {
    let url = Url::parse(address).unwrap();
    let auth = auth.map(|s| HeaderValue::from_str(s).unwrap());
    let connection = tr.connect(&url, auth.as_ref(), true, false).await?;
    let mut req = Request::builder().method("GET").uri(address);
    if let Some(auth) = auth {
        req = req.header(header::PROXY_AUTHORIZATION, auth);
    }
    connection
        .send(req.body(empty()).unwrap(), Vec::new())
        .await
}

async fn head(io: &mut (impl AsyncRead + Unpin)) -> String {
    let mut s = Vec::new();
    while !s.ends_with(b"\r\n\r\n") {
        assert!(s.len() < 1024 * 1024);
        s.push(io.read_u8().await.unwrap());
    }
    String::from_utf8(s).unwrap()
}

fn tls_pair(alpn: &[u8]) -> (TlsAcceptor, CertificateDer<'static>) {
    let key =
        rcgen::generate_simple_self_signed(vec!["localhost".to_owned(), "origin.test".to_owned()])
            .unwrap();
    let cert = key.cert.der().clone();
    let mut server =
        ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(
                vec![cert.clone()],
                PrivatePkcs8KeyDer::from(key.signing_key.serialize_der()).into(),
            )
            .unwrap();
    server.alpn_protocols = vec![alpn.to_vec()];
    (TlsAcceptor::from(Arc::new(server)), cert)
}

fn trusted(proxy: &str, cert: CertificateDer<'static>) -> Transport {
    let mut roots = RootCertStore::empty();
    roots.add(cert).unwrap();
    let config =
        ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_root_certificates(roots)
            .with_no_client_auth();
    let transport = Transport::new(proxy).unwrap();
    assert!(transport.tls.set(tls::Settings::new(config)).is_ok());
    transport
}

#[tokio::test]
async fn https_proxy_authenticates_connect_and_rechecks_origin_identity() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let (tls, ca) = tls_pair(b"http/1.1");
    let tr = trusted(&format!("https://localhost:{}", addr.port()), ca);
    let peer = tokio::spawn(async move {
        for target in ["origin.test", "wrong.test"] {
            let (tcp, _) = listener.accept().await.unwrap();
            let mut outer = tls.accept(tcp).await.unwrap();
            let connect = head(&mut outer).await.to_ascii_lowercase();
            assert!(connect.starts_with(&format!("connect {target}:443 http/1.1\r\n")));
            assert!(connect.contains("\r\nproxy-authorization: bearer proxy-token\r\n"));
            outer
                .write_all(b"HTTP/1.1 200 Connection established\r\n\r\n")
                .await
                .unwrap();
            let inner = tls.accept(outer).await;
            if target == "wrong.test" {
                assert!(inner.is_err());
            } else {
                let mut inner = inner.unwrap();
                let request = head(&mut inner).await.to_ascii_lowercase();
                assert!(request.starts_with("get /hello?x=2 http/1.1\r\n"));
                assert!(request.contains("\r\nhost: origin.test\r\n"));
                assert!(!request.contains("proxy-authorization"));
                inner
                    .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
                    .await
                    .unwrap();
            }
        }
    });
    let response = get(
        &tr,
        "https://origin.test/hello?x=2",
        Some("Bearer proxy-token"),
    )
    .await
    .unwrap();
    assert_eq!(
        response.into_body().collect().await.unwrap().to_bytes(),
        "ok"
    );
    assert!(matches!(
        get(&tr, "https://wrong.test/", Some("Bearer proxy-token")).await,
        Err(Event::BadCertificate)
    ));
    peer.await.unwrap();
}

#[tokio::test]
async fn cleartext_forward_uses_absolute_form_and_proxy_url_credentials() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let peer = tokio::spawn(async move {
        let (mut tcp, _) = listener.accept().await.unwrap();
        let wire = head(&mut tcp).await.to_lowercase();
        assert!(wire.starts_with("get http://origin.test/path?x=1 http/1.1\r\n"));
        assert!(!wire.contains("origin-secret"));
        assert!(!wire.contains("anchor"));
        assert!(wire.contains("\r\nproxy-authorization: basic dtpwyxnz\r\n"));
        tcp.write_all(b"HTTP/1.1 204 No Content\r\n\r\n")
            .await
            .unwrap();
    });
    let tr = Transport::new(&format!("http://u:pass@{addr}")).unwrap();
    let response = get(
        &tr,
        "http://user:origin-secret@origin.test/path?x=1#anchor",
        Some("Bearer other"),
    )
    .await
    .unwrap();
    assert_eq!(response.status(), 204);
    peer.await.unwrap();
}

async fn socks_peer(listener: TcpListener, remote: bool) {
    let (mut io, _) = listener.accept().await.unwrap();
    let mut greeting = [0; 4];
    io.read_exact(&mut greeting).await.unwrap();
    assert_eq!(greeting, [5, 2, 0, 2]);
    io.write_all(&[5, 2]).await.unwrap();
    let mut login = [0; 7];
    io.read_exact(&mut login).await.unwrap();
    assert_eq!(&login, b"\x01\x01u\x03p@s");
    io.write_all(&[1, 0]).await.unwrap();
    let mut cmd = [0; 4];
    io.read_exact(&mut cmd).await.unwrap();
    assert_eq!(&cmd[..3], &[5, 1, 0]);
    if remote {
        assert_eq!(cmd[3], 3);
        let len = io.read_u8().await.unwrap();
        let mut domain = vec![0; len as usize];
        io.read_exact(&mut domain).await.unwrap();
        assert_eq!(domain, b"private.example.invalid");
    } else {
        let address_len = match cmd[3] {
            1 => 4,
            4 => 16,
            n => panic!("unexpected SOCKS address type {n}"),
        };
        let mut address = vec![0; address_len];
        io.read_exact(&mut address).await.unwrap();
        assert!(address.into_iter().any(|b| b != 0));
    }
    assert_eq!(io.read_u16().await.unwrap(), 80);
    io.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).await.unwrap();
    let request = head(&mut io).await.to_ascii_lowercase();
    assert!(!request.contains("proxy-authorization"));
    io.write_all(b"HTTP/1.1 204 No Content\r\n\r\n")
        .await
        .unwrap();
}

#[tokio::test]
async fn socks_resolver_modes_authenticate_without_leaking_credentials() {
    for (scheme, domain) in [
        ("socks5", "localhost"),
        ("socks5h", "private.example.invalid"),
    ] {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy = format!("{scheme}://u:p%40s@{}", listener.local_addr().unwrap());
        let peer = tokio::spawn(socks_peer(listener, scheme == "socks5h"));
        let tr = Transport::new(&proxy).unwrap();
        assert_eq!(
            get(&tr, &format!("http://{domain}/"), Some("Bearer secret"))
                .await
                .unwrap()
                .status(),
            204
        );
        peer.await.unwrap();
    }
}

#[tokio::test]
async fn socks_accepts_binary_user_and_empty_password_but_rejects_malformed_reply() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let proxy = format!("socks5h://%FF:@{}", listener.local_addr().unwrap());
    let peer = tokio::spawn(async move {
        let (mut io, _) = listener.accept().await.unwrap();
        let mut greeting = [0; 4];
        io.read_exact(&mut greeting).await.unwrap();
        assert_eq!(greeting, [5, 2, 0, 2]);
        io.write_all(&[5, 2]).await.unwrap();
        let mut login = [0; 4];
        io.read_exact(&mut login).await.unwrap();
        assert_eq!(login, [1, 1, 255, 0]);
        io.write_all(&[1, 0]).await.unwrap();
        let mut target = [0; 10];
        io.read_exact(&mut target).await.unwrap();
        assert_eq!(target, [5, 1, 0, 1, 127, 0, 0, 1, 0, 80]);
        // A nonzero reserved byte must never open the tunnel.
        io.write_all(&[5, 0, 1, 1, 0, 0, 0, 0, 0, 0]).await.unwrap();
        assert!(matches!(
            io.read_u8().await.unwrap_err().kind(),
            std::io::ErrorKind::UnexpectedEof | std::io::ErrorKind::ConnectionReset
        ));
    });
    let tr = Transport::new(&proxy).unwrap();
    assert!(matches!(
        get(&tr, "http://127.0.0.1/", None).await,
        Err(Event::ConnectError)
    ));
    peer.await.unwrap();
}

#[tokio::test]
async fn all_cold_h2_streams_share_connection_and_cancel_independently() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let (tls, ca) = tls_pair(b"h2");
    let accepted = Arc::new(AtomicUsize::new(0));
    let finish = Arc::new(Notify::new());
    let (started, mut receive_started) = mpsc::unbounded_channel();
    let peer = tokio::spawn({
        let accepted = accepted.clone();
        let finish = finish.clone();
        async move {
            loop {
                let (tcp, _) = listener.accept().await.unwrap();
                accepted.fetch_add(1, Ordering::Relaxed);
                let tls = tls.clone();
                let finish = finish.clone();
                let started = started.clone();
                tokio::spawn(async move {
                    let io = tls.accept(tcp).await.unwrap();
                    let service = service_fn(move |req: Request<Incoming>| {
                        let finish = finish.clone();
                        let started = started.clone();
                        async move {
                            if req.uri().path().starts_with("/wait") {
                                let _ = started.send(());
                                finish.notified().await;
                            }
                            Ok::<_, Infallible>(Response::new(Full::new(Bytes::from_static(b"h2"))))
                        }
                    });
                    let _ = hyper::server::conn::http2::Builder::new(TokioExecutor::new())
                        .serve_connection(TokioIo::new(io), service)
                        .await;
                });
            }
        }
    });
    let tr = Arc::new(trusted("", ca));
    let root = format!("https://localhost:{}/", addr.port());
    let responses = future::join_all((0..8).map(|_| get(&tr, &root, None))).await;
    for res in responses {
        let res = res.unwrap();
        assert_eq!(res.version(), Version::HTTP_2);
        assert_eq!(res.into_body().collect().await.unwrap().to_bytes(), "h2");
    }
    assert_eq!(accepted.load(Ordering::Relaxed), 1);
    let waiting = |suffix| {
        let tr = tr.clone();
        let url = format!("{root}wait/{suffix}");
        tokio::spawn(async move { get(&tr, &url, None).await })
    };
    let cancel = waiting("cancel");
    let complete = waiting("complete");
    for _ in 0..2 {
        tokio::time::timeout(Duration::from_secs(3), receive_started.recv())
            .await
            .unwrap()
            .unwrap();
    }
    cancel.abort();
    assert!(cancel.await.is_err());
    tr.close_idle();
    finish.notify_waiters();
    let res = complete.await.unwrap().unwrap();
    assert_eq!(res.into_body().collect().await.unwrap().to_bytes(), "h2");
    assert_eq!(accepted.load(Ordering::Relaxed), 1);
    peer.abort();
}

#[tokio::test]
async fn bounded_http1_accepts_large_segmented_heads_and_bodies() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let SocketAddr::V4(addr) = listener.local_addr().unwrap() else {
        unreachable!()
    };
    let peer = tokio::spawn(async move {
        let (mut io, _) = listener.accept().await.unwrap();
        head(&mut io).await;
        io.write_all(b"HTTP/1.1 200 OK\r\nX-Large: ").await.unwrap();
        let section = vec![b'q'; 8192];
        for _ in 0..64 {
            io.write_all(&section).await.unwrap();
            tokio::task::yield_now().await;
        }
        for i in 0..180 {
            io.write_all(format!("\r\nX-{i}: 1").as_bytes())
                .await
                .unwrap();
        }
        io.write_all(b"\r\nContent-Length: 1048576\r\n\r\n")
            .await
            .unwrap();
        for _ in 0..128 {
            io.write_all(&section).await.unwrap();
        }
    });
    let tr = Transport::new("").unwrap();
    let res = get(&tr, &format!("http://{addr}"), None).await.unwrap();
    assert_eq!(res.headers()["x-large"].as_bytes().len(), 512 * 1024);
    assert_eq!(res.headers()["x-179"], "1");
    let mut body = res.into_body();
    let mut bytes = 0;
    while let Some(frame) = body.frame().await {
        let data = frame.unwrap().into_data().unwrap();
        assert!(data.len() <= H1_READ);
        assert!(data.iter().all(|b| *b == b'q'));
        bytes += data.len();
    }
    assert_eq!(bytes, 1024 * 1024);
    peer.await.unwrap();
}

#[tokio::test]
async fn pool_skips_closed_idle_h1_and_reuses_healthy_sibling() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let accepted = Arc::new(AtomicUsize::new(0));
    let hold_second = Arc::new(Notify::new());
    let close_second = Arc::new(Notify::new());
    let peer = tokio::spawn({
        let accepted = accepted.clone();
        let hold_second = hold_second.clone();
        let close_second = close_second.clone();
        async move {
            let (mut first, _) = listener.accept().await.unwrap();
            accepted.fetch_add(1, Ordering::Relaxed);
            let (mut second, _) = listener.accept().await.unwrap();
            accepted.fetch_add(1, Ordering::Relaxed);

            let t1 = tokio::spawn(async move {
                head(&mut first).await;
                first
                    .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n1")
                    .await
                    .unwrap();
                // Wait for the third request to reuse this healthy socket.
                head(&mut first).await;
                first
                    .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n3")
                    .await
                    .unwrap();
            });
            let t2 = tokio::spawn(async move {
                head(&mut second).await;
                hold_second.notified().await;
                second
                    .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n2")
                    .await
                    .unwrap();
                close_second.notified().await;
                drop(second);
            });
            t1.await.unwrap();
            t2.await.unwrap();
        }
    });

    let tr = Transport::new("").unwrap();
    let url = format!("http://{addr}/");
    // Open two concurrent H1 connections so both enter the idle pool.
    let c1 = tr.connect(&Url::parse(&url).unwrap(), None, true, false).await.unwrap();
    let c2 = tr.connect(&Url::parse(&url).unwrap(), None, true, false).await.unwrap();
    let r1 = c1.send(Request::get(&url).body(empty()).unwrap(), Vec::new());
    let r2 = c2.send(Request::get(&url).body(empty()).unwrap(), Vec::new());
    let r1 = r1.await.unwrap();
    assert_eq!(r1.into_body().collect().await.unwrap().to_bytes(), "1");
    hold_second.notify_one();
    let r2 = r2.await.unwrap();
    assert_eq!(r2.into_body().collect().await.unwrap().to_bytes(), "2");
    // Close the most recently pooled (second) socket and wait briefly for EOF.
    close_second.notify_one();
    tokio::time::sleep(Duration::from_millis(50)).await;

    let r3 = get(&tr, &url, None).await.unwrap();
    assert_eq!(r3.into_body().collect().await.unwrap().to_bytes(), "3");
    assert_eq!(accepted.load(Ordering::Relaxed), 2);
    peer.await.unwrap();
}

#[tokio::test]
async fn h2_window_allows_pushing_256k_before_client_drains_body() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let (tls, ca) = tls_pair(b"h2");
    let body_sent = Arc::new(Notify::new());
    let payload = Bytes::from(vec![b'x'; 256 * 1024]);
    let peer = tokio::spawn({
        let body_sent = body_sent.clone();
        let payload = payload.clone();
        async move {
            let (tcp, _) = listener.accept().await.unwrap();
            let io = tls.accept(tcp).await.unwrap();
            let mut h2 = h2::server::handshake(io).await.unwrap();
            if let Some(Ok((_req, mut respond))) = h2.accept().await {
                let mut stream = respond
                    .send_response(Response::new(()), false)
                    .unwrap();
                let mut remaining = payload.clone();
                while !remaining.is_empty() {
                    stream.reserve_capacity(remaining.len());
                    let cap = std::future::poll_fn(|cx| stream.poll_capacity(cx))
                        .await
                        .unwrap()
                        .unwrap();
                    let chunk = remaining.split_to(cap.min(remaining.len()));
                    let end = remaining.is_empty();
                    stream.send_data(chunk, end).unwrap();
                }
                body_sent.notify_one();
            }
            while h2.accept().await.is_some() {}
        }
    });

    let tr = trusted("", ca);
    let url = format!("https://localhost:{}/large", addr.port());
    let res = get(&tr, &url, None).await.unwrap();
    assert_eq!(res.version(), Version::HTTP_2);
    // With a >256 KiB initial stream/connection window, the server finishes
    // pushing the entire 256 KiB body before the client reads a single frame.
    tokio::time::timeout(Duration::from_secs(2), body_sent.notified())
        .await
        .expect("H2 window should accept 256 KiB without waiting on client reads");
    assert_eq!(
        res.into_body().collect().await.unwrap().to_bytes().len(),
        payload.len()
    );
    peer.abort();
}
