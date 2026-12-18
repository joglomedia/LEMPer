// Package servicegateway serves reviewed service controls on the administrator Unix socket.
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
	path := r.URL.EscapedPath()
	reviewService, reviewAction := servicejobs.PHPGatewayAction(path, true)
	submitService, submitAction := servicejobs.PHPGatewayAction(path, false)
	componentReview := servicejobs.ComponentGatewayOperation(path, true)
	componentSubmit := servicejobs.ComponentGatewayOperation(path, false)
	packageStatus := servicejobs.PackageStatusOperation(path)
	switch {
	case path == servicejobs.FirewallReviewPath:
		backend, ok := h.backend.(servicejobs.FirewallBackend)
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		var input servicejobs.FirewallReviewRequest
		if !gateway.ReadJSON(w, r, &input, servicejobs.MaxRequest) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		execute = func() (any, error) {
			result, err := backend.FirewallReview(r.Context(), input)
			if err == nil && !result.ValidFor(input) {
				err = servicejobs.ErrUnavailable
			}
			return result, err
		}
	case path == servicejobs.FirewallPolicyPath:
		backend, ok := h.backend.(servicejobs.FirewallPolicyBackend)
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		var input servicejobs.FirewallPolicyReviewRequest
		if !gateway.ReadJSON(w, r, &input, servicejobs.MaxPolicyRequest) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		execute = func() (any, error) {
			result, err := backend.FirewallPolicyReview(r.Context(), input)
			if err == nil && !result.ValidFor(input) {
				err = servicejobs.ErrUnavailable
			}
			return result, err
		}
	case path == servicejobs.FirewallPolicyApplyPath:
		backend, ok := h.backend.(servicejobs.FirewallPolicyApplyBackend)
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		var input servicejobs.FirewallPolicyApplyRequest
		if !gateway.ReadJSON(w, r, &input, servicejobs.MaxPolicyApplyRequest) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		execute = func() (any, error) {
			// An admitted reviewed apply must finish recording pending recovery.
			result, err := backend.FirewallPolicyApply(h.lifetime, input)
			if err == nil && !result.ValidFor(input) {
				err = servicejobs.ErrUnavailable
			}
			return result, err
		}
	case path == servicejobs.ReviewPath || reviewAction.Valid() || componentReview.Valid():
		var input servicejobs.ReviewRequest
		if !gateway.ReadJSON(w, r, &input, servicejobs.MaxRequest) || !input.ValidFor(componentReview) {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		review, service, wire := h.backend.Review, "nginx", reviewAction.WireAction()
		if reviewAction.Valid() {
			php, ok := h.backend.(servicejobs.PHPBackend)
			if !ok {
				w.WriteHeader(http.StatusNotFound)
				return
			}
			review = func(ctx context.Context, subject string) (servicejobs.Review, error) {
				return php.PHPReview(ctx, reviewService, reviewAction, subject)
			}
			service = string(reviewService)
		} else if componentReview.Valid() {
			if componentReview.IsSiteBound() {
				component, ok := h.backend.(servicejobs.ComponentSiteBackend)
				if !ok {
					w.WriteHeader(http.StatusNotFound)
					return
				}
				review = func(ctx context.Context, subject string) (servicejobs.Review, error) {
					return component.ComponentSiteReview(ctx, componentReview, input.Site, subject)
				}
			} else {
				component, ok := h.backend.(servicejobs.ComponentBackend)
				if !ok {
					w.WriteHeader(http.StatusNotFound)
					return
				}
				review = func(ctx context.Context, subject string) (servicejobs.Review, error) {
					return component.ComponentReview(ctx, componentReview, subject)
				}
			}
			service, wire = componentReview.Component, componentReview.Action
		}
		execute = func() (any, error) {
			result, err := review(r.Context(), input.Subject)
			if err == nil && (result.Service != service || result.Action != wire || !result.Valid() ||
				(componentReview.IsSiteBound() && (len(result.Sites) != 1 || result.Sites[0] != input.Site))) {
				err = servicejobs.ErrUnavailable
			}
			return result, err
		}
	case path == servicejobs.ReloadPath || submitAction.Valid() || componentSubmit.Valid():
		var input servicejobs.Submission
		if !gateway.ReadJSON(w, r, &input, servicejobs.MaxRequest) || !input.ValidFor(componentSubmit) {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		submit, service, wire := h.backend.Reload, "nginx", submitAction.WireAction()
		if submitAction.Valid() {
			php, ok := h.backend.(servicejobs.PHPBackend)
			if !ok {
				w.WriteHeader(http.StatusNotFound)
				return
			}
			submit = func(ctx context.Context, input servicejobs.Submission) (servicejobs.Result, error) {
				return php.PHPSubmit(ctx, submitService, submitAction, input)
			}
			service = string(submitService)
		} else if componentSubmit.Valid() {
			if componentSubmit.IsSiteBound() {
				component, ok := h.backend.(servicejobs.ComponentSiteBackend)
				if !ok {
					w.WriteHeader(http.StatusNotFound)
					return
				}
				submit = func(ctx context.Context, input servicejobs.Submission) (servicejobs.Result, error) {
					return component.ComponentSiteSubmit(ctx, componentSubmit, input.Site, input)
				}
			} else {
				component, ok := h.backend.(servicejobs.ComponentBackend)
				if !ok {
					w.WriteHeader(http.StatusNotFound)
					return
				}
				submit = func(ctx context.Context, input servicejobs.Submission) (servicejobs.Result, error) {
					return component.ComponentSubmit(ctx, componentSubmit, input)
				}
			}
			service, wire = componentSubmit.Component, componentSubmit.Action
		}
		execute = func() (any, error) {
			// Let the adapter finish recording an admitted operation on browser disconnect.
			ctx := h.lifetime
			if r.Header.Get("X-Lemper-Progress") == "1" {
				ctx = gateway.ServiceProgress(ctx, w)
			}
			result, err := submit(ctx, input)
			if err == nil && (result.Service != service || result.Action != wire || !result.ValidFor(input) ||
				(componentSubmit.IsSiteBound() && result.Site != input.Site)) {
				err = servicejobs.ErrUnavailable
			}
			return result, err
		}
	case packageStatus.IsPackage():
		backend, ok := h.backend.(servicejobs.PackageStatusBackend)
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		var input servicejobs.PackageStatusRequest
		if !gateway.ReadJSON(w, r, &input, servicejobs.MaxRequest) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		execute = func() (any, error) {
			result, err := backend.PackageStatus(r.Context(), packageStatus, input)
			if err == nil && !input.Matches(result, packageStatus) {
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
		case errors.Is(err, servicejobs.ErrNoPackageJob):
			w.WriteHeader(http.StatusNotFound)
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
