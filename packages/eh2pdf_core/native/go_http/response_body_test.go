package main

import (
	"bytes"
	"compress/gzip"
	"context"
	"io"
	"net/http"
	"slices"
	"sync/atomic"
	"testing"
	"time"
)

func gzipMember(t testing.TB, content []byte) []byte {
	t.Helper()
	var encoded bytes.Buffer
	writer := gzip.NewWriter(&encoded)
	if _, err := writer.Write(content); err != nil {
		t.Fatal(err)
	}
	if err := writer.Close(); err != nil {
		t.Fatal(err)
	}
	return encoded.Bytes()
}

// Feed one demand per synchronous port post, as the Dart stream does.
func drainFixture(body io.Reader, encoding string, consume func(int, []byte)) {
	var r *exchange
	r = newExchange(func(kind int, data []byte) bool {
		consume(kind, data)
		if kind == dataEvent {
			r.demandQueue() <- struct{}{}
		}
		return true
	})
	defer r.cancel(context.Canceled)
	r.demandQueue() <- struct{}{}
	r.readBody(&http.Response{Body: io.NopCloser(body), ContentLength: -1,
		Header: http.Header{"Content-Encoding": {encoding}}}, 0, nil)
}

func TestGzipReuseChecksConcatenatedAndCorruptStreams(t *testing.T) {
	first := bytes.Repeat([]byte("abc"), 1600)
	second := bytes.Repeat([]byte("xyz"), 32000)
	wire := slices.Concat(gzipMember(t, first), gzipMember(t, second))
	damaged := bytes.Clone(wire)
	damaged[len(damaged)-8] ^= 1 // corrupt the second member's CRC
	for _, trial := range []struct {
		data []byte
		ok   bool
	}{{wire, true}, {damaged, false}, {[]byte("invalid gzip header"), false}, {wire, true}} {
		var body bytes.Buffer
		var terminal int
		drainFixture(bytes.NewReader(trial.data), "gzip", func(kind int, data []byte) {
			body.Write(data)
			if kind != dataEvent {
				terminal = kind
			}
		})
		if trial.ok {
			if (terminal != doneEvent && terminal != lastDataEvent) ||
				!bytes.Equal(body.Bytes(), slices.Concat(first, second)) {
				t.Fatalf("bad gzip response, terminal=%d size=%d", terminal, body.Len())
			}
		} else if terminal != responseError {
			t.Fatalf("damaged gzip returned event %d", terminal)
		}
	}
}

type readWidths struct {
	*bytes.Reader
	widths []int
}

func (r *readWidths) Read(dst []byte) (int, error) {
	r.widths = append(r.widths, len(dst))
	return r.Reader.Read(dst)
}

func TestUnknownLengthPromotesOnlyAfterFullRead(t *testing.T) {
	for _, length := range []int{1, 2 * chunkSize} {
		source := &readWidths{Reader: bytes.NewReader(make([]byte, length))}
		drainFixture(source, "", func(int, []byte) {})
		if len(source.widths) < 2 || source.widths[0] != smallPacketSize {
			t.Fatalf("unexpected initial read buffer sizes %v", source.widths)
		}
		for _, width := range source.widths[1:] {
			want := smallPacketSize
			if length > smallPacketSize {
				want = chunkSize
			}
			if width != want {
				t.Fatalf("body length %d used read buffer sizes %v", length, source.widths)
			}
		}
	}
}

func TestBodyReadTimerIgnoresStaleCallbacksDuringPause(t *testing.T) {
	r := newExchange(nil)
	defer r.cancel(context.Canceled)
	r.timer.advance(receiveTimeout+1, 0)
	r.timer.reading(time.Hour)
	original := r.timer.timer
	r.timer.reading(0)
	r.timer.expire() // a callback already scheduled before Stop
	r.timer.advance(sendTimeout, 1)
	if r.ctx.Err() != nil || !r.timer.deadline.IsZero() {
		t.Fatal("a paused body retained a timeout")
	}
	r.timer.reading(time.Millisecond)
	if r.timer.timer != original {
		t.Fatal("allocated a new timer on resumed read")
	}
	select {
	case <-r.ctx.Done():
		if context.Cause(r.ctx) != timeoutCause(receiveTimeout) {
			t.Fatalf("incorrect timeout cause %v", context.Cause(r.ctx))
		}
	case <-time.After(time.Second):
		t.Fatal("resumed read did not time out")
	}
}

func TestPortDetachAndTerminalEventsStopLatePosts(t *testing.T) {
	entered, resume := make(chan struct{}), make(chan struct{})
	p := &eventPort{post: func(int, []byte) bool {
		close(entered)
		<-resume
		return true
	}}
	sent := make(chan bool)
	go func() { sent <- p.send(dataEvent, nil) }()
	<-entered
	detached := make(chan struct{})
	go func() {
		p.detach()
		close(detached)
	}()
	close(resume)
	if !<-sent {
		t.Fatal("in-flight post failed")
	}
	<-detached
	if p.send(cancelEvent, nil) {
		t.Fatal("posted after detach")
	}
	var calls atomic.Int32
	for _, terminal := range []int{doneEvent, lastDataEvent, completeSmallEvent, responseError} {
		port := &eventPort{post: func(int, []byte) bool {
			calls.Add(1)
			return true
		}}
		if !port.send(terminal, nil) || port.send(uploadEvent, nil) {
			t.Fatalf("late upload after terminal event %d", terminal)
		}
	}
	if calls.Load() != 4 {
		t.Fatalf("unexpected post count %d", calls.Load())
	}
}

func TestFinishedHandleWaitsForTerminalPostToReturn(t *testing.T) {
	const id = 1 << 62
	delivered, resume := make(chan struct{}), make(chan struct{})
	r := newExchange(nil)
	r.port.post = func(int, []byte) bool {
		close(delivered)
		<-resume // The receiver has the message while the VM call is still active.
		return true
	}
	handles.Lock()
	handles.requests[id] = r
	handles.Unlock()
	defer func() {
		handles.Lock()
		delete(handles.requests, id)
		handles.Unlock()
		r.cancel(context.Canceled)
	}()
	go r.port.send(completeSmallEvent, nil)
	<-delivered
	finished := make(chan struct{})
	go func() {
		eh_http_finish_post(id)
		close(finished)
	}()
	select {
	case <-finished:
		close(resume)
		t.Fatal("released a handle while the terminal post was still active")
	case <-time.After(10 * time.Millisecond):
	}
	close(resume)
	<-finished
	if r.ctx.Err() != nil || r.port.send(uploadEvent, nil) {
		t.Fatal("finishing the handle changed the request or allowed another post")
	}
}

func BenchmarkGzipResponseBody(b *testing.B) {
	wire := gzipMember(b, bytes.Repeat([]byte("response"), 256))
	b.ReportAllocs()
	b.ResetTimer()
	b.RunParallel(func(pb *testing.PB) {
		for pb.Next() {
			drainFixture(bytes.NewReader(wire), "gzip", func(int, []byte) {})
		}
	})
}
