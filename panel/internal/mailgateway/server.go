// Package mailgateway serves mailbox operations over the tenant Unix socket.
package mailgateway

import (
	"context"
	"encoding/json/v2"
	"errors"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/gateway"
	"github.com/joglomedia/LEMPer/panel/internal/mailjobs"
)

func Serve(listener net.Listener) error {
	defer listener.Close()
	if os.Getuid() != 0 || os.Geteuid() != 0 || os.Getgid() != 0 || os.Getegid() != 0 {
		return errors.New("mail gateway requires root")
	}
	uid, ok := gateway.TenantUID(listener, mailjobs.GatewaySocket)
	if !ok {
		return errors.New("mail gateway socket is unsafe")
	}
	if !safeStateDir("/var/lib/lemper-panel-mail") {
		return errors.New("mail gateway state directory is unsafe")
	}
	installation := gateway.ReadInstallation(gateway.InstallationPath)
	if installation == "" {
		return errors.New("mail gateway installation identifier is unavailable")
	}
	ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer cancel()
	return serve(ctx, listener, uid, commandAdapter{installation: installation})
}

type handler struct {
	lifetime context.Context
	backend  mailjobs.Backend
	active   chan struct{}
}

func serve(ctx context.Context, listener net.Listener, uid uint32, backend mailjobs.Backend) error {
	err := gateway.ServePeerHTTP(ctx, listener, uid, rotateTimeout+3*time.Second, func(lifetime context.Context) http.Handler {
		return &handler{lifetime: lifetime, backend: backend, active: make(chan struct{}, 1)}
	})
	if err != nil {
		return errors.New("mail gateway listener stopped")
	}
	return nil
}

func (h *handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	if r.Host != "gateway" || r.URL.IsAbs() || r.URL.RawQuery != "" || r.URL.ForceQuery || r.ProtoMajor != 1 || r.ProtoMinor != 1 {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "POST")
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	var execute func() (any, error)
	switch r.URL.EscapedPath() {
	case mailjobs.CatalogPath:
		var input mailjobs.CatalogRequest
		if !gateway.ReadJSON(w, r, &input, mailjobs.MaxRequest) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		execute = func() (any, error) {
			result, err := h.backend.Catalog(r.Context(), input.Subject)
			if err == nil && !result.Valid() {
				err = mailjobs.ErrUnavailable
			}
			return result, err
		}
	case mailjobs.RotatePath:
		var input mailjobs.Submission
		if !gateway.ReadJSON(w, r, &input, mailjobs.MaxRequest) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		execute = func() (any, error) {
			// Once admitted, let the bounded adapter finish the rotation even if the browser disconnects.
			result, err := h.backend.Rotate(h.lifetime, input)
			if err == nil && !result.ValidFor(input) {
				err = mailjobs.ErrUnavailable
			}
			return result, err
		}
	default:
		w.WriteHeader(http.StatusNotFound)
		return
	}
	select {
	case h.active <- struct{}{}:
		defer func() { <-h.active }()
	default:
		w.WriteHeader(http.StatusTooManyRequests)
		return
	}
	if r.Context().Err() != nil {
		return
	}
	result, err := execute()
	if err != nil {
		switch {
		case errors.Is(err, mailjobs.ErrDenied):
			w.WriteHeader(http.StatusForbidden)
		case errors.Is(err, mailjobs.ErrConflict):
			w.WriteHeader(http.StatusConflict)
		case errors.Is(err, mailjobs.ErrBusy):
			w.WriteHeader(http.StatusTooManyRequests)
		default:
			w.WriteHeader(http.StatusServiceUnavailable)
		}
		return
	}
	body, err := json.Marshal(result)
	if err != nil || len(body) > mailjobs.MaxResponse {
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Write(body)
}

func safeStateDir(path string) bool {
	info, err := os.Lstat(path)
	return err == nil && info.Mode() == os.ModeDir|0o700 && info.Sys().(*syscall.Stat_t).Gid == 0 && gateway.TrustedDirectories(path)
}
