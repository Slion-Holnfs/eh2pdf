package main

/*
#include <dart_native_api.h>
#include <limits.h>
#include <stdint.h>
typedef bool (*EhDartPost)(Dart_Port, Dart_CObject *);
typedef struct { uint64_t id; } EhHttpHandle;
bool eh_http_post(EhDartPost post, int64_t port, int kind, const uint8_t *data, intptr_t length);
*/
import "C"

import (
	"context"
	"crypto/tls"
	"io"
	"log"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
)

func init() {
	// net/http can log unsolicited peer bytes on an idle HTTP/1 socket.
	// Only the fixed error categories returned to Dart belong in app logs.
	log.SetOutput(io.Discard)
}

type client struct {
	transport *http.Transport
	post      C.EhDartPost
	userAgent []string
	closed    atomic.Bool
	init      sync.Once
}

func (c *client) ready() *http.Transport {
	c.init.Do(func() {
		if pool := platformRoots(); pool != nil {
			c.transport.TLSClientConfig = &tls.Config{RootCAs: pool}
		}
	})
	return c.transport
}

// C finalizer tokens contain only registry IDs. Late operations on a finished
// exchange are harmless, including during isolate shutdown.
type registry struct {
	sync.Mutex
	next     uint64
	clients  map[uint64]*client
	requests map[uint64]*exchange
}

var handles = registry{clients: make(map[uint64]*client), requests: make(map[uint64]*exchange)}

// Keep late finalizers distinct from every subsequently issued handle.
func (h *registry) nextIDLocked() uint64 {
	if h.next == ^uint64(0) {
		return 0
	}
	h.next++
	return h.next
}

// A local cancellation closes Dart's receive port immediately. Wait only for
// a synchronous post in progress, never for network I/O. Later callbacks can
// then finish on Go threads without entering a VM that may be shutting down.
type eventPort struct {
	sync.Mutex
	post func(int, []byte) bool
}

func (p *eventPort) send(kind int, data []byte) bool {
	p.Lock()
	defer p.Unlock()
	if p.post == nil {
		return false
	}
	sent := p.post(kind, data)
	switch kind {
	case headersEvent, prefetchHeadersEvent, dataEvent, uploadEvent:
		if sent {
			return true
		}
	}
	p.post = nil
	return sent
}

func (p *eventPort) detach() {
	p.Lock()
	p.post = nil
	p.Unlock()
}

func findRequest(id C.uint64_t) *exchange {
	handles.Lock()
	defer handles.Unlock()
	return handles.requests[uint64(id)]
}

// GoStringN takes a C int, while the Dart allocation size is an intptr_t.
func validTextSize(n int64) bool { return n >= 0 && n <= C.INT_MAX }

//export eh_http_register_client
func eh_http_register_client(setting *C.char, post C.EhDartPost, agent *C.char, length C.intptr_t) C.uint64_t {
	if setting == nil || post == nil || !validTextSize(int64(length)) || (length != 0 && agent == nil) {
		return 0
	}
	transport, err := newTransport(C.GoString(setting))
	if err != nil {
		return 0
	}
	var userAgent string
	if length > 0 {
		userAgent = C.GoStringN(agent, C.int(length))
	}
	handles.Lock()
	defer handles.Unlock()
	key := handles.nextIDLocked()
	if key == 0 {
		return 0
	}
	handles.clients[key] = &client{
		transport: transport,
		post:      post,
		userAgent: []string{userAgent},
	}
	return C.uint64_t(key)
}

//export eh_http_close
func eh_http_close(id C.uint64_t) {
	handles.Lock()
	c := handles.clients[uint64(id)]
	delete(handles.clients, uint64(id))
	handles.Unlock()
	if c != nil {
		c.closed.Store(true)
		go func() { c.ready().CloseIdleConnections() }()
	}
}

