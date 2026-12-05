package main

import (
	"errors"
	"net"
	"os"
	"regexp"
	"strconv"
	"time"

	"golang.org/x/sys/unix"
)

var (
	fpmSocketPath = regexp.MustCompile(`^/run/php/php8\.[2-5]-fpm(\.[a-z_][a-z0-9_-]{0,31})?\.sock$`)
	errFPMProbe   = errors.New("invalid FPM peer probe")
	errFPMPeer    = errors.New("could not verify FPM socket peer")
)

// The app authority supplies the canonical socket path and the service MainPID.
// Limit the probe to the supported FPM sockets and send no FastCGI data.
func runFPMProbe(socket, pidText string) error {
	pid, err := strconv.ParseInt(pidText, 10, 32)
	if os.Geteuid() != 0 || !fpmSocketPath.MatchString(socket) || err != nil || pid <= 0 ||
		strconv.FormatInt(pid, 10) != pidText {
		return errFPMProbe
	}
	return verifyFPMPeer(socket, int32(pid))
}

func verifyFPMPeer(socket string, masterPID int32) error {
	conn, err := net.DialTimeout("unix", socket, time.Second)
	if err != nil {
		return errFPMPeer
	}
	defer conn.Close()
	peer, ok := conn.(*net.UnixConn)
	if !ok {
		return errFPMPeer
	}
	raw, err := peer.SyscallConn()
	if err != nil {
		return errFPMPeer
	}
	var cred *unix.Ucred
	err = raw.Control(func(fd uintptr) {
		cred, _ = unix.GetsockoptUcred(int(fd), unix.SOL_SOCKET, unix.SO_PEERCRED)
	})
	if err != nil || cred == nil || cred.Pid != masterPID || cred.Uid != 0 {
		return errFPMPeer
	}
	return nil
}
