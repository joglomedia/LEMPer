// Package accountgateway serves root account operations over the admin Unix socket.
package accountgateway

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

	"github.com/joglomedia/LEMPer/panel/internal/accountjobs"
	"github.com/joglomedia/LEMPer/panel/internal/gateway"
)

const stateDir = "/var/lib/lemper-panel-accounts"

func Serve(listener net.Listener) error {
	defer listener.Close()
	if os.Getuid() != 0 || os.Geteuid() != 0 || os.Getgid() != 0 || os.Getegid() != 0 {
		return errors.New("accounts gateway requires root")
	}
	uid, ok := gateway.AdminUID(listener, accountjobs.GatewaySocket)
	if !ok {
		return errors.New("accounts gateway socket is unsafe")
	}
	info, err := os.Lstat(stateDir)
	if err != nil || info.Mode() != os.ModeDir|0o700 || !gateway.TrustedDirectories(stateDir) ||
		info.Sys().(*syscall.Stat_t).Gid != 0 {
		return errors.New("accounts gateway state directory is unsafe")
	}
	installation := gateway.ReadInstallation(gateway.InstallationPath)
	if installation == "" {
		return errors.New("accounts gateway installation identifier is unavailable")
	}
	ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer cancel()
	return newHandler(commandAdapter{installation: installation}).serve(ctx, listener, uid)
}

type handler struct {
	backend accountjobs.Backend
	active  chan struct{}
}

func newHandler(backend accountjobs.Backend) *handler {
	return &handler{backend: backend, active: make(chan struct{}, 1)}
}