//export eh_http_register_request
func eh_http_register_request(id C.uint64_t, port C.int64_t, data *C.char, length C.intptr_t, flags C.uint8_t, connectUS C.int64_t, sendUS C.int64_t, readUS C.int64_t) C.uint64_t {
	handles.Lock()
	c := handles.clients[uint64(id)]
	if c == nil || port == 0 || data == nil || length <= 0 || !validTextSize(int64(length)) {
		handles.Unlock()
		return 0
	}
	key := handles.nextIDLocked()
	if key == 0 {
		handles.Unlock()
		return 0
	}
	r := newExchange(nil)
	r.port.post = func(kind int, data []byte) bool {
		var first *C.uint8_t
		if len(data) != 0 {
			// Both element types are uint8. cgo pins the backing array for
			// this synchronous post; the VM copies its bytes before return.
			first = (*C.uint8_t)(&data[0])
		}
		return bool(C.eh_http_post(c.post, port, C.int(kind), first, C.intptr_t(len(data))))
	}
	r.emit = r.port.send
	handles.requests[key] = r
	handles.Unlock()

	// Dart owns the input only until this function returns. All decoded
	// strings below share this Go-owned copy for the duration of the request.
	metadata := C.GoStringN(data, C.int(length))
	go func() {
		defer func() {
			// A missing registry entry must also mean every post has returned.
			r.port.detach()
			r.cancel(context.Canceled)
			handles.Lock()
			delete(handles.requests, key)
			handles.Unlock()
			if c.closed.Load() {
				c.ready().CloseIdleConnections()
			}
		}()
		spec, ok := decodeRequestFields(metadata, c.userAgent)
		if !ok {
			r.emit(requestError, nil)
			return
		}
		spec.HasBody, spec.Persistent, spec.PreserveCase = flags&1 != 0, flags&2 != 0, flags&4 != 0
		spec.ConnectUS, spec.SendUS, spec.ReadUS = int64(connectUS), int64(sendUS), int64(readUS)
		r.runSpec(c.ready(), spec)
	}()
	return C.uint64_t(key)
}

func decodeRequestFields(data string, agent []string) (requestSpec, bool) {
	var spec requestSpec
	var ok bool
	spec.Method, data, ok = strings.Cut(data, "\x00")
	if !ok {
		return spec, false
	}
	spec.URL, spec.fields, ok = strings.Cut(data, "\x00")
	spec.userAgent = agent
	return spec, ok
}

//export eh_http_read_v3
func eh_http_read_v3(handle *C.EhHttpHandle) {
	if handle == nil {
		return
	}
	if r := findRequest(handle.id); r != nil {
		select {
		case r.demandQueue() <- struct{}{}:
		default:
		}
	}
}

//export eh_http_upload_v3
func eh_http_upload_v3(handle *C.EhHttpHandle, data *C.char, n C.int) {
	if handle == nil {
		return
	}
	if r := findRequest(handle.id); r != nil {
		if n < 0 || n > chunkSize || (n > 0 && data == nil) {
			go r.cancel(errInvalidBody)
			return
		}
		// A Go string owns arbitrary bytes, including NUL and non-UTF-8.
		// The empty chunk is EOF. Dart can release its buffer on return.
		var chunk string
		if n > 0 {
			chunk = C.GoStringN(data, n)
		}
		select {
		case r.uploadQueue() <- chunk:
		default:
		}
	}
}

//export eh_http_finish_post
func eh_http_finish_post(id C.uint64_t) {
	if r := findRequest(id); r != nil {
		// Dart can consume the terminal event before Dart_PostCObject has
		// finished releasing its temporary VM state on the sending thread.
		r.port.detach()
	}
}

//export eh_http_cancel_v3
func eh_http_cancel_v3(handle *C.EhHttpHandle) {
	if handle == nil {
		return
	}
	if r := findRequest(handle.id); r != nil {
		r.port.detach()
		// Some net/http cancellation paths close sockets. They run on Go's
		// scheduler, never on the thread that made the FFI call.
		go r.cancel(context.Canceled)
	}
}

func main() {}
