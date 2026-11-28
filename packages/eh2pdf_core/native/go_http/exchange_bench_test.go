package main

import (
	"context"
	"encoding/binary"
	"io"
	"net/http"
	"net/http/httptest"
	"strconv"
	"sync/atomic"
	"testing"
	"time"
)

// A buffered HTTP/1 fixed-length body returns its final bytes and EOF
// together. This isolates the port-packet work from the TCP fixture below.
type bufferedReply []byte

func (b bufferedReply) Read(p []byte) (int, error) { return copy(p, b), io.EOF }
func (bufferedReply) Close() error                 { return nil }

func BenchmarkBufferedSmallReply(b *testing.B) {
	body := bufferedReply(make([]byte, 2048))
	head := responseMetadata(&http.Response{StatusCode: 200, Status: "200 OK", ProtoMajor: 1, ProtoMinor: 1,
		Header: http.Header{"Content-Length": {"2048"}}})
	res := &http.Response{ContentLength: int64(len(body)), Body: body, ProtoMajor: 1}
	b.ReportAllocs()
	b.RunParallel(func(pb *testing.PB) {
		r := newExchange(func(int, []byte) bool { return true })
		conn := &pendingConn{}
		defer r.cancel(context.Canceled)
		for pb.Next() {
			r.readSmall(res, head, 20*time.Second, conn)
		}
	})
}

// Includes the loopback Go HTTP server and the real pooled client. Each
// worker consumes a full 2 KiB response using the same event protocol as Dart.
func BenchmarkSmallExchange(b *testing.B) { benchmarkSmallExchange(b, false) }

func BenchmarkSmallH2Exchange(b *testing.B) { benchmarkSmallExchange(b, true) }

func benchmarkSmallExchange(b *testing.B, http2 bool) {
	content := make([]byte, 2048)
	s := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/octet-stream")
		w.Header().Set("Content-Length", strconv.Itoa(len(content)))
		w.Write(content)
	}))
	tr, err := newTransport("")
	if err != nil {
		b.Fatal(err)
	}
	if http2 {
		s.EnableHTTP2 = true
		s.StartTLS()
		tr.TLSClientConfig = s.Client().Transport.(*http.Transport).TLSClientConfig.Clone()
	} else {
		s.Start()
	}
	defer s.Close()
	defer tr.CloseIdleConnections()
	metadata := "GET\x00" + s.URL + "\x00Accept\x00*/*\x00\x01"
	defaults := map[string][]string{"User-Agent": {"eh2pdf-benchmark"}}
	var messages atomic.Int64
	b.ReportAllocs()
	b.ResetTimer()
	b.RunParallel(func(pb *testing.PB) {
		for pb.Next() {
			var r *exchange
			length := 0
			r = newExchange(func(kind int, data []byte) bool {
				messages.Add(1)
				switch kind {
				case completeSmallEvent:
					length = len(data) - 4 - int(binary.LittleEndian.Uint32(data))
				case dataEvent, lastDataEvent:
					length += len(data)
				case headersEvent, prefetchHeadersEvent, doneEvent:
				default:
					b.Errorf("unexpected event %d", kind)
				}
				if kind == headersEvent || kind == dataEvent {
					select {
					case r.demandQueue() <- struct{}{}:
					default:
					}
				}
				return true
			})
			spec, ok := decodeRequestFields(metadata, defaults)
			if !ok {
				b.Error("invalid benchmark request metadata")
				return
			}
			spec.Persistent, spec.ConnectUS, spec.ReadUS = true, 2e7, 2e7
			r.runSpec(tr, spec)
			r.cancel(context.Canceled)
			if length != len(content) {
				b.Errorf("expected %d response bytes, got %d", len(content), length)
			}
		}
	})
	b.ReportMetric(float64(messages.Load())/float64(b.N), "events/op")
}
