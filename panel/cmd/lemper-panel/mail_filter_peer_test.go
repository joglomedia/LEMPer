package main

import (
	"bytes"
	"encoding/hex"
	"io"
	"testing"
)

func TestMilterNegotiation(t *testing.T) {
	for _, tc := range []struct {
		name  string
		reply string
		want  bool
	}{
		{"valid", "0000000d4f00000006000001ff000ff080", true},
		{"truncated", "0000000d4f00000006000001ff", false},
		{"oversize", "0000100d", false},
		{"wrong command", "0000000d6300000006000001ff000ff080", false},
		{"unsupported version", "0000000d4f00000007000001ff000ff080", false},
		{"unoffered action", "0000000d4f0000000600000200000ff080", false},
		{"unoffered protocol", "0000000d4f00000006000001ff00200000", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			reply, err := hex.DecodeString(tc.reply)
			if err != nil {
				t.Fatal(err)
			}
			var sent bytes.Buffer
			conn := struct {
				io.Reader
				io.Writer
			}{bytes.NewReader(reply), &sent}
			if got := negotiateMilter(&conn); got != tc.want {
				t.Fatalf("negotiateMilter returned %t, want %t", got, tc.want)
			}
			want := "0000000d4f00000006000001ff001fffff"
			if tc.want {
				want += "0000000151"
			}
			if got := hex.EncodeToString(sent.Bytes()); got != want {
				t.Fatalf("sent %s, want %s", got, want)
			}
		})
	}
}
