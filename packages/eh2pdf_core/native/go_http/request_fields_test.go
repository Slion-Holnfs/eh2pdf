package main

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strconv"
	"sync"
	"testing"
)

func TestDecodeRequestFields(t *testing.T) {
	const prefix = "GET\x00https://unit.invalid/\x00"
	defaults := []string{"per-client"}
	spec, ok := decodeRequestFields(prefix+"X-Empty\x00\x01X-Multi\x00first\x00\x00\x01", defaults)
	headers := make(http.Header)
	if !ok || !spec.readHeaders(headers) || spec.Method != "GET" || spec.URL != "https://unit.invalid/" ||
		!reflect.DeepEqual(headers, http.Header{
			"Accept-Encoding": {"gzip"},
			"X-Empty":         nil, "X-Multi": {"first", ""}, "User-Agent": {"per-client"},
		}) {
		t.Fatalf("unexpected fields %#v", spec)
	}
	for _, invalid := range []string{
		"GET", "GET\x00", prefix + "\x01", prefix + "X-Header\x00",
		prefix + "X-Header\x00unterminated\x01",
	} {
		if spec, ok := decodeRequestFields(invalid, defaults); ok && spec.readHeaders(make(http.Header)) {
			t.Errorf("accepted invalid fields %q", invalid)
		}
	}
}

func TestRequestHeadersKeepDuplicateOrderAndExplicitDefaults(t *testing.T) {
	const fields = "x-signed\x00first\x00\x01X-Signed\x00second\x00\x01" +
		"user-agent\x00\x01accept-encoding\x00identity\x00\x01"
	for _, preserve := range []bool{false, true} {
		headers := make(http.Header)
		spec := requestSpec{fields: fields, userAgent: []string{"fallback"}, PreserveCase: preserve}
		if !spec.readHeaders(headers) {
			t.Fatal("valid request headers rejected")
		}
		if agent, exists := headers["User-Agent"]; !exists || len(agent) != 0 ||
			headers.Get("Accept-Encoding") != "identity" {
			t.Fatalf("explicit default fields changed %#v", headers)
		}
		if preserve {
			if !reflect.DeepEqual(headers["x-signed"], []string{"first"}) ||
				!reflect.DeepEqual(headers["X-Signed"], []string{"second"}) {
				t.Fatalf("custom wire spelling changed %#v", headers)
			}
		} else if !reflect.DeepEqual(headers["X-Signed"], []string{"first", "second"}) {
			t.Fatalf("field order changed %#v", headers)
		}
	}
}

type closeObserver struct {
	io.Reader
	close func() error
}

func (b closeObserver) Close() error { return b.close() }

func TestRequestHeadersReleasedAfterBodyCloses(t *testing.T) {
	for _, tc := range []struct {
		name      string
		upload    bool
		closeErr  error
		extraKeys int
		recycled  bool
	}{
		{name: "complete", recycled: true},
		{name: "upload", upload: true},
		{name: "close error", closeErr: errors.New("close failed")},
		{name: "large map", extraKeys: 32},
	} {
		t.Run(tc.name, func(t *testing.T) {
			headers := http.Header{"Authorization": {"Bearer private"}}
			for i := range tc.extraKeys {
				headers.Set("X-Item-"+strconv.Itoa(i), "x")
			}
			closed := false
			body := closeObserver{close: func() error {
				if headers.Get("Authorization") != "Bearer private" {
					t.Fatal("request headers changed while the response was open")
				}
				closed = true
				return tc.closeErr
			}}
			closeResponse(&http.Response{Body: body}, headers, tc.upload)
			if !closed || (len(headers) == 0) != tc.recycled {
				t.Fatal("unexpected response or request-header lifetime")
			}
		})
	}
}

func TestConcurrentRequestsKeepPrivateHeadersSeparate(t *testing.T) {
	for _, version := range []string{"HTTP/1", "HTTP/2"} {
		t.Run(version, func(t *testing.T) {
			s := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
				id := req.URL.Query().Get("id")
				if req.Header.Get("Cookie") != id || req.Header.Get("Authorization") != id {
					t.Error("received credentials belonging to a different request")
				}
				w.WriteHeader(http.StatusNoContent)
			}))
			tr, err := newTransport("")
			if err != nil {
				t.Fatal(err)
			}
			if version == "HTTP/2" {
				s.EnableHTTP2 = true
				s.StartTLS()
				tr.TLSClientConfig = s.Client().Transport.(*http.Transport).TLSClientConfig.Clone()
			} else {
				s.Start()
			}
			defer s.Close()
			defer tr.CloseIdleConnections()

			var workers sync.WaitGroup
			for worker := range 8 {
				workers.Go(func() {
					for i := range 16 {
						spec := requestSpec{Method: "GET", URL: s.URL, Persistent: true}
						if i%2 == 0 {
							id := strconv.Itoa(worker*16 + i)
							spec.URL += "?id=" + id
							spec.fields = "Cookie\x00" + id + "\x00\x01Authorization\x00" + id + "\x00\x01"
						}
						r := newExchange(func(kind int, _ []byte) bool {
							if kind != headersEvent && kind != doneEvent {
								t.Errorf("unexpected response event %d", kind)
							}
							return true
						})
						r.runSpec(tr, spec)
						r.cancel(context.Canceled)
					}
				})
			}
			workers.Wait()
		})
	}
}
