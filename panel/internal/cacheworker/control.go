package cacheworker

import (
	"context"
	"encoding/json/v2"
	"errors"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/cachecontract"
	"github.com/joglomedia/LEMPer/panel/internal/gateway"
)

const controlSocket = "/run/lemper-panel-cache-control/tenant.sock"
const controlPath = "/v1/cache"
const controlTimeout = 48 * time.Second

type ControlRequest struct {
	PanelTarget
	Operation string `json:"operation"`
	Revision  string `json:"revision,omitempty"`
	RequestID string `json:"request_id,omitempty"`
	Path      string `json:"path,omitempty"`
}

func (r ControlRequest) Valid() bool {
	if !r.PanelTarget.valid() {
		return false
	}
	switch r.Operation {
	case "read":
		return r.Revision == "" && r.Path == "" && (r.RequestID == "" || jobID.MatchString(r.RequestID))
	case "enable", "disable":
		return jobID.MatchString(r.RequestID) && digest.MatchString(r.Revision) &&
			((r.Operation == "enable" && operatorPath.MatchString(r.Path) && cachecontract.ValidPath(r.Path)) ||
				(r.Operation == "disable" && r.Path == ""))
	}
	return false
}

type ControlReceipt struct {
	RequestID string `json:"request_id"`
	Operation string `json:"operation"`
	Revision  string `json:"revision"`
	Path      string `json:"path"`
	Outcome   string `json:"outcome"`
}

type ControlStatus struct {
	State    string          `json:"state"`
	Revision string          `json:"revision"`
	Receipt  *ControlReceipt `json:"receipt,omitempty"`
}

func (s ControlStatus) valid(input ControlRequest) bool {
	switch s.State {
	case "excluded", "review", "capacity", "unavailable", "provider", "off", "on":
	default:
		return false
	}
	if !digest.MatchString(s.Revision) {
		return false
	}
	if s.Receipt == nil {
		return input.RequestID == ""
	}
	q := s.Receipt
	if input.RequestID != "" && q.RequestID != input.RequestID {
		return false
	}
	target := ControlRequest{PanelTarget: input.PanelTarget, Operation: q.Operation, RequestID: q.RequestID, Revision: q.Revision, Path: q.Path}
	if !target.Valid() || (q.Operation != "enable" && q.Operation != "disable") {
		return false
	}
	if input.Operation != "read" && target != input {
		return false
	}
	switch q.Outcome {
	case "pending", "verified", "unverified", "failed":
		return true
	}
	return false
}

func (PanelClient) Control(ctx context.Context, input ControlRequest) (ControlStatus, error) {
	var status ControlStatus
	if !input.Valid() {
		return status, ErrCacheDenied
	}
	c := gateway.RootClient(controlSocket, controlTimeout+4*time.Second, ErrCacheUnavailable)
	switch gateway.PostJSON(ctx, c, controlPath, input, &status, 4096, 4096) {
	case http.StatusOK:
		if status.valid(input) {
			return status, nil
		}
	case http.StatusForbidden:
		return status, ErrCacheDenied
	case http.StatusConflict:
		return status, ErrCacheConflict
	case http.StatusNotFound:
		return status, ErrCacheMissing
	case http.StatusTooManyRequests:
		return status, ErrCacheBusy
	}
	return status, ErrCacheUnavailable
}

func ServeControl(listener net.Listener) error {
	if os.Geteuid() != 0 || os.Getegid() != 0 {
		return errors.New("cache control gateway requires root")
	}
	uid, ok := gateway.TenantUID(listener, controlSocket)
	if !ok {
		return errors.New("cache control gateway socket is unsafe")
	}
	installation := gateway.ReadInstallation(gateway.InstallationPath)
	if installation == "" {
		return ErrCacheUnavailable
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer stop()
	return gateway.ServePeerHTTP(ctx, listener, uid, controlTimeout+2*time.Second, func(lifetime context.Context) http.Handler {
		active := make(chan struct{}, 1)
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Cache-Control", "no-store")
			w.Header().Set("X-Content-Type-Options", "nosniff")
			var input ControlRequest
			if r.Host != "gateway" || r.URL.IsAbs() || r.URL.EscapedPath() != controlPath ||
				r.URL.RawQuery != "" || r.URL.ForceQuery || r.Proto != "HTTP/1.1" || r.Method != http.MethodPost ||
				!gateway.ReadJSON(w, r, &input, 4096) || !input.Valid() {
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			select {
			case active <- struct{}{}:
				defer func() { <-active }()
			default:
				w.WriteHeader(http.StatusTooManyRequests)
				return
			}
			script := gateway.TrustedAdapter("panel_cache_control.sh")
			if script == "" {
				w.WriteHeader(http.StatusServiceUnavailable)
				return
			}
			var status ControlStatus
			runCtx := r.Context()
			if input.Operation != "read" {
				runCtx = lifetime
			}
			code := gateway.RunAdapter(runCtx, controlTimeout, script, input.Operation,
				"LEMPER_PANEL_CACHE_INSTALLATION="+installation, input, &status, 4096, 4096)
			switch {
			case code == 3:
				w.WriteHeader(http.StatusForbidden)
			case code == 4:
				w.WriteHeader(http.StatusConflict)
			case code == 5:
				w.WriteHeader(http.StatusNotFound)
			case code == 0 && status.valid(input):
				w.Header().Set("Content-Type", "application/json")
				_ = json.MarshalWrite(w, status)
			default:
				w.WriteHeader(http.StatusServiceUnavailable)
			}
		})
	})
}

// VerifyControl checks the selected warm path through the same fixed local
// listener and cache verifier used by the purge worker.
func VerifyControl(site string) error {
	if os.Geteuid() != 0 || !siteID.MatchString(site) {
		return ErrCacheDenied
	}
	file := filepath.Join(bindingDir, site+".json")
	b, fingerprint := readBinding(file, site)
	if fingerprint == "" || b.Backend != "fastcgi" {
		return ErrCacheUnavailable
	}
	client := warmClient(b.Port)
	defer client.CloseIdleConnections()
	return (hostBackend{binding: b, file: file, fingerprint: fingerprint, client: client}).verify(
		context.Background(), cachecontract.Submission{Operation: "purge_site"})
}
