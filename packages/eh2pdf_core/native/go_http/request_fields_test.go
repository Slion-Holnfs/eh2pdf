package main

import (
	"reflect"
	"testing"
)

func TestDecodeRequestFields(t *testing.T) {
	const prefix = "GET\x00https://unit.invalid/\x00"
	defaults := map[string][]string{"User-Agent": {"per-client"}}
	spec, ok := decodeRequestFields(prefix+"X-Empty\x00\x01X-Multi\x00first\x00\x00\x01", defaults)
	if !ok || spec.Method != "GET" || spec.URL != "https://unit.invalid/" ||
		!reflect.DeepEqual(spec.Headers, map[string][]string{
			"X-Empty": nil, "X-Multi": {"first", ""}, "User-Agent": {"per-client"},
		}) {
		t.Fatalf("unexpected fields %#v", spec)
	}
	for _, invalid := range []string{
		"GET", "GET\x00", prefix + "\x01", prefix + "X-Header\x00",
		prefix + "X-Header\x00unterminated\x01",
	} {
		if _, ok := decodeRequestFields(invalid, defaults); ok {
			t.Errorf("accepted invalid fields %q", invalid)
		}
	}
}
