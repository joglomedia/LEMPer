package main

import (
	"bytes"
	"encoding/binary"
	"testing"
)

func TestPostgresAcceptsConnections(t *testing.T) {
	message := func(kind byte, payload []byte) []byte {
		header := []byte{kind, 0, 0, 0, 0}
		binary.BigEndian.PutUint32(header[1:], uint32(len(payload)+4))
		return append(header, payload...)
	}
	pgError := func(code string) []byte {
		return message('E', []byte("SFATAL\x00C"+code+"\x00Mtest\x00\x00"))
	}
	for _, tc := range []struct {
		name  string
		reply []byte
		ready bool
	}{
		{"ok", message('R', []byte{0, 0, 0, 0}), true},
		{"scram", message('R', []byte("\x00\x00\x00\x0aSCRAM-SHA-256\x00\x00")), true},
		{"peer authentication rejected", pgError("28000"), true},
		{"starting up", pgError("57P03"), false},
		{"connection limit", pgError("53300"), false},
		{"oversized", []byte{'R', 0, 0, 32, 0}, false},
		{"truncated", []byte{'R', 0, 0, 0, 8, 0}, false},
		{"unterminated error", message('E', []byte("C28000\x00")), false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := postgresAcceptsConnections(bytes.NewReader(tc.reply)); got != tc.ready {
				t.Fatalf("readiness = %t, want %t", got, tc.ready)
			}
		})
	}
}
