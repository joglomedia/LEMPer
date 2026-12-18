package main

import (
	"context"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"os"
	"os/exec"
	"os/user"
	"slices"
	"strconv"
	"strings"
	"time"

	"go.mongodb.org/mongo-driver/v2/bson"
)

const (
	mongoEndpoint = "127.0.0.1:27017"
	mongoCgroup   = "/system.slice/mongod.service"
)

var errMongoDBPeer = errors.New("could not verify the local MongoDB service")

func runMongoDBProbe(pidText string) error {
	pid := serviceProbePID(pidText)
	if os.Geteuid() != 0 || pid == 0 || !mongoPIDInService(pidText) {
		return errMongoDBPeer
	}
	account, err := user.Lookup("mongodb")
	if err != nil {
		return errMongoDBPeer
	}
	uid, err := strconv.ParseUint(account.Uid, 10, 32)
	if err != nil || uid == 0 {
		return errMongoDBPeer
	}
	// The packaged unit reports running before mongod binds its listener.
	ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
	defer cancel()
	for {
		if verifyMongoDBConnection(ctx, pidText, strconv.FormatUint(uid, 10)) {
			return nil
		}
		select {
		case <-ctx.Done():
			return errMongoDBPeer
		case <-time.After(150 * time.Millisecond):
		}
	}
}

func mongoPIDInService(pid string) bool {
	cgroup, err := os.ReadFile("/proc/" + pid + "/cgroup")
	return err == nil && string(cgroup) == "0::"+mongoCgroup+"\n"
}

func verifyMongoDBConnection(ctx context.Context, pid, uid string) bool {
	dialer := net.Dialer{Timeout: time.Second}
	conn, err := dialer.DialContext(ctx, "tcp4", mongoEndpoint)
	if err != nil {
		return false
	}
	defer conn.Close()
	if err := conn.SetDeadline(time.Now().Add(time.Second)); err != nil {
		return false
	}
	peer := conn.LocalAddr().String()
	hello, err := mongoCommand(conn, "hello", 1)
	if err != nil || hello.OK != 1 || !hello.Writable || hello.SetName != nil || hello.ReplicaSet || hello.Message == "isdbgrid" {
		return false
	}
	// Check the server side of this exact connection. The TCP socket must
	// belong to the service account and to the cgroup of the new systemd PID.
	out, err := exec.CommandContext(ctx, "/usr/bin/ss", "-HntOe", "state", "established",
		"src", mongoEndpoint, "and", "dst", peer).Output()
	if err != nil || !mongoSocketOwned(string(out), peer, uid) || !mongoPIDInService(pid) {
		return false
	}
	// Verify that the existing authorization settings reject an anonymous
	// administrative read. The probe has no database credentials.
	status, err := mongoCommand(conn, "serverStatus", 2)
	return err == nil && status.OK == 0 && status.Code == 13
}

func mongoSocketOwned(output, peer, uid string) bool {
	line := strings.TrimSpace(output)
	fields := strings.Fields(line)
	return !strings.ContainsRune(line, '\n') && len(fields) >= 6 && fields[2] == mongoEndpoint && fields[3] == peer &&
		slices.Contains(fields[4:], "uid:"+uid) && slices.Contains(fields[4:], "cgroup:"+mongoCgroup)
}

type mongoReply struct {
	OK         float64 `bson:"ok"`
	Code       int32   `bson:"code"`
	Writable   bool    `bson:"isWritablePrimary"`
	SetName    *string `bson:"setName"`
	ReplicaSet bool    `bson:"isreplicaset"`
	Message    string  `bson:"msg"`
}

func mongoCommand(conn io.ReadWriter, name string, id uint32) (mongoReply, error) {
	const opMsg = 2013
	var reply mongoReply
	body, err := bson.Marshal(bson.D{{Key: name, Value: int32(1)}, {Key: "$db", Value: "admin"}})
	if err != nil {
		return reply, errMongoDBPeer
	}
	// One OP_MSG section of kind 0, with no optional flags or compression.
	var header [21]byte
	binary.LittleEndian.PutUint32(header[:4], uint32(len(header)+len(body)))
	binary.LittleEndian.PutUint32(header[4:8], id)
	binary.LittleEndian.PutUint32(header[12:16], opMsg)
	if _, err := conn.Write(append(header[:], body...)); err != nil {
		return reply, errMongoDBPeer
	}
	if _, err := io.ReadFull(conn, header[:]); err != nil {
		return reply, errMongoDBPeer
	}
	length := binary.LittleEndian.Uint32(header[:4])
	if length < 26 || length > 65536 || binary.LittleEndian.Uint32(header[8:12]) != id ||
		binary.LittleEndian.Uint32(header[12:16]) != opMsg || binary.LittleEndian.Uint32(header[16:20]) != 0 || header[20] != 0 {
		return reply, errMongoDBPeer
	}
	body = make([]byte, int(length)-len(header))
	if _, err := io.ReadFull(conn, body); err != nil || binary.LittleEndian.Uint32(body[:4]) != uint32(len(body)) {
		return reply, errMongoDBPeer
	}
	if err := bson.Unmarshal(body, &reply); err != nil {
		return reply, errMongoDBPeer
	}
	return reply, nil
}
