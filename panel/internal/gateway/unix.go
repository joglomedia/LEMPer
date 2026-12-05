// Package gateway holds the private Unix transport shared by root panel gateways.
package gateway

import (
	"context"
	"net"
	"net/http"
	"os"
	"os/user"
	"path/filepath"
	"strconv"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

// RootClient connects only to a kernel-verified root peer on a fixed Unix socket.
func RootClient(path string, timeout time.Duration, unavailable error) *http.Client {
	dialer := net.Dialer{Timeout: 2 * time.Second}
	return &http.Client{
		Transport: &http.Transport{
			DisableKeepAlives: true, DisableCompression: true, MaxResponseHeaderBytes: 4096,
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				conn, err := dialer.DialContext(ctx, "unix", path)
				if err != nil {
					return nil, unavailable
				}
				uid, ok := peerUID(conn)
				if !ok || uid != 0 {
					conn.Close()
					return nil, unavailable
				}
				return conn, nil
			},
		},
		Timeout:       timeout,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
}

func peerUID(conn net.Conn) (uint32, bool) {
	peer, ok := conn.(*net.UnixConn)
	if !ok {
		return 0, false
	}
	raw, err := peer.SyscallConn()
	if err != nil {
		return 0, false
	}
	var cred *unix.Ucred
	err = raw.Control(func(fd uintptr) {
		cred, _ = unix.GetsockoptUcred(int(fd), unix.SOL_SOCKET, unix.SO_PEERCRED)
	})
	if err != nil || cred == nil {
		return 0, false
	}
	return cred.Uid, true
}

func AdminUID(listener net.Listener, path string) (uint32, bool) {
	return serviceUID(listener, path, "lemper-panel-admin")
}

func TenantUID(listener net.Listener, path string) (uint32, bool) {
	return serviceUID(listener, path, "lemper-panel-tenant")
}

func serviceUID(listener net.Listener, path, name string) (uint32, bool) {
	account, err := user.Lookup(name)
	if err != nil {
		return 0, false
	}
	group, err := user.LookupGroup(name)
	if err != nil || account.Gid != group.Gid {
		return 0, false
	}
	uid, uidErr := strconv.ParseUint(account.Uid, 10, 32)
	gid, gidErr := strconv.ParseUint(group.Gid, 10, 32)
	if uidErr != nil || gidErr != nil || uid == 0 || gid == 0 || !trustedListener(listener, path, uint32(gid)) {
		return 0, false
	}
	return uint32(uid), true
}

func trustedListener(listener net.Listener, path string, gid uint32) bool {
	conn, ok := listener.(*net.UnixListener)
	if !ok || conn.Addr().Network() != "unix" || conn.Addr().String() != path || !TrustedDirectories(filepath.Dir(path)) {
		return false
	}
	info, err := os.Lstat(path)
	if err != nil || info.Mode() != os.ModeSocket|0o660 {
		return false
	}
	owner := info.Sys().(*syscall.Stat_t)
	if owner.Uid != 0 || owner.Gid != gid || owner.Nlink != 1 {
		return false
	}
	raw, err := conn.SyscallConn()
	if err != nil {
		return false
	}
	var ready bool
	err = raw.Control(func(fd uintptr) {
		accepting, err := unix.GetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_ACCEPTCONN)
		ready = err == nil && accepting == 1
	})
	return err == nil && ready
}

type PeerListener struct {
	net.Listener
	uid   uint32
	slots chan struct{}
}

func NewPeerListener(listener net.Listener, uid uint32) *PeerListener {
	return &PeerListener{Listener: listener, uid: uid, slots: make(chan struct{}, 16)}
}

func (l *PeerListener) Accept() (net.Conn, error) {
	for {
		conn, err := l.Listener.Accept()
		if err != nil {
			return nil, err
		}
		uid, ok := peerUID(conn)
		if !ok || uid != l.uid {
			conn.Close()
			continue
		}
		select {
		case l.slots <- struct{}{}:
			return conn, nil
		default:
			conn.Close()
		}
	}
}

func (l *PeerListener) ConnState(_ net.Conn, state http.ConnState) {
	if state == http.StateClosed {
		<-l.slots
	}
}
