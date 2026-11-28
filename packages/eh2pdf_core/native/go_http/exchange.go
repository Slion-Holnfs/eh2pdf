package main

import (
	"bufio"
	"compress/gzip"
	"context"
	"crypto/tls"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptrace"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

// These integers are the private event protocol used by go_http.dart.
const (
	headersEvent = iota + 1
	dataEvent
	uploadEvent
	doneEvent
	cancelEvent
	connectTimeout
	sendTimeout
	receiveTimeout
	certificateError
	earlyTLSError
	tlsError
	connectError
	responseError
	requestError
	prefetchHeadersEvent
	completeSmallEvent
	lastDataEvent
	dnsError
	refusedError
	unreachableError
	resetError
)

const (
	chunkSize       = 64 * 1024
	smallPacketSize = 4096
)

var buffers = sync.Pool{New: func() any { return new([chunkSize]byte) }}

var errInvalidBody = errors.New("content length mismatch")

type requestSpec struct {
	Method, URL               string
	fields                    string
	userAgent                 []string
	HasBody, Persistent       bool
	PreserveCase              bool
	ConnectUS, SendUS, ReadUS int64
}

type exchange struct {
	ctx                    context.Context
	cancel                 context.CancelCauseFunc
	emit                   func(int, []byte) bool
	port                   eventPort
	demand                 chan struct{}
	upload                 chan string
	gotConn                chan struct{}
	initDemand, initUpload sync.Once
	timer                  phaseTimer
}

func newExchange(emit func(int, []byte) bool) *exchange {
	ctx, cancel := context.WithCancelCause(context.Background())
	return &exchange{ctx: ctx, cancel: cancel, emit: emit, timer: phaseTimer{cancel: cancel}}
}

func (r *exchange) demandQueue() chan struct{} {
	r.initDemand.Do(func() { r.demand = make(chan struct{}, 1) })
	return r.demand
}

func (r *exchange) uploadQueue() chan string {
	r.initUpload.Do(func() { r.upload = make(chan string, 1) })
	return r.upload
}

type timeoutCause int

func (timeoutCause) Error() string { return "request timed out" }

// httptrace callbacks can race each other and may still arrive after
// RoundTrip returns (e.g. an early response during a streamed upload).
type phaseTimer struct {
	sync.Mutex
	phase    int
	timer    *time.Timer
	deadline time.Time
	cancel   context.CancelCauseFunc
}

func (t *phaseTimer) advance(phase int, micros int64) {
	t.Lock()
	defer t.Unlock()
	if phase <= t.phase {
		return
	}
	t.phase = phase
	t.set(time.Duration(micros) * time.Microsecond)
}

// Response-body demand can pause between reads for an arbitrary duration.
// Reuse the request timer and arm it only while a body read is outstanding.
func (t *phaseTimer) reading(timeout time.Duration) {
	t.Lock()
	defer t.Unlock()
	t.set(timeout)
}

func (t *phaseTimer) set(timeout time.Duration) {
	if timeout <= 0 {
		t.deadline = time.Time{}
		if t.timer != nil {
			t.timer.Stop()
		}
		return
	}
	t.deadline = time.Now().Add(timeout)
	if t.timer == nil {
		t.timer = time.AfterFunc(timeout, t.expire)
	} else {
		t.timer.Reset(timeout)
	}
}

func (t *phaseTimer) expire() {
	t.Lock()
	defer t.Unlock()
	// A callback from the preceding phase may already be waiting for this
	// lock when Reset schedules the new deadline.
	if !t.deadline.IsZero() && !time.Now().Before(t.deadline) {
		// Body reads follow the header phases and use the same receive error.
		t.cancel(timeoutCause(min(t.phase, receiveTimeout)))
	}
}

type uploadBody struct {
	r       *exchange
	closed  chan struct{}
	once    sync.Once
	current string
	eof     bool
}

func (b *uploadBody) Close() error {
	b.once.Do(func() { close(b.closed) })
	return nil
}

func (b *uploadBody) Read(dst []byte) (int, error) {
	if len(dst) == 0 {
		return 0, nil
	}
	if len(b.current) == 0 && !b.eof {
		select {
		case <-b.closed:
			return 0, io.ErrClosedPipe
		case <-b.r.ctx.Done():
			return 0, context.Cause(b.r.ctx)
		case <-b.r.gotConn:
		}
		if !b.r.emit(uploadEvent, nil) {
			b.r.cancel(context.Canceled)
			return 0, context.Canceled
		}
		select {
		case <-b.closed:
			return 0, io.ErrClosedPipe
		case <-b.r.ctx.Done():
			return 0, context.Cause(b.r.ctx)
		case b.current = <-b.r.uploadQueue():
			b.eof = len(b.current) == 0
		}
	}
	if b.eof {
		return 0, io.EOF
	}
	n := copy(dst, b.current)
	b.current = b.current[n:]
	return n, nil
}

var gzipEncoding = []string{"gzip"}

var requestHeaders sync.Pool

func closeResponse(resp *http.Response, headers http.Header, hasUpload bool) {
	// RoundTrip may read request fields until the response body closes. An
	// early response to an upload can also leave a body writer running.
	if err := resp.Body.Close(); err != nil || hasUpload || len(headers) > 32 {
		return
	}
	// Drop all pointers to URLs, credentials and header values before reuse.
	clear(headers)
	requestHeaders.Put(headers)
}

// Populate the request's own map directly from the immutable wire record.
// Repeated fields retain wire order, including values with no text.
func (s *requestSpec) readHeaders(headers http.Header) bool {
	data := s.fields
	for len(data) > 0 {
		record, rest, ok := strings.Cut(data, "\x01")
		if !ok {
			return false
		}
		data = rest
		name, record, ok := strings.Cut(record, "\x00")
		if !ok || name == "" {
			return false
		}
		key := http.CanonicalHeaderKey(name)
		if s.PreserveCase {
			// net/http accesses these fields using their canonical keys.
			// Other names may keep the caller's HTTP/1 wire spelling.
			switch key {
			case "Host", "Content-Length", "User-Agent", "Transfer-Encoding",
				"Trailer", "Expect", "Connection", "Upgrade", "Accept-Encoding",
				"Range", "Proxy-Authorization", "Authorization", "Idempotency-Key", "X-Idempotency-Key":
			default:
				key = name
			}
		}
		values := headers[key]
		for len(record) > 0 {
			var value string
			value, record, ok = strings.Cut(record, "\x00")
			if !ok {
				return false
			}
			values = append(values, value)
		}
		headers[key] = values
	}
	if _, supplied := headers["User-Agent"]; !supplied && s.userAgent != nil {
		headers["User-Agent"] = s.userAgent
	}
	if _, supplied := headers["Accept-Encoding"]; !supplied {
		headers["Accept-Encoding"] = gzipEncoding
	}
	return true
}

func (r *exchange) request(spec requestSpec) (*http.Request, error) {
	var body io.Reader
	if spec.HasBody {
		r.gotConn = make(chan struct{})
		body = &uploadBody{r: r, closed: make(chan struct{})}
	}
	ctx := context.WithValue(r.ctx, dialContextKey{}, r.ctx)
	req, err := http.NewRequestWithContext(ctx, spec.Method, spec.URL, body)
	if err != nil {
		return nil, err
	}
	if req.URL.Hostname() == "" || (req.URL.Scheme != "http" && req.URL.Scheme != "https") {
		return nil, errors.New("invalid HTTP URL")
	}
	if !spec.HasBody {
		if headers, ok := requestHeaders.Get().(http.Header); ok {
			req.Header = headers
		}
	}
	req.Close = !spec.Persistent
	if !spec.readHeaders(req.Header) {
		return nil, errors.New("invalid HTTP fields")
	}
	if host := req.Header.Get("Host"); host != "" {
		req.Host = host
		req.Header.Del("Host")
	}
	if lengths := req.Header.Values("Content-Length"); len(lengths) > 0 {
		length, err := strconv.ParseInt(lengths[0], 10, 64)
		if err != nil || length < 0 || len(lengths) != 1 || (body == nil && length != 0) {
			return nil, errors.New("invalid content length")
		}
		req.ContentLength = length
		req.Header.Del("Content-Length")
		if length == 0 {
			req.Body = http.NoBody
		}
	} else if body != nil {
		req.ContentLength = -1
	}
	if user := req.URL.User; user != nil && req.Header.Get("Authorization") == "" {
		password, _ := user.Password()
		req.SetBasicAuth(user.Username(), password)
	}
	return req, nil
}

func (r *exchange) runSpec(tr *http.Transport, spec requestSpec) {
	req, err := r.request(spec)
	if err != nil {
		r.emit(requestError, nil)
		return
	}
	// Proxy credentials belong to the proxy, including during HTTPS CONNECT.
	if auth := req.Header.Get("Proxy-Authorization"); auth != "" {
		var httpProxy bool
		if tr.Proxy != nil {
			p, _ := tr.Proxy(req)
			httpProxy = p != nil && (p.Scheme == "http" || p.Scheme == "https")
		}
		if !httpProxy || req.URL.Scheme == "https" {
			req.Header.Del("Proxy-Authorization")
		}
		if httpProxy && req.URL.Scheme == "https" {
			req = req.WithContext(context.WithValue(req.Context(), proxyHeaderKey{}, auth))
		}
	}
	type traceState struct {
		got                   sync.Once
		connecting, connected atomic.Bool
		handshake             atomic.Int32
		conn                  atomic.Pointer[pendingConn]
	}
	state := &traceState{}
	timer := &r.timer
	timer.advance(connectTimeout, spec.ConnectUS)
	hasBody, zeroBody := spec.HasBody, req.Body == http.NoBody
	sendUS, readUS := spec.SendUS, spec.ReadUS
	trace := &httptrace.ClientTrace{
		GetConn: func(string) { state.connecting.Store(true) },
		// Body.Read may still be returning its final EOF while net/http
		// starts peeking for the *next* response on this idle connection.
		PutIdleConn: func(error) {
			if c := state.conn.Load(); c != nil {
				if h := c.beforeRead.Load(); h != nil && h.r == r {
					c.beforeRead.CompareAndSwap(h, nil)
				}
			}
		},
		GotConn: func(info httptrace.GotConnInfo) {
			state.conn.Store(releaseDial(info.Conn))
			state.connected.Store(true)
			if !hasBody {
				timer.advance(receiveTimeout, readUS)
				return
			}
			timer.advance(sendTimeout, sendUS)
			state.got.Do(func() {
				close(r.gotConn)
				// A non-nil net/http Body with length zero means unknown
				// length. Check the stream here so an explicit zero stays
				// zero on the wire and a failed dial still consumes nothing.
				if zeroBody {
					body := &uploadBody{r: r, closed: make(chan struct{})}
					if n, err := body.Read(make([]byte, 1)); n != 0 || err != io.EOF {
						r.cancel(errInvalidBody)
					}
				}
			})
		},
		TLSHandshakeDone: func(_ tls.ConnectionState, err error) {
			if err == nil {
				return
			}
			kind := tlsError
			if errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) || errors.Is(err, syscall.ECONNRESET) {
				kind = earlyTLSError
			}
			state.handshake.Store(int32(kind))
		},
	}
	if hasBody {
		trace.WroteRequest = func(info httptrace.WroteRequestInfo) {
			if info.Err == nil {
				timer.advance(receiveTimeout, readUS)
			}
		}
	}
	// The request is owned by this exchange until RoundTrip begins.
	*req = *req.WithContext(httptrace.WithClientTrace(req.Context(), trace))
	resp, err := tr.RoundTrip(req)
	timer.advance(receiveTimeout+1, 0)
	if err != nil {
		var cert *tls.CertificateVerificationError
		kind := responseError
		switch {
		case errors.As(err, &cert):
			kind = certificateError
		case !state.connected.Load() && state.handshake.Load() != 0:
			kind = int(state.handshake.Load())
		case !state.connected.Load() && state.connecting.Load():
			kind = connectionFailure(err)
		case !state.connecting.Load():
			kind = requestError
		}
		r.failed(kind)
		return
	}
	defer closeResponse(resp, req.Header, spec.HasBody)
	timeout := time.Duration(spec.ReadUS) * time.Microsecond
	if resp.ContentLength > 0 && resp.ContentLength <= 8192 && resp.Body != http.NoBody &&
		req.Method != "HEAD" && resp.StatusCode != 304 && resp.Header.Get("Content-Encoding") == "" {
		r.readSmall(resp, timeout, state.conn.Load())
		return
	}
	if !r.emit(headersEvent, appendResponseMetadata(nil, resp, 0)) {
		return
	}
	if resp.Body == http.NoBody || req.Method == "HEAD" || resp.StatusCode == 204 || resp.StatusCode == 304 {
		r.emit(doneEvent, nil)
		return
	}
	r.readBody(resp, timeout, nil)
}

