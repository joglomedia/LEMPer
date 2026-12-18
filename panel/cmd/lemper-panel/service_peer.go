package main

import (
	"errors"
	"net"
	"os"
	"strconv"
	"time"

	"golang.org/x/sys/unix"
)

func runFail2banProbe(pidText string) error {
	pid := serviceProbePID(pidText)
	if os.Geteuid() == 0 && pid > 0 {
		if peer := dialServicePeer("/run/fail2ban/fail2ban.sock", pid, 0); peer != nil {
			peer.Close()
			return nil
		}
	}
	return errors.New("could not verify the Fail2ban socket")
}

func serviceProbePID(text string) int32 {
	pid, err := strconv.ParseInt(text, 10, 32)
	if err != nil || pid <= 0 || strconv.FormatInt(pid, 10) != text {
		return 0
	}
	return int32(pid)
}

func dialServicePeer(socket string, pid int32, uid uint32) *net.UnixConn {
	return dialVerifiedServicePeer(socket, func(cred unix.Ucred) bool {
		return cred.Pid == pid && cred.Uid == uid
	})
}

func dialVerifiedServicePeer(socket string, verify func(unix.Ucred) bool) *net.UnixConn {
	conn, err := net.DialTimeout("unix", socket, time.Second)
	if err != nil {
		return nil
	}
	peer := conn.(*net.UnixConn)
	raw, err := peer.SyscallConn()
	if err == nil {
		var cred *unix.Ucred
		err = raw.Control(func(fd uintptr) {
			cred, _ = unix.GetsockoptUcred(int(fd), unix.SOL_SOCKET, unix.SO_PEERCRED)
		})
		if err == nil && cred != nil && verify(*cred) {
			return peer
		}
	}
	conn.Close()
	return nil
}
