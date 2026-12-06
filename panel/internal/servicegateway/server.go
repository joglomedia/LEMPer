// Package servicegateway serves reviewed Nginx reloads on the administrator Unix socket.
package servicegateway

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
	"github.com/joglomedia/LEMPer/panel/internal/servicejobs"
)

func Serve(listener net.Listener) error {
	defer listener.Close()
	if os.Getuid() != 0 || os.Geteuid() != 0 || os.Getgid() != 0 || os.Getegid() != 0 {
		return errors.New("services gateway requires root")
	}
	uid, ok := gateway.AdminUID(listener, servicejobs.GatewaySocket)
	if !ok {
		return errors.New("services gateway socket is unsafe")
	}
	const stateDir = "/var/lib/lemper-panel-services"
	info, err := os.Lstat(stateDir)
	if err != nil || info.Mode() != os.ModeDir|0o700 || !gateway.TrustedDirectories(stateDir) || info.Sys().(*syscall.Stat_t).Gid != 0 {
		return errors.New("services gateway state directory is unsafe")
	}
	installation := gateway.ReadInstallation(gateway.InstallationPath)
	if installation == "" {
		return errors.New("services gateway installation identifier is unavailable")
	}
	ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer cancel()
	return serve(ctx, listener, uid, commandAdapter{installation: installation})
}

func serve(ctx context.Context, listener net.Listener, uid uint32, backend servicejobs.Backend) error {
	err := gateway.ServePeerHTTP(ctx, listener, uid, reloadTimeout+3*time.Second, func(lifetime context.Context) http.Handler {
		return &handler{lifetime: lifetime, backend: backend, active: make(chan struct{}, 1)}
	})
	if err != nil {
		return errors.New("services gateway listener stopped")
	}
	return nil
}

type handler struct {
	lifetime context.Context
	backend  servicejobs.Backend
	active   chan struct{}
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
	case servicejobs.ReviewPath, servicejobs.PHPReviewPath:
		var input servicejobs.ReviewRequest
		if !gateway.ReadJSON(w, r, &input, servicejobs.MaxRequest) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		review, service := h.backend.Review, "nginx"
		if r.URL.EscapedPath() == servicejobs.PHPReviewPath {
			php, ok := h.backend.(servicejobs.PHPBackend)
			if !ok {
				w.WriteHeader(http.StatusNotFound)
				return
			}
			review, service = php.PHPReview, "php83"
		}
		execute = func() (any, error) {
			result, err := review(r.Context(), input.Subject)
			if err == nil && (result.Service != service || !result.Valid()) {
				err = servicejobs.ErrUnavailable
			}
			return result, err
		}
	case servicejobs.ReloadPath, servicejobs.PHPStartPath:
		var input servicejobs.Submission
		if !gateway.ReadJSON(w, r, &input, servicejobs.MaxRequest) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		submit, service := h.backend.Reload, "nginx"
		if r.URL.EscapedPath() == servicejobs.PHPStartPath {
			php, ok := h.backend.(servicejobs.PHPBackend)
			if !ok {
				w.WriteHeader(http.StatusNotFound)
				return
			}
			submit, service = php.PHPStart, "php83"
		}
		execute = func() (any, error) {
			// Let the adapter finish recording an admitted reload on browser disconnect.
			result, err := submit(h.lifetime, input)
			if err == nil && (result.Service != service || !result.ValidFor(input)) {
				err = servicejobs.ErrUnavailable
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
		case errors.Is(err, servicejobs.ErrDenied):
			w.WriteHeader(http.StatusForbidden)
		case errors.Is(err, servicejobs.ErrConflict):
			w.WriteHeader(http.StatusConflict)
		case errors.Is(err, servicejobs.ErrBusy):
			w.WriteHeader(http.StatusTooManyRequests)
		default:
			w.WriteHeader(http.StatusServiceUnavailable)
		}
		return
	}
	body, err := json.Marshal(result)
	if err != nil || len(body) > servicejobs.MaxResponse {
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Write(body)
}
