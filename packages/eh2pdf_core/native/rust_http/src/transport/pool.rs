use super::{spelling::Spellings, RequestBody};
use http::HeaderValue;
use hyper::client::conn::{http1, http2};
use std::{
    collections::{HashMap, VecDeque},
    sync::{Arc, Mutex, Weak},
    time::Duration,
};
use tokio::{task::AbortHandle, time::Instant};

const IDLE: Duration = Duration::from_secs(30);
const MAX_IDLE: usize = 96;
const PER_ORIGIN: usize = 16;

#[derive(Clone, PartialEq, Eq, Hash)]
pub(super) struct Route {
    pub scheme: String,
    pub authority: String,
    // Separate proxy-authenticated connections for this adapter and origin.
    pub proxy_auth: Option<HeaderValue>,
}

pub(super) struct Driver(pub AbortHandle);

impl Drop for Driver {
    fn drop(&mut self) {
        self.0.abort();
    }
}

pub(super) struct H1 {
    pub reused: bool,
    pub sender: http1::SendRequest<RequestBody>,
    pub spellings: Spellings,
    pub writes: super::flush::Writes,
    pub _driver: Driver,
}

#[derive(Clone)]
pub(super) struct H2 {
    pub sender: http2::SendRequest<RequestBody>,
    pub _driver: Arc<Driver>,
}

pub(super) enum Channel {
    One(H1),
    Two(H2),
}

impl Channel {
    fn active_h2(&self) -> bool {
        matches!(self, Self::Two(h2) if Arc::strong_count(&h2._driver) > 1)
    }

    fn is_closed(&self) -> bool {
        match self {
            Self::One(c) => c.sender.is_closed(),
            Self::Two(c) => c.sender.is_closed(),
        }
    }

    pub async fn ready(&mut self) -> Result<(), hyper::Error> {
        match self {
            Self::One(c) => c.sender.ready().await,
            Self::Two(c) => c.sender.ready().await,
        }
    }
}

struct Entry {
    route: Arc<Route>,
    channel: Channel,
    expires: Instant,
}

#[derive(Default)]
struct Idle {
    entries: VecDeque<Entry>,
    http1: VecDeque<(Arc<Route>, Instant)>,
    negotiating: HashMap<Arc<Route>, Weak<tokio::sync::Mutex<()>>>,
    closed: bool,
    reaping: bool,
}

#[derive(Default)]
pub(super) struct Pool(Mutex<Idle>);

impl Pool {
    // First HTTPS use shares one ALPN negotiation. A known H1 peer can open
    // parallel sockets immediately; an H2 peer can serve every waiting stream.
    pub fn gate(&self, route: &Arc<Route>) -> Option<Arc<tokio::sync::Mutex<()>>> {
        let mut idle = self.0.lock().unwrap();
        let now = Instant::now();
        idle.http1.retain(|(_, until)| *until > now);
        if idle.http1.iter().any(|(r, _)| r == route) {
            return None;
        }
        if let Some(existing) = idle.negotiating.get(route).and_then(Weak::upgrade) {
            return Some(existing);
        }
        idle.negotiating.retain(|_, gate| gate.strong_count() != 0);
        let gate = Arc::new(tokio::sync::Mutex::new(()));
        idle.negotiating
            .insert(route.clone(), Arc::downgrade(&gate));
        Some(gate)
    }

    pub fn known_http1(&self, route: &Route) -> bool {
        let idle = self.0.lock().unwrap();
        idle.http1
            .iter()
            .any(|(r, until)| r.as_ref() == route && *until > Instant::now())
    }

    pub fn record_http1(&self, route: Arc<Route>) {
        let mut idle = self.0.lock().unwrap();
        idle.http1.retain(|(r, _)| r != &route);
        if idle.http1.len() >= MAX_IDLE {
            idle.http1.pop_front();
        }
        idle.http1.push_back((route, Instant::now() + IDLE));
    }

    pub fn take(&self, route: &Route, http1_only: bool) -> Option<Channel> {
        let mut idle = self.0.lock().unwrap();
        while let Some(index) = idle.entries.iter().rposition(|e| {
            e.route.as_ref() == route && (!http1_only || matches!(e.channel, Channel::One(_)))
        }) {
            let mut entry = idle.entries.remove(index)?;
            if entry.channel.is_closed()
                || (entry.expires <= Instant::now() && !entry.channel.active_h2())
            {
                continue;
            }
            if let Channel::Two(ref h2) = entry.channel {
                let shared = h2.clone();
                entry.expires = Instant::now() + IDLE;
                idle.entries.push_back(entry);
                return Some(Channel::Two(shared));
            }
            return Some(entry.channel);
        }
        None
    }

    pub fn put(self: &Arc<Self>, route: Arc<Route>, channel: Channel) {
        let mut idle = self.0.lock().unwrap();
        if idle.closed || channel.is_closed() {
            return;
        }
        if idle.entries.iter().filter(|e| e.route == route).count() >= PER_ORIGIN {
            return;
        }
        if idle.entries.len() >= MAX_IDLE {
            idle.entries.pop_front();
        }
        idle.entries.push_back(Entry {
            route,
            channel,
            expires: Instant::now() + IDLE,
        });
        if !idle.reaping {
            idle.reaping = true;
            tokio::spawn(Self::reap(Arc::downgrade(self)));
        }
    }

    async fn reap(pool: Weak<Self>) {
        loop {
            let next = {
                let Some(pool) = pool.upgrade() else { return };
                let mut idle = pool.0.lock().unwrap();
                let now = Instant::now();
                while idle.entries.front().is_some_and(|e| e.expires <= now) {
                    let mut expired = idle.entries.pop_front().unwrap();
                    if expired.channel.active_h2() && !expired.channel.is_closed() {
                        expired.expires = now + IDLE;
                        idle.entries.push_back(expired);
                    }
                }
                match idle.entries.front() {
                    Some(e) => e.expires,
                    None => {
                        idle.reaping = false;
                        return;
                    }
                }
            };
            tokio::time::sleep_until(next).await;
        }
    }

    pub fn close(&self) {
        let mut idle = self.0.lock().unwrap();
        idle.closed = true;
        idle.entries.clear();
        idle.http1.clear();
        idle.negotiating.clear();
    }
}