func connectionFailure(err error) int {
	var dns *net.DNSError
	switch {
	case errors.As(err, &dns):
		return dnsError
	case errors.Is(err, syscall.ECONNREFUSED):
		return refusedError
	case errors.Is(err, syscall.ENETUNREACH), errors.Is(err, syscall.EHOSTUNREACH):
		return unreachableError
	case errors.Is(err, syscall.ECONNRESET):
		return resetError
	default:
		return connectError
	}
}

type smallHeaders struct {
	once       sync.Once
	r          *exchange
	head       []byte
	timeout    time.Duration
	timerArmed bool
	sent       bool
}

func (h *smallHeaders) publish() {
	h.once.Do(func() {
		if h.timeout > 0 {
			// RoundTrip has stopped the header deadline. Reuse this request's
			// timer for the first blocking read as for later body reads.
			h.r.timer.reading(h.timeout)
			h.timerArmed = true
		}
		h.sent = h.r.emit(prefetchHeadersEvent, h.head)
		if !h.sent {
			h.r.cancel(context.Canceled)
		}
	})
}

// Most small HTTP responses fit with their metadata in one 4 KiB packet.
// The native port sender copies it synchronously. Larger headers get a
// request-local allocation and never enlarge the shared pool.
var smallPackets = sync.Pool{New: func() any { return new([smallPacketSize]byte) }}

