package main

import (
	"encoding/binary"
	"net/http"
	"slices"
	"strings"
	"unicode/utf8"
)

// The port packet starts with a little-endian u16 status and two version
// bytes. Strings and value counts use little-endian u32 lengths. Each header
// appears with all its values, including empty values and repeated cookies.
func appendResponseMetadata(packet []byte, resp *http.Response, tail int) []byte {
	_, reason, _ := strings.Cut(resp.Status, " ")
	size := 8 + len(reason)
	for name, values := range resp.Header {
		size += responseHeaderSize(name, values)
	}
	if len(resp.TransferEncoding) != 0 {
		size += responseHeaderSize("transfer-encoding", resp.TransferEncoding)
	}
	packet = slices.Grow(packet, size+tail)
	packet = binary.LittleEndian.AppendUint16(packet, uint16(resp.StatusCode))
	packet = append(packet, byte(resp.ProtoMajor), byte(resp.ProtoMinor))
	packet = appendResponseString(packet, reason)
	for name, values := range resp.Header {
		packet = appendResponseHeader(packet, name, values)
	}
	if len(resp.TransferEncoding) != 0 {
		packet = appendResponseHeader(packet, "transfer-encoding", resp.TransferEncoding)
	}
	return packet
}

func responseHeaderSize(name string, values []string) int {
	size := 8 + len(name) + 4*len(values)
	for _, value := range values {
		size += len(value)
	}
	return size
}

func appendResponseString(packet []byte, value string) []byte {
	if utf8.ValidString(value) {
		packet = binary.LittleEndian.AppendUint32(packet, uint32(len(value)))
		return append(packet, value...)
	}
	// HTTP/1 permits opaque non-ASCII bytes. Preserve the previous encoder's
	// U+FFFD for each malformed byte without consuming adjacent valid text.
	start := len(packet)
	packet = binary.LittleEndian.AppendUint32(packet, 0)
	for _, r := range value {
		packet = utf8.AppendRune(packet, r)
	}
	binary.LittleEndian.PutUint32(packet[start:], uint32(len(packet)-start-4))
	return packet
}

func appendResponseHeader(packet []byte, name string, values []string) []byte {
	packet = binary.LittleEndian.AppendUint32(packet, uint32(len(name)))
	// HTTP header names are ASCII tokens. Lowercase on the way into the
	// wire buffer so the Dart caller can look them up directly.
	for i := 0; i < len(name); i++ {
		c := name[i]
		if c >= 'A' && c <= 'Z' {
			c += 'a' - 'A'
		}
		packet = append(packet, c)
	}
	packet = binary.LittleEndian.AppendUint32(packet, uint32(len(values)))
	for _, value := range values {
		packet = appendResponseString(packet, value)
	}
	return packet
}
