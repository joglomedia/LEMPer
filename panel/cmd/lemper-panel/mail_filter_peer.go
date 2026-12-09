package main

import (
	"encoding/binary"
	"errors"
	"io"
	"net"
	"os"
	"os/user"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

var errMailFilterPeer = errors.New("could not verify the local mail filter")

func runMailFilterProbe(target, pidText string) error {
	pid := serviceProbePID(pidText)
	if os.Geteuid() != 0 || pid == 0 {
		return errMailFilterPeer
	}
	var conn net.Conn
	switch target {
	case "opendkim":
		if !mailFilterCgroup(pid, target) {
			return errMailFilterPeer
		}
		var err error
		conn, err = net.DialTimeout("tcp4", "127.0.0.1:8891", time.Second)
		if err != nil {
			return errMailFilterPeer
		}
	case "lemper-mail-author":
		const socket = "/var/spool/postfix/lemper-mail-author/filter.sock"
		info, err := os.Lstat(socket)
		if err != nil || info.Mode()&os.ModeSocket == 0 || !mailFilterCgroup(pid, target) {
			return errMailFilterPeer
		}
		account, err := user.Lookup(target)
		if err != nil {
			return errMailFilterPeer
		}
		uid, err := strconv.ParseUint(account.Uid, 10, 32)
		if err != nil || uid == 0 {
			return errMailFilterPeer
		}
		peer := dialVerifiedServicePeer(socket, func(cred unix.Ucred) bool {
			if cred.Pid <= 0 || cred.Uid != uint32(uid) || !mailFilterCgroup(cred.Pid, target) {
				return false
			}
			// Rspamd's proxy worker can create the listener after the main process forks.
			return cred.Pid == pid || mailFilterChild(cred.Pid, pid)
		})
		if peer == nil {
			return errMailFilterPeer
		}
		conn = peer
	default:
		return errMailFilterPeer
	}
	defer conn.Close()
	if err := conn.SetDeadline(time.Now().Add(2 * time.Second)); err != nil || !negotiateMilter(conn) {
		return errMailFilterPeer
	}
	return nil
}

func mailFilterCgroup(pid int32, target string) bool {
	cgroup, err := os.ReadFile("/proc/" + strconv.FormatInt(int64(pid), 10) + "/cgroup")
	return err == nil && string(cgroup) == "0::/system.slice/"+target+".service\n"
}

func mailFilterChild(pid, parent int32) bool {
	status, err := os.ReadFile("/proc/" + strconv.FormatInt(int64(pid), 10) + "/status")
	if err != nil {
		return false
	}
	for line := range strings.Lines(string(status)) {
		if value, ok := strings.CutPrefix(line, "PPid:"); ok {
			return strings.TrimSpace(value) == strconv.FormatInt(int64(parent), 10)
		}
	}
	return false
}

func negotiateMilter(conn io.ReadWriter) bool {
	const version, actions, protocol = 6, 0x000001ff, 0x001fffff
	// Offer Milter options and quit before beginning a message transaction.
	var options [17]byte
	binary.BigEndian.PutUint32(options[:4], 13)
	options[4] = 'O'
	binary.BigEndian.PutUint32(options[5:9], version)
	binary.BigEndian.PutUint32(options[9:13], actions)
	binary.BigEndian.PutUint32(options[13:], protocol)
	if n, err := conn.Write(options[:]); err != nil || n != len(options) {
		return false
	}
	var header [4]byte
	var reply [13]byte
	if _, err := io.ReadFull(conn, header[:]); err != nil || binary.BigEndian.Uint32(header[:]) != uint32(len(reply)) {
		return false
	}
	if _, err := io.ReadFull(conn, reply[:]); err != nil || reply[0] != 'O' {
		return false
	}
	offered := binary.BigEndian.Uint32(reply[1:5])
	if offered < 2 || offered > version ||
		binary.BigEndian.Uint32(reply[5:9])&^actions != 0 || binary.BigEndian.Uint32(reply[9:])&^protocol != 0 {
		return false
	}
	quit := []byte{0, 0, 0, 1, 'Q'}
	n, err := conn.Write(quit)
	return err == nil && n == len(quit)
}
