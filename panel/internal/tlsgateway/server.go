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
	"syscall"
	"time"

	transport "github.com/joglomedia/LEMPer/panel/internal/gateway"
	"github.com/joglomedia/LEMPer/panel/internal/tlsjobs"
)

// Serve owns the accepted Unix listener and drains requests on SIGTERM or SIGINT.
func Serve(listener net.Listener) error {
	defer listener.Close()
	if os.Getuid() != 0 || os.Geteuid() != 0 || os.Getgid() != 0 || os.Getegid() != 0 {
		return errors.New("TLS gateway requires root")
	}
	uid, ok := transport.AdminUID(listener, tlsjobs.GatewaySocket)
	if !ok {
		return errors.New("TLS gateway socket is unsafe")
	}
	if !transport.TrustedDirectories(stateDir) {
		return errors.New("TLS gateway state directory is unsafe")
	}
	installation := transport.ReadInstallation(transport.InstallationPath)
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
	return newGateway(journal, commandAdapter{installation: installation}).serve(ctx, listener, uid)
}

func stat(info os.FileInfo) *syscall.Stat_t { return info.Sys().(*syscall.Stat_t) }

func (g *gateway) serve(ctx context.Context, listener net.Listener, uid uint32) error {
	life, cancel := context.WithCancel(ctx)
	defer cancel()
	restricted := transport.NewPeerListener(listener, uid)
	serv := &http.Server{
		Handler: g, ReadHeaderTimeout: 2 * time.Second, ReadTimeout: 4 * time.Second,
		WriteTimeout: 22 * time.Second, MaxHeaderBytes: 4 << 10,
		ErrorLog:    log.New(io.Discard, "", 0),
		BaseContext: func(net.Listener) context.Context { return life },
		ConnState:   restricted.ConnState,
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
