// Package appgateway serves root app operations over the tenant Unix socket.
package appgateway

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

	"github.com/joglomedia/LEMPer/panel/internal/appjobs"
	"github.com/joglomedia/LEMPer/panel/internal/gateway"
)

func Serve(listener net.Listener) error {
	defer listener.Close()
	if os.Getuid() != 0 || os.Geteuid() != 0 || os.Getgid() != 0 || os.Getegid() != 0 {
		return errors.New("apps gateway requires root")
	}
	uid, ok := gateway.TenantUID(listener, appjobs.GatewaySocket)
	if !ok {
		return errors.New("apps gateway socket is unsafe")
	}
	installation := gateway.ReadInstallation(gateway.InstallationPath)
	if installation == "" {
		return errors.New("apps gateway installation identifier is unavailable")
	}
	ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer cancel()
	return serve(ctx, listener, uid, commandAdapter{installation: installation})
}

type handler struct {
	lifetime context.Context
	backend  appjobs.Backend
	active   chan struct{}
}

func serve(ctx context.Context, listener net.Listener, uid uint32, backend appjobs.Backend) error {
	lifetime, cancel := context.WithCancel(ctx)
	defer cancel()
	peer := gateway.NewPeerListener(listener, uid)
	h := &handler{lifetime: lifetime, backend: backend, active: make(chan struct{}, 1)}
	serv := &http.Server{
		Handler: h, ReadHeaderTimeout: 2 * time.Second, ReadTimeout: 4 * time.Second,
		WriteTimeout: switchTimeout + 3*time.Second, MaxHeaderBytes: 4 << 10,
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
		return errors.New("apps gateway listener stopped")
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
	case appjobs.CatalogPath:
		var input appjobs.CatalogRequest
		if !decodeRequest(w, r, &input) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		execute = func() (any, error) {
			result, err := h.backend.Catalog(r.Context(), input.Subject)
			if err == nil && !result.Valid() {
				err = appjobs.ErrUnavailable
			}
			return result, err
		}
	case appjobs.SwitchPath:
		var input appjobs.Submission
		if !decodeRequest(w, r, &input) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		execute = func() (any, error) {
			// Once admitted, let the bounded adapter finish verification or
			// rollback even if the browser disconnects.
			result, err := h.backend.Switch(h.lifetime, input)
			if err == nil && !result.ValidFor(input) {
				err = appjobs.ErrUnavailable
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
		case errors.Is(err, appjobs.ErrDenied):
			w.WriteHeader(http.StatusForbidden)
		case errors.Is(err, appjobs.ErrConflict):
			w.WriteHeader(http.StatusConflict)
		case errors.Is(err, appjobs.ErrBusy):
			w.WriteHeader(http.StatusTooManyRequests)
		default:
			w.WriteHeader(http.StatusServiceUnavailable)
		}
		return
	}
	body, err := json.Marshal(result)
	if err != nil || len(body) > appjobs.MaxResponse {
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Write(body)
}

func decodeRequest(w http.ResponseWriter, r *http.Request, output any) bool {
	types := r.Header.Values("Content-Type")
	if r.ContentLength <= 0 || r.ContentLength > appjobs.MaxRequest || len(r.TransferEncoding) != 0 ||
		len(types) != 1 || types[0] != "application/json" || len(r.Header.Values("Content-Encoding")) != 0 {
		return false
	}
	data, err := io.ReadAll(http.MaxBytesReader(w, r.Body, appjobs.MaxRequest))
	return err == nil && int64(len(data)) == r.ContentLength && json.Unmarshal(data, output, json.RejectUnknownMembers(true)) == nil
}
