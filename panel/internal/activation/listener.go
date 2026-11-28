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
	if os.Getenv("LISTEN_PID") != strconv.Itoa(os.Getpid()) || os.Getenv("LISTEN_FDS") != "1" {
		return nil, errors.New("expected one systemd socket for this process")
	}

	const fd = 3 // SD_LISTEN_FDS_START
	file := os.NewFile(fd, "systemd listener")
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
