package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/x509"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"testing"
	"time"
)

func TestResponseMetadataWire(t *testing.T) {
	packet := appendResponseMetadata(nil, &http.Response{
		Status: "201 Created", StatusCode: 201, ProtoMajor: 1, ProtoMinor: 1,
		Header:           http.Header{"Set-Cookie": {"", "a=雪", "b=\xe2\x82;"}},
		TransferEncoding: []string{"chunked"},
	}, 0)
	reader := bytes.NewReader(packet)
	var prefix [4]byte
	if _, err := io.ReadFull(reader, prefix[:]); err != nil || prefix != [4]byte{201, 0, 1, 1} {
		t.Fatalf("invalid status/version prefix %v: %v", prefix, err)
	}
	count := func() uint32 {
		var n uint32
		if err := binary.Read(reader, binary.LittleEndian, &n); err != nil {
			t.Fatal(err)
		}
		return n
	}
	checkString := func(want string) {
		n := count()
		if n != uint32(len(want)) {
			t.Fatalf("length %d, expected %d for %q", n, len(want), want)
		}
		text := make([]byte, n)
		if _, err := io.ReadFull(reader, text); err != nil || string(text) != want {
			t.Fatalf("got %q, expected %q: %v", text, want, err)
		}
	}
	checkString("Created")
	checkString("set-cookie")
	if n := count(); n != 3 {
		t.Fatalf("cookie field has %d values", n)
	}
	checkString("")
	checkString("a=雪")
	checkString("b=\ufffd\ufffd;")
	checkString("transfer-encoding")
	if n := count(); n != 1 {
		t.Fatalf("transfer-encoding has %d values", n)
	}
	checkString("chunked")
	if reader.Len() != 0 {
		t.Fatal("unexpected trailing metadata")
	}
}

type packet struct {
	kind int
	data string
}

func fixtureRequest(t *testing.T, transport *http.Transport, url string, hasBody bool) (*exchange, <-chan packet) {
	t.Helper()
	events := make(chan packet, 4)
	r := newExchange(func(kind int, data []byte) bool {
		if kind == lastDataEvent {
			events <- packet{dataEvent, string(data)}
			events <- packet{doneEvent, ""}
			return true
		}
		events <- packet{kind, string(data)}
		return true
	})
	t.Cleanup(func() { r.cancel(context.Canceled) })
	spec := requestSpec{
		Method: "GET", URL: url, Persistent: true, HasBody: hasBody, ConnectUS: 2e6,
	}
	go r.runSpec(transport, spec)
	return r, events
}

func nextEvent(t *testing.T, events <-chan packet) packet {
	t.Helper()
	select {
	case event := <-events:
		return event
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for HTTP event")
		return packet{}
	}
}

func TestVerifiedH2AndReuse(t *testing.T) {
	var peers sync.Map
	s := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		peers.Store(r.RemoteAddr, true)
		w.Header().Set("Content-Encoding", "identity")
		fmt.Fprint(w, r.Proto)
	}))
	s.EnableHTTP2 = true
	s.StartTLS()
	defer s.Close()
	tr, err := newTransport("")
	if err != nil {
		t.Fatal(err)
	}
	defer tr.CloseIdleConnections()
	// The default trust store must reject the fixture before asking for its body.
	_, events := fixtureRequest(t, tr, s.URL, true)
	if msg := nextEvent(t, events); msg.kind != certificateError {
		t.Fatalf("untrusted TLS returned event %d", msg.kind)
	}
	trusted, err := newTransport("")
	if err != nil {
		t.Fatal(err)
	}
	trusted.TLSClientConfig = s.Client().Transport.(*http.Transport).TLSClientConfig.Clone()
	defer trusted.CloseIdleConnections()
	for range 4 {
		r, events := fixtureRequest(t, trusted, s.URL, false)
		head := nextEvent(t, events)
		if head.kind != headersEvent || len(head.data) < 4 || head.data[2] != 2 || head.data[3] != 0 {
			t.Fatalf("HTTP/2 headers: %+v", head)
		}
		// Each round of demand grants exactly one body chunk.
		r.demandQueue() <- struct{}{}
		if msg := nextEvent(t, events); msg != (packet{dataEvent, "HTTP/2.0"}) {
			t.Fatalf("HTTP/2 body: %+v", msg)
		}
		r.demandQueue() <- struct{}{}
		if msg := nextEvent(t, events); msg.kind != doneEvent {
			t.Fatalf("HTTP/2 EOF: %+v", msg)
		}
		r.cancel(context.Canceled)
	}
	count := 0
	peers.Range(func(_, _ any) bool { count++; return true })
	if count != 1 {
		t.Fatalf("expected a single HTTP/2 connection, got %d", count)
	}
}

