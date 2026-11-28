use super::{BoxIo, Event};
use rustls::{client::WantsClientCert, pki_types::ServerName, ClientConfig, ConfigBuilder};
use std::{
    io,
    sync::{Arc, Mutex},
};
use tokio_rustls::TlsConnector;

pub(super) struct Settings {
    origin: TlsConnector,
    proxy: TlsConnector,
}

type VerifiedBuilder = ConfigBuilder<ClientConfig, WantsClientCert>;
static SYSTEM_TRUST: Mutex<Option<VerifiedBuilder>> = Mutex::new(None);

impl Settings {
    pub fn system() -> Result<Self, Event> {
        // Trust anchors and the system verifier are process-wide. Finish a
        // separate client config for each account so its TLS session tickets
        // stay in the adapter that negotiated them.
        let builder = {
            let mut trust = crate::lock(&SYSTEM_TRUST);
            match &*trust {
                Some(builder) => builder.clone(),
                None => trust.insert(Self::load_trust()?).clone(),
            }
        };
        Ok(Self::new(builder.with_no_client_auth()))
    }

    fn load_trust() -> Result<VerifiedBuilder, Event> {
        let provider = Arc::new(rustls::crypto::ring::default_provider());
        let builder = ClientConfig::builder_with_provider(provider)
            .with_safe_default_protocol_versions()
            .map_err(|_| Event::Tls)?;
        #[cfg(not(target_os = "android"))]
        let builder = {
            use rustls_platform_verifier::BuilderVerifierExt;
            builder
                .with_platform_verifier()
                .map_err(|_| Event::BadCertificate)?
        };
        #[cfg(target_os = "android")]
        let builder = {
            use std::path::Path;
            let user = rustix::process::getuid().as_raw() / 100_000;
            let removed = Path::new("/data/misc/user")
                .join(user.to_string())
                .join("cacerts-removed");
            let roots = android_roots(
                Path::new("/apex/com.android.conscrypt/cacerts"),
                Path::new("/system/etc/security/cacerts"),
                &removed,
            );
            builder.with_root_certificates(roots)
        };
        Ok(builder)
    }

    pub(super) fn new(mut origin: ClientConfig) -> Self {
        let mut proxy = origin.clone();
        // A proxy and an origin may have the same hostname on different ports.
        // Keep their session tickets separate as well as their ALPN settings.
        proxy.resumption = rustls::client::Resumption::default();
        // Proxy negotiation uses HTTP/1.1 CONNECT or absolute-form forwarding.
        // Origin TLS is negotiated independently inside the tunnel.
        proxy.alpn_protocols = vec![b"http/1.1".to_vec()];
        origin.alpn_protocols = vec![b"h2".to_vec(), b"http/1.1".to_vec()];
        Self {
            origin: TlsConnector::from(Arc::new(origin)),
            proxy: TlsConnector::from(Arc::new(proxy)),
        }
    }

    pub async fn handshake(
        &self,
        stream: BoxIo,
        host: &str,
        proxy: bool,
    ) -> Result<(BoxIo, bool), Event> {
        let name = ServerName::try_from(host.to_owned()).map_err(|_| Event::RequestError)?;
        let connector = if proxy { &self.proxy } else { &self.origin };
        let stream = connector.connect(name, stream).await.map_err(|error| {
            match error
                .get_ref()
                .and_then(|cause| cause.downcast_ref::<rustls::Error>())
            {
                Some(
                    rustls::Error::InvalidCertificate(_) | rustls::Error::NoCertificatesPresented,
                ) => Event::BadCertificate,
                _ if matches!(
                    error.kind(),
                    io::ErrorKind::UnexpectedEof
                        | io::ErrorKind::ConnectionReset
                        | io::ErrorKind::BrokenPipe
                        | io::ErrorKind::ConnectionAborted
                ) =>
                {
                    Event::EarlyTls
                }
                _ => Event::Tls,
            }
        })?;
        let h2 = stream.get_ref().1.alpn_protocol() == Some(b"h2");
        Ok((Box::new(stream), h2))
    }
}

#[cfg(any(target_os = "android", test))]
fn android_roots(
    apex: &std::path::Path,
    system: &std::path::Path,
    removed: &std::path::Path,
) -> rustls::RootCertStore {
    use rustls::pki_types::{pem::PemObject, CertificateDer};
    use std::fs;
    // Select one complete store, matching Conscrypt's active APEX selection.
    let entries = |dir| {
        fs::read_dir(dir)
            .into_iter()
            .flatten()
            .filter_map(Result::ok)
            .collect::<Vec<_>>()
    };
    let mut active = entries(apex);
    if active.is_empty() {
        active = entries(system);
    }
    let mut roots = rustls::RootCertStore::empty();
    for entry in active {
        if removed.join(entry.file_name()).exists() {
            continue;
        }
        let Ok(data) = fs::read(entry.path()) else {
            continue;
        };
        let mut certs = CertificateDer::pem_slice_iter(&data)
            .filter_map(Result::ok)
            .peekable();
        if certs.peek().is_some() {
            roots.add_parsable_certificates(certs);
        } else {
            let _ = roots.add(CertificateDer::from(data));
        }
    }
    roots
}

#[cfg(test)]
mod tests {
    use super::android_roots;
    use std::fs;

    #[test]
    fn android_selects_current_store_and_respects_removals() {
        let temp = tempfile::tempdir().unwrap();
        let apex = temp.path().join("apex");
        let sys = temp.path().join("system");
        let removed = temp.path().join("removed");
        for dir in [&apex, &sys, &removed] {
            fs::create_dir(dir).unwrap();
        }
        let ca = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
        fs::write(sys.join("old.0"), ca.cert.der()).unwrap();
        assert_eq!(android_roots(&apex, &sys, &removed).len(), 1);
        fs::write(apex.join("active.0"), ca.cert.pem()).unwrap();
        fs::write(apex.join("broken.0"), b"bad certificate").unwrap();
        assert_eq!(android_roots(&apex, &sys, &removed).len(), 1);
        fs::write(removed.join("active.0"), b"").unwrap();
        assert!(android_roots(&apex, &sys, &removed).is_empty());
    }
}
