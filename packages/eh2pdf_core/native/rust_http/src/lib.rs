#![forbid(unsafe_code)]

mod exchange;
mod response;
mod transport;
mod wire;

use exchange::{Exchange, Timeouts};
use safer_ffi::prelude::*;
use std::collections::HashMap;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::{Arc, LazyLock, Mutex, MutexGuard};
use tokio::runtime::Runtime;
use transport::Transport;
use wire::{Event, RequestSpec};

// Only C constructs or inspects Dart_CObject. Rust keeps a typed callback per
// adapter, without reinterpreting a function pointer or owning any VM memory.
#[derive_ReprC]
#[repr(opaque)]
pub struct DartCObject {}

type VmPost = extern "C" fn(i64, *mut DartCObject) -> bool;
type PostBytes = extern "C" fn(VmPost, i64, i32, safer_ffi::slice::slice_raw<u8>) -> bool;

#[derive(Clone, Copy)]
struct Callbacks {
    post: PostBytes,
    vm: VmPost,
}

impl Callbacks {
    fn send(self, port: i64, kind: Event, bytes: &[u8]) -> bool {
        let span: c_slice::Ref<'_, u8> = bytes.into();
        (self.post)(self.vm, port, kind as i32, span.into())
    }
}

struct Client {
    transport: Transport,
    agent: Vec<u8>,
    callbacks: Callbacks,
}

#[derive(Default)]
struct Handles {
    next: u64,
    clients: HashMap<u64, Arc<Client>>,
    requests: HashMap<u64, Arc<Exchange>>,
}

impl Handles {
    fn id(&mut self) -> Option<u64> {
        self.next = self.next.checked_add(1)?;
        Some(self.next)
    }
}

static HANDLES: LazyLock<Mutex<Handles>> = LazyLock::new(Mutex::default);
static RUNTIME: LazyLock<Option<Runtime>> = LazyLock::new(|| {
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .ok()
});

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|poison| poison.into_inner())
}

fn request(id: u64) -> Option<Arc<Exchange>> {
    lock(&HANDLES).requests.get(&id).cloned()
}

#[ffi_export]
fn eh_rs_http_open(
    post: PostBytes,
    vm: VmPost,
    setting: c_slice::Ref<'_, u8>,
    agent: c_slice::Ref<'_, u8>,
) -> u64 {
    catch_unwind(AssertUnwindSafe(|| {
        RUNTIME.as_ref()?;
        let setting = std::str::from_utf8(setting.as_slice()).ok()?;
        let client = Arc::new(Client {
            transport: Transport::new(setting).ok()?,
            agent: agent.as_slice().to_vec(),
            callbacks: Callbacks { post, vm },
        });
        let mut handles = lock(&HANDLES);
        let id = handles.id()?;
        handles.clients.insert(id, client);
        Some(id)
    }))
    .ok()
    .flatten()
    .unwrap_or(0)
}

#[ffi_export]
fn eh_rs_http_start(
    client_id: u64,
    port: i64,
    data: c_slice::Ref<'_, u8>,
    flags: u8,
    connect: i64,
    send: i64,
    read: i64,
) -> u64 {
    catch_unwind(AssertUnwindSafe(|| {
        let runtime = RUNTIME.as_ref()?;
        let (id, client, exchange) = {
            let mut handles = lock(&HANDLES);
            let client = handles.clients.get(&client_id)?.clone();
            let id = handles.id()?;
            let exchange = Arc::new(Exchange::new(port, client.callbacks));
            handles.requests.insert(id, exchange.clone());
            (id, client, exchange)
        };
        // Dart releases its allocation immediately on return. All request fields
        // and credentials used on another thread must already be owned by Rust.
        let owned = data.as_slice().to_vec();
        runtime.spawn(async move {
            use futures_util::FutureExt;
            let work = async {
                let spec = RequestSpec::parse(&owned, flags, &client.agent);
                drop(owned);
                exchange.serve(&client.transport, spec?, Timeouts::new(connect, send, read)).await
            };
            let outcome = tokio::select! {
                biased;
                reason = exchange.cancelled() => Err(reason),
                result = AssertUnwindSafe(work).catch_unwind() => result.unwrap_or(Err(Event::ResponseError)),
            };
            if let Err(error) = outcome { let _ = exchange.post(exchange.stop_reason().unwrap_or(error), &[]); }
            // A missing registry entry also guarantees every synchronous VM post returned.
            exchange.detach();
            exchange.stop(Event::Cancelled);
            lock(&HANDLES).requests.remove(&id);
        });
        Some(id)
    })).ok().flatten().unwrap_or(0)
}

#[ffi_export]
fn eh_rs_http_close(id: u64) {
    let client = lock(&HANDLES).clients.remove(&id);
    if let (Some(client), Some(runtime)) = (client, RUNTIME.as_ref()) {
        runtime.spawn(async move {
            client.transport.close_idle();
        });
    }
}

#[ffi_export]
fn eh_rs_http_finish(id: u64) {
    if let Some(exchange) = request(id) {
        exchange.detach();
    }
}

#[ffi_export]
fn eh_rs_http_cancel(id: u64) {
    if let Some(exchange) = request(id) {
        exchange.detach();
        exchange.stop(Event::Cancelled);
    }
}

#[ffi_export]
fn eh_rs_http_read(id: u64) {
    if let Some(exchange) = request(id) {
        exchange.read();
    }
}

#[ffi_export]
fn eh_rs_http_upload(id: u64, bytes: c_slice::Ref<'_, u8>, valid: bool) {
    if let Some(exchange) = request(id) {
        exchange.supply(bytes.as_slice(), valid);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{mpsc, Barrier};
    use std::time::Duration;

    extern "C" fn unused_vm(_: i64, _: *mut DartCObject) -> bool {
        true
    }
    static ENTERED: LazyLock<Barrier> = LazyLock::new(|| Barrier::new(2));
    static RELEASE: LazyLock<Barrier> = LazyLock::new(|| Barrier::new(2));

    extern "C" fn paused_post(
        _: VmPost,
        _: i64,
        _: i32,
        _: safer_ffi::slice::slice_raw<u8>,
    ) -> bool {
        ENTERED.wait();
        RELEASE.wait();
        true
    }

    #[test]
    fn releasing_a_terminal_handle_waits_only_for_its_vm_post() {
        let callbacks = Callbacks {
            post: paused_post,
            vm: unused_vm,
        };
        let exchange = Arc::new(Exchange::new(1, callbacks));
        std::thread::scope(|scope| {
            let sender = exchange.clone();
            scope.spawn(move || assert_eq!(sender.post(Event::LastData, b"last"), Ok(())));
            ENTERED.wait();
            let (started, wait_start) = mpsc::channel();
            let (done, wait_done) = mpsc::channel();
            let receiver = exchange.clone();
            scope.spawn(move || {
                started.send(()).unwrap();
                receiver.detach();
                done.send(()).unwrap();
            });
            wait_start.recv().unwrap();
            assert!(wait_done.recv_timeout(Duration::from_millis(20)).is_err());
            RELEASE.wait();
            wait_done.recv_timeout(Duration::from_secs(1)).unwrap();
        });
        assert_eq!(exchange.post(Event::Upload, &[]), Err(Event::Cancelled));
        assert_eq!(exchange.stop_reason(), None);
    }
}
