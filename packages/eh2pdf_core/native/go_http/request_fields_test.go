package main

import (
	"net/http"
	"reflect"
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
