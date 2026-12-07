package main

import (
	"net"
	"strconv"
	"time"

	"golang.org/x/sys/unix"
)

func serviceProbePID(text string) int32 {
	pid, err := strconv.ParseInt(text, 10, 32)
	if err != nil || pid <= 0 || strconv.FormatInt(pid, 10) != text {
		return 0
	}
	return int32(pid)
}

func dialServicePeer(socket string, pid int32, uid uint32) *net.UnixConn {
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
		if err == nil && cred != nil && cred.Pid == pid && cred.Uid == uid {
			return peer
		}
	}
	conn.Close()
	return nil
}