func TestSmallHeadersBeforeDelayedBody(t *testing.T) {
	for _, http2 := range []bool{false, true} {
		t.Run(fmt.Sprintf("http2=%t", http2), func(t *testing.T) {
			release := make(chan struct{})
			s := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.Header().Set("Content-Length", "2")
				w.(http.Flusher).Flush()
				<-release
				io.WriteString(w, "ok")
			}))
			s.EnableHTTP2 = http2
			s.StartTLS()
			defer s.Close()
			var resume sync.Once
			unblock := func() { resume.Do(func() { close(release) }) }
			defer unblock()
			tr, err := newTransport("")
			if err != nil {
				t.Fatal(err)
			}
			tr.TLSClientConfig = s.Client().Transport.(*http.Transport).TLSClientConfig.Clone()
			defer tr.CloseIdleConnections()
			r, events := fixtureRequest(t, tr, s.URL, false)
			if msg := nextEvent(t, events); msg.kind != prefetchHeadersEvent {
				t.Fatalf("expected headers before the body, got %d", msg.kind)
			}
			unblock()
			if msg := nextEvent(t, events); msg != (packet{dataEvent, "ok"}) {
				t.Fatalf("unexpected body: %+v", msg)
			}
			r.demandQueue() <- struct{}{}
			if msg := nextEvent(t, events); msg.kind != doneEvent {
				t.Fatalf("unexpected terminal event %d", msg.kind)
			}
		})
	}
}

func TestSmallH2BodyBeforeDelayedEndStream(t *testing.T) {
	for _, abort := range []bool{false, true} {
		t.Run(fmt.Sprintf("abort=%t", abort), func(t *testing.T) {
			release := make(chan struct{})
			s := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.Header().Set("Content-Length", "2")
				io.WriteString(w, "ok")
				w.(http.Flusher).Flush()
				<-release
				if abort {
					panic(http.ErrAbortHandler)
				}
			}))
			s.EnableHTTP2 = true
			s.StartTLS()
			defer s.Close()
			var resume sync.Once
			unblock := func() { resume.Do(func() { close(release) }) }
			defer unblock()
			tr, err := newTransport("")
			if err != nil {
				t.Fatal(err)
			}
			tr.TLSClientConfig = s.Client().Transport.(*http.Transport).TLSClientConfig.Clone()
			defer tr.CloseIdleConnections()
			r, events := fixtureRequest(t, tr, s.URL, false)
			if msg := nextEvent(t, events); msg.kind != prefetchHeadersEvent {
				t.Fatalf("missing headers before END_STREAM: %d", msg.kind)
			}
			if msg := nextEvent(t, events); msg != (packet{dataEvent, "ok"}) {
				t.Fatalf("missing body before END_STREAM: %+v", msg)
			}
			r.demandQueue() <- struct{}{}
			unblock()
			expected := doneEvent
			if abort {
				expected = responseError
			}
			if msg := nextEvent(t, events); msg.kind != expected {
				t.Fatalf("terminal event %d, expected %d", msg.kind, expected)
			}
		})
	}
}

