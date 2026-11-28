#![forbid(unsafe_code)]

mod exchange;
mod response;
mod transport;
mod wire;

use exchange::{Exchange, Timeouts};
use safer_ffi::prelude::*;
use std::collections::{hash_map::Entry, HashMap};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, LazyLock, Mutex, MutexGuard};
use tokio::runtime::Runtime;
use transport::Transport;
use wire::Event;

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
    clients: HashMap<usize, Arc<Client>>,
    requests: HashMap<usize, Arc<Exchange>>,
    // Only the owning Dart isolate writes a prepared buffer. A backend worker
    // receives ownership after the isolate returns to open/start/upload.
    inputs: HashMap<usize, Vec<u8>>,
}

static LAST_ID: AtomicUsize = AtomicUsize::new(0);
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

fn request(id: usize) -> Option<Arc<Exchange>> {
    lock(&HANDLES).requests.get(&id).cloned()
}

#[ffi_export]
fn eh_rs_http_reserve() -> usize {
    // A reserved ID owns no memory and can be abandoned before attachment.
    // Never recycle it: a delayed VM finalizer must not affect another request.
    LAST_ID
        .try_update(Ordering::Relaxed, Ordering::Relaxed, |id| id.checked_add(1))
        .map_or(0, |previous| previous + 1)
}

#[ffi_export]
fn eh_rs_http_buffer(id: usize, length: usize, upload: bool) -> *mut u8 {
    if id == 0 || length > i32::MAX as usize || (upload && length > exchange::CHUNK) {
        return std::ptr::null_mut();
    }
    let mut handles = lock(&HANDLES);
    if upload != handles.requests.contains_key(&id) || handles.clients.contains_key(&id) {
        return std::ptr::null_mut();
    }
    let Entry::Vacant(slot) = handles.inputs.entry(id) else {
        return std::ptr::null_mut();
    };
    let mut data = Vec::new();
    if data.try_reserve_exact(length).is_err() {
        return std::ptr::null_mut();
    }
    data.resize(length, 0);
    // Moving the Vec into the registry preserves its allocation. It stays
    // there until this isolate submits the buffer or its finalizer runs.
    let ptr = data.as_mut_ptr();
    slot.insert(data);
    ptr
}

#[ffi_export]
fn eh_rs_http_open(id: usize, post: PostBytes, vm: VmPost, setting_length: usize) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        let input = lock(&HANDLES).inputs.remove(&id)?;
        let (setting, agent) = input.split_at_checked(setting_length)?;
        let setting = std::str::from_utf8(setting).ok()?;
        RUNTIME.as_ref()?;
        let client = Arc::new(Client {
            transport: Transport::new(setting).ok()?,
            agent: agent.to_vec(),
            callbacks: Callbacks { post, vm },
        });
        match lock(&HANDLES).clients.entry(id) {
            Entry::Vacant(slot) => {
                slot.insert(client);
                Some(())
            }
            Entry::Occupied(_) => None,
        }
    }))
    .ok()
    .flatten()
    .is_some()
}

#[ffi_export]
fn eh_rs_http_start(
    id: usize,
    client_id: usize,
    port: i64,
    flags: u8,
    connect: i64,
    send: i64,
    read: i64,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        let runtime = RUNTIME.as_ref()?;
        let (client, exchange, owned) = {
            let mut handles = lock(&HANDLES);
            let owned = handles.inputs.remove(&id)?;
            let client = handles.clients.get(&client_id)?.clone();
            let Entry::Vacant(slot) = handles.requests.entry(id) else { return None; };
            let exchange = Arc::new(Exchange::new(port, client.callbacks));
            slot.insert(exchange.clone());
            (client, exchange, owned)
        };
        runtime.spawn(async move {
            use futures_util::FutureExt;
            let work = exchange.serve(&client, owned, flags, Timeouts::new(connect, send, read));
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
        Some(())
    })).ok().flatten().is_some()
}

#[ffi_export]
fn eh_rs_http_close(id: usize) {
    let client = {
        let mut handles = lock(&HANDLES);
        handles.inputs.remove(&id);
        handles.clients.remove(&id)
    };
    if let (Some(client), Some(runtime)) = (client, RUNTIME.as_ref()) {
        runtime.spawn(async move {
            client.transport.close_idle();
        });
    }
}

#[ffi_export]
fn eh_rs_http_finish(id: usize) {
    if let Some(exchange) = release_input(id) {
        exchange.detach();
    }
}

fn release_input(id: usize) -> Option<Arc<Exchange>> {
    let mut handles = lock(&HANDLES);
    handles.inputs.remove(&id);
    handles.requests.get(&id).cloned()
}

#[ffi_export]
fn eh_rs_http_cancel(id: usize) {
    if let Some(exchange) = release_input(id) {
        exchange.detach();
        exchange.stop(Event::Cancelled);
    }
}

#[ffi_export]
fn eh_rs_http_read(id: usize) {
    if let Some(exchange) = request(id) {
        exchange.read();
    }
}

#[ffi_export]
fn eh_rs_http_upload(id: usize, length: usize) {
    let (exchange, data) = {
        let mut handles = lock(&HANDLES);
        (
            handles.requests.get(&id).cloned(),
            handles.inputs.remove(&id).unwrap_or_default(),
        )
    };
    if let Some(exchange) = exchange {
        let valid = length == data.len();
        exchange.supply(data, valid);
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

    #[test]
    fn reservations_own_nothing_and_finalizers_discard_unsubmitted_inputs() {
        let client = eh_rs_http_reserve();
        let request = eh_rs_http_reserve();
        assert_ne!(client, 0);
        assert_ne!(client, request);
        assert!(!lock(&HANDLES).clients.contains_key(&client));
        assert!(!lock(&HANDLES).requests.contains_key(&request));
        assert!(!lock(&HANDLES).inputs.contains_key(&client));
        assert!(!lock(&HANDLES).inputs.contains_key(&request));
        assert!(eh_rs_http_buffer(request, exchange::CHUNK + 1, true).is_null());
        assert!(!eh_rs_http_buffer(client, 8, false).is_null());
        assert!(!eh_rs_http_buffer(request, 64 * 1024, false).is_null());
        assert!(eh_rs_http_buffer(request, 8, false).is_null());
        eh_rs_http_close(client);
        eh_rs_http_cancel(request);
        assert!(!lock(&HANDLES).inputs.contains_key(&client));
        assert!(!lock(&HANDLES).inputs.contains_key(&request));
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
