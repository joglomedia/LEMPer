package main

import (
	"bytes"
	"encoding/binary"
	"errors"
	"io"
	"os"
	"os/user"
	"strconv"
	"time"
)

var errPostgresPeer = errors.New("could not verify local PostgreSQL socket peer")

func runPostgresProbe(pidText, portText string) error {
	pid := serviceProbePID(pidText)
	port, err := strconv.ParseUint(portText, 10, 16)
	if os.Geteuid() != 0 || pid == 0 || err != nil || port == 0 || strconv.FormatUint(port, 10) != portText {
		return errPostgresPeer
	}
	socket := "/run/postgresql/.s.PGSQL." + portText
	info, err := os.Lstat(socket)
	if err != nil || info.Mode()&os.ModeSocket == 0 {
		return errPostgresPeer
	}
	account, err := user.Lookup("postgres")
	if err != nil {
		return errPostgresPeer
	}
	uid, err := strconv.ParseUint(account.Uid, 10, 32)
	if err != nil || uid == 0 {
		return errPostgresPeer
	}
	conn := dialServicePeer(socket, pid, uint32(uid))
	if conn == nil {
		return errPostgresPeer
	}
	defer conn.Close()
	if err := conn.SetDeadline(time.Now().Add(2 * time.Second)); err != nil {
		return errPostgresPeer
	}
	// Begin the PostgreSQL v3 startup exchange. Stop before sending credentials or SQL.
	const params = "user\x00postgres\x00database\x00postgres\x00application_name\x00lemper-panel\x00\x00"
	var request [8 + len(params)]byte
	binary.BigEndian.PutUint32(request[:4], uint32(len(request)))
	binary.BigEndian.PutUint32(request[4:8], 3<<16)
	copy(request[8:], params)
	if _, err := conn.Write(request[:]); err != nil || !postgresAcceptsConnections(conn) {
		return errPostgresPeer
	}
	return nil
}

func postgresAcceptsConnections(reader io.Reader) bool {
	var header [5]byte
	if _, err := io.ReadFull(reader, header[:]); err != nil {
		return false
	}
	size := binary.BigEndian.Uint32(header[1:])
	if size < 8 || size > 4096 {
		return false
	}
	payload := make([]byte, size-4)
	if _, err := io.ReadFull(reader, payload); err != nil {
		return false
	}
	switch header[0] {
	case 'R':
		// Authentication requests show that the postmaster accepted the startup.
		switch binary.BigEndian.Uint32(payload[:4]) {
		case 0, 3, 7, 9:
			return len(payload) == 4
		case 5:
			return len(payload) == 8
		case 10:
			return len(payload) > 5 && payload[len(payload)-1] == 0 && payload[len(payload)-2] == 0
		}
	case 'E':
		// Peer authentication can reject the probe's operating system UID.
		// Startup, recovery, and resource exhaustion have different SQLSTATEs.
		code := ""
		for len(payload) > 1 {
			field := payload[0]
			value, rest, found := bytes.Cut(payload[1:], []byte{0})
			if field == 0 || !found {
				return false
			}
			if field == 'C' {
				if code != "" {
					return false
				}
				code = string(value)
			}
			payload = rest
		}
		return len(payload) == 1 && payload[0] == 0 && (code == "28000" || code == "28P01" || code == "3D000")
	}
	return false
}
