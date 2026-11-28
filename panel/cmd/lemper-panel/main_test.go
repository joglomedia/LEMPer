package main

import (
	"bytes"
	"context"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

// Reuse the test executable as the service process, entering the normal main.
func TestMain(m *testing.M) {
	if len(os.Args) > 1 && os.Args[1] == "--panel-child" {
		os.Args = append(os.Args[:1], os.Args[2:]...)
		main()
		os.Exit(0)
	}
	os.Exit(m.Run())
}

func TestVersion(t *testing.T) {
	var stdout bytes.Buffer
	if err := run([]string{"version"}, &stdout); err != nil || stdout.String() != "lemper-panel 0.1.0 inventory-v1\n" {
		t.Fatalf("version stdout = %q, err = %v", stdout.String(), err)
	}
}

func TestInvalidInvocation(t *testing.T) {
	for _, args := range [][]string{nil, {"serve"}, {"serve", "worker"}, {"worker", "tenant"}, {"version", "extra"}} {
		if err := run(args, io.Discard); err == nil || !strings.HasPrefix(err.Error(), "usage:") {
			t.Errorf("run(%q) = %v, want usage error", args, err)
		}
	}
}

func TestRejectsInvalidActivationEnvironment(t *testing.T) {
	for _, tt := range []struct {
		pid string
		fds string
	}{
		{"", ""},
		{"0", "1"},
		{strconv.Itoa(os.Getpid()), "2"},
	} {
		t.Setenv("LISTEN_PID", tt.pid)
		t.Setenv("LISTEN_FDS", tt.fds)
		if err := run([]string{"serve", "tenant"}, io.Discard); err == nil || !strings.Contains(err.Error(), "expected one systemd socket") {
			t.Errorf("LISTEN_PID=%q LISTEN_FDS=%q: %v, want activation error", tt.pid, tt.fds, err)
		}
	}
}

func TestActivatedRoles(t *testing.T) {
	dir := t.TempDir()
	for _, tt := range []struct {
		role string
		args []string
	}{
		{"tenant", []string{"serve", "tenant"}},
		{"admin", []string{"serve", "admin"}},
		{"worker", []string{"worker"}},
	} {
		t.Run(tt.role, func(t *testing.T) {
			path := filepath.Join(dir, tt.role+".sock")
			listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
			if err != nil {
				t.Fatal(err)
			}
			defer listener.Close()
			listener.SetUnlinkOnClose(false)
			file, err := listener.File()
			if err != nil {
				t.Fatal(err)
			}
			defer file.Close()

			cmd := activatedCommand(t, file, tt.args...)
			cmd.Stderr = os.Stderr
			if err := cmd.Start(); err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() {
				cmd.Process.Kill()
				cmd.Wait()
			})
			listener.Close()
			file.Close()

			transport := &http.Transport{
				DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
					var dialer net.Dialer
					return dialer.DialContext(ctx, "unix", path)
				},
			}
			defer transport.CloseIdleConnections()
			client := http.Client{Transport: transport, Timeout: 5 * time.Second}
			response, err := client.Get("http://panel/healthz")
			if err != nil {
				t.Fatal(err)
			}
			defer response.Body.Close()
			body, err := io.ReadAll(response.Body)
			if err != nil || response.StatusCode != http.StatusOK || string(body) != tt.role+" ready\n" {
				t.Fatalf("health = %d %q, err = %v", response.StatusCode, body, err)
			}
		})
	}
}

func TestRejectsUnsuitableDescriptors(t *testing.T) {
	listener, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	tcp, err := listener.File()
	if err != nil {
		t.Fatal(err)
	}
	defer tcp.Close()
	datagram, err := net.ListenUnixgram("unixgram", &net.UnixAddr{Name: filepath.Join(t.TempDir(), "dgram.sock"), Net: "unixgram"})
	if err != nil {
		t.Fatal(err)
	}
	defer datagram.Close()
	unixDatagram, err := datagram.File()
	if err != nil {
		t.Fatal(err)
	}
	defer unixDatagram.Close()

	for _, tt := range []struct {
		file *os.File
		want string
	}{
		{tcp, "must be a Unix stream socket"},
		{unixDatagram, "must be listening"},
	} {
		output, err := activatedCommand(t, tt.file, "worker").CombinedOutput()
		if err == nil || !strings.Contains(string(output), tt.want) {
			t.Errorf("activation with %s = %q, err = %v, want %q", tt.file.Name(), output, err, tt.want)
		}
	}
}

func activatedCommand(t *testing.T, listener *os.File, args ...string) *exec.Cmd {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	t.Cleanup(cancel)
	launcher := []string{"-c", `LISTEN_PID=$$ LISTEN_FDS=1 exec "$@"`, "panel-test", os.Args[0], "--panel-child"}
	cmd := exec.CommandContext(ctx, "sh", append(launcher, args...)...)
	cmd.ExtraFiles = []*os.File{listener}
	return cmd
}