// HTTP/1 owns its connection until the body ends. If the body already sits
// in net/http's input buffer, the entire response needs one port message.
// Otherwise publish headers just before net/http reads the socket. HTTP/2
// multiplexes the socket and must deliver headers independently of its read.
func (r *exchange) readSmall(resp *http.Response, timeout time.Duration, conn *pendingConn) {
	buffer := smallPackets.Get().(*[smallPacketSize]byte)
	defer smallPackets.Put(buffer)
	bodySize := int(resp.ContentLength)
	message := appendResponseMetadata(buffer[:4], resp, bodySize)
	head := message[4:]
	prefix := len(message)
	// Replacing a malformed UTF-8 byte can enlarge the encoded metadata.
	message = slices.Grow(message, bodySize)[:prefix+bodySize]
	h := &smallHeaders{r: r, head: head, timeout: timeout}
	if conn != nil && resp.ProtoMajor == 1 {
		conn.beforeRead.Store(h)
		defer conn.beforeRead.CompareAndSwap(h, nil)
	} else {
		go h.publish()
	}
	data := message[prefix:]
	var n int
	var err error
	for n == 0 && err == nil {
		n, err = resp.Body.Read(data)
	}
	if n != 0 && err == io.EOF && r.ctx.Err() == nil {
		h.once.Do(func() {
			binary.LittleEndian.PutUint32(message, uint32(len(head)))
			r.emit(completeSmallEvent, message[:prefix+n])
		})
		if h.timerArmed {
			r.timer.reading(0)
		}
		if h.sent {
			r.emit(lastDataEvent, data[:n])
		}
		return
	}
	h.publish()
	if h.timerArmed {
		r.timer.reading(0)
	}
	if !h.sent {
		return
	}
	if !r.deliver(data[:n], err) {
		return
	}
	// A short HTTP/2 body often needs one more read to observe END_STREAM.
	// Its existing buffer also bounds the remainder of a partial response.
	r.readBody(resp, timeout, data)
}

