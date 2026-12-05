package main

import (
	"errors"
	"net"
	"os"
	"path/filepath"
	"testing"
)

func TestFPMProbeInput(t *testing.T) {
	for _, socket := range []string{
		"/run/php/php8.2-fpm.sock",
		"/run/php/php8.5-fpm.pool_name-1.sock",
	} {
		if !fpmSocketPath.MatchString(socket) {
			t.Errorf("valid socket rejected: %q", socket)
		}
	}
	for _, args := range [][2]string{
		{"/run/php/php8.1-fpm.sock", "1"},
		{"/run/php/php8.6-fpm.sock", "1"},
		{"/var/run/php/php8.4-fpm.pool.sock", "1"},
		{"/run/php/../php/php8.4-fpm.sock", "1"},
		{"/tmp/php8.4-fpm.sock", "1"},
		{"/run/php/php8.4-fpm.pool.sock\n", "1"},
		{"/run/php/php8.4-fpm.pool.sock", "0"},
		{"/run/php/php8.4-fpm.pool.sock", "+1"},
		{"/run/php/php8.4-fpm.pool.sock", "01"},
		{"/run/php/php8.4-fpm.pool.sock", "2147483648"},
	} {
		if err := runFPMProbe(args[0], args[1]); !errors.Is(err, errFPMProbe) {
			t.Errorf("invalid probe %q: got %v", args, err)
		}
	}
}

func TestVerifyFPMPeer(t *testing.T) {
	socket := filepath.Join(t.TempDir(), "fpm.sock")
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Net: "unix", Name: socket})
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()

	pid := int32(os.Getpid())
	if err := verifyFPMPeer(socket, pid); (err == nil) != (os.Geteuid() == 0) {
		t.Fatalf("probe on listening process with UID %d: %v", os.Geteuid(), err)
	}
	if err := verifyFPMPeer(socket, pid+1); !errors.Is(err, errFPMPeer) {
		t.Fatalf("probe with wrong PID: %v", err)
	}
	listener.SetUnlinkOnClose(false)
	if err := listener.Close(); err != nil {
		t.Fatal(err)
	}
	if err := verifyFPMPeer(socket, pid); !errors.Is(err, errFPMPeer) {
		t.Fatalf("probe on stale socket: %v", err)
	}
}