func TestSOCKSResolution(t *testing.T) {
	for _, tc := range []struct {
		scheme, host string
	}{
		{"socks5", "localhost"},
		{"socks5h", "origin.invalid"},
	} {
		t.Run(tc.scheme, func(t *testing.T) {
			listener, err := net.Listen("tcp4", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			defer listener.Close()
			result := make(chan error, 1)
			go func() {
				conn, err := listener.Accept()
				if err != nil {
					result <- err
					return
				}
				defer conn.Close()
				result <- serveSOCKS(conn, tc.host, tc.scheme == "socks5h")
			}()
			tr, err := newTransport(tc.scheme + "://member:fixture@" + listener.Addr().String())
			if err != nil {
				t.Fatal(err)
			}
			defer tr.CloseIdleConnections()
			r, events := fixtureRequest(t, tr, "http://"+tc.host+":9876/", false)
			if msg := nextEvent(t, events); msg.kind != headersEvent {
				t.Fatalf("SOCKS response %d, peer error: %v", msg.kind, <-result)
			}
			r.demandQueue() <- struct{}{}
			if msg := nextEvent(t, events); msg != (packet{dataEvent, "ok"}) {
				t.Fatalf("SOCKS response body: %+v", msg)
			}
			if err := <-result; err != nil {
				t.Fatal(err)
			}
		})
	}
}

func serveSOCKS(conn net.Conn, host string, remote bool) error {
	conn.SetDeadline(time.Now().Add(3 * time.Second))
	in := bufio.NewReader(conn)
	read := func(n int) []byte {
		b := make([]byte, n)
		io.ReadFull(in, b)
		return b
	}
	greeting := read(2)
	read(int(greeting[1]))
	conn.Write([]byte{5, 2})
	auth := read(2)
	name := read(int(auth[1]))
	password := read(int(read(1)[0]))
	if greeting[0] != 5 || auth[0] != 1 || string(name) != "member" || string(password) != "fixture" {
		return fmt.Errorf("invalid SOCKS authentication")
	}
	conn.Write([]byte{1, 0})
	command := read(4)
	switch command[3] {
	case 1, 4:
		n := 4
		if command[3] == 4 {
			n = 16
		}
		if ip := net.IP(read(n)); remote || !ip.IsLoopback() {
			return fmt.Errorf("unexpected SOCKS IP destination")
		}
	case 3:
		if name := string(read(int(read(1)[0]))); !remote || name != host {
			return fmt.Errorf("unexpected SOCKS DNS destination")
		}
	default:
		return fmt.Errorf("invalid SOCKS address type")
	}
	p := read(2)
	port := strconv.Itoa(int(p[0])<<8 | int(p[1]))
	conn.Write([]byte{5, 0, 0, 1, 127, 0, 0, 1, 0, 42})
	req, err := http.ReadRequest(in)
	if err != nil {
		return err
	}
	if req.Host != host+":9876" || port != "9876" {
		return fmt.Errorf("origin authority was changed")
	}
	_, err = io.WriteString(conn, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Encoding: identity\r\n\r\nok")
	return err
}

func TestAndroidRootStoreSelection(t *testing.T) {
	s := httptest.NewTLSServer(http.NotFoundHandler())
	defer s.Close()
	apex, system, removed := t.TempDir(), t.TempDir(), t.TempDir()
	expected := x509.NewCertPool()
	expected.AddCert(s.Certificate())
	write := func(dir, name string, data []byte) {
		if err := os.WriteFile(filepath.Join(dir, name), data, 0600); err != nil {
			t.Fatal(err)
		}
	}
	write(system, "legacy.0", s.Certificate().Raw)
	if !readAndroidRoots(apex, system, removed).Equal(expected) {
		t.Fatal("empty APEX should select system CA directory")
	}
	write(apex, "current.0", s.Certificate().Raw)
	if !readAndroidRoots(apex, system, removed).Equal(expected) {
		t.Fatal("active APEX root missing")
	}
	write(removed, "current.0", nil)
	if !readAndroidRoots(apex, system, removed).Equal(x509.NewCertPool()) {
		t.Fatal("disabled root was restored from the older system partition")
	}
}
