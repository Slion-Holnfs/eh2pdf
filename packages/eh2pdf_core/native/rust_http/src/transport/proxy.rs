use super::Event;
use base64::{engine::general_purpose::STANDARD, Engine};
use http::HeaderValue;
use ipnet::IpNet;
use percent_encoding::percent_decode_str;
use std::net::IpAddr;
use url::{Host, Url};

pub(super) enum Proxies {
    Direct,
    Explicit(Proxy),
    Environment(Environment),
}

#[derive(Clone, PartialEq, Eq)]
pub(super) struct Proxy {
    pub scheme: String,
    pub host: String,
    pub port: u16,
    pub basic: Option<HeaderValue>,
    pub login: Option<(Vec<u8>, Vec<u8>)>,
}

impl Proxy {
    fn parse(value: &str) -> Option<Self> {
        let url = Url::parse(value).ok()?;
        let scheme = url.scheme().to_owned();
        let fallback = match scheme.as_str() {
            "http" => 80,
            "https" => 443,
            "socks5" | "socks5h" => 1080,
            _ => return None,
        };
        let host = hostname(&url)?.to_owned();
        let port = url.port().unwrap_or(fallback);
        let mut basic = None;
        let mut login = None;
        if !url.username().is_empty() || url.password().is_some() {
            let user = percent_decode_str(url.username()).collect::<Vec<_>>();
            let pass = percent_decode_str(url.password().unwrap_or_default()).collect::<Vec<_>>();
            if matches!(scheme.as_str(), "http" | "https") {
                let mut credentials = user;
                credentials.push(b':');
                credentials.extend(pass);
                let mut value =
                    HeaderValue::from_str(&format!("Basic {}", STANDARD.encode(credentials)))
                        .ok()?;
                value.set_sensitive(true);
                basic = Some(value);
            } else if !user.is_empty() {
                login = Some((user, pass));
            }
        }
        Some(Self {
            scheme,
            host,
            port,
            basic,
            login,
        })
    }

    pub fn is_http(&self) -> bool {
        matches!(self.scheme.as_str(), "http" | "https")
    }
}

// url::Url includes brackets in host_str() for IPv6. DNS and TLS take
// an unbracketed host; HTTP authorities add them again.
pub(super) fn hostname(url: &Url) -> Option<&str> {
    Some(
        url.host_str()?
            .trim_start_matches('[')
            .trim_end_matches(']'),
    )
}

impl Proxies {
    pub fn new(setting: &str) -> Result<Self, Event> {
        match setting {
            "" => Ok(Self::Direct),
            "@environment" => Ok(Self::Environment(Environment::load())),
            _ => Proxy::parse(setting)
                .map(Self::Explicit)
                .ok_or(Event::RequestError),
        }
    }

    pub fn for_url(&self, url: &Url) -> Result<Option<&Proxy>, Event> {
        match self {
            Self::Direct => Ok(None),
            Self::Explicit(proxy) => Ok(Some(proxy)),
            Self::Environment(env) => env.for_url(url),
        }
    }
}

pub(super) struct Environment {
    http: Option<Result<Proxy, Event>>,
    https: Option<Result<Proxy, Event>>,
    no_proxy: Vec<Exclusion>,
    cgi: bool,
}

fn env_var(upper: &str, lower: &str) -> String {
    [upper, lower]
        .into_iter()
        .filter_map(|key| std::env::var(key).ok())
        .find(|v| !v.is_empty())
        .unwrap_or_default()
}

impl Environment {
    fn load() -> Self {
        Self::new(
            &env_var("HTTP_PROXY", "http_proxy"),
            &env_var("HTTPS_PROXY", "https_proxy"),
            &env_var("NO_PROXY", "no_proxy"),
            !std::env::var_os("REQUEST_METHOD")
                .unwrap_or_default()
                .is_empty(),
        )
    }

    fn new(http: &str, https: &str, bypass: &str, cgi: bool) -> Self {
        fn from_env(s: &str) -> Option<Result<Proxy, Event>> {
            if s.is_empty() {
                return None;
            }
            let parsed = if s.contains("://") {
                Proxy::parse(s)
            } else {
                Proxy::parse(&format!("http://{s}"))
            };
            // A selected but unusable proxy must not silently send account
            // traffic over a direct connection.
            Some(parsed.ok_or(Event::ConnectError))
        }
        Self {
            http: from_env(http),
            https: from_env(https),
            cgi,
            no_proxy: bypass.split(',').filter_map(Exclusion::parse).collect(),
        }
    }

