package main

import (
	"bytes"
	"encoding/binary"
	"testing"
)

func TestMariaDBGreeting(t *testing.T) {
	greeting := func(version string) []byte {
		tail := make([]byte, 31)
		binary.LittleEndian.PutUint16(tail[13:], 1<<9)
		payload := append([]byte{10}, version...)
		payload = append(payload, 0)
		payload = append(payload, tail...)
		var header [4]byte
		binary.LittleEndian.PutUint32(header[:], uint32(len(payload)))
		return append(header[:], payload...)
	}
	valid := greeting("5.5.5-10.11.19-MariaDB")
	wrongSequence := bytes.Clone(valid)
	wrongSequence[3] = 1
	errorPacket := bytes.Clone(valid)
	errorPacket[4] = 0xff
	if !mariaDBGreeting(bytes.NewReader(valid)) {
		t.Fatal("valid MariaDB greeting was rejected")
	}
	for name, input := range map[string][]byte{
		"partial":        valid[:len(valid)-1],
		"oversized":      {1, 16, 0, 0},
		"wrong sequence": wrongSequence,
		"error packet":   errorPacket,
		"different fork": greeting("8.4.0-MySQL"),
	} {
		t.Run(name, func(t *testing.T) {
			if mariaDBGreeting(bytes.NewReader(input)) {
				t.Fatal("invalid greeting was accepted")
			}
		})
	}
}
