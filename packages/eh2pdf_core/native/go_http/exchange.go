package main

import (
	"compress/gzip"
	"context"
	"crypto/tls"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptrace"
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

const chunkSize = 64 * 1024

var buffers = sync.Pool{New: func() any { return new([chunkSize]byte) }}
var errInvalidBody = errors.New("content length mismatch")

type requestSpec struct {
	Method, URL               string
	Headers                   map[string][]string
	HasBody, Persistent       bool
	PreserveCase              bool
	ConnectUS, SendUS, ReadUS int64
}

type exchange struct {
	ctx     context.Context
	cancel  context.CancelCauseFunc
	emit    func(int, []byte) bool
	demand  chan struct{}
	upload  chan []byte
	gotConn chan struct{}
}

func newExchange(emit func(int, []byte) bool) *exchange {
	ctx, cancel := context.WithCancelCause(context.Background())
	return &exchange{
		ctx: ctx, cancel: cancel, emit: emit, demand: make(chan struct{}, 1),
		upload: make(chan []byte, 1), gotConn: make(chan struct{}),
	}
}

type timeoutCause int

func (timeoutCause) Error() string { return "request timed out" }

// httptrace callbacks can race each other and may still arrive after
// RoundTrip returns (e.g. an early response during a streamed upload).
type phaseTimer struct {
	sync.Mutex
	phase  int
	timer  *time.Timer
	cancel context.CancelCauseFunc
}

func (t *phaseTimer) advance(phase int, micros int64) {
	t.Lock()
	defer t.Unlock()
	if phase <= t.phase {
		return
	}
	t.phase = phase
	if t.timer != nil {
		t.timer.Stop()
	}
	if micros > 0 {
		t.timer = time.AfterFunc(time.Duration(micros)*time.Microsecond, func() {
			t.Lock()
			defer t.Unlock()
			if t.phase == phase {
				t.cancel(timeoutCause(phase))
			}
		})
	}
}

type uploadBody struct {
	r       *exchange
	closed  chan struct{}
	once    sync.Once
	current []byte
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
		case b.current = <-b.r.upload:
			b.eof = b.current == nil
		}
	}
	if b.eof {
		return 0, io.EOF
	}
	n := copy(dst, b.current)
	b.current = b.current[n:]
	return n, nil
}

