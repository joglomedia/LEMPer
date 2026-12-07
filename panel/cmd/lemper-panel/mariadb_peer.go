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

var errMariaDBPeer = errors.New("could not verify local MariaDB socket peer")

func runMariaDBProbe(pidText string) error {
	const socket = "/run/mysqld/mysqld.sock"
	pid := serviceProbePID(pidText)
	if os.Geteuid() != 0 || pid == 0 {
		return errMariaDBPeer
	}
	info, err := os.Lstat(socket)
	if err != nil || info.Mode()&os.ModeSocket == 0 {
		return errMariaDBPeer
	}
	account, err := user.Lookup("mysql")
	if err != nil {
		return errMariaDBPeer
	}
	uid, err := strconv.ParseUint(account.Uid, 10, 32)
	if err != nil || uid == 0 {
		return errMariaDBPeer
	}
	conn := dialServicePeer(socket, pid, uint32(uid))
	if conn == nil {
		return errMariaDBPeer
	}
	defer conn.Close()
	if err := conn.SetReadDeadline(time.Now().Add(2 * time.Second)); err != nil || !mariaDBGreeting(conn) {
		return errMariaDBPeer
	}
	return nil
}

// Read the server's initial protocol-10 packet. No authentication data is sent.
func mariaDBGreeting(reader io.Reader) bool {
	var header [4]byte
	if _, err := io.ReadFull(reader, header[:]); err != nil || header[3] != 0 {
		return false
	}
	size := int(binary.LittleEndian.Uint32(header[:]))
	if size < 34 || size > 4096 {
		return false
	}
	packet := make([]byte, size)
	if _, err := io.ReadFull(reader, packet); err != nil || packet[0] != 10 {
		return false
	}
	version, tail, found := bytes.Cut(packet[1:], []byte{0})
	const protocol41 = 1 << 9
	return found && bytes.Contains(version, []byte("-MariaDB")) && len(tail) >= 31 &&
		tail[12] == 0 && binary.LittleEndian.Uint16(tail[13:15])&protocol41 != 0
}
