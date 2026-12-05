package activation

import (
	"errors"
	"fmt"
	"net"
	"os"
	"strconv"
	"syscall"
)

// Listener takes ownership of the single Unix stream listener passed by systemd.
func Listener() (net.Listener, error) {
	if !passed(1) {
		return nil, errors.New("expected one systemd socket for this process")
	}

	return listenerFD(3)
}

// Pair takes the two listeners for the shared TLS job scheduler. Their Unix
// addresses and owning groups are independently verified by the gateway.
func Pair() (net.Listener, net.Listener, error) {
	if !passed(2) {
		return nil, nil, errors.New("expected both TLS gateway sockets")
	}
	first, err := listenerFD(3)
	if err != nil {
		return nil, nil, err
	}
	second, err := listenerFD(4)
	if err != nil {
		first.Close()
		return nil, nil, err
	}
	return first, second, nil
}

func passed(n int) bool {
	return os.Getenv("LISTEN_PID") == strconv.Itoa(os.Getpid()) && os.Getenv("LISTEN_FDS") == strconv.Itoa(n)
}

func listenerFD(fd int) (net.Listener, error) {
	file := os.NewFile(uintptr(fd), "systemd listener")
	defer file.Close()
	listening, err := syscall.GetsockoptInt(fd, syscall.SOL_SOCKET, syscall.SO_ACCEPTCONN)
	if err != nil {
		return nil, fmt.Errorf("check systemd listener: %w", err)
	}
	if listening != 1 {
		return nil, errors.New("systemd socket must be listening")
	}

	listener, err := net.FileListener(file)
	if err != nil {
		return nil, fmt.Errorf("open systemd listener: %w", err)
	}
	if listener.Addr().Network() != "unix" {
		listener.Close()
		return nil, errors.New("systemd listener must be a Unix stream socket")
	}
	return listener, nil
}