func (r *exchange) request(spec requestSpec) (*http.Request, error) {
	var body io.Reader
	if spec.HasBody {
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
	req.Close = !spec.Persistent
	for name, values := range spec.Headers {
		key := http.CanonicalHeaderKey(name)
		if spec.PreserveCase {
			// net/http reads or writes these keys itself. Other header names
			// can retain their caller-supplied spelling on the HTTP/1 wire.
			switch key {
			case "Host", "Content-Length", "User-Agent", "Transfer-Encoding",
				"Trailer", "Expect", "Connection", "Upgrade", "Accept-Encoding",
				"Range", "Proxy-Authorization", "Authorization", "Idempotency-Key", "X-Idempotency-Key":
			default:
				key = name
			}
		}
		req.Header[key] = append(req.Header[key], values...)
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
	if _, supplied := req.Header["Accept-Encoding"]; !supplied {
		req.Header.Set("Accept-Encoding", "gzip")
	}
	return req, nil
}

func (r *exchange) run(tr *http.Transport, metadata string) {
	var spec requestSpec
	if err := json.Unmarshal([]byte(metadata), &spec); err != nil {
		r.emit(requestError, nil)
		return
	}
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
	timer := &phaseTimer{cancel: r.cancel}
	timer.advance(connectTimeout, spec.ConnectUS)
	var got sync.Once
	var connecting, connected atomic.Bool
	var handshake atomic.Int32
	trace := &httptrace.ClientTrace{
		GetConn: func(string) { connecting.Store(true) },
		GotConn: func(info httptrace.GotConnInfo) {
			releaseDial(info.Conn)
			connected.Store(true)
			if spec.HasBody {
				timer.advance(sendTimeout, spec.SendUS)
			} else {
				timer.advance(receiveTimeout, spec.ReadUS)
			}
			got.Do(func() {
				close(r.gotConn)
				// A non-nil net/http Body with length zero means unknown
				// length. Check the stream here so an explicit zero stays
				// zero on the wire and a failed dial still consumes nothing.
				if spec.HasBody && req.Body == http.NoBody {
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
			handshake.Store(int32(kind))
		},
		WroteRequest: func(info httptrace.WroteRequestInfo) {
			if info.Err == nil {
				timer.advance(receiveTimeout, spec.ReadUS)
			}
		},
	}
	resp, err := tr.RoundTrip(req.WithContext(httptrace.WithClientTrace(req.Context(), trace)))
	timer.advance(receiveTimeout+1, 0)
	if err != nil {
		var cert *tls.CertificateVerificationError
		kind := responseError
		switch {
		case errors.As(err, &cert):
			kind = certificateError
		case !connected.Load() && handshake.Load() != 0:
			kind = int(handshake.Load())
		case !connected.Load() && connecting.Load():
			kind = connectionFailure(err)
		case !connecting.Load():
			kind = requestError
		}
		r.failed(kind)
		return
	}
	defer resp.Body.Close()
	headers := make(map[string][]string, len(resp.Header)+1)
	for key, values := range resp.Header {
		headers[strings.ToLower(key)] = values
	}
	if len(resp.TransferEncoding) != 0 {
		headers["transfer-encoding"] = resp.TransferEncoding
	}
	_, reason, _ := strings.Cut(resp.Status, " ")
	encoded, _ := json.Marshal(struct {
		Status          int
		Reason, Version string
		Headers         map[string][]string
	}{resp.StatusCode, reason, strings.TrimPrefix(resp.Proto, "HTTP/"), headers})
	timeout := time.Duration(spec.ReadUS) * time.Microsecond
	if resp.ContentLength > 0 && resp.ContentLength <= 8192 && resp.Body != http.NoBody &&
		req.Method != "HEAD" && resp.StatusCode != 304 && resp.Header.Get("Content-Encoding") == "" {
		r.readSmall(resp, encoded, timeout)
		return
	}
	if !r.emit(headersEvent, encoded) {
		return
	}
	if resp.Body == http.NoBody || req.Method == "HEAD" || resp.StatusCode == 204 || resp.StatusCode == 304 {
		r.emit(doneEvent, nil)
		return
	}
	r.readBody(resp, timeout)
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

// A short response often arrives with its headers in net/http's buffer.
// Publish both in one port message when available. An independent goroutine
// publishes the headers if the first read blocks; an unfinished response
// then resumes the usual one-chunk demand protocol.
func (r *exchange) readSmall(resp *http.Response, head []byte, timeout time.Duration) {
	var once sync.Once
	var open bool
	sendHeaders := func() {
		once.Do(func() {
			open = r.emit(prefetchHeadersEvent, head)
			if !open {
				r.cancel(context.Canceled)
			}
		})
	}
	go sendHeaders()
	data := make([]byte, resp.ContentLength)
	var timer *time.Timer
	if timeout > 0 {
		timer = time.AfterFunc(timeout, func() { r.cancel(timeoutCause(receiveTimeout)) })
	}
	var n int
	var err error
	for n == 0 && err == nil {
		n, err = resp.Body.Read(data)
	}
	if timer != nil {
		timer.Stop()
	}
	if n != 0 && err == io.EOF && r.ctx.Err() == nil {
		combined := false
		once.Do(func() {
			combined = true
			message := make([]byte, 4+len(head)+n)
			binary.LittleEndian.PutUint32(message, uint32(len(head)))
			copy(message[4:], head)
			copy(message[4+len(head):], data[:n])
			r.emit(completeSmallEvent, message)
		})
		if !combined && open {
			r.emit(lastDataEvent, data[:n])
		}
		return
	}
	sendHeaders()
	if !open {
		return
	}
	if n != 0 && !r.emit(dataEvent, data[:n]) {
		return
	}
	if err != nil {
		if err == io.EOF && r.ctx.Err() == nil {
			r.emit(doneEvent, nil)
		} else {
			r.failed(responseError)
		}
		return
	}
	r.readBody(resp, timeout)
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

func (r *exchange) readBody(resp *http.Response, timeout time.Duration) {
	buf := buffers.Get().(*[chunkSize]byte)
	defer buffers.Put(buf)
	var reader io.Reader = resp.Body
	compressed := strings.EqualFold(resp.Header.Get("Content-Encoding"), "gzip")
	for {
		select {
		case <-r.ctx.Done():
			r.failed(responseError)
			return
		case <-r.demand:
		}
		var timer *time.Timer
		if timeout > 0 {
			timer = time.AfterFunc(timeout, func() { r.cancel(timeoutCause(receiveTimeout)) })
		}
		var n int
		var err error
		if compressed {
			compressed = false
			var decoder *gzip.Reader
			decoder, err = gzip.NewReader(resp.Body)
			if err == nil {
				reader = decoder
				defer decoder.Close()
			}
		}
		for n == 0 && err == nil {
			n, err = reader.Read(buf[:])
		}
		if timer != nil {
			timer.Stop()
		}
		if n != 0 {
			if err == io.EOF && r.ctx.Err() == nil {
				r.emit(lastDataEvent, buf[:n])
				return
			}
			if !r.emit(dataEvent, buf[:n]) {
				return
			}
		}
		if err != nil {
			if err == io.EOF && r.ctx.Err() == nil {
				r.emit(doneEvent, nil)
			} else {
				r.failed(responseError)
			}
			return
		}
	}
}
