package main

import (
	"bytes"
	"encoding/binary"
	"io"
	"strings"
	"testing"

	"go.mongodb.org/mongo-driver/v2/bson"
)

func TestMongoSocketOwned(t *testing.T) {
	const peer = "127.0.0.1:41892"
	const row = "0 0 127.0.0.1:27017 127.0.0.1:41892 uid:102 ino:39 sk:8f cgroup:/system.slice/mongod.service <->"
	if !mongoSocketOwned(row+"\n", peer, "102") {
		t.Fatal("verified server socket was rejected")
	}
	for _, output := range []string{
		row + "\n" + row,
		strings.Replace(row, "uid:102", "uid:103", 1),
		strings.Replace(row, mongoCgroup, "/system.slice/another.service", 1),
		strings.Replace(row, peer, "127.0.0.1:41893", 1),
	} {
		if mongoSocketOwned(output, peer, "102") {
			t.Errorf("incorrect or ambiguous server socket was accepted: %q", output)
		}
	}
}

func TestMongoCommandValidatesReplyFrame(t *testing.T) {
	body, err := bson.Marshal(bson.D{{Key: "ok", Value: float64(1)}, {Key: "isWritablePrimary", Value: true}})
	if err != nil {
		t.Fatal(err)
	}
	frame := make([]byte, 21+len(body))
	binary.LittleEndian.PutUint32(frame[:4], uint32(len(frame)))
	binary.LittleEndian.PutUint32(frame[8:12], 1)
	binary.LittleEndian.PutUint32(frame[12:16], 2013)
	copy(frame[21:], body)
	run := func(reply []byte, id uint32, request io.Writer) (mongoReply, error) {
		return mongoCommand(struct {
			io.Reader
			io.Writer
		}{bytes.NewReader(reply), request}, "hello", id)
	}
	var request bytes.Buffer
	reply, err := run(frame, 1, &request)
	if err != nil || reply.OK != 1 || !reply.Writable {
		t.Fatalf("valid reply was rejected: %+v, %v", reply, err)
	}
	sent := bson.Raw(request.Bytes()[21:])
	if sent.Lookup("hello").Int32() != 1 || sent.Lookup("$db").StringValue() != "admin" {
		t.Fatal("probe sent unexpected command")
	}
	if _, err := run(frame, 2, io.Discard); err == nil {
		t.Fatal("reply for a different request was accepted")
	}
	if _, err := run(frame[:len(frame)-1], 1, io.Discard); err == nil {
		t.Fatal("truncated document was accepted")
	}
	binary.LittleEndian.PutUint32(frame[:4], 65537)
	if _, err := run(frame, 1, io.Discard); err == nil {
		t.Fatal("oversized reply was accepted")
	}
}