func (r *exchange) failed(fallback int) {
	kind := fallback
	switch cause := context.Cause(r.ctx).(type) {
	case nil:
	case timeoutCause:
		kind = int(cause)
	default:
		if cause == errInvalidBody {
			kind = requestError
		} else {
			kind = cancelEvent
		}
	}
	r.emit(kind, nil)
}

// The inflater retains its input until Reset. Own the intermediate byte
// reader so a pooled decoder never keeps a response, connection or exchange.
type gzipBody struct {
	input  *bufio.Reader
	reader gzip.Reader
}

var gzipBodies = sync.Pool{New: func() any {
	return &gzipBody{input: bufio.NewReader(nil)}
}}

func openGzip(body io.Reader) (*gzipBody, error) {
	decoder := gzipBodies.Get().(*gzipBody)
	decoder.input.Reset(body)
	if err := decoder.reader.Reset(decoder.input); err != nil {
		return nil, err
	}
	return decoder, nil
}

func (d *gzipBody) release(verified bool) {
	d.reader.Close()
	if verified {
		d.input.Reset(nil)
		d.reader.Header = gzip.Header{}
		gzipBodies.Put(d)
	}
}

func getReadBuffer(small bool) []byte {
	if small {
		return smallPackets.Get().(*[smallPacketSize]byte)[:]
	}
	return buffers.Get().(*[chunkSize]byte)[:]
}

