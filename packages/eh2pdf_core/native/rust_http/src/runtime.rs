use std::{
    io,
    sync::{Arc, LazyLock, Mutex},
    thread,
};
use tokio::{
    runtime::{Builder, Handle},
    sync::oneshot,
};

// Keep an adapter's requests, sockets and TLS driver on the same I/O thread.
// The transport, credentials and connection pool still belong to the adapter.
pub(crate) struct Reactor {
    pub(crate) handle: Handle,
    _shutdown: oneshot::Sender<()>,
}

impl Reactor {
    fn start(index: usize) -> io::Result<Self> {
        let runtime = Builder::new_current_thread().enable_all().build()?;
        let handle = runtime.handle().clone();
        let (shutdown, stop) = oneshot::channel();
        thread::Builder::new()
            .name(format!("eh2pdf-http-{index}"))
            .spawn(move || {
                let _ = runtime.block_on(stop);
            })?;
        Ok(Self {
            handle,
            _shutdown: shutdown,
        })
    }
}

struct Reactors {
    threads: Vec<Arc<Reactor>>,
    limit: usize,
}

impl Reactors {
    fn lease(&mut self) -> io::Result<Arc<Reactor>> {
        // Reuse a vacant thread before starting one. At capacity, share the
        // thread with the fewest live adapters, including draining requests.
        let least_used = self.threads.iter().min_by_key(|r| Arc::strong_count(r));
        if let Some(reactor) = least_used {
            if Arc::strong_count(reactor) == 1 || self.threads.len() >= self.limit {
                return Ok(reactor.clone());
            }
        }
        match Reactor::start(self.threads.len()) {
            Ok(reactor) => {
                let reactor = Arc::new(reactor);
                self.threads.push(reactor.clone());
                Ok(reactor)
            }
            Err(error) => least_used.cloned().ok_or(error),
        }
    }
}

pub(crate) fn for_client() -> io::Result<Arc<Reactor>> {
    static REACTORS: LazyLock<Mutex<Reactors>> = LazyLock::new(|| {
        Mutex::new(Reactors {
            threads: Vec::new(),
            limit: thread::available_parallelism().map_or(1, usize::from),
        })
    });
    crate::lock(&REACTORS).lease()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn adapters_reuse_vacant_threads_and_share_at_capacity() {
        let mut reactors = Reactors {
            threads: Vec::new(),
            limit: 2,
        };
        let first = reactors.lease().unwrap();
        let second = reactors.lease().unwrap();
        assert!(!Arc::ptr_eq(&first, &second));
        let third = reactors.lease().unwrap();
        assert!(Arc::ptr_eq(&first, &third));
        let fourth = reactors.lease().unwrap();
        assert!(Arc::ptr_eq(&second, &fourth));
        drop((first, third));
        assert!(Arc::ptr_eq(
            &reactors.lease().unwrap(),
            &reactors.threads[0]
        ));
        assert_eq!(reactors.threads.len(), 2);
    }
}
