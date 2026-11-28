package main

/*
#include <stdbool.h>
#include <stdint.h>
bool eh_http_post(uintptr_t entry, int64_t port, int kind, const uint8_t *data, intptr_t length);
*/
import "C"

import (
	"context"
	"crypto/tls"
	"io"
	"log"
	"net/http"
	"sync"
	"sync/atomic"
	"unsafe"
)

func init() {
	// net/http can log unsolicited peer bytes on an idle HTTP/1 socket.
	// Only the fixed error categories returned to Dart belong in app logs.
	log.SetOutput(io.Discard)
}

type client struct {
	transport *http.Transport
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

// IDs cross the FFI boundary, Go pointers never do. Looking up an ID after a
// cancellation or a late port event is harmless, including across isolates.
var handles = struct {
	sync.Mutex
	next     uintptr
	clients  map[uintptr]*client
	requests map[uintptr]*exchange
}{clients: make(map[uintptr]*client), requests: make(map[uintptr]*exchange)}

func findRequest(id C.uintptr_t) *exchange {
	handles.Lock()
	defer handles.Unlock()
	return handles.requests[uintptr(id)]
}

//export eh_http_open
func eh_http_open(setting *C.char) C.uintptr_t {
	transport, err := newTransport(C.GoString(setting))
	if err != nil {
		return 0
	}
	handles.Lock()
	defer handles.Unlock()
	handles.next++
	handles.clients[handles.next] = &client{transport: transport}
	return C.uintptr_t(handles.next)
}

//export eh_http_close
func eh_http_close(id C.uintptr_t) {
	handles.Lock()
	c := handles.clients[uintptr(id)]
	delete(handles.clients, uintptr(id))
	handles.Unlock()
	if c != nil {
		c.closed.Store(true)
		go func() { c.ready().CloseIdleConnections() }()
	}
}

//export eh_http_start
func eh_http_start(id C.uintptr_t, post C.uintptr_t, port C.int64_t, spec *C.char) C.uintptr_t {
	handles.Lock()
	c := handles.clients[uintptr(id)]
	if c == nil {
		handles.Unlock()
		return 0
	}
	r := newExchange(func(kind int, data []byte) bool {
		return bool(C.eh_http_post(post, port, C.int(kind),
			(*C.uint8_t)(unsafe.Pointer(unsafe.SliceData(data))), C.intptr_t(len(data))))
	})
	handles.next++
	key := handles.next
	handles.requests[key] = r
	handles.Unlock()

	metadata := C.GoString(spec)
	go func() {
		defer func() {
			r.cancel(context.Canceled)
			handles.Lock()
			delete(handles.requests, key)
			handles.Unlock()
			if c.closed.Load() {
				c.transport.CloseIdleConnections()
			}
		}()
		r.run(c.ready(), metadata)
	}()
	return C.uintptr_t(key)
}

//export eh_http_read
func eh_http_read(id C.uintptr_t) {
	if r := findRequest(id); r != nil {
		select {
		case r.demand <- struct{}{}:
		default:
		}
	}
}

//export eh_http_upload
func eh_http_upload(id C.uintptr_t, data *C.uint8_t, n C.int) {
	if r := findRequest(id); r != nil && n >= 0 && n <= chunkSize {
		var chunk []byte
		if n > 0 {
			chunk = C.GoBytes(unsafe.Pointer(data), n)
		}
		select {
		case r.upload <- chunk:
		default:
		}
	}
}

//export eh_http_cancel
func eh_http_cancel(id C.uintptr_t) {
	if r := findRequest(id); r != nil {
		// Some net/http cancellation paths close sockets. They run on Go's
		// scheduler, never on the thread that made the FFI call.
		go r.cancel(context.Canceled)
	}
}

func main() {}