func putReadBuffer(data []byte) {
	if len(data) == smallPacketSize {
		smallPackets.Put((*[smallPacketSize]byte)(data))
	} else {
		buffers.Put((*[chunkSize]byte)(data))
	}
}

func (r *exchange) readBody(resp *http.Response, timeout time.Duration, partial []byte) {
	var reader io.Reader = resp.Body
	compressed := strings.EqualFold(resp.Header.Get("Content-Encoding"), "gzip")
	// Unknown decoded lengths start with a small buffer. A full read earns a
	// larger buffer on the next demand. Release each slab after its port post.
	small := compressed || resp.ContentLength <= smallPacketSize
	var err error
	for {
		select {
		case <-r.ctx.Done():
			r.failed(responseError)
			return
		case <-r.demandQueue():
		}
		if timeout > 0 {
			r.timer.reading(timeout)
		}
		if compressed {
			compressed = false
			var decoder *gzipBody
			decoder, err = openGzip(resp.Body)
			if err == nil {
				reader = &decoder.reader
				defer func() { decoder.release(err == io.EOF) }()
			}
		}
		data := partial
		if partial == nil {
			data = getReadBuffer(small)
		}
		var n int
		for n == 0 && err == nil {
			n, err = reader.Read(data)
		}
		if timeout > 0 {
			r.timer.reading(0)
		}
		more := r.deliver(data[:n], err)
		if partial == nil {
			small = small && n < len(data)
			putReadBuffer(data)
		}
		if !more {
			return
		}
	}
}

func (r *exchange) deliver(data []byte, err error) bool {
	end := err == io.EOF && r.ctx.Err() == nil
	if len(data) > 0 {
		if end {
			r.emit(lastDataEvent, data)
			return false
		}
		if !r.emit(dataEvent, data) {
			return false
		}
	}
	if err == nil {
		return true
	}
	if end {
		r.emit(doneEvent, nil)
	} else {
		r.failed(responseError)
	}
	return false
}