    fn for_url(&self, url: &Url) -> Result<Option<&Proxy>, Event> {
        let proxy = if url.scheme() == "http" {
            if self.cgi && self.http.is_some() {
                // A CGI request header can become HTTP_PROXY in the environment.
                return Err(Event::ConnectError);
            }
            self.http.as_ref()
        } else {
            self.https.as_ref()
        };
        let Some(proxy) = proxy else { return Ok(None) };
        let host = hostname(url).ok_or(Event::RequestError)?;
        let ip = host.parse::<IpAddr>().ok();
        if host == "localhost"
            || ip.is_some_and(|ip| ip.to_canonical().is_loopback())
            || self
                .no_proxy
                .iter()
                .any(|rule| rule.matches(host, ip, url.port_or_known_default()))
        {
            return Ok(None);
        }
        proxy.as_ref().map(Some).map_err(|e| *e)
    }
}

enum Exclusion {
    All,
    Subnet(IpNet),
    Ip(IpAddr, Option<u16>),
    Domain {
        host: String,
        port: Option<u16>,
        subdomains_only: bool,
    },
}

impl Exclusion {
    fn parse(raw: &str) -> Option<Self> {
        let rule = raw.trim();
        if rule == "*" {
            return Some(Self::All);
        }
        if let Ok(net) = rule.parse() {
            return Some(Self::Subnet(net));
        }
        if let Ok(ip) = rule.parse() {
            return Some(Self::Ip(ip, None));
        }
        // An invalid port must never widen a bypass rule to every port.
        let (host, suffix) = if let Some(ip) = rule.strip_prefix('[') {
            let (ip, suffix) = ip.split_once(']')?;
            (ip, Some(suffix.strip_prefix(':')?))
        } else {
            rule.split_once(':')
                .map_or((rule, None), |(h, p)| (h, Some(p)))
        };
        let port = match suffix {
            None | Some("") => None,
            Some(raw) => {
                let port = raw.parse::<u16>().ok()?;
                if raw != port.to_string() {
                    return None;
                }
                Some(port)
            }
        };
        if let Ok(ip) = host.parse() {
            return Some(Self::Ip(ip, port));
        }
        let host = if host.starts_with("*.") {
            &host[1..]
        } else {
            host
        };
        let subdomains_only = host.starts_with('.');
        let host = host.strip_prefix('.').unwrap_or(host);
        let Host::Domain(host) = Host::parse(host).ok()? else {
            return None;
        };
        Some(Self::Domain {
            host,
            port,
            subdomains_only,
        })
    }

    fn matches(&self, host: &str, ip: Option<IpAddr>, target_port: Option<u16>) -> bool {
        match self {
            Self::All => true,
            Self::Subnet(net) => {
                ip.is_some_and(|ip| net.contains(&ip) || net.contains(&ip.to_canonical()))
            }
            Self::Ip(rule, port) => {
                ip.is_some_and(|ip| ip.to_canonical() == rule.to_canonical())
                    && (port.is_none() || *port == target_port)
            }
            Self::Domain {
                host: rule,
                port,
                subdomains_only,
            } => {
                (port.is_none() || *port == target_port)
                    && ((!subdomains_only && host == rule)
                        || host
                            .strip_suffix(rule.as_str())
                            .is_some_and(|prefix| prefix.ends_with('.')))
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn invalid_proxy_and_port_exclusions_never_fall_back_to_direct() {
        let env = Environment::new(
            "ftp://wrong.example",
            "",
            "example.test:bad,other.test:99999",
            false,
        );
        for url in [
            "http://example.test",
            "http://other.test",
            "http://unknown.test",
        ] {
            assert!(matches!(
                env.for_url(&Url::parse(url).unwrap()),
                Err(Event::ConnectError)
            ));
        }
        assert!(env
            .for_url(&Url::parse("http://localhost").unwrap())
            .unwrap()
            .is_none());
    }

    #[test]
    fn environment_exclusions_and_forward_credentials() {
        let env = Environment::new(
            "u:p%40ss@forward:321",
            "https://secure",
            ".example.test,*.wild.test,foo.test:81,10.0.0.0/8,[2001:db8::1]:80",
            false,
        );
        for url in [
            "http://sub.example.test",
            "http://sub.wild.test",
            "http://foo.test:81",
            "http://10.2.3.4",
            "http://[2001:db8::1]",
            "http://[::1]",
            "http://[::ffff:127.0.0.1]",
            "http://localhost",
        ] {
            assert!(
                env.for_url(&Url::parse(url).unwrap()).unwrap().is_none(),
                "{url}"
            );
        }
        for url in [
            "http://example.test",
            "http://wild.test",
            "http://badexample.test",
            "http://foo.test",
            "http://[2001:db8::1]:81",
        ] {
            let p = env.for_url(&Url::parse(url).unwrap()).unwrap().unwrap();
            assert_eq!(p.host, "forward");
            assert_eq!(p.basic.as_ref().unwrap(), "Basic dTpwQHNz");
        }
        let env = Environment::new("forward:8080", "secure:8443", "*", true);
        assert!(matches!(
            env.for_url(&Url::parse("http://host.test").unwrap()),
            Err(Event::ConnectError)
        ));
        assert!(env
            .for_url(&Url::parse("https://host.test").unwrap())
            .unwrap()
            .is_none());
    }
}