func (h *handler) serve(ctx context.Context, listener net.Listener, uid uint32) error {
	lifetime, cancel := context.WithCancel(ctx)
	defer cancel()
	peer := gateway.NewPeerListener(listener, uid)
	serv := &http.Server{
		Handler: h, ReadHeaderTimeout: 2 * time.Second, ReadTimeout: 4 * time.Second,
		WriteTimeout: applyTimeout + 3*time.Second, MaxHeaderBytes: 4 << 10,
		ErrorLog: log.New(io.Discard, "", 0), ConnState: peer.ConnState,
		BaseContext: func(net.Listener) context.Context { return lifetime },
	}
	serv.SetKeepAlivesEnabled(false)
	stopped := make(chan struct{})
	go func() {
		defer close(stopped)
		<-lifetime.Done()
		drain, stop := context.WithTimeout(context.Background(), 3*time.Second)
		defer stop()
		if serv.Shutdown(drain) != nil {
			serv.Close()
		}
	}()
	err := serv.Serve(peer)
	cancel()
	<-stopped
	if !errors.Is(err, http.ErrServerClosed) {
		return errors.New("accounts gateway listener stopped")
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

	ctx := r.Context()
	var execute func() (any, error)
	switch r.URL.EscapedPath() {
	case accountjobs.SitePath, accountjobs.LifecyclePath, accountjobs.RetentionPath:
		path := r.URL.EscapedPath()
		var operation func(context.Context, accountjobs.SiteRequest) (accountjobs.SiteStatus, error)
		switch path {
		case accountjobs.RetentionPath:
			if b, ok := h.backend.(accountjobs.RetentionBackend); ok {
				operation = b.Retention
			}
		case accountjobs.LifecyclePath:
			if b, ok := h.backend.(accountjobs.LifecycleBackend); ok {
				operation = b.Lifecycle
			}
		default:
			if b, ok := h.backend.(accountjobs.SiteBackend); ok {
				operation = b.Site
			}
		}
		if operation == nil {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		fields, ok := decodeStringFields(w, r, "actor", "operation", "subject", "revision", "request_id")
		if !ok {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		input := accountjobs.SiteRequest{
			Actor: *fields["actor"], Operation: *fields["operation"], Subject: *fields["subject"],
			Revision: *fields["revision"], RequestID: *fields["request_id"],
		}
		if !input.ValidForPath(path) {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		execute = func() (any, error) {
			result, err := operation(ctx, input)
			if err == nil && !result.ValidFor(input) {
				err = accountjobs.ErrUnavailable
			}
			return result, err
		}
	case accountjobs.ContactPath:
		contacts, ok := h.backend.(accountjobs.ContactsBackend)
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		fields, ok := decodeStringFields(w, r, "actor", "action", "subject", "revision", "display_name", "email")
		if !ok {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		input := accountjobs.ContactRequest{
			Actor: *fields["actor"], Action: *fields["action"], Subject: *fields["subject"],
			Revision: *fields["revision"], DisplayName: *fields["display_name"], Email: *fields["email"],
		}
		if !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		execute = func() (any, error) {
			result, err := contacts.Contact(ctx, input)
			if err == nil && !result.ValidFor(input) {
				err = accountjobs.ErrUnavailable
			}
			return result, err
		}
	case accountjobs.PlansPath:
		plans, ok := h.backend.(accountjobs.PlansBackend)
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		var input accountjobs.PlanRequest
		if !decodeRequest(w, r, &input) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		execute = func() (any, error) {
			result, err := plans.Plan(ctx, input)
			if err == nil && !result.ValidFor(input) {
				err = accountjobs.ErrUnavailable
			}
			return result, err
		}
	case "/v1/catalog":
		var input accountjobs.CatalogRequest
		if !decodeRequest(w, r, &input) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		execute = func() (any, error) {
			result, err := h.backend.Catalog(ctx, input.Actor)
			if err == nil && !result.ValidFor(input.Actor) {
				err = accountjobs.ErrUnavailable
			}
			return result, err
		}
	case "/v1/apply":
		input, ok := decodeSubmission(w, r)
		if !ok || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		execute = func() (any, error) {
			result, err := h.backend.Apply(ctx, input)
			if err == nil && !result.ValidFor(input) {
				err = accountjobs.ErrUnavailable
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
	result, err := execute()
	if err != nil {
		switch err {
		case accountjobs.ErrDenied:
			w.WriteHeader(http.StatusForbidden)
		case accountjobs.ErrConflict:
			w.WriteHeader(http.StatusConflict)
		case accountjobs.ErrBusy:
			w.WriteHeader(http.StatusTooManyRequests)
		default:
			w.WriteHeader(http.StatusServiceUnavailable)
		}
		return
	}
	body, err := json.Marshal(result)
	if err != nil || len(body) > accountjobs.MaxResponse {
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Write(body)
}

func decodeRequest(w http.ResponseWriter, r *http.Request, output any) bool {
	types := r.Header.Values("Content-Type")
	if r.ContentLength <= 0 || r.ContentLength > accountjobs.MaxRequest || len(r.TransferEncoding) != 0 ||
		len(types) != 1 || types[0] != "application/json" || len(r.Header.Values("Content-Encoding")) != 0 {
		return false
	}
	data, err := io.ReadAll(http.MaxBytesReader(w, r.Body, accountjobs.MaxRequest))
	return err == nil && json.Unmarshal(data, output, json.RejectUnknownMembers(true)) == nil
}

func decodeSubmission(w http.ResponseWriter, r *http.Request) (accountjobs.Submission, bool) {
	fields, ok := decodeStringFields(w, r, "actor", "request_id", "operation", "subject", "login", "domain", "plan", "revision")
	if !ok {
		return accountjobs.Submission{}, false
	}
	return accountjobs.Submission{
		Actor: *fields["actor"], RequestID: *fields["request_id"], Operation: *fields["operation"],
		Subject: *fields["subject"], Login: *fields["login"], Domain: *fields["domain"],
		Plan: *fields["plan"], Revision: *fields["revision"],
	}, true
}

func decodeStringFields(w http.ResponseWriter, r *http.Request, names ...string) (map[string]*string, bool) {
	// Empty strings are meaningful for some operations. Require every field
	// to be explicitly present and a non-null JSON string.
	var fields map[string]*string
	if !decodeRequest(w, r, &fields) || len(fields) != len(names) {
		return nil, false
	}
	for _, field := range names {
		if fields[field] == nil {
			return nil, false
		}
	}
	return fields, true
}
