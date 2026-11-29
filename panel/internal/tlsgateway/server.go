// Package tlsgateway serves the root TLS job scheduler over the admin Unix socket.
package tlsgateway

import (
	"context"
	"encoding/json/v2"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"os/user"
	"path/filepath"
	"strconv"
	"syscall"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/tlsjobs"
	"golang.org/x/sys/unix"
)

const adminAccount = "lemper-panel-admin"
const installationPath = "/var/lib/lemper-panel-installation"

// Serve owns the accepted Unix listener and drains requests on SIGTERM or SIGINT.
func Serve(listener net.Listener) error {
	defer listener.Close()
	if os.Getuid() != 0 || os.Geteuid() != 0 || os.Getgid() != 0 || os.Getegid() != 0 {
		return errors.New("TLS gateway requires root")
	}
	account, err := user.Lookup(adminAccount)
	if err != nil {
		return errors.New("TLS gateway admin account is unavailable")
	}
	group, err := user.LookupGroup(adminAccount)
	if err != nil || account.Gid != group.Gid {
		return errors.New("TLS gateway admin group is unavailable")
	}
	uid, uidErr := strconv.ParseUint(account.Uid, 10, 32)
	gid, gidErr := strconv.ParseUint(group.Gid, 10, 32)
	if uidErr != nil || gidErr != nil || uid == 0 || gid == 0 ||
		!trustedListener(listener, tlsjobs.GatewaySocket, uint32(gid)) {
		return errors.New("TLS gateway socket is unsafe")
	}
	if !trustedDirectories(stateDir) {
		return errors.New("TLS gateway state directory is unsafe")
	}
	installation := readInstallation(installationPath)
	if installation == "" {
		return errors.New("TLS gateway installation identifier is unavailable")
	}
	ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer cancel()
	journal, err := openJournal(ctx, stateDir, installation)
	if err != nil {
		return errors.New("TLS gateway audit journal is unavailable")
	}
	defer journal.close()
	return newGateway(journal, commandAdapter{installation: installation}).serve(ctx, listener, uint32(uid))
}

func readInstallation(path string) string {
	file, err := os.OpenFile(path, os.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
	if err != nil {
		return ""
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || info.Mode() != 0o644 || stat(info).Uid != 0 || stat(info).Gid != 0 ||
		stat(info).Nlink != 1 || info.Size() != 65 {
		return ""
	}
	data, err := io.ReadAll(io.LimitReader(file, 66))
	if err != nil || len(data) != 65 || data[64] != '\n' || !fingerprint.Match(data[:64]) {
		return ""
	}
	return string(data[:64])
}

func stat(info os.FileInfo) *syscall.Stat_t { return info.Sys().(*syscall.Stat_t) }

func trustedDirectories(path string) bool {
	for {
		info, err := os.Lstat(path)
		if err != nil || !info.IsDir() || info.Mode().Perm()&0o022 != 0 || stat(info).Uid != 0 {
			return false
		}
		if path == "/" {
			return true
		}
		path = filepath.Dir(path)
	}
}

func trustedListener(listener net.Listener, path string, gid uint32) bool {
	conn, ok := listener.(*net.UnixListener)
	if !ok || conn.Addr().Network() != "unix" || conn.Addr().String() != path || !trustedDirectories(filepath.Dir(path)) {
		return false
	}
	info, err := os.Lstat(path)
	if err != nil || info.Mode() != os.ModeSocket|0o660 || stat(info).Uid != 0 || stat(info).Gid != gid || stat(info).Nlink != 1 {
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

type restrictedListener struct {
	net.Listener
	uid   uint32
	slots chan struct{}
}

func (l restrictedListener) Accept() (net.Conn, error) {
	for {
		conn, err := l.Listener.Accept()
		if err != nil {
			return nil, err
		}
		uid, ok := tlsjobs.UnixPeerUID(conn)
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

func (g *gateway) serve(ctx context.Context, listener net.Listener, uid uint32) error {
	life, cancel := context.WithCancel(ctx)
	defer cancel()
	restricted := restrictedListener{Listener: listener, uid: uid, slots: make(chan struct{}, 16)}
	serv := &http.Server{
		Handler: g, ReadHeaderTimeout: 2 * time.Second, ReadTimeout: 4 * time.Second,
		WriteTimeout: 22 * time.Second, MaxHeaderBytes: 4 << 10,
		ErrorLog:    log.New(io.Discard, "", 0),
		BaseContext: func(net.Listener) context.Context { return life },
		ConnState: func(_ net.Conn, state http.ConnState) {
			if state == http.StateClosed {
				<-restricted.slots
			}
		},
	}
	serv.SetKeepAlivesEnabled(false)
	worked, stopped := make(chan error, 1), make(chan struct{})
	go func() {
		worked <- g.work(life)
		cancel()
	}()
	go func() {
		defer close(stopped)
		<-life.Done()
		drain, stop := context.WithTimeout(context.Background(), 3*time.Second)
		defer stop()
		if serv.Shutdown(drain) != nil {
			serv.Close()
		}
	}()
	err := serv.Serve(restricted)
	cancel()
	workErr := <-worked
	<-stopped
	if workErr != nil && !errors.Is(workErr, context.Canceled) {
		return errors.New("TLS gateway could not persist job state")
	}
	if !errors.Is(err, http.ErrServerClosed) {
		return errors.New("TLS gateway listener stopped")
	}
	return nil
}

func decodeRequest(w http.ResponseWriter, r *http.Request, output any) bool {
	const limit = 1024
	if r.ContentLength <= 0 || r.ContentLength > limit || len(r.TransferEncoding) != 0 ||
		r.Header.Get("Content-Type") != "application/json" {
		return false
	}
	data, err := io.ReadAll(http.MaxBytesReader(w, r.Body, limit))
	return err == nil && json.Unmarshal(data, output, json.RejectUnknownMembers(true)) == nil
}

func (g *gateway) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	ctx := r.Context()
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	if r.Host != "gateway" || r.URL.RawQuery != "" || r.URL.ForceQuery || r.URL.IsAbs() || r.ProtoMajor != 1 || r.ProtoMinor != 1 {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "POST")
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	var result any
	var err error
	switch r.URL.EscapedPath() {
	case "/v1/list":
		var input struct {
			Actor string `json:"actor"`
		}
		if !decodeRequest(w, r, &input) {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		result, err = g.list(ctx, input.Actor)
	case "/v1/submit":
		var input tlsjobs.Submission
		if !decodeRequest(w, r, &input) {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		result, err = g.submit(ctx, input)
	case "/v1/status":
		var input struct {
			Actor string `json:"actor"`
			ID    string `json:"id"`
		}
		if !decodeRequest(w, r, &input) {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		result, err = g.status(ctx, input.Actor, input.ID)
	default:
		w.WriteHeader(http.StatusNotFound)
		return
	}
	if err != nil {
		switch err {
		case tlsjobs.ErrDenied:
			w.WriteHeader(http.StatusForbidden)
		case tlsjobs.ErrConflict:
			w.WriteHeader(http.StatusConflict)
		case tlsjobs.ErrBusy:
			w.WriteHeader(http.StatusTooManyRequests)
		default:
			w.WriteHeader(http.StatusServiceUnavailable)
		}
		return
	}
	body, err := json.Marshal(result)
	if err != nil || len(body) > maxOutput {
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Write(body)
}
