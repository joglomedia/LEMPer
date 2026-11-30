// Package tlsgateway serves the shared TLS job scheduler over role-specific Unix sockets.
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
	"sync"
	"syscall"
	"time"

	transport "github.com/joglomedia/LEMPer/panel/internal/gateway"
	"github.com/joglomedia/LEMPer/panel/internal/tlsjobs"
)

// Serve owns the accepted Unix listener and drains requests on SIGTERM or SIGINT.
func Serve(admin, tenant net.Listener) error {
	defer admin.Close()
	defer tenant.Close()
	if os.Getuid() != 0 || os.Geteuid() != 0 || os.Getgid() != 0 || os.Getegid() != 0 {
		return errors.New("TLS gateway requires root")
	}
	if admin.Addr().String() == tlsjobs.TenantSocket {
		admin, tenant = tenant, admin
	}
	adminUID, adminOK := transport.AdminUID(admin, tlsjobs.GatewaySocket)
	tenantUID, tenantOK := transport.TenantUID(tenant, tlsjobs.TenantSocket)
	if !adminOK || !tenantOK || adminUID == tenantUID {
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
	return newGateway(journal, commandAdapter{installation: installation}).serve(ctx,
		endpoint{admin, adminUID, false}, endpoint{tenant, tenantUID, true})
}

func stat(info os.FileInfo) *syscall.Stat_t { return info.Sys().(*syscall.Stat_t) }

type endpoint struct {
	listener net.Listener
	uid      uint32
	tenant   bool
}

func (g *gateway) serve(ctx context.Context, endpoints ...endpoint) error {
	life, cancel := context.WithCancel(ctx)
	defer cancel()
	var serving sync.WaitGroup
	var servers []*http.Server
	failures := make(chan error, len(endpoints))
	for _, ep := range endpoints {
		restricted := transport.NewPeerListener(ep.listener, ep.uid)
		serv := &http.Server{
			Handler:           http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { g.handle(w, r, ep.tenant) }),
			ReadHeaderTimeout: 2 * time.Second, ReadTimeout: 4 * time.Second, WriteTimeout: 22 * time.Second,
			MaxHeaderBytes: 4 << 10, ErrorLog: log.New(io.Discard, "", 0),
			BaseContext: func(net.Listener) context.Context { return life }, ConnState: restricted.ConnState,
		}
		serv.SetKeepAlivesEnabled(false)
		servers = append(servers, serv)
		serving.Go(func() {
			if err := serv.Serve(restricted); !errors.Is(err, http.ErrServerClosed) {
				failures <- err
			}
			cancel()
		})
	}
	workErr := g.work(life)
	cancel()
	drain, stop := context.WithTimeout(context.Background(), 3*time.Second)
	defer stop()
	for _, serv := range servers {
		if serv.Shutdown(drain) != nil {
			serv.Close()
		}
	}
	serving.Wait()
	if workErr != nil && !errors.Is(workErr, context.Canceled) {
		return errors.New("TLS gateway could not persist job state")
	}
	if len(failures) > 0 {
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

// Use an actor namespace that cannot be supplied as a subject ID. Existing
// operator rows retain their original identity across upgrades.
func socketActor(subject string, tenant bool) string {
	if !identifier.MatchString(subject) {
		return ""
	}
	if tenant {
		return "tenant:" + subject
	}
	return subject
}

func (g *gateway) handle(w http.ResponseWriter, r *http.Request, tenant bool) {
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
		result, err = g.list(ctx, socketActor(input.Actor, tenant))
	case "/v1/submit":
		var input tlsjobs.Submission
		if !decodeRequest(w, r, &input) {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		input.Actor = socketActor(input.Actor, tenant)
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
		result, err = g.status(ctx, socketActor(input.Actor, tenant), input.ID)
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
