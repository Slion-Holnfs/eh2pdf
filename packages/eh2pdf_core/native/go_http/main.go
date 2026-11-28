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
	"strings"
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
	transport      *http.Transport
	post           C.uintptr_t
	defaultHeaders map[string][]string
	closed         atomic.Bool
	init           sync.Once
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

//export eh_http_open_v2
func eh_http_open_v2(setting *C.char, post C.uintptr_t, agent *C.uint8_t, length C.intptr_t) C.uintptr_t {
	transport, err := newTransport(C.GoString(setting))
	if err != nil || agent == nil || length < 0 {
		return 0
	}
	handles.Lock()
	defer handles.Unlock()
	handles.next++
	handles.clients[handles.next] = &client{
		transport: transport,
		post:      post,
		defaultHeaders: map[string][]string{
			"User-Agent": {string(unsafe.Slice((*byte)(unsafe.Pointer(agent)), int(length)))},
		},
	}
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

//export eh_http_start_v2
func eh_http_start_v2(id C.uintptr_t, port C.int64_t, data *C.uint8_t, length C.intptr_t, flags C.uint8_t, connectUS C.int64_t, sendUS C.int64_t, readUS C.int64_t) C.uintptr_t {
	handles.Lock()
	c := handles.clients[uintptr(id)]
	if c == nil || data == nil || length <= 0 {
		handles.Unlock()
		return 0
	}
	r := newExchange(func(kind int, data []byte) bool {
		return bool(C.eh_http_post(c.post, port, C.int(kind),
			(*C.uint8_t)(unsafe.Pointer(unsafe.SliceData(data))), C.intptr_t(len(data))))
	})
	handles.next++
	key := handles.next
	handles.requests[key] = r
	handles.Unlock()

	// Dart owns the input only until this function returns. All decoded
	// strings below share this Go-owned copy for the duration of the request.
	metadata := string(unsafe.Slice((*byte)(unsafe.Pointer(data)), int(length)))
	go func() {
		defer func() {
			r.cancel(context.Canceled)
			handles.Lock()
			delete(handles.requests, key)
			handles.Unlock()
			if c.closed.Load() {
				c.ready().CloseIdleConnections()
			}
		}()
		spec, ok := decodeRequestFields(metadata, c.defaultHeaders)
		if !ok {
			r.emit(requestError, nil)
			return
		}
		spec.HasBody, spec.Persistent, spec.PreserveCase = flags&1 != 0, flags&2 != 0, flags&4 != 0
		spec.ConnectUS, spec.SendUS, spec.ReadUS = int64(connectUS), int64(sendUS), int64(readUS)
		r.runSpec(c.ready(), spec)
	}()
	return C.uintptr_t(key)
}

func decodeRequestFields(data string, defaults map[string][]string) (requestSpec, bool) {
	var spec requestSpec
	var ok bool
	spec.Method, data, ok = strings.Cut(data, "\x00")
	if !ok {
		return spec, false
	}
	spec.URL, data, ok = strings.Cut(data, "\x00")
	if !ok {
		return spec, false
	}
	if len(data) == 0 {
		spec.Headers = defaults
		return spec, true
	}
	spec.Headers = make(map[string][]string)
	haveAgent := false
	for len(data) > 0 {
		var record, name string
		record, data, ok = strings.Cut(data, "\x01")
		if !ok {
			return spec, false
		}
		name, record, ok = strings.Cut(record, "\x00")
		if !ok || len(name) == 0 {
			return spec, false
		}
		var values []string
		for len(record) > 0 {
			var value string
			value, record, ok = strings.Cut(record, "\x00")
			if !ok {
				return spec, false
			}
			values = append(values, value)
		}
		spec.Headers[name] = values
		if strings.EqualFold(name, "User-Agent") {
			haveAgent = true
		}
	}
	if !haveAgent {
		spec.Headers["User-Agent"] = defaults["User-Agent"]
	}
	return spec, true
}

//export eh_http_read
func eh_http_read(id C.uintptr_t) {
	if r := findRequest(id); r != nil {
		select {
		case r.demandQueue() <- struct{}{}:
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
		case r.uploadQueue() <- chunk:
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
