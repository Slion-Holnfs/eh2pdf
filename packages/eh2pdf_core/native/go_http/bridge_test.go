package main

import (
	"go/parser"
	"go/token"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

func TestNativeLengthsAndRegistryIDs(t *testing.T) {
	for _, n := range []int64{0, 1, 1<<31 - 1} {
		if !validTextSize(n) {
			t.Fatalf("valid C int length rejected: %d", n)
		}
	}
	for _, n := range []int64{-1, 1 << 31, 1<<63 - 1} {
		if validTextSize(n) {
			t.Fatalf("unrepresentable C int length accepted: %d", n)
		}
	}
	ids := registry{next: ^uint64(0) - 1}
	if ids.nextIDLocked() != ^uint64(0) || ids.nextIDLocked() != 0 || ids.nextIDLocked() != 0 {
		t.Fatal("exhausted registry reused an old ID")
	}
	if eh_http_register_client(nil, nil, nil, 0) != 0 {
		t.Fatal("accepted an absent setting and post callback")
	}
}

func TestBridgeUsesCheckedGoPointers(t *testing.T) {
	files, err := filepath.Glob("*.go")
	if err != nil {
		t.Fatal(err)
	}
	for _, name := range files {
		f, err := parser.ParseFile(token.NewFileSet(), name, nil, parser.ParseComments)
		if err != nil {
			t.Fatal(err)
		}
		for _, spec := range f.Imports {
			path, err := strconv.Unquote(spec.Path.Value)
			if err != nil {
				t.Fatal(err)
			}
			if path == "unsafe" {
				t.Errorf("%s imports %s", name, path)
			}
		}
		for _, group := range f.Comments {
			for _, c := range group.List {
				if strings.HasPrefix(c.Text, "//go:nocheckptr") || strings.HasPrefix(c.Text, "//go:linkname") {
					t.Errorf("%s disables normal compiler checks: %s", name, c.Text)
				}
			}
		}
	}
}
